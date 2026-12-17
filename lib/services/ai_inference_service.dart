import 'package:flutter/foundation.dart';
import 'package:crypto/crypto.dart';

import '../models/experimental_ai.dart';
import '../models/visual_inspection.dart';
import 'visual_inspection_service.dart';
import 'ai/ai_runtime.dart';
import 'ai/model_registry.dart';
import 'ai/gills_image_contract.dart';
import 'ai/ai_runtime_native.dart'
    if (dart.library.js_interop) 'ai/ai_runtime_web.dart'
    as platform;

/// Runs diagnostics on user-selected anatomy; never verifies freshness or pH.
class AiInferenceService {
  AiInferenceService({AiRuntimeFactory? runtimeFactory})
    : _runtimeFactory = runtimeFactory ?? platform.createAiRuntime;

  final AiRuntimeFactory _runtimeFactory;
  final Map<ExperimentalFishModel, AiRuntime> _runtimes = {};
  Future<void> _queue = Future.value();
  Future<void>? _disposal;
  Future<VisualInspectionResult>? _active;
  VisualInspectionRequest? _activeRequest;
  ExperimentalFishModel? _activeModel;
  bool _disposed = false;

  Future<VisualInspectionResult> analyze(
    VisualInspectionRequest request, {
    ExperimentalFishModel? model,
  }) {
    final selected = model ?? ExperimentalFishModel.forPart(request.part);
    if (!_disposed &&
        identical(request, _activeRequest) &&
        selected == _activeModel &&
        _active != null) {
      return _active!;
    }
    if (_disposed) {
      return Future.value(
        _empty(request).withExperimentalAi(
          ExperimentalAiResult(
            model: selected,
            status: ExperimentalAiStatus.disposed,
            message: 'Inspection service has been closed.',
          ),
        ),
      );
    }
    final operation = _queue.then((_) => _analyze(request, selected));
    _activeRequest = request;
    _activeModel = selected;
    _active = operation;
    // Serialize runs and disposal; one failed request cannot poison the queue.
    _queue = operation.then<void>(
      (_) {
        if (identical(_active, operation)) {
          _active = null;
          _activeRequest = null;
        }
      },
      onError: (Object _, StackTrace _) {
        if (identical(_active, operation)) {
          _active = null;
          _activeRequest = null;
        }
      },
    );
    return operation;
  }

