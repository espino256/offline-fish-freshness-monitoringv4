import 'dart:async';
import 'dart:convert';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../core/app_info.dart';
import '../models/experimental_ai.dart';
import '../models/inspection_ai_evidence.dart';
import '../models/image_region.dart';
import '../models/ph_measurement.dart';
import '../models/visual_inspection.dart';
import 'supabase_storage_service.dart';
import 'firestore_sync_service.dart';
import 'firestore_sync_coordinator.dart';
import 'human_inspection_access.dart';

/// Everything needed to store one AI inspection.
class InspectionDraft {
  const InspectionDraft({
    required this.fishId,
    required this.part,
    required this.result,
    required this.model,
    required this.width,
    required this.height,
    required this.inferenceStatus,
    this.modelMappingVerified,
    this.confidence,
    this.ph,
    this.measurements,
    this.thumb,
    this.imageBytes,
    this.imageSource = 'camera',
    this.inspectionId,
    this.onStatus,
    this.experimentalAi,
    this.measurement,
    this.persistedEvidence,
    this.validationTime,
    this.localImageId,
    this.localImagePath,
  });

  final String fishId;
  final FishPart part;
  final VisualFreshness result;
  final ExperimentalFishModel model;
  final int width, height;
  final String inferenceStatus;
  final bool? modelMappingVerified;
  final double? confidence, ph;
  final ImageRegionMeasurements? measurements;
  final Uint8List? thumb;
  final Uint8List? imageBytes;
  final String imageSource;
  final String? inspectionId;
  final void Function(String message)? onStatus;
  final ExperimentalAiResult? experimentalAi;
  final PhMeasurementRecord? measurement;
  final String? persistedEvidence;
  final DateTime? validationTime;
  final String? localImageId;
  final String? localImagePath;
  String? get evidenceNotes =>
      persistedEvidence ??
      (experimentalAi == null
          ? null
          : InspectionAiEvidence.fromResult(
              experimentalAi!,
              measurement: measurement,
            ).encode());

  Map<String, Object?> toPendingJson() => {
    'validationTime':
        (validationTime ?? DateTime.now().toUtc()).millisecondsSinceEpoch,
    'fishId': fishId,
    'part': part.name,
    'result': result.name,
    'model': model.name,
    'width': width,
    'height': height,
    'inferenceStatus': inferenceStatus,
    'modelMappingVerified': modelMappingVerified,
    'confidence': confidence,
    'ph': ph,
    'evidence': evidenceNotes,
    'thumb': thumb == null ? null : base64Encode(thumb!),
    'imageBytes': imageBytes == null ? null : base64Encode(imageBytes!),
    'imageSource': imageSource,
    'inspectionId': inspectionId,
    'localImageId': localImageId,
    'localImagePath': localImagePath,
    if (measurement != null)
      'measurement': {...measurement!.toJson(), 'local': measurement!.local},
    if (measurements != null)
      'measurements': {
        'meanHue': measurements!.meanHue,
        'meanSaturation': measurements!.meanSaturation,
        'meanValue': measurements!.meanValue,
        'redFraction': measurements!.redFraction,
        'usableFraction': measurements!.usableFraction,
      },
  };

