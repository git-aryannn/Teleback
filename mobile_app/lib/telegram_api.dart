import 'dart:convert';
import 'dart:io';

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
    this.abortedByNetworkError = false,
  });

  final int uploaded;
  final int failed;
  final List<String> succeededFiles;
  final List<String> failedFiles;
  final String? lastError;
  final bool abortedByNetworkError;
}

class TelegramApiException implements Exception {
  const TelegramApiException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

class TelegramNetworkException implements Exception {
  const TelegramNetworkException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

class TelegramBotClient {
  static const int defaultCloudMaxGroupPayloadBytes = 45 * 1024 * 1024;
  static const int maxGroupItemCount = 10;

  TelegramBotClient({
    required String botToken,
    String baseUrl = 'https://api.telegram.org',
    Dio? dio,
    Duration retryBaseDelay = const Duration(seconds: 2),
  })  : _isCloudApi = _normalizeBaseUrl(baseUrl) == 'https://api.telegram.org',
        _retryBaseDelay = retryBaseDelay,
        _dio = dio ??
            Dio(
              BaseOptions(
                baseUrl:
                    '${_normalizeBaseUrl(baseUrl)}/bot${botToken.trim()}',
                connectTimeout: const Duration(seconds: 30),
                sendTimeout: const Duration(minutes: 5),
                receiveTimeout: const Duration(minutes: 5),
                validateStatus: (status) => status != null && status < 600,
              ),
            );

  final Dio _dio;
  final bool _isCloudApi;
  final Duration _retryBaseDelay;

  static String _normalizeBaseUrl(String baseUrl) =>
      baseUrl.trim().replaceAll(RegExp(r'/+$'), '');

