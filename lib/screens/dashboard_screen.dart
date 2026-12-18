import 'dart:async';

import 'package:flutter/material.dart';

import '../core/app_info.dart';
import '../core/app_palette.dart';
import '../core/app_preferences.dart';
import '../core/formatting.dart';
import '../models/inspection_entry.dart';
import '../models/telemetry.dart';
import '../models/visual_inspection.dart';
import '../services/workspace_data.dart';
import '../services/sensor_monitor.dart';
import '../services/ble_ph_monitor.dart';
import '../widgets/aqua_ui.dart';
import '../widgets/ble_ph_card.dart';

class DashboardFreshnessStats {
  const DashboardFreshnessStats(this.counts, this.unclassified);
  final Map<VisualFreshness, int> counts;
  final int unclassified;
  int get classifiedTotal => counts.values.fold(0, (sum, value) => sum + value);
  String percentage(VisualFreshness freshness) => classifiedTotal == 0
      ? '0%'
      : '${(counts[freshness]! / classifiedTotal * 100).toStringAsFixed(1)}%';
}

DashboardFreshnessStats dashboardFreshnessStats(
  Iterable<InspectionEntry> rows,
) {
  final counts = <VisualFreshness, int>{
    for (final f in [
      VisualFreshness.fresh,
      VisualFreshness.moderate,
      VisualFreshness.spoiled,
    ])
      f: 0,
  };
  var unclassified = 0;
  for (final row in rows) {
    // Experimental AI guesses count; only photos the AI could not decide on
    // stay unclassified.
    final value = row.result == VisualFreshness.inconclusive
        ? row.aiPrediction
        : row.result;
    if (value == null || value == VisualFreshness.inconclusive) {
      unclassified++;
    } else {
      counts.update(value, (n) => n + 1);
    }
  }
  return DashboardFreshnessStats(counts, unclassified);
}

