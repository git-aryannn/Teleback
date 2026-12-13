import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:teleback/sync_engine.dart';
import 'package:teleback/telegram_api.dart';

class _FakeHttpClientAdapter implements HttpClientAdapter {
  _FakeHttpClientAdapter(this.handler);

  final Future<ResponseBody> Function(
    RequestOptions options,
    String bodyText,
  ) handler;

  final List<String> requestedEndpoints = [];
  final List<String> requestBodies = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requestedEndpoints.add(options.path);
    final chunks = <int>[];
    if (requestStream != null) {
      await for (final chunk in requestStream) {
        chunks.addAll(chunk);
      }
    }
    final bodyText = utf8.decode(chunks, allowMalformed: true);
    requestBodies.add(bodyText);
    return handler(options, bodyText);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _jsonResponse(Map<String, dynamic> body, {int statusCode = 200}) {
  return ResponseBody.fromString(
    jsonEncode(body),
    statusCode,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('teleback_test_');
  });

  tearDown(() async {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<UploadFileItem> makeTempItem(
    String id,
    String filename,
    String mimeType, {
    int sizeBytes = 1024,
  }) async {
    final file = File('${tempDir.path}/$filename');
    await file.writeAsBytes(Uint8List(sizeBytes));
    return UploadFileItem(
      assetId: id,
      filePath: file.path,
      filename: filename,
      mimeType: mimeType,
      fileSizeBytes: sizeBytes,
    );
  }

  TelegramBotClient buildClient(_FakeHttpClientAdapter adapter) {
    final dio = Dio(
      BaseOptions(
        baseUrl: 'https://api.telegram.org/botTEST_TOKEN',
        validateStatus: (status) => status != null && status < 600,
      ),
    )..httpClientAdapter = adapter;
    return TelegramBotClient(
      botToken: 'TEST_TOKEN',
      dio: dio,
      retryBaseDelay: Duration.zero,
    );
  }

  test('chunkItemsForUpload respects item count and payload byte limits', () {
    final items = [
      const UploadFileItem(
        assetId: '1',
        filePath: '/tmp/1.jpg',
        filename: '1.jpg',
        mimeType: 'image/jpeg',
        fileSizeBytes: 20 * 1024 * 1024,
      ),
      const UploadFileItem(
        assetId: '2',
        filePath: '/tmp/2.mp4',
        filename: '2.mp4',
        mimeType: 'video/mp4',
        fileSizeBytes: 20 * 1024 * 1024,
      ),
      const UploadFileItem(
        assetId: '3',
        filePath: '/tmp/3.jpg',
        filename: '3.jpg',
        mimeType: 'image/jpeg',
        fileSizeBytes: 10 * 1024 * 1024,
      ),
    ];

    final chunks = TelegramBotClient.chunkItemsForUpload(
      items,
      maxBytes: 45 * 1024 * 1024,
    );
    expect(chunks.length, 2);
    expect(chunks[0].map((e) => e.filename), ['1.jpg', '2.mp4']);
    expect(chunks[1].map((e) => e.filename), ['3.jpg']);
  });

  test('uploadBatch sends both photos and videos in mixed mode', () async {
    final photo = await makeTempItem('1', 'pic.jpg', 'image/jpeg');
    final video = await makeTempItem('2', 'vid.mp4', 'video/mp4');

    final adapter = _FakeHttpClientAdapter((options, bodyText) async {
      expect(options.path, '/sendMediaGroup');
      expect(bodyText, contains('"type":"photo"'));
      expect(bodyText, contains('"type":"video"'));
      return _jsonResponse({'ok': true, 'result': []});
    });

    final client = buildClient(adapter);
    final res = await client.uploadBatch(
      channelId: -1001,
      items: [photo, video],
    );

    expect(res.abortedByNetworkError, false);
    expect(res.uploaded, 2);
    expect(res.succeededFiles, ['pic.jpg', 'vid.mp4']);
    expect(res.failedFiles, isEmpty);
  });

  test('uploadBatch retries transient network error and succeeds', () async {
    final photo = await makeTempItem('1', 'pic.jpg', 'image/jpeg');
    int attempts = 0;

    final adapter = _FakeHttpClientAdapter((options, bodyText) async {
      attempts++;
      if (attempts < 3) {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionTimeout,
          message: 'timed out',
        );
      }
      return _jsonResponse({'ok': true, 'result': {}});
    });

    final client = buildClient(adapter);
    final res = await client.uploadBatch(channelId: -1001, items: [photo]);

    expect(attempts, 3);
    expect(res.abortedByNetworkError, false);
    expect(res.uploaded, 1);
    expect(res.succeededFiles, ['pic.jpg']);
  });

  test(
    'uploadBatch stops after persistent network error without skipping to next media',
    () async {
      final photo1 = await makeTempItem('1', 'p1.jpg', 'image/jpeg');
      final photo2 = await makeTempItem('2', 'p2.jpg', 'image/jpeg');
      final photo3 = await makeTempItem('3', 'p3.jpg', 'image/jpeg');
      final webpDoc = await makeTempItem('4', 'p4.webp', 'image/webp');

      int p2Attempts = 0;
      final adapter = _FakeHttpClientAdapter((options, bodyText) async {
        if (options.path == '/sendMediaGroup') {
          return _jsonResponse(
            {'ok': false, 'description': 'Bad Request: group failed'},
            statusCode: 400,
          );
        }
        if (bodyText.contains('p1.jpg')) {
          return _jsonResponse({'ok': true, 'result': {}});
        }
        if (bodyText.contains('p2.jpg')) {
          p2Attempts++;
          throw DioException(
            requestOptions: options,
            type: DioExceptionType.connectionError,
            error: const SocketException('Network unreachable'),
          );
        }
        fail('Should not attempt p3.jpg or p4.webp after p2.jpg network error');
      });

      final client = buildClient(adapter);
      final res = await client.uploadBatch(
        channelId: -1001,
        items: [photo1, photo2, photo3, webpDoc],
      );

      expect(p2Attempts, 4); // 1 initial + 3 retries
      expect(res.abortedByNetworkError, true);
      expect(res.succeededFiles, ['p1.jpg']);
      expect(res.failedFiles, ['p2.jpg']);
      expect(res.lastError, isNotNull);
    },
  );

  test(
    'SyncEngine.uploadPreparedChunk saves succeeded items and stops on network error before large videos',
    () async {
      final markedIds = <String>[];
      bool largeVideoCalled = false;

      final summary = await SyncEngine.uploadPreparedChunk(
        items: const [
          UploadFileItem(
            assetId: 'a1',
            filePath: '/tmp/a1.jpg',
            filename: 'a1.jpg',
            mimeType: 'image/jpeg',
          ),
          UploadFileItem(
            assetId: 'a2',
            filePath: '/tmp/a2.mp4',
            filename: 'a2.mp4',
            mimeType: 'video/mp4',
          ),
        ],
        largeVideos: const [
          LargeVideoTask(
            assetId: 'v1',
            filePath: '/tmp/v1.mp4',
            baseName: 'v1.mp4',
          ),
        ],
        uploadBatch: (_) async => const UploadBatchResponse(
          uploaded: 1,
          failed: 1,
          succeededFiles: ['a1.jpg'],
          failedFiles: ['a2.mp4'],
          lastError: 'No internet connection or unable to reach Telegram.',
          abortedByNetworkError: true,
        ),
        markUploaded: (ids) async => markedIds.addAll(ids),
        uploadLargeVideo: (_) async {
          largeVideoCalled = true;
          return const SplitUploadOutcome(succeeded: true);
        },
      );

      expect(markedIds, ['a1']);
      expect(largeVideoCalled, false);
      expect(summary.stoppedByNetworkError, true);
      expect(summary.uploadedCount, 1);
      expect(summary.failedCount, 1);
      expect(summary.lastError, contains('No internet connection'));
    },
  );
}