  factory InspectionDraft.fromPendingJson(
    Map<String, dynamic> row, {
    String? id,
    void Function(String)? onStatus,
  }) {
    final m = row['measurements'];
    final selected = row['measurement'];
    double? number(Map data, String key) => (data[key] as num?)?.toDouble();
    return InspectionDraft(
      validationTime: DateTime.fromMillisecondsSinceEpoch(
        row['validationTime'] as int,
        isUtc: true,
      ),
      fishId: row['fishId'] as String,
      part: FishPart.values.byName(row['part'] as String),
      result: VisualFreshness.values.byName(row['result'] as String),
      model: ExperimentalFishModel.values.byName(row['model'] as String),
      width: row['width'] as int,
      height: row['height'] as int,
      inferenceStatus: row['inferenceStatus'] as String,
      modelMappingVerified: row['modelMappingVerified'] as bool?,
      confidence: number(row, 'confidence'),
      ph: number(row, 'ph'),
      persistedEvidence: row['evidence'] as String?,
      thumb: row['thumb'] == null ? null : base64Decode(row['thumb'] as String),
      imageBytes: row['imageBytes'] == null
          ? null
          : base64Decode(row['imageBytes'] as String),
      imageSource: row['imageSource'] as String,
      inspectionId: id ?? row['inspectionId'] as String?,
      localImageId: row['localImageId'] as String?,
      localImagePath: row['localImagePath'] as String?,
      onStatus: onStatus,
      measurement: selected is! Map
          ? null
          : selected['local'] == true
          ? PhMeasurementRecord.fromLocalJson(
              Map<String, dynamic>.from(selected),
            )
          : PhMeasurementRecord.fromFirebase(
              selected['id'] as String,
              selected,
            ),
      measurements: m is! Map
          ? null
          : ImageRegionMeasurements(
              reason: 'Persisted inspection descriptors',
              meanHue: number(m, 'meanHue'),
              meanSaturation: number(m, 'meanSaturation'),
              meanValue: number(m, 'meanValue'),
              redFraction: number(m, 'redFraction'),
              usableFraction: number(m, 'usableFraction'),
            ),
    );
  }

  void validate() {
    if (!RegExp(r'^[A-Za-z0-9 _.\-]{1,100}$').hasMatch(fishId.trim()) ||
        width <= 0 ||
        height <= 0 ||
        width > 16000 ||
        height > 16000 ||
        inferenceStatus.isEmpty ||
        inferenceStatus.length > 40 ||
        model.part != part ||
        !{'camera', 'gallery', 'esp32cam'}.contains(imageSource)) {
      throw StateError(
        'Inspection payload is invalid. Review the image and fish/session ID.',
      );
    }
    if ((evidenceNotes?.length ?? 0) > 1000) {
      throw StateError('Inspection evidence is too long.');
    }
    if (result != VisualFreshness.inconclusive || confidence != null) {
      throw StateError(
        'Official freshness classification is disabled. Save experimental evidence separately.',
      );
    }
    final selected = measurement;
    if (ph != null && (selected == null || ph != selected.ph) ||
        selected != null &&
            !canAssociateInspectionMeasurement(
              selected,
              fishId,
              validationTime ?? DateTime.now().toUtc(),
            )) {
      throw StateError(
        'pH association requires an actual recorded same-session fish measurement.',
      );
    }
    if (experimentalAi != null &&
        (experimentalAi!.model != model || model.part != part)) {
      throw StateError('Inspection model and selected fish part disagree.');
    }
  }
}

/// Realtime Database access for the dashboard / history screens.
abstract final class CloudHistoryService {
  static void _log(String stage, String outcome, [String? detail]) {
    debugPrint(
      '[${AppInfo.name}][$stage] $outcome${detail == null ? '' : ' ($detail)'}',
    );
  }

  static String createInspectionId() =>
      FirebaseDatabase.instance.ref('visual_inspections').push().key ??
      (throw StateError('Unable to create inspection record ID.'));

  static Stream<List<PhMeasurementRecord>> watchMeasurements() =>
      FirebaseDatabase.instance
          .ref('measurement_history')
          .orderByChild('createdBy')
          .equalTo(FirebaseAuth.instance.currentUser?.uid ?? '__signed_out__')
          .onValue
          .map((event) {
            final value = event.snapshot.value;
            if (value == null) return <PhMeasurementRecord>[];
            if (value is! Map) {
              throw const FormatException(
                'Firebase measurement history must be an object.',
              );
            }
            final rows = <PhMeasurementRecord>[];
            for (final entry in value.entries) {
              try {
                rows.add(
                  PhMeasurementRecord.fromFirebase(
                    entry.key.toString(),
                    entry.value,
                  ),
                );
              } on FormatException {
                continue; // One malformed record must not hide the others.
              }
            }
            rows.sort((a, b) => b.timestamp.compareTo(a.timestamp));
            return rows;
          });

