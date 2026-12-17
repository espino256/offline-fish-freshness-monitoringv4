import 'dart:io';
import 'dart:typed_data';

import 'package:aqua_sense/models/experimental_ai.dart';
import 'package:aqua_sense/models/visual_inspection.dart';
import 'package:aqua_sense/services/ble_ph_history_store.dart';
import 'package:aqua_sense/services/cloud_history_service.dart';
import 'package:aqua_sense/services/guest_inspection_store.dart';
import 'package:aqua_sense/services/workspace_data.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  SharedPreferences.setMockInitialValues({});

  late Directory root;
  late GuestInspectionStore guestStore;
  late WorkspaceData data;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('aquasense-guest-workspace-');
    const ownerId = 'guest-profile';
    guestStore = createGuestInspectionStore(
      databasePath: '${root.path}\\guest.db',
      imageDirectory: '${root.path}\\images',
      databaseFactory: databaseFactoryFfi,
    );
    data = WorkspaceData(
      live: Stream.value(const []),
      readings: Stream.value(const []),
      guestProfileId: ownerId,
      guestInspectionStore: guestStore,
      bleHistoryStore: BlePhHistoryStore(
        localOwnerId: ownerId,
        databasePath: '${root.path}\\ble.db',
        databaseFactory: databaseFactoryFfi,
      ),
    );
  });

  tearDown(() async {
    data.dispose();
    await guestStore.close();
    await Future<void>.delayed(const Duration(milliseconds: 250));
    if (await root.exists()) {
      for (var attempt = 0; attempt < 5; attempt++) {
        try {
          await root.delete(recursive: true);
          break;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
    }
  });

  test(
    'guest inspections retain local image and retry interrupted sync',
    () async {
      const bytes = [0xff, 0xd8, 0xff, 1, 2, 3];
      const model = ExperimentalFishModel.gills;
      final image = await data.stageGuestImage(Uint8List.fromList(bytes));
      final draft = InspectionDraft(
        fishId: 'FISH001',
        part: FishPart.gills,
        result: VisualFreshness.inconclusive,
        model: model,
        width: 100,
        height: 80,
        inferenceStatus: 'completed',
        modelMappingVerified: true,
        experimentalAi: ExperimentalAiResult(
          model: model,
          status: ExperimentalAiStatus.completed,
          message: 'Test inference',
          scores: const [0.9, 0.05, 0.05],
          classMappingVerified: true,
        ),
        imageBytes: Uint8List.fromList(bytes),
        inspectionId: 'local-test-1',
        localImageId: image.id,
        localImagePath: image.path,
      );

      await data.saveInspection(draft);
      final duplicate = await data.saveInspection(draft);
      expect(duplicate.id, 'local-test-1');
      expect(data.inspections, hasLength(1));
      final localEntry = data.inspections.single;
      expect(localEntry.localImagePath, image.path);
      expect(localEntry.aiProbabilities, const [0.9, 0.05, 0.05]);
      expect(await File(image.path).readAsBytes(), Uint8List.fromList(bytes));

      await data.updateLocalInspectionMetadata(
        id: 'local-test-1',
        fishId: 'FISH002',
        humanNotes: 'observed offline',
      );
      final edited = data.inspections.single;
      expect(edited.fishId, 'FISH002');
      expect(edited.aiProbabilities, const [0.9, 0.05, 0.05]);
      expect(edited.aiPrediction, VisualFreshness.fresh);

      final firstAttempt = await data.syncGuestInspections(
        authenticatedUid: 'firebase-owner',
        saveCloud: (_) async => throw StateError('network interrupted'),
        readCloudImagePath: (_) async =>
            fail('must not read an unconfirmed path'),
      );
      expect(firstAttempt.synced, 0);
      expect(firstAttempt.failures, hasLength(1));
      expect(
        await guestStore.pendingSyncRecords(ownerId: 'guest-profile'),
        hasLength(1),
      );
      await data.clearLocal();
      expect(await File(image.path).exists(), isTrue);
      expect(
        await guestStore.loadRecords(ownerId: 'guest-profile'),
        hasLength(1),
      );

      String? savedInspectionId;
      final retry = await data.syncGuestInspections(
        authenticatedUid: 'firebase-owner',
        saveCloud: (pending) async {
          savedInspectionId = pending.inspectionId;
          expect(pending.imageBytes, Uint8List.fromList(bytes));
          return pending.inspectionId!;
        },
        readCloudImagePath: (inspectionId) async =>
            'firebase-owner/gills/$inspectionId.jpg',
      );
      expect(retry.synced, 1);
      expect(retry.failures, isEmpty);
      expect(savedInspectionId, 'local-test-1');
      expect(
        await guestStore.pendingSyncRecords(ownerId: 'guest-profile'),
        isEmpty,
      );
      final record = (await guestStore.loadRecords(
        ownerId: 'guest-profile',
      )).single;
      expect(record.syncStatus, 'synced');
      expect(record.cloudOwnerUid, 'firebase-owner');
      expect(record.cloudObjectPath, 'firebase-owner/gills/local-test-1.jpg');
      expect(await File(image.path).exists(), isTrue);

      await data.clearLocal();
      expect(await guestStore.loadRecords(ownerId: 'guest-profile'), isEmpty);
      expect(await File(image.path).exists(), isFalse);
    },
  );
}
