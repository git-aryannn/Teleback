import 'package:flutter_test/flutter_test.dart';
import 'package:teleback/db.dart';
import 'package:teleback/prefs.dart';
import 'package:teleback/telegram_api.dart';

void main() {
  test('UploadOrder round-trips through key', () {
    for (final order in UploadOrder.values) {
      expect(UploadOrder.fromKey(order.key), order);
    }
    expect(UploadOrder.fromKey('unknown'), UploadOrder.newestFirst);
  });

  test('BackupMode and AutoSyncInterval round-trip cleanly', () {
    for (final mode in BackupMode.values) {
      expect(BackupMode.fromKey(mode.key), mode);
    }
    expect(BackupMode.fromKey('unknown'), BackupMode.auto);

    for (final interval in AutoSyncInterval.values) {
      expect(AutoSyncInterval.fromKey(interval.key), interval);
      expect(interval.duration.inMinutes >= 15, true);
    }
    expect(AutoSyncInterval.daily.duration, const Duration(days: 1));
    expect(AutoSyncInterval.weekly.duration, const Duration(days: 7));
    expect(AutoSyncInterval.monthly.duration, const Duration(days: 30));
  });

  test('MediaFilter round-trips through dbValue', () {
    for (final filter in MediaFilter.values) {
      expect(MediaFilter.fromDb(filter.dbValue), filter);
    }
    expect(MediaFilter.fromDb('unknown'), MediaFilter.both);
  });

  test('SyncRule.fromMap preserves defaults and nullable fields', () {
    final rule = SyncRule.fromMap({
      'channel_id': -100123456,
      'title': 'Camera Backup',
      'album_id': 'album_1',
      'album_name': 'Camera',
      'media_type': 'videos',
      'enabled': 0,
    });
    expect(rule.channelId, -100123456);
    expect(rule.title, 'Camera Backup');
    expect(rule.albumId, 'album_1');
    expect(rule.albumName, 'Camera');
    expect(rule.mediaType, MediaFilter.videos);
    expect(rule.enabled, false);
  });

  test('TelegramBotClient builds tg:// and https:// deep links', () {
    expect(
      TelegramBotClient.tgConnectDeepLink('mybot', 'tok123'),
      'tg://resolve?domain=mybot&start=tok123',
    );
    expect(
      TelegramBotClient.httpsConnectDeepLink('mybot', 'tok123'),
      'https://t.me/mybot?start=tok123',
    );
    expect(
      TelegramBotClient.tgAddChannelDeepLink('mybot'),
      'tg://resolve?domain=mybot&startchannel&admin=post_messages+delete_messages',
    );
  });

  test('BotProfile parses Telegram getMe response', () {
    final profile = BotProfile.fromJson({
      'id': 987654,
      'username': 'teleback_local_bot',
      'first_name': 'Teleback',
    });
    expect(profile.id, 987654);
    expect(profile.username, 'teleback_local_bot');
    expect(profile.firstName, 'Teleback');
  });

  test('UploadFileItem classifies sendPhoto vs sendDocument vs video', () {
    const jpg = UploadFileItem(
      assetId: '1',
      filePath: '/tmp/a.jpg',
      filename: 'a.jpg',
      mimeType: 'image/jpeg',
      fileSizeBytes: 2 * 1024 * 1024,
    );
    const webp = UploadFileItem(
      assetId: '2',
      filePath: '/tmp/b.webp',
      filename: 'b.webp',
      mimeType: 'image/webp',
      fileSizeBytes: 500 * 1024,
    );
    const hugeJpg = UploadFileItem(
      assetId: '3',
      filePath: '/tmp/c.jpg',
      filename: 'c.jpg',
      mimeType: 'image/jpeg',
      fileSizeBytes: 12 * 1024 * 1024,
    );
    const mp4 = UploadFileItem(
      assetId: '4',
      filePath: '/tmp/d.mp4',
      filename: 'd.mp4',
      mimeType: 'video/mp4',
      fileSizeBytes: 8 * 1024 * 1024,
    );

    expect(jpg.canUseSendPhoto, true);
    expect(webp.canUseSendPhoto, false);
    expect(webp.isVideo, false);
    expect(hugeJpg.canUseSendPhoto, false);
    expect(mp4.isVideo, true);
    expect(mp4.canUseSendPhoto, false);
  });

  test('chunkItemsForUpload respects maxItems and maxTotalBytes', () {
    const items = [
      UploadFileItem(
        assetId: '1',
        filePath: '/tmp/1.mp4',
        filename: '1.mp4',
        mimeType: 'video/mp4',
        fileSizeBytes: 15 * 1024 * 1024,
      ),
      UploadFileItem(
        assetId: '2',
        filePath: '/tmp/2.mp4',
        filename: '2.mp4',
        mimeType: 'video/mp4',
        fileSizeBytes: 15 * 1024 * 1024,
      ),
      UploadFileItem(
        assetId: '3',
        filePath: '/tmp/3.jpg',
        filename: '3.jpg',
        mimeType: 'image/jpeg',
        fileSizeBytes: 2 * 1024 * 1024,
      ),
    ];

    final chunks = TelegramBotClient.chunkItemsForUpload(
      items,
      maxItems: 10,
      maxTotalBytes: 25 * 1024 * 1024,
    );
    expect(chunks.length, 2);
    expect(chunks[0].map((e) => e.assetId).toList(), ['1']);
    expect(chunks[1].map((e) => e.assetId).toList(), ['2', '3']);
  });

  test('upload interruption exceptions preserve partial succeededFiles', () {
    const netDefault = NetworkUploadException('reset');
    const netPartial = NetworkUploadException(
      'reset',
      succeededFiles: ['a.jpg', 'b.mp4'],
    );
    const cancelPartial = BackupCancelledException(
      succeededFiles: ['c.jpg'],
    );

    expect(netDefault.succeededFiles, isEmpty);
    expect(netPartial.succeededFiles, ['a.jpg', 'b.mp4']);
    expect(cancelPartial.succeededFiles, ['c.jpg']);
  });
}
