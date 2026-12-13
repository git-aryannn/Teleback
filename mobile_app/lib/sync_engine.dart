import 'dart:collection';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:photo_manager/photo_manager.dart';
import 'package:video_splitter/video_splitter.dart';
import 'package:workmanager/workmanager.dart';

import 'db.dart';
import 'prefs.dart';
import 'telegram_api.dart';

const String kSyncTaskName = 'teleback_periodic_sync';
const String kSyncUniqueWorkName = 'teleback_periodic_sync_work';

@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    WidgetsFlutterBinding.ensureInitialized();
    final summary = await SyncEngine.runSync(isBackground: true);
    return !summary.stoppedByNetworkError;
  });
}

class SyncSummary {
  const SyncSummary({
    required this.uploadedCount,
    required this.failedCount,
    this.skippedReason,
    this.lastError,
    this.stoppedByNetworkError = false,
  });

  final int uploadedCount;
  final int failedCount;
  final String? skippedReason;
  final String? lastError;
  final bool stoppedByNetworkError;
}

class SyncEngine {
  static const int maxBatchSize = 10;
  static const int _pageSize = 100;
  static const int _cloudVideoLimitBytes = 48 * 1024 * 1024;
  static const int _splitTargetBytes = 45 * 1024 * 1024;

  static FilterOptionGroup buildFilterOption({UploadOrder? uploadOrder}) {
    return FilterOptionGroup(
      imageOption: const FilterOption(
        sizeConstraint: SizeConstraint(ignoreSize: true),
      ),
      videoOption: const FilterOption(
        sizeConstraint: SizeConstraint(ignoreSize: true),
        durationConstraint: DurationConstraint(allowNullable: true),
      ),
      createTimeCond: DateTimeCond(
        min: DateTime.fromMillisecondsSinceEpoch(0),
        max: DateTime(2100),
        ignore: true,
      ),
      orders: uploadOrder == null
          ? const []
          : [
              OrderOption(
                type: OrderOptionType.createDate,
                asc: uploadOrder == UploadOrder.oldestFirst,
              ),
            ],
    );
  }

  static Future<void> initializeWorkmanager({required bool wifiOnly}) async {
    await Workmanager().initialize(callbackDispatcher);
    await schedulePeriodicSync(wifiOnly: wifiOnly);
  }

  static Future<void> schedulePeriodicSync({required bool wifiOnly}) async {
    await Workmanager().registerPeriodicTask(
      kSyncUniqueWorkName,
      kSyncTaskName,
      frequency: const Duration(minutes: 15),
      existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
      constraints: Constraints(
        networkType: wifiOnly ? NetworkType.unmetered : NetworkType.connected,
      ),
    );
  }