  /// Writes an inspection to `/visual_inspections`. Requires the inspector or
  /// admin role in the database rules.
  static Future<String> saveInspection(
    InspectionDraft draft, {
    required String uid,
  }) async {
    _log('INSPECTION_SAVE_COMPLETE', 'started');
    try {
      final id = await _saveInspection(draft, uid: uid);
      _log('INSPECTION_SAVE_COMPLETE', 'success', 'image and metadata saved');
      return id;
    } on Object {
      _log('INSPECTION_SAVE_COMPLETE', 'failed', 'save did not complete');
      rethrow;
    }
  }

  static Future<String> confirmedImageObjectPath({
    required String inspectionId,
    required String uid,
  }) async {
    if (FirebaseAuth.instance.currentUser?.uid != uid) {
      throw StateError('Sign in with the owning account before reading history.');
    }
    final snapshot = await FirebaseDatabase.instance
        .ref('visual_inspections/$inspectionId')
        .get()
        .timeout(const Duration(seconds: 15));
    final value = snapshot.value;
    if (value is! Map || value['createdBy'] != uid) {
      throw StateError('The cloud inspection could not be verified.');
    }
    final image = value['imageStorage'];
    if (image is! Map ||
        image['provider'] != 'supabase' ||
        image['objectPath'] is! String) {
      throw StateError('The cloud image reference is missing.');
    }
    final objectPath = image['objectPath'] as String;
    if (!objectPath.startsWith('$uid/')) {
      throw StateError('The cloud image is not owned by this account.');
    }
    return objectPath;
  }

  static Future<String> _saveInspection(
    InspectionDraft draft, {
    required String uid,
  }) async {
    draft.validate();
    await HumanInspectionAccess.require(uid);
    final id = draft.inspectionId ?? createInspectionId();
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
      throw ArgumentError.value(id, 'inspectionId');
    }
    final reference = FirebaseDatabase.instance.ref('visual_inspections/$id');
    // Read from the server, not the SDK's possible offline cache. The app must
    // never mistake a locally queued Firebase write for a confirmed cloud save.
    final existing = await _readServer(id, uid);
    final bytes = draft.imageBytes;
    if (bytes == null || bytes.isEmpty) {
      _log('IMAGE_PREPARATION', 'failed', 'image bytes are missing');
      throw StateError(
        'Select or capture an image before saving this inspection.',
      );
    }
    if (!const {'camera', 'gallery', 'esp32cam'}.contains(draft.imageSource)) {
      throw ArgumentError.value(draft.imageSource, 'imageSource');
    }
    // Re-read a cloud measurement before associating its value. Local-only
    // measurements must be saved to the cloud explicitly before cloud linkage.
    final selectedMeasurement = draft.measurement;
    if (selectedMeasurement != null) {
      if (selectedMeasurement.local) {
        throw StateError(
          'Save the measurement to cloud history before linking it to a cloud inspection.',
        );
      }
      final snapshot = await FirebaseDatabase.instance
          .ref('measurement_history/${selectedMeasurement.id}')
          .get();
      final value = snapshot.value;
      if (value is! Map ||
          value['createdBy'] != uid ||
          value['fishOrSessionId'] != draft.fishId.trim() ||
          value['ph'] != selectedMeasurement.ph ||
          value['source'] != selectedMeasurement.source ||
          value['timestamp'] !=
              selectedMeasurement.timestamp.millisecondsSinceEpoch) {
        throw StateError(
          'The recorded pH measurement evidence could not be verified for this account.',
        );
      }
    }
    draft.onStatus?.call('Uploading image to private storage…');
    final storedImage = await SupabaseStorageService.uploadInspectionImage(
      bytes: bytes,
      uid: uid,
      inspectionId: id,
      part: draft.part,
      onStatus: draft.onStatus,
    );
    final record = <String, Object?>{
      'part': draft.part.name,
      'classification': draft.result.label,
      'imageUsable': true,
      'width': draft.width,
      'height': draft.height,
      'experimentalModel': draft.model.filename,
      'inferenceStatus': draft.inferenceStatus,
      if (draft.modelMappingVerified != null)
        'modelMappingVerified': draft.modelMappingVerified,
      'timestamp': ServerValue.timestamp,
      'createdBy': uid,
      'revision': 1,
      'isDeleted': false,
      'imageSource': draft.imageSource,
      'imageStorage': storedImage.toJson(),
      if (draft.evidenceNotes != null) 'notes': draft.evidenceNotes,
      if (selectedMeasurement != null) 'measurementId': selectedMeasurement.id,
    };
    void number(String key, double? value) {
      if (value != null && value.isFinite) record[key] = value;
    }

