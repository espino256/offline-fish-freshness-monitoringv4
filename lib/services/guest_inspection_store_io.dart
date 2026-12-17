import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../models/inspection_ai_evidence.dart';
import '../models/inspection_entry.dart';
import 'ble_sqlite_factory_stub.dart'
    if (dart.library.io) 'ble_sqlite_factory_io.dart'
    as ffi_factory;
import 'guest_inspection_store.dart';

const _maxImageBytes = 10 * 1024 * 1024;
const _maxOwnerStorageBytes = 512 * 1024 * 1024;
const _syncStates = {'local', 'uploading', 'failed', 'synced'};

GuestInspectionStore createGuestInspectionStore({
  String? databasePath,
  String? imageDirectory,
  DatabaseFactory? databaseFactory,
}) => GuestInspectionStoreIo(
  databasePath: databasePath,
  imageDirectory: imageDirectory,
  databaseFactory: databaseFactory,
);

class GuestInspectionStoreIo implements GuestInspectionStore {
  GuestInspectionStoreIo({
    String? databasePath,
    String? imageDirectory,
    DatabaseFactory? databaseFactory,
  }) : _databasePath = databasePath,
       _imageDirectory = imageDirectory,
       _databaseFactory = databaseFactory;

  final String? _databasePath;
  final String? _imageDirectory;
  final DatabaseFactory? _databaseFactory;
  Database? _database;
  Future<Database>? _opening;
  String? _resolvedImageDirectory;

  @override
  Future<GuestImageReference> stageImage({
    required String ownerId,
    required Uint8List bytes,
  }) async {
    _validateOwner(ownerId);
    if (bytes.isEmpty || bytes.length > _maxImageBytes) {
      throw FormatException('Choose an image no larger than 10 MiB.');
    }
    final database = await _open();
    final usage = await database.rawQuery(
      'SELECT COALESCE(SUM(size_bytes), 0) AS total FROM guest_images WHERE owner_id = ?',
      [ownerId],
    );
    final usedBytes = (usage.single['total']! as num).toInt();
    if (usedBytes + bytes.length > _maxOwnerStorageBytes) {
      throw StateError(
        'Guest image storage is full (512 MiB limit). Remove saved data only after it has synced.',
      );
    }

    final id = _newId();
    final contentType = _contentType(bytes);
    final relativePath = p.join(
      'profiles',
      ownerId,
      '$id.${_extension(contentType)}',
    );
    final path = _resolveImagePath(relativePath, ownerId);
    await Directory(p.dirname(path)).create(recursive: true);
    final file = File(path);
    await file.writeAsBytes(bytes, flush: true);

    try {
      await database.insert('guest_images', {
        'owner_id': ownerId,
        'image_id': id,
        'relative_path': relativePath,
        'thumbnail_relative_path': null,
        'sha256': sha256.convert(bytes).toString(),
        'size_bytes': bytes.length,
        'content_type': contentType,
        'created_at_ms': DateTime.now().toUtc().millisecondsSinceEpoch,
        'sync_state': 'local',
        'cloud_owner_uid': null,
        'cloud_object_path': null,
        'sync_error': null,
        'staged': 1,
      });
    } on Object {
      if (await file.exists()) await file.delete();
      rethrow;
    }
    return GuestImageReference(
      id: id,
      path: path,
      sha256: sha256.convert(bytes).toString(),
      sizeBytes: bytes.length,
      contentType: contentType,
    );
  }

