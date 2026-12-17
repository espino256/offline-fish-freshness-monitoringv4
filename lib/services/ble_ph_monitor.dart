import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/ble_ph_reading.dart';
import 'ble_ph_freshness_tracker.dart';

enum BlePhConnectionState {
  unsupported,
  adapterOff,
  idle,
  scanning,
  connecting,
  connected,
  stale,
  disconnected,
  error,
}

class BlePhMonitor extends ChangeNotifier {
  BlePhMonitor({
    Future<bool> Function(BlePhReading)? onReading,
    this.staleAfter = const Duration(seconds: 15),
  }) : _onReading = onReading {
    _freshness = BlePhFreshnessTracker(
      timeout: staleAfter,
      onStale: () {
        if (!_disposed && _state == BlePhConnectionState.connected) {
          _setState(BlePhConnectionState.stale);
        }
      },
    );
  }

  static const serviceUuid = '8d53dc1d-1db7-4cd3-868b-8a527460aa84';
  static const characteristicUuid = '5a87b4ef-3bfa-4a1c-9a3d-3d6b2f3a7201';
  static const _savedDeviceKey = 'aqua_sense.ble_ph_device.v1';

  final Map<String, BluetoothDevice> _found = {};
  final Future<bool> Function(BlePhReading)? _onReading;
  final Duration staleAfter;
  final StreamController<BlePhReading> _readings =
      StreamController<BlePhReading>.broadcast();
  StreamSubscription<BluetoothAdapterState>? _adapterSubscription;
  StreamSubscription<List<ScanResult>>? _scanSubscription;
  StreamSubscription<BluetoothConnectionState>? _connectionSubscription;
  StreamSubscription<List<int>>? _valueSubscription;
  Timer? _reconnectTimer;
  BluetoothDevice? _device;
  BluetoothCharacteristic? _characteristic;
  DateTime? _lastReceivedAt;
  late final BlePhFreshnessTracker _freshness;
  BlePhReading? _reading;
  String? _deviceName;
  String? _error;
  BlePhConnectionState _state = BlePhConnectionState.idle;
  bool _disposed = false;
  bool _connecting = false;
  bool _manualDisconnect = false;
  bool _initialized = false;

  BlePhConnectionState get state => _state;
  BlePhReading? get reading => _reading;
  DateTime? get lastReceivedAt => _lastReceivedAt;
  String? get deviceName => _deviceName;
  String? get error => _error;
  bool get isScanning => _state == BlePhConnectionState.scanning;
  bool get isLinkConnected =>
      _state == BlePhConnectionState.connected ||
      _state == BlePhConnectionState.stale;
  bool get isReadingStale => _state == BlePhConnectionState.stale;
  List<({String id, String name})> get devices => [
    for (final entry in _found.entries)
      (id: entry.key, name: _displayName(entry.value)),
  ];
  Stream<BlePhReading> get readings => _readings.stream;

  static bool shouldReconnect({
    required bool hasSavedDevice,
    required bool manuallyDisconnected,
    required bool connected,
    required bool connecting,
  }) => hasSavedDevice && !manuallyDisconnected && !connected && !connecting;

  Future<void> initialize() async {
    if (_initialized || _disposed) return;
    _initialized = true;
    try {
      if (!await FlutterBluePlus.isSupported) {
        _setState(BlePhConnectionState.unsupported);
        return;
      }
      _adapterSubscription = FlutterBluePlus.adapterState.listen((adapter) {
        if (_disposed) return;
        if (adapter != BluetoothAdapterState.on) {
          _freshness.clear();
          _reading = null;
          _setState(BlePhConnectionState.adapterOff);
        } else if (_state == BlePhConnectionState.adapterOff) {
          _setState(BlePhConnectionState.idle);
          _startReconnectLoop();
        }
      });
      if (FlutterBluePlus.adapterStateNow == BluetoothAdapterState.on) {
        _startReconnectLoop();
      } else {
        _setState(BlePhConnectionState.adapterOff);
      }
    } on Object catch (error) {
      _fail(error);
    }
  }

