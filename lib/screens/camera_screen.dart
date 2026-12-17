import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../core/app_info.dart';
import '../core/app_palette.dart';
import '../core/app_preferences.dart';
import '../core/app_theme.dart';
import '../core/formatting.dart';
import '../models/experimental_ai.dart';
import '../models/image_region.dart';
import '../models/inspection_entry.dart';
import '../models/inspection_ai_evidence.dart';
import '../models/ph_measurement.dart';
import '../models/visual_inspection.dart';
import '../services/ai_inference_service.dart';
import '../services/camera_service.dart';
import '../services/cloud_history_service.dart';
import '../services/demo_session.dart';
import '../services/freshness_interpreter.dart';
import '../services/guest_inspection_store.dart';
import '../services/thumbnail_service.dart';
import '../services/visual_inspection_service.dart';
import '../services/workspace_data.dart';
import '../widgets/aqua_ui.dart';
import '../widgets/ai_inference_diagnostics.dart';
import '../widgets/camera_web_stream.dart';
import '../widgets/explain_result_panel.dart';
import '../services/explain_service.dart';
import '../core/config/supabase_config.dart';
import '../widgets/fish_region_selector.dart';

enum _PhChoice { history, none }

enum _CameraAvailability { unknown, online, offline }

enum _PreviewConnection { disconnected, connecting, live, snapshot, failed }

class CameraScreen extends StatefulWidget {
  const CameraScreen({
    super.key,
    required this.data,
    this.inferenceService,
    this.telemetryUnavailableReason,
    this.onRefreshTelemetry,
    this.onNavigate,
    this.canSyncToCloud = false,
    this.cameraServiceFactory,
    this.thumbnailBuilder,
  });
  final WorkspaceData data;
  final AiInferenceService? inferenceService;
  final String? telemetryUnavailableReason;
  final VoidCallback? onRefreshTelemetry;
  final ValueChanged<int>? onNavigate;
  final bool canSyncToCloud;
  final CameraServiceFactory? cameraServiceFactory;
  final Future<Uint8List?> Function(Uint8List bytes)? thumbnailBuilder;

  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen>
    with WidgetsBindingObserver {
  final _fishId = TextEditingController(text: 'FISH001');
  final _stream = TextEditingController();
  final _control = TextEditingController();
  final _captureEndpoint = TextEditingController();
  final _token = TextEditingController();

  late final AiInferenceService _inference;
  CameraService? _camera;
  CameraService? _cameraProbe;
  StreamSubscription<Uint8List>? _subscription;
  Timer? _demoTimer,
      _flashTimer,
      _cameraFreshnessTimer,
      _streamConnectTimer,
      _snapshotTimer;
  DemoSession? _session;
  AppPreferences? _prefs;
  bool _initialized = false;
  bool _cameraChecking = false;
  DateTime? _captureAt;
  DateTime? _streamStartedAt;
  String? _cameraConfigKey;
  _CameraAvailability _cameraAvailability = _CameraAvailability.unknown;
  _PreviewConnection _previewConnection = _PreviewConnection.disconnected;
  String? _previewError;
  bool _snapshotFallback = false;
  int? _snapshotInFlightGeneration;
  int _streamGeneration = 0;

  FishPart _part = FishPart.gills;
  final _explainService = ExplainService();
  Uint8List? _frame, _sourceBytes, _thumb;
  GuestImageReference? _guestImage;
  String _fileName = '';
  String _imageSource = 'camera';
  String? _pendingInspectionId;
  InspectionImagePreview? _preview;
  ImageRegion? _region;
  VisualInspectionResult? _inspection;
  FreshnessVerdict? _verdict;
  int _quarterTurns = 0, _imageRevision = 0, _analysisRevision = 0;
  int _resolution = 8, _ticks = 0, _controlRevision = 0;
  DateTime _analyzedAt = DateTime.now();
  DateTime _lastFrame = DateTime.fromMillisecondsSinceEpoch(0);

  String? _message;
  bool _busy = false, _flash = false, _demoConnected = false;
  bool _saving = false, _saved = false;
  bool _espOpen = false;
  _PhChoice _phChoice = _PhChoice.none;
  String? _historyPhId;

  bool get _demo => _session?.enabled == true;
  bool get _guest => widget.data.guestProfileId != null;
  bool get _securedCamera =>
      (_prefs?.camMode ?? Esp32CamMode.secured) == Esp32CamMode.secured;
  bool get _connected =>
      _demoConnected ||
      _previewConnection == _PreviewConnection.live ||
      _previewConnection == _PreviewConnection.snapshot;
  bool get _previewConnecting =>
      _previewConnection == _PreviewConnection.connecting;
  String get _cameraStatusLabel {
    if (_demo) {
      return _connected
          ? 'Simulated camera preview live'
          : 'Demo camera offline';
    }
    final availability = _cameraAvailability == _CameraAvailability.online
        ? 'Camera Online'
        : _cameraAvailability == _CameraAvailability.offline
        ? 'Camera Offline'
        : 'Camera status unknown';
    final preview = switch (_previewConnection) {
      _PreviewConnection.disconnected => 'Preview Disconnected',
      _PreviewConnection.connecting =>
        _snapshotFallback
            ? 'Snapshot preview Connecting'
            : 'Preview Connecting',
      _PreviewConnection.live => 'Preview Live',
      _PreviewConnection.snapshot => 'Snapshot Preview (not live)',
      _PreviewConnection.failed => 'Preview Failed',
    };
    if (_cameraAvailability == _CameraAvailability.offline) {
      return 'Camera Offline';
    }
    if (_cameraAvailability == _CameraAvailability.unknown &&
        _previewConnection == _PreviewConnection.connecting) {
      return preview;
    }
    return '$availability · $preview';
  }

  String get _previewPlaceholder {
    if (_cameraAvailability == _CameraAvailability.offline) {
      return 'Camera offline. Check its address and local Wi-Fi connection.';
    }
    if (_previewConnection == _PreviewConnection.connecting) {
      return _snapshotFallback
          ? 'Connecting to snapshot preview…'
          : 'Connecting to live camera stream…';
    }
    if (_previewConnection == _PreviewConnection.failed) {
      return _previewError ?? 'Preview failed. Refresh to try again.';
    }
    if (_previewConnection == _PreviewConnection.disconnected &&
        _cameraAvailability == _CameraAvailability.online) {
      return 'Camera Online · Preview Disconnected';
    }
    return 'Connect to start viewing';
  }

  (int, int) get _size => switch (_resolution) {
    5 => (320, 240),
    9 => (800, 600),
    _ => (640, 480),
  };

  ExperimentalFishModel get _model => _part == FishPart.skinScales
      ? ((_prefs?.useFineTunedScales ?? false)
            ? ExperimentalFishModel.scalesFinetuned
            : ExperimentalFishModel.scales)
      : ExperimentalFishModel.forPart(_part);

  @override
  void initState() {
    super.initState();
    _inference = widget.inferenceService ?? AiInferenceService();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _session = DemoScope.maybeOf(context);
    _prefs = PreferencesScope.maybeOf(context);
    final prefs = _prefs;
    if (!_initialized) {
      _initialized = true;
      _part = prefs?.defaultPart ?? FishPart.gills;
      _stream.text = prefs?.camStreamUrl ?? 'http://192.168.1.11:81';
      _control.text = prefs?.camControlUrl ?? 'http://192.168.1.11';
      _captureEndpoint.text =
          prefs?.camCaptureUrl ?? 'http://192.168.1.11/capture';
      _espOpen = prefs?.useEspCamByDefault ?? false;
    }
    if (prefs != null) {
      final next = _cameraKey(
        prefs.camMode,
        prefs.camStreamUrl,
        prefs.camControlUrl,
        prefs.camCaptureUrl,
      );
      if (_cameraConfigKey != null && _cameraConfigKey != next) {
        _stopCameraResources();
        _frame = null;
        _token.clear();
        _cameraAvailability = _CameraAvailability.unknown;
        _previewConnection = _PreviewConnection.disconnected;
        _snapshotFallback = false;
        _previewError = null;
        _message = 'Camera settings changed. Test or reconnect to continue.';
      }
      _cameraConfigKey = next;
    }
  }

  String _cameraKey(
    Esp32CamMode mode,
    String stream,
    String control,
    String capture,
  ) => '$mode|$stream|$control|$capture';

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _disconnect();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _analysisRevision++;
    if (!_saving && !_saved) unawaited(_discardStagedGuestImage());
    unawaited(_inference.dispose());
    if (kIsWeb &&
        !_securedCamera &&
        _previewConnection != _PreviewConnection.disconnected) {
      _logWebStream('CAMERA_STREAM_DISCONNECTED');
    }
    _stopCameraResources();
    _cameraProbe?.close();
    for (final c in [_fishId, _stream, _control, _captureEndpoint, _token]) {
      c.dispose();
    }
    super.dispose();
  }

