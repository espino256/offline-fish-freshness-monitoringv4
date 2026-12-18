import 'dart:async';
import 'dart:io';

import 'package:aqua_sense/models/experimental_ai.dart';
import 'package:aqua_sense/models/ble_ph_reading.dart';
import 'package:aqua_sense/models/telemetry.dart';
import 'package:aqua_sense/models/visual_inspection.dart';
import 'package:aqua_sense/services/cloud_history_service.dart';
import 'package:aqua_sense/services/ble_ph_history_store.dart';
import 'package:aqua_sense/services/workspace_data.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

InspectionDraft _draft() => InspectionDraft(
  fishId: 'FISH001',
  part: FishPart.gills,
  result: VisualFreshness.inconclusive,
  model: ExperimentalFishModel.gills,
  width: 224,
  height: 224,
  inferenceStatus: 'completed',
);

WorkspaceData _data({
  bool cloud = false,
  Future<String> Function(InspectionDraft)? saver,
}) => WorkspaceData(
  live: Stream<List<Telemetry>>.value(const []),
  readings: Stream<List<Telemetry>>.value(const []),
  bleHistoryStore: BlePhHistoryStore(
    ownerUid: 'workspace-test',
    databasePath:
        '${Directory.systemTemp.path}\\workspace_ble_${DateTime.now().microsecondsSinceEpoch}.db',
    databaseFactory: databaseFactoryFfi,
  ),
  canWriteCloud: cloud,
  cloudInspectionSaver: saver,
);

void main() {
  setUp(() {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
  });

  test(
    'without cloud permission an inspection is stored on the device',
    () async {
      final data = _data();
      addTearDown(data.dispose);
      final outcome = await data.saveInspection(_draft());
      expect(outcome.cloud, isFalse);
      expect(data.inspections, hasLength(1));
      expect(data.inspections.single.fishId, 'FISH001');
      expect(data.inspections.single.local, isTrue);
      expect(data.localRecordCount, 1);
    },
  );

  test(
    'cloud save is used when permitted and not duplicated locally',
    () async {
      final data = _data(cloud: true, saver: (_) async => 'cloud-id');
      addTearDown(data.dispose);
      final outcome = await data.saveInspection(_draft());
      expect(outcome.cloud, isTrue);
      expect(outcome.id, 'cloud-id');
      expect(data.localRecordCount, 0);
    },
  );

  test(
    'a rejected cloud inspection remains unsaved and can be retried',
    () async {
      final data = _data(
        cloud: true,
        saver: (_) async => throw StateError('permission-denied'),
      );
      addTearDown(data.dispose);
      await expectLater(
        data.saveInspection(_draft()),
        throwsA(isA<StateError>()),
      );
      expect(data.localRecordCount, 0);
      expect(data.inspections, isEmpty);
    },
  );

  test('confirmed pH is stored locally, listed, and can be deleted', () async {
    final data = _data();
    addTearDown(data.dispose);
    final outcome = await data.savePh(
      ph: 6.6,
      status: 'fresh',
      fishId: 'FISH004',
      source: 'Manual Entry',
    );
    expect(data.confirmedPh.single.status, 'FRESH');
    await data.deleteLocalPh(outcome.id);
    expect(data.confirmedPh, isEmpty);
  });

  test(
    'BLE readings remain separate from confirmed fish measurements',
    () async {
      final store = BlePhHistoryStore(
        ownerUid: 'owner-1',
        databasePath:
            '${Directory.systemTemp.path}\\workspace_ble_${DateTime.now().microsecondsSinceEpoch}.db',
        databaseFactory: databaseFactoryFfi,
      );
      final data = WorkspaceData(
        live: Stream<List<Telemetry>>.value(const []),
        readings: Stream<List<Telemetry>>.value(const []),
        ownerUid: 'owner-1',
        bleHistoryStore: store,
      );
      addTearDown(data.dispose);
      var notifications = 0;
      data.addListener(() => notifications++);
      final reading = BlePhReading(
        id: 'beef-1',
        deviceId: BlePhReading.deviceName,
        ph: 6.72,
        receivedAt: DateTime.utc(2026, 12, 17),
      );
      expect(await data.recordBlePh(reading), isTrue);
      final notificationsAfterSave = notifications;
      expect(notificationsAfterSave, greaterThan(0));
      expect(await data.recordBlePh(reading), isFalse);
      expect(notifications, notificationsAfterSave);
      expect(data.blePhReadings, hasLength(1));
      expect(data.confirmedPh, isEmpty);
      expect(data.inspections, isEmpty);
      expect(data.localRecordCount, 1);
    },
  );

  test('clearLocal removes every on-device record', () async {
    final data = _data();
    addTearDown(data.dispose);
    await data.saveInspection(_draft());
    await data.savePh(
      ph: 7.0,
      status: 'moderate',
      fishId: 'F1',
      source: 'Manual Entry',
    );
    await data.clearLocal();
    expect(data.localRecordCount, 0);
  });
}
