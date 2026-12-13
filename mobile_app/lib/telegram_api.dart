import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:http_parser/http_parser.dart';

class BotProfile {
  const BotProfile({
    required this.id,
    required this.username,
    this.firstName,
  });

  final int id;
  final String username;
  final String? firstName;

  factory BotProfile.fromJson(Map<String, dynamic> json) {
    return BotProfile(
      id: json['id'] as int,
      username: json['username'] as String,
      firstName: json['first_name'] as String?,
    );
  }
}

class PollUpdatesResult {
  const PollUpdatesResult({
    this.linkedUserId,
    this.linkedDisplayName,
    required this.addedChannels,
    required this.removedChannelIds,
    this.nextOffset,
  });

  final int? linkedUserId;
  final String? linkedDisplayName;
  final Map<int, String> addedChannels;
  final Set<int> removedChannelIds;
  final int? nextOffset;
}

class UploadFileItem {
  const UploadFileItem({
    required this.assetId,
    required this.filePath,
    required this.filename,
    required this.mimeType,
    this.fileSizeBytes = 0,
    this.caption,
  });

  final String assetId;
  final String filePath;
  final String filename;
  final String mimeType;
  final int fileSizeBytes;
  final String? caption;

  bool get isVideo => mimeType.startsWith('video/');

  bool get canUseSendPhoto {
    if (isVideo) return false;
    if (fileSizeBytes > 10 * 1024 * 1024) return false;
    const supportedPhotoMimes = {
      'image/jpeg',
      'image/jpg',
      'image/png',
      'image/gif',
      'image/bmp',
    };
    return supportedPhotoMimes.contains(mimeType.toLowerCase());
  }
}

class UploadBatchResponse {
  const UploadBatchResponse({
    required this.uploaded,
    required this.failed,
    required this.succeededFiles,
    required this.failedFiles,
    this.lastError,
  });

  final int uploaded;
  final int failed;
  final List<String> succeededFiles;
  final List<String> failedFiles;
  final String? lastError;
}

class TelegramApiException implements Exception {
  const TelegramApiException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

class NetworkUploadException implements Exception {
  const NetworkUploadException(
    this.message, {
    this.succeededFiles = const [],
  });

  final String message;
  final List<String> succeededFiles;

  @override
  String toString() => message;
}

class BackupCancelledException implements Exception {
  const BackupCancelledException({this.succeededFiles = const []});

  final List<String> succeededFiles;

  @override
  String toString() => 'Backup stopped by user';
}

class TelegramBotClient {
  TelegramBotClient({
    required String botToken,
    String baseUrl = 'https://api.telegram.org',
  }) : _dio = Dio(
          BaseOptions(
            baseUrl:
                '${baseUrl.trim().replaceAll(RegExp(r'/+$'), '')}/bot${botToken.trim()}',
            connectTimeout: const Duration(seconds: 30),
            sendTimeout: const Duration(minutes: 5),
            receiveTimeout: const Duration(minutes: 5),
            persistentConnection: false,
            validateStatus: (status) => status != null && status < 600,
          ),
        );

  final Dio _dio;

  static List<List<UploadFileItem>> chunkItemsForUpload(
    List<UploadFileItem> items, {
    int maxItems = 10,
    int maxTotalBytes = 25 * 1024 * 1024,
  }) {
    if (items.isEmpty) return const [];
    final chunks = <List<UploadFileItem>>[];
    var current = <UploadFileItem>[];
    var currentBytes = 0;

    for (final item in items) {
      final itemBytes = item.fileSizeBytes > 0 ? item.fileSizeBytes : 0;
      final wouldExceedCount = current.length >= maxItems;
      final wouldExceedBytes =
          current.isNotEmpty && (currentBytes + itemBytes) > maxTotalBytes;

      if (wouldExceedCount || wouldExceedBytes) {
        chunks.add(current);
        current = <UploadFileItem>[];
        currentBytes = 0;
      }

      current.add(item);
      currentBytes += itemBytes;
    }

    if (current.isNotEmpty) {
      chunks.add(current);
    }
    return chunks;
  }

