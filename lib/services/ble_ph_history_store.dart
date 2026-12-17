import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../models/ble_ph_reading.dart';
import 'ble_sqlite_factory_stub.dart'
    if (dart.library.io) 'ble_sqlite_factory_io.dart'
    as ffi_factory;

/// Local storage for continuous BLE sensor samples. This database is separate
/// from fish inspections and confirmed pH measurements.
class BlePhHistoryStore {
  BlePhHistoryStore({
    String? ownerUid,
    String? localOwnerId,
    String? databasePath,
    DatabaseFactory? databaseFactory,
  }) : _ownerScope = _scopeFor(ownerUid, localOwnerId),
       _databasePath = databasePath,
       _databaseFactory = databaseFactory;

  static const legacyKeyPrefix = 'aqua_sense.ble_ph_readings.v1';
  static const databaseFileName = 'aqua_sense_ble_ph_history_v1.db';
  static const defaultPageSize = 500;
  static const maxPageSize = 1000;

  final String _ownerScope;
  final String? _databasePath;
  final DatabaseFactory? _databaseFactory;
  Database? _database;
  Future<Database>? _opening;

  static String _scopeFor(String? uid, String? localOwnerId) =>
      localOwnerId != null
      ? '.guest.${Uri.encodeComponent(localOwnerId)}'
      : uid == null || uid.isEmpty
      ? '.unclaimed'
      : '.uid.${Uri.encodeComponent(uid)}';

  String get legacyPreferencesKey => '$legacyKeyPrefix$_ownerScope';

  /// Adds exactly once per owner and firmware measurement ID.
  Future<bool> add(BlePhReading reading) async {
    if (kIsWeb) return _addWeb(reading);
    final db = await _open();
    final inserted = await db.insert(
      'ble_ph_readings',
      _toRow(reading),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    return inserted != 0;
  }

  /// Loads a bounded page, newest reception time first.
  Future<List<BlePhReading>> load({
    int limit = defaultPageSize,
    int offset = 0,
  }) async {
    if (limit < 1 || limit > maxPageSize || offset < 0) {
      throw ArgumentError('BLE history page bounds are invalid.');
    }
    if (kIsWeb) return _loadWeb(limit: limit, offset: offset);
    final rows = await (await _open()).query(
      'ble_ph_readings',
      where: 'owner_scope = ?',
      whereArgs: [_ownerScope],
      orderBy: 'received_at_ms DESC, id DESC',
      limit: limit,
      offset: offset,
    );
    return rows.map(_fromRow).toList(growable: false);
  }

  Future<void> delete(String id) async {
    if (kIsWeb) {
      final prefs = await SharedPreferences.getInstance();
      final rows = await _readWebRows();
      await prefs.setString(
        legacyPreferencesKey,
        jsonEncode(
          rows.where((row) => row.id != id).map((row) => row.toJson()).toList(),
        ),
      );
      return;
    }
    await (await _open()).delete(
      'ble_ph_readings',
      where: 'owner_scope = ? AND id = ?',
      whereArgs: [_ownerScope, id],
    );
  }

  /// Clears only this owner's BLE samples. Other local and cloud history is
  /// stored elsewhere and is never touched here.
  Future<void> clear() async {
    if (kIsWeb) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(legacyPreferencesKey);
      return;
    }
    await (await _open()).delete(
      'ble_ph_readings',
      where: 'owner_scope = ?',
      whereArgs: [_ownerScope],
    );
  }

  Future<bool> _addWeb(BlePhReading reading) async {
    final prefs = await SharedPreferences.getInstance();
    final rows = await _readWebRows();
    if (rows.any((row) => row.id == reading.id)) return false;
    rows.insert(0, reading);
    await prefs.setString(
      legacyPreferencesKey,
      jsonEncode(rows.map((row) => row.toJson()).toList()),
    );
    return true;
  }

  Future<List<BlePhReading>> _loadWeb({
    required int limit,
    required int offset,
  }) async {
    final readings = await _readWebRows();
    return readings.skip(offset).take(limit).toList(growable: false);
  }

