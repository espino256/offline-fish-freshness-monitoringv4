import 'dart:math' as math;
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../core/app_palette.dart';
import '../core/formatting.dart';
import '../models/ble_ph_reading.dart';
import '../models/telemetry.dart';
import '../models/visual_inspection.dart';
import '../services/firebase_service.dart';
import '../services/local_image_file.dart';
import '../services/supabase_storage_service.dart';

/// Status colour for a freshness label in the active palette.
Color freshnessColor(AppPalette p, VisualFreshness value) => switch (value) {
  VisualFreshness.fresh => p.fresh,
  VisualFreshness.moderate => p.moderate,
  VisualFreshness.spoiled => p.spoiled,
  VisualFreshness.inconclusive => p.inconclusive,
};

IconData freshnessIcon(VisualFreshness value) => switch (value) {
  VisualFreshness.fresh => Icons.check_rounded,
  VisualFreshness.moderate => Icons.warning_amber_rounded,
  VisualFreshness.spoiled => Icons.close_rounded,
  VisualFreshness.inconclusive => Icons.help_outline_rounded,
};

/// pH band used by the ESP32 firmware (Fresh < 6.5, Moderate < 7.2).
VisualFreshness phBand(double ph) => ph < 6.5
    ? VisualFreshness.fresh
    : ph < 7.2
    ? VisualFreshness.moderate
    : VisualFreshness.spoiled;

/// Width of one cell in an [columns]-wide grid that fills [maxWidth].
double gridCell(double maxWidth, int columns, double gap) =>
    ((maxWidth - gap * (columns - 1)) / columns).floorToDouble();

/// Elevated, rounded surface used throughout the workspace.
class AquaCard extends StatelessWidget {
  const AquaCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(18),
    this.onTap,
    this.color,
  });
  final Widget child;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final radius = BorderRadius.circular(20);
    return Container(
      decoration: BoxDecoration(
        color: color ?? p.card,
        borderRadius: radius,
        border: Border.all(color: p.border),
        boxShadow: p.cardShadow,
      ),
      child: Material(
        type: MaterialType.transparency,
        borderRadius: radius,
        child: InkWell(
          borderRadius: radius,
          onTap: onTap,
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
  }
}

/// Title row for a card section.
class SectionHeader extends StatelessWidget {
  const SectionHeader({
    super.key,
    required this.title,
    this.icon,
    this.subtitle,
    this.trailing,
  });
  final String title;
  final IconData? icon;
  final String? subtitle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final heading = Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (icon != null) ...[
          Icon(icon, color: p.accent, size: 24),
          const SizedBox(width: 10),
        ],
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
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (subtitle != null)
                Text(subtitle!, style: TextStyle(color: p.muted, fontSize: 12)),
            ],
          ),
        ),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (trailing != null && constraints.maxWidth < 420) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              heading,
              const SizedBox(height: 4),
              Align(alignment: Alignment.centerRight, child: trailing!),
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(child: heading),
            if (trailing != null) ...[const SizedBox(width: 8), trailing!],
          ],
        );
      },
    );
  }
}

/// Pill showing a status, always paired with an icon and text.
class StatusChip extends StatelessWidget {
  const StatusChip({
    super.key,
    required this.label,
    required this.color,
    this.icon,
    this.dense = false,
  });
  final String label;
  final Color color;
  final IconData? icon;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final text = p.dark ? color : Color.lerp(color, Colors.black, 0.22)!;
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: dense ? 8 : 11,
        vertical: dense ? 3 : 5,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: p.dark ? 0.2 : 0.14),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: dense ? 12 : 14, color: text),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: text,
                fontSize: dense ? 11 : 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Official freshness chip; unclassified legacy or invalid outcomes are labeled separately.
class FreshnessChip extends StatelessWidget {
  const FreshnessChip(
    this.value, {
    super.key,
    this.dense = false,
    this.aiPrediction,
  });
  final VisualFreshness value;
  final bool dense;