enum _Range { today, week, month }

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({
    super.key,
    required this.data,
    this.onRefresh,
    this.onNavigate,
    this.onGuide,
    this.onRecordPh,
    this.telemetryUnavailableReason,
    this.bleMonitor,
  });

  final WorkspaceData data;
  final VoidCallback? onRefresh;
  final ValueChanged<int>? onNavigate;
  final VoidCallback? onGuide;
  final VoidCallback? onRecordPh;
  final String? telemetryUnavailableReason;
  final BlePhMonitor? bleMonitor;

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  Timer? _clock;
  _Range _range = _Range.today;

  @override
  void initState() {
    super.initState();
    // Keeps "stale" flags and relative times current without new data.
    _clock = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  (DateTime, DateTime) _window() {
    final now = DateTime.now();
    final end = now.toUtc();
    return switch (_range) {
      _Range.today => (DateTime(now.year, now.month, now.day).toUtc(), end),
      _Range.week => (end.subtract(const Duration(days: 7)), end),
      _Range.month => (end.subtract(const Duration(days: 30)), end),
    };
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.data,
      if (widget.bleMonitor != null) widget.bleMonitor!,
    ]),
    builder: (context, _) => _content(context),
  );

  Widget _content(BuildContext context) {
    final p = context.pal;
    final prefs = PreferencesScope.maybeOf(context);
    final style = prefs?.dateFormat ?? DateFormatStyle.usLong;
    final data = widget.data;
    final blocked = widget.telemetryUnavailableReason;
    return LayoutBuilder(
      builder: (context, c) {
        final w = c.maxWidth;
        final pad = w < 600 ? 14.0 : 24.0;
        final inner = w - pad * 2;
        final kpiColumns = inner >= 980
            ? 6
            : inner >= 640
            ? 3
            : 2;
        const gap = 14.0;
        final kpiW = gridCell(inner, kpiColumns, gap);
        final inspections = data.inspections;
        final today = DateTime.now();
        final todayCount = inspections.where((e) {
          final t = e.timestamp.toLocal();
          return t.year == today.year &&
              t.month == today.month &&
              t.day == today.day;
        }).length;
        final stats = dashboardFreshnessStats(inspections);
        int count(VisualFreshness f) => stats.counts[f]!;
        final total = inspections.length;
        final unclassified = stats.unclassified;
        final classifiedTotal = stats.classifiedTotal;
        String pct(int n) => classifiedTotal == 0
            ? '0%'
            : '${(n / classifiedTotal * 100).toStringAsFixed(1)}%';
        final latest = data.latest;
        final ble = widget.bleMonitor;
        final bleReading = ble?.reading;
        final currentPh = ble == null ? latest?.ph : bleReading?.ph;
        final currentTime = ble == null
            ? latest?.timestamp
            : ble.lastReceivedAt;
        final paused = prefs?.liveSensor == false;
        final stale =
            latest != null && !data.simulated && latest.isStale(data.sensorNow);
        final latestBand = currentPh == null ? null : phBand(currentPh);
        final sensorState = data.sensorMonitor?.state;
        final (start, end) = _window();
        final windowReadings = [
          for (final r in data.readings)
            if (!r.timestamp.isBefore(start) && !r.timestamp.isAfter(end)) r,
        ];

        final header = Wrap(
          spacing: 16,
          runSpacing: 12,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: inner < 520 ? inner : inner - 260,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Monitoring Overview',
                    style: Theme.of(context).textTheme.headlineMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    data.simulated
                        ? 'Simulated sensor data and AI inspections'
                        : 'Real-time sensor data, AI inspections, and fish freshness analytics',
                  ),
                ],
              ),
            ),
            AquaButton(
              label: 'Record pH Measurement',
              icon: Icons.add_rounded,
              onPressed: widget.onRecordPh,
            ),
          ],
        );

        final kpis = Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            SizedBox(
              width: kpiW,
              child: KpiCard(
                icon: Icons.science_outlined,
                color: p.accent,
                label: 'Latest pH',
                value: currentPh == null || paused
                    ? 'N/A'
                    : currentPh.toStringAsFixed(2),
                badge: latestBand == null || paused
                    ? null
                    : sensorState != null && sensorState != SensorState.online
                    ? StatusChip(
                        label: sensorState.label,
                        color: p.inconclusive,
                        dense: true,
                      )
                    : stale
                    ? StatusChip(
                        label: 'Stale',
                        color: p.inconclusive,
                        dense: true,
                      )
                    : FreshnessChip(latestBand, dense: true),
                caption: ble != null
                    ? currentTime == null
                          ? 'Bluetooth: ${ble.state.name}'
                          : 'Received: ${formatDateTime(currentTime, style)}'
                    : latest == null
                    ? (blocked ?? 'Waiting for ESP32')
                    : 'Updated: ${formatDateTime(latest.timestamp, style)}',
              ),
            ),
            SizedBox(
              width: kpiW,
              child: KpiCard(
                icon: Icons.photo_library_outlined,
                color: p.accent,
                label: 'Total Inspections',
                value: '$total',
                badge: StatusChip(
                  label: '+$todayCount today',
                  color: p.fresh,
                  dense: true,
                ),
              ),
            ),
            SizedBox(
              width: kpiW,
              child: KpiCard(
                icon: Icons.check_rounded,
                color: p.fresh,
                label: 'Fresh',
                value: '${count(VisualFreshness.fresh)}',
                badge: StatusChip(
                  label: pct(count(VisualFreshness.fresh)),
                  color: p.fresh,
                  dense: true,
                ),
              ),
            ),
            SizedBox(
              width: kpiW,
              child: KpiCard(
                icon: Icons.warning_amber_rounded,
                color: p.moderate,
                label: 'Moderate',
                value: '${count(VisualFreshness.moderate)}',
                badge: StatusChip(
                  label: pct(count(VisualFreshness.moderate)),
                  color: p.moderate,
                  dense: true,
                ),
              ),
            ),
            SizedBox(
              width: kpiW,
              child: KpiCard(
                icon: Icons.close_rounded,
                color: p.spoiled,
                label: 'Spoiled',
                value: '${count(VisualFreshness.spoiled)}',
                badge: StatusChip(
                  label: pct(count(VisualFreshness.spoiled)),
                  color: p.spoiled,
                  dense: true,
                ),
              ),
            ),
          ],
        );

        final chartCard = AquaCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SectionHeader(
                title: 'Historical pH Curve',
                trailing: SegmentedPills<_Range>(
                  items: const [
                    (_Range.today, 'Today'),
                    (_Range.week, '7 Days'),
                    (_Range.month, '30 Days'),
                  ],
                  value: _range,
                  onChanged: (v) => setState(() => _range = v),
                ),
              ),
              const SizedBox(height: 10),
              if (data.readingsError != null && data.blePhReadings.isEmpty)
                const EmptyHint(
                  icon: Icons.cloud_off_rounded,
                  text:
                      'Sensor history is unavailable. Check your connection and account access.',
                )
              else
                PhLineChart(
                  readings: windowReadings,
                  bleReadings: data.blePhReadings,
                  start: start,
                  end: end,
                  format: style,
                ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 16,
                runSpacing: 6,
                children: [
                  _Legend(color: p.fresh, label: 'Fresh (< 6.5)'),
                  _Legend(color: p.moderate, label: 'Moderate (6.5 – < 7.2)'),
                  _Legend(color: p.spoiled, label: 'Spoiled (≥ 7.2)'),
                ],
              ),
            ],
          ),
        );

        final donutCard = AquaCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SectionHeader(title: 'Freshness Analytics'),
              const SizedBox(height: 14),
              if (classifiedTotal == 0)
                const EmptyHint(
                  icon: Icons.donut_large_rounded,
                  text:
                      'No classified AI inspections yet. Unclassified inspections are excluded from freshness percentages.',
                )
              else
                Wrap(
                  spacing: 18,
                  runSpacing: 14,
                  alignment: WrapAlignment.center,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    DonutChart(
                      size: 160,
                      centerValue: '$classifiedTotal',
                      centerLabel: 'Classified',
                      segments: [
                        DonutSegment(
                          count(VisualFreshness.fresh).toDouble(),
                          p.fresh,
                        ),
                        DonutSegment(
                          count(VisualFreshness.moderate).toDouble(),
                          p.moderate,
                        ),
                        DonutSegment(
                          count(VisualFreshness.spoiled).toDouble(),
                          p.spoiled,
                        ),
                      ],
                    ),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final f in [
                          VisualFreshness.fresh,
                          VisualFreshness.moderate,
                          VisualFreshness.spoiled,
                        ])
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Container(
                                  width: 11,
                                  height: 11,
                                  decoration: BoxDecoration(
                                    color: freshnessColor(p, f),
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                SizedBox(
                                  width: 82,
                                  child: Text(
                                    f.label,
                                    style: TextStyle(
                                      color: p.ink,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                                Text(
                                  '${count(f)} (${pct(count(f))})',
                                  style: TextStyle(
                                    color: p.muted,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              if (unclassified > 0) ...[
                const SizedBox(height: 8),
                Text(
                  'Includes experimental AI estimates. $unclassified ${unclassified == 1 ? 'photo' : 'photos'} the AI could not decide on ${unclassified == 1 ? 'is' : 'are'} left out.',
                  style: TextStyle(color: p.muted, fontSize: 12),
                ),
              ],
            ],
          ),
        );

        final recent = inspections.take(3).toList();
        final recentCard = AquaCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SectionHeader(
                title: 'Recent Inspections',
                trailing: TextButton.icon(
                  onPressed: () => widget.onNavigate?.call(2),
                  icon: const Icon(Icons.arrow_forward_rounded, size: 18),
                  label: const Text('View All'),
                ),
              ),
              const SizedBox(height: 8),
              if (recent.isEmpty)
                EmptyHint(
                  icon: Icons.photo_camera_outlined,
                  text: 'No inspections yet.',
                  action: AquaButton(
                    label: 'Start inspection',
                    icon: Icons.photo_camera_outlined,
                    dense: true,
                    kind: AquaButtonKind.tonal,
                    onPressed: () => widget.onNavigate?.call(1),
                  ),
                )
              else
                for (final e in recent)
                  _RecentRow(
                    entry: e,
                    style: style,
                    onTap: () => widget.onNavigate?.call(2),
                  ),
            ],
          ),
        );

        Widget middle;
        if (inner >= 1180) {
          middle = Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 5, child: chartCard),
              const SizedBox(width: gap),
              Expanded(flex: 4, child: donutCard),
              const SizedBox(width: gap),
              Expanded(flex: 4, child: recentCard),
            ],
          );
        } else if (inner >= 760) {
          middle = Column(
            children: [
              chartCard,
              const SizedBox(height: gap),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: donutCard),
                  const SizedBox(width: gap),
                  Expanded(child: recentCard),
                ],
              ),
            ],
          );
        } else {
          middle = Column(
            children: [
              chartCard,
              const SizedBox(height: gap),
              donutCard,
              const SizedBox(height: gap),
              recentCard,
            ],
          );
        }

        final Widget sensorCard = widget.bleMonitor == null
            ? _SensorCard(
                data: data,
                blockedReason: blocked,
                paused: paused,
                style: style,
                onRefresh: widget.onRefresh,
              )
            : BlePhCard(monitor: widget.bleMonitor!);
        final analyticsCard = _AnalyticsCard(
          data: data,
          readings: windowReadings,
          rangeLabel: switch (_range) {
            _Range.today => 'Today',
            _Range.week => 'Last 7 days',
            _Range.month => 'Last 30 days',
          },
          style: style,
        );
        final bottom = inner >= 900
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(flex: 4, child: sensorCard),
                  const SizedBox(width: gap),
                  Expanded(flex: 7, child: analyticsCard),
                ],
              )
            : Column(
                children: [
                  sensorCard,
                  const SizedBox(height: gap),
                  analyticsCard,
                ],
              );

        return ListView(
          padding: EdgeInsets.fromLTRB(pad, 20, pad, 28),
          children: [
            header,
            const SizedBox(height: 14),
            NextStepsStrip(
              onInspect: () => widget.onNavigate?.call(1),
              onHistory: () => widget.onNavigate?.call(2),
              onGuide: widget.onGuide,
            ),
            const SizedBox(height: 14),
            kpis,
            const SizedBox(height: gap),
            middle,
            const SizedBox(height: gap),
            bottom,
            const SizedBox(height: 18),
            Text(
              'Sensor: ${AppInfo.sensorDeviceLabel} · ${AppInfo.sensorChannelLabel}. pH bands follow the device firmware: '
              'Fresh < 6.5, Moderate 6.5 to < 7.2, Spoiled ≥ 7.2. Estimates need species-specific validation and do not certify food safety.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        );
      },
    );
  }
}