  Future<List<BlePhReading>> _readWebRows() async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = prefs.getString(legacyPreferencesKey);
    if (encoded == null) return const [];
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is! List) return const [];
      final readings = <BlePhReading>[];
      for (final item in decoded) {
        if (item is Map) {
          try {
            readings.add(
              BlePhReading.fromJson(Map<String, dynamic>.from(item)),
            );
          } on FormatException {
            // Ignore malformed web cache entries; they are not valid records.
          }
        }
      }
      return readings;
    } on FormatException {
      return const [];
    }
  }

  Future<Database> _open() {
    if (_database != null) return Future.value(_database);
    return _opening ??= _openDatabase().catchError((Object error) {
      _opening = null;
      throw error;
    });
  }

  Future<Database> _openDatabase() async {
    final factory = _databaseFactory ?? _platformFactory();
    final dbPath = _databasePath ?? await _defaultDatabasePath();
    final db = await factory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (database, version) async {
          await _createSchema(database);
        },
      ),
    );
    try {
      await _migrateLegacyPreferences(db);
    } on Object {
      await db.close();
      rethrow;
    }
    _database = db;
    return db;
  }

  Future<void> close() async {
    final database = _database;
    _database = null;
    _opening = null;
    await database?.close();
  }

  DatabaseFactory _platformFactory() {
    if (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS) {
      return databaseFactory;
    }
    // BLE desktop targets use SQLite FFI. The browser keeps the legacy local
    // preference backend because SQLite plugins do not support Flutter Web.
    return ffi_factory.databaseFactoryForDesktop();
  }

  Future<String> _defaultDatabasePath() async {
    final supportDirectory = await getApplicationSupportDirectory();
    return p.join(supportDirectory.path, databaseFileName);
  }

  static Future<void> _createSchema(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE ble_ph_readings (
        owner_scope TEXT NOT NULL,
        id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        ph REAL NOT NULL,
        received_at_ms INTEGER NOT NULL,
        measured_at_ms INTEGER,
        PRIMARY KEY (owner_scope, id)
      )
    ''');
    await db.execute('''
      CREATE INDEX ble_ph_owner_received_idx
      ON ble_ph_readings (owner_scope, received_at_ms DESC)
    ''');
  }

  Future<void> _migrateLegacyPreferences(Database db) async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = prefs.getString(legacyPreferencesKey);
    if (encoded == null) return;

    final List<dynamic> source;
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is! List) return;
      source = decoded;
    } on FormatException {
      return; // Keep an unreadable source intact for recovery.
    }

    final readings = <BlePhReading>[];
    try {
      for (final item in source) {
        if (item is! Map) throw const FormatException('Invalid legacy row.');
        readings.add(BlePhReading.fromJson(Map<String, dynamic>.from(item)));
      }
    } on FormatException {
      return; // Do not discard any legacy list containing an invalid row.
    }

    await db.transaction((txn) async {
      for (final reading in readings) {
        await txn.insert(
          'ble_ph_readings',
          _toRow(reading),
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      for (final reading in readings) {
        final match = await txn.query(
          'ble_ph_readings',
          columns: [
            'id',
            'device_id',
            'ph',
            'received_at_ms',
            'measured_at_ms',
          ],
          where: 'owner_scope = ? AND id = ?',
          whereArgs: [_ownerScope, reading.id],
          limit: 1,
        );
        if (match.isEmpty || !_matchesReading(match.single, reading)) {
          throw StateError('BLE history migration incomplete.');
        }
      }
    });
    await prefs.remove(legacyPreferencesKey);
  }

  Map<String, Object?> _toRow(BlePhReading reading) => {
    'owner_scope': _ownerScope,
    'id': reading.id,
    'device_id': reading.deviceId,
    'ph': reading.ph,
    'received_at_ms': reading.receivedAt.toUtc().millisecondsSinceEpoch,
    'measured_at_ms': reading.measuredAt?.toUtc().millisecondsSinceEpoch,
  };

  bool _matchesReading(Map<String, Object?> row, BlePhReading reading) =>
      row['id'] == reading.id &&
      row['device_id'] == reading.deviceId &&
      (row['ph'] as num?)?.toDouble() == reading.ph &&
      row['received_at_ms'] ==
          reading.receivedAt.toUtc().millisecondsSinceEpoch &&
      row['measured_at_ms'] ==
          reading.measuredAt?.toUtc().millisecondsSinceEpoch;

  BlePhReading _fromRow(Map<String, Object?> row) => BlePhReading(
    id: row['id']! as String,
    deviceId: row['device_id']! as String,
    ph: (row['ph']! as num).toDouble(),
    receivedAt: DateTime.fromMillisecondsSinceEpoch(
      row['received_at_ms']! as int,
      isUtc: true,
    ),
    measuredAt: row['measured_at_ms'] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            row['measured_at_ms']! as int,
            isUtc: true,
          ),
  );
}
