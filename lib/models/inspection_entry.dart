import 'dart:convert';
import 'dart:typed_data';

import 'fish_sample.dart';
import 'inspection_ai_evidence.dart';
import 'visual_inspection.dart';
import 'visual_inspection_history.dart';

/// Where an inspection record came from.
enum InspectionOrigin { ai, legacy }

/// One AI image inspection as shown on the dashboard and in History,
/// regardless of whether it was stored in the cloud or on this device.
class InspectionEntry {
  const InspectionEntry({
    required this.id,
    required this.fishId,
    required this.part,
    required this.result,
    required this.timestamp,
    this.confidence,
    this.ph,
    this.model = 'TFLite',
    this.local = false,
    this.thumb,
    this.localImagePath,
    this.localThumbnailPath,
    this.imageStoragePath,
    this.firebaseStoragePath,
    this.origin = InspectionOrigin.ai,
    this.meanHue,
    this.width,
    this.height,
    this.notes,
    this.measurementId,
    this.revision = 1,
    this.imageSource,
    this.syncStatus,
    this.ownerUid,
    this.aiProbabilities,
  });

  final String id;
  final String fishId;
  final FishPart? part;
  final VisualFreshness result;
  final DateTime timestamp;
  final double? confidence;
  final double? ph;
  final String model;
  final bool local;
  final Uint8List? thumb;
  final String? localImagePath;
  final String? localThumbnailPath;
  final String? imageStoragePath;
  final String? firebaseStoragePath;
  final InspectionOrigin origin;
  final double? meanHue;
  final int? width, height;
  final String? notes;

  /// The experimental model's Fresh / Moderate / Spoiled guess saved with
  /// this record, or null. Never an official result.
  VisualFreshness? get aiPrediction {
    final v = InspectionAiEvidence.decode(notes)?.prediction;
    return switch (v) {
      'Fresh' => VisualFreshness.fresh,
      'Moderate' => VisualFreshness.moderate,
      'Spoiled' => VisualFreshness.spoiled,
      _ => null,
    };
  }

  final String? measurementId;
  final int revision;
  final String? imageSource;
  final String? syncStatus;
  final String? ownerUid;
  final List<double>? aiProbabilities;

  String get partLabel => part?.label ?? 'Gills';
  String get fishLabel => fishId.isEmpty ? '-' : fishId;

  static VisualFreshness freshnessFromLabel(String? label) =>
      switch ((label ?? '').trim().toLowerCase()) {
        'fresh' => VisualFreshness.fresh,
        'moderate' => VisualFreshness.moderate,
        'spoiled' => VisualFreshness.spoiled,
        _ => VisualFreshness.inconclusive,
      };

  static Uint8List? _decodeThumb(String? value) {
    if (value == null || value.isEmpty) return null;
    try {
      return base64Decode(value);
    } on FormatException {
      return null;
    }
  }

  static String _modelLabel(String filename) {
    final cleaned = filename
        .replaceAll('.tflite', '')
        .replaceAll('aquasense_', '')
        .replaceAll('_model', '')
        .replaceAll('_', ' ')
        .trim();
    return cleaned.isEmpty ? 'TFLite' : 'TFLite · $cleaned';
  }

  factory InspectionEntry.fromVisual(VisualInspectionHistoryRecord r) {
    final evidence = InspectionAiEvidence.decode(r.notes);
    return InspectionEntry(
      id: r.id,
      fishId: r.sessionId ?? '',
      part: r.part,
      result: evidence == null
          ? freshnessFromLabel(r.classification)
          : VisualFreshness.inconclusive,
      timestamp: r.timestamp,
      confidence: r.confidence,
      ph: r.ph,
      model: _modelLabel(r.experimentalModel),
      thumb: _decodeThumb(r.thumb),
      imageStoragePath: r.imageStoragePath,
      meanHue: r.meanHue,
      width: r.width,
      height: r.height,
      notes: r.notes,
      measurementId: r.measurementId,
      revision: r.revision,
      imageSource: r.imageSource,
      syncStatus: r.syncStatus,
      ownerUid: r.ownerUid,
      aiProbabilities: evidence?.probabilities,
    );
  }

  factory InspectionEntry.fromLegacy(VisualAnalysisRecord r) => InspectionEntry(
    id: 'legacy-${r.id}',
    fishId: r.sampleId,
    part: FishPart.gills,
    result: freshnessFromLabel(r.classification),
    timestamp: r.timestamp,
    model: 'HSV analysis',
    origin: InspectionOrigin.legacy,
    meanHue: r.meanHue,
    firebaseStoragePath: r.storagePath,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'fishId': fishId,
    'part': part?.name,
    'result': result.name,
    'timestamp': timestamp.toUtc().millisecondsSinceEpoch,
    'confidence': confidence,
    'ph': ph,
    'model': model,
    'thumb': thumb == null ? null : base64Encode(thumb!),
    'localImagePath': localImagePath,
    'localThumbnailPath': localThumbnailPath,
    'imageStoragePath': imageStoragePath,
    'firebaseStoragePath': firebaseStoragePath,
    'meanHue': meanHue,
    'width': width,
    'height': height,
    'notes': notes,
    'measurementId': measurementId,
    'revision': revision,
    'imageSource': imageSource,
    'syncStatus': syncStatus,
    'ownerUid': ownerUid,
    'aiProbabilities': aiProbabilities,
  };

  factory InspectionEntry.fromLocalJson(Map<String, dynamic> json) {
    final timestamp = json['timestamp'];
    if (json['id'] is! String || timestamp is! num) {
      throw const FormatException('Local inspection is invalid.');
    }
    double? number(String key) {
      final v = json[key];
      return v is num && v.isFinite ? v.toDouble() : null;
    }

    List<double>? probabilities() {
      final values = json['aiProbabilities'];
      if (values is! List || values.length != 3) return null;
      final scores = <double>[];
      for (final value in values) {
        if (value is! num || !value.isFinite || value < 0 || value > 1) {
          return null;
        }
        scores.add(value.toDouble());
      }
      if ((scores.reduce((a, b) => a + b) - 1).abs() > 1e-5) return null;
      return List.unmodifiable(scores);
    }

    return InspectionEntry(
      id: json['id'] as String,
      fishId: (json['fishId'] as String?) ?? '',
      part: FishPart.values.where((p) => p.name == json['part']).firstOrNull,
      result: InspectionAiEvidence.decode(json['notes'] as String?) != null
          ? VisualFreshness.inconclusive
          : VisualFreshness.values.firstWhere(
              (f) => f.name == json['result'],
              orElse: () => VisualFreshness.inconclusive,
            ),
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        timestamp.toInt(),
        isUtc: true,
      ),
      confidence: number('confidence'),
      ph: number('ph'),
      model: (json['model'] as String?) ?? 'TFLite',
      local: true,
      thumb: _decodeThumb(json['thumb'] as String?),
      localImagePath: json['localImagePath'] as String?,
      localThumbnailPath: json['localThumbnailPath'] as String?,
      imageStoragePath: json['imageStoragePath'] as String?,
      firebaseStoragePath: json['firebaseStoragePath'] as String?,
      meanHue: number('meanHue'),
      width: (json['width'] as num?)?.toInt(),
      height: (json['height'] as num?)?.toInt(),
      notes: json['notes'] as String?,
      measurementId: json['measurementId'] as String?,
      revision: (json['revision'] as num?)?.toInt() ?? 1,
      imageSource: json['imageSource'] as String?,
      syncStatus: json['syncStatus'] as String?,
      ownerUid: json['ownerUid'] as String?,
      aiProbabilities: probabilities(),
    );
  }
}