class _Legend extends StatelessWidget {
  const _Legend({required this.color, required this.label});
  final Color color;
  final String label;
  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 12,
        height: 12,
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(3),
          border: Border.all(color: color),
        ),
      ),
      const SizedBox(width: 6),
      Text(label, style: TextStyle(color: context.pal.muted, fontSize: 12)),
    ],
  );
}

class _RecentRow extends StatelessWidget {
  const _RecentRow({required this.entry, required this.style, this.onTap});
  final InspectionEntry entry;
  final DateFormatStyle style;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            ImageThumb(bytes: entry.thumb, size: 54),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${entry.fishLabel} – ${entry.partLabel}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: p.ink, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    formatDateTime(entry.timestamp, style),
                    maxLines: 1,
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
                  entry.result,
                  dense: true,
                  aiPrediction: entry.aiPrediction,
                ),
                const SizedBox(height: 4),
                Text(
                  entry.ph == null
                      ? 'pH: –'
                      : 'pH: ${entry.ph!.toStringAsFixed(2)}',
                  style: TextStyle(color: p.muted, fontSize: 12),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _SensorCard extends StatelessWidget {
  const _SensorCard({
    required this.data,
    required this.blockedReason,
    required this.paused,
    required this.style,
    this.onRefresh,
  });
  final WorkspaceData data;
  final String? blockedReason;
  final bool paused;
  final DateFormatStyle style;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final latest = data.latest;
    final stale =
        latest != null && !data.simulated && latest.isStale(data.sensorNow);
    final band = latest == null ? null : phBand(latest.ph);
    String message;
    if (paused) {
      message = 'Live monitoring is turned off in Settings → General.';
    } else if (blockedReason != null) {
      message = blockedReason!;
    } else if (data.liveError != null) {
      message =
          'Unable to read telemetry. Check your network, verified email and database access.';
    } else if (data.sensorMonitor != null &&
        data.sensorMonitor!.state != SensorState.online) {
      message = data.sensorMonitor!.explanation;
    } else if (latest == null) {
      message = data.loading
          ? 'Connecting to your ESP32 pH feed…'
          : (data.sensorMonitor?.explanation ??
                'No fish telemetry yet. Device connectivity is unknown.');
    } else if (stale) {
      message =
          'Last received value. The sensor feed is stale; check device power and Wi-Fi.';
    } else {
      message = band == null
          ? ''
          : 'Current fish freshness is within the ${band.label.toLowerCase()} range.';
    }
    Widget row(IconData icon, String k, String v) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Icon(icon, size: 20, color: p.accent),
          const SizedBox(width: 10),
          Text(
            k,
            style: TextStyle(color: p.ink, fontWeight: FontWeight.w700),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              v,
              textAlign: TextAlign.end,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: p.muted),
            ),
          ),
        ],
      ),
    );
    return AquaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            icon: Icons.water_drop_outlined,
            title: 'Sensor pH',
            subtitle: 'Independent ESP32 reading',
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                latest == null || paused
                    ? 'pH N/A'
                    : 'pH ${latest.ph.toStringAsFixed(2)}',
                key: const Key('sensor-ph-value'),
                style: TextStyle(
                  color: p.ink,
                  fontSize: 38,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -1,
                ),
              ),
              if (band != null &&
                  !paused &&
                  (data.sensorMonitor == null ||
                      data.sensorMonitor!.state == SensorState.online))
                stale
                    ? StatusChip(label: 'Stale', color: p.inconclusive)
                    : FreshnessChip(band),
            ],
          ),
          const SizedBox(height: 6),
          Text(message),
          if (data.sensorMonitor != null) ...[
            const SizedBox(height: 8),
            StatusChip(label: data.sensorMonitor!.state.label, color: p.accent),
            if (data.sensorMonitor!.state == SensorState.diagnostic)
              const Text(
                'Diagnostic activity is separate from fish measurements.',
              ),
          ],
          const SizedBox(height: 10),
          Divider(color: p.border),
          row(
            Icons.memory_rounded,
            'Device',
            latest?.deviceId ?? AppInfo.sensorDeviceLabel,
          ),
          row(
            Icons.settings_input_antenna_rounded,
            'ADC Channel',
            'GPIO34 (12-bit)',
          ),
          row(
            Icons.schedule_rounded,
            'Last updated',
            latest == null ? '–' : formatDateTime(latest.timestamp, style),
          ),
          row(
            Icons.tune_rounded,
            'Calibration',
            'Not reported by the current Firebase telemetry schema',
          ),
          if (latest != null)
            row(
              Icons.bolt_rounded,
              'Voltage',
              '${latest.measuredVoltage.toStringAsFixed(3)} V · ADC ${latest.adcRaw.toStringAsFixed(0)}',
            ),
          const SizedBox(height: 10),
          AquaButton(
            label: 'Refresh sensor feed',
            icon: Icons.refresh_rounded,
            kind: AquaButtonKind.outlined,
            dense: true,
            onPressed: onRefresh,
          ),
        ],
      ),
    );
  }
}

