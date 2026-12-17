import 'dart:typed_data';

import 'package:sqflite/sqflite.dart';

import '../models/inspection_entry.dart';
import 'guest_inspection_store.dart';

GuestInspectionStore createGuestInspectionStore({
  String? databasePath,
  String? imageDirectory,
  DatabaseFactory? databaseFactory,
}) => _UnsupportedGuestInspectionStore();

class _UnsupportedGuestInspectionStore implements GuestInspectionStore {
  Never _unsupported() => throw UnsupportedError(
    'Private guest image storage is currently supported on native platforms.',
  );

  @override
  Future<GuestImageReference> stageImage({
    required String ownerId,
    required Uint8List bytes,
  }) async => _unsupported();

  @override
  Future<void> discardStagedImage({
    required String ownerId,
    required String imageId,
  }) async => _unsupported();

  @override
  Future<void> saveInspection({
    required String ownerId,
    required String imageId,
    required InspectionEntry entry,
    required List<double> probabilities,
    required Map<String, Object?> draftJson,
    Uint8List? thumbnailBytes,
  }) async => _unsupported();

  @override
  Future<List<GuestInspectionRecord>> loadRecords({
    required String ownerId,
    bool includeDeleted = false,
  }) async => _unsupported();

  @override
  Future<List<GuestInspectionRecord>> pendingSyncRecords({
    required String ownerId,
  }) async => _unsupported();

  @override
  Future<void> updateInspectionMetadata({
    required String ownerId,
    required String inspectionId,
    required String fishId,
    required String humanNotes,
  }) async => _unsupported();

  @override
  Future<Uint8List?> readImage({
    required String ownerId,
    required String imageId,
  }) async => _unsupported();

  @override
  Future<void> markSyncState({
    required String ownerId,
    required String inspectionId,
    required String state,
    String? cloudOwnerUid,
    String? cloudObjectPath,
    String? error,
  }) async => _unsupported();

  @override
  Future<void> deleteInspection({
    required String ownerId,
    required String inspectionId,
  }) async => _unsupported();

  @override
  Future<void> clearSyncedHistory({required String ownerId}) async =>
      _unsupported();

  @override
  Future<void> close() async {}
}
