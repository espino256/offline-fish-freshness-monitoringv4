import 'dart:async';

import 'package:flutter/material.dart';

import '../core/app_palette.dart';
import '../core/app_info.dart';
import '../core/app_preferences.dart';
import '../core/app_theme.dart';
import '../core/formatting.dart';
import '../models/station.dart';
import '../models/telemetry.dart';
import '../models/visual_inspection.dart';
import '../services/cloud_history_service.dart';
import '../services/demo_session.dart';
import '../services/firebase_service.dart';
import '../services/monitoring_repository.dart';
import '../services/sensor_monitor.dart';
import '../services/ble_ph_monitor.dart';
import '../services/role_admin_service.dart';
import '../services/station_service.dart';
import '../services/support_service.dart';
import '../services/ph_measurement_history_service.dart';
import '../services/firestore_sync_service.dart';
import '../services/workspace_data.dart';
import '../services/local_history_store.dart';
import '../services/human_inspection_access.dart';
import '../widgets/account_setup_notice.dart';
import '../widgets/aqua_brand_mark.dart';
import '../widgets/aqua_ui.dart';
import '../widgets/record_ph_dialog.dart';
import '../widgets/soft_ui.dart';
import '../widgets/station_bar.dart';
import 'camera_screen.dart';
import 'dashboard_screen.dart';
import 'history_screen.dart';
import 'settings_screen.dart';
import 'sensor_diagnostics_screen.dart';
import 'guide_screen.dart';
import 'support_screen.dart';
import 'unclaimed_captures_screen.dart';