  /// Experimental AI guess, shown as "AI: Fresh" when there is no official
  /// result (official classification stays off until validation).
  final VisualFreshness? aiPrediction;

  @override
  Widget build(BuildContext context) {
    final ai = value == VisualFreshness.inconclusive ? aiPrediction : null;
    if (ai != null && ai != VisualFreshness.inconclusive) {
      return Tooltip(
        message: 'Experimental AI estimate, not an official result',
        child: StatusChip(
          label: 'AI: ${ai.label}',
          color: freshnessColor(context.pal, ai),
          icon: Icons.science_outlined,
          dense: dense,
        ),
      );
    }
    return StatusChip(
      label: value.label,
      color: freshnessColor(context.pal, value),
      icon: freshnessIcon(value),
      dense: dense,
    );
  }
}

enum AquaButtonKind { filled, outlined, tonal }

class AquaButton extends StatelessWidget {
  const AquaButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.kind = AquaButtonKind.filled,
    this.busy = false,
    this.dense = false,
    this.danger = false,
  });
  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final AquaButtonKind kind;
  final bool busy, dense, danger;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final filled = kind == AquaButtonKind.filled;
    final accent = danger ? p.spoiled : p.accent;
    final fg = filled ? (danger ? Colors.white : p.onAccent) : accent;
    final content = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (busy)
          SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2, color: fg),
          )
        else if (icon != null)
          Icon(icon, size: 18),
        if (busy || icon != null) const SizedBox(width: 8),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        ),
      ],
    );
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(14),
    );
    final size = Size(0, dense ? 40 : 48);
    final padding = EdgeInsets.symmetric(horizontal: dense ? 14 : 18);
    final action = busy ? null : onPressed;
    switch (kind) {
      case AquaButtonKind.filled:
        return FilledButton(
          onPressed: action,
          style: FilledButton.styleFrom(
            backgroundColor: accent,
            foregroundColor: fg,
            minimumSize: size,
            padding: padding,
            shape: shape,
          ),
          child: content,
        );
      case AquaButtonKind.tonal:
        return FilledButton(
          onPressed: action,
          style: FilledButton.styleFrom(
            backgroundColor: danger
                ? p.spoiled.withValues(alpha: 0.14)
                : p.accentSoft,
            foregroundColor: danger ? accent : (p.dark ? p.ink : p.accentDeep),
            minimumSize: size,
            padding: padding,
            shape: shape,
          ),
          child: content,
        );
      case AquaButtonKind.outlined:
        return OutlinedButton(
          onPressed: action,
          style: OutlinedButton.styleFrom(
            foregroundColor: danger ? accent : p.ink,
            minimumSize: size,
            padding: padding,
            shape: shape,
            side: BorderSide(color: danger ? accent : p.border, width: 1.2),
          ),
          child: content,
        );
    }
  }
}

/// Compact segmented control (Today / 7 Days / 30 Days).
class SegmentedPills<T> extends StatelessWidget {
  const SegmentedPills({
    super.key,
    required this.items,
    required this.value,
    required this.onChanged,
  });
  final List<(T, String)> items;
  final T value;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: p.cardAlt,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (v, label) in items)
            Semantics(
              button: true,
              selected: v == value,
              child: Material(
                color: v == value ? p.accent : Colors.transparent,
                borderRadius: BorderRadius.circular(9),
                child: InkWell(
                  borderRadius: BorderRadius.circular(9),
                  onTap: () => onChanged(v),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: v == value ? p.onAccent : p.muted,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Summary number tile for the dashboard.
class KpiCard extends StatelessWidget {
  const KpiCard({
    super.key,
    required this.icon,
    required this.color,
    required this.label,
    required this.value,
    this.badge,
    this.caption,
  });
  final IconData icon;
  final Color color;
  final String label, value;
  final Widget? badge;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final iconBox = Container(
      width: 46,
      height: 46,
      decoration: BoxDecoration(
        color: color.withValues(alpha: p.dark ? 0.2 : 0.13),
        shape: BoxShape.circle,
      ),
      child: Icon(icon, color: color, size: 24),
    );
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: p.muted,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 2),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              value,
              style: TextStyle(
                color: p.ink,
                fontSize: 26,
                fontWeight: FontWeight.w800,
                height: 1.1,
              ),
            ),
            ?badge,
          ],
        ),
        if (caption case final caption?) ...[
          const SizedBox(height: 3),
          Text(
            caption,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: p.muted, fontSize: 11.5),
          ),
        ],
      ],
    );
    return AquaCard(
      padding: const EdgeInsets.all(14),
      child: LayoutBuilder(
        builder: (context, c) => c.maxWidth < 170
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [iconBox, const SizedBox(height: 10), text],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  iconBox,
                  const SizedBox(width: 12),
                  Expanded(child: text),
                ],
              ),
      ),
    );
  }
}

