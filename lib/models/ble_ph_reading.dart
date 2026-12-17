import 'dart:convert';

/// A validated reading received directly from the AquaSense BLE characteristic.
/// This record is intentionally separate from confirmed fish/session readings.
class BlePhReading {
  const BlePhReading({
    required this.id,
    required this.deviceId,
    required this.ph,
    required this.receivedAt,
    this.measuredAt,
  });

  final String id;
  final String deviceId;
  final double ph;
  final DateTime receivedAt;
  final DateTime? measuredAt;
  String get validationStatus => 'valid';

  static const deviceName = 'AQUASENSE_ESP32';

  factory BlePhReading.parsePayload(
    List<int> bytes, {
    required DateTime receivedAt,
  }) {
    final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: false));
    if (decoded is! Map) {
      throw const FormatException('BLE pH payload must be a JSON object.');
    }
    final data = Map<String, dynamic>.from(decoded);
    final device = data['deviceId'];
    final status = data['status'];
    final value = data['ph'];
    final id = data['measurementId'];
    final timestamp = data['timestamp'];
    if (device != deviceName ||
        status != 'valid' ||
        value is! num ||
        !value.isFinite ||
        value < 0 ||
        value > 14 ||
        id is! String ||
        !RegExp(r'^[A-Fa-f0-9]+-[1-9][0-9]*$').hasMatch(id) ||
        timestamp is! num ||
        !timestamp.isFinite ||
        timestamp < 0 ||
        timestamp != timestamp.truncateToDouble()) {
      throw const FormatException('BLE pH payload is invalid or unverified.');
    }
    return BlePhReading(
      id: id,
      deviceId: device,
      ph: value.toDouble(),
      receivedAt: receivedAt.toUtc(),
      measuredAt: timestamp == 0
          ? null
          : DateTime.fromMillisecondsSinceEpoch(timestamp.toInt(), isUtc: true),
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'deviceId': deviceId,
    'ph': ph,
    'validationStatus': validationStatus,
    'receivedAt': receivedAt.toUtc().millisecondsSinceEpoch,
    if (measuredAt != null)
      'measuredAt': measuredAt!.toUtc().millisecondsSinceEpoch,
  };

  factory BlePhReading.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final deviceId = json['deviceId'];
    final ph = json['ph'];
    final receivedAt = json['receivedAt'];
    final measuredAt = json['measuredAt'];
    if (id is! String ||
        deviceId != deviceName ||
        ph is! num ||
        !ph.isFinite ||
        ph < 0 ||
        ph > 14 ||
        json['validationStatus'] != 'valid' ||
        receivedAt is! int ||
        measuredAt != null && measuredAt is! int) {
      throw const FormatException('Saved BLE pH reading is invalid.');
    }
    return BlePhReading(
      id: id,
      deviceId: deviceId,
      ph: ph.toDouble(),
      receivedAt: DateTime.fromMillisecondsSinceEpoch(receivedAt, isUtc: true),
      measuredAt: measuredAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(measuredAt as int, isUtc: true),
    );
  }
}