class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    this.firebaseStartupError,
    this.onRetryCloud,
    this.userUid,
    this.guestProfileId,
    this.onLinkGuest,
  });
  final String? userUid;
  final String? guestProfileId;
  final Future<void> Function(WorkspaceData data)? onLinkGuest;
  final String? firebaseStartupError;
  final VoidCallback? onRetryCloud;
  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with WidgetsBindingObserver {
  Timer? _retryTimer;
  bool _humanCanSave = false;
  bool _refreshingPermissions = false;
  bool _retryingSync = false;
  bool _bleStarted = false;
  late final BlePhMonitor _bleMonitor = BlePhMonitor(
    onReading: (reading) {
      final data = _data;
      if (data == null) return Future<bool>.value(false);
      return data.recordBlePh(reading);
    },
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _retryTimer = Timer.periodic(
      const Duration(seconds: 45),
      (_) => unawaited(_refreshRole()),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refreshRole());
  }

  Future<void> _retrySynchronization() async {
    if (_demo || _guest || !mounted || _retryingSync) return;
    final uid = FirebaseService.currentUser?.uid;
    final data = _data;
    if (uid == null || data == null || data.ownerUid != uid) return;
    _retryingSync = true;
    try {
      await data.retryPendingInspections();
      await FirestoreSyncService.retryPending(uid: uid);
      data.mirrorPendingCount = await FirestoreSyncService.pendingCount(uid);
      if (mounted) setState(() {});
    } catch (error) {
      data.synchronizationError = error;
    } finally {
      _retryingSync = false;
    }
  }

  int _tab = 0, _revision = 0;
  String _role = 'Signed-in user';
  bool _inspector = false;
  bool _faculty = false;
  bool _superAdmin = false;
  StationService? _station;
  Stream<StationSession?>? _stationSession;
  DemoSession? _session;
  WorkspaceData? _data;

  static const labels = [
    'Dashboard',
    'Camera & AI Inspection',
    'History',
    'Settings',
  ];
  static const icons = [
    Icons.grid_view_rounded,
    Icons.photo_camera_outlined,
    Icons.history_rounded,
    Icons.settings_outlined,
  ];

  bool get _demo => _session?.enabled == true;
  bool get _guest => widget.guestProfileId != null;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final session = DemoScope.maybeOf(context);
    if (_data == null || _session != session) {
      _session = session;
      _connect();
    }
    if (!_demo && !_bleStarted) {
      _bleStarted = true;
      unawaited(_bleMonitor.initialize());
    }
    _data?.setMonitoringEnabled(
      PreferencesScope.maybeOf(context)?.liveSensor ?? true,
    );
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _data?.dispose();
    _bleMonitor.dispose();
    super.dispose();
  }

  void _connect() {
    final old = _data;
    final monitoring = PreferencesScope.maybeOf(context)?.liveSensor ?? true;
    if (_guest) {
      _data = WorkspaceData(
        live: Stream.value(const []),
        readings: Stream.value(const []),
        guestProfileId: widget.guestProfileId,
      );
      _role = 'Local guest';
      _inspector = false;
      _faculty = false;
      _superAdmin = false;
      _humanCanSave = false;
    } else if (_demo) {
      final s = _session!;
      _data = WorkspaceData(
        live: s.live,
        readings: s.history,
        confirmed: Stream.value(const []),
        visual: s.inspectionHistory,
        analyses: s.analyses,
        simulated: true,
        monitoringEnabled: monitoring,
      );
      _inspector = true;
    } else if (FirebaseService.isReady) {
      final uid = FirebaseService.currentUser?.uid;
      if (uid != null) {
        unawaited(
          FirestoreSyncService.ensureCurrentUserProfile(
            expectedUid: uid,
          ).catchError((_) {}),
        );
        unawaited(FirestoreSyncService.retryPending(uid: uid));
      }
      final repository = MonitoringRepository();
      final station = _station ??= StationService();
      _stationSession ??= station.watchCurrent();
      _data = WorkspaceData(
        live: const Stream<List<Telemetry>>.empty(),
        sensorMonitor: SensorMonitor(
          FirebaseSensorSource(),
          enabled: monitoring,
        ),
        monitoringEnabled: monitoring,
        readings: repository.watchHistory(),
        confirmed: CloudHistoryService.watchMeasurements(),
        visual: FirebaseService.watchVisualInspections(),
        analyses: FirebaseService.watchAnalyses(),
        ownerUid: uid,
        localStore: LocalHistoryStore(ownerUid: uid),
        isCurrentOwner: () => FirebaseService.currentUser?.uid == uid,
        canWriteCloud: _humanCanSave,
        cloudInspectionSaver: (draft) {
          final user = FirebaseService.currentUser;
          if (user == null) {
            throw StateError('Sign in before syncing Firebase data.');
          }
          return CloudHistoryService.saveInspection(draft, uid: user.uid).then((
            id,
          ) {
            // Credit the capture to whoever holds the lab station (or mark it
            // unclaimed). Never blocks or fails the save itself.
            if (_inspector) {
              unawaited(
                station.attribute(
                  kind: AttributionKind.captures,
                  recordId: id,
                  uid: user.uid,
                ),
              );
            }
            return id;
          });
        },
        cloudPhSaver:
            ({
              required double ph,
              required String status,
              required String fishId,
              required String source,
              Telemetry? liveReading,
            }) => PhMeasurementHistoryService()
                .saveMeasurement(
                  phValue: ph,
                  status: status,
                  fishOrSessionId: fishId,
                  source: source,
                  liveReading: liveReading,
                )
                .then((result) {
                  final uid = FirebaseService.currentUser?.uid;
                  if (uid != null && _inspector) {
                    unawaited(
                      station.attribute(
                        kind: AttributionKind.measurements,
                        recordId: result.id,
                        uid: uid,
                      ),
                    );
                  }
                  return result;
                }),
      );
      unawaited(_refreshRole());
    } else {
      _data = WorkspaceData(
        live: Stream.value(const []),
        readings: Stream.value(const []),
      );
    }
    if (old != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
  }

  Future<void> _refreshRole() async {
    if (_refreshingPermissions || _demo || _guest) return;
    final expectedUid = FirebaseService.currentUser?.uid;
    if (expectedUid == null) return;
    _refreshingPermissions = true;
    var accountChecked = false;
    try {
      final user = FirebaseService.currentUser!;
      await user.reload().timeout(const Duration(seconds: 15));
      accountChecked = true;
      var token = await FirebaseService.currentUser?.getIdTokenResult(true);
      final existingClaims = token?.claims ?? <String, dynamic>{};
      if (existingClaims['role'] != 'authenticated' ||
          existingClaims['app_role'] == null ||
          existingClaims['app_role'] == 'super_admin') {
        // Provision only missing/legacy claims. Ordinary background retries
        // must not consume an Edge Function invocation every 45 seconds.
        await RoleAdminService().ensureDefaultRole();
        token = await FirebaseService.currentUser?.getIdTokenResult(true);
      }
      if (!mounted || FirebaseService.currentUser?.uid != expectedUid) return;
      final claims = token?.claims ?? <String, dynamic>{};
      final hadCloudAccess = _humanCanSave;
      setState(() => _applyClaims(claims));
      // Permission-denied RTDB listeners are cancelled by the SDK. Start fresh
      // owner queries after onboarding/verification grants access.
      if (!hadCloudAccess && _humanCanSave) {
        _connect();
        if (mounted) setState(() => _revision++);
      }
      await _retrySynchronization();
    } catch (_) {
      // Existing trusted claims can still authorize writes if onboarding is
      // temporarily unreachable. Every upload performs fresh account checks.
      Map<String, dynamic> claims = {};
      if (accountChecked) {
        try {
          claims =
              (await FirebaseService.currentUser?.getIdTokenResult())?.claims ??
              {};
        } on Object {
          // Disabled/revoked sessions cannot recover cloud permission offline.
        }
      }
      if (!mounted || FirebaseService.currentUser?.uid != expectedUid) return;
      setState(() => _applyClaims(claims));
      showNotice(
        context,
        'Account setup could not refresh. Check your connection and retry from History.',
      );
    } finally {
      _refreshingPermissions = false;
    }
  }

  void _applyClaims(Map<String, dynamic> claims) {
    final verified = FirebaseService.currentUser?.emailVerified == true;
    final role = claims['app_role'] ?? claims['role'];
    final human = HumanInspectionAccess.isVerifiedHuman(verified, claims);
    _humanCanSave = HumanInspectionAccess.permits(verified, claims);
    // Existing trusted staff claims still authorize station/admin features
    // while missing Supabase claims await backend repair.
    _inspector = human && (role == 'inspector' || role == 'admin');
    _faculty = human && role == 'admin';
    _superAdmin = _faculty && claims['super_admin'] == true;
    _role = _superAdmin
        ? 'super_admin'
        : role is String
        ? role
        : 'Signed-in user';
    _data?.canWriteCloud = _humanCanSave;
  }

  void _refresh() {
    if (_demo) {
      _session!.refresh();
    } else if (_guest) {
      setState(() {
        _connect();
        _revision++;
      });
    } else {
      setState(() {
        _connect();
        _revision++;
      });
    }
    showNotice(
      context,
      _demo ? 'Demo telemetry refreshed.' : 'Workspace refreshed.',
    );
  }

  Future<void> _signOut() async {
    if (_guest) return;
    try {
      await FirebaseService.signOut();
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    } catch (_) {
      if (mounted) showNotice(context, 'Sign out failed. Please retry.');
    }
  }

  void _go(int tab) => setState(() => _tab = tab);

  void _toggleTheme(AppPreferences? prefs, bool dark) {
    if (prefs == null) {
      showNotice(context, 'Theme changes are unavailable in this session.');
      return;
    }
    prefs.update(
      () => prefs.themeMode = dark ? ThemeMode.light : ThemeMode.dark,
    );
  }

  String? _unavailableReason() {
    if (_demo) return null;
    if (_guest) return 'Guest mode uses local AI, History, and BLE data only.';
    if (!FirebaseService.isReady) {
      return 'Firebase is not connected. Reconnect cloud services in Settings.';
    }
    final user = FirebaseService.currentUser;
    if (user == null) return 'Sign in to view sensor pH readings.';
    if (!user.emailVerified) {
      return 'Verify your email using the Verify button above, then refresh the sensor feed.';
    }
    return null;
  }

  List<_Alert> _alerts(AppPreferences? prefs, Telemetry? latest) {
    final alerts = <_Alert>[];
    final style = prefs?.dateFormat ?? DateFormatStyle.usLong;
    if (prefs?.alertsEnabled == false) return alerts;
    final reason = _unavailableReason();
    if (reason != null) {
      alerts.add(
        _Alert(Icons.lock_outline_rounded, 'Cloud data unavailable', reason),
      );
    }
    if (latest != null && prefs?.liveSensor != false) {
      final stale = !_demo && latest.isStale(DateTime.now().toUtc());
      if (stale && (prefs?.alertOffline ?? true)) {
        alerts.add(
          _Alert(
            Icons.sensors_off_rounded,
            'ESP32 fish feed stale',
            'Last reading ${formatDateTime(latest.timestamp, style)}. Physical connectivity is unknown; inspect Serial STATUS.',
          ),
        );
      }
      if (!stale &&
          phBand(latest.ph) == VisualFreshness.spoiled &&
          (prefs?.alertSpoiled ?? true)) {
        alerts.add(
          _Alert(
            Icons.warning_amber_rounded,
            'Spoiled pH range',
            'Latest pH ${latest.ph.toStringAsFixed(2)} is at or above 7.2.',
          ),
        );
      }
    }
    final cutoff = DateTime.now().toUtc().subtract(const Duration(hours: 24));
    final spoiled = (_data?.inspections ?? const [])
        .where(
          (e) =>
              e.result == VisualFreshness.spoiled &&
              e.timestamp.isAfter(cutoff),
        )
        .length;
    if (spoiled > 0 && (prefs?.alertSpoiled ?? true)) {
      alerts.add(
        _Alert(
          Icons.set_meal_outlined,
          '$spoiled spoiled inspection${spoiled == 1 ? '' : 's'}',
          'Flagged by AI inspection in the last 24 hours.',
        ),
      );
    }
    return alerts;
  }

  void _showAlerts(List<_Alert> alerts) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      backgroundColor: context.pal.card,
      builder: (sheet) {
        final p = sheet.pal;
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(sheet).height * 0.7,
            ),
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
              children: [
                Text(
                  'Notifications',
                  style: Theme.of(sheet).textTheme.titleLarge,
                ),
                const SizedBox(height: 12),
                if (alerts.isEmpty)
                  const EmptyHint(
                    icon: Icons.notifications_none_rounded,
                    text: 'You are all caught up. No alerts right now.',
                  )
                else
                  for (final a in alerts)
                    Container(
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: p.cardAlt,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: p.border),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(a.icon, color: p.accent),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  a.title,
                                  style: TextStyle(
                                    color: p.ink,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  a.body,
                                  style: TextStyle(
                                    color: p.muted,
                                    fontSize: 13,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final prefs = PreferencesScope.maybeOf(context);
    final brightness =
        prefs?.resolveBrightness(MediaQuery.platformBrightnessOf(context)) ??
        Brightness.light;
    final theme = workspaceTheme(
      brightness,
      highContrast: prefs?.highContrast ?? false,
    );
    return Theme(
      data: theme,
      child: Builder(
        builder: (context) => Scaffold(
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) => _frame(
                context,
                constraints,
                prefs,
                brightness == Brightness.dark,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _frame(
    BuildContext context,
    BoxConstraints constraints,
    AppPreferences? prefs,
    bool dark,
  ) {
    final p = context.pal;
    final data = _data!;
    final wide = constraints.maxWidth >= 900;
    final short = constraints.maxHeight < 500;
    final unavailable = _unavailableReason();
    final content = switch (_tab) {
      0 => DashboardScreen(
        key: ValueKey('dashboard-$_revision'),
        data: data,
        bleMonitor: _demo ? null : _bleMonitor,
        onRefresh: _refresh,
        onNavigate: _go,
        onGuide: () => _openGuide(context),
        telemetryUnavailableReason: unavailable,
        onRecordPh: () => showRecordPhDialog(context, data),
      ),
      1 => CameraScreen(
        key: const ValueKey('camera'),
        data: data,
        telemetryUnavailableReason: unavailable,
        onRefreshTelemetry: _refresh,
        onNavigate: _go,
        canSyncToCloud: _humanCanSave && !_demo && !_guest,
      ),
      2 => HistoryScreen(
        key: ValueKey('history-$_revision'),
        data: data,
        onRefresh: _refresh,
      ),
      _ => SettingsScreen(
        key: const ValueKey('settings'),
        data: data,
        role: _role,
        isGuest: _guest,
        onLinkGuest: widget.onLinkGuest == null
            ? null
            : () => widget.onLinkGuest!(data),
        onRefresh: _refresh,
        onRetryCloud:
            widget.onRetryCloud ??
            () => showNotice(
              context,
              'Configure Firebase and rebuild to connect cloud services.',
            ),
        onSignOut: _signOut,
      ),
    };
    return Column(
      children: [
        ListenableBuilder(
          listenable: data,
          builder: (context, _) => _TopBar(
            compact: constraints.maxWidth < 700,
            medium: constraints.maxWidth < 1100,
            short: short,
            latest: data.latest,
            sensorState: data.sensorMonitor?.state,
            demo: _demo,
            guest: _guest,
            prefs: prefs,
            dark: dark,
            email:
                FirebaseService.currentUser?.email ??
                (_demo
                    ? 'Demo session'
                    : _guest
                    ? 'Local guest profile'
                    : 'Account'),
            alerts: _alerts(prefs, data.latest),
            onAlerts: () => _showAlerts(_alerts(prefs, data.latest)),
            onTheme: () => _toggleTheme(prefs, dark),
            support: !_demo && !_guest && FirebaseService.currentUser != null,
            onMenu: (value) {
              switch (value) {
                case 'support':
                  _openSupport(context);
                case 'guide':
                  _openGuide(context);
                case 'settings':
                  _go(3);
                case 'refresh':
                  _refresh();
                case 'signout':
                  unawaited(_signOut());
              }
            },
          ),
        ),
        Theme(
          data: AppTheme.light,
          child: _guest
              ? const SizedBox.shrink()
              : AccountSetupNotice(onVerified: _refresh),
        ),
        if (!_demo &&
            !_guest &&
            _inspector &&
            data.monitoringEnabled &&
            FirebaseService.currentUser?.emailVerified == true)
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              icon: const Icon(Icons.monitor_heart_outlined),
              label: const Text('Sensor Diagnostics'),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => Theme(
                    data: Theme.of(context),
                    child: const SensorDiagnosticsScreen(),
                  ),
                ),
              ),
            ),
          ),
        ?_stationBar(context, data, wide),
        Expanded(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              wide ? 20 : 8,
              4,
              wide ? 20 : 8,
              wide ? 16 : 6,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (wide) ...[
                  SizedBox(
                    width: 250,
                    child: _Sidebar(
                      selected: _tab,
                      onSelect: _go,
                      footer: _demo
                          ? 'Sandbox session Â· no cloud writes'
                          : null,
                    ),
                  ),
                  const SizedBox(width: 16),
                ],
                Expanded(
                  child: Container(
                    decoration: BoxDecoration(
                      color: p.page,
                      borderRadius: BorderRadius.circular(wide ? 28 : 22),
                      boxShadow: p.cardShadow,
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: content,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (!wide)
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
            child: Container(
              decoration: BoxDecoration(
                color: p.page,
                borderRadius: BorderRadius.circular(22),
                boxShadow: p.cardShadow,
              ),
              child: NavigationBar(
                height: short ? 60 : 70,
                labelBehavior: short
                    ? NavigationDestinationLabelBehavior.alwaysHide
                    : NavigationDestinationLabelBehavior.alwaysShow,
                selectedIndex: _tab,
                onDestinationSelected: _go,
                destinations: [
                  for (var i = 0; i < labels.length; i++)
                    NavigationDestination(
                      icon: Icon(icons[i]),
                      label: i == 1 && constraints.maxWidth < 600
                          ? 'Inspect'
                          : labels[i],
                      tooltip: labels[i],
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

extension on _AppShellState {
  void _openGuide(BuildContext context) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => Theme(
        data: Theme.of(context),
        child: GuideScreen(faculty: _faculty),
      ),
    ),
  );

  void _openSupport(BuildContext context) {
    final user = FirebaseService.currentUser;
    if (user == null) return;
    final service = SupportService();
    final name = (user.displayName?.trim().isNotEmpty ?? false)
        ? user.displayName!.trim()
        : (user.email ?? '').split('@').first;
    // Unverified accounts have no token-verified staff access, so only show
    // the inbox to verified faculty / super admin.
    final staff = _faculty && user.emailVerified;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Theme(
          data: Theme.of(context),
          child: SupportScreen(
            mine: service.watchMine(user.uid),
            onSubmit: (category, subject, message, related) => service.submit(
              uid: user.uid,
              email: user.email,
              name: name,
              category: category,
              subject: subject,
              message: message,
              relatedRecordId: related,
            ),
            inbox: staff ? service.watchAll() : null,
            onHandle: staff
                ? (ticket, status, response) => service.handle(
                    ticketId: ticket.id,
                    handlerUid: user.uid,
                    handlerName: name,
                    status: status,
                    response: response,
                  )
                : null,
          ),
        ),
      ),
    );
  }

  Widget? _stationBar(BuildContext context, WorkspaceData data, bool wide) {
    final user = FirebaseService.currentUser;
    final station = _station;
    final stream = _stationSession;
    if (_demo ||
        _guest ||
        !_inspector ||
        user == null ||
        !user.emailVerified ||
        station == null ||
        stream == null) {
      return null;
    }
    final accountName = (user.displayName?.trim().isNotEmpty ?? false)
        ? user.displayName!.trim()
        : (user.email ?? 'Signed-in user').split('@').first;
    return Padding(
      padding: EdgeInsets.fromLTRB(wide ? 20 : 8, 4, wide ? 20 : 8, 0),
      child: StationBar(
        session: stream,
        uid: user.uid,
        accountName: accountName,
        faculty: _faculty,
        onStartMine: (section) => station.startForAccount(
          uid: user.uid,
          name: accountName,
          section: section,
        ),
        onStartWalkIn: (name, section) => station.startForWalkIn(
          startedBy: user.uid,
          name: name,
          section: section,
        ),
        onEnd: () => station.end(uid: user.uid, faculty: _faculty),
        onHeartbeat: station.heartbeat,
        onOpenUnclaimed: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => Theme(
              data: Theme.of(context),
              child: UnclaimedCapturesScreen(
                data: data,
                attributions: station.watchAttributions(
                  AttributionKind.captures,
                ),
                sessions: station.watchRecentSessions(),
                onAssign: (capture, existing, holder, sessionId) =>
                    station.assign(
                      kind: AttributionKind.captures,
                      recordId: capture.id,
                      facultyUid: user.uid,
                      holder: holder,
                      existing: existing,
                      sessionId: sessionId,
                    ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Alert {
  const _Alert(this.icon, this.title, this.body);
  final IconData icon;
  final String title, body;
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({required this.selected, required this.onSelect, this.footer});
  final int selected;
  final ValueChanged<int> onSelect;
  final String? footer;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    return Container(
      decoration: BoxDecoration(
        color: p.page,
        borderRadius: BorderRadius.circular(28),
        boxShadow: p.cardShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(14, 22, 14, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
                    child: Text(
                      'WORKSPACE',
                      style: TextStyle(
                        color: p.muted,
                        fontSize: 11.5,
                        letterSpacing: 1.6,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  for (var i = 0; i < _AppShellState.labels.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: _NavTile(
                        icon: _AppShellState.icons[i],
                        label: _AppShellState.labels[i],
                        selected: selected == i,
                        onTap: () => onSelect(i),
                      ),
                    ),
                  if (footer != null)
                    Padding(
                      padding: const EdgeInsets.all(8),
                      child: Text(
                        footer!,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: p.muted, fontSize: 12),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const WaveArt(height: 150),
        ],
      ),
    );
  }
}

class _NavTile extends StatelessWidget {
  const _NavTile({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final fg = selected ? p.onAccent : p.ink;
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: Material(
        color: selected ? p.accent : p.card,
        borderRadius: BorderRadius.circular(16),
        elevation: 0,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: selected ? Colors.transparent : p.border,
              ),
            ),
            child: Row(
              children: [
                Icon(icon, color: selected ? p.onAccent : p.accent, size: 24),
                const SizedBox(width: 14),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: fg,
                      fontWeight: FontWeight.w700,
                      fontSize: 14.5,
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
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.compact,
    required this.medium,
    required this.short,
    required this.latest,
    this.sensorState,
    required this.demo,
    required this.guest,
    required this.prefs,
    required this.dark,
    required this.email,
    required this.alerts,
    required this.onAlerts,
    required this.onTheme,
    required this.onMenu,
    this.support = false,
  });
  final bool compact, medium, short, demo, guest, dark, support;
  final Telemetry? latest;
  final SensorState? sensorState;
  final AppPreferences? prefs;
  final String email;
  final List<_Alert> alerts;
  final VoidCallback onAlerts, onTheme;
  final ValueChanged<String> onMenu;

  Widget _roundButton({
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
    int badge = 0,
  }) {
    final button = IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      style: IconButton.styleFrom(
        backgroundColor: Colors.white.withValues(alpha: 0.12),
        foregroundColor: Colors.white,
        minimumSize: const Size(44, 44),
      ),
      icon: Icon(icon, size: 22),
    );
    if (badge == 0) return button;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        button,
        Positioned(
          right: 4,
          top: 4,
          child: IgnorePointer(
            child: Container(
              width: 11,
              height: 11,
              decoration: BoxDecoration(
                color: const Color(0xFFFF5A5A),
                shape: BoxShape.circle,
                border: Border.all(color: const Color(0xFF123F50), width: 1.5),
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final style = prefs?.dateFormat ?? DateFormatStyle.usLong;
    final paused = prefs?.liveSensor == false;
    final stale =
        latest == null || (!demo && latest!.isStale(DateTime.now().toUtc()));
    final online =
        !paused &&
        (sensorState == null ? !stale : sensorState == SensorState.online);
    final statusColor = paused
        ? const Color(0xFFB8C7CC)
        : online
        ? const Color(0xFF3DDC84)
        : const Color(0xFFFFB84D);
    final statusText = paused
        ? 'Live paused'
        : online
        ? 'ESP32 Online'
        : 'ESP32 ${sensorState?.label ?? (latest == null ? 'NO DATA' : 'STALE')}';
    final updated = latest == null
        ? 'No data yet'
        : formatDateTime(latest!.timestamp, style);

    final statusPill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF0B3B32).withValues(alpha: online ? 0.85 : 0.0),
        border: Border.all(color: statusColor.withValues(alpha: 0.7)),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: statusColor,
              shape: BoxShape.circle,
            ),
          ),
          if (!compact) ...[
            const SizedBox(width: 8),
            Text(
              statusText,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w700,
                fontSize: 13,
              ),
            ),
          ],
        ],
      ),
    );

    final avatar = CircleAvatar(
      radius: 20,
      backgroundColor: const Color(0xFF4DD0C8),
      child: Text(
        initialOf(email),
        style: const TextStyle(
          color: Color(0xFF05303A),
          fontWeight: FontWeight.w800,
        ),
      ),
    );

    final userMenu = PopupMenuButton<String>(
      tooltip: 'Account menu',
      onSelected: onMenu,
      offset: const Offset(0, 48),
      itemBuilder: (_) => [
        const PopupMenuItem(
          value: 'guide',
          child: ListTile(
            leading: Icon(Icons.menu_book_outlined),
            title: Text('How to use'),
            dense: true,
          ),
        ),
        if (support)
          const PopupMenuItem(
            value: 'support',
            child: ListTile(
              leading: Icon(Icons.help_outline),
              title: Text('Help & complaints'),
              dense: true,
            ),
          ),
        const PopupMenuItem(
          value: 'settings',
          child: ListTile(
            leading: Icon(Icons.settings_outlined),
            title: Text('Settings'),
            dense: true,
          ),
        ),
        const PopupMenuItem(
          value: 'refresh',
          child: ListTile(
            leading: Icon(Icons.refresh_rounded),
            title: Text('Refresh workspace'),
            dense: true,
          ),
        ),
        if (!guest)
          const PopupMenuItem(
          value: 'signout',
          child: ListTile(
            leading: Icon(Icons.logout_rounded),
            title: Text('Sign out'),
            dense: true,
          ),
        ),
      ],
      child: Padding(
        padding: const EdgeInsets.all(2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            avatar,
            if (!medium) ...[
              const SizedBox(width: 10),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 190),
                child: Text(
                  email,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const Icon(
                Icons.keyboard_arrow_down_rounded,
                color: Colors.white,
              ),
            ],
          ],
        ),
      ),
    );

    final brand = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        AquaBrandMark(size: short ? 34 : 42),
        const SizedBox(width: 10),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              AppInfo.name,
              maxLines: short ? 2 : 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: Colors.white,
                fontSize: short ? 15 : 20,
                fontWeight: FontWeight.w800,
                height: 1.1,
              ),
            ),
            if (!short)
              Text(
                AppInfo.tagline.toUpperCase(),
                style: TextStyle(
                  color: Color(0xFFC5DDE2),
                  fontSize: 9,
                  letterSpacing: 1.1,
                ),
              ),
          ],
        ),
      ],
    );

    final infoText = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!medium) ...[
          Text(
            'Device: ${demo ? 'DEMO-ESP32' : 'ESP32 DevKit V1'}',
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
          const SizedBox(width: 14),
          Icon(
            paused || !online ? Icons.wifi_off_rounded : Icons.wifi_rounded,
            color: Colors.white,
            size: 22,
          ),
          const SizedBox(width: 14),
        ],
        if (!compact)
          Text(
            'Last update: $updated',
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
      ],
    );

    return Padding(
      padding: EdgeInsets.fromLTRB(
        compact ? 12 : 24,
        short ? 6 : 12,
        compact ? 8 : 24,
        compact ? 6 : 12,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: brand,
                ),
              ),
              const Spacer(),
              Flexible(
                flex: 3,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      statusPill,
                      const SizedBox(width: 14),
                      infoText,
                      const SizedBox(width: 8),
                      _roundButton(
                        icon: Icons.menu_book_outlined,
                        tooltip: 'How to use',
                        onPressed: () => onMenu('guide'),
                      ),
                      const SizedBox(width: 4),
                      _roundButton(
                        icon: Icons.notifications_none_rounded,
                        tooltip: alerts.isEmpty
                            ? 'Notifications'
                            : 'Notifications (${alerts.length})',
                        onPressed: onAlerts,
                        badge: alerts.length,
                      ),
                      const SizedBox(width: 4),
                      _roundButton(
                        icon: dark
                            ? Icons.light_mode_outlined
                            : Icons.dark_mode_outlined,
                        tooltip: dark
                            ? 'Switch to light mode'
                            : 'Switch to dark mode',
                        onPressed: onTheme,
                      ),
                      const SizedBox(width: 8),
                      userMenu,
                    ],
                  ),
                ),
              ),
            ],
          ),
          if (compact)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '$statusText Â· $updated',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFFC5DDE2),
                    fontSize: 11.5,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