/// Small image preview with a graceful placeholder.
class ImageThumb extends StatefulWidget {
  const ImageThumb({
    super.key,
    this.bytes,
    this.storagePath,
    this.firebaseStoragePath,
    this.localImagePath,
    this.localThumbnailPath,
    this.size = 48,
    this.icon = Icons.image_outlined,
  });
  final Uint8List? bytes;
  final String? storagePath;
  final String? firebaseStoragePath;
  final String? localImagePath;
  final String? localThumbnailPath;
  final double size;
  final IconData icon;

  @override
  State<ImageThumb> createState() => _ImageThumbState();
}

class _ImageThumbState extends State<ImageThumb> {
  Timer? _urlRefresh;
  Future<String>? _signedUrl;
  Future<Uint8List?>? _firebaseImage;
  Future<Uint8List?>? _localImage;
  String? _path;
  String? _firebasePath;

  @override
  void initState() {
    super.initState();
    _loadUrl();
  }

  @override
  void didUpdateWidget(covariant ImageThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.storagePath != widget.storagePath ||
        oldWidget.firebaseStoragePath != widget.firebaseStoragePath ||
        oldWidget.localImagePath != widget.localImagePath ||
        oldWidget.localThumbnailPath != widget.localThumbnailPath) {
      _loadUrl();
    }
  }

  @override
  void dispose() {
    _urlRefresh?.cancel();
    super.dispose();
  }

  void _loadUrl() {
    _urlRefresh?.cancel();
    if (widget.storagePath != null) {
      _urlRefresh = Timer(const Duration(minutes: 4), () {
        if (mounted) setState(_loadUrl);
      });
    }
    _path = widget.storagePath;
    _signedUrl = _path == null ? null : _createUrl(_path!);
    _firebasePath = widget.firebaseStoragePath;
    _firebaseImage = _firebasePath == null
        ? null
        : FirebaseService.downloadImage(_firebasePath!);
    _localImage = widget.localImagePath == null &&
            widget.localThumbnailPath == null
        ? null
        : _readLocalPreview();
  }

  Future<Uint8List?> _readLocalPreview() async {
    final thumbnailPath = widget.localThumbnailPath;
    if (thumbnailPath != null) {
      final thumbnail = await readLocalImageFile(thumbnailPath);
      if (thumbnail != null) return thumbnail;
    }
    final imagePath = widget.localImagePath;
    return imagePath == null ? null : readLocalImageFile(imagePath);
  }

  Future<String> _createUrl(String path) =>
      SupabaseStorageService.createSignedUrl(path);

  Future<void> _openFullImage() async {
    final path = widget.storagePath;
    final firebasePath = widget.firebaseStoragePath;
    final localPath = widget.localImagePath;
    final bytes = widget.bytes;
    if (localPath != null) {
      try {
        final localBytes = await readLocalImageFile(localPath);
        if (localBytes == null) return;
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          builder: (context) => Dialog(
            insetPadding: const EdgeInsets.all(16),
            child: InteractiveViewer(
              minScale: 0.5,
              maxScale: 5,
              child: Image.memory(localBytes, fit: BoxFit.contain),
            ),
          ),
        );
      } on Object {
        if (mounted) setState(_loadUrl);
      }
      return;
    }
    if (path == null && firebasePath == null && bytes == null) {
      setState(_loadUrl); // Retry a failed signed URL request.
      return;
    }
    String? url;
    Uint8List? firebaseBytes;
    if (firebasePath != null) {
      try {
        firebaseBytes = await FirebaseService.downloadImage(firebasePath);
      } on Object {
        if (mounted) setState(_loadUrl);
        return;
      }
      if (firebaseBytes == null) return;
    } else if (path != null) {
      try {
        url = await SupabaseStorageService.createSignedUrl(path);
      } on Object {
        if (mounted) setState(_loadUrl);
        return;
      }
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        insetPadding: const EdgeInsets.all(16),
        child: InteractiveViewer(
          minScale: 0.5,
          maxScale: 5,
          child: bytes != null || firebaseBytes != null
              ? Image.memory(bytes ?? firebaseBytes!, fit: BoxFit.contain)
              : Image.network(url!, fit: BoxFit.contain),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final placeholder = Container(
      width: widget.size,
      height: widget.size,
      color: p.accentSoft,
      child: Tooltip(
        message: 'Image unavailable ? tap to retry',
        child: Icon(widget.icon, color: p.accent, size: widget.size * 0.5),
      ),
    );
    final bytes = widget.bytes;
    final path = widget.storagePath;
    final firebasePath = widget.firebaseStoragePath;
    final localImage = _localImage;
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: _openFullImage,
        child: bytes != null
            ? Image.memory(
                bytes,
                width: widget.size,
                height: widget.size,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                excludeFromSemantics: true,
                errorBuilder: (_, _, _) => placeholder,
              )
            : localImage != null
            ? FutureBuilder<Uint8List?>(
                future: localImage,
                builder: (context, snapshot) => snapshot.hasData
                    ? Image.memory(
                        snapshot.data!,
                        width: widget.size,
                        height: widget.size,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => placeholder,
                      )
                    : snapshot.hasError ||
                          snapshot.connectionState == ConnectionState.done
                    ? placeholder
                    : SizedBox(
                        width: widget.size,
                        height: widget.size,
                        child: const Center(
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
              )
            : firebasePath != null && _firebaseImage != null
            ? FutureBuilder<Uint8List?>(
                future: _firebaseImage,
                builder: (context, snapshot) => snapshot.hasData
                    ? Image.memory(
                        snapshot.data!,
                        width: widget.size,
                        height: widget.size,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => placeholder,
                      )
                    : snapshot.hasError ||
                          snapshot.connectionState == ConnectionState.done
                    ? placeholder
                    : SizedBox(
                        width: widget.size,
                        height: widget.size,
                        child: const Center(
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
              )
            : path == null || _signedUrl == null
            ? placeholder
            : FutureBuilder<String>(
                future: _signedUrl,
                builder: (context, snapshot) => snapshot.hasData
                    ? Image.network(
                        snapshot.data!,
                        width: widget.size,
                        height: widget.size,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => placeholder,
                      )
                    : snapshot.hasError
                    ? placeholder
                    : SizedBox(
                        width: widget.size,
                        height: widget.size,
                        child: Center(
                          child: SizedBox.square(
                            dimension: widget.size * .35,
                            child: const CircularProgressIndicator(
                              strokeWidth: 2,
                            ),
                          ),
                        ),
                      ),
              ),
      ),
    );
  }
}

/// Centered message with an icon for empty cards.
class EmptyHint extends StatelessWidget {
  const EmptyHint({
    super.key,
    required this.icon,
    required this.text,
    this.action,
  });
  final IconData icon;
  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 8),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: p.accent.withValues(alpha: 0.8)),
            const SizedBox(height: 10),
            Text(
              text,
              textAlign: TextAlign.center,
              style: TextStyle(color: p.muted),
            ),
            if (action != null) ...[const SizedBox(height: 12), action!],
          ],
        ),
      ),
    );
  }
}