  Future<VisualInspectionResult> _analyze(
    VisualInspectionRequest request,
    ExperimentalFishModel model,
  ) async {
    var inspection = _empty(request);
    AiTensorOutput? output;
    final diagnostics = <String, Object?>{
      'imageSha256': request.bytes.length <= 10 * 1024 * 1024
          ? sha256.convert(request.bytes).toString()
          : null,
      'imageBytes': request.bytes.length,
      'selectedFishPart': request.part.name,
      'userQuarterTurns': request.quarterTurns,
      'orientationPolicy': VisualInspectionService.orientationPolicyFor(
        request.part,
      ),
      'manifestContractVerified': false,
      'interpreterInitialized': false,
      'interpreterInitializationAttempted': false,
      'inferenceExecuted': false,
    };
    try {
      if (_disposed) {
        throw const AiRuntimeException(
          ExperimentalAiStatus.disposed,
          'Inspection service has been closed.',
        );
      }
      final prepared = await compute(VisualInspectionService.prepare, request);
      inspection = prepared.inspection;
      diagnostics['orientedImageDimensions'] = [
        inspection.width,
        inspection.height,
      ];
      diagnostics['imageQualityPassed'] = inspection.isImageUsable;
      if (!inspection.isImageUsable || prepared.input == null) {
        return inspection.withExperimentalAi(
          ExperimentalAiResult(
            model: model,
            status: ExperimentalAiStatus.qualityRejected,
            message: inspection.reason,
            diagnostics: Map.unmodifiable(diagnostics),
          ),
        );
      }
      if (model.part != request.part) {
        throw const AiRuntimeException(
          ExperimentalAiStatus.modelUnavailable,
          'This model is not assigned to the selected fish part.',
        );
      }
      if (_disposed) {
        throw const AiRuntimeException(
          ExperimentalAiStatus.disposed,
          'Inspection service has been closed.',
        );
      }
      if (!model.experimentalInferenceEnabled) {
        throw AiRuntimeException(
          ExperimentalAiStatus.modelUnavailable,
          model.screeningReason,
        );
      }
      final input = prepared.input!;
      diagnostics.addAll({
        'preprocessedTensorSha256': sha256
            .convert(
              input.buffer.asUint8List(
                input.offsetInBytes,
                input.lengthInBytes,
              ),
            )
            .toString(),
        'preprocessedElementCount': input.length,
        'observedInputPixelRange': [
          input.reduce((a, b) => a < b ? a : b),
          input.reduce((a, b) => a > b ? a : b),
        ],
        'requiredInputPixelRange': [0, 255],
        'colorOrder': 'RGB',
        'resize': '224x224 TensorFlow float32 half-pixel bilinear',
        'imageDecoder': kIsWeb
            ? 'Browser Dart decoder (package:image); LiteRT.js inference for V8 models'
            : request.bytes[0] == 0xff && request.bytes[1] == 0xd8
            ? 'libjpeg-turbo 2.1.4, JDCT_IFAST, fancy chroma upsampling; no EXIF transpose'
            : 'PNG RGB uint8; PNG16 uses high bytes like TensorFlow decode_image',
        'normalization': 'Embedded x / 127.5 - 1; no external normalization',
        'inferenceImageRegion':
            'Full image; manual ROI affects descriptors and framing preview only',
      });
      await verifyModelManifest(model);
      diagnostics['manifestContractVerified'] = true;
      final runtime = _runtimes[model] ??= await _runtimeFactory(model);
      output = await runtime.run(prepared.input!);
      diagnostics.addAll(output.evidence);
      if (!isSoftmaxDistribution(output.scores, output.shape)) {
        throw const AiRuntimeException(
          ExperimentalAiStatus.invalidOutput,
          'Output must be a finite [1,3] probability distribution. Scores were not accepted.',
        );
      }
      return inspection.withExperimentalAi(
        ExperimentalAiResult(
          model: model,
          status: ExperimentalAiStatus.completed,
          classMappingVerified: true,
          scores: output.scores,
          runtime: output.runtime,
          inferenceMicroseconds: output.inferenceMicroseconds,
          diagnostics: Map.unmodifiable(diagnostics),
          message:
              output.scores.reduce((a, b) => a > b ? a : b) >=
                  model.experimentalThreshold
              ? 'Experimental ${model.part.label} ${model.version} prediction only. Independent freshness validation pending. Official classification disabled. Does not establish food safety.'
              : 'Inconclusive: model score is below the experimental threshold of ${model.experimentalThreshold}. Independent freshness validation pending. Official classification disabled.',
        ),
      );
    } on Object catch (error) {
      if (error is AiRuntimeException) diagnostics.addAll(error.evidence);
      final runtime = _runtimes.remove(model);
      if (runtime != null) {
        try {
          await runtime.dispose();
        } on Object {
          /* Preserve the original failure. */
        }
      }
      return inspection.withExperimentalAi(
        ExperimentalAiResult(
          model: model,
          status: error is AiRuntimeException
              ? error.status
              : error is ModelMetadataException
              ? ExperimentalAiStatus.modelUnavailable
              : error is GillsPreprocessingUnavailable
              ? ExperimentalAiStatus.runtimeUnavailable
              : ExperimentalAiStatus.failed,
          message: error.toString(),
          scores: const [],
          runtime: output?.runtime,
          inferenceMicroseconds: output?.inferenceMicroseconds,
          diagnostics: Map.unmodifiable(diagnostics),
        ),
      );
    }
  }

  static VisualInspectionResult _empty(VisualInspectionRequest request) =>
      VisualInspectionResult(
        part: request.part,
        width: 0,
        height: 0,
        isImageUsable: false,
        reason: 'Image inspection is unavailable. Unable to classify.',
      );

  /// Let in-flight work finish before freeing its resources. Idempotent.
  Future<void> dispose() {
    _disposed = true;
    return _disposal ??= _closeRuntimes();
  }

  Future<void> _closeRuntimes() async {
    await _queue;
    for (final runtime in _runtimes.values) {
      try {
        await runtime.dispose();
      } on Object {
        /* Continue closing other models. */
      }
    }
    _runtimes.clear();
  }
}