  // ---------------------------------------------------------------- ESP32-CAM

  void _disconnect() {
    if (kIsWeb &&
        !_securedCamera &&
        _previewConnection != _PreviewConnection.disconnected) {
      _logWebStream('CAMERA_STREAM_DISCONNECTED');
    }
    _stopCameraResources();
    if (!mounted) return;
    setState(() {
      _frame = null;
      _demoConnected = false;
      _flash = false;
      _previewConnection = _PreviewConnection.disconnected;
      _snapshotFallback = false;
      _previewError = null;
    });
  }

  void _stopCameraResources() {
    _streamGeneration++;
    _streamConnectTimer?.cancel();
    _streamConnectTimer = null;
    _snapshotTimer?.cancel();
    _snapshotTimer = null;
    _subscription?.cancel();
    _subscription = null;
    _camera?.close();
    _camera = null;
    _demoTimer?.cancel();
    _flashTimer?.cancel();
    _demoConnected = false;
    _cameraFreshnessTimer?.cancel();
    _cameraFreshnessTimer = null;
  }

  void _renderDemo() {
    final (width, height) = _size;
    _frame = _session!.cameraFrame(width: width, height: height, flash: _flash);
  }

  void _cameraFieldsChanged() {
    if (_camera != null || _connected) {
      _disconnect();
    } else if (mounted) {
      setState(() {
        _cameraAvailability = _CameraAvailability.unknown;
        _previewConnection = _PreviewConnection.disconnected;
      });
    }
  }

  void _persistCameraEndpoints() {
    final prefs = _prefs;
    if (prefs == null) return;
    final mode = prefs.camMode;
    final stream = _stream.text.trim();
    final control = _control.text.trim();
    final capture = _captureEndpoint.text.trim();
    _cameraConfigKey = _cameraKey(mode, stream, control, capture);
    prefs.update(() {
      prefs.camStreamUrl = stream;
      prefs.camControlUrl = control;
      prefs.camCaptureUrl = capture;
    });
  }

  CameraService _newCameraService() =>
      (widget.cameraServiceFactory ?? createCameraService)(
        _stream.text.trim(),
        _control.text.trim(),
        _securedCamera ? _token.text : '',
        secured: _securedCamera,
        captureUrl: _captureEndpoint.text.trim(),
      );