class DonutSegment {
  const DonutSegment(this.value, this.color);
  final double value;
  final Color color;
}

/// Ring chart with a centred label.
class DonutChart extends StatelessWidget {
  const DonutChart({
    super.key,
    required this.segments,
    required this.centerValue,
    required this.centerLabel,
    this.size = 170,
  });
  final List<DonutSegment> segments;
  final String centerValue, centerLabel;
  final double size;

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          CustomPaint(
            size: Size.square(size),
            painter: _DonutPainter(segments, p.border),
          ),
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                centerValue,
                style: TextStyle(
                  color: p.ink,
                  fontSize: size * 0.2,
                  fontWeight: FontWeight.w800,
                ),
              ),
              Text(centerLabel, style: TextStyle(color: p.muted, fontSize: 12)),
            ],
          ),
        ],
      ),
    );
  }
}

class _DonutPainter extends CustomPainter {
  _DonutPainter(this.segments, this.track);
  final List<DonutSegment> segments;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = size.width * 0.15;
    final rect = Rect.fromLTWH(
      stroke / 2,
      stroke / 2,
      size.width - stroke,
      size.height - stroke,
    );
    final base = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..color = track;
    final total = segments.fold<double>(0, (s, e) => s + e.value);
    if (total <= 0) {
      canvas.drawArc(rect, 0, math.pi * 2, false, base);
      return;
    }
    var start = -math.pi / 2;
    final visible = segments.where((s) => s.value > 0).length;
    final gap = visible > 1 ? 0.035 : 0.0;
    for (final s in segments) {
      if (s.value <= 0) continue;
      final sweep = s.value / total * math.pi * 2;
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.butt
        ..color = s.color;
      canvas.drawArc(
        rect,
        start + gap / 2,
        math.max(0.001, sweep - gap),
        false,
        paint,
      );
      start += sweep;
    }
  }

  @override
  bool shouldRepaint(covariant _DonutPainter old) =>
      old.segments != segments || old.track != track;
}

