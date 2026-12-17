import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../core/ai_interpretation.dart';
import '../core/app_info.dart';
import '../core/config/supabase_config.dart';
import '../core/app_palette.dart';
import '../core/app_preferences.dart';
import '../core/formatting.dart';
import '../models/fish_sample.dart';
import '../models/ble_ph_reading.dart';
import '../models/inspection_entry.dart';
import '../models/inspection_ai_evidence.dart';
import '../models/ph_measurement.dart';
import '../models/telemetry.dart';
import '../models/visual_inspection.dart';
import '../models/visual_inspection_history.dart';
import '../services/explain_service.dart';
import '../services/freshness_interpreter.dart';
import '../services/cloud_history_service.dart';
import '../services/firestore_sync_coordinator.dart';
import '../services/workspace_data.dart';
import '../widgets/aqua_ui.dart';
import '../widgets/explain_result_panel.dart';
import '../widgets/soft_ui.dart';

// Quote all cells and neutralize spreadsheet formulas from external fields.
String historyCsv(
  List<Telemetry> readings, [
  List<VisualAnalysisRecord> analyses = const [],
  bool simulated = false,
  List<VisualInspectionHistoryRecord> visualInspections = const [],
]) {
  String cell(Object value) {
    var text = '$value';
    if (RegExp(r'^[\s]*[=+@-]').hasMatch(text)) text = "'$text";
    return '"${text.replaceAll('"', '""')}"';
  }

  return [
    [
      'UTC timestamp',
      'Device',
      'pH',
      'ADC raw',
      'Nominal V',
      'Measured V',
      'Classification',
      'Sample ID',
      'Mean hue',
      'Storage path',
      'Source',
      'Fish part',
      'Experimental model',
      'Image usable',
      'Mean saturation',
      'Mean value',
      'Red fraction',
      'Usable fraction',
    ],
    ...readings.map(
      (r) => [
        r.timestamp.toUtc().toIso8601String(),
        r.deviceId,
        r.ph,
        r.adcRaw,
        r.nominalVoltage,
        r.measuredVoltage,
        r.status.name,
        '',
        '',
        '',
        simulated ? 'SIMULATED' : 'CLOUD',
        '',
        '',
        '',
        '',
        '',
        '',
        '',
      ],
    ),
    ...analyses.map(
      (a) => [
        a.timestamp.toUtc().toIso8601String(),
        '',
        '',
        '',
        '',
        '',
        a.classification,
        a.sampleId,
        a.meanHue,
        a.storagePath ?? '',
        simulated ? 'SIMULATED' : 'CLOUD',
        'Gills',
        '',
        '',
        '',
        '',
        '',
        '',
      ],
    ),
    ...visualInspections.map(
      (inspection) => [
        inspection.timestamp.toUtc().toIso8601String(),
        '',
        '',
        '',
        '',
        '',
        inspection.classification,
        '',
        inspection.meanHue ?? '',
        '',
        simulated ? 'SIMULATED' : 'CLOUD',
        inspection.part.label,
        inspection.experimentalModel,
        inspection.imageUsable,
        inspection.meanSaturation ?? '',
        inspection.meanValue ?? '',
        inspection.redFraction ?? '',
        inspection.usableFraction ?? '',
      ],
    ),
  ].map((row) => row.map(cell).join(',')).join('\r\n');
}

/// Kinds of record shown in History.
enum HistoryKind {
  hardware(
    'Hardware Sensor Readings',
    'Hardware Reading',
    Icons.memory_rounded,
  ),
  ble('Bluetooth pH Readings', 'BLE pH', Icons.bluetooth_connected),
  confirmed(
    'Confirmed pH Measurements',
    'Confirmed pH',
    Icons.assignment_turned_in_outlined,
  ),
  ai('AI Inspection History', 'AI Inspection', Icons.image_outlined),
  legacy('Legacy Image Analysis', 'Legacy Analysis', Icons.layers_outlined);

  const HistoryKind(this.tab, this.chip, this.icon);
  final String tab, chip;
  final IconData icon;
}

enum HistoryClassificationStatus { classified, unclassified }

const officialHistoryClassifications = <VisualFreshness>[
  VisualFreshness.fresh,
  VisualFreshness.moderate,
  VisualFreshness.spoiled,
];

/// One uniform row built from any record type.
class HistoryRow {
  const HistoryRow({
    required this.kind,
    required this.id,
    required this.time,
    required this.fishId,
    required this.part,
    required this.ph,
    required this.result,
    required this.modelDevice,
    required this.local,
    this.entry,
    this.confidence,
  });
  final HistoryKind kind;
  final String id;
  final DateTime time;
  final String fishId;
  final String part;
  final double? ph;
  final VisualFreshness? result;
  final String modelDevice;
  final bool local;
  final InspectionEntry? entry;
  final double? confidence;
}

/// Builds the combined record list from workspace data.
List<HistoryRow> buildHistoryRows(WorkspaceData data) {
  final device = data.simulated ? 'DEMO-ESP32' : AppInfo.sensorDeviceLabel;
  final rows = <HistoryRow>[
    for (final Telemetry r in data.readings)
      HistoryRow(
        kind: HistoryKind.hardware,
        id: 'hw-${r.id}-${r.timestamp.millisecondsSinceEpoch}',
        time: r.timestamp,
        fishId: '-',
        part: '-',
        ph: r.ph,
        result: null,
        modelDevice: device,
        local: false,
      ),
    for (final BlePhReading r in data.blePhReadings)
      HistoryRow(
        kind: HistoryKind.ble,
        id: r.id,
        time: r.receivedAt,
        fishId: '-',
        part: '-',
        ph: r.ph,
        result: null,
        modelDevice: r.deviceId,
        local: true,
      ),
    for (final PhMeasurementRecord m in data.confirmedPh)
      HistoryRow(
        kind: HistoryKind.confirmed,
        id: m.id,
        time: m.timestamp,
        fishId: m.fishOrSessionId,
        part: '-',
        ph: m.ph,
        result: null,
        modelDevice: m.source,
        local: m.local,
      ),
    for (final InspectionEntry e in data.inspections)
      HistoryRow(
        kind: e.origin == InspectionOrigin.ai
            ? HistoryKind.ai
            : HistoryKind.legacy,
        id: e.id,
        time: e.timestamp,
        fishId: e.fishLabel,
        part: e.partLabel,
        ph: e.ph,
        result: e.result,
        modelDevice: e.model,
        local: e.local,
        entry: e,
        confidence: e.confidence,
      ),
  ];
  return rows;
}

