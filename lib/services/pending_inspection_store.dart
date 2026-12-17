import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'cloud_history_service.dart';
import '../models/inspection_ai_evidence.dart';

/// One independently persisted item per owner/ID. No truncation, account
/// migration or automatic discard. Image bytes stay on this device only.
class PendingInspection {
  const PendingInspection(this.uid, this.id, this.draft, this.createdAt);
  final String uid, id;
  final InspectionDraft draft;
  final DateTime createdAt;
}

class PendingInspectionStore {
  static String _prefix(String uid) =>
      'aquasense.pending.v1.${Uri.encodeComponent(uid)}.';
  static String _key(String uid, String id) => '${_prefix(uid)}$id';

  Future<void> put(PendingInspection item) async {
    final prefs = await SharedPreferences.getInstance();
    final key = _key(item.uid, item.id);
    final encoded = jsonEncode({
      'uid': item.uid,
      'id': item.id,
      'createdAt': item.createdAt.millisecondsSinceEpoch,
      'draft': item.draft.toPendingJson(),
    });
    final existing = prefs.getString(key);
    if (existing != null && existing != encoded) {
      // Do not overwrite retry evidence with an edited draft at the same ID.
      final old = jsonDecode(existing) as Map;
      final previous = Map<String, dynamic>.from(old['draft'] as Map)
        ..remove('validationTime');
      final incoming = item.draft.toPendingJson()..remove('validationTime');
      if (jsonEncode(previous) != jsonEncode(incoming)) {
        throw StateError(
          'This inspection ID already has different pending evidence. Choose a new inspection.',
        );
      }
      return;
    }
    if (!await prefs.setString(key, encoded)) {
      throw StateError(
        'Could not persist the pending image. Free device storage and retry before closing the app.',
      );
    }
  }

  Future<List<PendingInspection>> load(String uid) async {
    final prefs = await SharedPreferences.getInstance();
    final items = <PendingInspection>[];
    for (final key in prefs.getKeys().where(
      (key) => key.startsWith(_prefix(uid)),
    )) {
      final row = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
      if (row['uid'] != uid || key != _key(uid, row['id'] as String)) {
        throw StateError(
          'Pending inspection ownership is invalid. Local data has been retained.',
        );
      }
      items.add(
        PendingInspection(
          uid,
          row['id'] as String,
          InspectionDraft.fromPendingJson(
            Map<String, dynamic>.from(row['draft'] as Map),
          ),
          DateTime.fromMillisecondsSinceEpoch(
            row['createdAt'] as int,
            isUtc: true,
          ),
        ),
      );
    }
    return items;
  }

  Future<void> updateMetadata({
    required String uid,
    required String id,
    required String fishId,
    required String humanNotes,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final key = _key(uid, id);
    final source = prefs.getString(key);
    if (source == null) {
      throw StateError('Pending inspection no longer exists.');
    }
    final row = Map<String, dynamic>.from(jsonDecode(source) as Map);
    final draft = Map<String, dynamic>.from(row['draft'] as Map);
    final evidence = InspectionAiEvidence.mergeHumanNotes(
      draft['evidence'] as String?,
      humanNotes,
    );
    draft
      ..['fishId'] = fishId.trim()
      ..['evidence'] = evidence;
    row['draft'] = draft;
    if (!await prefs.setString(key, jsonEncode(row))) {
      throw StateError('Pending inspection metadata could not be persisted.');
    }
  }

  Future<void> removeConfirmed(String uid, String id) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.remove(_key(uid, id))) {
      throw StateError('Cloud save confirmed; local retry cleanup is pending.');
    }
  }

  Future<void> remove(String uid, String id) async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.remove(_key(uid, id))) {
      throw StateError('Pending inspection could not be removed.');
    }
  }
}
