import 'package:aqua_sense/core/app_theme.dart';
import 'package:aqua_sense/services/ble_ph_monitor.dart';
import 'package:aqua_sense/widgets/ble_ph_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('disconnected Bluetooth never displays a pH measurement', (
    tester,
  ) async {
    final monitor = BlePhMonitor();
    addTearDown(monitor.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(
          body: SingleChildScrollView(child: BlePhCard(monitor: monitor)),
        ),
      ),
    );
    expect(find.text('pH N/A'), findsOneWidget);
    expect(find.text('DISCONNECTED'), findsOneWidget);
    expect(find.textContaining('calibrated AQUASENSE_ESP32'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
