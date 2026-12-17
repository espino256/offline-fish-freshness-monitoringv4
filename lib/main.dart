import 'dart:async';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'core/app_preferences.dart';
import 'core/app_info.dart';
import 'core/app_theme.dart';
import 'screens/app_shell.dart';
import 'screens/login_screen.dart';
import 'services/auth_session_controller.dart';
import 'services/cloud_history_service.dart';
import 'services/firebase_service.dart';
import 'services/guest_profile_store.dart';
import 'services/workspace_data.dart';
import 'widgets/auth_navigation.dart';
import 'widgets/soft_ui.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    for (final name in ['LICENSE.md', 'README.ijg', 'README.md']) {
      yield LicenseEntryWithLineBreaks([
        'libjpeg-turbo 2.1.4',
      ], await rootBundle.loadString('assets/licenses/libjpeg-turbo-$name'));
    }
  });
  runApp(const AquaSenseApp());
}

class AquaSenseApp extends StatefulWidget {
  const AquaSenseApp({super.key, this.initializeFirebase});
  final Future<void> Function()? initializeFirebase;
  @override
  State<AquaSenseApp> createState() => _AquaSenseAppState();
}

class _AquaSenseAppState extends State<AquaSenseApp> {
  final _preferences = AppPreferences();
  final _navigator = GlobalKey<NavigatorState>();
  AuthSessionController? _session;
  final _guestProfiles = GuestProfileStore();
  String? _observedSessionUid;
  String? _guestProfileId;
  bool _firebaseInitializing = true;
  int _firebaseInitializationAttempt = 0;
  String? _startupError;
  @override
  void initState() {
    super.initState();
    _preferences.load();
    unawaited(_initializeFirebase());
  }

  Future<void> _initializeFirebase() async {
    final attempt = ++_firebaseInitializationAttempt;
    if (mounted) {
      setState(() {
        _firebaseInitializing = true;
        _startupError = null;
      });
    }

    late final Future<void> initialization;
    try {
      initialization =
          widget.initializeFirebase?.call() ?? FirebaseService.initialize();
      await initialization.timeout(const Duration(seconds: 15));
      _firebaseInitializationSucceeded(attempt);
    } on TimeoutException catch (error) {
      _firebaseInitializationFailed(attempt, error);
      unawaited(_observeLateFirebaseInitialization(initialization, attempt));
    } on Object catch (error) {
      _firebaseInitializationFailed(attempt, error);
    }
  }

  Future<void> _observeLateFirebaseInitialization(
    Future<void> initialization,
    int attempt,
  ) async {
    try {
      await initialization;
      _firebaseInitializationSucceeded(attempt);
    } on Object catch (error) {
      _firebaseInitializationFailed(attempt, error);
    }
  }

  void _firebaseInitializationSucceeded(int attempt) {
    if (!mounted || attempt != _firebaseInitializationAttempt) return;
    setState(() {
      _firebaseInitializing = false;
      _startupError = null;
    });
    if (FirebaseService.isReady) _attachSession();
  }

  void _firebaseInitializationFailed(int attempt, Object error) {
    if (!mounted || attempt != _firebaseInitializationAttempt) return;
    setState(() {
      _firebaseInitializing = false;
      _startupError = authMessage(error);
    });
  }

  void _attachSession() {
    if (_session != null) return;
    _session = AuthSessionController(FirebaseAuth.instance);
    _observedSessionUid = _session!.user?.uid;
    _session!.addListener(_sessionChanged);
    _session!.start();
    if (mounted) setState(() {});
  }

  void _sessionChanged() {
    if (!mounted) return;
    final currentUid = _session?.user?.uid;
    if (currentUid != _observedSessionUid) {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      _observedSessionUid = currentUid;
    }
    setState(() {});
    if (_session?.user == null) {
      _navigator.currentState?.popUntil((route) => route.isFirst);
    }
  }

