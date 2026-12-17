import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../core/app_info.dart';
import '../core/app_palette.dart';
import '../core/app_preferences.dart';
import '../core/formatting.dart';
import '../models/experimental_ai.dart';
import '../models/visual_inspection.dart';
import '../services/firebase_service.dart';
import '../services/camera_service.dart';
import '../services/workspace_data.dart';
import '../widgets/aqua_ui.dart';
import '../widgets/sensor_management_panel.dart';
import '../widgets/soft_ui.dart';
import 'history_screen.dart';

enum _Section {
  general('General', Icons.settings_outlined),
  account('Account', Icons.account_circle_outlined),
  devices('Devices & Sensors', Icons.memory_rounded),
  ai('AI Model', Icons.layers_outlined),
  data('Data & History', Icons.storage_rounded),
  notifications('Notifications', Icons.notifications_none_rounded),
  appearance('Appearance', Icons.desktop_windows_outlined),
  system('System', Icons.info_outline_rounded);

  const _Section(this.label, this.icon);
  final String label;
  final IconData icon;
}

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.data,
    required this.onRefresh,
    required this.onRetryCloud,
    required this.role,
    this.isGuest = false,
    this.onLinkGuest,
    this.onSignOut,
    this.cameraServiceFactory,
  });
  final WorkspaceData data;
  final VoidCallback onRefresh, onRetryCloud;
  final String role;
  final bool isGuest;
  final Future<void> Function()? onLinkGuest;
  final VoidCallback? onSignOut;
  final CameraServiceFactory? cameraServiceFactory;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  _Section _section = _Section.general;
  bool _busy = false;
  bool _cameraChecking = false;
  String? _cameraStatus;
  DateTime? _cameraVerifiedAt;
  Timer? _cameraStatusTimer;
  String? _cameraConfigKey;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final prefs = PreferencesScope.maybeOf(context);
    if (prefs == null) return;
    final next = _cameraKey(prefs);
    if (_cameraConfigKey != null && _cameraConfigKey != next) {
      _cameraStatusTimer?.cancel();
      _cameraStatusTimer = null;
      _cameraVerifiedAt = null;
      _cameraStatus = null;
    }
    _cameraConfigKey = next;
  }

  String _cameraKey(AppPreferences prefs) =>
      '${prefs.camMode.name}|${prefs.camStreamUrl}|${prefs.camControlUrl}|${prefs.camCaptureUrl}';

  @override
  void dispose() {
    _cameraStatusTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final prefs = PreferencesScope.maybeOf(context);
    return LayoutBuilder(
      builder: (context, c) {
        final pad = c.maxWidth < 600 ? 14.0 : 24.0;
        final inner = c.maxWidth - pad * 2;
        final wide = inner >= 820;
        final menu = wide
            ? AquaCard(
                padding: const EdgeInsets.all(10),
                child: Column(
                  children: [
                    for (final s in _Section.values)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: _MenuTile(
                          section: s,
                          selected: s == _section,
                          onTap: () => setState(() => _section = s),
                        ),
                      ),
                  ],
                ),
              )
            : SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final s in _Section.values)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ChoiceChip(
                          avatar: Icon(
                            s.icon,
                            size: 18,
                            color: s == _section ? p.onAccent : p.accent,
                          ),
                          label: Text(s.label),
                          selected: s == _section,
                          showCheckmark: false,
                          selectedColor: p.accent,
                          backgroundColor: p.card,
                          side: BorderSide(color: p.border),
                          labelStyle: TextStyle(
                            color: s == _section ? p.onAccent : p.ink,
                            fontWeight: FontWeight.w700,
                          ),
                          onSelected: (_) => setState(() => _section = s),
                        ),
                      ),
                  ],
                ),
              );
        final body = prefs == null
            ? const AquaCard(
                child: Text(
                  'Open settings from the ${AppInfo.name} workspace to change preferences.',
                ),
              )
            : _body(context, prefs, wide ? inner - 280 : inner);
        return ListView(
          padding: EdgeInsets.fromLTRB(pad, 20, pad, 28),
          children: [
            Row(
              children: [
                Icon(Icons.settings_outlined, size: 32, color: p.accent),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Settings',
                        style: Theme.of(context).textTheme.headlineMedium,
                      ),
                      const Text(
                        'Manage your account, devices, AI model, data, and application preferences',
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            _appHeader(context),
            const SizedBox(height: 16),
            if (wide)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(width: 264, child: menu),
                  const SizedBox(width: 16),
                  Expanded(child: body),
                ],
              )
            else ...[
              menu,
              const SizedBox(height: 14),
              body,
            ],
          ],
        );
      },
    );
  }

  Widget _appHeader(BuildContext context) {
    final p = context.pal;
    return AquaCard(
      child: Wrap(
        spacing: 22,
        runSpacing: 14,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 60,
                height: 60,
                decoration: BoxDecoration(
                  gradient: LinearGradient(colors: [p.accent, p.accentDeep]),
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Icon(Icons.waves_rounded, color: p.onAccent, size: 36),
              ),
              const SizedBox(width: 14),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      AppInfo.name,
                      maxLines: 2,
                      softWrap: true,
                      style: TextStyle(
                        color: p.ink,
                        fontSize: 22,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    Text(
                      AppInfo.tagline,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: p.muted),
                    ),
                  ],
                ),
              ),
            ],
          ),
          _kv('Version', 'v${AppInfo.version}'),
          _kv('Build', AppInfo.build),
        ],
      ),
    );
  }

  Widget _kv(String k, String v) {
    final p = context.pal;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(k, style: TextStyle(color: p.muted, fontSize: 12)),
        Text(
          v,
          style: TextStyle(
            color: p.ink,
            fontWeight: FontWeight.w800,
            fontSize: 16,
          ),
        ),
      ],
    );
  }

  Widget _body(BuildContext context, AppPreferences prefs, double width) {
    final p = context.pal;
    final children = switch (_section) {
      _Section.general => _general(context, prefs, width),
      _Section.account => _account(context),
      _Section.devices => _devices(context, prefs),
      _Section.ai => _ai(context, prefs),
      _Section.data => _dataSection(context, prefs),
      _Section.notifications => _notifications(context, prefs),
      _Section.appearance => _appearance(context, prefs),
      _Section.system => _system(context),
    };
    return AquaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${_section.label} Settings',
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 14),
          ...children,
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: p.accentSoft.withValues(alpha: p.dark ? 0.5 : 1),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                Icon(Icons.info_outline_rounded, color: p.accent, size: 20),
                const SizedBox(width: 10),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(
                          text: 'Note: ',
                          style: TextStyle(
                            color: p.ink,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        TextSpan(
                          text:
                              'These settings apply to this device. Changes are saved automatically.',
                          style: TextStyle(color: p.ink),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------- Section UIs

  Widget _row({
    required IconData icon,
    required String title,
    required String subtitle,
    required Widget control,
    bool stacked = false,
  }) {
    final p = context.pal;
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = stacked || constraints.maxWidth < 420;
        final head = Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: p.accentSoft,
                shape: BoxShape.circle,
              ),
              child: Icon(icon, color: p.accent, size: 22),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(color: p.ink, fontWeight: FontWeight.w800),
                  ),
                  Text(
                    subtitle,
                    style: TextStyle(color: p.muted, fontSize: 12.5),
                  ),
                ],
              ),
            ),
            if (!compact) ...[const SizedBox(width: 10), control],
          ],
        );
        return Container(
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: p.cardAlt,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: p.border),
          ),
          child: compact
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [head, const SizedBox(height: 12), control],
                )
              : head,
        );
      },
    );
  }

  Widget _switchRow(
    IconData icon,
    String title,
    String subtitle,
    bool value,
    ValueChanged<bool> onChanged,
  ) => _row(
    icon: icon,
    title: title,
    subtitle: subtitle,
    control: Switch(value: value, onChanged: onChanged),
  );

  Widget _dropdownRow<T>({
    required IconData icon,
    required String title,
    required String subtitle,
    required T value,
    required List<(T, String)> items,
    required ValueChanged<T> onChanged,
  }) => _row(
    icon: icon,
    title: title,
    subtitle: subtitle,
    stacked: true,
    control: DropdownButtonFormField<T>(
      key: ValueKey('$title-$value'),
      initialValue: value,
      isExpanded: true,
      items: [
        for (final (v, label) in items)
          DropdownMenuItem<T>(
            value: v,
            child: Text(label, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: (v) {
        if (v != null) onChanged(v);
      },
    ),
  );

  List<Widget> _general(
    BuildContext context,
    AppPreferences prefs,
    double width,
  ) {
    return [
      _dropdownRow<String>(
        icon: Icons.language_rounded,
        title: 'Language',
        subtitle:
            'Select the application language. English is currently the only language available.',
        value: 'en',
        items: const [('en', 'English')],
        onChanged: (_) {},
      ),
      _dropdownRow<DateFormatStyle>(
        icon: Icons.calendar_month_outlined,
        title: 'Date & Time Format',
        subtitle:
            'Display format for dates and time. Example: ${formatDateTime(DateTime.now(), prefs.dateFormat)}',
        value: prefs.dateFormat,
        items: [for (final s in DateFormatStyle.values) (s, s.label)],
        onChanged: (v) => prefs.update(() => prefs.dateFormat = v),
      ),
      _dropdownRow<FishPart>(
        icon: Icons.set_meal_outlined,
        title: 'Default Fish Part',
        subtitle: 'Default part when opening AI inspection.',
        value: prefs.defaultPart,
        items: [for (final f in FishPart.values) (f, f.label)],
        onChanged: (v) => prefs.update(() => prefs.defaultPart = v),
      ),
      _switchRow(
        Icons.cloud_upload_outlined,
        'Auto Save Results',
        'Automatically save inspection results to history.',
        prefs.autoSave,
        (v) => prefs.update(() => prefs.autoSave = v),
      ),
      _switchRow(
        Icons.science_outlined,
        'Show pH in Inspection',
        'Display the latest or linked pH value in AI results.',
        prefs.showPhInInspection,
        (v) => prefs.update(() => prefs.showPhInInspection = v),
      ),
      _switchRow(
        Icons.monitor_heart_outlined,
        'Enable Live Sensor Monitoring',
        'Show real-time pH from the ESP32 device.',
        prefs.liveSensor,
        (v) {
          widget.data.setMonitoringEnabled(v);
          prefs.update(() => prefs.liveSensor = v);
        },
      ),
    ];
  }

  List<Widget> _account(BuildContext context) {
    final p = context.pal;
    if (widget.isGuest) {
      return [
        ListTile(
          leading: Icon(Icons.offline_bolt_outlined, color: p.accent),
          title: const Text('Local guest profile'),
          subtitle: Text('Profile ${widget.data.guestProfileId}'),
        ),
        const ListTile(
          leading: Icon(Icons.lock_outline_rounded),
          title: Text('Stored on this device'),
          subtitle: Text(
            'AI inspections, images, and BLE readings stay private to this local profile. Sign in and explicitly confirm before linking cloud services.',
          ),
        ),
        if (widget.onLinkGuest != null)
          AquaButton(
            label: 'Link to an account / retry sync',
            icon: Icons.cloud_upload_outlined,
            kind: AquaButtonKind.tonal,
            busy: _busy,
            onPressed: () async {
              setState(() => _busy = true);
              try {
                await widget.onLinkGuest!.call();
              } finally {
                if (mounted) setState(() => _busy = false);
              }
            },
          ),
      ];
    }
    final user = FirebaseService.currentUser;
    final verified = user?.emailVerified ?? false;
    return [
      _row(
        icon: Icons.mail_outline_rounded,
        title: 'Email',
        subtitle: user?.email ?? 'Not signed in',
        control: const SizedBox.shrink(),
      ),
      _row(
        icon: Icons.badge_outlined,
        title: 'Role',
        subtitle: widget.role,
        control: const SizedBox.shrink(),
      ),
      _row(
        icon: verified
            ? Icons.verified_outlined
            : Icons.mark_email_unread_outlined,
        title: 'Email verification',
        subtitle: user == null
            ? 'Sign in to check'
            : verified
            ? 'Verified: cloud data is available.'
            : 'Not verified: cloud data stays locked until you verify.',
        control: StatusChip(
          label: user == null
              ? 'Unknown'
              : verified
              ? 'Verified'
              : 'Pending',
          color: verified ? p.fresh : p.moderate,
          icon: verified ? Icons.check_rounded : Icons.hourglass_top_rounded,
        ),
      ),
      Wrap(
        spacing: 10,
        runSpacing: 10,
        children: [
          if (user != null && !verified)
            AquaButton(
              label: 'Resend verification',
              icon: Icons.send_outlined,
              kind: AquaButtonKind.tonal,
              busy: _busy,
              onPressed: () async {
                setState(() => _busy = true);
                try {
                  await user.sendEmailVerification();
                  if (context.mounted) {
                    showNotice(
                      context,
                      'Verification email sent to ${user.email}.',
                    );
                  }
                } catch (_) {
                  if (context.mounted) {
                    showNotice(
                      context,
                      'Could not send the email. Try again shortly.',
                    );
                  }
                } finally {
                  if (mounted) setState(() => _busy = false);
                }
              },
            ),
          if (user != null)
            AquaButton(
              label: 'I verified: refresh',
              icon: Icons.refresh_rounded,
              kind: AquaButtonKind.outlined,
              onPressed: () async {
                try {
                  await user.reload();
                } catch (_) {}
                widget.onRefresh();
              },
            ),
          AquaButton(
            label: 'Sign out',
            icon: Icons.logout_rounded,
            kind: AquaButtonKind.outlined,
            danger: true,
            onPressed: widget.onSignOut,
          ),
        ],
      ),
    ];
  }

  Future<void> _testCamera(AppPreferences prefs) async {
    var token = '';
    if (prefs.camMode == Esp32CamMode.secured) {
      var password = '';
      token =
          await showDialog<String>(
            context: context,
            builder: (dialogContext) => AlertDialog(
              title: const Text('Test secured ESP32-CAM'),
              content: TextField(
                autofocus: true,
                obscureText: true,
                decoration: const InputDecoration(labelText: 'Camera password'),
                onChanged: (value) => password = value,
                onSubmitted: (value) => Navigator.pop(dialogContext, value),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialogContext),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(dialogContext, password),
                  child: const Text('Test'),
                ),
              ],
            ),
          ) ??
          '';
      if (!mounted) return;
      if (token.length < 16) {
        setState(() => _cameraStatus = 'Password required (16+ characters)');
        return;
      }
    }
    setState(() {
      _cameraChecking = true;
      _cameraStatus = 'Checking';
      _cameraVerifiedAt = null;
    });
    _cameraStatusTimer?.cancel();
    CameraService? camera;
    try {
      camera = (widget.cameraServiceFactory ?? createCameraService)(
        prefs.camStreamUrl,
        prefs.camControlUrl,
        token,
        secured: prefs.camMode == Esp32CamMode.secured,
        captureUrl: prefs.camCaptureUrl,
      );
      await camera.testConnection();
      if (mounted) {
        setState(() {
          _cameraStatus = 'Online';
          _cameraVerifiedAt = DateTime.now();
        });
        _watchCameraStatus();
      }
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _cameraStatus = 'Offline: ${_cameraError(error)}';
          _cameraVerifiedAt = null;
        });
      }
    } finally {
      camera?.close();
      if (mounted) setState(() => _cameraChecking = false);
    }
  }

  String _cameraError(Object error) {
    final message = error
        .toString()
        .replaceFirst('FormatException: ', '')
        .replaceFirst('StateError: ', '')
        .replaceFirst('Exception: ', '');
    return message.length > 100 ? '${message.substring(0, 97)}…' : message;
  }

  void _cameraChanged(AppPreferences prefs, VoidCallback change) {
    _cameraStatusTimer?.cancel();
    _cameraStatusTimer = null;
    _cameraVerifiedAt = null;
    setState(() => _cameraStatus = null);
    prefs.update(change);
  }

  void _watchCameraStatus() {
    _cameraStatusTimer?.cancel();
    _cameraStatusTimer = Timer(const Duration(seconds: 30), () {
      if (!mounted || _cameraVerifiedAt == null) return;
      setState(() => _cameraStatus = 'Stale');
      _cameraStatusTimer = null;
    });
  }

  List<Widget> _devices(BuildContext context, AppPreferences prefs) {
    final p = context.pal;
    return [
      SensorManagementPanel(data: widget.data, preferences: prefs),
      _row(
        icon: Icons.videocam_outlined,
        title: 'ESP32-CAM (optional)',
        subtitle: 'Wireless camera used on the Camera & AI Inspection page.',
        stacked: true,
        control: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DropdownButtonFormField<Esp32CamMode>(
              key: ValueKey('camera-mode-${prefs.camMode.name}'),
              initialValue: prefs.camMode,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Camera firmware mode',
              ),
              items: const [
                DropdownMenuItem(
                  value: Esp32CamMode.secured,
                  child: Text('Secured ESP32-CAM (Recommended)'),
                ),
                DropdownMenuItem(
                  value: Esp32CamMode.standard,
                  child: Text(
                    'Standard Arduino CameraWebServer (Local Only)',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
              onChanged: (mode) {
                if (mode == null || mode == prefs.camMode) return;
                _cameraChanged(prefs, () => prefs.camMode = mode);
              },
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: prefs.camMode == Esp32CamMode.standard
                    ? p.moderate.withValues(alpha: p.dark ? .22 : .12)
                    : p.accentSoft,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: p.border),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    prefs.camMode == Esp32CamMode.standard
                        ? Icons.warning_amber_rounded
                        : Icons.verified_user_outlined,
                    color: prefs.camMode == Esp32CamMode.standard
                        ? p.moderate
                        : p.accent,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      prefs.camMode == Esp32CamMode.standard
                          ? 'Standard mode sends no password or Authorization header. Camera traffic is unencrypted and anyone on the same LAN may view or control it. Use only on a trusted, isolated local network; never expose these ports to the internet.'
                          : 'Secured mode uses HTTP Basic authentication. The password is requested only when testing or connecting and is not saved by the app.',
                      style: TextStyle(color: p.ink, fontSize: 12.5),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              key: const ValueKey('stream-url'),
              initialValue: prefs.camStreamUrl,
              decoration: const InputDecoration(
                labelText: 'Camera base URL (stream)',
                prefixIcon: Icon(Icons.link_rounded),
              ),
              onChanged: (v) =>
                  _cameraChanged(prefs, () => prefs.camStreamUrl = v.trim()),
            ),
            const SizedBox(height: 12),
            TextFormField(
              key: const ValueKey('control-url'),
              initialValue: prefs.camControlUrl,
              decoration: const InputDecoration(
                labelText: 'Control base URL',
                prefixIcon: Icon(Icons.settings_ethernet_rounded),
              ),
              onChanged: (v) =>
                  _cameraChanged(prefs, () => prefs.camControlUrl = v.trim()),
            ),
            const SizedBox(height: 6),
            TextFormField(
              key: const ValueKey('capture-url'),
              initialValue: prefs.camCaptureUrl,
              decoration: const InputDecoration(
                labelText: 'Snapshot endpoint',
                prefixIcon: Icon(Icons.image_search_rounded),
              ),
              onChanged: (v) =>
                  _cameraChanged(prefs, () => prefs.camCaptureUrl = v.trim()),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                AquaButton(
                  label: _cameraChecking
                      ? 'Checking…'
                      : 'Test camera connection',
                  icon: Icons.wifi_tethering_rounded,
                  kind: AquaButtonKind.outlined,
                  busy: _cameraChecking,
                  onPressed: _cameraChecking ? null : () => _testCamera(prefs),
                ),
                if (_cameraStatus != null)
                  StatusChip(
                    label: _cameraStatus!,
                    color: _cameraStatus == 'Online' ? p.fresh : p.moderate,
                    icon: _cameraStatus == 'Online'
                        ? Icons.check_circle_outline_rounded
                        : Icons.info_outline_rounded,
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                const Expanded(child: Text('Open ESP32-CAM panel by default')),
                Switch(
                  value: prefs.useEspCamByDefault,
                  onChanged: (v) =>
                      prefs.update(() => prefs.useEspCamByDefault = v),
                ),
              ],
            ),
            if (prefs.camMode == Esp32CamMode.secured)
              Text(
                'The camera password is asked for on the inspection page and is never stored.',
                style: TextStyle(color: p.muted, fontSize: 12),
              ),
          ],
        ),
      ),
      Align(
        alignment: Alignment.centerLeft,
        child: AquaButton(
          label: 'Refresh sensor feed',
          icon: Icons.refresh_rounded,
          kind: AquaButtonKind.outlined,
          onPressed: widget.onRefresh,
        ),
      ),
    ];
  }

  List<Widget> _ai(BuildContext context, AppPreferences prefs) {
    final p = context.pal;
    return [
      _row(
        icon: Icons.layers_outlined,
        title: 'Bundled TensorFlow Lite models',
        subtitle:
            'Gills V3 supports experimental Android inference. Eyes and Skin/Scales use the experimental AquaSense V8 models on Android and in the browser (LiteRT.js). Browser inference for Gills is unavailable.',
        stacked: true,
        control: Column(
          children: [
            for (final m in ExperimentalFishModel.values)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    Icon(Icons.memory_rounded, size: 18, color: p.accent),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${m.part.label} Â· ${m.filename}',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: p.ink, fontSize: 13),
                      ),
                    ),
                    Text(
                      m.sha256.substring(0, 8),
                      style: TextStyle(color: p.muted, fontSize: 12),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
      _switchRow(
        Icons.tune_rounded,
        'Use fine-tuned Scales model',
        'Preserved legacy preference. Both Scales exports remain disabled because validation screening was not passed.',
        prefs.useFineTunedScales,
        (v) => prefs.update(() => prefs.useFineTunedScales = v),
      ),
      _row(
        icon: Icons.verified_user_outlined,
        title: 'Legacy score cutoff: ${(prefs.minConfidence * 100).round()}%',
        subtitle:
            'Stored for compatibility and inactive. Gills V3 uses the fixed experimental threshold of 85%.',
        control: const SizedBox.shrink(),
      ),
      Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: p.moderate.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.warning_amber_rounded, color: p.moderate),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Gills V3 output provenance is verified: Fresh = 0, Moderate = 1, Spoiled = 2. Scores are uncalibrated. Independent freshness validation is pending and official classification remains disabled for every fish part. Experimental Fresh does not establish food safety.',
                style: TextStyle(color: p.ink, fontSize: 13, height: 1.35),
              ),
            ),
          ],
        ),
      ),
    ];
  }

  List<Widget> _dataSection(BuildContext context, AppPreferences prefs) {
    final data = widget.data;
    return [
      _row(
        icon: Icons.phone_android_rounded,
        title: 'Stored on this device',
        subtitle:
            '${data.localRecordCount} record${data.localRecordCount == 1 ? '' : 's'} saved locally (used when cloud saving is not permitted).',
        control: const SizedBox.shrink(),
      ),
      _dropdownRow<int>(
        icon: Icons.table_rows_outlined,
        title: 'History rows per page',
        subtitle: 'How many records are shown at once in History.',
        value: prefs.historyRowsPerPage,
        items: const [(10, '10 rows'), (25, '25 rows'), (50, '50 rows')],
        onChanged: (v) => prefs.update(() => prefs.historyRowsPerPage = v),
      ),
      Wrap(
        spacing: 10,
        runSpacing: 10,
        children: [
          AquaButton(
            label: 'Export all history (CSV)',
            icon: Icons.download_rounded,
            busy: _busy,
            onPressed: () async {
              final rows = buildHistoryRows(data);
              if (rows.isEmpty) {
                showNotice(context, 'There is no history to export yet.');
                return;
              }
              setState(() => _busy = true);
              await shareHistoryCsv(
                context,
                historyRowsCsv(rows),
                data.simulated
                    ? 'fish-freshness-monitoring-demo-history.csv'
                    : 'fish-freshness-monitoring-history.csv',
              );
              if (mounted) setState(() => _busy = false);
            },
          ),
          AquaButton(
            label: widget.isGuest
                ? 'Clear eligible on-device history'
                : 'Clear on-device history',
            icon: Icons.delete_outline_rounded,
            kind: AquaButtonKind.outlined,
            danger: true,
            onPressed: data.localRecordCount == 0
                ? null
                : () async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (d) => AlertDialog(
                        title: const Text('Clear on-device history?'),
                        content: Text(
                          widget.isGuest
                              ? 'Synced guest inspections, local pH records, and BLE readings will be removed from this device. Unsynced guest inspections and their images will be retained. Cloud records are not affected.'
                              : '${data.localRecordCount} locally saved record(s) will be permanently deleted. Cloud records are not affected.',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(d, false),
                            child: const Text('Cancel'),
                          ),
                          TextButton(
                            onPressed: () => Navigator.pop(d, true),
                            child: const Text('Delete'),
                          ),
                        ],
                      ),
                    );
                    if (ok != true) return;
                    try {
                      await data.clearLocal();
                      if (context.mounted) {
                        showNotice(
                          context,
                          widget.isGuest
                              ? 'Eligible history cleared. Unsynced guest inspections and images were kept.'
                              : 'On-device history cleared.',
                        );
                      }
                    } catch (_) {
                      if (context.mounted) {
                        showNotice(
                          context,
                          'Could not clear on-device history.',
                        );
                      }
                    }
                  },
          ),
        ],
      ),
    ];
  }

  List<Widget> _notifications(BuildContext context, AppPreferences prefs) => [
    _switchRow(
      Icons.notifications_active_outlined,
      'Enable alerts',
      'Show alerts under the bell icon.',
      prefs.alertsEnabled,
      (v) => prefs.update(() => prefs.alertsEnabled = v),
    ),
    _switchRow(
      Icons.warning_amber_rounded,
      'Spoiled results',
      'Alert on spoiled pH readings and spoiled AI inspections.',
      prefs.alertSpoiled,
      (v) => prefs.update(() => prefs.alertSpoiled = v),
    ),
    _switchRow(
      Icons.sensors_off_rounded,
      'Sensor offline',
      'Alert when the ESP32 stops sending readings.',
      prefs.alertOffline,
      (v) => prefs.update(() => prefs.alertOffline = v),
    ),
  ];

  List<Widget> _appearance(BuildContext context, AppPreferences prefs) {
    final p = context.pal;
    return [
      _row(
        icon: Icons.brightness_6_outlined,
        title: 'Theme',
        subtitle:
            'Choose light, dark, or follow the device setting. The sun / moon button in the header also toggles it.',
        stacked: true,
        control: Align(
          alignment: Alignment.centerLeft,
          child: SegmentedPills<ThemeMode>(
            items: const [
              (ThemeMode.light, 'Light'),
              (ThemeMode.dark, 'Dark'),
              (ThemeMode.system, 'System'),
            ],
            value: prefs.themeMode,
            onChanged: (v) => prefs.update(() => prefs.themeMode = v),
          ),
        ),
      ),
      _switchRow(
        Icons.contrast_rounded,
        'High contrast',
        'Strengthen text and field outlines.',
        prefs.highContrast,
        (v) => prefs.update(() => prefs.highContrast = v),
      ),
      Text(
        'Currently using the ${p.dark ? 'dark' : 'light'} theme.',
        style: TextStyle(color: p.muted),
      ),
    ];
  }

  List<Widget> _system(BuildContext context) => [
    _row(
      icon: Icons.info_outline_rounded,
      title: 'Application',
      subtitle: '${AppInfo.name} v${AppInfo.version} (build ${AppInfo.build})',
      control: const SizedBox.shrink(),
    ),
    _row(
      icon: Icons.devices_rounded,
      title: 'Platform',
      subtitle: kIsWeb ? 'Web' : defaultTargetPlatform.name,
      control: const SizedBox.shrink(),
    ),
    _row(
      icon: Icons.cloud_done_outlined,
      title: 'Cloud connection',
      subtitle: FirebaseService.isReady
          ? 'Firebase connected Â· ${widget.role}'
          : 'Firebase is not connected',
      control: StatusChip(
        label: FirebaseService.isReady ? 'Connected' : 'Offline',
        color: FirebaseService.isReady
            ? context.pal.fresh
            : context.pal.moderate,
      ),
    ),
    Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        AquaButton(
          label: 'Refresh workspace',
          icon: Icons.refresh_rounded,
          onPressed: widget.onRefresh,
        ),
        AquaButton(
          label: 'Retry cloud connection',
          icon: Icons.cloud_sync_outlined,
          kind: AquaButtonKind.outlined,
          onPressed: widget.onRetryCloud,
        ),
        AquaButton(
          label: 'About ${AppInfo.name}',
          icon: Icons.info_outline_rounded,
          kind: AquaButtonKind.outlined,
          onPressed: () => showAboutDialog(
            context: context,
            applicationName: AppInfo.name,
            applicationVersion: AppInfo.version,
            children: const [
              Text(
                'Mobile-based fish freshness monitoring. pH readings and AI image results are estimates that require calibration and do not certify food safety.',
              ),
            ],
          ),
        ),
        AquaButton(
          label: 'Licenses',
          icon: Icons.description_outlined,
          kind: AquaButtonKind.outlined,
          onPressed: () => showLicensePage(
            context: context,
            applicationName: AppInfo.name,
            applicationVersion: AppInfo.version,
          ),
        ),
      ],
    ),
  ];
}

class _MenuTile extends StatelessWidget {
  const _MenuTile({
    required this.section,
    required this.selected,
    required this.onTap,
  });
  final _Section section;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    return Material(
      color: selected ? p.accent : Colors.transparent,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          child: Row(
            children: [
              Icon(
                section.icon,
                color: selected ? p.onAccent : p.accent,
                size: 22,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  section.label,
                  style: TextStyle(
                    color: selected ? p.onAccent : p.ink,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