  static String tgConnectDeepLink(String botUsername, String authToken) =>
      'tg://resolve?domain=$botUsername&start=$authToken';

  static String httpsConnectDeepLink(String botUsername, String authToken) =>
      'https://t.me/$botUsername?start=$authToken';

  static String tgAddChannelDeepLink(String botUsername) =>
      'tg://resolve?domain=$botUsername&startchannel&admin=post_messages+delete_messages';

  static String httpsAddChannelDeepLink(String botUsername) =>
      'https://t.me/$botUsername?startchannel&admin=post_messages+delete_messages';

  Future<BotProfile> getMe() async {
    final res = await _dio.get<Map<String, dynamic>>('/getMe');
    final body = res.data ?? {};
    if (body['ok'] != true) {
      throw TelegramApiException(
        body['description'] as String? ?? 'Invalid Bot Token',
        statusCode: res.statusCode,
      );
    }
    return BotProfile.fromJson(body['result'] as Map<String, dynamic>);
  }

  Future<void> deleteWebhook() async {
    await _dio.post<Map<String, dynamic>>(
      '/deleteWebhook',
      data: {'drop_pending_updates': false},
    );
  }

  Future<void> sendMessage(int chatId, String text) async {
    await _dio.post<Map<String, dynamic>>(
      '/sendMessage',
      data: {'chat_id': chatId, 'text': text},
    );
  }

  Future<PollUpdatesResult> pollUpdates({
    int? offset,
    required String expectedAuthToken,
    int? existingLinkedUserId,
  }) async {
    final query = <String, dynamic>{
      'timeout': 0,
      'allowed_updates': jsonEncode(['message', 'my_chat_member']),
    };
    if (offset != null) {
      query['offset'] = offset;
    }

    final res = await _dio.get<Map<String, dynamic>>(
      '/getUpdates',
      queryParameters: query,
    );
    final body = res.data ?? {};
    if (body['ok'] != true) {
      throw TelegramApiException(
        body['description'] as String? ?? 'Failed to poll updates',
        statusCode: res.statusCode,
      );
    }

    final updates = (body['result'] as List<dynamic>? ?? []);
    int? linkedUserId;
    String? linkedDisplayName;
    final addedChannels = <int, String>{};
    final removedChannelIds = <int>{};
    int? maxUpdateId;

    for (final raw in updates) {
      final update = raw as Map<String, dynamic>;
      final updateId = update['update_id'] as int?;
      if (updateId != null && (maxUpdateId == null || updateId > maxUpdateId)) {
        maxUpdateId = updateId;
      }

      final msg = update['message'] as Map<String, dynamic>?;
      if (msg != null) {
        final text = (msg['text'] as String? ?? '').trim();
        final sender = msg['from'] as Map<String, dynamic>?;
        if (text.startsWith('/start ') && sender != null) {
          final token = text.substring(7).trim();
          if (token == expectedAuthToken && sender['id'] is int) {
            linkedUserId = sender['id'] as int;
            linkedDisplayName = _formatUserDisplay(sender);
          }
        }
      }

      final memberEvent = update['my_chat_member'] as Map<String, dynamic>?;
      if (memberEvent != null) {
        final chat = memberEvent['chat'] as Map<String, dynamic>? ?? {};
        if (chat['type'] == 'channel' && chat['id'] is int) {
          final sender = memberEvent['from'] as Map<String, dynamic>? ?? {};
          final fromId = sender['id'] as int?;
          final activeUserId = linkedUserId ?? existingLinkedUserId;
          if (activeUserId != null && fromId == activeUserId) {
            final channelId = chat['id'] as int;
            final title = (chat['title'] as String?)?.trim();
            final newMember =
                memberEvent['new_chat_member'] as Map<String, dynamic>? ?? {};
            final status = newMember['status'] as String?;

            if (status == 'administrator') {
              addedChannels[channelId] = (title != null && title.isNotEmpty)
                  ? title
                  : 'Untitled Channel';
              removedChannelIds.remove(channelId);
            } else if (status == 'left' ||
                status == 'kicked' ||
                status == 'member' ||
                status == 'restricted') {
              removedChannelIds.add(channelId);
              addedChannels.remove(channelId);
            }
          }
        }
      }
    }

    return PollUpdatesResult(
      linkedUserId: linkedUserId,
      linkedDisplayName: linkedDisplayName,
      addedChannels: addedChannels,
      removedChannelIds: removedChannelIds,
      nextOffset: maxUpdateId != null ? maxUpdateId + 1 : null,
    );
  }

