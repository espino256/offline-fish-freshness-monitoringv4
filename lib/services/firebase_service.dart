import 'dart:async';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:google_sign_in/google_sign_in.dart';

import '../firebase_options.dart';
import '../models/fish_sample.dart';
import '../models/experimental_ai.dart';
import '../models/image_region.dart';
import '../models/visual_inspection.dart';
import '../models/visual_inspection_history.dart';
import 'registration_service.dart';
import 'role_admin_service.dart';
import 'firestore_sync_service.dart';

class RegistrationSetupState {
  const RegistrationSetupState({
    required this.uid,
    required this.pending,
    this.warning,
  });
  final String uid;
  final bool pending;
  final String? warning;
}

abstract final class FirebaseService {
  static final registrationSetup = ValueNotifier<RegistrationSetupState?>(null);
  static String? _registrationName;
  static Future<void>? _initialization;
  static Future<void> initialize() async {
    if (isReady) return;
    await (_initialization ??= _initializeDefault());
  }

  static Future<void> _initializeDefault() async {
    try {
      await Firebase.initializeApp(
        options: DefaultFirebaseOptions.currentPlatform,
      );
    } finally {
      _initialization = null;
    }
  }

  static Future<void>? _googleInitialization;
  static Future<void> signInWithGoogle() async {
    if (!isReady) await initialize().timeout(const Duration(seconds: 15));
    if (kIsWeb) {
      await FirebaseAuth.instance.signInWithPopup(GoogleAuthProvider());
      return;
    }
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS &&
        defaultTargetPlatform != TargetPlatform.macOS) {
      throw UnsupportedError(
        'Google sign-in is supported on Android, iOS, macOS and web. Use email sign-in on this platform.',
      );
    }
    _googleInitialization ??= GoogleSignIn.instance.initialize();
    await _googleInitialization;
    final account = await GoogleSignIn.instance.authenticate();
    final token = account.authentication.idToken;
    if (token == null) {
      throw StateError(
        'Google did not return an ID token. Check OAuth configuration.',
      );
    }
    await FirebaseAuth.instance.signInWithCredential(
      GoogleAuthProvider.credential(idToken: token),
    );
  }

  static bool get isConfigured {
    try {
      final configuration = options;
      return configuration.apiKey.trim().isNotEmpty &&
          configuration.appId.trim().isNotEmpty &&
          configuration.projectId.trim().isNotEmpty &&
          (!kIsWeb || configuration.authDomain?.trim().isNotEmpty == true);
    } on UnsupportedError {
      return false;
    }
  }

  static FirebaseOptions get options => DefaultFirebaseOptions.currentPlatform;

  static bool get isReady =>
      Firebase.apps.any((app) => app.name == '[DEFAULT]');

  static Stream<User?> get authChanges {
    if (!isReady) return Stream.value(null);
    return FirebaseAuth.instance.userChanges();
  }

  static User? get currentUser =>
      isReady ? FirebaseAuth.instance.currentUser : null;

  static Future<User> signIn(String email, String password) async {
    if (!isReady) await initialize().timeout(const Duration(seconds: 15));
    final credential = await FirebaseAuth.instance.signInWithEmailAndPassword(
      email: email.trim(),
      password: password,
    );
    return credential.user!;
  }

  static Future<User> register({
    required String email,
    required String password,
    required String name,
  }) async {
    await initialize().timeout(const Duration(seconds: 15));
    final service = _registration;
    // Firebase createUser also signs in this user. No second login is needed.
    final user = await service.createAccount(email: email, password: password);
    _registrationName = name.trim();
    registrationSetup.value = RegistrationSetupState(
      uid: user.uid,
      pending: true,
    );
    unawaited(_finishRegistration(service, user, name.trim()));
    return user;
  }

  static Future<void> _finishRegistration(
    FirebaseRegistrationService service,
    User user,
    String name,
  ) async {
    String? warning;
    try {
      await service.complete(user: user, name: name);
      await RoleAdminService().ensureDefaultRole();
    } on RegistrationIncompleteException catch (error) {
      warning = error.message;
    } on Object {
      warning =
          'Account setup could not finish. Retry setup from the dashboard.';
    }
    if (registrationSetup.value?.uid == user.uid) {
      registrationSetup.value = RegistrationSetupState(
        uid: user.uid,
        pending: false,
        warning: warning,
      );
    }
  }

  static Future<void> retryPendingRegistrationSetup() async {
    _requireSignedIn();
    final user = currentUser!;
    final state = registrationSetup.value;
    if (state == null ||
        state.uid != user.uid ||
        state.pending ||
        _registrationName == null) {
      return;
    }
    registrationSetup.value = RegistrationSetupState(
      uid: user.uid,
      pending: true,
    );
    await _finishRegistration(_registration, user, _registrationName!);
  }

  static FirebaseRegistrationService get _registration =>
      FirebaseRegistrationService(
        auth: FirebaseAuth.instance,
        profiles: RealtimeRegistrationProfiles(FirebaseDatabase.instance),
        mirrorProfile: (_) => FirestoreSyncService.ensureCurrentUserProfile(),
      );

  static Future<void> retryRegistrationSetup({
    required String name,
    required String uid,
  }) async {
    _requireSignedIn();
    final user = currentUser!;
    if (user.uid != uid) {
      throw StateError(
        'Sign in to the account you just created before retrying setup.',
      );
    }
    await _registration.complete(user: user, name: name);
  }

  static Future<void> sendPasswordReset(String email) async {
    if (!isReady) await initialize().timeout(const Duration(seconds: 15));
    await FirebaseAuth.instance.sendPasswordResetEmail(email: email.trim());
  }

  static Future<void> signOut() async {
    _requireReady();
    await FirebaseAuth.instance.signOut();
  }

  /// Para sa live ESP32 pH at Freshness telemetry
  static Stream<DatabaseEvent> watchFishFreshness() {
    _requireReady();
    return FirebaseDatabase.instance.ref('FishSamples/current_reading').onValue;
  }

  static Stream<List<SensorReading>> watchReadings() {
    _requireReady();
    return FirebaseDatabase.instance
        .ref('readings')
        .limitToLast(100)
        .onValue
        .map((event) {
          final value = event.snapshot.value;
          if (value == null) return <SensorReading>[];
          if (value is! Map) {
            throw const FormatException('Firebase readings must be an object.');
          }
          final readings = value.entries
              .map(
                (entry) => SensorReading.fromFirebase(
                  entry.key.toString(),
                  entry.value,
                ),
              )
              .toList();
          readings.sort((a, b) => b.timestamp.compareTo(a.timestamp));
          return readings;
        });
  }

  static Stream<List<FishSample>> watchSamples() {
    _requireSignedIn();
    return FirebaseDatabase.instance.ref('samples').onValue.map((event) {
      final value = event.snapshot.value;
      if (value == null) return <FishSample>[];
      if (value is! Map) {
        throw const FormatException('Firebase samples must be an object.');
      }
      final samples = value.entries.map((entry) {
        if (entry.value is! Map) {
          throw const FormatException(
            'Firebase sample metadata must be an object.',
          );
        }
        return FishSample.fromJson(
          Map<String, dynamic>.from(entry.value as Map),
        );
      }).toList();
      samples.sort((a, b) => b.collectedAt.compareTo(a.collectedAt));
      return samples;
    });
  }

  static Stream<List<VisualAnalysisRecord>> watchAnalyses() {
    _requireReady();
    return FirebaseDatabase.instance
        .ref('analyses')
        .orderByChild('createdBy')
        .equalTo(currentUser?.uid ?? '__signed_out__')
        .onValue
        .map((event) {
          final value = event.snapshot.value;
          if (value == null) return <VisualAnalysisRecord>[];
          if (value is! Map) {
            throw const FormatException('Firebase analyses must be an object.');
          }
          final records = value.entries
              .map(
                (entry) => VisualAnalysisRecord.fromFirebase(
                  entry.key.toString(),
                  entry.value,
                ),
              )
              .toList();
          records.sort((a, b) => b.timestamp.compareTo(a.timestamp));
          return records;
        });
  }

  static Stream<List<VisualInspectionHistoryRecord>> watchVisualInspections() {
    _requireReady();
    return FirebaseDatabase.instance
        .ref('visual_inspections')
        .orderByChild('createdBy')
        .equalTo(currentUser?.uid ?? '__signed_out__')
        .onValue
        .map((event) {
          final value = event.snapshot.value;
          if (value == null) return <VisualInspectionHistoryRecord>[];
          if (value is! Map) {
            throw const FormatException(
              'Firebase visual inspections must be an object.',
            );
          }
          final records = value.entries
              .where(
                (entry) =>
                    entry.value is! Map ||
                    (entry.value as Map)['isDeleted'] != true,
              )
              .map(
                (entry) => VisualInspectionHistoryRecord.fromFirebase(
                  entry.key.toString(),
                  entry.value,
                ),
              )
              .toList();
          records.sort((a, b) => b.timestamp.compareTo(a.timestamp));
          return records;
        });
  }

  static Future<String> saveVisualInspection(
    VisualInspectionResult inspection,
    ExperimentalFishModel model,
  ) async {
    if (inspection.outcome != VisualFreshness.inconclusive) {
      throw StateError('Official visual freshness classification is disabled.');
    }
    _requireSignedIn();
    final user = currentUser!;
    final reference = FirebaseDatabase.instance
        .ref('visual_inspections')
        .push();
    final id = reference.key;
    if (id == null) throw StateError('Unable to create inspection record ID.');
    final measurements = inspection.measurements;
    final record = <String, Object?>{
      'part': inspection.part.name,
      'classification': inspection.classification,
      'imageUsable': inspection.isImageUsable,
      'width': inspection.width,
      'height': inspection.height,
      'experimentalModel': model.filename,
      'inferenceStatus': inspection.experimentalAi?.status.name ?? 'not_run',
      'timestamp': ServerValue.timestamp,
      'createdBy': user.uid,
      'revision': 1,
      'isDeleted': false,
      ..._finiteMeasurements(measurements),
    };
    await reference.set(record);
    return id;
  }

  static Map<String, Object> _finiteMeasurements(
    ImageRegionMeasurements? measurements,
  ) {
    final values = <String, Object>{};
    void add(String key, double? value) {
      if (value != null && value.isFinite) values[key] = value;
    }

    add('meanHue', measurements?.meanHue);
    add('meanSaturation', measurements?.meanSaturation);
    add('meanValue', measurements?.meanValue);
    add('redFraction', measurements?.redFraction);
    add('usableFraction', measurements?.usableFraction);
    return values;
  }

  static Stream<List<DeviceStatus>> watchDevices() {
    _requireReady();
    return FirebaseDatabase.instance.ref('devices').onValue.map((event) {
      final value = event.snapshot.value;
      if (value == null) return <DeviceStatus>[];
      if (value is! Map) {
        throw const FormatException('Firebase devices must be an object.');
      }
      return value.entries
          .map(
            (entry) =>
                DeviceStatus.fromFirebase(entry.key.toString(), entry.value),
          )
          .toList();
    });
  }

  static Stream<List<DeviceImageUpload>> watchDeviceUploads() {
    _requireSignedIn();
    return FirebaseDatabase.instance
        .ref('deviceUploads')
        .limitToLast(20)
        .onValue
        .map((event) {
          final value = event.snapshot.value;
          if (value == null) return <DeviceImageUpload>[];
          if (value is! Map) {
            throw const FormatException(
              'Firebase device uploads must be an object.',
            );
          }
          final uploads = value.entries
              .map(
                (entry) => DeviceImageUpload.fromFirebase(
                  entry.key.toString(),
                  entry.value,
                ),
              )
              .toList();
          uploads.sort((a, b) => b.timestamp.compareTo(a.timestamp));
          return uploads;
        });
  }

  static Future<void> saveSample(FishSample sample) async {
    _requireSignedIn();
    final userId = currentUser!.uid;
    final id = sample.id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    await FirebaseDatabase.instance.ref('samples/$id').set({
      ...sample.toJson(),
      'ownerUid': userId,
      'updatedBy': userId,
      'updatedAt': ServerValue.timestamp,
    });
  }

  static Future<void> deleteSample(String sampleId) async {
    _requireSignedIn();
    final id = sampleId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    await FirebaseDatabase.instance.ref('samples/$id').remove();
  }

  static Future<String> uploadAnalysis({
    required String sampleId,
    required Uint8List imageBytes,
    required String fileName,
    required double meanHue,
    required String classification,
    Map<String, double> hsvMetrics = const {},
  }) async {
    _requireSignedIn();
    final user = currentUser!;
    final safeSampleId = sampleId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    final safeFileName = fileName.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final path =
        'samples/$safeSampleId/images/'
        '${FirebaseDatabase.instance.ref('analyses').push().key}_$safeFileName';
    final reference = FirebaseStorage.instance.ref(path);
    await reference.putData(
      imageBytes,
      SettableMetadata(
        contentType: 'image/jpeg',
        customMetadata: {'ownerUid': user.uid},
      ),
    );
    try {
      await _saveAnalysisMetadata(
        sampleId: sampleId,
        storagePath: path,
        meanHue: meanHue,
        classification: classification,
        userId: user.uid,
        hsvMetrics: hsvMetrics,
      );
    } on Object catch (error) {
      try {
        await reference.delete();
      } on FirebaseException catch (cleanupError) {
        throw StateError(
          'Analysis metadata could not be saved ($error) and the uploaded '
          'image could not be removed (${cleanupError.message}).',
        );
      }
      rethrow;
    }
    return path;
  }

  static Future<void> saveAnalysisReference({
    required String sampleId,
    required String storagePath,
    required double meanHue,
    required String classification,
  }) async {
    _requireSignedIn();
    final safeSampleId = sampleId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    if (!storagePath.startsWith('samples/$safeSampleId/images/')) {
      throw ArgumentError.value(
        storagePath,
        'storagePath',
        'Must reference an image stored for the selected sample.',
      );
    }
    await _saveAnalysisMetadata(
      sampleId: sampleId,
      storagePath: storagePath,
      meanHue: meanHue,
      classification: classification,
      userId: currentUser!.uid,
    );
  }

  static Future<void> _saveAnalysisMetadata({
    required String sampleId,
    required String storagePath,
    required double meanHue,
    required String classification,
    required String userId,
    Map<String, double> hsvMetrics = const {},
  }) async {
    await FirebaseDatabase.instance.ref('analyses').push().set({
      'sampleId': sampleId,
      'storagePath': storagePath,
      'meanHue': meanHue,
      'classification': classification,
      'timestamp': ServerValue.timestamp,
      'createdBy': userId,
      ...hsvMetrics,
    });
  }

  static Future<Uint8List?> downloadImage(String storagePath) async {
    _requireSignedIn();
    // 10 MB max size download threshold
    return FirebaseStorage.instance.ref(storagePath).getData(10 * 1024 * 1024);
  }

  static void _requireReady() {
    if (!isReady) {
      throw StateError(
        'Firebase is not configured. Follow the README setup instructions.',
      );
    }
  }

  static void _requireSignedIn() {
    _requireReady();
    if (currentUser == null) {
      throw StateError('Sign in before syncing Firebase data.');
    }
  }
}