  /// Splits [items] into sub-batches that fit within Telegram's per-album
  /// item limit and optional total payload byte limit.
  static List<List<UploadFileItem>> chunkItemsForUpload(
    List<UploadFileItem> items, {
    int maxItems = maxGroupItemCount,
    int? maxBytes,
  }) {
    if (items.isEmpty) return const [];
    final chunks = <List<UploadFileItem>>[];
    var current = <UploadFileItem>[];
    int currentBytes = 0;

    for (final item in items) {
      final itemBytes = item.fileSizeBytes;
      final exceedsCount = current.length >= maxItems;
      final exceedsBytes = maxBytes != null &&
          current.isNotEmpty &&
          currentBytes + itemBytes > maxBytes;
      if (exceedsCount || exceedsBytes) {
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
    int? maxGroupPayloadBytes,
    void Function(String status)? onStatus,
  }) async {
    if (items.isEmpty) {
      return const UploadBatchResponse(
        uploaded: 0,
        failed: 0,
        succeededFiles: [],
        failedFiles: [],
      );
    }

    final effectiveMaxBytes = maxGroupPayloadBytes ??
        (_isCloudApi ? defaultCloudMaxGroupPayloadBytes : null);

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

    final subGroups = <(List<UploadFileItem>, bool)>[
      for (final chunk
          in chunkItemsForUpload(mediaItems, maxBytes: effectiveMaxBytes))
        (chunk, false),
      for (final chunk
          in chunkItemsForUpload(docItems, maxBytes: effectiveMaxBytes))
        (chunk, true),
    ];

    for (int idx = 0; idx < subGroups.length; idx++) {
      if (idx > 0) {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      final (groupItems, asDocuments) = subGroups[idx];
      final res = await _uploadMediaGroupOrSingle(
        channelId: channelId,
        items: groupItems,
        asDocuments: asDocuments,
        onStatus: onStatus,
      );
      succeeded.addAll(res.succeededFiles);
      failed.addAll(res.failedFiles);
      lastError ??= res.lastError;
      if (res.abortedByNetworkError) {
        return UploadBatchResponse(
          uploaded: succeeded.length,
          failed: failed.length,
          succeededFiles: succeeded,
          failedFiles: failed,
          lastError: res.lastError ?? lastError,
          abortedByNetworkError: true,
        );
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

  Future<UploadBatchResponse> _uploadMediaGroupOrSingle({
    required int channelId,
    required List<UploadFileItem> items,
    required bool asDocuments,
    void Function(String status)? onStatus,
  }) async {
    if (items.length == 1) {
      final item = items.first;
      try {
        await _uploadSingle(
          channelId,
          item,
          forceDocument: asDocuments,
          onStatus: onStatus,
        );
        return UploadBatchResponse(
          uploaded: 1,
          failed: 0,
          succeededFiles: [item.filename],
          failedFiles: const [],
        );
      } on TelegramNetworkException catch (e) {
        return UploadBatchResponse(
          uploaded: 0,
          failed: 1,
          succeededFiles: const [],
          failedFiles: [item.filename],
          lastError: e.message,
          abortedByNetworkError: true,
        );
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
      await _postWithRetry(
        '/sendMediaGroup',
        onStatus: onStatus,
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
    } on TelegramNetworkException catch (e) {
      return UploadBatchResponse(
        uploaded: 0,
        failed: items.length,
        succeededFiles: const [],
        failedFiles: items.map((e) => e.filename).toList(),
        lastError: e.message,
        abortedByNetworkError: true,
      );
    } on TelegramApiException catch (e) {
      if (e.statusCode == 429) rethrow;
    }

    final succeeded = <String>[];
    final failed = <String>[];
    String? lastError;
    for (int i = 0; i < items.length; i++) {
      if (i > 0) {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
      final item = items[i];
      try {
        await _uploadSingle(
          channelId,
          item,
          forceDocument: asDocuments,
          onStatus: onStatus,
        );
        succeeded.add(item.filename);
      } on TelegramNetworkException catch (e) {
        failed.add(item.filename);
        return UploadBatchResponse(
          uploaded: succeeded.length,
          failed: failed.length,
          succeededFiles: succeeded,
          failedFiles: failed,
          lastError: e.message,
          abortedByNetworkError: true,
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
    void Function(String status)? onStatus,
  }) async {
    if (forceDocument) {
      await _uploadDocument(channelId, item, onStatus: onStatus);
      return;
    }

    final isVideo = item.isVideo;
    final endpoint = isVideo ? '/sendVideo' : '/sendPhoto';
    final field = isVideo ? 'video' : 'photo';

    try {
      await _postWithRetry(
        endpoint,
        onStatus: onStatus,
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
        await _uploadDocument(channelId, item, onStatus: onStatus);
        return;
      }
      rethrow;
    }
  }

  Future<void> _uploadDocument(
    int channelId,
    UploadFileItem item, {
    void Function(String status)? onStatus,
  }) async {
    await _postWithRetry(
      '/sendDocument',
      onStatus: onStatus,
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

  Future<Map<String, dynamic>> _postWithRetry(
    String endpoint, {
    required Future<FormData> Function() buildFormData,
    void Function(String status)? onStatus,
  }) async {
    const maxNetworkRetries = 3;
    const maxRateLimitRetries = 3;
    int networkFailures = 0;
    int rateLimitFailures = 0;

    while (true) {
      try {
        final formData = await buildFormData();
        final res =
            await _dio.post<Map<String, dynamic>>(endpoint, data: formData);
        final status = res.statusCode ?? 0;

        if (status == 502 || status == 503 || status == 504) {
          if (networkFailures < maxNetworkRetries) {
            networkFailures++;
            onStatus?.call(
              'Network/server unreachable (HTTP $status), retrying ($networkFailures/$maxNetworkRetries)...',
            );
            await Future<void>.delayed(
              _retryBaseDelay * (1 << (networkFailures - 1)),
            );
            continue;
          }
          throw TelegramNetworkException(
            'Telegram server temporarily unreachable (HTTP $status). Please check your connection and try again.',
          );
        }

        final body = res.data ?? {};
        if (body['ok'] == true) {
          return body;
        }

        final params = body['parameters'] as Map<String, dynamic>?;
        final retryAfter = params?['retry_after'];
        if ((res.statusCode == 429 || retryAfter != null) &&
            retryAfter != null) {
          if (rateLimitFailures < maxRateLimitRetries) {
            rateLimitFailures++;
            final waitSeconds = (retryAfter as num).toInt() + 2;
            onStatus?.call(
              'Telegram rate limit hit, waiting ${waitSeconds}s to retry...',
            );
            await Future<void>.delayed(Duration(seconds: waitSeconds));
            continue;
          }
          throw TelegramApiException(
            body['description'] as String? ?? 'Telegram rate limit exceeded',
            statusCode: 429,
          );
        }

        throw TelegramApiException(
          body['description'] as String? ?? 'Telegram API upload failed',
          statusCode: res.statusCode,
        );
      } on DioException catch (e) {
        if (isNetworkDioException(e)) {
          if (networkFailures < maxNetworkRetries) {
            networkFailures++;
            onStatus?.call(
              'Network issue, retrying upload ($networkFailures/$maxNetworkRetries)...',
            );
            await Future<void>.delayed(
              _retryBaseDelay * (1 << (networkFailures - 1)),
            );
            continue;
          }
          throw TelegramNetworkException(formatDioNetworkError(e), cause: e);
        }
        throw TelegramApiException(
          e.message ?? 'Telegram API request failed',
          statusCode: e.response?.statusCode,
        );
      } on SocketException catch (e) {
        if (networkFailures < maxNetworkRetries) {
          networkFailures++;
          onStatus?.call(
            'Network issue, retrying upload ($networkFailures/$maxNetworkRetries)...',
          );
          await Future<void>.delayed(
            _retryBaseDelay * (1 << (networkFailures - 1)),
          );
          continue;
        }
        throw TelegramNetworkException(
          'Network connection lost: ${e.message}',
          cause: e,
        );
      } on HttpException catch (e) {
        if (networkFailures < maxNetworkRetries) {
          networkFailures++;
          onStatus?.call(
            'Network issue, retrying upload ($networkFailures/$maxNetworkRetries)...',
          );
          await Future<void>.delayed(
            _retryBaseDelay * (1 << (networkFailures - 1)),
          );
          continue;
        }
        throw TelegramNetworkException(
          'Network HTTP error: ${e.message}',
          cause: e,
        );
      } on HandshakeException catch (e) {
        if (networkFailures < maxNetworkRetries) {
          networkFailures++;
          onStatus?.call(
            'Network issue, retrying upload ($networkFailures/$maxNetworkRetries)...',
          );
          await Future<void>.delayed(
            _retryBaseDelay * (1 << (networkFailures - 1)),
          );
          continue;
        }
        throw TelegramNetworkException(
          'Network SSL handshake failed: ${e.message}',
          cause: e,
        );
      }
    }
  }

  static bool isNetworkDioException(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.connectionError:
      case DioExceptionType.badCertificate:
        return true;
      case DioExceptionType.unknown:
        return e.error is SocketException ||
            e.error is HttpException ||
            e.error is HandshakeException ||
            e.error is TlsException ||
            e.response == null;
      case DioExceptionType.badResponse:
        final code = e.response?.statusCode;
        return code == 502 || code == 503 || code == 504;
      case DioExceptionType.cancel:
      default:
        return false;
    }
  }

  static String formatDioNetworkError(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
        return 'Network timeout while connecting to Telegram.';
      case DioExceptionType.sendTimeout:
        return 'Network timeout while uploading media to Telegram.';
      case DioExceptionType.receiveTimeout:
        return 'Network timeout waiting for Telegram response.';
      case DioExceptionType.connectionError:
        return 'No internet connection or unable to reach Telegram.';
      case DioExceptionType.badCertificate:
        return 'Secure connection to Telegram failed.';
      case DioExceptionType.badResponse:
        return 'Telegram server unreachable (HTTP ${e.response?.statusCode}).';
      case DioExceptionType.unknown:
      case DioExceptionType.cancel:
      default:
        if (e.error is SocketException) {
          final sock = e.error! as SocketException;
          return 'Network error: ${sock.message}';
        }
        return 'Network connection lost while uploading.';
    }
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