  Future<UploadBatchResponse> uploadBatch({
    required int channelId,
    required List<UploadFileItem> items,
    CancelToken? cancelToken,
  }) async {
    if (items.isEmpty) {
      return const UploadBatchResponse(
        uploaded: 0,
        failed: 0,
        succeededFiles: [],
        failedFiles: [],
      );
    }

    final mediaItems = <UploadFileItem>[];
    final docItems = <UploadFileItem>[];
    for (final item in items) {
      if (item.isVideo || item.canUseSendPhoto) {
        mediaItems.add(item);
      } else {
        docItems.add(item);
      }
    }

    final succeeded = <String>[];
    final failed = <String>[];
    String? lastError;

    try {
      if (mediaItems.isNotEmpty) {
        final res = await _uploadMediaGroupOrSingle(
          channelId: channelId,
          items: mediaItems,
          asDocuments: false,
          cancelToken: cancelToken,
        );
        succeeded.addAll(res.succeededFiles);
        failed.addAll(res.failedFiles);
        lastError ??= res.lastError;
      }

      if (docItems.isNotEmpty) {
        if (mediaItems.isNotEmpty) {
          if (cancelToken?.isCancelled ?? false) {
            throw const BackupCancelledException();
          }
          await Future<void>.delayed(const Duration(seconds: 2));
          if (cancelToken?.isCancelled ?? false) {
            throw const BackupCancelledException();
          }
        }
        final res = await _uploadMediaGroupOrSingle(
          channelId: channelId,
          items: docItems,
          asDocuments: true,
          cancelToken: cancelToken,
        );
        succeeded.addAll(res.succeededFiles);
        failed.addAll(res.failedFiles);
        lastError ??= res.lastError;
      }
    } on BackupCancelledException catch (e) {
      throw BackupCancelledException(
        succeededFiles: [...succeeded, ...e.succeededFiles],
      );
    } on NetworkUploadException catch (e) {
      throw NetworkUploadException(
        e.message,
        succeededFiles: [...succeeded, ...e.succeededFiles],
      );
    }

    return UploadBatchResponse(
      uploaded: succeeded.length,
      failed: failed.length,
      succeededFiles: succeeded,
      failedFiles: failed,
      lastError: lastError,
    );
  }

