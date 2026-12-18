import 'package:aqua_sense/core/app_palette.dart';
import 'package:aqua_sense/core/formatting.dart';
import 'package:aqua_sense/models/ble_ph_reading.dart';
import 'package:aqua_sense/models/telemetry.dart';
import 'package:aqua_sense/widgets/aqua_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

BlePhReading _bleReading({
  required String id,
  required double ph,
  required DateTime receivedAt,
  DateTime? measuredAt,
  String deviceId = BlePhReading.deviceName,
}) => BlePhReading(
  id: id,
  deviceId: deviceId,
  ph: ph,
  receivedAt: receivedAt,
  measuredAt: measuredAt,
);

void main() {
  test('chart points are valid, date-filtered and chronologically sorted', () {
    final start = DateTime.utc(2026, 12, 18, 9);
    final end = DateTime.utc(2026, 12, 18, 10);
    final points = buildPhChartPoints(
      readings: [
        Telemetry(
          id: 'cloud-reading',
          deviceId: 'esp32',
          ph: 6.8,
          adcRaw: 1200,
          measuredVoltage: 1.0,
          timestamp: DateTime.utc(2026, 12, 18, 9, 20),
        ),
      ],
      bleReadings: [
        _bleReading(
          id: 'ab12-2',
          ph: 7.0,
          receivedAt: DateTime.utc(2026, 12, 18, 9, 40),
        ),
        _bleReading(
          id: 'ab12-1',
          ph: 6.7,
          receivedAt: DateTime.utc(2026, 12, 18, 9, 50),
          measuredAt: DateTime.utc(2026, 12, 18, 9, 10),
        ),
        _bleReading(
          id: 'ab12-3',
          ph: 6.9,
          receivedAt: DateTime.utc(2026, 12, 18, 9, 30),
          measuredAt: DateTime.utc(2026, 12, 18, 8, 59),
        ),
        _bleReading(
          id: 'ab12-4',
          ph: 15,
          receivedAt: DateTime.utc(2026, 12, 18, 9, 45),
        ),
        _bleReading(
          id: 'ab12-5',
          ph: 6.4,
          receivedAt: DateTime.utc(2026, 12, 18, 9, 45),
          deviceId: 'unverified-device',
        ),
        _bleReading(
          id: '',
          ph: 6.4,
          receivedAt: DateTime.utc(2026, 12, 18, 9, 45),
        ),
      ],
      start: start,
      end: end,
    );

    expect(points.map((point) => point.ph), [6.7, 6.8, 7.0]);
    expect(points.map((point) => point.timestamp), [
      DateTime.utc(2026, 12, 18, 9, 10),
      DateTime.utc(2026, 12, 18, 9, 20),
      DateTime.utc(2026, 12, 18, 9, 40),
    ]);
  });

  testWidgets('empty chart displays its empty state', (tester) async {
    final start = DateTime.utc(2026, 12, 18, 9);
    await tester.pumpWidget(
      MaterialApp(
        theme: workspaceTheme(Brightness.light),
        home: Scaffold(
          body: PhLineChart(
            readings: const [],
            start: start,
            end: start.add(const Duration(hours: 1)),
            format: DateFormatStyle.iso,
          ),
        ),
      ),
    );

    expect(find.text('No sensor readings in this period yet.'), findsOneWidget);
  });

  testWidgets('chart refreshes when offline local history changes', (
    tester,
  ) async {
    final windowStart = DateTime.now().toUtc().subtract(
      const Duration(days: 1),
    );
    final windowEnd = DateTime.now().toUtc().add(const Duration(days: 1));
    final localHistory = ValueNotifier<List<BlePhReading>>(const []);
    addTearDown(localHistory.dispose);
    final semantics = tester.ensureSemantics();

    await tester.pumpWidget(
      MaterialApp(
        theme: workspaceTheme(Brightness.light),
        home: Scaffold(
          body: ValueListenableBuilder<List<BlePhReading>>(
            valueListenable: localHistory,
            builder: (context, readings, _) => PhLineChart(
              readings: const [],
              bleReadings: readings,
              start: windowStart,
              end: windowEnd,
              format: DateFormatStyle.iso,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final chart = find.byKey(const ValueKey('ph-history-chart'));
    expect(find.text('No sensor readings in this period yet.'), findsOneWidget);

    final reading = _bleReading(
      id: 'ab12-10',
      ph: 6.72,
      receivedAt: DateTime.now().toUtc(),
    );
    localHistory.value = [reading];
    await tester.pump();
    expect(tester.getSemantics(chart).label, 'pH history chart with 1 points');

    localHistory.value = List.of(localHistory.value);
    await tester.pump();
    expect(tester.getSemantics(chart).label, 'pH history chart with 1 points');
    await tester.pumpWidget(const SizedBox());
    semantics.dispose();
  });
}
