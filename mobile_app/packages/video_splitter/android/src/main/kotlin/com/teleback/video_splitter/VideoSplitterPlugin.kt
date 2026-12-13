package com.teleback.video_splitter

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.Executors
import kotlin.math.max

class VideoSplitterPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var channel: MethodChannel
    private lateinit var appContext: Context
    private val executor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "com.teleback.video_splitter")
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "splitVideo") {
            result.notImplemented()
            return
        }

        val inputPath = call.argument<String>("inputPath")
        val maxPartBytes = call.argument<Number>("maxPartBytes")?.toLong()
            ?: (45L * 1024L * 1024L)

        if (inputPath.isNullOrBlank()) {
            result.error("INVALID_ARGS", "inputPath is required", null)
            return
        }

        executor.execute {
            try {
                val parts = splitLossless(inputPath, maxPartBytes)
                mainHandler.post { result.success(parts) }
            } catch (e: Exception) {
                mainHandler.post {
                    result.error("SPLIT_FAILED", e.message ?: e.javaClass.simpleName, null)
                }
            }
        }
    }

    private fun splitLossless(inputPath: String, maxPartBytes: Long): List<String> {
        val srcFile = File(inputPath)
        if (!srcFile.exists()) {
            throw IllegalArgumentException("Source video does not exist")
        }
        if (srcFile.length() <= maxPartBytes) {
            return listOf(inputPath)
        }

        val partsRoot = File(appContext.cacheDir, "teleback_split_${System.currentTimeMillis()}")
        if (!partsRoot.mkdirs() && !partsRoot.exists()) {
            throw IllegalStateException("Cannot create temp split directory")
        }

        val createdFiles = mutableListOf<File>()
        val extractor = MediaExtractor()
        var muxer: MediaMuxer? = null
        var muxerStarted = false

        try {
            extractor.setDataSource(inputPath)

            val trackFormats = mutableMapOf<Int, MediaFormat>()
            var videoTrackIdx = -1
            var maxInputSize = 4 * 1024 * 1024

            for (i in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(i)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("video/") || mime.startsWith("audio/")) {
                    extractor.selectTrack(i)
                    trackFormats[i] = format
                    if (mime.startsWith("video/") && videoTrackIdx == -1) {
                        videoTrackIdx = i
                    }
                    if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                        maxInputSize = max(maxInputSize, format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE))
                    }
                }
            }

            if (trackFormats.isEmpty()) {
                throw IllegalStateException("No audio or video tracks found in video")
            }

            val rotation = readRotationDegrees(inputPath)

            var partIndex = 1
            var partFile = File(partsRoot, "part_${partIndex}.mp4")
            createdFiles.add(partFile)
            var trackMap = mutableMapOf<Int, Int>()
            muxer = createMuxer(partFile, trackFormats, trackMap, rotation)
            muxer.start()
            muxerStarted = true

            val buffer = ByteBuffer.allocateDirect(maxInputSize)
            val bufferInfo = MediaCodec.BufferInfo()
            val lastPtsPerTrack = mutableMapOf<Int, Long>()

            // Cut at ~85% of maxPartBytes to leave headroom for MP4 moov/stbl atoms.
            val softLimitBytes = (maxPartBytes * 85L) / 100L
            var partBytesWritten = 0L
            var partStartUs = -1L

            while (true) {
                val sampleSize = extractor.readSampleData(buffer, 0)
                if (sampleSize < 0) {
                    break
                }

                val trackIndex = extractor.sampleTrackIndex
                val sampleTimeUs = extractor.sampleTime
                val sampleFlags = extractor.sampleFlags

                if (partStartUs < 0L) {
                    partStartUs = sampleTimeUs
                }

                val isVideoSample = trackIndex == videoTrackIdx
                val isSyncFrame = (sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0
                val elapsedUs = sampleTimeUs - partStartUs

                val shouldSplitHere = (isVideoSample || videoTrackIdx == -1) &&
                    isSyncFrame &&
                    partBytesWritten >= softLimitBytes &&
                    elapsedUs >= 1_000_000L

                if (shouldSplitHere) {
                    if (muxerStarted) {
                        muxer?.stop()
                        muxer?.release()
                        muxerStarted = false
                    }

                    partIndex++
                    partFile = File(partsRoot, "part_${partIndex}.mp4")
                    createdFiles.add(partFile)
                    trackMap = mutableMapOf()
                    muxer = createMuxer(partFile, trackFormats, trackMap, rotation)
                    muxer.start()
                    muxerStarted = true

                    lastPtsPerTrack.clear()
                    partBytesWritten = 0L
                    partStartUs = sampleTimeUs
                }

                val muxTrack = trackMap[trackIndex]
                if (muxTrack != null) {
                    val rawPts = max(0L, sampleTimeUs - partStartUs)
                    val prevPts = lastPtsPerTrack[muxTrack]
                    val safePts = if (prevPts != null && rawPts < prevPts) prevPts else rawPts
                    lastPtsPerTrack[muxTrack] = safePts

                    bufferInfo.offset = 0
                    bufferInfo.size = sampleSize
                    bufferInfo.presentationTimeUs = safePts
                    bufferInfo.flags = mapExtractorFlagsToCodecFlags(sampleFlags)

                    muxer?.writeSampleData(muxTrack, buffer, bufferInfo)
                    partBytesWritten += sampleSize.toLong()
                }

                extractor.advance()
            }

            if (muxerStarted) {
                muxer?.stop()
                muxerStarted = false
            }
            muxer?.release()
            muxer = null

            val validPaths = createdFiles.filter { it.exists() && it.length() > 0L }.map { it.absolutePath }
            if (validPaths.isEmpty()) {
                throw IllegalStateException("No video parts were produced")
            }
            return validPaths
        } catch (e: Exception) {
            try {
                if (muxerStarted) {
                    muxer?.stop()
                }
            } catch (_: Exception) {
            }
            try {
                muxer?.release()
            } catch (_: Exception) {
            }
            partsRoot.deleteRecursively()
            throw e
        } finally {
            try {
                extractor.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun createMuxer(
        outFile: File,
        trackFormats: Map<Int, MediaFormat>,
        outTrackMap: MutableMap<Int, Int>,
        rotationDegrees: Int,
    ): MediaMuxer {
        val muxer = MediaMuxer(outFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        if (rotationDegrees != 0) {
            muxer.setOrientationHint(rotationDegrees)
        }
        for ((srcIdx, format) in trackFormats) {
            outTrackMap[srcIdx] = muxer.addTrack(format)
        }
        return muxer
    }

    private fun readRotationDegrees(inputPath: String): Int {
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(inputPath)
            retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
                ?.toIntOrNull() ?: 0
        } catch (_: Exception) {
            0
        } finally {
            try {
                retriever.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun mapExtractorFlagsToCodecFlags(sampleFlags: Int): Int {
        var flags = 0
        if ((sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0) {
            flags = flags or MediaCodec.BUFFER_FLAG_KEY_FRAME
        }
        return flags
    }
}
