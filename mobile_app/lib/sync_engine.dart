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
    final prefs = await AppPrefs.load();
    if (prefs.backupMode == BackupMode.manual) {
      return true;
    }
    final summary = await SyncEngine.runSync(isBackground: true);
    return summary.networkError == null;
  });
}

class SyncSummary {
  const SyncSummary({
    required this.uploadedCount,
    required this.failedCount,
    this.skippedReason,
    this.lastError,
    this.networkError,
    this.cancelledByUser = false,
  });

  final int uploadedCount;
  final int failedCount;
  final String? skippedReason;
  final String? lastError;
  final String? networkError;
  final bool cancelledByUser;
}

class SyncEngine {
  static const int maxBatchSize = 10;
  static const int _pageSize = 100;
  static const int _cloudVideoLimitBytes = 48 * 1024 * 1024;
  static const int _splitTargetBytes = 25 * 1024 * 1024;
  static const int _maxCloudBatchBytes = 25 * 1024 * 1024;

  static bool _isRunning = false;
  static bool _stopRequested = false;
  static CancelToken? _activeCancelToken;

  static bool get isRunning => _isRunning;

  static void requestStop() {
    _stopRequested = true;
    if (_activeCancelToken != null && !_activeCancelToken!.isCancelled) {
      _activeCancelToken!.cancel('Stopped by user');
    }
  }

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

  static Future<void> initializeWorkmanager({
    required BackupMode mode,
    required AutoSyncInterval interval,
    required bool wifiOnly,
  }) async {
    await Workmanager().initialize(callbackDispatcher);
    await applyBackupSchedule(
      mode: mode,
      interval: interval,
      wifiOnly: wifiOnly,
    );
  }

  static Future<void> applyBackupSchedule({
    required BackupMode mode,
    required AutoSyncInterval interval,
    required bool wifiOnly,
  }) async {
    if (mode == BackupMode.manual) {
      await Workmanager().cancelByUniqueName(kSyncUniqueWorkName);
      return;
    }

    await Workmanager().registerPeriodicTask(
      kSyncUniqueWorkName,
      kSyncTaskName,
      frequency: interval.duration,
      existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
      constraints: Constraints(
        networkType: wifiOnly ? NetworkType.unmetered : NetworkType.connected,
      ),
    );
  }