class _AnalyticsCard extends StatelessWidget {
  const _AnalyticsCard({
    required this.data,
    required this.readings,
    required this.rangeLabel,
    required this.style,
  });
  final WorkspaceData data;
  final List<Telemetry> readings;
  final String rangeLabel;
  final DateFormatStyle style;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final all = data.readings;
    final count = readings.length;
    final avg = count == 0
        ? null
        : readings.fold<double>(0, (s, r) => s + r.ph) / count;
    Telemetry? peak;
    for (final r in readings) {
      if (peak == null || r.ph > peak.ph) peak = r;
    }
    final latest = all.isEmpty ? null : all.first;
    // Trend: mean of the last 6 hours versus the 6 hours before.
    final now = DateTime.now().toUtc();
    double? mean(Duration from, Duration to) {
      final rows = all.where((r) {
        final age = now.difference(r.timestamp);
        return age >= from && age < to;
      }).toList();
      return rows.isEmpty
          ? null
          : rows.fold<double>(0, (s, r) => s + r.ph) / rows.length;
    }

    final recent = mean(Duration.zero, const Duration(hours: 6));
    final before = mean(const Duration(hours: 6), const Duration(hours: 12));
    final delta = recent != null && before != null ? recent - before : null;

    String cadence = '–';
    if (count > 1) {
      final sorted = [...readings]
        ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
      final span = sorted.last.timestamp
          .difference(sorted.first.timestamp)
          .inSeconds;
      final minutes = span / 60 / (count - 1);
      cadence = minutes < 1
          ? '≈ ${(minutes * 60).round()} s / reading'
          : '≈ 1 reading / ${minutes.round()} min';
    }