  Future<UploadBatchResponse> _uploadMediaGroupOrSingle({
    required int channelId,
    required List<UploadFileItem> items,
    required bool asDocuments,
    CancelToken? cancelToken,
  }) async {
    if (items.length == 1) {
      final item = items.first;
      try {
        await _uploadSingle(
          channelId,
          item,
          forceDocument: asDocuments,
          cancelToken: cancelToken,
        );
        return UploadBatchResponse(
          uploaded: 1,
          failed: 0,
          succeededFiles: [item.filename],
          failedFiles: const [],
        );
      } on BackupCancelledException {
        rethrow;
      } on NetworkUploadException {
        rethrow;
      } catch (e) {
        return UploadBatchResponse(
          uploaded: 0,
          failed: 1,
          succeededFiles: const [],
          failedFiles: [item.filename],
          lastError: e.toString(),
        );
      }
    }

    final mediaPayload = <Map<String, dynamic>>[];
    for (int i = 0; i < items.length; i++) {
      final item = items[i];
      if (asDocuments) {
        final entry = <String, dynamic>{
          'type': 'document',
          'media': 'attach://file$i',
        };
        if (item.caption != null && item.caption!.isNotEmpty) {
          entry['caption'] = item.caption;
        }
        mediaPayload.add(entry);
      } else {
        final isVideo = item.isVideo;
        final entry = <String, dynamic>{
          'type': isVideo ? 'video' : 'photo',
          'media': 'attach://file$i',
        };
        if (isVideo) {
          entry['supports_streaming'] = true;
        }
        if (item.caption != null && item.caption!.isNotEmpty) {
          entry['caption'] = item.caption;
        }
        mediaPayload.add(entry);
      }
    }

    try {
      await _postWithRateLimitRetry(
        '/sendMediaGroup',
        cancelToken: cancelToken,
        buildFormData: () async {
          final formData = FormData.fromMap({
            'chat_id': channelId.toString(),
            'media': jsonEncode(mediaPayload),
          });
          for (int i = 0; i < items.length; i++) {
            final item = items[i];
            formData.files.add(
              MapEntry(
                'file$i',
                await MultipartFile.fromFile(
                  item.filePath,
                  filename: item.filename,
                  contentType: MediaType.parse(item.mimeType),
                ),
              ),
            );
          }
          return formData;
        },
      );
      return UploadBatchResponse(
        uploaded: items.length,
        failed: 0,
        succeededFiles: items.map((e) => e.filename).toList(),
        failedFiles: const [],
      );
    } on BackupCancelledException {
      rethrow;
    } on NetworkUploadException {
      rethrow;
    } on TelegramApiException catch (e) {
      if (e.statusCode == 429) rethrow;
    }

    final succeeded = <String>[];
    final failed = <String>[];
    String? lastError;
    for (int i = 0; i < items.length; i++) {
      if (cancelToken?.isCancelled ?? false) {
        throw BackupCancelledException(succeededFiles: List.of(succeeded));
      }
      if (i > 0) {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (cancelToken?.isCancelled ?? false) {
          throw BackupCancelledException(succeededFiles: List.of(succeeded));
        }
      }
      final item = items[i];
      try {
        await _uploadSingle(
          channelId,
          item,
          forceDocument: asDocuments,
          cancelToken: cancelToken,
        );
        succeeded.add(item.filename);
      } on BackupCancelledException catch (e) {
        throw BackupCancelledException(
          succeededFiles: [...succeeded, ...e.succeededFiles],
        );
      } on NetworkUploadException catch (e) {
        throw NetworkUploadException(
          e.message,
          succeededFiles: [...succeeded, ...e.succeededFiles],
        );
      } catch (e) {
        failed.add(item.filename);
        lastError ??= e.toString();
      }
    }

    return UploadBatchResponse(
      uploaded: succeeded.length,
      failed: failed.length,
      succeededFiles: succeeded,
      failedFiles: failed,
      lastError: lastError,
    );
  }

  Future<void> _uploadSingle(
    int channelId,
    UploadFileItem item, {
    bool forceDocument = false,
    CancelToken? cancelToken,
  }) async {
    if (forceDocument) {
      await _uploadDocument(channelId, item, cancelToken: cancelToken);
      return;
    }

    final isVideo = item.isVideo;
    final endpoint = isVideo ? '/sendVideo' : '/sendPhoto';
    final field = isVideo ? 'video' : 'photo';

    try {
      await _postWithRateLimitRetry(
        endpoint,
        cancelToken: cancelToken,
        buildFormData: () async {
          final fields = <String, dynamic>{'chat_id': channelId.toString()};
          if (isVideo) {
            fields['supports_streaming'] = 'true';
          }
          if (item.caption != null && item.caption!.isNotEmpty) {
            fields['caption'] = item.caption!;
          }
          final formData = FormData.fromMap(fields);
          formData.files.add(
            MapEntry(
              field,
              await MultipartFile.fromFile(
                item.filePath,
                filename: item.filename,
                contentType: MediaType.parse(item.mimeType),
              ),
            ),
          );
          return formData;
        },
      );
    } on TelegramApiException catch (e) {
      if (!isVideo && e.statusCode != 429) {
        await _uploadDocument(channelId, item, cancelToken: cancelToken);
        return;
      }
      rethrow;
    }
  }