  static Future<SyncSummary> runSync({
    bool isBackground = false,
    void Function(String status)? onProgress,
    VoidCallback? onBatchUploaded,
  }) async {
    if (_isRunning) {
      return const SyncSummary(
        uploadedCount: 0,
        failedCount: 0,
        skippedReason: 'A backup is already running.',
      );
    }

    _isRunning = true;
    _stopRequested = false;
    final cancelToken = CancelToken();
    _activeCancelToken = cancelToken;

    try {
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
        final permission = await PhotoManager.requestPermissionExtend();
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
      final albums = await PhotoManager.getAssetPathList(
        type: RequestType.common,
        filterOption: filterOption,
      );

      final api = TelegramBotClient(
        botToken: botToken,
        baseUrl: prefs.tgApiBaseUrl,
      );
      int uploadedTotal = 0;
      int failedTotal = 0;
      String? lastError;
      String? networkError;
      bool cancelledByUser = false;

      for (int rIdx = 0; rIdx < rules.length; rIdx++) {
        if (_stopRequested) {
          cancelledByUser = true;
          break;
        }

        final rule = rules[rIdx];
        final matchingAlbums = albums.where((album) {
          if (album.id == rule.albumId) return true;
          if (!album.isAll &&
              rule.albumName != null &&
              rule.albumName!.isNotEmpty &&
              album.name == rule.albumName) {
            return true;
          }
          return false;
        }).toList();
        if (matchingAlbums.isEmpty) continue;

        final label = rule.albumName ?? matchingAlbums.first.name;
        onProgress?.call('Scanning "$label" for ${rule.title}...');
        final uploadedIds = await db.getUploadedAssetIds(rule.channelId);
        final pendingAssets = await _collectPendingAssets(
          albums: matchingAlbums,
          mediaType: rule.mediaType,
          uploadedIds: uploadedIds,
          uploadOrder: uploadOrder,
        );

        if (pendingAssets.isEmpty) continue;

        for (int i = 0; i < pendingAssets.length; i += maxBatchSize) {
          if (_stopRequested) {
            cancelledByUser = true;
            break;
          }

          final end = (i + maxBatchSize < pendingAssets.length)
              ? i + maxBatchSize
              : pendingAssets.length;
          final chunk = pendingAssets.sublist(i, end);

          onProgress?.call(
            'Uploading ${i + 1}–$end of ${pendingAssets.length} to ${rule.title}...',
          );

          final isCloudBotApi =
              prefs.tgApiBaseUrl == AppPrefs.defaultTgApiBaseUrl;
          final prepared = await _prepareBatch(
            chunk,
            splitVideosOverBytes: isCloudBotApi ? _cloudVideoLimitBytes : null,
          );
          failedTotal += prepared.missingCount;

          try {
            if (prepared.items.isNotEmpty) {
              final subBatches = isCloudBotApi
                  ? TelegramBotClient.chunkItemsForUpload(
                      prepared.items,
                      maxItems: maxBatchSize,
                      maxTotalBytes: _maxCloudBatchBytes,
                    )
                  : [prepared.items];

              for (int bIdx = 0; bIdx < subBatches.length; bIdx++) {
                if (_stopRequested) {
                  cancelledByUser = true;
                  break;
                }
                final subBatch = subBatches[bIdx];
                try {
                  final res = await api.uploadBatch(
                    channelId: rule.channelId,
                    items: subBatch,
                    cancelToken: cancelToken,
                  );
                  uploadedTotal += await _recordUploadedFiles(
                    db: db,
                    channelId: rule.channelId,
                    items: subBatch,
                    succeededFiles: res.succeededFiles,
                    onBatchUploaded: onBatchUploaded,
                  );
                  failedTotal += res.failedFiles.length;
                  lastError ??= res.lastError;
                } on BackupCancelledException catch (e) {
                  uploadedTotal += await _recordUploadedFiles(
                    db: db,
                    channelId: rule.channelId,
                    items: subBatch,
                    succeededFiles: e.succeededFiles,
                    onBatchUploaded: onBatchUploaded,
                  );
                  rethrow;
                } on NetworkUploadException catch (e) {
                  uploadedTotal += await _recordUploadedFiles(
                    db: db,
                    channelId: rule.channelId,
                    items: subBatch,
                    succeededFiles: e.succeededFiles,
                    onBatchUploaded: onBatchUploaded,
                  );
                  rethrow;
                } catch (e) {
                  failedTotal += subBatch.length;
                  lastError ??= e.toString();
                }

                if (bIdx < subBatches.length - 1) {
                  await Future<void>.delayed(const Duration(seconds: 3));
                }
              }
            }

            for (final largeVideo in prepared.largeVideos) {
              if (_stopRequested) {
                cancelledByUser = true;
                break;
              }
              final outcome = await _uploadSplitVideo(
                api: api,
                db: db,
                channelId: rule.channelId,
                video: largeVideo,
                cancelToken: cancelToken,
                onProgress: onProgress,
              );
              if (outcome.succeeded) {
                uploadedTotal++;
                onBatchUploaded?.call();
              } else {
                failedTotal++;
                lastError ??= outcome.error;
              }
            }
          } on BackupCancelledException {
            cancelledByUser = true;
            break;
          } on NetworkUploadException catch (e) {
            networkError = e.message;
            break;
          }

          if (cancelledByUser || _stopRequested) {
            cancelledByUser = true;
            break;
          }

          if (end < pendingAssets.length) {
            await Future<void>.delayed(const Duration(seconds: 3));
          }
        }

        if (cancelledByUser || networkError != null) break;

        if (rIdx < rules.length - 1) {
          await Future<void>.delayed(const Duration(seconds: 3));
        }
      }

      if (networkError != null) {
        final prefix = isBackground
            ? 'Auto backup stopped due to a network error'
            : 'Backup stopped due to a network error';
        await prefs.setLastNetworkError(
          '$prefix after $uploadedTotal uploaded. Check internet & retry. ($networkError)',
        );
      } else if (!cancelledByUser) {
        await prefs.setLastNetworkError(null);
      }

      return SyncSummary(
        uploadedCount: uploadedTotal,
        failedCount: failedTotal,
        lastError: lastError,
        networkError: networkError,
        cancelledByUser: cancelledByUser,
      );
    } finally {
      _isRunning = false;
      _stopRequested = false;
      _activeCancelToken = null;
    }
  }