  Future<void> scan() async {
    if (_disposed || _connecting) return;
    try {
      await initialize();
      if (_state == BlePhConnectionState.unsupported) return;
      if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
        _setState(BlePhConnectionState.adapterOff);
        return;
      }
      if (FlutterBluePlus.isScanningNow) await FlutterBluePlus.stopScan();
      _found.clear();
      _error = null;
      _setState(BlePhConnectionState.scanning);
      await _scanSubscription?.cancel();
      _scanSubscription = FlutterBluePlus.onScanResults.listen((results) {
        for (final result in results) {
          final name = result.advertisementData.advName.isNotEmpty
              ? result.advertisementData.advName
              : result.device.platformName;
          if (name == BlePhReading.deviceName &&
              result.advertisementData.serviceUuids.any(
                (uuid) => uuid.str.toLowerCase() == serviceUuid,
              )) {
            _found[result.device.remoteId.str] = result.device;
          }
        }
        notifyListeners();
      });
      await FlutterBluePlus.startScan(
        withServices: [Guid(serviceUuid)],
        timeout: const Duration(seconds: 8),
      );
      await FlutterBluePlus.isScanning.where((scanning) => !scanning).first;
      if (_state == BlePhConnectionState.scanning) {
        _setState(BlePhConnectionState.idle);
      }
    } on Object catch (error) {
      _fail(error);
    }
  }

  Future<void> connect(String remoteId) async {
    final device = _found[remoteId];
    if (device == null) {
      _error = 'The selected AquaSense device is no longer in scan results.';
      _setState(BlePhConnectionState.error);
      return;
    }
    _manualDisconnect = false;
    await _connectDevice(device, save: true);
  }

  Future<void> _connectDevice(
    BluetoothDevice device, {
    required bool save,
  }) async {
    if (_connecting || _disposed) return;
    if (_device?.remoteId == device.remoteId && isLinkConnected) {
      return;
    }
    _connecting = true;
    _error = null;
    _freshness.clear();
    _reading = null;
    _lastReceivedAt = null;
    _setState(BlePhConnectionState.connecting);
    await _cancelConnectionListeners();
    _device = device;
    _connectionSubscription = device.connectionState.listen((connection) {
      if (_disposed || _device?.remoteId != device.remoteId) return;
      if (connection == BluetoothConnectionState.disconnected) {
        _freshness.clear();
        unawaited(_cancelValueSubscription());
        _characteristic = null;
        _reading = null;
        if (!_manualDisconnect) {
          _setState(BlePhConnectionState.disconnected);
          _startReconnectLoop();
        } else {
          _setState(BlePhConnectionState.idle);
        }
      }
    });
    try {
      if (!device.isConnected) {
        await device.connect(
          license: License.nonprofit,
          timeout: const Duration(seconds: 12),
        );
      }
      final services = await device.discoverServices();
      final service = services.cast<BluetoothService?>().firstWhere(
        (candidate) => candidate?.uuid.str.toLowerCase() == serviceUuid,
        orElse: () => null,
      );
      if (service == null) {
        throw StateError(
          'The device does not provide the AquaSense pH service.',
        );
      }
      BluetoothCharacteristic? characteristic;
      for (final candidate in service.characteristics) {
        if (candidate.uuid.str.toLowerCase() == characteristicUuid) {
          characteristic = candidate;
          break;
        }
      }
      if (characteristic == null ||
          !characteristic.properties.notify &&
              !characteristic.properties.read) {
        throw StateError('The AquaSense pH characteristic is unavailable.');
      }
      _characteristic = characteristic;
      _deviceName = device.platformName.isEmpty
          ? BlePhReading.deviceName
          : device.platformName;
      if (save) {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setString(_savedDeviceKey, device.remoteId.str);
      }
      if (characteristic.properties.notify) {
        _valueSubscription = characteristic.onValueReceived.listen(
          (bytes) => unawaited(_acceptPayload(bytes)),
        );
        await characteristic.setNotifyValue(true);
      }
      _setState(BlePhConnectionState.connected);
    } on Object catch (error) {
      _fail(error);
      try {
        await device.disconnect();
      } on Object {
        // Keep the original connection/discovery error for the UI.
      }
    } finally {
      _connecting = false;
    }
  }

  Future<void> _acceptPayload(List<int> bytes) async {
    try {
      final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: false));
      if (decoded is Map && decoded['status'] == 'unavailable') {
        _freshness.clear();
        _reading = null;
        _error = null;
        _setState(BlePhConnectionState.connected);
        return;
      }
      final reading = BlePhReading.parsePayload(
        bytes,
        receivedAt: DateTime.now().toUtc(),
      );
      final saved = await _onReading?.call(reading) ?? true;
      _reading = reading;
      _lastReceivedAt = reading.receivedAt;
      _freshness.recordValidNotification(reading.receivedAt);
      _error = null;
      if (saved) _readings.add(reading);
      _setState(BlePhConnectionState.connected);
    } on Object catch (error) {
      _error = error is FormatException
          ? 'The ESP32 sent an invalid or unverified pH payload.'
          : 'Could not save the BLE pH reading.';
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _cancelValueSubscription();
    final device = _device;
    _freshness.clear();
    _reading = null;
    if (device != null) {
      try {
        await device.disconnect();
      } on Object catch (error) {
        _error = 'Bluetooth disconnect failed: $error';
      }
    }
    _setState(BlePhConnectionState.idle);
  }

  Future<void> _startReconnectLoop() async {
    if (_disposed || _manualDisconnect || _reconnectTimer != null) return;
    final preferences = await SharedPreferences.getInstance();
    final savedId = preferences.getString(_savedDeviceKey);
    if (savedId == null || savedId.isEmpty) return;
    _reconnectTimer = Timer.periodic(const Duration(seconds: 8), (_) {
      unawaited(_tryReconnect(savedId));
    });
    unawaited(_tryReconnect(savedId));
  }

  Future<void> _tryReconnect(String savedId) async {
    if (!shouldReconnect(
      hasSavedDevice: true,
      manuallyDisconnected: _manualDisconnect,
      connected: isLinkConnected,
      connecting: _connecting || _state == BlePhConnectionState.scanning,
    )) {
      return;
    }
    if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) return;
    try {
      final device = BluetoothDevice.fromId(savedId);
      await _connectDevice(device, save: false);
    } on Object {
      // The scheduled retry will try again when the remembered peripheral returns.
    }
  }

  Future<void> _cancelValueSubscription() async {
    await _valueSubscription?.cancel();
    _valueSubscription = null;
    final characteristic = _characteristic;
    if (characteristic?.isNotifying == true) {
      try {
        await characteristic!.setNotifyValue(false);
      } on Object {
        // Disconnect/adapter shutdown may invalidate the GATT handle.
      }
    }
  }

  Future<void> _cancelConnectionListeners() async {
    await _cancelValueSubscription();
    await _connectionSubscription?.cancel();
    _connectionSubscription = null;
  }

  String _displayName(BluetoothDevice device) => device.platformName.isEmpty
      ? BlePhReading.deviceName
      : device.platformName;

  void _setState(BlePhConnectionState value) {
    if (_disposed) return;
    _state = value;
    notifyListeners();
  }

  void _fail(Object error) {
    _error = error.toString().contains('permission')
        ? 'Bluetooth permission is denied. Allow Nearby devices and Bluetooth access in phone settings.'
        : error.toString().contains('timeout')
        ? 'Bluetooth connection timed out. Keep the ESP32 nearby and try again.'
        : 'Bluetooth unavailable: $error';
    _reading = null;
    _freshness.clear();
    _setState(BlePhConnectionState.error);
  }

  @override
  void dispose() {
    _disposed = true;
    _freshness.dispose();
    _reconnectTimer?.cancel();
    unawaited(_adapterSubscription?.cancel());
    unawaited(_scanSubscription?.cancel());
    unawaited(_connectionSubscription?.cancel());
    unawaited(_valueSubscription?.cancel());
    final device = _device;
    if (device != null) unawaited(device.disconnect());
    unawaited(_readings.close());
    super.dispose();
  }
}