/// Filtered history as CSV. Cells are quoted and spreadsheet formulas neutralised.
String historyRowsCsv(List<HistoryRow> rows) {
  String cell(Object? value) {
    var text = '${value ?? ''}';
    if (RegExp(r'^[\s]*[=+@-]').hasMatch(text)) text = "'$text";
    return '"${text.replaceAll('"', '""')}"';
  }

  final lines = <List<Object?>>[
    [
      'UTC timestamp',
      'Source',
      'Fish / Session ID',
      'Fish part',
      'pH',
      'Classification',
      'Classification status',
      'Confidence',
      'Model / Device',
      'Storage',
      'Experimental prediction',
      'Uncalibrated model score',
      'Model version',
      'Official classification enabled',
      'Measurement ID',
    ],
    for (final r in rows)
      [
        r.time.toUtc().toIso8601String(),
        r.kind.chip,
        r.fishId,
        r.part,
        r.ph?.toStringAsFixed(2),
        r.result?.label ?? (r.ph == null ? '' : phBand(r.ph!).label),
        r.result == VisualFreshness.inconclusive
            ? 'Unable to classify'
            : (r.result == null ? '' : 'Classified'),
        r.confidence == null ? '' : (r.confidence! * 100).toStringAsFixed(1),
        r.modelDevice,
        r.local ? 'This device' : 'Cloud',
        InspectionAiEvidence.decode(r.entry?.notes)?.prediction ?? '',
        InspectionAiEvidence.decode(r.entry?.notes)?.score ?? '',
        InspectionAiEvidence.decode(r.entry?.notes)?.data['modelVersion'] ?? '',
        InspectionAiEvidence.decode(r.entry?.notes) == null ? '' : false,
        r.entry?.measurementId ?? '',
      ],
  ];
  return lines.map((row) => row.map(cell).join(',')).join('\r\n');
}

class HistoryScreen extends StatefulWidget {
  const HistoryScreen({
    super.key,
    required this.data,
    this.onRefresh,
    this.onExport,
  });
  final WorkspaceData data;
  final VoidCallback? onRefresh;
  final Future<void> Function(String filename, String csv)? onExport;

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  HistoryKind? _kind;
  VisualFreshness? _result;
  HistoryClassificationStatus? _classificationStatus;
  FishPart? _part;
  DateTimeRange? _range;
  bool _newestFirst = true;
  int _page = 0;
  int? _perPage;
  bool _exporting = false;
  String _query = '';
  bool _isAdmin = false;
  final _search = TextEditingController();

  @override
  void initState() {
    super.initState();
    unawaited(_loadAdminClaim());
  }

  Future<void> _loadAdminClaim() async {
    if (widget.data.guestProfileId != null) return;
    try {
      final result = await FirebaseAuth.instance.currentUser
          ?.getIdTokenResult();
      final claims = result?.claims ?? const <String, Object?>{};
      if (mounted) {
        setState(
          () => _isAdmin =
              claims['app_role'] == 'admin' || claims['role'] == 'admin',
        );
      }
    } on Object {
      // The service and Firebase rules still enforce write authorization.
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  bool get _filtered =>
      _kind != null ||
      _result != null ||
      _classificationStatus != null ||
      _part != null ||
      _range != null ||
      _query.isNotEmpty;

  void _clear() => setState(() {
    _kind = null;
    _result = null;
    _classificationStatus = null;
    _part = null;
    _range = null;
    _query = '';
    _search.clear();
    _page = 0;
  });

  bool _inRange(DateTime t) {
    final r = _range;
    if (r == null) return true;
    final local = t.toLocal();
    final start = DateTime(r.start.year, r.start.month, r.start.day);
    final end = DateTime(
      r.end.year,
      r.end.month,
      r.end.day,
    ).add(const Duration(days: 1));
    return !local.isBefore(start) && local.isBefore(end);
  }

  List<HistoryRow> _apply(List<HistoryRow> all) {
    final q = _query.trim().toLowerCase();
    final out =
        all.where((r) {
          if (_kind != null && r.kind != _kind) return false;
          if (_part != null && r.part != _part!.label) return false;
          if (_result != null) {
            // Experimental AI guesses count, so "Fresh" finds "AI: Fresh".
            final band =
                (r.result == VisualFreshness.inconclusive
                    ? r.entry?.aiPrediction
                    : null) ??
                r.result ??
                (r.ph == null ||
                        r.kind == HistoryKind.hardware ||
                        r.kind == HistoryKind.ble
                    ? null
                    : phBand(r.ph!));
            if (band != _result) return false;
          }
          if (_classificationStatus != null) {
            if (r.entry == null) return false;
            final unclassified = r.result == VisualFreshness.inconclusive;
            if (_classificationStatus ==
                    HistoryClassificationStatus.unclassified
                ? !unclassified
                : unclassified) {
              return false;
            }
          }
          if (!_inRange(r.time)) return false;
          if (q.isNotEmpty) {
            final hay =
                '${r.fishId} ${r.part} ${r.modelDevice} ${r.kind.chip} ${r.id}'
                    .toLowerCase();
            if (!hay.contains(q)) return false;
          }
          return true;
        }).toList()..sort(
          (a, b) => _newestFirst
              ? b.time.compareTo(a.time)
              : a.time.compareTo(b.time),
        );
    return out;
  }

  Future<void> _export(List<HistoryRow> rows) async {
    if (_exporting) return;
    if (rows.isEmpty) {
      showNotice(
        context,
        'No records match the filters. Clear filters to export history.',
      );
      return;
    }
    setState(() => _exporting = true);
    final csv = historyRowsCsv(rows);
    final filename = widget.data.simulated
        ? 'fish-freshness-monitoring-demo-history.csv'
        : 'fish-freshness-monitoring-history.csv';
    try {
      if (widget.onExport != null) {
        await widget.onExport!(filename, csv);
      } else {
        final box = context.findRenderObject() as RenderBox?;
        await SharePlus.instance.share(
          ShareParams(
            files: [
              XFile.fromData(
                Uint8List.fromList(utf8.encode(csv)),
                mimeType: 'text/csv',
              ),
            ],
            fileNameOverrides: [filename],
            sharePositionOrigin: box == null
                ? null
                : box.localToGlobal(Offset.zero) & box.size,
          ),
        );
      }
      if (mounted) showNotice(context, 'CSV export prepared: $filename');
    } catch (_) {
      if (mounted) await _previewCsv(csv);
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _previewCsv(String csv) => showDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      title: const Text('CSV export'),
      content: SizedBox(
        width: 680,
        child: SingleChildScrollView(child: SelectableText(csv)),
      ),
      actions: [
        TextButton(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: csv));
            if (c.mounted) showNotice(c, 'CSV copied to clipboard.');
          },
          child: const Text('Copy CSV'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(c),
          child: const Text('Close'),
        ),
      ],
    ),
  );