/// Time-based pH line chart with freshness bands, a peak marker and
/// hover / touch inspection.
class PhLineChart extends StatefulWidget {
  const PhLineChart({
    super.key,
    required this.readings,
    this.bleReadings = const [],
    required this.start,
    required this.end,
    required this.format,
    this.height = 250,
  });
  final List<Telemetry> readings;
  final List<BlePhReading> bleReadings;
  final DateTime start, end;
  final DateFormatStyle format;
  final double height;

  @override
  State<PhLineChart> createState() => _PhLineChartState();
}

class PhChartPoint {
  const PhChartPoint(this.timestamp, this.ph);
  final DateTime timestamp;
  final double ph;
}

List<PhChartPoint> buildPhChartPoints({
  required Iterable<Telemetry> readings,
  required Iterable<BlePhReading> bleReadings,
  required DateTime start,
  required DateTime end,
}) {
  final points = <PhChartPoint>[];
  void add(DateTime timestamp, double ph) {
    if (ph.isFinite &&
        ph >= 0 &&
        ph <= 14 &&
        timestamp.millisecondsSinceEpoch > 0 &&
        !timestamp.isBefore(start) &&
        !timestamp.isAfter(end)) {
      points.add(PhChartPoint(timestamp, ph));
    }
  }

  for (final reading in readings) {
    if (reading.hasValidSensorValues) add(reading.timestamp, reading.ph);
  }
  for (final reading in bleReadings) {
    if (reading.id.isEmpty || reading.deviceId != BlePhReading.deviceName) {
      continue;
    }
    add(reading.measuredAt ?? reading.receivedAt, reading.ph);
  }
  points.sort((a, b) => a.timestamp.compareTo(b.timestamp));
  return points;
}

class _PhLineChartState extends State<PhLineChart> {
  int? _selected;

  List<PhChartPoint> _points() => buildPhChartPoints(
    readings: widget.readings,
    bleReadings: widget.bleReadings,
    start: widget.start,
    end: widget.end,
  );

