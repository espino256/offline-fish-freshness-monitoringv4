import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:idb_shim/idb_browser.dart' as idb;
import 'package:sqflite/sqflite.dart' show DatabaseFactory;

import '../models/inspection_ai_evidence.dart';
import '../models/inspection_entry.dart';
import 'guest_inspection_store.dart';

const _databaseName = 'aquasense_guest_history_web_v1';
const _imagesStore = 'guest_images';
const _inspectionsStore = 'guest_inspections';
const _imageBytesStore = 'guest_image_bytes';
const _maxImageBytes = 10 * 1024 * 1024;
const _maxOwnerStorageBytes = 512 * 1024 * 1024;
const _syncStates = {'local', 'uploading', 'failed', 'synced'};

GuestInspectionStore createGuestInspectionStore({
  String? databasePath,
  String? imageDirectory,
  DatabaseFactory? databaseFactory,
}) => GuestInspectionStoreWeb();

class GuestInspectionStoreWeb implements GuestInspectionStore {
  idb.Database? _database;
  Future<idb.Database>? _opening;

  Future<idb.Database> _open() {
    final database = _database;
    if (database != null) return Future.value(database);
    return _opening ??= _openDatabase()
        .then((database) {
          _database = database;
          return database;
        })
        .catchError((Object error) {
          _opening = null;
          throw error;
        });
  }

  Future<idb.Database> _openDatabase() => idb.idbFactoryNative.open(
    _databaseName,
    version: 1,
    onUpgradeNeeded: (event) {
      event.database.createObjectStore(_imagesStore);
      event.database.createObjectStore(_inspectionsStore);
      event.database.createObjectStore(_imageBytesStore);
    },
  );

