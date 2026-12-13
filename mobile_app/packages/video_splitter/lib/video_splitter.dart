import 'package:flutter/services.dart';

class VideoSplitter {
  static const MethodChannel _channel = MethodChannel(
    'com.teleback.video_splitter',
  );

  static Future<List<String>> splitVideo({
    required String inputPath,
    required int maxPartBytes,
  }) async {
    final result = await _channel.invokeListMethod<String>('splitVideo', {
      'inputPath': inputPath,
      'maxPartBytes': maxPartBytes,
    });
    return result ?? <String>[inputPath];
  }
}
