@TestOn('browser')
library;

import 'dart:typed_data';

import 'package:aqua_sense/models/inspection_entry.dart';
import 'package:aqua_sense/models/visual_inspection.dart';
import 'package:aqua_sense/services/guest_inspection_store.dart';
import 'package:aqua_sense/services/guest_profile_store.dart';
import 'package:aqua_sense/services/local_image_file.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:idb_shim/idb_browser.dart' as idb;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'guest profile and inspection image persist through IndexedDB reopen',
    () async {
      final profile = await GuestProfileStore().getOrCreateActive();
      final profileAfterRestart = await GuestProfileStore().getOrCreateActive();
      expect(profileAfterRestart.id, profile.id);

      final ownerId = 'web-${DateTime.now().microsecondsSinceEpoch}';
      final bytes = Uint8List.fromList([0xff, 0xd8, 0xff, 1, 2, 3, 4]);
      var store = createGuestInspectionStore();
      final image = await store.stageImage(ownerId: ownerId, bytes: bytes);
      final entry = InspectionEntry(
        id: 'inspection-${DateTime.now().microsecondsSinceEpoch}',
        fishId: 'WEB001',
        part: FishPart.gills,
        result: VisualFreshness.inconclusive,
        timestamp: DateTime.now().toUtc(),
        local: true,
        localImagePath: image.path,
        aiProbabilities: const [0.2, 0.3, 0.5],
      );
      await store.saveInspection(
        ownerId: ownerId,
        imageId: image.id,
        entry: entry,
        probabilities: const [0.2, 0.3, 0.5],
        draftJson: const {'model': 'gills', 'imageBytes': 'must-not-persist'},
      );

      final saved = await store.loadRecords(ownerId: ownerId);
      expect(saved, hasLength(1));
      expect(saved.single.entry.localImagePath, image.path);
      expect(saved.single.draftJson.containsKey('imageBytes'), isFalse);
      await store.updateInspectionMetadata(
        ownerId: ownerId,
        inspectionId: entry.id,
        fishId: 'WEB-EDITED',
        humanNotes: 'edited offline',
      );
      final edited = (await store.loadRecords(ownerId: ownerId)).single;
      expect(edited.entry.fishId, 'WEB-EDITED');
      expect(edited.entry.aiProbabilities, const [0.2, 0.3, 0.5]);
      expect(await readLocalImageFile(image.path), bytes);
      expect(
        await store.readImage(ownerId: '$ownerId-other', imageId: image.id),
        isNull,
      );
      await store.close();

      store = createGuestInspectionStore();
      expect(await store.readImage(ownerId: ownerId, imageId: image.id), bytes);
      expect(await store.loadRecords(ownerId: ownerId), hasLength(1));
      await store.close();
    },
  );

  test(
    'a missing IndexedDB image does not remove its History record',
    () async {
      final ownerId = 'web-${DateTime.now().microsecondsSinceEpoch}';
      final store = createGuestInspectionStore();
      final image = await store.stageImage(
        ownerId: ownerId,
        bytes: Uint8List.fromList([0xff, 0xd8, 0xff, 8, 9]),
      );
      final entry = InspectionEntry(
        id: 'inspection-${DateTime.now().microsecondsSinceEpoch}',
        fishId: 'WEB002',
        part: FishPart.eyes,
        result: VisualFreshness.inconclusive,
        timestamp: DateTime.now().toUtc(),
        local: true,
      );
      await store.saveInspection(
        ownerId: ownerId,
        imageId: image.id,
        entry: entry,
        probabilities: const [0.2, 0.3, 0.5],
        draftJson: const {},
      );

      final database = await idb.idbFactoryNative.open(
        'aquasense_guest_history_web_v1',
      );
      final transaction = database.transaction(
        'guest_image_bytes',
        idb.idbModeReadWrite,
      );
      await transaction
          .objectStore('guest_image_bytes')
          .delete('$ownerId::${image.id}');
      await transaction.completed;
      database.close();

      expect(await readLocalImageFile(image.path), isNull);
      expect(await store.loadRecords(ownerId: ownerId), hasLength(1));
      await store.close();
    },
  );

  test('interrupted web image sync remains eligible for retry', () async {
    final ownerId = 'web-${DateTime.now().microsecondsSinceEpoch}';
    var store = createGuestInspectionStore();
    final image = await store.stageImage(
      ownerId: ownerId,
      bytes: Uint8List.fromList([0xff, 0xd8, 0xff, 4, 5]),
    );
    final inspectionId = 'inspection-${DateTime.now().microsecondsSinceEpoch}';
    await store.saveInspection(
      ownerId: ownerId,
      imageId: image.id,
      entry: InspectionEntry(
        id: inspectionId,
        fishId: 'WEB003',
        part: FishPart.skinScales,
        result: VisualFreshness.inconclusive,
        timestamp: DateTime.now().toUtc(),
        local: true,
      ),
      probabilities: const [0.2, 0.3, 0.5],
      draftJson: const {},
    );
    await store.markSyncState(
      ownerId: ownerId,
      inspectionId: inspectionId,
      state: 'uploading',
    );
    await store.close();

    store = createGuestInspectionStore();
    final pending = await store.pendingSyncRecords(ownerId: ownerId);
    expect(pending, hasLength(1));
    expect(pending.single.syncStatus, 'uploading');
    expect(
      await store.readImage(ownerId: ownerId, imageId: image.id),
      isNotNull,
    );
    await store.close();
  });
}