  Future<void> _open() async {
    if (_demo && _connected) return;
    if (_camera != null &&
        (_previewConnection == _PreviewConnection.connecting || _connected)) {
      return;
    }
    if (_demo) {
      _demoConnected = true;
      _renderDemo();
      _demoTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() => _ticks++);
      });
      return;
    }
    if (_securedCamera && _token.text.length < 16) {
      setState(() {
        _previewConnection = _PreviewConnection.failed;
        _previewError =
            'Enter the secured camera password (at least 16 characters) to connect.';
        _message = _previewError;
      });
      return;
    }
    late final CameraService camera;
    try {
      camera = _newCameraService();
    } on Object catch (error) {
      setState(() {
        _previewConnection = _PreviewConnection.failed;
        _previewError = _friendly(error);
        _message = 'Camera configuration error: $_previewError';
      });
      return;
    }
    final generation = ++_streamGeneration;
    _streamStartedAt = DateTime.now();
    _camera = camera;
    _persistCameraEndpoints();
    setState(() {
      _previewConnection = _PreviewConnection.connecting;
      _previewError = null;
      _snapshotFallback = false;
      _message = null;
    });

    if (kIsWeb && _securedCamera) {
      _startSnapshotPreview(
        camera,
        'Secured Web preview uses authenticated snapshots because browser image streams cannot attach the app Authorization header.',
      );
      return;
    }
    if (kIsWeb) {
      _logWebStream('CAMERA_STREAM_CONNECTING');
      _streamConnectTimer?.cancel();
      _streamConnectTimer = Timer(const Duration(seconds: 15), () {
        if (!mounted ||
            generation != _streamGeneration ||
            _previewConnection != _PreviewConnection.connecting) {
          return;
        }
        _handlePreviewFailure(
          camera,
          generation,
          TimeoutException('No live JPEG frame arrived within 15 seconds.'),
        );
      });
      return;
    }

    try {
      _subscription = camera.frames().listen(
        (bytes) {
          if (!mounted ||
              generation != _streamGeneration ||
              _camera != camera) {
            return;
          }
          final now = DateTime.now();
          if (now.difference(_lastFrame).inMilliseconds < 100) return;
          _lastFrame = now;
          _cameraAvailability = _CameraAvailability.online;
          _previewConnection = _PreviewConnection.live;
          _streamConnectTimer?.cancel();
          _streamConnectTimer = null;
          _watchCameraFreshness();
          setState(() {
            _frame = bytes;
            _previewError = null;
          });
        },
        onError: (Object error) {
          _handlePreviewFailure(camera, generation, error);
        },
        onDone: () {
          if (mounted &&
              generation == _streamGeneration &&
              _previewConnection != _PreviewConnection.disconnected) {
            _handlePreviewFailure(
              camera,
              generation,
              StateError(
                'Camera stream ended before disconnect was requested.',
              ),
            );
          }
        },
      );
      _streamConnectTimer?.cancel();
      _streamConnectTimer = Timer(const Duration(seconds: 15), () {
        if (!mounted ||
            generation != _streamGeneration ||
            _previewConnection != _PreviewConnection.connecting) {
          return;
        }
        _handlePreviewFailure(
          camera,
          generation,
          TimeoutException('No live JPEG frame arrived within 15 seconds.'),
        );
      });
    } on Object catch (error) {
      _handlePreviewFailure(camera, generation, error);
    }
  }

  Future<void> _refreshCamera() async {
    _disconnect();
    if (!mounted) return;
    setState(() {
      _cameraAvailability = _CameraAvailability.unknown;
      _previewError = null;
      _message = null;
    });
    await _open();
  }

  void _handleWebFirstFrame() {
    final camera = _camera;
    if (!mounted || camera == null || _snapshotFallback) return;
    _streamConnectTimer?.cancel();
    _streamConnectTimer = null;
    final first = _previewConnection != _PreviewConnection.live;
    _cameraAvailability = _CameraAvailability.online;
    _previewConnection = _PreviewConnection.live;
    _previewError = null;
    if (first && mounted) setState(() {});
    if (first) {
      _logWebStream(
        'CAMERA_STREAM_RESPONSE',
        status: 'unavailable-browser-image-element',
        mime: 'multipart/x-mixed-replace (browser-rendered)',
      );
      _logWebStream(
        'CAMERA_STREAM_FIRST_FRAME',
        status: 'unavailable-browser-image-element',
        mime: 'browser-decoded-image',
      );
      _logWebStream(
        'CAMERA_STREAM_CONNECTED',
        status: 'unavailable-browser-image-element',
        mime: 'browser-decoded-image',
      );
    }
    _watchCameraFreshness();
  }

  void _handleWebStreamError(Object error) {
    final camera = _camera;
    if (camera == null) return;
    _logWebStream(
      'CAMERA_STREAM_FAILED',
      status: 'unavailable-browser-image-element',
      mime: 'unknown',
      error: error,
    );
    _handlePreviewFailure(camera, _streamGeneration, error);
  }

  Uri get _streamUri => Uri.parse(_stream.text.trim()).resolve('/stream');

  void _logWebStream(
    String stage, {
    String? status,
    String? mime,
    Object? error,
  }) {
    final elapsed = _streamStartedAt == null
        ? null
        : DateTime.now().difference(_streamStartedAt!).inMilliseconds;
    debugPrint(
      '$stage endpoint=$_safeStreamEndpoint${status == null ? '' : ' status=$status'}${mime == null ? '' : ' mime=$mime'}${elapsed == null ? '' : ' elapsed_ms=$elapsed'}${error == null ? '' : ' reason=$error'}',
    );
  }

  String get _safeStreamEndpoint {
    final uri = Uri.tryParse(_stream.text.trim());
    if (uri == null || !uri.hasAuthority) return 'invalid-camera-stream-url';
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: '/stream',
    ).toString();
  }

  void _handlePreviewFailure(
    CameraService camera,
    int generation,
    Object error,
  ) {
    if (!mounted || generation != _streamGeneration || _camera != camera) {
      return;
    }
    _streamConnectTimer?.cancel();
    _streamConnectTimer = null;
    _subscription?.cancel();
    _subscription = null;
    final explanation = _friendly(error);
    _startSnapshotPreview(
      camera,
      'Live preview failed: $explanation. Trying validated snapshots instead.',
    );
  }

  void _startSnapshotPreview(CameraService camera, String reason) {
    _snapshotFallback = true;
    _snapshotTimer?.cancel();
    setState(() {
      _previewConnection = _PreviewConnection.connecting;
      _previewError = reason;
      _message = reason;
    });
    unawaited(_pollSnapshot(camera, _streamGeneration));
  }

  Future<void> _pollSnapshot(CameraService camera, int generation) async {
    if (!mounted ||
        generation != _streamGeneration ||
        _camera != camera ||
        _snapshotInFlightGeneration != null ||
        !_snapshotFallback) {
      return;
    }
    _snapshotInFlightGeneration = generation;
    final stopwatch = Stopwatch()..start();
    try {
      final bytes = await camera.capture();
      if (!mounted || generation != _streamGeneration || _camera != camera) {
        return;
      }
      _cameraAvailability = _CameraAvailability.online;
      _previewConnection = _PreviewConnection.snapshot;
      _previewError = null;
      _watchCameraFreshness();
      setState(() => _frame = bytes);
      debugPrint(
        'CAMERA_SNAPSHOT_PREVIEW endpoint=${camera.captureUri} status=200 mime=image/jpeg elapsed_ms=${stopwatch.elapsedMilliseconds}',
      );
    } on Object catch (error) {
      if (mounted && generation == _streamGeneration && _camera == camera) {
        _previewConnection = _PreviewConnection.failed;
        _previewError = _friendly(error);
        if (_cameraAvailability != _CameraAvailability.online) {
          _cameraAvailability = _CameraAvailability.offline;
        }
        setState(
          () => _message = 'Snapshot preview failed: ${_friendly(error)}',
        );
        debugPrint(
          'CAMERA_SNAPSHOT_PREVIEW_FAILED endpoint=${camera.captureUri} elapsed_ms=${stopwatch.elapsedMilliseconds} reason=$error',
        );
      }
    } finally {
      if (_snapshotInFlightGeneration == generation) {
        _snapshotInFlightGeneration = null;
      }
      final activeCamera = _camera;
      final activeGeneration = _streamGeneration;
      if (mounted && activeCamera != null && _snapshotFallback) {
        _snapshotTimer?.cancel();
        _snapshotTimer = Timer(const Duration(seconds: 2), () {
          unawaited(_pollSnapshot(activeCamera, activeGeneration));
        });
      }
    }
  }

  void _watchCameraFreshness() {
    if (_demo) return;
    _cameraFreshnessTimer?.cancel();
    _cameraFreshnessTimer = Timer(const Duration(seconds: 30), () {
      if (!mounted) return;
      setState(() {
        _cameraAvailability = _CameraAvailability.unknown;
        if (_previewConnection == _PreviewConnection.live) {
          _previewConnection = _PreviewConnection.failed;
          _previewError = 'No camera frame received in the last 30 seconds.';
        }
      });
      _cameraFreshnessTimer = null;
    });
  }

  Future<void> _setFlash(bool value) async {
    await _open();
    if (!_demo) await _camera!.control('flash', value ? 1 : 0);
    if (!mounted) return;
    setState(() {
      _flash = value;
      if (_demo) _renderDemo();
    });
    _flashTimer?.cancel();
    if (value) {
      _flashTimer = Timer(const Duration(seconds: 30), () {
        if (mounted) {
          setState(() {
            _flash = false;
            if (_demo && _connected) _renderDemo();
          });
        }
      });
    }
  }

  Future<void> _testCameraConnection() async {
    if (_cameraChecking) return;
    if (_securedCamera && _token.text.length < 16) {
      setState(
        () => _message = 'Enter the camera password to test the connection.',
      );
      return;
    }
    setState(() {
      _cameraChecking = true;
      _message = null;
    });
    CameraService? probe;
    try {
      probe = (widget.cameraServiceFactory ?? createCameraService)(
        _stream.text,
        _control.text,
        _securedCamera ? _token.text : '',
        secured: _securedCamera,
        captureUrl: _captureEndpoint.text,
      );
      _cameraProbe = probe;
      await probe.testConnection();
      if (!mounted) return;
      _persistCameraEndpoints();
      setState(() {
        _cameraAvailability = _CameraAvailability.online;
        _message = 'Camera online. A valid JPEG snapshot was received.';
      });
      _watchCameraFreshness();
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          if (_previewConnection != _PreviewConnection.live &&
              _previewConnection != _PreviewConnection.snapshot) {
            _cameraAvailability = _CameraAvailability.offline;
          }
          _message = 'Camera test failed: $error';
        });
      }
    } finally {
      probe?.close();
      if (_cameraProbe == probe) _cameraProbe = null;
      if (mounted) setState(() => _cameraChecking = false);
    }
  }

  // ----------------------------------------------------------------- Analysis

  Future<void> _work(Future<void> Function() action) async {
    if (_busy || _saving) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await action();
    } catch (e) {
      if (mounted) setState(() => _message = _friendly(e));
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _controlRevision++;
        });
      }
    }
  }

  String _friendly(Object e) {
    final text = e
        .toString()
        .replaceFirst('FormatException: ', '')
        .replaceFirst('Exception: ', '');
    return 'Operation failed: $text';
  }

  Future<void> _analyze(Uint8List bytes, {bool newImage = true}) async {
    if (!mounted) return;
    final part = _part;
    final model = _model;
    final revision = ++_analysisRevision;
    if (newImage && _guest) {
      try {
        await _discardStagedGuestImage();
        _guestImage = await widget.data.stageGuestImage(bytes);
      } on Object catch (error) {
        if (mounted) {
          setState(() {
            _message = 'Could not store the image locally: $error';
            _inspection = VisualInspectionResult(
              part: part,
              width: 0,
              height: 0,
              isImageUsable: false,
              reason: 'The image could not be saved to private app storage.',
            );
          });
        }
        return;
      }
    }
    if (mounted) {
      setState(() {
        _saved = false;
        _verdict = null;
        if (newImage) {
          _pendingInspectionId = null;
          _sourceBytes = bytes;
          _thumb = null;
          _region = null;
          _quarterTurns = 0;
          _preview = null;
          _imageRevision++;
        }
        _inspection = VisualInspectionResult(
          part: part,
          width: 0,
          height: 0,
          isImageUsable: false,
          reason: 'Checking image and running AI inspection.',
          experimentalAi: ExperimentalAiResult(
            model: model,
            status: ExperimentalAiStatus.running,
            message: 'Checking image, loading model and running inference.',
          ),
        );
      });
    }
    VisualInspectionResult result;
    try {
      final request = VisualInspectionRequest(
        bytes,
        part,
        region: _region,
        quarterTurns: _quarterTurns,
      );
      if (_preview == null) {
        unawaited(
          compute(VisualInspectionService.preview, request)
              .then((preview) {
                if (mounted && revision == _analysisRevision) {
                  setState(() => _preview = preview);
                }
              })
              .catchError((Object _) {}),
        );
      }
      result = await _inference.analyze(request, model: model);
    } on Object {
      result = VisualInspectionResult(
        part: part,
        width: 0,
        height: 0,
        isImageUsable: false,
        reason: 'Image inspection failed. Choose another image or try again.',
      );
    }
    if (!mounted || revision != _analysisRevision) return;
    final prefs = _prefs;
    final ai = result.experimentalAi;
    if (ai != null) {
      final diagnostics = ai.diagnosticReport(_imageSource)
        ..remove('imageSha256')
        ..remove('preprocessedTensorSha256');
      debugPrint(
        'AQUASENSE_AI_DIAGNOSTICS ${jsonEncode(diagnostics)}',
      );
    }
    final verdict = ai == null
        ? FreshnessVerdict(
            result: VisualFreshness.inconclusive,
            reason: result.reason,
          )
        : interpretExperimentalPrediction(
            ai,
            classMap: prefs?.classMap ?? AppPreferences.defaultClassMap,
            minConfidence: prefs?.minConfidence ?? 0.6,
          );
    setState(() {
      _inspection = result;
      _verdict = verdict;
      _analyzedAt = DateTime.now();
    });
    if (newImage) {
      final thumb = await (widget.thumbnailBuilder ?? ThumbnailService.create)(
        bytes,
      );
      if (!mounted || revision != _analysisRevision) return;
      setState(() => _thumb = thumb);
    }
    if (newImage &&
        (prefs?.autoSave ?? false) &&
        ai?.canSave == true &&
        result.isImageUsable) {
      if (_fishId.text.trim().isEmpty) {
        setState(
          () => _message =
              'Auto-save skipped: enter a fish / session ID, then press Save.',
        );
      } else {
        await _save(auto: true);
      }
    }
  }

  Future<Uint8List?> _pick(ImageSource source) async {
    try {
      final file = await ImagePicker().pickImage(
        source: source,
        preferredCameraDevice: CameraDevice.rear,
      );
      if (file == null) {
        if (mounted) setState(() => _message = 'Image selection canceled.');
        return null;
      }
      if (await file.length() > 10 * 1024 * 1024) {
        _fail('Image exceeds 10 MiB. Choose a smaller JPEG or PNG.');
        return null;
      }
      _fileName = file.name.isEmpty
          ? (source == ImageSource.camera
                ? 'camera_photo.jpg'
                : 'gallery_image.jpg')
          : file.name;
      return await file.readAsBytes();
    } on Object {
      _fail(
        source == ImageSource.camera
            ? 'The device camera is not available or permission was denied. Allow camera access in system settings, or use the gallery / ESP32-CAM.'
            : 'The selected image could not be read. Choose another image.',
      );
      return null;
    }
  }

  void _fail(String reason) {
    if (!mounted) return;
    unawaited(_discardStagedGuestImage());
    setState(() {
      _analysisRevision++;
      _sourceBytes = null;
      _thumb = null;
      _preview = null;
      _region = null;
      _imageRevision++;
      _saved = false;
      _verdict = null;
      _inspection = VisualInspectionResult(
        part: _part,
        width: 0,
        height: 0,
        isImageUsable: false,
        reason: reason,
        experimentalAi: ExperimentalAiResult(
          model: _model,
          status: ExperimentalAiStatus.qualityRejected,
          message: reason,
        ),
      );
    });
  }

  Future<void> _fromAndroidCamera() async {
    _clearResult(keepMessage: true);
    _imageSource = 'camera';
    final bytes = await _pick(ImageSource.camera);
    if (bytes != null) await _analyze(bytes);
  }

  Future<void> _fromGallery() async {
    _clearResult(keepMessage: true);
    _imageSource = 'gallery';
    final bytes = await _pick(ImageSource.gallery);
    if (bytes != null) await _analyze(bytes);
  }

  Future<void> _fromEsp32() async {
    _clearResult(keepMessage: true);
    _imageSource = 'esp32cam';
    if (_demo) {
      await _open();
      if (!mounted || _frame == null) return;
      _fileName = 'esp32cam_capture.jpg';
      await _analyze(_frame!);
      return;
    }

    final resumePreview =
        _previewConnection == _PreviewConnection.live ||
        _previewConnection == _PreviewConnection.connecting ||
        _previewConnection == _PreviewConnection.snapshot;
    if (_camera != null) _disconnect();
    final camera = _newCameraService();
    try {
      final bytes = await camera.capture();
      if (!mounted) return;
      _captureAt = DateTime.now();
      _cameraAvailability = _CameraAvailability.online;
      _frame = bytes;
      _watchCameraFreshness();
      _fileName = 'esp32cam_capture.jpg';
      setState(() {});
      await _analyze(bytes);
    } on Object catch (error) {
      if (mounted && _cameraAvailability != _CameraAvailability.online) {
        setState(() => _cameraAvailability = _CameraAvailability.offline);
      }
      debugPrint(
        'CAMERA_SNAPSHOT_FAILED endpoint=${camera.captureUri} reason=$error',
      );
      rethrow;
    } finally {
      camera.close();
      if (resumePreview && mounted) unawaited(_open());
    }
  }

  void _clearResult({bool keepMessage = false}) {
    if (!mounted || _saving) return;
    unawaited(_discardStagedGuestImage());
    setState(() {
      _pendingInspectionId = null;
      _analysisRevision++;
      _sourceBytes = null;
      _thumb = null;
      _preview = null;
      _region = null;
      _quarterTurns = 0;
      _imageRevision++;
      _inspection = null;
      _verdict = null;
      _saved = false;
      _fileName = '';
      _captureAt = null;
      if (!keepMessage) _message = null;
    });
  }

  Future<void> _discardStagedGuestImage() async {
    final image = _guestImage;
    _guestImage = null;
    if (image == null || !_guest) return;
    try {
      await widget.data.discardStagedGuestImage(image.id);
    } on Object catch (error) {
      if (mounted) {
        setState(() => _message = 'Could not clean up the staged image: $error');
      }
    }
  }

  void _regionChanged() {
    if (!mounted) return;
    setState(() {
      _analysisRevision++;
      _region = null;
      _inspection = null;
      _verdict = null;
      _saved = false;
      _message = null;
    });
  }

  Future<void> _applyRegion(ImageRegion region) async {
    final bytes = _sourceBytes;
    if (bytes == null) return;
    _region = region;
    _pendingInspectionId = null;
    await _analyze(bytes, newImage: false);
  }

  Future<void> _rotate() async {
    final bytes = _sourceBytes;
    if (bytes == null) return;
    _regionChanged();
    _pendingInspectionId = null;
    _quarterTurns = (_quarterTurns + 1) % 4;
    _preview = null;
    await _analyze(bytes, newImage: false);
  }

  void _selectPart(FishPart part) {
    if (_busy || _saving || part == _part) return;
    setState(() => _part = part);
    _pendingInspectionId = null;
    final bytes = _sourceBytes;
    if (bytes != null) {
      _region = null;
      unawaited(_work(() => _analyze(bytes, newImage: false)));
    }
  }

  // ------------------------------------------------------------------ Saving

  PhMeasurementRecord? _associatedMeasurement() {
    if (_prefs?.showPhInInspection == false) return null;
    switch (_phChoice) {
      case _PhChoice.none:
        return null;
      case _PhChoice.history:
        for (final m in widget.data.confirmedPh) {
          if (m.id == _historyPhId &&
              canAssociateInspectionMeasurement(
                m,
                _fishId.text,
                DateTime.now().toUtc(),
              )) {
            return m;
          }
        }
        return null;
    }
  }

  double? _associatedPh() => _associatedMeasurement()?.ph;

  String _nextId() {
    var prefix = 'FISH';
    var width = 3;
    var best = 0;
    final ids = [
      for (final e in widget.data.inspections) e.fishId,
      for (final m in widget.data.confirmedPh) m.fishOrSessionId,
      _fishId.text,
    ];
    final pattern = RegExp(r'^([A-Za-z]+)(\d+)$');
    for (final id in ids) {
      final match = pattern.firstMatch(id.trim());
      if (match == null) continue;
      final n = int.parse(match.group(2)!);
      if (n >= best) {
        best = n;
        prefix = match.group(1)!;
        width = match.group(2)!.length;
      }
    }
    return '$prefix${(best + 1).toString().padLeft(width, '0')}';
  }

  Future<void> _save({bool auto = false}) async {
    final inspection = _inspection;
    final verdict = _verdict;
    final ai = inspection?.experimentalAi;
    if (inspection == null ||
        verdict == null ||
        ai?.canSave != true ||
        !inspection.isImageUsable) {
      return;
    }
    if (_saving || _saved) return;
    final id = _fishId.text.trim();
    if (id.isEmpty) {
      setState(() => _message = 'Enter a fish / session ID before saving.');
      return;
    }
    if (!RegExp(r'^[A-Za-z0-9 _.\-]{1,100}$').hasMatch(id)) {
      setState(
        () => _message =
            'Fish / session ID may use letters, numbers, spaces, dot, dash and underscore only.',
      );
      return;
    }
    setState(() {
      _saving = true;
      _message = 'Preparing the inspection image…';
    });
    try {
      _pendingInspectionId ??= widget.data.canWriteCloud
          ? CloudHistoryService.createInspectionId()
          : 'local-${DateTime.now().microsecondsSinceEpoch}';
      var savedBytes = _sourceBytes;
      var savedThumb = _thumb;
      if (!_guest && _quarterTurns % 4 != 0 && savedBytes != null) {
        final oriented = await compute(
          VisualInspectionService.preview,
          VisualInspectionRequest(
            savedBytes,
            _part,
            quarterTurns: _quarterTurns,
          ),
        );
        savedBytes = oriented.bytes;
        if (savedBytes == null) {
          throw StateError(
            'The inspected image could not be prepared for saving.',
          );
        }
        savedThumb = await (widget.thumbnailBuilder ?? ThumbnailService.create)(
          savedBytes,
        );
      }
      if (!mounted) return;
      final outcome = await widget.data.saveInspection(
        InspectionDraft(
          fishId: id,
          part: _part,
          result: VisualFreshness.inconclusive,
          model: ai!.model,
          width: inspection.width,
          height: inspection.height,
          inferenceStatus: ai.status.name,
          modelMappingVerified: ai.classMappingVerified,
          confidence: null,
          ph: _associatedPh(),
          measurement: _associatedMeasurement(),
          experimentalAi: ai,
          measurements: inspection.measurements,
          thumb: savedThumb,
          imageBytes: _guest ? _sourceBytes : savedBytes,
          imageSource: _imageSource,
          inspectionId: _pendingInspectionId,
          localImageId: _guestImage?.id,
          localImagePath: _guestImage?.path,
          onStatus: (message) {
            if (mounted) setState(() => _message = message);
          },
        ),
      );
      if (!mounted) return;
      final status = outcome.message;
      setState(() {
        _saved = true;
        _message = auto ? 'Auto-saved. $status' : status;
      });
      _guestImage = null;
    } on Object catch (error) {
      if (mounted) {
        setState(() => _message = 'Could not save inspection: $error');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  // ------------------------------------------------------------------- Build

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.data,
    builder: (context, _) => _page(context),
  );

  Widget _page(BuildContext context) {
    final p = context.pal;
    return Stack(
      children: [
        LayoutBuilder(
          builder: (context, c) {
            final pad = c.maxWidth < 600 ? 14.0 : 24.0;
            final inner = c.maxWidth - pad * 2;
            const gap = 16.0;
            final twoColumns = inner >= 980;
            // Steps run top to bottom: choose part / ID / pH, then photo.
            final left = <Widget>[
              _stepsCard(context),
              const SizedBox(height: gap),
              _previewCard(context),
            ];
            final right = <Widget>[
              _resultCard(context),
              const SizedBox(height: gap),
              _summaryCard(context, inner),
            ];
            final esp = _espCard(context);
            final recent = _recentCard(context, inner);
            final regionCard = _regionCard(context);
            return ListView(
              padding: EdgeInsets.fromLTRB(pad, 20, pad, 28),
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: p.accentSoft,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Icon(
                        Icons.photo_camera_outlined,
                        color: p.accent,
                        size: 30,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Camera & AI Inspection',
                            style: Theme.of(context).textTheme.headlineMedium,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _demo
                                ? 'DEMO · synthetic target and simulated ESP32-CAM.'
                                : 'Capture or upload a fish image, select the fish part, and analyze freshness using AI.',
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                if (twoColumns)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(flex: 5, child: Column(children: left)),
                      const SizedBox(width: gap),
                      Expanded(flex: 6, child: Column(children: right)),
                    ],
                  )
                else
                  Column(
                    children: [
                      ...left,
                      const SizedBox(height: gap),
                      ...right,
                    ],
                  ),
                if (regionCard != null) ...[
                  const SizedBox(height: gap),
                  regionCard,
                ],
                const SizedBox(height: gap),
                esp,
                const SizedBox(height: gap),
                recent,
              ],
            );
          },
        ),
        if (_busy)
          const Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: LinearProgressIndicator(
              key: Key('inspection-busy'),
              semanticsLabel: 'Inspection operation in progress',
            ),
          ),
      ],
    );
  }

  Widget _previewCard(BuildContext context) {
    final p = context.pal;
    final bytes = _preview?.bytes ?? _sourceBytes;
    return AquaCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _stepHeader(
            context,
            4,
            'Take or upload the photo',
            hint: '(${_part.label})',
          ),
          const SizedBox(height: 10),
          AspectRatio(
            aspectRatio: 4 / 3,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ColoredBox(
                    color: p.dark
                        ? const Color(0xFF081820)
                        : const Color(0xFF123F50),
                  ),
                  if (bytes != null)
                    Image.memory(
                      bytes,
                      key: ValueKey('preview-$_imageRevision'),
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                      errorBuilder: (_, _, _) => const Center(
                        child: Text(
                          'Image preview unavailable',
                          style: TextStyle(color: Colors.white),
                        ),
                      ),
                    )
                  else
                    const Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.add_photo_alternate_outlined,
                            color: Color(0xFF70C9C4),
                            size: 52,
                          ),
                          SizedBox(height: 10),
                          Text(
                            'No image selected',
                            style: TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          SizedBox(height: 4),
                          Text(
                            'Capture a photo or upload from gallery',
                            style: TextStyle(
                              color: Color(0xFFC5DDE2),
                              fontSize: 12.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                  const IgnorePointer(
                    child: CustomPaint(painter: _CornerPainter()),
                  ),
                  Positioned(
                    left: 12,
                    bottom: 12,
                    child: _OverlayButton(
                      icon: Icons.image_outlined,
                      tooltip: 'Upload from gallery',
                      onPressed: _busy ? null : () => _work(_fromGallery),
                    ),
                  ),
                  Positioned(
                    right: 12,
                    bottom: 12,
                    child: _OverlayButton(
                      icon: Icons.photo_camera_outlined,
                      tooltip: 'Capture photo',
                      onPressed: _busy ? null : () => _work(_fromAndroidCamera),
                    ),
                  ),
                  if (_fileName.isNotEmpty && bytes != null)
                    Positioned(
                      left: 64,
                      right: 64,
                      bottom: 16,
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            _fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (bytes != null && _part == FishPart.gills) ...[
            const SizedBox(height: 10),
            Text(
              'Gills V3 analyzes the full image shown here.',
              key: const Key('gills-full-image-notice'),
              style: TextStyle(color: p.ink, fontWeight: FontWeight.w600),
            ),
            Text(
              'Fill most of the photo with the gills, using even lighting. Hands, fish body and background are included in the prediction. Use the optional gills framing preview below to check your selection.',
              style: TextStyle(color: p.muted, fontSize: 12.5),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: AquaButton(
                  label: 'Capture Photo',
                  icon: Icons.photo_camera_outlined,
                  onPressed: _busy ? null : () => _work(_fromAndroidCamera),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: AquaButton(
                  label: 'Upload from Gallery',
                  icon: Icons.image_outlined,
                  kind: AquaButtonKind.outlined,
                  onPressed: _busy ? null : () => _work(_fromGallery),
                ),
              ),
            ],
          ),
          if (_message != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                _message!,
                key: const Key('camera-message'),
                style: TextStyle(color: p.ink, fontWeight: FontWeight.w600),
              ),
            ),
        ],
      ),
    );
  }

  Widget _stepHeader(
    BuildContext context,
    int n,
    String title, {
    String? hint,
  }) {
    final p = context.pal;
    return Row(
      children: [
        Container(
          width: 24,
          height: 24,
          alignment: Alignment.center,
          decoration: BoxDecoration(color: p.accent, shape: BoxShape.circle),
          child: Text(
            '$n',
            style: TextStyle(
              color: p.onAccent,
              fontWeight: FontWeight.w800,
              fontSize: 13,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Flexible(
          child: Text(
            title,
            style: TextStyle(
              color: p.ink,
              fontWeight: FontWeight.w800,
              fontSize: 15.5,
            ),
          ),
        ),
        if (hint != null) ...[
          const SizedBox(width: 6),
          Text(hint, style: TextStyle(color: p.muted, fontSize: 12)),
        ],
      ],
    );
  }

  Widget _stepsCard(BuildContext context) {
    final p = context.pal;
    final prefs = _prefs;
    final showPh = prefs?.showPhInInspection ?? true;
    final data = widget.data;
    final history = data.confirmedPh
        .where(
          (m) => canAssociateInspectionMeasurement(
            m,
            _fishId.text,
            DateTime.now().toUtc(),
          ),
        )
        .take(40)
        .toList();
    Widget part(FishPart f, IconData icon) {
      final selected = _part == f;
      return Expanded(
        child: Semantics(
          button: true,
          selected: selected,
          label: f.label,
          child: InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: _busy ? null : () => _selectPart(f),
            child: Container(
              key: Key('part-${f.name}'),
              padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 6),
              decoration: BoxDecoration(
                color: selected ? p.accentSoft : p.cardAlt,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: selected ? p.accent : p.border,
                  width: selected ? 2 : 1,
                ),
              ),
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(icon, color: p.accent, size: 30),
                        const SizedBox(height: 6),
                        Text(
                          f.label,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: p.ink,
                            fontWeight: FontWeight.w700,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (selected)
                    Positioned(
                      right: 2,
                      top: -6,
                      child: Container(
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          color: p.accent,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          Icons.check_rounded,
                          size: 14,
                          color: p.onAccent,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    Widget phTile(
      _PhChoice choice,
      String label, {
      Widget? trailing,
      VoidCallback? onTap,
    }) {
      final selected = _phChoice == choice;
      return InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap ?? () => setState(() => _phChoice = choice),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
          child: Row(
            children: [
              Icon(
                selected
                    ? Icons.radio_button_checked_rounded
                    : Icons.radio_button_unchecked_rounded,
                color: selected ? p.accent : p.muted,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: p.ink, fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(width: 10),
              if (trailing != null) Flexible(child: trailing),
            ],
          ),
        ),
      );
    }

    return AquaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _stepHeader(context, 1, 'Select Fish Part'),
          const SizedBox(height: 12),
          Row(
            children: [
              part(FishPart.gills, Icons.waves_rounded),
              const SizedBox(width: 10),
              part(FishPart.eyes, Icons.visibility_outlined),
              const SizedBox(width: 10),
              part(FishPart.skinScales, Icons.grid_view_rounded),
            ],
          ),
          const SizedBox(height: 20),
          _stepHeader(context, 2, 'Fish / Session ID'),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('fish-id-field'),
                  controller: _fishId,
                  maxLength: 100,
                  onChanged: (_) => setState(() => _saved = false),
                  decoration: const InputDecoration(
                    counterText: '',
                    hintText: 'e.g. FISH001',
                    prefixIcon: Icon(Icons.sell_outlined),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              IconButton.filledTonal(
                tooltip: 'Suggest next ID',
                onPressed: () => setState(() {
                  _fishId.text = _nextId();
                  _saved = false;
                }),
                style: IconButton.styleFrom(minimumSize: const Size(52, 52)),
                icon: const Icon(Icons.qr_code_scanner_rounded),
              ),
            ],
          ),
          if (showPh) ...[
            const SizedBox(height: 20),
            _stepHeader(context, 3, 'Associated pH', hint: '(Optional)'),
            const SizedBox(height: 4),
            Text(
              'Select an actual recorded measurement for this fish/session. Historical pH stays separate from the visual prediction.',
              style: TextStyle(color: p.muted, fontSize: 12.5),
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: p.cardAlt,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: p.border),
              ),
              child: Column(
                children: [
                  phTile(_PhChoice.history, 'Select from History'),
                  if (_phChoice == _PhChoice.history)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(6, 2, 6, 8),
                      child: DropdownButtonFormField<String>(
                        key: ValueKey(
                          'ph-history-${history.length}-$_historyPhId',
                        ),
                        initialValue: history.any((m) => m.id == _historyPhId)
                            ? _historyPhId
                            : null,
                        isExpanded: true,
                        hint: const Text('Choose pH measurement…'),
                        items: [
                          for (final PhMeasurementRecord m in history)
                            DropdownMenuItem(
                              value: m.id,
                              child: Text(
                                '${m.fishOrSessionId} · ${m.ph.toStringAsFixed(2)} · ${formatDateTime(m.timestamp, prefs?.dateFormat ?? DateFormatStyle.usLong)}',
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                        onChanged: (v) => setState(() => _historyPhId = v),
                      ),
                    ),
                  if (_phChoice == _PhChoice.history && history.isEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                      child: Text(
                        'No confirmed pH record is linked to this fish/session ID yet.',
                        style: TextStyle(color: p.muted, fontSize: 12),
                      ),
                    ),
                  phTile(_PhChoice.none, 'No pH'),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _resultCard(BuildContext context) {
    final p = context.pal;
    final inspection = _inspection;
    final ai = inspection?.experimentalAi;
    final verdict = _verdict;
    final running = ai?.status == ExperimentalAiStatus.running;
    Widget body;
    if (inspection == null) {
      body = const EmptyHint(
        icon: Icons.auto_awesome_outlined,
        text:
            'Your result appears here after step 4. Follow steps 1 to 4 on the left (above on a phone).',
      );
    } else if (running) {
      body = const Padding(
        padding: EdgeInsets.symmetric(vertical: 36),
        child: Center(child: CircularProgressIndicator()),
      );
    } else if (verdict == null) {
      body = const SizedBox.shrink();
    } else {
      final color = ai?.displayPrediction == null ? p.inconclusive : p.accent;
      final confidence = ai?.modelScore;
      final rawOutputScore = verdict.unverifiedOutputScore;
      final failed = ai?.status != ExperimentalAiStatus.completed;
      final explanation = failed
          ? (ai?.message ?? 'Inference failed: ${inspection.reason}')
          : verdict.result == VisualFreshness.inconclusive
          ? (ai?.message ?? verdict.reason ?? inspection.reason)
          : interpretationText(_part, verdict.result);
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: p.cardAlt,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: p.border),
            ),
            child: Wrap(
              spacing: 24,
              runSpacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  children: [
                    Container(
                      width: 54,
                      height: 54,
                      decoration: BoxDecoration(
                        color: color,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        ai?.displayPrediction == null
                            ? Icons.help_outline_rounded
                            : Icons.science_outlined,
                        color: p.dark ? p.onAccent : Colors.white,
                        size: 32,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Experimental AI prediction',
                            style: TextStyle(color: p.muted, fontSize: 13),
                          ),
                          Text(
                            ai?.displayPrediction ??
                                (failed
                                    ? 'Unable to classify'
                                    : 'Inconclusive'),
                            key: const Key('primary-experimental-result'),
                            softWrap: true,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: color,
                              fontSize: 28,
                              fontWeight: FontWeight.w800,
                              height: 1.1,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      rawOutputScore == null
                          ? 'Model confidence score (uncalibrated)'
                          : 'Unverified model output',
                      style: TextStyle(color: p.muted, fontSize: 13),
                    ),
                    const SizedBox(height: 4),
                    StatusChip(
                      label: confidence != null
                          ? '${(confidence * 100).toStringAsFixed(1)}%'
                          : rawOutputScore != null
                          ? '${(rawOutputScore * 100).toStringAsFixed(1)}% · raw score'
                          : 'N/A',
                      color: confidence == null ? p.inconclusive : color,
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Text(
            ai?.lowConfidence == true
                ? 'Experimental AI prediction: ${ai!.displayPrediction} (low confidence, below ${(ai.model.experimentalThreshold * 100).toStringAsFixed(0)}%)'
                : 'Experimental AI prediction: ${ai?.experimentalPrediction ?? 'Inconclusive'}',
            key: const Key('camera-experimental-prediction'),
            style: TextStyle(color: p.ink, fontWeight: FontWeight.w700),
          ),
          const Text(
            'Official result: Inconclusive',
            key: Key('inspection-result'),
          ),
          const SizedBox(height: 8),
          Text('Model version: ${ai?.model.version ?? _model.version}'),
          Text('Analysis status: ${ai?.status.label ?? 'Unavailable'}'),
          const Text(
            'Validation status: independent freshness validation pending. Official classification disabled.',
          ),
          if (ai != null)
            AiInferenceDiagnostics(result: ai, imageSource: _imageSource),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: p.accentSoft.withValues(alpha: p.dark ? 0.6 : 1),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline_rounded, color: p.accent),
                const SizedBox(width: 10),
                Expanded(
                  child: Text.rich(
                    key: const Key('inspection-reason'),
                    TextSpan(
                      children: [
                        TextSpan(
                          text: 'Interpretation: ',
                          style: TextStyle(
                            color: p.ink,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        TextSpan(
                          text: explanation,
                          style: TextStyle(color: p.ink),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (!failed) ...[
            const SizedBox(height: 10),
            Text(
              verdict.unverifiedOutputScore == null
                  ? 'AI estimate only. It does not certify food safety.'
                  : 'Model mapping: UNVERIFIED. Output indices are not mapped to Fresh, Moderate, or Spoiled. The displayed score is a raw model output, not classification confidence. AI estimates do not certify food safety.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (verdict.unverifiedOutputScore == null &&
                SupabaseConfig.isValid) ...[
              const SizedBox(height: 12),
              ExplainResultPanel(
                request: ExplainRequest(
                  part: _part.label,
                  prediction: ai?.displayPrediction ?? 'Inconclusive',
                  score: confidence,
                  threshold: ai?.model.experimentalThreshold ?? 0.85,
                  ph: _associatedPh(),
                  modelVersion: ai?.model.version ?? _model.version,
                ),
                explain: _explainService.explain,
              ),
            ],
          ],
        ],
      );
    }
    return AquaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionHeader(
            icon: Icons.auto_awesome_outlined,
            title: 'AI Inspection Result',
            trailing: StatusChip(
              label: 'TFLite',
              color: p.accent,
              icon: Icons.memory_rounded,
              dense: true,
            ),
          ),
          const SizedBox(height: 14),
          body,
        ],
      ),
    );
  }

  Widget _summaryCard(BuildContext context, double inner) {
    final p = context.pal;
    final prefs = _prefs;
    final style = prefs?.dateFormat ?? DateFormatStyle.usLong;
    final inspection = _inspection;
    final ai = inspection?.experimentalAi;
    final completed = ai?.canSave == true && inspection?.isImageUsable == true;
    final ph = _associatedPh();
    final showPh = prefs?.showPhInInspection ?? true;
    Widget tile(IconData icon, String label, Widget value) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: p.accentSoft,
            shape: BoxShape.circle,
          ),
          child: Icon(icon, color: p.accent, size: 22),
        ),
        const SizedBox(width: 10),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: TextStyle(color: p.muted, fontSize: 12)),
              value,
            ],
          ),
        ),
      ],
    );
    TextStyle strong() =>
        TextStyle(color: p.ink, fontWeight: FontWeight.w800, fontSize: 14.5);
    return AquaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SectionHeader(
            icon: Icons.assignment_outlined,
            title: 'Measurement Summary',
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 22,
            runSpacing: 14,
            children: [
              if (showPh)
                tile(
                  Icons.science_outlined,
                  'pH Value',
                  Wrap(
                    spacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        ph == null ? 'N/A' : ph.toStringAsFixed(2),
                        style: strong().copyWith(fontSize: 20),
                      ),
                    ],
                  ),
                ),
              tile(
                Icons.memory_rounded,
                'Device',
                Text(
                  _demo ? 'DEMO-ESP32' : AppInfo.sensorDeviceLabel,
                  style: strong(),
                ),
              ),
              tile(
                Icons.calendar_month_outlined,
                'Inspection Time',
                Text(
                  inspection == null
                      ? 'N/A'
                      : formatDateTime(_analyzedAt, style),
                  style: strong(),
                ),
              ),
              tile(
                Icons.layers_outlined,
                'Fish Part',
                Text(_part.label, style: strong()),
              ),
              tile(
                Icons.photo_camera_back_outlined,
                'Image Source',
                Text(
                  _imageSource == 'esp32cam'
                      ? 'ESP32-CAM'
                      : _imageSource == 'gallery'
                      ? 'Gallery'
                      : 'Device camera',
                  style: strong(),
                ),
              ),
              if (_captureAt != null)
                tile(
                  Icons.schedule_rounded,
                  'Image Capture Time',
                  Text(formatDateTime(_captureAt!, style), style: strong()),
                ),
            ],
          ),
          if (_associatedMeasurement() case final measurement?) ...[
            const SizedBox(height: 10),
            Text(
              'Recorded pH measurement: ${measurement.id} · ${formatDateTime(measurement.timestamp, style)}',
            ),
          ],
          const SizedBox(height: 16),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              AquaButton(
                label: _saved
                    ? 'Saved to History'
                    : 'Save Inspection to History',
                icon: _saved
                    ? Icons.check_circle_outline_rounded
                    : Icons.save_outlined,
                busy: _saving,
                onPressed: completed && !_saved && !_busy && !_saving
                    ? _save
                    : null,
              ),
              AquaButton(
                label: 'Analyze Another Image',
                icon: Icons.refresh_rounded,
                kind: AquaButtonKind.outlined,
                onPressed: _busy
                    ? null
                    : () {
                        _clearResult();
                        setState(() => _fishId.text = _nextId());
                        _work(_fromGallery);
                      },
              ),
              AquaButton(
                label: 'Clear',
                icon: Icons.delete_outline_rounded,
                kind: AquaButtonKind.outlined,
                onPressed: inspection == null && _sourceBytes == null
                    ? null
                    : _clearResult,
              ),
            ],
          ),
          if (inspection != null &&
              !completed &&
              ai?.status != ExperimentalAiStatus.running)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                'Saving is available after image validation and the analysis status is resolved.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
        ],
      ),
    );
  }

  Widget? _regionCard(BuildContext context) {
    final preview = _preview;
    if (preview?.bytes == null) return null;
    final p = context.pal;
    return AquaCard(
      padding: EdgeInsets.zero,
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          tilePadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
          childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
          leading: Icon(Icons.crop_free_rounded, color: p.accent),
          title: Text(
            'Adjust region (optional)',
            style: TextStyle(color: p.ink, fontWeight: FontWeight.w700),
          ),
          subtitle: Text(
            'Rotate the image or select the ${_part.label.toLowerCase()} area for image descriptors. The model uses the full image.',
            style: TextStyle(color: p.muted, fontSize: 12.5),
          ),
          children: [
            Theme(
              data: AppTheme.light,
              child: FishRegionSelector(
                key: ValueKey('photo-$_imageRevision'),
                bytes: preview!.bytes!,
                width: preview.width,
                height: preview.height,
                part: _part,
                busy: _busy,
                onChanged: _regionChanged,
                onApply: (region) => _work(() => _applyRegion(region)),
                onRotate: () => _work(_rotate),
                onChangeImage: () => _work(_fromGallery),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _espCard(BuildContext context) {
    final p = context.pal;
    return AquaCard(
      padding: EdgeInsets.zero,
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          initiallyExpanded: _espOpen,
          tilePadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
          childrenPadding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
          leading: Icon(Icons.videocam_outlined, color: p.accent),
          title: Row(
            children: [
              Flexible(
                child: Text(
                  'ESP32-CAM',
                  style: TextStyle(color: p.ink, fontWeight: FontWeight.w800),
                ),
              ),
              const SizedBox(width: 8),
              StatusChip(label: 'Optional', color: p.inconclusive, dense: true),
            ],
          ),
          subtitle: Text(
            _cameraChecking ? 'Checking camera…' : _cameraStatusLabel,
            style: TextStyle(color: p.muted, fontSize: 12.5),
          ),
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 720),
              child: AspectRatio(
                aspectRatio: 4 / 3,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: ColoredBox(
                    color: const Color(0xFF0A202C),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (kIsWeb &&
                            !_securedCamera &&
                            (_previewConnection ==
                                    _PreviewConnection.connecting ||
                                _previewConnection == _PreviewConnection.live))
                          CameraWebStreamPreview(
                            key: ValueKey('web-mjpeg-$_streamGeneration'),
                            url: _streamUri.toString(),
                            onFirstFrame: _handleWebFirstFrame,
                            onError: _handleWebStreamError,
                          )
                        else if (_frame != null)
                          Image.memory(
                            _frame!,
                            gaplessPlayback: true,
                            fit: BoxFit.contain,
                            errorBuilder: (_, _, _) => const Center(
                              child: Text(
                                'Invalid camera frame',
                                style: TextStyle(color: Colors.white),
                              ),
                            ),
                          )
                        else
                          Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 300),
                              child: Padding(
                                padding: const EdgeInsets.all(16),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(
                                      Icons.videocam_outlined,
                                      color: Color(0xFF70C9C4),
                                      size: 46,
                                    ),
                                    const SizedBox(height: 10),
                                    Text(
                                      _previewPlaceholder,
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(
                                        color: Colors.white,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        Positioned(
                          top: 10,
                          left: 12,
                          right: 12,
                          child: Text(
                            _demo
                                ? 'SIMULATED CALIBRATION TARGET · ${_connected ? 'FRAME $_ticks' : 'OFFLINE'}'
                                : _cameraStatusLabel.toUpperCase(),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                AquaButton(
                  label: _previewConnecting
                      ? 'Cancel connection'
                      : _connected
                      ? 'Disconnect stream'
                      : 'Connect stream',
                  icon: _connected || _previewConnecting
                      ? Icons.link_off_rounded
                      : Icons.wifi_rounded,
                  busy: false,
                  onPressed: _busy
                      ? null
                      : () {
                          if (_connected || _previewConnecting) {
                            _disconnect();
                          } else {
                            unawaited(_open());
                          }
                        },
                ),
                AquaButton(
                  label: _imageSource == 'esp32cam' && _sourceBytes != null
                      ? 'Retake capture'
                      : 'Capture & analyze',
                  icon: Icons.camera_alt_outlined,
                  kind: AquaButtonKind.tonal,
                  onPressed: _busy ? null : () => _work(_fromEsp32),
                ),
                AquaButton(
                  label: 'Refresh camera',
                  icon: Icons.refresh_rounded,
                  kind: AquaButtonKind.outlined,
                  onPressed: _busy ? null : () => unawaited(_refreshCamera()),
                ),
              ],
            ),
            if (!_demo) ...[
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerLeft,
                child: AquaButton(
                  label: _cameraChecking
                      ? 'Checking camera…'
                      : 'Test connection',
                  icon: _cameraChecking
                      ? Icons.sync_rounded
                      : Icons.wifi_tethering_rounded,
                  kind: AquaButtonKind.outlined,
                  busy: _cameraChecking,
                  onPressed: _cameraChecking ? null : _testCameraConnection,
                ),
              ),
              if (_snapshotFallback)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    'Snapshot preview fallback · sequential JPEG refresh, not continuous live video.',
                    style: TextStyle(color: p.muted, fontSize: 12),
                  ),
                ),
            ],
            const SizedBox(height: 16),
            Wrap(
              spacing: 20,
              runSpacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SizedBox(
                  width: 220,
                  child: DropdownButtonFormField<int>(
                    key: ValueKey('$_resolution-$_controlRevision'),
                    isExpanded: true,
                    initialValue: _resolution,
                    decoration: const InputDecoration(labelText: 'Resolution'),
                    items: const [
                      DropdownMenuItem(value: 5, child: Text('QVGA 320 × 240')),
                      DropdownMenuItem(value: 8, child: Text('VGA 640 × 480')),
                      DropdownMenuItem(value: 9, child: Text('SVGA 800 × 600')),
                    ],
                    onChanged: (v) {
                      if (v == null) return;
                      _work(() async {
                        await _open();
                        if (!_demo) await _camera!.control('framesize', v);
                        if (mounted) {
                          setState(() {
                            _resolution = v;
                            if (_demo) _renderDemo();
                          });
                        }
                      });
                    },
                  ),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.flash_on_outlined, color: p.accent),
                    const SizedBox(width: 8),
                    Text(
                      'Flash',
                      style: TextStyle(
                        color: p.ink,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Switch(
                      key: const Key('camera-flash'),
                      value: _flash,
                      onChanged: (v) => _work(() => _setFlash(v)),
                    ),
                  ],
                ),
              ],
            ),
            if (!_demo) ...[
              const SizedBox(height: 14),
              Text(
                _securedCamera
                    ? 'Secured ESP32-CAM · stream port 81, controls and snapshot port 80.'
                    : 'Standard Arduino CameraWebServer · no password; stream port 81, snapshot port 80. Local network only; unencrypted and accessible to other LAN users.',
                style: TextStyle(color: p.muted, fontSize: 12.5),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _stream,
                onChanged: (_) => _cameraFieldsChanged(),
                decoration: const InputDecoration(
                  labelText: 'Stream base URL',
                  prefixIcon: Icon(Icons.link_rounded),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _control,
                onChanged: (_) => _cameraFieldsChanged(),
                decoration: const InputDecoration(
                  labelText: 'Control base URL',
                  prefixIcon: Icon(Icons.settings_ethernet_rounded),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _captureEndpoint,
                onChanged: (_) => _cameraFieldsChanged(),
                decoration: const InputDecoration(
                  labelText: 'Snapshot endpoint',
                  prefixIcon: Icon(Icons.image_search_rounded),
                ),
              ),
              const SizedBox(height: 12),
              if (_securedCamera) ...[
                TextField(
                  controller: _token,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'Camera password',
                    prefixIcon: Icon(Icons.key_rounded),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  'The password is used for this session only and is never stored.',
                  style: TextStyle(color: p.muted, fontSize: 12),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _recentCard(BuildContext context, double inner) {
    final p = context.pal;
    final style = _prefs?.dateFormat ?? DateFormatStyle.usLong;
    final rows = widget.data.inspections
        .where((e) => e.origin == InspectionOrigin.ai)
        .take(5)
        .toList();
    return AquaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionHeader(
            icon: Icons.history_rounded,
            title: 'Recent Inspections',
            trailing: TextButton.icon(
              onPressed: () => widget.onNavigate?.call(2),
              icon: const Icon(Icons.arrow_forward_rounded, size: 18),
              label: const Text('View All History'),
            ),
          ),
          const SizedBox(height: 8),
          if (rows.isEmpty)
            const EmptyHint(
              icon: Icons.photo_library_outlined,
              text: 'Saved inspections will be listed here.',
            )
          else
            for (final e in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: Row(
                  children: [
                    ImageThumb(
                      bytes: e.thumb,
                      storagePath: e.imageStoragePath,
                      size: 50,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '${e.fishLabel} · ${e.partLabel}',
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: p.ink,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            '${formatDateTime(e.timestamp, style)}${e.ph == null ? '' : ' · pH ${e.ph!.toStringAsFixed(2)}'}',
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: p.muted, fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        FreshnessChip(
                          e.result,
                          dense: true,
                          aiPrediction: e.aiPrediction,
                        ),
                        if (e.confidence != null)
                          Text(
                            '${(e.confidence! * 100).toStringAsFixed(1)}%',
                            style: TextStyle(color: p.muted, fontSize: 12),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }
}

class _OverlayButton extends StatelessWidget {
  const _OverlayButton({
    required this.icon,
    required this.tooltip,
    this.onPressed,
  });
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: tooltip,
    onPressed: onPressed,
    style: IconButton.styleFrom(
      backgroundColor: Colors.black.withValues(alpha: 0.55),
      foregroundColor: Colors.white,
      minimumSize: const Size(46, 46),
    ),
    icon: Icon(icon),
  );
}

class _CornerPainter extends CustomPainter {
  const _CornerPainter();
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white.withValues(alpha: 0.85)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    const m = 16.0, l = 32.0;
    void corner(double x, double y, double dx, double dy) {
      canvas.drawLine(Offset(x, y), Offset(x + dx * l, y), paint);
      canvas.drawLine(Offset(x, y), Offset(x, y + dy * l), paint);
    }

    corner(m, m, 1, 1);
    corner(size.width - m, m, -1, 1);
    corner(m, size.height - m, 1, -1);
    corner(size.width - m, size.height - m, -1, -1);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