  @override
  Future<void> discardStagedImage({
    required String ownerId,
    required String imageId,
  }) async {
    _validateOwner(ownerId);
    final db = await _open();
    final rows = await db.query(
      'guest_images',
      columns: ['relative_path'],
      where: 'owner_id = ? AND image_id = ? AND staged = 1',
      whereArgs: [ownerId, imageId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final path = _resolveImagePath(
      rows.single['relative_path']! as String,
      ownerId,
    );
    final file = File(path);
    if (await file.exists()) await file.delete();
    await db.delete(
      'guest_images',
      where: 'owner_id = ? AND image_id = ? AND staged = 1',
      whereArgs: [ownerId, imageId],
    );
  }

  @override
  Future<void> saveInspection({
    required String ownerId,
    required String imageId,
    required InspectionEntry entry,
    required List<double> probabilities,
    required Map<String, Object?> draftJson,
    Uint8List? thumbnailBytes,
  }) async {
    _validateOwner(ownerId);
    if (!_validProbabilities(probabilities)) {
      throw ArgumentError.value(
        probabilities,
        'probabilities',
        'Expected three finite probabilities summing to one.',
      );
    }
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(entry.id)) {
      throw ArgumentError.value(entry.id, 'entry.id');
    }
    if (thumbnailBytes != null &&
        (thumbnailBytes.isEmpty || thumbnailBytes.length > _maxImageBytes)) {
      throw ArgumentError.value(thumbnailBytes.length, 'thumbnailBytes');
    }

    final db = await _open();
    final imageRows = await db.query(
      'guest_images',
      columns: ['relative_path'],
      where: 'owner_id = ? AND image_id = ? AND staged = 1',
      whereArgs: [ownerId, imageId],
      limit: 1,
    );
    if (imageRows.isEmpty) {
      throw StateError(
        'The staged guest image is missing or belongs elsewhere.',
      );
    }

    String? thumbnailRelativePath;
    File? thumbnailFile;
    if (thumbnailBytes != null) {
      thumbnailRelativePath = p.join('profiles', ownerId, '$imageId.thumb.jpg');
      final thumbnailPath = _resolveImagePath(thumbnailRelativePath, ownerId);
      await Directory(p.dirname(thumbnailPath)).create(recursive: true);
      thumbnailFile = File(thumbnailPath);
      await thumbnailFile.writeAsBytes(thumbnailBytes, flush: true);
    }

    final recordJson = entry.toJson()
      ..remove('thumb')
      ..remove('localImagePath')
      ..remove('localThumbnailPath')
      ..remove('aiProbabilities');
    try {
      await db.transaction((txn) async {
        await txn.insert('guest_inspections', {
          'owner_id': ownerId,
          'inspection_id': entry.id,
          'image_id': imageId,
          'record_json': jsonEncode(recordJson),
          'draft_json': jsonEncode(draftJson),
          'probabilities_json': jsonEncode(probabilities),
          'created_at_ms': entry.timestamp.toUtc().millisecondsSinceEpoch,
          'sync_state': 'local',
          'sync_error': null,
          'deleted': 0,
        });
        await txn.update(
          'guest_images',
          {'thumbnail_relative_path': thumbnailRelativePath, 'staged': 0},
          where: 'owner_id = ? AND image_id = ? AND staged = 1',
          whereArgs: [ownerId, imageId],
        );
      });
    } on Object {
      if (thumbnailFile != null && await thumbnailFile.exists()) {
        await thumbnailFile.delete();
      }
      rethrow;
    }
  }

  @override
  Future<List<GuestInspectionRecord>> loadRecords({
    required String ownerId,
    bool includeDeleted = false,
  }) async {
    _validateOwner(ownerId);
    final db = await _open();
    final rows = await db.rawQuery(
      '''
      SELECT i.*, g.relative_path, g.thumbnail_relative_path,
             g.cloud_owner_uid, g.cloud_object_path
      FROM guest_inspections i
      LEFT JOIN guest_images g
        ON g.owner_id = i.owner_id AND g.image_id = i.image_id
      WHERE i.owner_id = ? ${includeDeleted ? '' : 'AND i.deleted = 0'}
      ORDER BY i.created_at_ms DESC, i.inspection_id DESC
    ''',
      [ownerId],
    );
    return rows.map(_recordFromRow).toList(growable: false);
  }

  @override
  Future<List<GuestInspectionRecord>> pendingSyncRecords({
    required String ownerId,
  }) async {
    _validateOwner(ownerId);
    final db = await _open();
    final rows = await db.rawQuery(
      '''
      SELECT i.*, g.relative_path, g.thumbnail_relative_path,
             g.cloud_owner_uid, g.cloud_object_path
      FROM guest_inspections i
      LEFT JOIN guest_images g
        ON g.owner_id = i.owner_id AND g.image_id = i.image_id
      WHERE i.owner_id = ? AND i.deleted = 0 AND i.sync_state != 'synced'
      ORDER BY i.created_at_ms ASC, i.inspection_id ASC
    ''',
      [ownerId],
    );
    return rows.map(_recordFromRow).toList(growable: false);
  }

  @override
  Future<void> updateInspectionMetadata({
    required String ownerId,
    required String inspectionId,
    required String fishId,
    required String humanNotes,
  }) async {
    _validateOwner(ownerId);
    if (!RegExp(r'^[A-Za-z0-9 _.-]{1,100}$').hasMatch(fishId.trim()) ||
        humanNotes.length > 1000) {
      throw ArgumentError('Inspection metadata is invalid.');
    }
    final db = await _open();
    await db.transaction((txn) async {
      final rows = await txn.query(
        'guest_inspections',
        columns: ['record_json', 'draft_json'],
        where: 'owner_id = ? AND inspection_id = ? AND deleted = 0',
        whereArgs: [ownerId, inspectionId],
        limit: 1,
      );
      if (rows.isEmpty) throw StateError('Inspection no longer exists.');
      final record = Map<String, dynamic>.from(
        jsonDecode(rows.single['record_json']! as String) as Map,
      );
      final notes = InspectionAiEvidence.mergeHumanNotes(
        record['notes'] as String?,
        humanNotes,
      );
      record
        ..['fishId'] = fishId.trim()
        ..['notes'] = notes;
      final draft =
          Map<String, dynamic>.from(
              jsonDecode(rows.single['draft_json']! as String) as Map,
            )
            ..['fishId'] = fishId.trim()
            ..['evidence'] = notes;
      await txn.update(
        'guest_inspections',
        {'record_json': jsonEncode(record), 'draft_json': jsonEncode(draft)},
        where: 'owner_id = ? AND inspection_id = ? AND deleted = 0',
        whereArgs: [ownerId, inspectionId],
      );
    });
  }

  @override
  Future<Uint8List?> readImage({
    required String ownerId,
    required String imageId,
  }) async {
    _validateOwner(ownerId);
    final rows = await (await _open()).query(
      'guest_images',
      columns: ['relative_path'],
      where: 'owner_id = ? AND image_id = ?',
      whereArgs: [ownerId, imageId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final file = File(
      _resolveImagePath(rows.single['relative_path']! as String, ownerId),
    );
    if (!await file.exists()) return null;
    return file.readAsBytes();
  }

  @override
  Future<void> markSyncState({
    required String ownerId,
    required String inspectionId,
    required String state,
    String? cloudOwnerUid,
    String? cloudObjectPath,
    String? error,
  }) async {
    _validateOwner(ownerId);
    if (!_syncStates.contains(state)) {
      throw ArgumentError.value(state, 'state');
    }
    await (await _open()).transaction((txn) async {
      final rows = await txn.query(
        'guest_inspections',
        columns: ['image_id'],
        where: 'owner_id = ? AND inspection_id = ?',
        whereArgs: [ownerId, inspectionId],
        limit: 1,
      );
      if (rows.isEmpty) throw StateError('Guest inspection no longer exists.');
      final imageId = rows.single['image_id']! as String;
      await txn.update(
        'guest_inspections',
        {'sync_state': state, 'sync_error': error},
        where: 'owner_id = ? AND inspection_id = ?',
        whereArgs: [ownerId, inspectionId],
      );
      await txn.update(
        'guest_images',
        {
          'sync_state': state,
          'cloud_owner_uid': cloudOwnerUid,
          'cloud_object_path': cloudObjectPath,
          'sync_error': error,
        },
        where: 'owner_id = ? AND image_id = ?',
        whereArgs: [ownerId, imageId],
      );
    });
  }

  @override
  Future<void> deleteInspection({
    required String ownerId,
    required String inspectionId,
  }) async {
    _validateOwner(ownerId);
    await (await _open()).update(
      'guest_inspections',
      {'deleted': 1},
      where: 'owner_id = ? AND inspection_id = ?',
      whereArgs: [ownerId, inspectionId],
    );
  }

  @override
  Future<void> clearSyncedHistory({required String ownerId}) async {
    _validateOwner(ownerId);
    final db = await _open();
    final images = await db.query(
      'guest_images',
      columns: ['image_id', 'relative_path', 'thumbnail_relative_path'],
      where: 'owner_id = ? AND sync_state = ?',
      whereArgs: [ownerId, 'synced'],
    );
    for (final image in images) {
      final imageId = image['image_id']! as String;
      await db.transaction((txn) async {
        await txn.delete(
          'guest_inspections',
          where: 'owner_id = ? AND image_id = ?',
          whereArgs: [ownerId, imageId],
        );
      });
      for (final relativePath in [
        image['relative_path'],
        image['thumbnail_relative_path'],
      ]) {
        if (relativePath is! String) continue;
        final file = File(_resolveImagePath(relativePath, ownerId));
        if (await file.exists()) await file.delete();
      }
      await db.delete(
        'guest_images',
        where: 'owner_id = ? AND image_id = ? AND sync_state = ?',
        whereArgs: [ownerId, imageId, 'synced'],
      );
    }
  }

  GuestInspectionRecord _recordFromRow(Map<String, Object?> row) {
    final record = Map<String, dynamic>.from(
      jsonDecode(row['record_json']! as String) as Map,
    );
    final probabilities =
        (jsonDecode(row['probabilities_json']! as String) as List)
            .map((value) => (value as num).toDouble())
            .toList();
    final ownerId = row['owner_id']! as String;
    final imagePath = row['relative_path'] as String?;
    if (imagePath == null) {
      record.remove('localImagePath');
    } else {
      record['localImagePath'] = _resolveImagePath(imagePath, ownerId);
    }
    final thumbnail = row['thumbnail_relative_path'] as String?;
    record['localThumbnailPath'] = thumbnail == null
        ? null
        : _resolveImagePath(thumbnail, ownerId);
    record['imageStoragePath'] = row['cloud_object_path'] as String?;
    record['ownerUid'] = row['cloud_owner_uid'] as String?;
    record['aiProbabilities'] = probabilities;
    record['syncStatus'] = switch (row['sync_state']) {
      'synced' => 'Synced to private cloud',
      'uploading' => 'Cloud sync is in progress',
      'failed' => 'Cloud sync failed: ${row['sync_error'] ?? 'retry required'}',
      _ => 'Saved locally — not uploaded',
    };
    return GuestInspectionRecord(
      entry: InspectionEntry.fromLocalJson(record),
      imageId: row['image_id']! as String,
      probabilities: List.unmodifiable(probabilities),
      draftJson: Map<String, dynamic>.from(
        jsonDecode(row['draft_json']! as String) as Map,
      ),
      syncStatus: row['sync_state']! as String,
      cloudOwnerUid: row['cloud_owner_uid'] as String?,
      cloudObjectPath: row['cloud_object_path'] as String?,
      syncError: row['sync_error'] as String?,
    );
  }

  Future<Database> _open() {
    if (_database != null) return Future.value(_database);
    return _opening ??= _openDatabase().catchError((Object error) {
      _opening = null;
      throw error;
    });
  }

  Future<Database> _openDatabase() async {
    final imageDirectory = _imageDirectory ?? await _defaultImageDirectory();
    await Directory(imageDirectory).create(recursive: true);
    _resolvedImageDirectory = p.normalize(p.absolute(imageDirectory));
    final databasePath = _databasePath ?? await _defaultDatabasePath();
    await Directory(p.dirname(databasePath)).create(recursive: true);
    final factory = _databaseFactory ?? _platformFactory();
    final db = await factory.openDatabase(
      databasePath,
      options: OpenDatabaseOptions(
        version: 1,
        onConfigure: (database) => database.execute('PRAGMA foreign_keys = ON'),
        onCreate: _createSchema,
      ),
    );
    _database = db;
    return db;
  }

  Future<String> _defaultDatabasePath() async {
    final directory = await getApplicationSupportDirectory();
    return p.join(directory.path, 'aquasense_guest_history_v1.db');
  }

  Future<String> _defaultImageDirectory() async {
    final directory = await getApplicationSupportDirectory();
    return p.join(directory.path, 'aquasense_guest_images');
  }

  DatabaseFactory _platformFactory() {
    if (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS) {
      return databaseFactory;
    }
    return ffi_factory.databaseFactoryForDesktop();
  }

  Future<void> _createSchema(Database database, int version) async {
    await database.execute('''
      CREATE TABLE guest_images (
        owner_id TEXT NOT NULL,
        image_id TEXT NOT NULL,
        relative_path TEXT NOT NULL,
        thumbnail_relative_path TEXT,
        sha256 TEXT NOT NULL,
        size_bytes INTEGER NOT NULL,
        content_type TEXT NOT NULL,
        created_at_ms INTEGER NOT NULL,
        sync_state TEXT NOT NULL,
        cloud_owner_uid TEXT,
        cloud_object_path TEXT,
        sync_error TEXT,
        staged INTEGER NOT NULL DEFAULT 1,
        PRIMARY KEY (owner_id, image_id)
      )
    ''');
    await database.execute('''
      CREATE TABLE guest_inspections (
        owner_id TEXT NOT NULL,
        inspection_id TEXT NOT NULL,
        image_id TEXT NOT NULL,
        record_json TEXT NOT NULL,
        draft_json TEXT NOT NULL,
        probabilities_json TEXT NOT NULL,
        created_at_ms INTEGER NOT NULL,
        sync_state TEXT NOT NULL,
        sync_error TEXT,
        deleted INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (owner_id, inspection_id),
        FOREIGN KEY (owner_id, image_id)
          REFERENCES guest_images (owner_id, image_id)
      )
    ''');
    await database.execute('''
      CREATE INDEX guest_inspections_owner_created_idx
      ON guest_inspections (owner_id, created_at_ms DESC)
    ''');
  }

  String _resolveImagePath(String relativePath, String ownerId) {
    final root = _resolvedImageDirectory;
    if (root == null) {
      throw StateError('Guest image storage is not initialized.');
    }
    final normalized = p.normalize(relativePath);
    final ownerPrefix = p.join('profiles', ownerId);
    if (!p.isWithin(ownerPrefix, normalized) ||
        p.isAbsolute(normalized) ||
        normalized.startsWith('..')) {
      throw StateError('Guest image path is invalid.');
    }
    final resolved = p.normalize(p.join(root, normalized));
    if (!p.isWithin(root, resolved)) {
      throw StateError('Guest image path escaped private storage.');
    }
    return resolved;
  }

  static void _validateOwner(String ownerId) {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(ownerId)) {
      throw ArgumentError.value(ownerId, 'ownerId', 'Invalid local owner ID.');
    }
  }

  static bool _validProbabilities(List<double> values) =>
      values.length == 3 &&
      values.every((value) => value.isFinite && value >= 0 && value <= 1) &&
      (values.reduce((a, b) => a + b) - 1).abs() <= 1e-5;

  static String _contentType(Uint8List bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xff &&
        bytes[1] == 0xd8 &&
        bytes[2] == 0xff) {
      return 'image/jpeg';
    }
    if (bytes.length >= 8 &&
        const [
          137,
          80,
          78,
          71,
          13,
          10,
          26,
          10,
        ].asMap().entries.every((entry) => bytes[entry.key] == entry.value)) {
      return 'image/png';
    }
    if (bytes.length >= 12 &&
        String.fromCharCodes(bytes.sublist(0, 4)) == 'RIFF' &&
        String.fromCharCodes(bytes.sublist(8, 12)) == 'WEBP') {
      return 'image/webp';
    }
    return 'application/octet-stream';
  }

  static String _extension(String contentType) => switch (contentType) {
    'image/jpeg' => 'jpg',
    'image/png' => 'png',
    'image/webp' => 'webp',
    _ => 'bin',
  };

  static String _newId() {
    final random = Random.secure();
    return List<String>.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  @override
  Future<void> close() async {
    final database = _database;
    _database = null;
    _opening = null;
    await database?.close();
  }
}