  static Future<SyncSummary> runSync({
    bool isBackground = false,
    void Function(String status)? onProgress,
  }) async {
    final prefs = await AppPrefs.load();
    final botToken = prefs.botToken;
    if (botToken == null || botToken.isEmpty || !prefs.isAccountLinked) {
      return const SyncSummary(
        uploadedCount: 0,
        failedCount: 0,
        skippedReason: 'Set up your Bot Token and link Telegram first.',
      );
    }

    if (isBackground) {
      await PhotoManager.setIgnorePermissionCheck(true);
    } else {
      final permission = await PhotoManager.requestPermissionExtend(
        requestOption: const PermissionRequestOption(
          androidPermission: AndroidPermission(
            type: RequestType.common,
            mediaLocation: false,
          ),
        ),
      );
      if (!permission.hasAccess) {
        return const SyncSummary(
          uploadedCount: 0,
          failedCount: 0,
          skippedReason: 'Gallery access permission is required.',
        );
      }
    }

    final db = TelebackDb.instance;
    final rules = await db.getActiveRules();
    if (rules.isEmpty) {
      return const SyncSummary(
        uploadedCount: 0,
        failedCount: 0,
        skippedReason: 'No enabled channels have a gallery folder assigned.',
      );
    }

    final uploadOrder = prefs.uploadOrder;
    final filterOption = buildFilterOption(uploadOrder: uploadOrder);
    final bool needsImages = rules.any(
      (r) => r.mediaType == MediaFilter.photos || r.mediaType == MediaFilter.both,
    );
    final bool needsVideos = rules.any(
      (r) => r.mediaType == MediaFilter.videos || r.mediaType == MediaFilter.both,
    );

    final imageAlbums = needsImages
        ? await PhotoManager.getAssetPathList(
            type: RequestType.image,
            filterOption: filterOption,
          )
        : const <AssetPathEntity>[];
    final videoAlbums = needsVideos
        ? await PhotoManager.getAssetPathList(
            type: RequestType.video,
            filterOption: filterOption,
          )
        : const <AssetPathEntity>[];

    final imageAlbumMap = {for (final album in imageAlbums) album.id: album};
    final videoAlbumMap = {for (final album in videoAlbums) album.id: album};

    final api = TelegramBotClient(
      botToken: botToken,
      baseUrl: prefs.tgApiBaseUrl,
    );
    final isCloudBotApi = prefs.tgApiBaseUrl == AppPrefs.defaultTgApiBaseUrl;
    int uploadedTotal = 0;
    int failedTotal = 0;
    String? lastError;

    for (int rIdx = 0; rIdx < rules.length; rIdx++) {
      final rule = rules[rIdx];
      final imageAlbum = (rule.mediaType == MediaFilter.photos ||
              rule.mediaType == MediaFilter.both)
          ? imageAlbumMap[rule.albumId]
          : null;
      final videoAlbum = (rule.mediaType == MediaFilter.videos ||
              rule.mediaType == MediaFilter.both)
          ? videoAlbumMap[rule.albumId]
          : null;
      if (imageAlbum == null && videoAlbum == null) continue;

      final albumLabel = imageAlbum?.name ?? videoAlbum?.name ?? rule.albumName ?? 'folder';
      onProgress?.call('Scanning "$albumLabel" for ${rule.title}...');
      final uploadedIds = await db.getUploadedAssetIds(rule.channelId);
      final pendingAssets = await _collectPendingAssets(
        imageAlbum: imageAlbum,
        videoAlbum: videoAlbum,
        mediaType: rule.mediaType,
        uploadedIds: uploadedIds,
        uploadOrder: uploadOrder,
      );

      if (pendingAssets.isEmpty) continue;

      for (int i = 0; i < pendingAssets.length; i += maxBatchSize) {
        final end = (i + maxBatchSize < pendingAssets.length)
            ? i + maxBatchSize
            : pendingAssets.length;
        final chunk = pendingAssets.sublist(i, end);

        onProgress?.call(
          'Uploading ${i + 1}–$end of ${pendingAssets.length} to ${rule.title}...',
        );

        final prepared = await _prepareBatch(
          chunk,
          splitVideosOverBytes: isCloudBotApi ? _cloudVideoLimitBytes : null,
        );
        failedTotal += prepared.missingCount;

        final batchResult = await uploadPreparedChunk(
          items: prepared.items,
          largeVideos: prepared.largeVideos,
          uploadBatch: (items) => api.uploadBatch(
            channelId: rule.channelId,
            items: items,
            onStatus: onProgress,
          ),
          markUploaded: (assetIds) =>
              db.markAssetsUploaded(rule.channelId, assetIds),
          uploadLargeVideo: (video) => _uploadSplitVideo(
            api: api,
            db: db,
            channelId: rule.channelId,
            video: video,
            onProgress: onProgress,
          ),
        );

        uploadedTotal += batchResult.uploadedCount;
        failedTotal += batchResult.failedCount;
        lastError ??= batchResult.lastError;

        if (batchResult.stoppedByNetworkError) {
          return SyncSummary(
            uploadedCount: uploadedTotal,
            failedCount: failedTotal,
            lastError: batchResult.lastError ?? lastError,
            stoppedByNetworkError: true,
          );
        }

        if (end < pendingAssets.length) {
          await Future<void>.delayed(const Duration(seconds: 3));
        }
      }

      if (rIdx < rules.length - 1) {
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }

    return SyncSummary(
      uploadedCount: uploadedTotal,
      failedCount: failedTotal,
      lastError: lastError,
    );
  }

  /// Uploads a prepared chunk's regular items and large split videos,
  /// stopping immediately (without advancing to remaining items) if a
  /// network error occurs after retries.
  static Future<SyncSummary> uploadPreparedChunk({
    required List<UploadFileItem> items,
    required List<LargeVideoTask> largeVideos,
    required Future<UploadBatchResponse> Function(List<UploadFileItem> items)
        uploadBatch,
    required Future<void> Function(List<String> assetIds) markUploaded,
    required Future<SplitUploadOutcome> Function(LargeVideoTask video)
        uploadLargeVideo,
  }) async {
    int uploaded = 0;
    int failed = 0;
    String? lastError;

    if (items.isNotEmpty) {
      try {
        final res = await uploadBatch(items);
        final succeededIds = _mapFilenamesToAssetIds(
          items,
          res.succeededFiles,
        );
        await markUploaded(succeededIds);
        uploaded += succeededIds.length;
        failed += res.failedFiles.length;
        lastError ??= res.lastError;
        if (res.abortedByNetworkError) {
          return SyncSummary(
            uploadedCount: uploaded,
            failedCount: failed,
            lastError: res.lastError ?? lastError,
            stoppedByNetworkError: true,
          );
        }
      } on TelegramNetworkException catch (e) {
        return SyncSummary(
          uploadedCount: uploaded,
          failedCount: failed + items.length,
          lastError: e.message,
          stoppedByNetworkError: true,
        );
      } on DioException catch (e) {
        if (TelegramBotClient.isNetworkDioException(e)) {
          return SyncSummary(
            uploadedCount: uploaded,
            failedCount: failed + items.length,
            lastError: TelegramBotClient.formatDioNetworkError(e),
            stoppedByNetworkError: true,
          );
        }
        failed += items.length;
        lastError ??= e.toString();
      } catch (e) {
        failed += items.length;
        lastError ??= e.toString();
      }
    }

    for (final largeVideo in largeVideos) {
      final outcome = await uploadLargeVideo(largeVideo);
      if (outcome.succeeded) {
        uploaded++;
      } else {
        failed++;
        lastError ??= outcome.error;
        if (outcome.abortedByNetworkError) {
          return SyncSummary(
            uploadedCount: uploaded,
            failedCount: failed,
            lastError: outcome.error ?? lastError,
            stoppedByNetworkError: true,
          );
        }
      }
    }

    return SyncSummary(
      uploadedCount: uploaded,
      failedCount: failed,
      lastError: lastError,
    );
  }

  static Future<List<AssetEntity>> _collectPendingAssets({
    required AssetPathEntity? imageAlbum,
    required AssetPathEntity? videoAlbum,
    required MediaFilter mediaType,
    required Set<String> uploadedIds,
    required UploadOrder uploadOrder,
  }) async {
    final pendingById = <String, AssetEntity>{};

    Future<void> collectFrom(AssetPathEntity? album, RequestType type) async {
      if (album == null) return;
      final total = await album.assetCountAsync;
      for (int page = 0; page * _pageSize < total; page++) {
        final assets = await album.getAssetListPaged(
          page: page,
          size: _pageSize,
          type: type,
        );
        if (assets.isEmpty) break;
        for (final asset in assets) {
          if (uploadedIds.contains(asset.id)) continue;
          if (_matchesFilter(asset.type, mediaType)) {
            pendingById.putIfAbsent(asset.id, () => asset);
          }
        }
      }
    }

    if (mediaType == MediaFilter.photos || mediaType == MediaFilter.both) {
      await collectFrom(imageAlbum, RequestType.image);
    }
    if (mediaType == MediaFilter.videos || mediaType == MediaFilter.both) {
      await collectFrom(videoAlbum, RequestType.video);
    }

    final pending = pendingById.values.toList();
    pending.sort((a, b) {
      final cmp = uploadOrder == UploadOrder.oldestFirst
          ? a.createDateTime.compareTo(b.createDateTime)
          : b.createDateTime.compareTo(a.createDateTime);
      if (cmp != 0) return cmp;
      return uploadOrder == UploadOrder.oldestFirst
          ? a.id.compareTo(b.id)
          : b.id.compareTo(a.id);
    });
    return pending;
  }

  static bool _matchesFilter(AssetType type, MediaFilter filter) {
    return switch (filter) {
      MediaFilter.photos => type == AssetType.image,
      MediaFilter.videos => type == AssetType.video,
      MediaFilter.both => type == AssetType.image || type == AssetType.video,
    };
  }

  static Future<_PreparedBatch> _prepareBatch(
    List<AssetEntity> chunk, {
    int? splitVideosOverBytes,
  }) async {
    final items = <UploadFileItem>[];
    final largeVideos = <LargeVideoTask>[];
    int missing = 0;

    for (final asset in chunk) {
      File? file;
      try {
        file = await asset.originFile ?? await asset.file;
      } catch (_) {
        try {
          file = await asset.file;
        } catch (_) {
          file = null;
        }
      }
      if (file == null || !file.existsSync()) {
        missing++;
        continue;
      }

      final fallbackMime =
          asset.type == AssetType.video ? 'video/mp4' : 'image/jpeg';
      final mimeType = lookupMimeType(file.path) ?? fallbackMime;
      final baseName = p.basename(file.path);
      final safeName = baseName.isNotEmpty ? baseName : '${asset.id}.bin';
      final fileSizeBytes = await file.length();

      if (asset.type == AssetType.video &&
          splitVideosOverBytes != null &&
          fileSizeBytes > splitVideosOverBytes) {
        largeVideos.add(
          LargeVideoTask(
            assetId: asset.id,
            filePath: file.path,
            baseName: safeName,
          ),
        );
        continue;
      }

      items.add(
        UploadFileItem(
          assetId: asset.id,
          filePath: file.path,
          filename: safeName,
          mimeType: mimeType,
          fileSizeBytes: fileSizeBytes,
        ),
      );
    }

    return _PreparedBatch(
      items: items,
      largeVideos: largeVideos,
      missingCount: missing,
    );
  }

  static Future<SplitUploadOutcome> _uploadSplitVideo({
    required TelegramBotClient api,
    required TelebackDb db,
    required int channelId,
    required LargeVideoTask video,
    void Function(String status)? onProgress,
  }) async {
    List<String> partPaths = const [];
    try {
      onProgress?.call('Splitting large video ${video.baseName}...');
      partPaths = await VideoSplitter.splitVideo(
        inputPath: video.filePath,
        maxPartBytes: _splitTargetBytes,
      );
      if (partPaths.isEmpty) {
        return const SplitUploadOutcome(
          succeeded: false,
          error: 'Video splitter returned no parts.',
        );
      }

      final totalParts = partPaths.length;
      final partItems = <UploadFileItem>[];
      for (int idx = 0; idx < totalParts; idx++) {
        final partFile = File(partPaths[idx]);
        final partSize = partFile.existsSync() ? await partFile.length() : 0;
        final partLabel =
            totalParts > 1 ? ' (Part ${idx + 1}/$totalParts)' : '';
        partItems.add(
          UploadFileItem(
            assetId: video.assetId,
            filePath: partPaths[idx],
            filename: totalParts > 1
                ? 'part_${idx + 1}_of_${totalParts}_${video.baseName}'
                : video.baseName,
            mimeType: 'video/mp4',
            fileSizeBytes: partSize,
            caption: totalParts > 1 ? '${video.baseName}$partLabel' : null,
          ),
        );
      }

      int totalSucceeded = 0;
      String? firstError;
      for (int i = 0; i < partItems.length; i += maxBatchSize) {
        final end = (i + maxBatchSize < partItems.length)
            ? i + maxBatchSize
            : partItems.length;
        final batch = partItems.sublist(i, end);
        onProgress?.call(
          'Uploading ${video.baseName} parts ${i + 1}–$end/$totalParts...',
        );
        final res = await api.uploadBatch(
          channelId: channelId,
          items: batch,
          onStatus: onProgress,
        );
        totalSucceeded += res.succeededFiles.length;
        firstError ??= res.lastError;
        if (res.abortedByNetworkError) {
          return SplitUploadOutcome(
            succeeded: false,
            abortedByNetworkError: true,
            error: res.lastError ??
                firstError ??
                'Network connection error while uploading video parts.',
          );
        }
        if (end < partItems.length) {
          await Future<void>.delayed(const Duration(seconds: 3));
        }
      }

      if (totalSucceeded == partItems.length) {
        await db.markAssetsUploaded(channelId, [video.assetId]);
        return const SplitUploadOutcome(succeeded: true);
      }
      return SplitUploadOutcome(
        succeeded: false,
        error: firstError ?? 'Some split video parts failed to upload.',
      );
    } on TelegramNetworkException catch (e) {
      return SplitUploadOutcome(
        succeeded: false,
        abortedByNetworkError: true,
        error: e.message,
      );
    } on DioException catch (e) {
      if (TelegramBotClient.isNetworkDioException(e)) {
        return SplitUploadOutcome(
          succeeded: false,
          abortedByNetworkError: true,
          error: TelegramBotClient.formatDioNetworkError(e),
        );
      }
      return SplitUploadOutcome(succeeded: false, error: e.toString());
    } catch (e) {
      return SplitUploadOutcome(succeeded: false, error: e.toString());
    } finally {
      if (partPaths.isNotEmpty && partPaths.first != video.filePath) {
        try {
          final tempDir = Directory(p.dirname(partPaths.first));
          if (tempDir.existsSync()) {
            await tempDir.delete(recursive: true);
          }
        } catch (_) {}
      }
    }
  }

  static List<String> _mapFilenamesToAssetIds(
    List<UploadFileItem> items,
    List<String> succeededFiles,
  ) {
    final queues = <String, Queue<String>>{};
    for (final item in items) {
      queues.putIfAbsent(item.filename, Queue<String>.new).add(item.assetId);
    }

    final resolved = <String>[];
    for (final name in succeededFiles) {
      final q = queues[name];
      if (q != null && q.isNotEmpty) {
        resolved.add(q.removeFirst());
      }
    }
    return resolved;
  }
}

class _PreparedBatch {
  const _PreparedBatch({
    required this.items,
    required this.largeVideos,
    required this.missingCount,
  });

  final List<UploadFileItem> items;
  final List<LargeVideoTask> largeVideos;
  final int missingCount;
}

class LargeVideoTask {
  const LargeVideoTask({
    required this.assetId,
    required this.filePath,
    required this.baseName,
  });

  final String assetId;
  final String filePath;
  final String baseName;
}

class SplitUploadOutcome {
  const SplitUploadOutcome({
    required this.succeeded,
    this.abortedByNetworkError = false,
    this.error,
  });

  final bool succeeded;
  final bool abortedByNetworkError;
  final String? error;
}