  Future<void> _uploadDocument(
    int channelId,
    UploadFileItem item, {
    CancelToken? cancelToken,
  }) async {
    await _postWithRateLimitRetry(
      '/sendDocument',
      cancelToken: cancelToken,
      buildFormData: () async {
        final fields = <String, dynamic>{'chat_id': channelId.toString()};
        if (item.caption != null && item.caption!.isNotEmpty) {
          fields['caption'] = item.caption!;
        }
        final formData = FormData.fromMap(fields);
        formData.files.add(
          MapEntry(
            'document',
            await MultipartFile.fromFile(
              item.filePath,
              filename: item.filename,
              contentType: MediaType.parse(item.mimeType),
            ),
          ),
        );
        return formData;
      },
    );
  }

  Future<Map<String, dynamic>> _postWithRateLimitRetry(
    String endpoint, {
    required Future<FormData> Function() buildFormData,
    CancelToken? cancelToken,
  }) async {
    const maxAttempts = 4;
    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      if (cancelToken?.isCancelled ?? false) {
        throw const BackupCancelledException();
      }
      try {
        final formData = await buildFormData();
        final res = await _dio.post<Map<String, dynamic>>(
          endpoint,
          data: formData,
          cancelToken: cancelToken,
          options: Options(
            persistentConnection: false,
            headers: const {'Connection': 'close'},
          ),
        );
        final statusCode = res.statusCode ?? 0;

        if (statusCode >= 500) {
          if (attempt < maxAttempts - 1) {
            await Future<void>.delayed(Duration(seconds: 3 * (1 << attempt)));
            continue;
          }
          throw NetworkUploadException(
            'Telegram server error (HTTP $statusCode)',
          );
        }

        final body = res.data ?? {};
        if (body['ok'] == true) {
          return body;
        }

        final params = body['parameters'] as Map<String, dynamic>?;
        final retryAfter = params?['retry_after'];
        if ((statusCode == 429 || retryAfter != null) && retryAfter != null) {
          if (attempt < maxAttempts - 1) {
            await Future<void>.delayed(
              Duration(seconds: (retryAfter as num).toInt() + 2),
            );
            continue;
          }
          throw NetworkUploadException(
            body['description'] as String? ?? 'Telegram rate limit exceeded',
          );
        }

        throw TelegramApiException(
          body['description'] as String? ?? 'Telegram API upload failed',
          statusCode: res.statusCode,
        );
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel ||
            (cancelToken?.isCancelled ?? false)) {
          throw const BackupCancelledException();
        }
        if (_isTransientNetworkError(e)) {
          if (attempt < maxAttempts - 1) {
            await Future<void>.delayed(Duration(seconds: 3 * (1 << attempt)));
            continue;
          }
          throw NetworkUploadException(
            e.message ?? e.error?.toString() ?? 'Network connection failed',
          );
        }
        rethrow;
      }
    }

    throw const NetworkUploadException('Upload failed after retries');
  }

  static bool _isTransientNetworkError(DioException e) {
    return switch (e.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout ||
      DioExceptionType.connectionError ||
      DioExceptionType.unknown =>
        true,
      DioExceptionType.badCertificate ||
      DioExceptionType.badResponse ||
      DioExceptionType.cancel =>
        false,
      _ => false,
    };
  }

  static String _formatUserDisplay(Map<String, dynamic> sender) {
    final id = sender['id'];
    final firstName = (sender['first_name'] as String?)?.trim();
    final username = (sender['username'] as String?)?.trim();
    if (firstName != null &&
        firstName.isNotEmpty &&
        username != null &&
        username.isNotEmpty) {
      return '$firstName (@$username)';
    }
    if (username != null && username.isNotEmpty) return '@$username';
    if (firstName != null && firstName.isNotEmpty) return firstName;
    return 'Telegram User #$id';
  }
}
