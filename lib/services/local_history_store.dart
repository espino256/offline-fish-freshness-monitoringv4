import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/inspection_ai_evidence.dart';
import '../models/inspection_entry.dart';
import '../models/ph_measurement.dart';

/// Device-only copy of records the cloud did not accept (for example when the
/// account lacks the inspector role) so that saving always works.
class LocalHistoryStore {
  LocalHistoryStore({String? ownerUid, String? localOwnerId})
    : _scope = localOwnerId != null
          ? '.guest.${Uri.encodeComponent(localOwnerId)}'
          : ownerUid == null
          ? '.demo'
          : '.uid.${Uri.encodeComponent(ownerUid)}';
  final String _scope;
  String get _inspectionKey => 'aqua_sense.local_inspections.v2$_scope';
  String get _phKey => 'aqua_sense.local_ph.v2$_scope';
  static const maxRecords = 200;

  Future<List<Map<String, dynamic>>> _readList(String key) async {
    try {
      final store = await SharedPreferences.getInstance();
      final source = store.getString(key);
      if (source == null || source.isEmpty) return [];
      final decoded = jsonDecode(source);
      if (decoded is! List) return [];
      return [
        for (final item in decoded)
          if (item is Map) Map<String, dynamic>.from(item),
      ];
    } on Object {
      return [];
    }
  }

  Future<void> _writeList(String key, List<Map<String, dynamic>> rows) async {
    final store = await SharedPreferences.getInstance();
    if (!await store.setString(key, jsonEncode(rows))) {
      throw StateError('Local History could not be persisted.');
    }
  }

  Future<List<InspectionEntry>> loadInspections() async {
    final rows = await _readList(_inspectionKey);
    final out = <InspectionEntry>[];
    for (final row in rows) {
      try {
        out.add(InspectionEntry.fromLocalJson(row));
      } on FormatException {
        continue;
      }
    }
    return out;
  }

  Future<void> addInspection(InspectionEntry entry) async {
    final rows = await _readList(_inspectionKey);
    rows.insert(0, Map<String, dynamic>.from(entry.toJson()));
    await _writeList(_inspectionKey, rows);
  }

  Future<void> updateInspectionMetadata({
    required String id,
    required String fishId,
    required String humanNotes,
  }) async {
    final rows = await _readList(_inspectionKey);
    final index = rows.indexWhere((row) => row['id'] == id);
    if (index < 0) throw StateError('Inspection no longer exists.');
    final row = rows[index];
    row
      ..['fishId'] = fishId.trim()
      ..['notes'] = InspectionAiEvidence.mergeHumanNotes(
        row['notes'] as String?,
        humanNotes,
      );
    await _writeList(_inspectionKey, rows);
  }

  Future<void> deleteInspection(String id) async {
    final rows = await _readList(_inspectionKey);
    rows.removeWhere((row) => row['id'] == id);
    await _writeList(_inspectionKey, rows);
  }

  Future<List<PhMeasurementRecord>> loadMeasurements() async {
    final rows = await _readList(_phKey);
    final out = <PhMeasurementRecord>[];
    for (final row in rows) {
      try {
        out.add(PhMeasurementRecord.fromLocalJson(row));
      } on FormatException {
        continue;
      }
    }
    return out;
  }

  Future<void> addMeasurement(PhMeasurementRecord record) async {
    final rows = await _readList(_phKey);
    rows.insert(0, Map<String, dynamic>.from(record.toJson()));
    await _writeList(_phKey, rows);
  }

  Future<void> deleteMeasurement(String id) async {
    final rows = await _readList(_phKey);
    rows.removeWhere((row) => row['id'] == id);
    await _writeList(_phKey, rows);
  }

  Future<void> clearAll() async {
    final store = await SharedPreferences.getInstance();
    await store.remove(_inspectionKey);
    await store.remove(_phKey);
  }
}