  @override
  Future<GuestImageReference> stageImage({
    required String ownerId,
    required Uint8List bytes,
  }) async {
    _validateOwner(ownerId);
    if (bytes.isEmpty || bytes.length > _maxImageBytes) {
      throw FormatException('Choose an image no larger than 10 MiB.');
    }

    final imageRows = await _rowsForOwner(_imagesStore, ownerId);
    final usedBytes = imageRows.fold<int>(
      0,
      (total, row) => total + (row['size_bytes']! as num).toInt(),
    );
    if (usedBytes + bytes.length > _maxOwnerStorageBytes) {
      throw StateError(
        'Guest image storage is full (512 MiB limit). Remove saved data only after it has synced.',
      );
    }

    final imageId = _newId();
    final contentType = _contentType(bytes);
    final key = _key(ownerId, imageId);
    final metadata = <String, Object?>{
      'owner_id': ownerId,
      'image_id': imageId,
      'sha256': sha256.convert(bytes).toString(),
      'size_bytes': bytes.length,
      'content_type': contentType,
      'created_at_ms': DateTime.now().toUtc().millisecondsSinceEpoch,
      'sync_state': 'local',
      'cloud_owner_uid': null,
      'cloud_object_path': null,
      'sync_error': null,
      'staged': true,
      'has_thumbnail': false,
    };
    final database = await _open();
    final transaction = database.transactionList([
      _imagesStore,
      _imageBytesStore,
    ], idb.idbModeReadWrite);
    await Future.wait([
      transaction.objectStore(_imagesStore).add(jsonEncode(metadata), key),
      transaction
          .objectStore(_imageBytesStore)
          .add(Uint8List.fromList(bytes), key),
    ]);
    await transaction.completed;

    return GuestImageReference(
      id: imageId,
      path: _imagePath(ownerId, imageId),
      sha256: metadata['sha256']! as String,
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
    _validateImageId(imageId);
    final key = _key(ownerId, imageId);
    final metadata = await _readRow(_imagesStore, key);
    if (metadata == null || metadata['staged'] != true) return;

    final database = await _open();
    final transaction = database.transactionList([
      _imagesStore,
      _imageBytesStore,
    ], idb.idbModeReadWrite);
    await Future.wait([
      transaction.objectStore(_imagesStore).delete(key),
      transaction.objectStore(_imageBytesStore).delete(key),
      transaction.objectStore(_imageBytesStore).delete(_thumbnailKey(key)),
    ]);
    await transaction.completed;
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
    _validateImageId(imageId);
    _validateInspectionId(entry.id);
    if (!_validProbabilities(probabilities)) {
      throw ArgumentError.value(
        probabilities,
        'probabilities',
        'Expected three finite probabilities summing to one.',
      );
    }
    if (thumbnailBytes != null &&
        (thumbnailBytes.isEmpty || thumbnailBytes.length > _maxImageBytes)) {
      throw ArgumentError.value(thumbnailBytes.length, 'thumbnailBytes');
    }

    final imageKey = _key(ownerId, imageId);
    final image = await _readRow(_imagesStore, imageKey);
    if (image == null || image['staged'] != true) {
      throw StateError(
        'The staged guest image is missing or belongs elsewhere.',
      );
    }

    final recordJson = entry.toJson()
      ..remove('thumb')
      ..remove('localImagePath')
      ..remove('localThumbnailPath')
      ..remove('aiProbabilities');
    final safeDraft = Map<String, Object?>.from(draftJson)
      ..remove('imageBytes')
      ..remove('thumb');
    final recordKey = _key(ownerId, entry.id);
    final inspection = <String, Object?>{
      'owner_id': ownerId,
      'inspection_id': entry.id,
      'image_id': imageId,
      'record_json': jsonEncode(recordJson),
      'draft_json': jsonEncode(safeDraft),
      'probabilities_json': jsonEncode(probabilities),
      'created_at_ms': entry.timestamp.toUtc().millisecondsSinceEpoch,
      'sync_state': 'local',
      'sync_error': null,
      'deleted': false,
    };
    image['staged'] = false;
    image['has_thumbnail'] = thumbnailBytes != null;

    final database = await _open();
    final transaction = database.transactionList([
      _imagesStore,
      _inspectionsStore,
      _imageBytesStore,
    ], idb.idbModeReadWrite);
    final requests = <Future<Object>>[
      transaction.objectStore(_imagesStore).put(jsonEncode(image), imageKey),
      transaction
          .objectStore(_inspectionsStore)
          .add(jsonEncode(inspection), recordKey),
    ];
    if (thumbnailBytes != null) {
      requests.add(
        transaction
            .objectStore(_imageBytesStore)
            .put(Uint8List.fromList(thumbnailBytes), _thumbnailKey(imageKey)),
      );
    }
    await Future.wait(requests);
    await transaction.completed;
  }

  @override
  Future<List<GuestInspectionRecord>> loadRecords({
    required String ownerId,
    bool includeDeleted = false,
  }) async {
    _validateOwner(ownerId);
    final inspections = await _rowsForOwner(_inspectionsStore, ownerId);
    final images = {
      for (final image in await _rowsForOwner(_imagesStore, ownerId))
        image['image_id']! as String: image,
    };
    final filtered = inspections.where(
      (row) => includeDeleted || row['deleted'] != true,
    );
    final rows = filtered.toList()
      ..sort((left, right) {
        final byTime = (right['created_at_ms']! as num).compareTo(
          left['created_at_ms']! as num,
        );
        if (byTime != 0) return byTime;
        return (right['inspection_id']! as String).compareTo(
          left['inspection_id']! as String,
        );
      });
    return [
      for (final row in rows)
        _recordFromRow(row, images[row['image_id']! as String]),
    ];
  }

  @override
  Future<List<GuestInspectionRecord>> pendingSyncRecords({
    required String ownerId,
  }) async {
    _validateOwner(ownerId);
    final inspections = await _rowsForOwner(_inspectionsStore, ownerId);
    final pending =
        inspections
            .where(
              (row) => row['deleted'] != true && row['sync_state'] != 'synced',
            )
            .toList()
          ..sort((left, right) {
            final byTime = (left['created_at_ms']! as num).compareTo(
              right['created_at_ms']! as num,
            );
            if (byTime != 0) return byTime;
            return (left['inspection_id']! as String).compareTo(
              right['inspection_id']! as String,
            );
          });
    final images = {
      for (final image in await _rowsForOwner(_imagesStore, ownerId))
        image['image_id']! as String: image,
    };
    return [
      for (final row in pending)
        _recordFromRow(row, images[row['image_id']! as String]),
    ];
  }

  @override
  Future<void> updateInspectionMetadata({
    required String ownerId,
    required String inspectionId,
    required String fishId,
    required String humanNotes,
  }) async {
    _validateOwner(ownerId);
    _validateInspectionId(inspectionId);
    if (!RegExp(r'^[A-Za-z0-9 _.-]{1,100}$').hasMatch(fishId.trim()) ||
        humanNotes.length > 1000) {
      throw ArgumentError('Inspection metadata is invalid.');
    }
    final key = _key(ownerId, inspectionId);
    final row = await _readRow(_inspectionsStore, key);
    if (row == null || row['deleted'] == true) {
      throw StateError('Inspection no longer exists.');
    }
    final record = Map<String, dynamic>.from(
      jsonDecode(row['record_json']! as String) as Map,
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
            jsonDecode(row['draft_json']! as String) as Map,
          )
          ..['fishId'] = fishId.trim()
          ..['evidence'] = notes;
    row
      ..['record_json'] = jsonEncode(record)
      ..['draft_json'] = jsonEncode(draft);
    final database = await _open();
    final transaction = database.transaction(
      _inspectionsStore,
      idb.idbModeReadWrite,
    );
    await transaction.objectStore(_inspectionsStore).put(jsonEncode(row), key);
    await transaction.completed;
  }

  @override
  Future<Uint8List?> readImage({
    required String ownerId,
    required String imageId,
  }) {
    _validateOwner(ownerId);
    _validateImageId(imageId);
    return _readImageBytes(ownerId, imageId);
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
    _validateInspectionId(inspectionId);
    if (!_syncStates.contains(state)) {
      throw ArgumentError.value(state, 'state');
    }
    final inspectionKey = _key(ownerId, inspectionId);
    final inspection = await _readRow(_inspectionsStore, inspectionKey);
    if (inspection == null) {
      throw StateError('Guest inspection no longer exists.');
    }
    final imageId = inspection['image_id']! as String;
    final imageKey = _key(ownerId, imageId);
    final image = await _readRow(_imagesStore, imageKey);
    if (image == null) throw StateError('Guest inspection image is missing.');

    inspection
      ..['sync_state'] = state
      ..['sync_error'] = error;
    image
      ..['sync_state'] = state
      ..['cloud_owner_uid'] = cloudOwnerUid
      ..['cloud_object_path'] = cloudObjectPath
      ..['sync_error'] = error;

    final database = await _open();
    final transaction = database.transactionList([
      _inspectionsStore,
      _imagesStore,
    ], idb.idbModeReadWrite);
    await Future.wait([
      transaction
          .objectStore(_inspectionsStore)
          .put(jsonEncode(inspection), inspectionKey),
      transaction.objectStore(_imagesStore).put(jsonEncode(image), imageKey),
    ]);
    await transaction.completed;
  }

  @override
  Future<void> deleteInspection({
    required String ownerId,
    required String inspectionId,
  }) async {
    _validateOwner(ownerId);
    _validateInspectionId(inspectionId);
    final key = _key(ownerId, inspectionId);
    final record = await _readRow(_inspectionsStore, key);
    if (record == null) return;
    record['deleted'] = true;
    final database = await _open();
    final transaction = database.transaction(
      _inspectionsStore,
      idb.idbModeReadWrite,
    );
    await transaction
        .objectStore(_inspectionsStore)
        .put(jsonEncode(record), key);
    await transaction.completed;
  }

  @override
  Future<void> clearSyncedHistory({required String ownerId}) async {
    _validateOwner(ownerId);
    final images = await _rowsForOwner(_imagesStore, ownerId);
    final inspections = await _rowsForOwner(_inspectionsStore, ownerId);
    for (final image in images.where((row) => row['sync_state'] == 'synced')) {
      final imageId = image['image_id']! as String;
      final references = inspections
          .where((row) => row['image_id'] == imageId)
          .toList(growable: false);
      if (references.any(
        (row) => row['deleted'] != true && row['sync_state'] != 'synced',
      )) {
        continue;
      }

      final imageKey = _key(ownerId, imageId);
      final database = await _open();
      final transaction = database.transactionList([
        _imagesStore,
        _inspectionsStore,
        _imageBytesStore,
      ], idb.idbModeReadWrite);
      final requests = <Future<void>>[
        transaction.objectStore(_imagesStore).delete(imageKey),
        transaction.objectStore(_imageBytesStore).delete(imageKey),
        transaction
            .objectStore(_imageBytesStore)
            .delete(_thumbnailKey(imageKey)),
        for (final row in references)
          transaction
              .objectStore(_inspectionsStore)
              .delete(_key(ownerId, row['inspection_id']! as String)),
      ];
      await Future.wait(requests);
      await transaction.completed;
    }
  }

  Future<List<Map<String, Object?>>> _rowsForOwner(
    String storeName,
    String ownerId,
  ) async {
    final database = await _open();
    final transaction = database.transaction(storeName, idb.idbModeReadOnly);
    final values = await transaction.objectStore(storeName).getAll();
    await transaction.completed;
    return [
      for (final value in values)
        if (_decodeRow(value)['owner_id'] == ownerId) _decodeRow(value),
    ];
  }

  Future<Map<String, Object?>?> _readRow(String storeName, String key) async {
    final database = await _open();
    final transaction = database.transaction(storeName, idb.idbModeReadOnly);
    final value = await transaction.objectStore(storeName).getObject(key);
    await transaction.completed;
    return value == null ? null : _decodeRow(value);
  }

  Future<Uint8List?> _readImageBytes(
    String ownerId,
    String imageId, {
    bool thumbnail = false,
  }) async {
    final database = await _open();
    final key = _key(ownerId, imageId);
    final transaction = database.transaction(
      _imageBytesStore,
      idb.idbModeReadOnly,
    );
    final value = await transaction
        .objectStore(_imageBytesStore)
        .getObject(thumbnail ? _thumbnailKey(key) : key);
    await transaction.completed;
    if (value == null) return null;
    if (value is Uint8List) return Uint8List.fromList(value);
    if (value is List<int>) return Uint8List.fromList(value);
    throw StateError('Stored guest image data is invalid.');
  }

  GuestInspectionRecord _recordFromRow(
    Map<String, Object?> row,
    Map<String, Object?>? image,
  ) {
    final record = Map<String, dynamic>.from(
      jsonDecode(row['record_json']! as String) as Map,
    );
    final ownerId = row['owner_id']! as String;
    final imageId = row['image_id']! as String;
    if (image == null) {
      record.remove('localImagePath');
      record['localThumbnailPath'] = null;
    } else {
      record['localImagePath'] = _imagePath(ownerId, imageId);
      record['localThumbnailPath'] = image['has_thumbnail'] == true
          ? _imagePath(ownerId, imageId, thumbnail: true)
          : null;
    }
    record['imageStoragePath'] = image?['cloud_object_path'] as String?;
    record['ownerUid'] = image?['cloud_owner_uid'] as String?;
    final probabilities =
        (jsonDecode(row['probabilities_json']! as String) as List)
            .map((value) => (value as num).toDouble())
            .toList(growable: false);
    record['aiProbabilities'] = probabilities;
    record['syncStatus'] = switch (row['sync_state']) {
      'synced' => 'Synced to private cloud',
      'uploading' => 'Cloud sync is in progress',
      'failed' => 'Cloud sync failed: ${row['sync_error'] ?? 'retry required'}',
      _ => 'Saved locally — not uploaded',
    };
    return GuestInspectionRecord(
      entry: InspectionEntry.fromLocalJson(record),
      imageId: imageId,
      probabilities: List.unmodifiable(probabilities),
      draftJson: Map<String, dynamic>.from(
        jsonDecode(row['draft_json']! as String) as Map,
      ),
      syncStatus: row['sync_state']! as String,
      cloudOwnerUid: image?['cloud_owner_uid'] as String?,
      cloudObjectPath: image?['cloud_object_path'] as String?,
      syncError: row['sync_error'] as String?,
    );
  }

  static Map<String, Object?> _decodeRow(Object value) {
    if (value is! String) {
      throw const FormatException('Guest IndexedDB record is invalid.');
    }
    final decoded = jsonDecode(value);
    if (decoded is! Map) {
      throw const FormatException('Guest IndexedDB record is invalid.');
    }
    return Map<String, Object?>.from(decoded);
  }

  static String _imagePath(
    String ownerId,
    String imageId, {
    bool thumbnail = false,
  }) => Uri(
    scheme: 'idb-image',
    pathSegments: [ownerId, imageId],
    queryParameters: thumbnail ? const {'variant': 'thumbnail'} : null,
  ).toString();

  static String _key(String ownerId, String id) => '$ownerId::$id';
  static String _thumbnailKey(String imageKey) => '$imageKey::thumbnail';

  static void _validateOwner(String ownerId) {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(ownerId)) {
      throw ArgumentError.value(ownerId, 'ownerId', 'Invalid local owner ID.');
    }
  }

  static void _validateImageId(String id) {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
      throw ArgumentError.value(id, 'imageId', 'Invalid local image ID.');
    }
  }

  static void _validateInspectionId(String id) {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
      throw ArgumentError.value(id, 'inspectionId');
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
    database?.close();
  }
}

Future<Uint8List?> readGuestImageFromIndexedDbPath(String path) async {
  final uri = Uri.tryParse(path);
  if (uri == null ||
      uri.scheme != 'idb-image' ||
      uri.pathSegments.length != 2) {
    return null;
  }
  final ownerId = uri.pathSegments[0];
  final imageId = uri.pathSegments[1];
  GuestInspectionStoreWeb._validateOwner(ownerId);
  GuestInspectionStoreWeb._validateImageId(imageId);
  final store = GuestInspectionStoreWeb();
  try {
    return await store._readImageBytes(
      ownerId,
      imageId,
      thumbnail: uri.queryParameters['variant'] == 'thumbnail',
    );
  } finally {
    await store.close();
  }
}