  void _authenticated(String uid) {
    if (!mounted) return;
    _attachSession();
    // accept() reads the SDK's currentUser immediately; no stream wait,
    // verification route, profile write or extra sign-in is on this path.
    AuthSessionNavigation(
      session: _session!,
      navigator: _navigator.currentState!,
    ).complete(uid);
    setState(() {
      _firebaseInitializing = false;
      _startupError = null;
    });
  }

  void _retryFirebase() {
    // A signed-in user can refresh without returning to the splash/login page.
    if (_session?.user != null) {
      _session!.accept(_session!.user!.uid);
      return;
    }
    unawaited(_initializeFirebase());
  }

  Future<void> _continueAsGuest() async {
    try {
      final profile = await _guestProfiles.getOrCreateActive();
      if (!mounted) return;
      setState(() {
        _guestProfileId = profile.id;
        _startupError = null;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(
        () => _startupError = 'Could not create a local guest profile: $error',
      );
    }
  }

  Future<void> _linkGuest(WorkspaceData data) async {
    final context = _navigator.currentContext;
    if (context == null || data.guestProfileId == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Link guest inspections?'),
        content: Text(
          'Sign in to upload this profile’s fish images and inspection records to your account’s private cloud storage. Local copies remain on this device. BLE pH readings are not included.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    if (FirebaseService.currentUser == null) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => LoginScreen(
            onRetry: _retryFirebase,
            onAuthenticated: _authenticated,
          ),
        ),
      );
    }

    final user = FirebaseService.currentUser;
    if (user == null) {
      if (context.mounted) {
        showNotice(context, 'Sign in was canceled; guest data remains local.');
      }
      return;
    }
    try {
      final result = await data.syncGuestInspections(
        authenticatedUid: user.uid,
        saveCloud: (draft) =>
            CloudHistoryService.saveInspection(draft, uid: user.uid),
        readCloudImagePath: (inspectionId) =>
            CloudHistoryService.confirmedImageObjectPath(
              inspectionId: inspectionId,
              uid: user.uid,
            ),
      );
      if (!context.mounted) return;
      if (result.failures.isEmpty && mounted) {
        setState(() => _guestProfileId = null);
      }
      final summary = result.failures.isEmpty
          ? 'Synced ${result.synced} guest inspection(s). Local copies remain available on this device.'
          : 'Synced ${result.synced}; ${result.failures.length} item(s) need retry. ${result.failures.first}';
      showNotice(context, summary);
    } on Object catch (error) {
      if (context.mounted) {
        showNotice(context, 'Guest sync failed; local data was kept: $error');
      }
    }
  }

  @override
  void dispose() {
    _session?.removeListener(_sessionChanged);
    _session?.dispose();
    _preferences.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PreferencesScope(
    preferences: _preferences,
    child: AnimatedBuilder(
      animation: _preferences,
      builder: (context, _) => MaterialApp(
        navigatorKey: _navigator,
        title: AppInfo.name,
        debugShowCheckedModeBanner: false,
        theme: _preferences.highContrast
            ? AppTheme.highContrast
            : AppTheme.light,
        builder: (context, child) =>
            OceanBackdrop(child: child ?? const SizedBox()),
        home: _home(),
      ),
    ),
  );
  Widget _home() {
    if (_guestProfileId != null) {
      return AppShell(
        key: ValueKey('guest-$_guestProfileId'),
        guestProfileId: _guestProfileId,
        onLinkGuest: _linkGuest,
      );
    }
    final user = _session?.user;
    if (user != null) {
      return AppShell(
        key: ValueKey(user.uid),
        userUid: user.uid,
        onRetryCloud: _retryFirebase,
      );
    }
    return LoginScreen(
      startupError:
          _startupError ??
          (!_firebaseInitializing &&
                  !FirebaseService.isReady &&
                  !FirebaseService.isConfigured
              ? 'Firebase authentication requires configuration. Add your local build configuration to sign in.'
              : null),
      authError: _session?.error,
      firebaseInitializing: _firebaseInitializing,
      onRetry: _retryFirebase,
      onAuthenticated: _authenticated,
      onContinueAsGuest: _continueAsGuest,
    );
  }
}