  static Future<List<AssetEntity>> _collectPendingAssets({
    required List<AssetPathEntity> albums,
    required MediaFilter mediaType,
    required Set<String> uploadedIds,
    required UploadOrder uploadOrder,
  }) async {
    final pending = <AssetEntity>[];
    final seenIds = <String>{};

    for (final album in albums) {
      final total = await album.assetCountAsync;
      for (int page = 0; page * _pageSize < total; page++) {
        final assets =
            await album.getAssetListPaged(page: page, size: _pageSize);
        if (assets.isEmpty) break;

        for (final asset in assets) {
          if (uploadedIds.contains(asset.id)) continue;
          if (!seenIds.add(asset.id)) continue;
          if (_matchesFilter(asset.type, mediaType)) {
            pending.add(asset);
          }
        }
      }
    }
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
    final largeVideos = <_LargeVideoTask>[];
    int missing = 0;

    for (final asset in chunk) {
      final File? file = await asset.originFile ?? await asset.file;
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
          _LargeVideoTask(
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

  static Future<_SplitUploadOutcome> _uploadSplitVideo({
    required TelegramBotClient api,
    required TelebackDb db,
    required int channelId,
    required _LargeVideoTask video,
    required CancelToken cancelToken,
    void Function(String status)? onProgress,
  }) async {
    List<String> partPaths = const [];
    try {
      onProgress?.call('Splitting large video ${video.baseName}...');
      partPaths = await VideoSplitter.splitVideo(
        inputPath: video.filePath,
        maxPartBytes: _splitTargetBytes,
      );
      if (cancelToken.isCancelled) {
        throw const BackupCancelledException();
      }
      if (partPaths.isEmpty) {
        return const _SplitUploadOutcome(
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
      for (int i = 0; i < partItems.length; i++) {
        if (cancelToken.isCancelled) {
          throw const BackupCancelledException();
        }
        onProgress?.call(
          'Uploading ${video.baseName} (Part ${i + 1}/$totalParts)...',
        );
        final res = await api.uploadBatch(
          channelId: channelId,
          items: [partItems[i]],
          cancelToken: cancelToken,
        );
        totalSucceeded += res.succeededFiles.length;
        firstError ??= res.lastError;
        if (i + 1 < partItems.length) {
          await Future<void>.delayed(const Duration(seconds: 3));
        }
      }

      if (totalSucceeded == partItems.length) {
        await db.markAssetsUploaded(channelId, [video.assetId]);
        return const _SplitUploadOutcome(succeeded: true);
      }
      return _SplitUploadOutcome(
        succeeded: false,
        error: firstError ?? 'Some split video parts failed to upload.',
      );
    } on BackupCancelledException {
      rethrow;
    } on NetworkUploadException {
      rethrow;
    } catch (e) {
      return _SplitUploadOutcome(succeeded: false, error: e.toString());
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

  static Future<int> _recordUploadedFiles({
    required TelebackDb db,
    required int channelId,
    required List<UploadFileItem> items,
    required List<String> succeededFiles,
    VoidCallback? onBatchUploaded,
  }) async {
    if (succeededFiles.isEmpty) return 0;
    final succeededIds = _mapFilenamesToAssetIds(items, succeededFiles);
    await db.markAssetsUploaded(channelId, succeededIds);
    if (succeededIds.isNotEmpty) {
      onBatchUploaded?.call();
    }
    return succeededIds.length;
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
  final List<_LargeVideoTask> largeVideos;
  final int missingCount;
}

class _LargeVideoTask {
  const _LargeVideoTask({
    required this.assetId,
    required this.filePath,
    required this.baseName,
  });

  final String assetId;
  final String filePath;
  final String baseName;
}

class _SplitUploadOutcome {
  const _SplitUploadOutcome({required this.succeeded, this.error});

  final bool succeeded;
  final String? error;
}
