import 'dart:convert';
import 'dart:io';

import 'package:aqua_sense/models/ble_ph_reading.dart';
import 'package:aqua_sense/services/ble_ph_history_store.dart';
import 'package:aqua_sense/services/ble_ph_monitor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

BlePhHistoryStore testStore(String ownerUid, String databasePath) =>
    BlePhHistoryStore(
      ownerUid: ownerUid,
      databasePath: databasePath,
      databaseFactory: databaseFactoryFfi,
    );

List<int> payload({
  String deviceId = 'AQUASENSE_ESP32',
  String status = 'valid',
  Object ph = 7.0,
  String measurementId = 'ab12-1',
  Object timestamp = 0,
}) => utf8.encode(
  jsonEncode({
    'deviceId': deviceId,
    'status': status,
    'ph': ph,
    'measurementId': measurementId,
    'timestamp': timestamp,
  }),
);

void main() {
  group('BLE pH payload validation', () {
    final receivedAt = DateTime.utc(2026, 12, 17, 2);

    test('uses Flutter reception time when ESP32 has no clock', () {
      final reading = BlePhReading.parsePayload(
        payload(ph: 6.87),
        receivedAt: receivedAt,
      );
      expect(reading.ph, 6.87);
      expect(reading.measuredAt, isNull);
      expect(reading.receivedAt, receivedAt);
      expect(reading.validationStatus, 'valid');
    });

    test('keeps measurement timestamp distinct from reception timestamp', () {
      final reading = BlePhReading.parsePayload(
        payload(
          timestamp: DateTime.utc(2026, 12, 17, 2).millisecondsSinceEpoch,
        ),
        receivedAt: receivedAt,
      );
      expect(reading.measuredAt, DateTime.utc(2026, 12, 17, 2));
      expect(reading.receivedAt, receivedAt);
    });

    test(
      'rejects invalid status, identity, payload, ID, and pH boundaries',
      () {
        for (final bytes in [
          payload(status: 'invalid'),
          payload(status: 'unavailable'),
          payload(deviceId: 'SPOOFED_ESP32'),
          utf8.encode('{bad json'),
          utf8.encode('[]'),
          payload(measurementId: ''),
          payload(ph: 'NaN'),
          payload(ph: -0.01),
          payload(ph: 14.01),
          payload(timestamp: -1),
        ]) {
          expect(
            () => BlePhReading.parsePayload(bytes, receivedAt: receivedAt),
            throwsFormatException,
          );
        }
      },
    );
  });

  group('BLE pH local persistence', () {
    late String databasePath;
    setUp(() {
      sqfliteFfiInit();
      SharedPreferences.setMockInitialValues({});
      databasePath = '${Directory.systemTemp.path}\\ble_test_${DateTime.now().microsecondsSinceEpoch}.db';
    });

    test(
      'persists across store instances and deduplicates stable IDs',
      () async {
        final received = DateTime.utc(2026, 12, 17, 2);
        final reading = BlePhReading.parsePayload(
          payload(),
          receivedAt: received,
        );
        expect(
          await testStore('owner-a', databasePath).add(reading),
          isTrue,
        );
        expect(
          await testStore('owner-a', databasePath).add(reading),
          isFalse,
        );
        final loaded = await testStore('owner-a', databasePath).load();
        expect(loaded, hasLength(1));
        expect(loaded.single.id, 'ab12-1');
        expect(loaded.single.ph, 7.0);
        expect(loaded.single.receivedAt, received);
        expect(await testStore('owner-b', databasePath).load(), isEmpty);
      },
    );

    test('imports the legacy list once and keeps stable firmware IDs', () async {
      final reading = BlePhReading.parsePayload(
        payload(measurementId: 'ab12-3'),
        receivedAt: DateTime.utc(2026, 12, 17),
      );
      final key = '${BlePhHistoryStore.legacyKeyPrefix}.uid.owner-a';
      SharedPreferences.setMockInitialValues({
        key: jsonEncode([reading.toJson()]),
      });

      final store = testStore('owner-a', databasePath);
      expect((await store.load()).single.id, 'ab12-3');
      expect(await store.add(reading), isFalse);
      expect(
        (await SharedPreferences.getInstance()).getString(key),
        isNull,
      );
    });

    test('supports bounded pages without mixing owner records', () async {
      final store = testStore('owner-a', databasePath);
      for (var index = 1; index <= 3; index++) {
        await store.add(
          BlePhReading(
            id: 'firmware-$index',
            deviceId: BlePhReading.deviceName,
            ph: 7,
            receivedAt: DateTime.utc(2026, 12, 17, 0, index),
          ),
        );
      }
      expect((await store.load(limit: 2)).map((row) => row.id), [
        'firmware-3',
        'firmware-2',
      ]);
      expect((await store.load(limit: 2, offset: 2)).single.id, 'firmware-1');
      expect(await testStore('owner-b', databasePath).load(), isEmpty);
    });

    test(
      'reconnection policy retries only a remembered, non-manual device',
      () {
        bool canRetry({
          bool saved = true,
          bool manual = false,
          bool connected = false,
          bool connecting = false,
        }) => BlePhMonitor.shouldReconnect(
          hasSavedDevice: saved,
          manuallyDisconnected: manual,
          connected: connected,
          connecting: connecting,
        );

        expect(canRetry(), isTrue);
        expect(canRetry(saved: false), isFalse);
        expect(canRetry(manual: true), isFalse);
        expect(canRetry(connected: true), isFalse);
        expect(canRetry(connecting: true), isFalse);
      },
    );
  });
}