    Widget tile(
      IconData icon,
      String label,
      String value,
      String sub, {
      Color? color,
    }) => AquaCard(
      color: p.cardAlt,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 20, color: color ?? p.accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: p.muted,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            value,
            style: TextStyle(
              color: color ?? p.ink,
              fontSize: 24,
              fontWeight: FontWeight.w800,
            ),
          ),
          Text(
            sub,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: p.muted, fontSize: 11.5),
          ),
        ],
      ),
    );

    final counts = {
      VisualFreshness.fresh: readings
          .where((r) => phBand(r.ph) == VisualFreshness.fresh)
          .length,
      VisualFreshness.moderate: readings
          .where((r) => phBand(r.ph) == VisualFreshness.moderate)
          .length,
      VisualFreshness.spoiled: readings
          .where((r) => phBand(r.ph) == VisualFreshness.spoiled)
          .length,
    };

    final last7 = all.take(7).toList();

    return AquaCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SectionHeader(
            icon: Icons.bar_chart_rounded,
            title: 'Analytics',
            subtitle: rangeLabel,
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, c) {
              final cols = c.maxWidth >= 640
                  ? 5
                  : c.maxWidth >= 380
                  ? 2
                  : 1;
              final cw = gridCell(c.maxWidth, cols, 10);
              Widget sized(Widget w) => SizedBox(width: cw, child: w);
              return Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  sized(
                    tile(
                      Icons.functions_rounded,
                      'Average pH',
                      avg == null ? '–' : avg.toStringAsFixed(2),
                      'Mean of range',
                    ),
                  ),
                  sized(
                    tile(
                      Icons.water_drop_outlined,
                      'Latest Reading',
                      latest == null ? '–' : latest.ph.toStringAsFixed(2),
                      latest == null ? 'No data' : formatAge(latest.timestamp),
                    ),
                  ),
                  sized(
                    tile(
                      Icons.trending_up_rounded,
                      'Peak pH',
                      peak == null ? '–' : peak.ph.toStringAsFixed(2),
                      peak == null
                          ? 'No data'
                          : 'at ${formatClock(peak.timestamp, style)}',
                    ),
                  ),
                  sized(
                    tile(
                      Icons.layers_outlined,
                      'Readings Count',
                      '$count',
                      cadence,
                    ),
                  ),
                  sized(
                    tile(
                      delta == null
                          ? Icons.trending_flat_rounded
                          : delta < 0
                          ? Icons.trending_down_rounded
                          : Icons.trending_up_rounded,
                      'Trend',
                      delta == null
                          ? '–'
                          : '${delta >= 0 ? '+' : '−'}${delta.abs().toStringAsFixed(2)} pH',
                      delta == null
                          ? 'Needs 12 h of data'
                          : 'vs previous 6 hours',
                      color: delta == null
                          ? null
                          : delta > 0.05
                          ? p.moderate
                          : delta < -0.05
                          ? p.fresh
                          : null,
                    ),
                  ),
                ],
              );
            },
          ),
          const SizedBox(height: 16),
          Text(
            'pH range distribution',
            style: TextStyle(
              color: p.ink,
              fontWeight: FontWeight.w700,
              fontSize: 13,
            ),
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: SizedBox(
              height: 14,
              child: count == 0
                  ? ColoredBox(color: p.border)
                  : Row(
                      children: [
                        for (final e in counts.entries)
                          if (e.value > 0)
                            Expanded(
                              flex: e.value,
                              child: ColoredBox(
                                color: freshnessColor(p, e.key),
                              ),
                            ),
                      ],
                    ),
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 14,
            runSpacing: 4,
            children: [
              for (final e in counts.entries)
                Text(
                  '${e.key.label}: ${e.value}${count == 0 ? '' : ' (${(e.value / count * 100).toStringAsFixed(1)}%)'}',
                  style: TextStyle(color: p.muted, fontSize: 12),
                ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            'Last 7 readings',
            style: TextStyle(
              color: p.ink,
              fontWeight: FontWeight.w700,
              fontSize: 13,
            ),
          ),
          const SizedBox(height: 8),
          if (last7.isEmpty)
            Text('No readings received yet.', style: TextStyle(color: p.muted))
          else
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final r in last7)
                    Container(
                      width: 104,
                      margin: const EdgeInsets.only(right: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: p.cardAlt,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: p.border),
                      ),
                      child: Column(
                        children: [
                          Text(
                            formatClock(r.timestamp, style),
                            style: TextStyle(color: p.muted, fontSize: 11.5),
                          ),
                          Text(
                            r.ph.toStringAsFixed(2),
                            style: TextStyle(
                              color: p.ink,
                              fontSize: 18,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          const SizedBox(height: 4),
                          FreshnessChip(phBand(r.ph), dense: true),
                        ],
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// One compact row telling a new user what to do, in order.
class NextStepsStrip extends StatelessWidget {
  const NextStepsStrip({
    super.key,
    this.onInspect,
    this.onHistory,
    this.onGuide,
  });
  final VoidCallback? onInspect, onHistory, onGuide;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    Widget step(int n, String label, VoidCallback? onTap) => InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              radius: 11,
              backgroundColor: p.accent,
              child: Text(
                '$n',
                style: TextStyle(
                  color: p.onAccent,
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              label,
              style: TextStyle(
                color: onTap == null ? p.ink : p.accent,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
    Widget arrow() =>
        Icon(Icons.chevron_right_rounded, color: p.muted, size: 20);
    return AquaCard(
      key: const Key('next-steps'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 4,
        runSpacing: 4,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: Text(
              'What to do:',
              style: TextStyle(color: p.muted, fontWeight: FontWeight.w600),
            ),
          ),
          step(1, 'Start my session (bar above)', null),
          arrow(),
          step(2, 'Inspect a fish', onInspect),
          arrow(),
          step(3, 'Check History', onHistory),
          if (onGuide != null)
            TextButton.icon(
              onPressed: onGuide,
              icon: const Icon(Icons.menu_book_outlined, size: 18),
              label: const Text('Full guide'),
            ),
        ],
      ),
    );
  }
}