  Future<void> _pickRange() async {
    final now = DateTime.now();
    final range = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2020),
      lastDate: now,
      initialDateRange: _range,
    );
    if (range != null && mounted) {
      setState(() {
        _range = range;
        _page = 0;
      });
    }
  }

  Future<void> _details(HistoryRow row) async {
    final prefs = PreferencesScope.maybeOf(context);
    final style = prefs?.dateFormat ?? DateFormatStyle.usLong;
    await showDialog<void>(
      context: context,
      builder: (dialog) {
        final p = dialog.pal;
        Widget line(String k, String v) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 120,
                child: Text(k, style: TextStyle(color: p.muted)),
              ),
              Expanded(
                child: Text(
                  v,
                  style: TextStyle(color: p.ink, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
        );
        final e = row.entry;
        final evidence = InspectionAiEvidence.decode(e?.notes);
        final band = row.result ?? (row.ph == null ? null : phBand(row.ph!));
        final ai = e?.aiPrediction;
        return AlertDialog(
          title: Text(row.kind.chip),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (e?.thumb != null ||
                      e?.localImagePath != null ||
                      e?.localThumbnailPath != null ||
                      e?.imageStoragePath != null ||
                      e?.firebaseStoragePath != null)
                    Center(
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: ImageThumb(
                          bytes: e!.thumb,
                          storagePath: e.imageStoragePath,
                          firebaseStoragePath: e.firebaseStoragePath,
                          localImagePath: e.localImagePath,
                          localThumbnailPath: e.localThumbnailPath,
                          size: 180,
                        ),
                      ),
                    ),
                  if (evidence != null)
                    Container(
                      key: const Key('history-ai-result'),
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: p.inconclusive.withValues(alpha: .08),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 10,
                            runSpacing: 6,
                            children: [
                              Text(
                                'AI classification',
                                style: TextStyle(
                                  color: p.muted,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(width: 10),
                              FreshnessChip(
                                VisualFreshness.inconclusive,
                                aiPrediction: ai,
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Text(
                            interpretAiResult(
                              part: row.part,
                              prediction: ai,
                              score: evidence.score,
                            ),
                            style: TextStyle(color: p.ink, height: 1.35),
                          ),
                          if (SupabaseConfig.isValid &&
                              FishPart.values.any(
                                (f) => f.label == row.part,
                              )) ...[
                            const SizedBox(height: 10),
                            ExplainResultPanel(
                              request: ExplainRequest(
                                part: row.part,
                                prediction: ai?.label ?? 'Inconclusive',
                                score: evidence.score,
                                ph: row.ph,
                                modelVersion:
                                    '${evidence.data['modelVersion'] ?? 'unknown'}',
                              ),
                              explain: ExplainService().explain,
                            ),
                          ],
                        ],
                      ),
                    ),
                  line('Date & time', formatDateTime(row.time, style)),
                  line('Fish / session', row.fishId),
                  if (row.part != '-') line('Fish part', row.part),
                  if (row.ph != null)
                    line('pH value', row.ph!.toStringAsFixed(2)),
                  if (band != null && evidence == null)
                    line(row.result == null ? 'pH band' : 'Result', band.label),
                  if (row.confidence != null)
                    line(
                      'Confidence',
                      '${(row.confidence! * 100).toStringAsFixed(1)}%',
                    ),
                  line('Model / device', row.modelDevice),
                  if (evidence != null) ...[
                    line(
                      'Experimental AI',
                      evidence.prediction ?? 'Inconclusive',
                    ),
                    if (e?.aiProbabilities case final probabilities?
                        when probabilities.length == 3) ...[
                      line(
                        'Fresh probability',
                        '${(probabilities[0] * 100).toStringAsFixed(1)}%',
                      ),
                      line(
                        'Moderate probability',
                        '${(probabilities[1] * 100).toStringAsFixed(1)}%',
                      ),
                      line(
                        'Spoiled probability',
                        '${(probabilities[2] * 100).toStringAsFixed(1)}%',
                      ),
                    ],
                    line(
                      'Model score',
                      evidence.score == null
                          ? 'N/A'
                          : '${(evidence.score! * 100).toStringAsFixed(1)}% (uncalibrated)',
                    ),
                    line('Model version', '${evidence.data['modelVersion']}'),
                    line(
                      'Model SHA-256',
                      evidence.data['modelSha256'] as String? ??
                          'N/A (inference disabled)',
                    ),
                    line(
                      'Validation',
                      'Independent freshness validation pending; official classification disabled',
                    ),
                    line(
                      'Analysis reason',
                      '${evidence.data['inconclusiveReason']}',
                    ),
                    if (e?.measurementId != null)
                      line('Measurement ID', e!.measurementId!),
                    if (evidence.data['measurementTimestamp'] != null)
                      line(
                        'pH recorded at',
                        '${evidence.data['measurementTimestamp']}',
                      ),
                  ],
                  if (e?.imageSource != null)
                    line('Image source', e!.imageSource!),
                  if (e?.syncStatus != null) line('Cloud sync', e!.syncStatus!),
                  if (e?.meanHue != null)
                    line('Mean hue', '${e!.meanHue!.toStringAsFixed(1)}°'),
                  if (e?.width != null && e!.width! > 0)
                    line('Image size', '${e.width} × ${e.height}'),
                  if (e?.imageStoragePath != null)
                    line('Private storage path', e!.imageStoragePath!),
                  if (e?.localImagePath != null)
                    line('Local image path', e!.localImagePath!),
                  if (e?.firebaseStoragePath != null)
                    line('Storage reference', e!.firebaseStoragePath!),
                  if ((e?.notes ?? '').isNotEmpty)
                    if (evidence == null || evidence.humanNotes.isNotEmpty)
                      line(
                        'Human notes',
                        evidence?.humanNotes ?? e?.notes ?? '',
                      ),
                  line(
                    'Stored',
                    row.local
                        ? e?.syncStatus?.startsWith('Synced') == true
                              ? 'On this device and private cloud'
                              : 'On this device only'
                        : 'Private cloud',
                  ),
                  if (row.result != null &&
                      row.part != '-' &&
                      e?.part != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      interpretationText(e!.part!, row.result!),
                      style: TextStyle(color: p.muted, height: 1.4),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            if (_canEdit(row))
              TextButton.icon(
                onPressed: () {
                  Navigator.pop(dialog);
                  _edit(row);
                },
                icon: const Icon(Icons.edit_outlined),
                label: const Text('Edit'),
              ),
            if (_canDelete(row))
              TextButton.icon(
                onPressed: () {
                  Navigator.pop(dialog);
                  _delete(row);
                },
                icon: Icon(Icons.delete_outline_rounded, color: p.spoiled),
                label: Text('Delete', style: TextStyle(color: p.spoiled)),
              ),
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('Close'),
            ),
          ],
        );
      },
    );
  }

  bool _canEdit(HistoryRow row) {
    final entry = row.entry;
    if (widget.data.simulated || row.kind != HistoryKind.ai || entry == null) {
      return false;
    }
    if (row.local) {
      if (widget.data.guestProfileId != null) return true;
      final uid = FirebaseAuth.instance.currentUser?.uid;
      return uid != null &&
          widget.data.ownerUid == uid &&
          (entry.ownerUid == null || entry.ownerUid == uid);
    }
    return widget.data.guestProfileId == null &&
        widget.data.canWriteCloud &&
        !widget.data.isPendingInspection(row.id) &&
        (_isAdmin || entry.ownerUid == FirebaseAuth.instance.currentUser?.uid);
  }

  bool _canDelete(HistoryRow row) => row.local
      ? row.entry != null ||
            row.kind == HistoryKind.confirmed ||
            row.kind == HistoryKind.ble
      : _canEdit(row);

  Future<void> _edit(HistoryRow row) async {
    final entry = row.entry;
    if (entry == null || !_canEdit(row)) return;
    final id = TextEditingController(text: entry.fishId);
    final notes = TextEditingController(
      text:
          InspectionAiEvidence.decode(entry.notes)?.humanNotes ??
          entry.notes ??
          '',
    );
    final measurement = TextEditingController(text: entry.measurementId ?? '');
    final formKey = GlobalKey<FormState>();
    var saving = false;
    try {
      await showDialog<void>(
        context: context,
        builder: (dialog) => StatefulBuilder(
          builder: (context, setDialog) => AlertDialog(
            title: const Text('Edit inspection metadata'),
            content: SizedBox(
              width: 480,
              child: SingleChildScrollView(
                child: Form(
                  key: formKey,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TextFormField(
                        controller: id,
                        maxLength: 100,
                        decoration: const InputDecoration(
                          labelText: 'Fish / session ID',
                        ),
                        validator: (value) =>
                            value == null ||
                                !RegExp(
                                  r'^[A-Za-z0-9 _.-]{1,100}$',
                                ).hasMatch(value.trim())
                            ? 'Enter a valid, non-empty ID.'
                            : null,
                      ),
                      const SizedBox(height: 8),
                      TextFormField(
                        controller: notes,
                        maxLength: 1000,
                        maxLines: 4,
                        decoration: const InputDecoration(
                          labelText: 'Inspection notes (human observation)',
                        ),
                      ),
                      TextFormField(
                        controller: measurement,
                        enabled: !row.local,
                        maxLength: 128,
                        decoration: const InputDecoration(
                          labelText: 'Confirmed pH measurement ID',
                        ),
                        validator: (value) =>
                            value == null ||
                                value.trim().isEmpty ||
                                RegExp(
                                  r'^[A-Za-z0-9_-]{1,128}$',
                                ).hasMatch(value.trim())
                            ? null
                            : 'Enter a valid measurement ID.',
                      ),
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          'pH association, fish part and AI evidence remain immutable. Human notes are stored separately from the original prediction. To inspect another part, run a new inspection.',
                          style: TextStyle(color: context.pal.muted),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: saving ? null : () => Navigator.pop(dialog),
                child: const Text('Cancel'),
              ),
              FilledButton.icon(
                onPressed: saving
                    ? null
                    : () async {
                        if (!(formKey.currentState?.validate() ?? false)) {
                          return;
                        }
                        setDialog(() => saving = true);
                        try {
                          FirestoreSyncResult? sync;
                          if (row.local) {
                            await widget.data.updateLocalInspectionMetadata(
                              id: row.id,
                              fishId: id.text,
                              humanNotes: notes.text,
                            );
                          } else {
                            sync =
                                await CloudHistoryService.updateInspectionMetadata(
                                  id: row.id,
                                  expectedRevision: entry.revision,
                                  fishId: id.text,
                                  notes: notes.text,
                                  measurementId: measurement.text.trim().isEmpty
                                      ? null
                                      : measurement.text.trim(),
                                );
                          }
                          if (!dialog.mounted) return;
                          Navigator.pop(dialog);
                          if (mounted) {
                            showNotice(
                              context,
                              sync == null
                                  ? 'Local inspection updated.'
                                  : switch (sync) {
                                      FirestoreSyncResult.completed =>
                                        'Inspection updated; Firestore synchronized.',
                                      FirestoreSyncResult.pending =>
                                        'Inspection updated; Firestore synchronization is pending.',
                                      FirestoreSyncResult
                                          .pendingAdminReconciliation =>
                                        'Inspection updated in Realtime Database; Firestore needs authorized admin reconciliation.',
                                      FirestoreSyncResult.failed =>
                                        'Inspection updated; Firestore synchronization failed.',
                                    },
                            );
                          }
                        } catch (error) {
                          if (dialog.mounted) setDialog(() => saving = false);
                          if (mounted) {
                            showNotice(
                              context,
                              error.toString().replaceFirst('Bad state: ', ''),
                            );
                          }
                        }
                      },
                icon: saving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_outlined),
                label: const Text('Update Record'),
              ),
            ],
          ),
        ),
      );
    } finally {
      id.dispose();
      notes.dispose();
      measurement.dispose();
    }
  }

  Future<void> _delete(HistoryRow row) async {
    if (!_canDelete(row)) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Delete history record?'),
        content: Text(
          '${row.kind.chip}\n${row.fishId} · ${row.part}\n${formatDateTime(row.time, PreferencesScope.maybeOf(context)?.dateFormat ?? DateFormatStyle.usLong)}\n\nCloud inspection records are soft-deleted for audit. Stored images are retained.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: context.pal.spoiled),
            onPressed: () => Navigator.pop(dialog, true),
            icon: const Icon(Icons.delete_outline),
            label: const Text('Delete Record'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      if (row.local) {
        if (row.kind == HistoryKind.confirmed) {
          await widget.data.deleteLocalPh(row.id);
        } else if (row.kind == HistoryKind.ble) {
          await widget.data.deleteLocalBlePh(row.id);
        } else {
          await widget.data.deleteLocalInspection(row.id);
        }
        if (mounted) {
          showNotice(context, 'Record removed from this device.');
        }
      } else {
        final entry = row.entry!;
        final sync = await CloudHistoryService.softDeleteInspection(
          id: row.id,
          expectedRevision: entry.revision,
          reason: 'Removed from History by authorized user',
        );
        if (mounted) {
          showNotice(context, switch (sync) {
            FirestoreSyncResult.completed =>
              'Inspection archived and synchronized.',
            FirestoreSyncResult.pending =>
              'Inspection archived. Firestore synchronization is pending.',
            FirestoreSyncResult.pendingAdminReconciliation =>
              'Inspection archived and hidden from active history. Authorized Firestore reconciliation is pending.',
            FirestoreSyncResult.failed =>
              'Inspection archived, but Firestore synchronization and local retry storage failed.',
          });
        }
      }
    } catch (error) {
      if (mounted) {
        showNotice(context, error.toString().replaceFirst('Bad state: ', ''));
      }
    }
  }

  Widget _rowActions(HistoryRow row) {
    final canEdit = _canEdit(row);
    final canDelete = _canDelete(row);
    return Wrap(
      spacing: 0,
      children: [
        IconButton(
          tooltip: 'View Details',
          onPressed: () => _details(row),
          icon: const Icon(
            Icons.visibility_outlined,
            color: Color(0xFF2F80ED),
            size: 18,
          ),
        ),
        if (canEdit)
          IconButton(
            tooltip: 'Edit Record',
            onPressed: () => _edit(row),
            icon: const Icon(
              Icons.edit_outlined,
              color: Color(0xFFE2A52B),
              size: 18,
            ),
          ),
        if (canDelete)
          IconButton(
            tooltip: 'Delete Record',
            onPressed: () => _delete(row),
            icon: const Icon(
              Icons.delete_outline,
              color: Color(0xFFD94A4A),
              size: 18,
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.data,
    builder: (context, _) => _content(context),
  );

  Widget _content(BuildContext context) {
    final p = context.pal;
    final prefs = PreferencesScope.maybeOf(context);
    final style = prefs?.dateFormat ?? DateFormatStyle.usLong;
    final data = widget.data;
    final all = buildHistoryRows(data);
    final counts = {
      for (final k in HistoryKind.values)
        k: all.where((r) => r.kind == k).length,
    };
    final rows = _apply(all);
    final perPage = _perPage ?? prefs?.historyRowsPerPage ?? 10;
    final pages = rows.isEmpty ? 1 : (rows.length / perPage).ceil();
    final page = _page.clamp(0, pages - 1);
    final slice = rows.skip(page * perPage).take(perPage).toList();

    return LayoutBuilder(
      builder: (context, c) {
        final w = c.maxWidth;
        final pad = w < 600 ? 14.0 : 24.0;
        final inner = w - pad * 2;
        final cols = inner >= 900 ? 4 : 2;
        final cw = gridCell(inner, cols, 14);
        final tableMode = inner >= 860;

        final header = Wrap(
          spacing: 12,
          runSpacing: 12,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: inner < 560 ? inner : inner - 300,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.history_rounded, color: p.accent, size: 30),
                      const SizedBox(width: 10),
                      Text(
                        'History',
                        style: Theme.of(context).textTheme.headlineMedium,
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'All sensor readings, pH measurements, and AI inspection results',
                  ),
                ],
              ),
            ),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                AquaButton(
                  label: 'Export CSV',
                  icon: Icons.download_rounded,
                  busy: _exporting,
                  onPressed: () {
                    if (data.readingsError != null ||
                        data.visualError != null) {
                      showNotice(
                        context,
                        'Some history failed to load. Refresh before exporting.',
                      );
                    }
                    _export(rows);
                  },
                ),
                AquaButton(
                  label: 'Refresh',
                  icon: Icons.refresh_rounded,
                  kind: AquaButtonKind.outlined,
                  onPressed: widget.onRefresh,
                ),
              ],
            ),
          ],
        );

        Widget summary(HistoryKind k, String title) => SizedBox(
          width: cw,
          child: AquaCard(
            padding: const EdgeInsets.all(14),
            color: _kind == k ? p.accentSoft : null,
            onTap: () => setState(() {
              _kind = _kind == k ? null : k;
              _page = 0;
            }),
            child: Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: p.accent.withValues(alpha: 0.14),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(k.icon, color: p.accent),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: p.ink,
                          fontWeight: FontWeight.w700,
                          fontSize: 13,
                        ),
                      ),
                      Text(
                        '${counts[k]} records',
                        style: TextStyle(color: p.muted),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );

        final summaries = Wrap(
          spacing: 14,
          runSpacing: 14,
          children: [
            summary(HistoryKind.hardware, 'Hardware pH Readings'),
            summary(HistoryKind.ble, 'Local Bluetooth pH Readings'),
            summary(HistoryKind.confirmed, 'Confirmed pH Measurements'),
            summary(HistoryKind.ai, 'AI Image Inspections'),
            summary(HistoryKind.legacy, 'Legacy Image Analysis'),
          ],
        );

        final tabs = SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final (k, label) in <(HistoryKind?, String)>[
                (null, 'All History'),
                (HistoryKind.hardware, 'Hardware Sensor Readings'),
                (HistoryKind.ble, 'Bluetooth pH Readings'),
                (HistoryKind.confirmed, 'Confirmed pH Measurements'),
                (HistoryKind.ai, 'AI Inspection History'),
                (HistoryKind.legacy, 'Legacy Image Analysis'),
              ])
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(label),
                    selected: _kind == k,
                    showCheckmark: false,
                    selectedColor: p.accent,
                    backgroundColor: p.card,
                    side: BorderSide(color: p.border),
                    labelStyle: TextStyle(
                      color: _kind == k ? p.onAccent : p.ink,
                      fontWeight: FontWeight.w700,
                    ),
                    onSelected: (_) => setState(() {
                      _kind = k;
                      _page = 0;
                    }),
                  ),
                ),
            ],
          ),
        );

        Widget drop<T>(
          String label,
          T? value,
          List<(T?, String)> items,
          ValueChanged<T?> onChanged,
          double width,
        ) => SizedBox(
          width: width,
          child: DropdownButtonFormField<T?>(
            key: ValueKey('$label-$value'),
            initialValue: value,
            isExpanded: true,
            decoration: InputDecoration(labelText: label),
            items: [
              for (final (v, t) in items)
                DropdownMenuItem<T?>(
                  value: v,
                  child: Text(t, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: onChanged,
          ),
        );

        final fw = inner >= 900
            ? (inner - 3 * 12) / 4
            : inner >= 560
            ? (inner - 12) / 2
            : inner;
        final filters = Wrap(
          spacing: 12,
          runSpacing: 12,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: inner >= 900 ? inner * 0.3 : inner,
              child: TextField(
                controller: _search,
                onChanged: (v) => setState(() {
                  _query = v;
                  _page = 0;
                }),
                decoration: InputDecoration(
                  hintText: 'Search fish/session, record, device or fish part…',
                  prefixIcon: const Icon(Icons.search_rounded),
                  suffixIcon: _query.isEmpty
                      ? null
                      : IconButton(
                          tooltip: 'Clear search',
                          icon: const Icon(Icons.close_rounded),
                          onPressed: () => setState(() {
                            _query = '';
                            _search.clear();
                          }),
                        ),
                ),
              ),
            ),
            drop<VisualFreshness>(
              'Classification',
              _result,
              [
                (null, 'All Results'),
                for (final f in officialHistoryClassifications) (f, f.label),
              ],
              (v) => setState(() {
                _result = v;
                _page = 0;
              }),
              fw.clamp(150, 260).toDouble(),
            ),
            drop<HistoryClassificationStatus>(
              'Inspection Status',
              _classificationStatus,
              [
                (null, 'All Statuses'),
                (HistoryClassificationStatus.classified, 'Classified'),
                (
                  HistoryClassificationStatus.unclassified,
                  'Unable to classify',
                ),
              ],
              (v) => setState(() {
                _classificationStatus = v;
                _page = 0;
              }),
              fw.clamp(150, 260).toDouble(),
            ),
            drop<HistoryKind>(
              'Source',
              _kind,
              [
                (null, 'All Sources'),
                for (final k in HistoryKind.values) (k, k.chip),
              ],
              (v) => setState(() {
                _kind = v;
                _page = 0;
              }),
              fw.clamp(150, 260).toDouble(),
            ),
            drop<FishPart>(
              'Fish Part',
              _part,
              [
                (null, 'All fish parts'),
                for (final f in FishPart.values) (f, f.label),
              ],
              (v) => setState(() {
                _part = v;
                _page = 0;
              }),
              fw.clamp(150, 260).toDouble(),
            ),
            AquaButton(
              label: _range == null
                  ? 'Date Range'
                  : '${formatDate(_range!.start, style)} – ${formatDate(_range!.end, style)}',
              icon: Icons.calendar_month_outlined,
              kind: AquaButtonKind.outlined,
              onPressed: _pickRange,
            ),
            AquaButton(
              label: 'Clear Filters',
              icon: Icons.filter_alt_off_outlined,
              kind: AquaButtonKind.outlined,
              onPressed: _filtered ? _clear : null,
            ),
          ],
        );

        Widget table;
        if (data.loading && all.isEmpty) {
          table = const Padding(
            padding: EdgeInsets.all(40),
            child: Center(child: CircularProgressIndicator()),
          );
        } else if (slice.isEmpty) {
          table = EmptyHint(
            icon: Icons.inbox_outlined,
            text: all.isEmpty
                ? (data.readingsError != null
                      ? 'History unavailable. Check connectivity and database authorization.'
                      : 'No records yet. Readings and inspections will appear here.')
                : 'No records match these filters.',
            action: _filtered
                ? AquaButton(
                    label: 'Clear filters',
                    dense: true,
                    kind: AquaButtonKind.tonal,
                    onPressed: _clear,
                  )
                : null,
          );
        } else if (tableMode) {
          table = _HistoryTable(
            rows: slice,
            offset: page * perPage,
            style: style,
            newestFirst: _newestFirst,
            onSort: () => setState(() => _newestFirst = !_newestFirst),
            onView: _details,
            actions: _rowActions,
            minWidth: inner,
          );
        } else {
          table = Column(
            children: [
              for (final r in slice)
                _HistoryCard(
                  row: r,
                  style: style,
                  onView: () => _details(r),
                  onEdit: _canEdit(r) ? () => _edit(r) : null,
                  onDelete: _canDelete(r) ? () => _delete(r) : null,
                ),
            ],
          );
        }

        final pager = Wrap(
          spacing: 14,
          runSpacing: 8,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              rows.isEmpty
                  ? 'Showing 0 records'
                  : 'Showing ${page * perPage + 1} – ${page * perPage + slice.length} of ${rows.length} records',
              style: TextStyle(color: p.muted),
            ),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('Rows per page:', style: TextStyle(color: p.muted)),
                DropdownButton<int>(
                  value: perPage,
                  underline: const SizedBox.shrink(),
                  items: const [10, 25, 50]
                      .map((n) => DropdownMenuItem(value: n, child: Text('$n')))
                      .toList(),
                  onChanged: (v) {
                    if (v == null) return;
                    setState(() {
                      _perPage = v;
                      _page = 0;
                    });
                    prefs?.update(() => prefs.historyRowsPerPage = v);
                  },
                ),
                IconButton(
                  tooltip: 'Previous page',
                  onPressed: page > 0
                      ? () => setState(() => _page = page - 1)
                      : null,
                  icon: const Icon(Icons.chevron_left_rounded),
                ),
                Text(
                  '${page + 1} / $pages',
                  style: TextStyle(color: p.ink, fontWeight: FontWeight.w700),
                ),
                IconButton(
                  tooltip: 'Next page',
                  onPressed: page < pages - 1
                      ? () => setState(() => _page = page + 1)
                      : null,
                  icon: const Icon(Icons.chevron_right_rounded),
                ),
              ],
            ),
          ],
        );

        return ListView(
          padding: EdgeInsets.fromLTRB(pad, 20, pad, 28),
          children: [
            header,
            if (data.pendingInspectionCount > 0 ||
                data.mirrorPendingCount > 0 ||
                data.synchronizationError != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: AquaCard(
                  child: Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '${data.pendingInspectionCount} inspection(s) pending synchronization. '
                        '${data.mirrorPendingCount} Firestore mirror(s) pending.',
                      ),
                      if (data.synchronizationStatus != null)
                        Text(data.synchronizationStatus!),
                      if (data.synchronizationError != null)
                        Text(data.synchronizationProblem),
                      AquaButton(
                        label: 'Retry',
                        icon: Icons.sync,
                        onPressed: () async {
                          await data.retryPendingInspections();
                          widget.onRefresh?.call();
                        },
                      ),
                    ],
                  ),
                ),
              ),
            const SizedBox(height: 18),
            summaries,
            const SizedBox(height: 16),
            tabs,
            const SizedBox(height: 14),
            AquaCard(child: filters),
            const SizedBox(height: 14),
            AquaCard(
              padding: tableMode ? EdgeInsets.zero : const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ClipRRect(
                    borderRadius: tableMode
                        ? const BorderRadius.vertical(top: Radius.circular(20))
                        : BorderRadius.zero,
                    child: table,
                  ),
                  Padding(
                    padding: tableMode
                        ? const EdgeInsets.all(14)
                        : const EdgeInsets.only(top: 10),
                    child: pager,
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _HistoryTable extends StatelessWidget {
  const _HistoryTable({
    required this.rows,
    required this.offset,
    required this.style,
    required this.newestFirst,
    required this.onSort,
    required this.onView,
    required this.actions,
    required this.minWidth,
  });
  final List<HistoryRow> rows;
  final int offset;
  final DateFormatStyle style;
  final bool newestFirst;
  final VoidCallback onSort;
  final ValueChanged<HistoryRow> onView;
  final Widget Function(HistoryRow row) actions;
  final double minWidth;

  static const _flex = [1, 5, 3, 4, 3, 2, 3, 4, 5];

  Widget _cell(int i, Widget child) => Expanded(
    flex: _flex[i],
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: child,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    const headStyle = TextStyle(
      color: Colors.white,
      fontWeight: FontWeight.w700,
      fontSize: 13,
    );
    final width = minWidth < 900 ? 900.0 : minWidth;
    final header = Container(
      color: p.dark ? p.accentDeep : const Color(0xFF0B5E69),
      padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 6),
      child: Row(
        children: [
          _cell(0, const Text('#', style: headStyle)),
          _cell(
            1,
            InkWell(
              onTap: onSort,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Flexible(
                    child: Text(
                      'Date & Time',
                      style: headStyle,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Icon(
                    newestFirst
                        ? Icons.arrow_drop_down_rounded
                        : Icons.arrow_drop_up_rounded,
                    color: Colors.white,
                  ),
                ],
              ),
            ),
          ),
          _cell(
            2,
            const Text(
              'Fish / Session ID',
              style: headStyle,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          _cell(3, const Text('Source', style: headStyle)),
          _cell(4, const Text('Fish Part', style: headStyle)),
          _cell(5, const Text('pH Value', style: headStyle)),
          _cell(
            6,
            const Text(
              'Classification',
              style: headStyle,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          _cell(
            7,
            const Text(
              'Model / Device',
              style: headStyle,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          _cell(8, const Text('Actions', style: headStyle)),
        ],
      ),
    );
    final body = <Widget>[
      for (var i = 0; i < rows.length; i++)
        Container(
          color: i.isEven ? p.card : p.cardAlt,
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
          child: Row(
            children: [
              _cell(
                0,
                Text('${offset + i + 1}', style: TextStyle(color: p.ink)),
              ),
              _cell(
                1,
                Text(
                  formatDateTime(rows[i].time, style),
                  style: TextStyle(color: p.ink),
                ),
              ),
              _cell(
                2,
                Text(
                  rows[i].fishId,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: p.ink, fontWeight: FontWeight.w600),
                ),
              ),
              _cell(
                3,
                Align(
                  alignment: Alignment.centerLeft,
                  child: _SourceChip(rows[i]),
                ),
              ),
              _cell(4, Text(rows[i].part, style: TextStyle(color: p.ink))),
              _cell(
                5,
                Text(
                  rows[i].ph == null ? '-' : rows[i].ph!.toStringAsFixed(2),
                  style: TextStyle(color: p.ink, fontWeight: FontWeight.w700),
                ),
              ),
              _cell(
                6,
                Align(
                  alignment: Alignment.centerLeft,
                  child: rows[i].result == null
                      ? Text('-', style: TextStyle(color: p.muted))
                      : FreshnessChip(
                          rows[i].result!,
                          dense: true,
                          aiPrediction: rows[i].entry?.aiPrediction,
                        ),
                ),
              ),
              _cell(
                7,
                Text(
                  rows[i].modelDevice,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: p.ink),
                ),
              ),
              _cell(
                8,
                Align(alignment: Alignment.centerLeft, child: actions(rows[i])),
              ),
            ],
          ),
        ),
    ];
    final table = SizedBox(
      width: width,
      child: Column(children: [header, ...body]),
    );
    if (minWidth >= 900) return table;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: table,
    );
  }
}

class _SourceChip extends StatelessWidget {
  const _SourceChip(this.row);
  final HistoryRow row;
  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final color = switch (row.kind) {
      HistoryKind.hardware => p.accent,
      HistoryKind.ble => const Color(0xFF008C95),
      HistoryKind.confirmed => const Color(0xFF8E5CD9),
      HistoryKind.ai => const Color(0xFF2F80ED),
      HistoryKind.legacy => p.inconclusive,
    };
    return StatusChip(
      label: row.kind.chip,
      color: color,
      icon: row.kind.icon,
      dense: true,
    );
  }
}

class _HistoryCard extends StatelessWidget {
  const _HistoryCard({
    required this.row,
    required this.style,
    required this.onView,
    this.onEdit,
    this.onDelete,
  });
  final HistoryRow row;
  final DateFormatStyle style;
  final VoidCallback onView;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: p.cardAlt,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.border),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onView,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              if (row.entry != null) ...[
                ImageThumb(
                  bytes: row.entry!.thumb,
                  storagePath: row.entry!.imageStoragePath,
                  firebaseStoragePath: row.entry!.firebaseStoragePath,
                  localImagePath: row.entry!.localImagePath,
                  localThumbnailPath: row.entry!.localThumbnailPath,
                  size: 52,
                ),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        _SourceChip(row),
                        if (row.result != null)
                          FreshnessChip(
                            row.result!,
                            dense: true,
                            aiPrediction: row.entry?.aiPrediction,
                          ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      row.fishId == '-'
                          ? row.modelDevice
                          : '${row.fishId}${row.part == '-' ? '' : ' · ${row.part}'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: p.ink,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      '${formatDateTime(row.time, style)}${row.ph == null ? '' : ' · pH ${row.ph!.toStringAsFixed(2)}'}',
                      style: TextStyle(color: p.muted, fontSize: 12),
                    ),
                  ],
                ),
              ),
              PopupMenuButton<String>(
                tooltip: 'History actions',
                onSelected: (action) {
                  if (action == 'view') onView();
                  if (action == 'edit') onEdit?.call();
                  if (action == 'delete') onDelete?.call();
                },
                itemBuilder: (context) => [
                  const PopupMenuItem(
                    value: 'view',
                    child: ListTile(
                      dense: true,
                      leading: Icon(Icons.visibility_outlined),
                      title: Text('View Details'),
                    ),
                  ),
                  if (onEdit != null)
                    const PopupMenuItem(
                      value: 'edit',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.edit_outlined),
                        title: Text('Edit Record'),
                      ),
                    ),
                  if (onDelete != null)
                    const PopupMenuItem(
                      value: 'delete',
                      child: ListTile(
                        dense: true,
                        leading: Icon(Icons.delete_outline),
                        title: Text('Delete Record'),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shares [csv] as a file, or shows it in a copyable dialog if sharing fails.
Future<void> shareHistoryCsv(
  BuildContext context,
  String csv,
  String filename,
) async {
  try {
    final box = context.findRenderObject() as RenderBox?;
    await SharePlus.instance.share(
      ShareParams(
        files: [
          XFile.fromData(
            Uint8List.fromList(utf8.encode(csv)),
            mimeType: 'text/csv',
          ),
        ],
        fileNameOverrides: [filename],
        sharePositionOrigin: box == null
            ? null
            : box.localToGlobal(Offset.zero) & box.size,
      ),
    );
  } catch (_) {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('CSV export'),
        content: SizedBox(
          width: 680,
          child: SingleChildScrollView(child: SelectableText(csv)),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: csv));
              if (c.mounted) showNotice(c, 'CSV copied to clipboard.');
            },
            child: const Text('Copy CSV'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }
}
