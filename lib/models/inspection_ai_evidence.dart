import 'dart:convert';

import 'experimental_ai.dart';
import 'ph_measurement.dart';

/// Versioned experimental evidence stored in the existing notes field. No
/// database migration is required. It never supplies an official category.
class InspectionAiEvidence {
  InspectionAiEvidence(this.data, [this.humanNotes = '']);
  final Map<String, dynamic> data;
  final String humanNotes;
  static const _prefix = 'AQUASENSE_AI_V1\n';
  static const _separator = '\n---\n';

  factory InspectionAiEvidence.fromResult(
    ExperimentalAiResult ai, {
    PhMeasurementRecord? measurement,
  }) => InspectionAiEvidence({
    'experimentalPrediction': ai.experimentalPrediction,
    'topClass': ai.bestGuess,
    'modelScore': ai.modelScore,
    'classProbabilities': ai.scores,
    'modelVersion': ai.model.version,
    'modelSha256': ai.model.experimentalInferenceEnabled
        ? ai.model.sha256
        : null,
    'officialClassificationEnabled': false,
    'independentValidationCompleted': false,
    'inconclusiveReason': ai.message.length > 300
        ? ai.message.substring(0, 300)
        : ai.message,
    if (measurement != null)
      'measurementTimestamp': measurement.timestamp.toUtc().toIso8601String(),
  });

  String encode() {
    final value = '$_prefix${jsonEncode(data)}$_separator$humanNotes';
    if (value.length > 1000) {
      throw ArgumentError(
        'Inspection evidence and notes exceed 1000 characters. Shorten the human notes.',
      );
    }
    return value;
  }

  static InspectionAiEvidence? decode(String? notes) {
    if (notes == null || !notes.startsWith(_prefix)) return null;
    final separator = notes.indexOf(_separator, _prefix.length);
    if (separator < 0) return null;
    try {
      final value = jsonDecode(notes.substring(_prefix.length, separator));
      if (value is! Map<String, dynamic> ||
          value['officialClassificationEnabled'] != false ||
          value['independentValidationCompleted'] != false) {
        return null;
      }
      return InspectionAiEvidence(
        value,
        notes.substring(separator + _separator.length),
      );
    } on FormatException {
      return null;
    }
  }

  static String mergeHumanNotes(String? original, String humanNotes) {
    final evidence = decode(original);
    return evidence == null
        ? humanNotes
        : InspectionAiEvidence(evidence.data, humanNotes).encode();
  }

  static const _classes = ['Fresh', 'Moderate', 'Spoiled'];

  /// Confident prediction, else the saved top class (low confidence).
  String? get prediction => _classes.contains(data['experimentalPrediction'])
      ? data['experimentalPrediction'] as String
      : _classes.contains(data['topClass'])
      ? data['topClass'] as String
      : null;

  bool get lowConfidence =>
      !_classes.contains(data['experimentalPrediction']) && prediction != null;

  List<double>? get probabilities {
    final values = data['classProbabilities'];
    if (values is! List || values.length != 3) return null;
    final result = <double>[];
    for (final value in values) {
      if (value is! num || !value.isFinite || value < 0 || value > 1) {
        return null;
      }
      result.add(value.toDouble());
    }
    if ((result.reduce((a, b) => a + b) - 1).abs() > 1e-5) return null;
    return List.unmodifiable(result);
  }

  double? get score {
    final value = data['modelScore'];
    return value is num && value.isFinite && value >= 0 && value <= 1
        ? value.toDouble()
        : null;
  }
}

/// Only the recorded-measurement feed is eligible; diagnostic feeds never enter
/// this function. Older records remain explicitly historical, not live values.
bool canAssociateInspectionMeasurement(
  PhMeasurementRecord record,
  String session,
  DateTime now,
) =>
    RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(record.id) &&
    record.fishOrSessionId.trim() == session.trim() &&
    session.trim().isNotEmpty &&
    record.ph.isFinite &&
    record.ph >= 0 &&
    record.ph <= 14 &&
    record.timestamp.millisecondsSinceEpoch > 0 &&
    !record.timestamp.isAfter(now) &&
    const {'Manual Entry', 'ESP32 DevKit V1'}.contains(record.source);
