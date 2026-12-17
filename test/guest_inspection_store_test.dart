import 'dart:io';
import 'dart:typed_data';

import 'package:aqua_sense/models/inspection_entry.dart';
import 'package:aqua_sense/models/inspection_ai_evidence.dart';
import 'package:aqua_sense/models/visual_inspection.dart';
import 'package:aqua_sense/services/guest_inspection_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory root;
  late GuestInspectionStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('aquasense-guest-test-');
    store = createGuestInspectionStore(
      databasePath: '${root.path}\\guest.db',
      imageDirectory: '${root.path}\\images',
      databaseFactory: databaseFactoryFfi,
    );
  });

  tearDown(() async {
    await store.close();
    await root.delete(recursive: true);
  });

  test(
    'stores image files and metadata with profile-isolated inspection rows',
    () async {
      const ownerA = 'guest-profile-a';
      const ownerB = 'guest-profile-b';
      final bytes = Uint8List.fromList([0xff, 0xd8, 0xff, 1, 2, 3]);
      final image = await store.stageImage(ownerId: ownerA, bytes: bytes);
      final entry = InspectionEntry(
        id: 'inspection-1',
        fishId: 'FISH001',
        part: FishPart.gills,
        result: VisualFreshness.inconclusive,
        timestamp: DateTime.utc(2026, 12, 17),
        local: true,
        localImagePath: image.path,
        aiProbabilities: const [0.2, 0.3, 0.5],
      );

      await store.saveInspection(
        ownerId: ownerA,
        imageId: image.id,
        entry: entry,
        probabilities: const [0.2, 0.3, 0.5],
        draftJson: const {'model': 'gills'},
      );

      final loaded = await store.loadRecords(ownerId: ownerA);
      expect(loaded, hasLength(1));
      expect(loaded.single.entry.localImagePath, image.path);
      expect(loaded.single.entry.aiProbabilities, const [0.2, 0.3, 0.5]);
      expect(await store.readImage(ownerId: ownerA, imageId: image.id), bytes);
      expect(await store.loadRecords(ownerId: ownerB), isEmpty);
      expect(await store.readImage(ownerId: ownerB, imageId: image.id), isNull);
      expect(await File(image.path).exists(), isTrue);
    },
  );

  test('keeps history readable when a private image file is missing', () async {
    final image = await store.stageImage(
      ownerId: 'guest-profile',
      bytes: Uint8List.fromList([0xff, 0xd8, 0xff, 1]),
    );
    final entry = InspectionEntry(
      id: 'inspection-missing-image',
      fishId: 'FISH001',
      part: FishPart.gills,
      result: VisualFreshness.inconclusive,
      timestamp: DateTime.utc(2026, 12, 17),
      local: true,
    );
    await store.saveInspection(
      ownerId: 'guest-profile',
      imageId: image.id,
      entry: entry,
      probabilities: const [0.2, 0.3, 0.5],
      draftJson: const {},
    );
    await File(image.path).delete();

    final records = await store.loadRecords(ownerId: 'guest-profile');
    expect(records, hasLength(1));
    expect(records.single.entry.localImagePath, image.path);
    expect(
      await store.readImage(ownerId: 'guest-profile', imageId: image.id),
      isNull,
    );
  });

  test(
    'metadata edits preserve AI evidence, probabilities, and local image',
    () async {
      final ownerId = 'guest-profile';
      final bytes = Uint8List.fromList([0xff, 0xd8, 0xff, 1, 2, 3]);
      final image = await store.stageImage(ownerId: ownerId, bytes: bytes);
      final notes =
          'AQUASENSE_AI_V1\n{"experimentalPrediction":"Fresh","topClass":"Fresh","modelScore":0.8,"officialClassificationEnabled":false,"independentValidationCompleted":false,"classProbabilities":[0.8,0.1,0.1]}\n---\nold note';
      final entry = InspectionEntry(
        id: 'inspection-edit',
        fishId: 'FISH001',
        part: FishPart.gills,
        result: VisualFreshness.inconclusive,
        timestamp: DateTime.utc(2026, 12, 17),
        local: true,
        localImagePath: image.path,
        notes: notes,
        aiProbabilities: const [0.8, 0.1, 0.1],
      );
      await store.saveInspection(
        ownerId: ownerId,
        imageId: image.id,
        entry: entry,
        probabilities: const [0.8, 0.1, 0.1],
        draftJson: {'fishId': 'FISH001', 'evidence': notes},
      );

      await store.updateInspectionMetadata(
        ownerId: ownerId,
        inspectionId: entry.id,
        fishId: 'FISH002',
        humanNotes: 'verified by operator',
      );

      final saved = (await store.loadRecords(ownerId: ownerId)).single;
      final evidence = InspectionAiEvidence.decode(saved.entry.notes);
      expect(saved.entry.fishId, 'FISH002');
      expect(saved.entry.aiProbabilities, const [0.8, 0.1, 0.1]);
      expect(saved.entry.aiPrediction, VisualFreshness.fresh);
      expect(evidence?.humanNotes, 'verified by operator');
      expect(saved.draftJson['fishId'], 'FISH002');
      expect(
        InspectionAiEvidence.decode(saved.draftJson['evidence'])?.prediction,
        'Fresh',
      );
      expect(await store.readImage(ownerId: ownerId, imageId: image.id), bytes);
    },
  );

  test(
    'inspection metadata cannot be edited through another profile',
    () async {
      final image = await store.stageImage(
        ownerId: 'guest-profile-a',
        bytes: Uint8List.fromList([0xff, 0xd8, 0xff, 1]),
      );
      final entry = InspectionEntry(
        id: 'inspection-private',
        fishId: 'FISH001',
        part: FishPart.eyes,
        result: VisualFreshness.inconclusive,
        timestamp: DateTime.utc(2026, 12, 17),
        local: true,
      );
      await store.saveInspection(
        ownerId: 'guest-profile-a',
        imageId: image.id,
        entry: entry,
        probabilities: const [0.2, 0.3, 0.5],
        draftJson: const {},
      );

      await expectLater(
        store.updateInspectionMetadata(
          ownerId: 'guest-profile-b',
          inspectionId: entry.id,
          fishId: 'FISH002',
          humanNotes: '',
        ),
        throwsStateError,
      );
    },
  );
}