    final m = draft.measurements;
    number('meanHue', m?.meanHue);
    number('meanSaturation', m?.meanSaturation);
    number('meanValue', m?.meanValue);
    number('redFraction', m?.redFraction);
    number('usableFraction', m?.usableFraction);
    number('ph', draft.ph);
    number('confidence', draft.confidence);
    final session = draft.fishId.trim();
    if (session.isNotEmpty) record['sessionId'] = session;
    bool matches(Map<String, dynamic> row) =>
        row['createdBy'] == uid &&
        record.entries
            .where(
              (e) => !{'timestamp', 'revision', 'isDeleted'}.contains(e.key),
            )
            .every((e) => _sameValue(row[e.key], e.value));
    Future<String> finish(Map<String, dynamic> row) async {
      if (!matches(row)) {
        throw StateError(
          'Inspection ID conflicts with existing cloud evidence. The pending image is retained.',
        );
      }
      final mirrored = await _mirrorInspection(uid, id, row);
      draft.onStatus?.call(_mirrorStatus(mirrored));
      return id;
    }

    if (existing != null) return finish(existing);
    if (FirebaseAuth.instance.currentUser?.uid != uid) {
      throw StateError('The account changed before saving inspection details.');
    }
    draft.onStatus?.call('Saving inspection details');
    try {
      await reference.set(record).timeout(const Duration(seconds: 20));
    } on Object {
      // The server may have committed despite a lost response. Never delete
      // bytes or change IDs. A later read/retry resolves uncertain outcomes.
      draft.onStatus?.call('Checking whether the Firebase save completed');
    }
    final confirmed = await _readServer(id, uid);
    if (confirmed == null) {
      throw StateError(
        'Cloud save failed ? Retry. The pending inspection and image are retained.',
      );
    }
    return finish(confirmed);
  }

  static bool _sameValue(Object? a, Object? b) {
    if (a is Map && b is Map) {
      return a.length == b.length &&
          b.entries.every((e) => _sameValue(a[e.key], e.value));
    }
    return a == b;
  }

  static Future<Map<String, dynamic>?> _readServer(
    String id,
    String uid,
  ) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null || user.uid != uid) {
      throw StateError('Sign in with the owning account to retry.');
    }
    final token = await user.getIdToken();
    final database = FirebaseDatabase.instance;
    final root =
        (database.databaseURL ?? database.app.options.databaseURL ?? '')
            .replaceAll(RegExp(r'/$'), '');
    if (!root.startsWith('https://')) {
      throw StateError('Firebase database URL is missing or invalid.');
    }
    final uri = Uri.parse(
      '$root/visual_inspections/$id.json',
    ).replace(queryParameters: {'auth': token});
    try {
      final response = await http
          .get(uri, headers: {'Cache-Control': 'no-cache'})
          .timeout(const Duration(seconds: 12));
      if (FirebaseAuth.instance.currentUser?.uid != uid) {
        throw StateError('Account changed.');
      }
      if (response.statusCode != 200) {
        throw StateError(
          'Server refused History access. Verify your account and deployed rules.',
        );
      }
      final row = jsonDecode(response.body);
      if (row == null) return null;
      if (row is! Map<String, dynamic>) {
        throw StateError('Cloud inspection has invalid metadata.');
      }
      return row;
    } on Object {
      // Never surface request URLs: the Firebase REST authentication parameter
      // contains an ID token. Only fixed, credential-free diagnostics leave here.
      throw StateError(
        'Could not confirm the inspection with Firebase. Check your connection/account permissions and retry.',
      );
    }
  }

  static String _mirrorStatus(FirestoreSyncResult result) => switch (result) {
    FirestoreSyncResult.completed =>
      'Saved to cloud. Firestore synchronization completed.',
    FirestoreSyncResult.pending =>
      'Saved to cloud. Firestore synchronization pending ? Retry from History.',
    FirestoreSyncResult.pendingAdminReconciliation =>
      'Primary record saved. The deleted inspection is hidden from active history and awaits authorized Firestore reconciliation.',
    FirestoreSyncResult.failed =>
      'Primary record saved. Firestore synchronization failed; retry could not be stored.',
  };

  static Future<FirestoreSyncResult> _mirrorInspection(
    String uid,
    String id,
    Map<String, dynamic> record,
  ) async {
    try {
      final result = await FirestoreSyncService.syncConfirmedInspection(
        uid: uid,
        id: id,
        record: record,
      );
      _log('FIRESTORE_SYNC', result.name, 'inspection $id');
      return result;
    } on Object {
      _log('FIRESTORE_SYNC', 'failed', 'inspection $id');
      final queued = await FirestoreSyncService.queueReference(
        uid: uid,
        collection: 'visual_inspections',
        id: id,
      );
      return queued ? FirestoreSyncResult.pending : FirestoreSyncResult.failed;
    }
  }

  /// Updates only human-entered metadata. Inference evidence, ownership,
  /// timestamp, image reference, model output and measured pH remain immutable.
  static Future<FirestoreSyncResult> updateInspectionMetadata({
    required String id,
    required int expectedRevision,
    required String fishId,
    required String notes,
    String? measurementId,
  }) => _reviseInspection(
    id: id,
    expectedRevision: expectedRevision,
    fishId: fishId,
    notes: notes,
    measurementId: measurementId,
    deleting: false,
  );

  static Future<FirestoreSyncResult> softDeleteInspection({
    required String id,
    required int expectedRevision,
    required String reason,
  }) => _reviseInspection(
    id: id,
    expectedRevision: expectedRevision,
    fishId: null,
    notes: null,
    measurementId: null,
    deleting: true,
    reason: reason,
  );

  static Future<FirestoreSyncResult> _reviseInspection({
    required String id,
    required int expectedRevision,
    required String? fishId,
    required String? notes,
    required String? measurementId,
    required bool deleting,
    String? reason,
  }) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null || !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) {
      throw StateError(
        'Sign in with a verified inspector account to manage this record.',
      );
    }
    await HumanInspectionAccess.require(user.uid);
    final token = await user.getIdTokenResult();
    final claims = token.claims ?? const <String, Object?>{};
    final role = claims['app_role'] ?? claims['role'];
    if (user.emailVerified != true ||
        !HumanInspectionAccess.roles.contains(role)) {
      throw StateError('A verified human account is required.');
    }
    final cleanFishId = fishId?.trim();
    final cleanNotes = notes?.trim();
    final cleanReason = reason?.trim();
    if (!deleting &&
        (cleanFishId == null ||
            !RegExp(r'^[A-Za-z0-9 _.-]{1,100}$').hasMatch(cleanFishId))) {
      throw ArgumentError(
        'Fish/session ID must contain 1–100 valid characters.',
      );
    }
    if ((cleanNotes?.length ?? 0) > 1000 || (cleanReason?.length ?? 0) > 300) {
      throw ArgumentError(
        'Notes or deletion reason exceeds its allowed length.',
      );
    }
    if (measurementId != null &&
        !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(measurementId)) {
      throw ArgumentError('Associated measurement ID is invalid.');
    }
    if (!deleting && measurementId != null && measurementId.isNotEmpty) {
      final measurement = await FirebaseDatabase.instance
          .ref('measurement_history/$measurementId')
          .get();
      if (measurement.value is! Map) {
        throw StateError(
          'The selected confirmed pH measurement is unavailable.',
        );
      }
      final value = Map<String, dynamic>.from(measurement.value as Map);
      if (value['fishOrSessionId'] != cleanFishId ||
          (value['createdBy'] != user.uid && role != 'admin')) {
        throw StateError(
          'The pH measurement must belong to this fish/session and your account.',
        );
      }
    }
    final reference = FirebaseDatabase.instance.ref('visual_inspections/$id');
    final transaction = await reference.runTransaction((current) {
      if (current is! Map) return Transaction.abort();
      final row = Map<String, dynamic>.from(current);
      final revision = row['revision'] is num
          ? (row['revision'] as num).toInt()
          : 1;
      if (revision != expectedRevision ||
          row['isDeleted'] == true ||
          (row['createdBy'] != user.uid && role != 'admin')) {
        return Transaction.abort();
      }
      row['revision'] = revision + 1;
      row['updatedAt'] = ServerValue.timestamp;
      row['updatedBy'] = user.uid;
      if (deleting) {
        row['isDeleted'] = true;
        row['deletedAt'] = ServerValue.timestamp;
        row['deletedBy'] = user.uid;
        row['firestoreSync'] = {'status': 'pending_admin_reconciliation'};
        if (cleanReason != null && cleanReason.isNotEmpty) {
          row['deletionReason'] = cleanReason;
        }
      } else {
        // Original measured pH and its evidence must stay together. Existing
        // history edit support is retained for earlier record formats.
        if (InspectionAiEvidence.decode(row['notes'] as String?) != null &&
            row['ph'] != null &&
            (measurementId != row['measurementId'] ||
                cleanFishId != row['sessionId'])) {
          return Transaction.abort();
        }
        row['sessionId'] = cleanFishId;
        if ((cleanNotes == null || cleanNotes.isEmpty) &&
            InspectionAiEvidence.decode(row['notes'] as String?) == null) {
          row.remove('notes');
        } else {
          row['notes'] = InspectionAiEvidence.mergeHumanNotes(
            row['notes'] as String?,
            cleanNotes ?? '',
          );
        }
        if (measurementId == null || measurementId.isEmpty) {
          row.remove('measurementId');
        } else {
          row['measurementId'] = measurementId;
        }
      }
      return Transaction.success(row);
    }, applyLocally: false);
    if (!transaction.committed || transaction.snapshot.value is! Map) {
      throw StateError(
        'Record changed or is unavailable. Refresh History and try again.',
      );
    }
    final updated = Map<String, dynamic>.from(
      transaction.snapshot.value as Map,
    );
    final sync = await _mirrorInspection(user.uid, id, updated);
    if (sync != FirestoreSyncResult.completed) {
      final queued = await FirestoreSyncService.queueReference(
        uid: user.uid,
        collection: 'visual_inspections',
        id: id,
      );
      _log('FIRESTORE_REVISION_SYNC', queued ? 'pending' : 'failed', id);
      if (sync == FirestoreSyncResult.pendingAdminReconciliation) return sync;
      return queued ? FirestoreSyncResult.pending : FirestoreSyncResult.failed;
    }
    return sync;
  }
}
