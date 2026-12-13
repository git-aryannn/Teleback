import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

enum MediaFilter {
  photos('photos', 'Only Photos'),
  videos('videos', 'Only Videos'),
  both('both', 'Both');

  const MediaFilter(this.dbValue, this.label);

  final String dbValue;
  final String label;

  static MediaFilter fromDb(String? value) {
    return MediaFilter.values.firstWhere(
      (e) => e.dbValue == value,
      orElse: () => MediaFilter.both,
    );
  }
}

class SyncRule {
  const SyncRule({
    required this.channelId,
    required this.title,
    this.albumId,
    this.albumName,
    this.mediaType = MediaFilter.both,
    this.enabled = true,
  });

  final int channelId;
  final String title;
  final String? albumId;
  final String? albumName;
  final MediaFilter mediaType;
  final bool enabled;

  factory SyncRule.fromMap(Map<String, Object?> map) {
    return SyncRule(
      channelId: map['channel_id']! as int,
      title: map['title']! as String,
      albumId: map['album_id'] as String?,
      albumName: map['album_name'] as String?,
      mediaType: MediaFilter.fromDb(map['media_type'] as String?),
      enabled: (map['enabled'] as int? ?? 1) == 1,
    );
  }
}

class RemoteChannelInfo {
  const RemoteChannelInfo({required this.channelId, required this.title});

  final int channelId;
  final String title;
}

class TelebackDb {
  TelebackDb._();

  static final TelebackDb instance = TelebackDb._();
  Database? _db;

  Future<Database> get database async {
    if (_db != null) return _db!;
    final dbDir = await getDatabasesPath();
    final dbPath = p.join(dbDir, 'teleback.db');
    _db = await openDatabase(
      dbPath,
      version: 1,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE sync_rules (
            channel_id INTEGER PRIMARY KEY,
            title TEXT NOT NULL,
            album_id TEXT,
            album_name TEXT,
            media_type TEXT NOT NULL DEFAULT 'both',
            enabled INTEGER NOT NULL DEFAULT 1
          )
        ''');
        await db.execute('''
          CREATE TABLE uploaded_assets (
            channel_id INTEGER NOT NULL,
            asset_id TEXT NOT NULL,
            uploaded_at INTEGER NOT NULL,
            PRIMARY KEY (channel_id, asset_id)
          )
        ''');
      },
    );
    return _db!;
  }

  Future<void> upsertChannel(int channelId, String title) async {
    final db = await database;
    final existing = await db.query(
      'sync_rules',
      columns: ['channel_id'],
      where: 'channel_id = ?',
      whereArgs: [channelId],
    );
    if (existing.isNotEmpty) {
      await db.update(
        'sync_rules',
        {'title': title},
        where: 'channel_id = ?',
        whereArgs: [channelId],
      );
    } else {
      await db.insert('sync_rules', {
        'channel_id': channelId,
        'title': title,
        'album_id': null,
        'album_name': null,
        'media_type': MediaFilter.both.dbValue,
        'enabled': 1,
      });
    }
  }

  Future<void> deleteChannel(int channelId) async {
    final db = await database;
    await db.delete(
      'sync_rules',
      where: 'channel_id = ?',
      whereArgs: [channelId],
    );
  }

  Future<void> clearAllChannels() async {
    final db = await database;
    await db.delete('sync_rules');
  }

  Future<void> syncRemoteChannels(
    List<RemoteChannelInfo> remoteChannels,
  ) async {
    final db = await database;
    await db.transaction((txn) async {
      final remoteIds = remoteChannels.map((c) => c.channelId).toSet();
      final existingRows = await txn.query(
        'sync_rules',
        columns: ['channel_id'],
      );
      final existingIds =
          existingRows.map((r) => r['channel_id']! as int).toSet();

      for (final id in existingIds.difference(remoteIds)) {
        await txn.delete(
          'sync_rules',
          where: 'channel_id = ?',
          whereArgs: [id],
        );
      }

      for (final channel in remoteChannels) {
        if (existingIds.contains(channel.channelId)) {
          await txn.update(
            'sync_rules',
            {'title': channel.title},
            where: 'channel_id = ?',
            whereArgs: [channel.channelId],
          );
        } else {
          await txn.insert('sync_rules', {
            'channel_id': channel.channelId,
            'title': channel.title,
            'album_id': null,
            'album_name': null,
            'media_type': MediaFilter.both.dbValue,
            'enabled': 1,
          });
        }
      }
    });
  }

  Future<List<SyncRule>> getAllRules() async {
    final db = await database;
    final rows = await db.query(
      'sync_rules',
      orderBy: 'title COLLATE NOCASE ASC',
    );
    return rows.map(SyncRule.fromMap).toList();
  }

  Future<List<SyncRule>> getActiveRules() async {
    final db = await database;
    final rows = await db.query(
      'sync_rules',
      where: 'enabled = 1 AND album_id IS NOT NULL',
    );
    return rows.map(SyncRule.fromMap).toList();
  }

  Future<void> updateRuleFolder(
    int channelId,
    String albumId,
    String albumName,
  ) async {
    final db = await database;
    await db.update(
      'sync_rules',
      {'album_id': albumId, 'album_name': albumName},
      where: 'channel_id = ?',
      whereArgs: [channelId],
    );
  }

  Future<void> updateRuleMediaType(int channelId, MediaFilter mediaType) async {
    final db = await database;
    await db.update(
      'sync_rules',
      {'media_type': mediaType.dbValue},
      where: 'channel_id = ?',
      whereArgs: [channelId],
    );
  }

  Future<void> updateRuleEnabled(int channelId, bool enabled) async {
    final db = await database;
    await db.update(
      'sync_rules',
      {'enabled': enabled ? 1 : 0},
      where: 'channel_id = ?',
      whereArgs: [channelId],
    );
  }

  Future<Set<String>> getUploadedAssetIds(int channelId) async {
    final db = await database;
    final rows = await db.query(
      'uploaded_assets',
      columns: ['asset_id'],
      where: 'channel_id = ?',
      whereArgs: [channelId],
    );
    return rows.map((r) => r['asset_id']! as String).toSet();
  }

  Future<Map<int, int>> getUploadedCountsByChannel() async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT channel_id, COUNT(*) AS cnt FROM uploaded_assets GROUP BY channel_id',
    );
    return {for (final r in rows) r['channel_id']! as int: (r['cnt']! as int)};
  }

  Future<void> markAssetsUploaded(int channelId, List<String> assetIds) async {
    if (assetIds.isEmpty) return;
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final batch = db.batch();
    for (final assetId in assetIds) {
      batch.insert(
          'uploaded_assets',
          {
            'channel_id': channelId,
            'asset_id': assetId,
            'uploaded_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
  }
}