  void _pick(double dx, double width, List<PhChartPoint> pts) {
    if (pts.isEmpty) return;
    final span = widget.end.difference(widget.start).inMilliseconds;
    if (span <= 0) return;
    var best = 0;
    var bestDistance = double.infinity;
    for (var i = 0; i < pts.length; i++) {
      final x =
          _PhChartPainter.left +
          (pts[i].timestamp.difference(widget.start).inMilliseconds / span) *
              (width - _PhChartPainter.left - _PhChartPainter.right);
      final d = (x - dx).abs();
      if (d < bestDistance) {
        bestDistance = d;
        best = i;
      }
    }
    if (best != _selected) setState(() => _selected = best);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.pal;
    final pts = _points();
    if (pts.isEmpty) {
      return SizedBox(
        height: widget.height,
        child: const EmptyHint(
          icon: Icons.show_chart_rounded,
          text: 'No sensor readings in this period yet.',
        ),
      );
    }
    final selected = _selected != null && _selected! < pts.length
        ? _selected
        : null;
    return SizedBox(
      height: widget.height,
      child: LayoutBuilder(
        builder: (context, c) => MouseRegion(
          onHover: (e) => _pick(e.localPosition.dx, c.maxWidth, pts),
          onExit: (_) => setState(() => _selected = null),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => _pick(d.localPosition.dx, c.maxWidth, pts),
            onHorizontalDragUpdate: (d) =>
                _pick(d.localPosition.dx, c.maxWidth, pts),
            child: Semantics(
              key: const ValueKey('ph-history-chart'),
              label: 'pH history chart with ${pts.length} points',
              value: selected == null
                  ? null
                  : 'pH ${pts[selected].ph.toStringAsFixed(2)} at '
                        '${formatDateTime(pts[selected].timestamp, widget.format)}',
              child: CustomPaint(
                size: Size(c.maxWidth, widget.height),
                painter: _PhChartPainter(
                  points: pts,
                  start: widget.start,
                  end: widget.end,
                  palette: p,
                  format: widget.format,
                  selected: selected,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PhChartPainter extends CustomPainter {
  _PhChartPainter({
    required this.points,
    required this.start,
    required this.end,
    required this.palette,
    required this.format,
    required this.selected,
  });

  static const left = 42.0, right = 14.0, top = 16.0, bottom = 30.0;
  final List<PhChartPoint> points;
  final DateTime start, end;
  final AppPalette palette;
  final DateFormatStyle format;
  final int? selected;

  void _text(
    Canvas canvas,
    String text,
    Offset at,
    TextStyle style, {
    bool centered = false,
    bool rightAligned = false,
  }) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
    )..layout();
    var dx = at.dx;
    if (centered) dx -= tp.width / 2;
    if (rightAligned) dx -= tp.width;
    tp.paint(canvas, Offset(dx, at.dy - tp.height / 2));
  }

  void _bubble(
    Canvas canvas,
    Size size,
    Offset anchor,
    List<String> lines,
    Color bg,
    Color fg,
  ) {
    const style = TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700);
    final painters = [
      for (final line in lines)
        TextPainter(
          text: TextSpan(
            text: line,
            style: style.copyWith(color: fg),
          ),
          textDirection: TextDirection.ltr,
        )..layout(),
    ];
    final w = painters.fold<double>(0, (m, t) => math.max(m, t.width)) + 16;
    final h = painters.fold<double>(0, (s, t) => s + t.height) + 10;
    final x = (anchor.dx - w / 2)
        .clamp(left, math.max(left, size.width - right - w))
        .toDouble();
    var y = anchor.dy - h - 12;
    if (y < 2) y = anchor.dy + 12;
    final rect = RRect.fromRectAndRadius(
      Rect.fromLTWH(x, y, w, h),
      const Radius.circular(10),
    );
    canvas.drawRRect(rect, Paint()..color = bg);
    var cy = y + 5;
    for (final t in painters) {
      t.paint(canvas, Offset(x + 8, cy));
      cy += t.height;
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final p = palette;
    final w = size.width - left - right;
    final h = size.height - top - bottom;
    if (w <= 0 || h <= 0) return;
    var minPh = points.first.ph, maxPh = points.first.ph;
    for (final pt in points) {
      minPh = math.min(minPh, pt.ph);
      maxPh = math.max(maxPh, pt.ph);
    }
    final yMin = math.max(0.0, math.min(minPh, 6.0) - 0.3);
    final yMax = math.min(14.0, math.max(maxPh, 7.4) + 0.3);
    double yFor(double ph) =>
        top + h * (1 - ((ph - yMin) / (yMax - yMin)).clamp(0.0, 1.0));
    final spanMs = math.max(1, end.difference(start).inMilliseconds);
    double xFor(DateTime t) =>
        left +
        w * (t.difference(start).inMilliseconds / spanMs).clamp(0.0, 1.0);

    // Freshness bands.
    void band(double from, double to, Color color) {
      final a = yFor(to), b = yFor(from);
      if (b <= a) return;
      canvas.drawRect(
        Rect.fromLTRB(left, a, left + w, b),
        Paint()..color = color.withValues(alpha: p.dark ? 0.16 : 0.12),
      );
    }

    band(yMin, 6.5, p.fresh);
    band(6.5, 7.2, p.moderate);
    band(7.2, yMax, p.spoiled);

    final grid = Paint()
      ..color = p.border.withValues(alpha: 0.9)
      ..strokeWidth = 1;
    final axis = TextStyle(
      color: p.muted,
      fontSize: 10.5,
      fontWeight: FontWeight.w600,
    );
    for (var i = 0; i <= 4; i++) {
      final v = yMin + (yMax - yMin) * i / 4;
      final y = yFor(v);
      canvas.drawLine(Offset(left, y), Offset(left + w, y), grid);
      _text(
        canvas,
        v.toStringAsFixed(1),
        Offset(left - 6, y),
        axis,
        rightAligned: true,
      );
    }
    _text(canvas, 'pH', Offset(10, top - 2), axis);

    // Time ticks.
    final longRange = end.difference(start).inHours > 36;
    for (var i = 0; i <= 5; i++) {
      final t = start.add(Duration(milliseconds: (spanMs * i / 5).round()));
      final x = left + w * i / 5;
      canvas.drawLine(Offset(x, top + h), Offset(x, top + h + 4), grid);
      final label = longRange ? formatMonthDay(t) : formatHourLabel(t, format);
      _text(canvas, label, Offset(x, top + h + 15), axis, centered: true);
    }

    // Curve.
    final offsets = [
      for (final pt in points) Offset(xFor(pt.timestamp), yFor(pt.ph)),
    ];
    final path = Path()..moveTo(offsets.first.dx, offsets.first.dy);
    for (var i = 0; i < offsets.length - 1; i++) {
      final a = offsets[i], b = offsets[i + 1];
      final cx = (a.dx + b.dx) / 2;
      path.cubicTo(cx, a.dy, cx, b.dy, b.dx, b.dy);
    }
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.4
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = p.accent,
    );
    if (offsets.length <= 120) {
      for (final o in offsets) {
        canvas.drawCircle(o, 2.6, Paint()..color = p.accent);
      }
    }

    // Peak marker.
    var peak = 0;
    for (var i = 1; i < points.length; i++) {
      if (points[i].ph > points[peak].ph) peak = i;
    }
    final bubbleBg = p.dark ? p.cardAlt : p.ink;
    final bubbleFg = p.dark ? p.ink : Colors.white;
    final focus = selected ?? peak;
    final fo = offsets[focus];
    if (selected != null) {
      canvas.drawLine(
        Offset(fo.dx, top),
        Offset(fo.dx, top + h),
        Paint()
          ..color = p.accent.withValues(alpha: 0.4)
          ..strokeWidth = 1.4,
      );
    }
    canvas.drawCircle(fo, 7, Paint()..color = p.accent.withValues(alpha: 0.25));
    canvas.drawCircle(fo, 4.2, Paint()..color = p.accent);
    canvas.drawCircle(fo, 2, Paint()..color = Colors.white);
    final fp = points[focus];
    _bubble(
      canvas,
      size,
      fo,
      [
        selected == null
            ? 'Peak: ${fp.ph.toStringAsFixed(2)}'
            : 'pH ${fp.ph.toStringAsFixed(2)}',
        formatDateTime(fp.timestamp, format),
      ],
      bubbleBg,
      bubbleFg,
    );

    // Latest value badge.
    if (selected == null || selected != points.length - 1) {
      final last = offsets.last;
      canvas.drawCircle(last, 4.5, Paint()..color = p.accent);
      canvas.drawCircle(last, 2.2, Paint()..color = Colors.white);
      if ((last.dx - fo.dx).abs() > 54) {
        _bubble(
          canvas,
          size,
          last,
          [points.last.ph.toStringAsFixed(2)],
          p.accent,
          p.onAccent,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _PhChartPainter old) =>
      old.points != points ||
      old.selected != selected ||
      old.palette != palette ||
      old.start != start ||
      old.end != end ||
      old.format != format;
}

/// Decorative waves with two fish, used at the bottom of the sidebar.
class WaveArt extends StatelessWidget {
  const WaveArt({super.key, this.height = 150});
  final double height;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: SizedBox(
      height: height,
      width: double.infinity,
      child: CustomPaint(painter: _WavePainter(context.pal.dark)),
    ),
  );
}

class _WavePainter extends CustomPainter {
  _WavePainter(this.dark);
  final bool dark;

  void _fish(Canvas canvas, Offset c, double s, Color color) {
    final body = Path()
      ..moveTo(c.dx - s, c.dy)
      ..quadraticBezierTo(c.dx - s * 0.1, c.dy - s * 0.62, c.dx + s * 0.8, c.dy)
      ..quadraticBezierTo(c.dx - s * 0.1, c.dy + s * 0.62, c.dx - s, c.dy)
      ..close();
    final tail = Path()
      ..moveTo(c.dx + s * 0.7, c.dy)
      ..lineTo(c.dx + s * 1.3, c.dy - s * 0.45)
      ..lineTo(c.dx + s * 1.3, c.dy + s * 0.45)
      ..close();
    final paint = Paint()..color = color;
    canvas.drawPath(body, paint);
    canvas.drawPath(tail, paint);
    canvas.drawCircle(
      Offset(c.dx - s * 0.55, c.dy - s * 0.1),
      s * 0.07,
      Paint()..color = Colors.white,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    final layers = [
      (
        0.38,
        0.55,
        14.0,
        dark ? const Color(0x663DB8B0) : const Color(0x6670C9C4),
      ),
      (
        0.52,
        0.8,
        12.0,
        dark ? const Color(0x883DB8B0) : const Color(0x8844B3B1),
      ),
      (
        0.68,
        1.1,
        10.0,
        dark ? const Color(0xAA2B9A94) : const Color(0xCC167D83),
      ),
    ];
    for (final (level, freq, amp, color) in layers) {
      final path = Path()..moveTo(0, size.height);
      for (double x = 0; x <= size.width; x += 4) {
        final y =
            size.height * level +
            math.sin(x / size.width * math.pi * 2 * freq * 1.5 + level * 6) *
                amp;
        path.lineTo(x, y);
      }
      path
        ..lineTo(size.width, size.height)
        ..close();
      canvas.drawPath(path, Paint()..color = color);
    }
    _fish(
      canvas,
      Offset(size.width * 0.3, size.height * 0.78),
      22,
      dark ? const Color(0xFF1D5E66) : const Color(0xFF0F5E69),
    );
    _fish(
      canvas,
      Offset(size.width * 0.66, size.height * 0.5),
      16,
      dark ? const Color(0xFF3DB8B0) : const Color(0xFF5CC6C1),
    );
  }

  @override
  bool shouldRepaint(covariant _WavePainter old) => old.dark != dark;
}
