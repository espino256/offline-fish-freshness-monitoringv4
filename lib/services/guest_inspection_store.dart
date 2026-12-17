import 'dart:typed_data';

import 'package:sqflite/sqflite.dart';

import '../models/inspection_entry.dart';
import 'guest_inspection_store_stub.dart'
    if (dart.library.io) 'guest_inspection_store_io.dart'
    if (dart.library.js_interop) 'guest_inspection_store_web.dart'
    as platform;

class GuestImageReference {
  const GuestImageReference({
    required this.id,
    required this.path,
    required this.sha256,
    required this.sizeBytes,
    required this.contentType,
  });

  final String id;
  final String path;
  final String sha256;
  final int sizeBytes;
  final String contentType;
}

class GuestInspectionRecord {
  const GuestInspectionRecord({
    required this.entry,
    required this.imageId,
    required this.probabilities,
    required this.draftJson,
    required this.syncStatus,
    this.cloudOwnerUid,
    this.cloudObjectPath,
    this.syncError,
  });

  final InspectionEntry entry;
  final String imageId;
  final List<double> probabilities;
  final Map<String, dynamic> draftJson;
  final String syncStatus;
  final String? cloudOwnerUid;
  final String? cloudObjectPath;
  final String? syncError;
}

abstract interface class GuestInspectionStore {
  Future<GuestImageReference> stageImage({
    required String ownerId,
    required Uint8List bytes,
  });

  Future<void> discardStagedImage({
    required String ownerId,
    required String imageId,
  });

  Future<void> saveInspection({
    required String ownerId,
    required String imageId,
    required InspectionEntry entry,
    required List<double> probabilities,
    required Map<String, Object?> draftJson,
    Uint8List? thumbnailBytes,
  });

  Future<List<GuestInspectionRecord>> loadRecords({
    required String ownerId,
    bool includeDeleted = false,
  });

  Future<List<GuestInspectionRecord>> pendingSyncRecords({
    required String ownerId,
  });

  Future<void> updateInspectionMetadata({
    required String ownerId,
    required String inspectionId,
    required String fishId,
    required String humanNotes,
  });

  Future<Uint8List?> readImage({
    required String ownerId,
    required String imageId,
  });

  Future<void> markSyncState({
    required String ownerId,
    required String inspectionId,
    required String state,
    String? cloudOwnerUid,
    String? cloudObjectPath,
    String? error,
  });

  Future<void> deleteInspection({
    required String ownerId,
    required String inspectionId,
  });

  Future<void> clearSyncedHistory({required String ownerId});

  Future<void> close();
}

GuestInspectionStore createGuestInspectionStore({
  String? databasePath,
  String? imageDirectory,
  DatabaseFactory? databaseFactory,
}) => platform.createGuestInspectionStore(
  databasePath: databasePath,
  imageDirectory: imageDirectory,
  databaseFactory: databaseFactory,
);
