import 'package:flutter/material.dart';

import '../core/app_theme.dart';
import '../models/ble_ph_reading.dart';
import '../services/ble_ph_monitor.dart';
import 'inspection_card.dart';

class BlePhCard extends StatelessWidget {
  const BlePhCard({super.key, required this.monitor});
  final BlePhMonitor monitor;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: monitor,
    builder: (context, _) {
      final reading = monitor.reading;
      final connected = monitor.isLinkConnected;
      final readingCurrent =
          monitor.state == BlePhConnectionState.connected && reading != null;
      final status = switch (monitor.state) {
        BlePhConnectionState.unsupported => 'UNSUPPORTED',
        BlePhConnectionState.adapterOff => 'BLUETOOTH OFF',
        BlePhConnectionState.idle => 'DISCONNECTED',
        BlePhConnectionState.scanning => 'SCANNING',
        BlePhConnectionState.connecting => 'CONNECTING',
        BlePhConnectionState.connected => 'CONNECTED',
        BlePhConnectionState.stale => 'STALE',
        BlePhConnectionState.disconnected => 'RECONNECTING',
        BlePhConnectionState.error => 'ERROR',
      };
      final explanation =
          monitor.error ??
          switch (monitor.state) {
            BlePhConnectionState.unsupported =>
              'This phone does not support Bluetooth Low Energy.',
            BlePhConnectionState.adapterOff =>
              'Turn on Bluetooth in phone settings to scan for the ESP32.',
            BlePhConnectionState.idle =>
              'Scan for the calibrated AQUASENSE_ESP32 pH sensor.',
            BlePhConnectionState.scanning =>
              'Searching nearby Bluetooth devices…',
            BlePhConnectionState.connecting =>
              'Connecting and subscribing to validated pH notifications…',
            BlePhConnectionState.connected when reading == null =>
              'Connected. Waiting for a verified, stable sensor reading.',
            BlePhConnectionState.connected =>
              'Receiving validated pH directly from the ESP32.',
            BlePhConnectionState.stale =>
              'No valid pH notification arrived within ${monitor.staleAfter.inSeconds} seconds. The displayed value is the last reading, marked stale.',
            BlePhConnectionState.disconnected =>
              'The ESP32 disconnected. AquaSense will retry the saved device.',
            BlePhConnectionState.error => 'Bluetooth connection failed.',
          };
      final color = readingCurrent ? AppColors.teal : AppColors.muted;
      return InspectionCard(
        key: const Key('ble-ph-card'),
        accent: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const InspectionHeading(
              icon: Icons.bluetooth_connected,
              title: 'Bluetooth pH',
              subtitle: 'Direct ESP32 connection',
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 14,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  connected && reading != null
                      ? 'pH ${reading.ph.toStringAsFixed(2)}'
                      : 'pH N/A',
                  key: const Key('ble-ph-value'),
                  style: TextStyle(
                    fontSize: 38,
                    fontWeight: FontWeight.w800,
                    color: color,
                  ),
                ),
                InspectionBadge(
                  key: const Key('ble-ph-status'),
                  label: monitor.isReadingStale
                      ? 'STALE / CONNECTED'
                      : readingCurrent
                      ? 'VALID / CONNECTED'
                      : status,
                  color: color,
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(explanation, key: const Key('ble-ph-message')),
            if (connected) ...[
              const SizedBox(height: 8),
              Text('Device: ${monitor.deviceName ?? BlePhReading.deviceName}'),
              Text(
                'Validation: ${monitor.isReadingStale
                    ? 'STALE'
                    : readingCurrent
                    ? reading.validationStatus.toUpperCase()
                    : 'WAITING'}',
                key: const Key('ble-ph-validation'),
              ),
              Text(
                'Last received: ${_formatTime(monitor.lastReceivedAt)}',
                key: const Key('ble-ph-received-at'),
              ),
              if (reading?.measuredAt == null)
                const Text(
                  'Measurement time unavailable; reception time is shown.',
                ),
            ],
            if (monitor.devices.isNotEmpty && !connected) ...[
              const SizedBox(height: 10),
              for (final device in monitor.devices)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => monitor.connect(device.id),
                    icon: const Icon(Icons.bluetooth),
                    label: Text('Connect to ${device.name}'),
                  ),
                ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 10,
              children: [
                OutlinedButton.icon(
                  onPressed: connected || monitor.isScanning
                      ? null
                      : monitor.scan,
                  icon: const Icon(Icons.search),
                  label: const Text('Scan for ESP32'),
                ),
                if (connected)
                  OutlinedButton.icon(
                    onPressed: monitor.disconnect,
                    icon: const Icon(Icons.bluetooth_disabled),
                    label: const Text('Disconnect'),
                  ),
              ],
            ),
          ],
        ),
      );
    },
  );

  String _formatTime(DateTime? value) => value == null
      ? 'Not received yet'
      : value.toLocal().toString().substring(0, 19);
}
