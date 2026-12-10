import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';

import '../../core/models.dart';
import '../../core/util/format.dart';
import '../localization.dart';
import '../theme.dart';

/// Smooth dual-line Wi-Fi / cellular signal chart with translucent teal and
/// cyan areas, dashed guide lines and a monospace overlay in the top-left
/// corner (for example `Home Wi-Fi 5G 72%` / `T-Mobile 62%`).
class SignalHistoryChart extends StatelessWidget {
  const SignalHistoryChart({
    super.key,
    this.samples = const [],
    this.wifiLabel,
    this.wifiPercent,
    this.cellularLabel,
    this.cellularPercent,
    this.height = 168,
  });

  /// Rolling history, oldest first. Missing values leave gaps in a series.
  final List<SignalSample> samples;

  final String? wifiLabel;
  final int? wifiPercent;
  final String? cellularLabel;
  final int? cellularPercent;
  final double height;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final wifiColor = adaptiveAccent(context, AppAccents.teal);
    final cellularColor = adaptiveAccent(context, AppAccents.cyan);

    final wifiValue = wifiPercent ?? _lastValue(samples, (s) => s.wifiPercent);
    final cellularValue =
        cellularPercent ?? _lastValue(samples, (s) => s.cellularPercent);

    final wifiName = _resolveLabel(wifiLabel, context.tr('Wi-Fi', 'Wi-Fi'));
    final cellularName = _resolveLabel(
      cellularLabel,
      context.tr('Cellular', '行動網路'),
    );

    final wifiText = wifiValue == null
        ? '$wifiName —'
        : '$wifiName ${wifiValue.round()}%';
    final cellularText = cellularValue == null
        ? '$cellularName —'
        : '$cellularName ${cellularValue.round()}%';

    return SizedBox(
      height: height,
      width: double.infinity,
      child: Stack(
        children: [
          Positioned.fill(
            child: RepaintBoundary(
              child: CustomPaint(
                painter: _SignalHistoryPainter(
                  samples: samples,
                  wifiFallback: wifiValue?.toDouble(),
                  cellularFallback: cellularValue?.toDouble(),
                  wifiColor: wifiColor,
                  cellularColor: cellularColor,
                  gridColor: p.border,
                ),
              ),
            ),
          ),
          Positioned(
            left: 12,
            top: 8,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _LegendLabel(text: wifiText, color: wifiColor),
                const SizedBox(height: 4),
                _LegendLabel(text: cellularText, color: cellularColor),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static String _resolveLabel(String? value, String fallback) {
    final trimmed = value?.trim() ?? '';
    return trimmed.isEmpty ? fallback : trimmed;
  }

  static num? _lastValue(
    List<SignalSample> samples,
    double? Function(SignalSample sample) read,
  ) {
    for (var i = samples.length - 1; i >= 0; i--) {
      final value = read(samples[i]);
      if (value != null) return value;
    }
    return null;
  }
}

class _LegendLabel extends StatelessWidget {
  const _LegendLabel({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: color,
            fontSize: 11,
            fontFamily: 'monospace',
            fontWeight: FontWeight.w600,
            letterSpacing: -0.1,
          ),
        ),
      ],
    );
  }
}

class _SignalHistoryPainter extends CustomPainter {
  _SignalHistoryPainter({
    required this.samples,
    required this.wifiFallback,
    required this.cellularFallback,
    required this.wifiColor,
    required this.cellularColor,
    required this.gridColor,
  });

  final List<SignalSample> samples;
  final double? wifiFallback;
  final double? cellularFallback;
  final Color wifiColor;
  final Color cellularColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final plot = Rect.fromLTRB(2, 48, size.width - 2, size.height - 6);
    if (plot.width <= 0 || plot.height <= 0) return;

    final guidePaint = Paint()
      ..color = gridColor.withValues(alpha: 0.65)
      ..strokeWidth = 0.7;
    final baselinePaint = Paint()
      ..color = gridColor.withValues(alpha: 0.9)
      ..strokeWidth = 0.8;

    for (final fraction in const <double>[0.25, 0.5, 0.75, 1.0]) {
      final y = plot.bottom - plot.height * fraction;
      _drawDashedLine(
        canvas,
        Offset(plot.left, y),
        Offset(plot.right, y),
        guidePaint,
      );
    }
    canvas.drawLine(
      Offset(plot.left, plot.bottom),
      Offset(plot.right, plot.bottom),
      baselinePaint,
    );

    final cellularPoints = _buildPoints(
      samples.map((sample) => sample.cellularPercent).toList(growable: false),
      cellularFallback,
      plot,
    );
    final wifiPoints = _buildPoints(
      samples.map((sample) => sample.wifiPercent).toList(growable: false),
      wifiFallback,
      plot,
    );

    _drawArea(canvas, cellularPoints, plot, cellularColor);
    _drawArea(canvas, wifiPoints, plot, wifiColor);
  }

  List<Offset> _buildPoints(List<double?> values, double? fallback, Rect plot) {
    final points = <Offset>[];
    if (values.isEmpty) {
      final value = (fallback ?? 0).clamp(0.0, 100.0).toDouble();
      final y = _yFor(value, plot);
      return <Offset>[Offset(plot.left, y), Offset(plot.right, y)];
    }

    for (var i = 0; i < values.length; i++) {
      final value = values[i];
      if (value == null) continue;
      final x = values.length == 1
          ? plot.left
          : plot.left + plot.width * (i / (values.length - 1));
      points.add(Offset(x, _yFor(value.clamp(0.0, 100.0).toDouble(), plot)));
    }

    if (points.isEmpty) {
      return const <Offset>[];
    }
    if (points.length == 1) {
      return <Offset>[
        Offset(plot.left, points.first.dy),
        Offset(plot.right, points.first.dy),
      ];
    }
    return points;
  }

  double _yFor(double percent, Rect plot) {
    final normalized = (percent.clamp(0.0, 100.0) / 100.0).toDouble();
    return plot.bottom - normalized * plot.height;
  }

  void _drawArea(Canvas canvas, List<Offset> points, Rect plot, Color color) {
    if (points.isEmpty) return;

    final line = _smoothPath(points);
    final fill = Path.from(line)
      ..lineTo(points.last.dx, plot.bottom)
      ..lineTo(points.first.dx, plot.bottom)
      ..close();

    final fillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [color.withValues(alpha: 0.30), color.withValues(alpha: 0.02)],
      ).createShader(plot);
    canvas.drawPath(fill, fillPaint);

    final linePaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(line, linePaint);

    canvas.drawCircle(points.last, 3.2, Paint()..color = color);
    canvas.drawCircle(
      points.last,
      5.8,
      Paint()..color = color.withValues(alpha: 0.16),
    );
  }

  @override
  bool shouldRepaint(covariant _SignalHistoryPainter oldDelegate) {
    return oldDelegate.samples != samples ||
        oldDelegate.wifiFallback != wifiFallback ||
        oldDelegate.cellularFallback != cellularFallback ||
        oldDelegate.wifiColor != wifiColor ||
        oldDelegate.cellularColor != cellularColor ||
        oldDelegate.gridColor != gridColor;
  }
}

/// 32 x 8 activity matrix (256 rounded cells) that fades from a soft neutral
/// card tone to vibrant teal as `subnetActivity[i]` grows.
class SubnetMatrixChart extends StatelessWidget {
  const SubnetMatrixChart({
    super.key,
    this.activity = const [],
    this.height = 104,
  });

  static const int columns = 32;
  static const int rows = 8;
  static const int cellCount = columns * rows;

  /// Intensities in the 0.0..1.0 range, indexed by the host's last octet.
  final List<double> activity;
  final double height;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final active = adaptiveAccent(context, AppAccents.teal);
    final neutral = Color.lerp(p.elevated, p.border, 0.45) ?? p.elevated;

    return SizedBox(
      height: height,
      width: double.infinity,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _SubnetMatrixPainter(
            activity: activity,
            neutralColor: neutral,
            activeColor: active,
          ),
        ),
      ),
    );
  }
}

class _SubnetMatrixPainter extends CustomPainter {
  _SubnetMatrixPainter({
    required this.activity,
    required this.neutralColor,
    required this.activeColor,
  });

  final List<double> activity;
  final Color neutralColor;
  final Color activeColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    const columns = SubnetMatrixChart.columns;
    const rows = SubnetMatrixChart.rows;
    const gap = 2.0;

    final rawCellWidth = (size.width - gap * (columns - 1)) / columns;
    final rawCellHeight = (size.height - gap * (rows - 1)) / rows;
    final side = math.max(1.0, math.min(rawCellWidth, rawCellHeight));
    final totalWidth = side * columns + gap * (columns - 1);
    final totalHeight = side * rows + gap * (rows - 1);
    final originX = (size.width - totalWidth) / 2;
    final originY = (size.height - totalHeight) / 2;
    final radius = Radius.circular(side * 0.28);

    for (var index = 0; index < SubnetMatrixChart.cellCount; index++) {
      final intensity = index < activity.length
          ? activity[index].clamp(0.0, 1.0).toDouble()
          : 0.0;
      final color = intensity <= 0.001
          ? neutralColor
          : (Color.lerp(neutralColor, activeColor, 0.28 + 0.72 * intensity) ??
                activeColor);
      final paint = Paint()..color = color;

      final column = index % columns;
      final row = index ~/ columns;
      final rect = Rect.fromLTWH(
        originX + column * (side + gap),
        originY + row * (side + gap),
        side,
        side,
      );
      canvas.drawRRect(RRect.fromRectAndRadius(rect, radius), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _SubnetMatrixPainter oldDelegate) {
    return oldDelegate.activity != activity ||
        oldDelegate.neutralColor != neutralColor ||
        oldDelegate.activeColor != activeColor;
  }
}

/// Smooth dual-area download / upload chart with a monospace overlay in the
/// bottom-left corner (`D 75 KB/s` / `U 9.8 KB/s`).
class TrafficHistoryChart extends StatelessWidget {
  const TrafficHistoryChart({
    super.key,
    this.samples = const [],
    this.currentDownBps = 0,
    this.currentUpBps = 0,
    this.height = 152,
  });

  final List<TrafficSample> samples;
  final double currentDownBps;
  final double currentUpBps;
  final double height;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final downColor = adaptiveAccent(context, AppAccents.teal);
    final upColor = adaptiveAccent(context, AppAccents.cyan);

    return SizedBox(
      height: height,
      width: double.infinity,
      child: Stack(
        children: [
          Positioned.fill(
            child: RepaintBoundary(
              child: CustomPaint(
                painter: _TrafficHistoryPainter(
                  samples: samples,
                  downFallback: currentDownBps,
                  upFallback: currentUpBps,
                  downColor: downColor,
                  upColor: upColor,
                  gridColor: p.border,
                ),
              ),
            ),
          ),
          Positioned(
            left: 12,
            bottom: 10,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              decoration: BoxDecoration(
                color: p.card.withValues(alpha: 0.78),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: p.border.withValues(alpha: 0.65),
                  width: 0.7,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  _TrafficLabel(
                    text: 'D ${formatSpeed(currentDownBps)}',
                    color: downColor,
                  ),
                  const SizedBox(height: 2),
                  _TrafficLabel(
                    text: 'U ${formatSpeed(currentUpBps)}',
                    color: upColor,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TrafficLabel extends StatelessWidget {
  const _TrafficLabel({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      maxLines: 1,
      style: TextStyle(
        color: color,
        fontSize: 11,
        fontFamily: 'monospace',
        fontWeight: FontWeight.w600,
        height: 1.15,
      ),
    );
  }
}

class _TrafficHistoryPainter extends CustomPainter {
  _TrafficHistoryPainter({
    required this.samples,
    required this.downFallback,
    required this.upFallback,
    required this.downColor,
    required this.upColor,
    required this.gridColor,
  });

  final List<TrafficSample> samples;
  final double downFallback;
  final double upFallback;
  final Color downColor;
  final Color upColor;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final plot = Rect.fromLTRB(2, 8, size.width - 2, size.height - 8);
    if (plot.width <= 0 || plot.height <= 0) return;

    var maxValue = math.max(_finite(downFallback), _finite(upFallback));
    for (final sample in samples) {
      maxValue = math.max(maxValue, _finite(sample.downBytesPerSec));
      maxValue = math.max(maxValue, _finite(sample.upBytesPerSec));
    }
    final scaleMax = maxValue <= 0 ? 1.0 : maxValue * 1.15;

    final guidePaint = Paint()
      ..color = gridColor.withValues(alpha: 0.6)
      ..strokeWidth = 0.7;
    final baselinePaint = Paint()
      ..color = gridColor.withValues(alpha: 0.9)
      ..strokeWidth = 0.8;

    for (final fraction in const <double>[0.25, 0.5, 0.75, 1.0]) {
      final y = plot.bottom - plot.height * fraction;
      _drawDashedLine(
        canvas,
        Offset(plot.left, y),
        Offset(plot.right, y),
        guidePaint,
      );
    }
    canvas.drawLine(
      Offset(plot.left, plot.bottom),
      Offset(plot.right, plot.bottom),
      baselinePaint,
    );

    final downPoints = _buildPoints(
      samples.map((sample) => _finite(sample.downBytesPerSec)).toList(),
      _finite(downFallback),
      plot,
      scaleMax,
    );
    final upPoints = _buildPoints(
      samples.map((sample) => _finite(sample.upBytesPerSec)).toList(),
      _finite(upFallback),
      plot,
      scaleMax,
    );

    _drawArea(canvas, upPoints, plot, upColor);
    _drawArea(canvas, downPoints, plot, downColor);
  }

  static double _finite(double value) =>
      value.isFinite && value > 0 ? value : 0.0;

  List<Offset> _buildPoints(
    List<double> values,
    double fallback,
    Rect plot,
    double scaleMax,
  ) {
    if (values.isEmpty) {
      final y = _yFor(fallback, plot, scaleMax);
      return <Offset>[Offset(plot.left, y), Offset(plot.right, y)];
    }

    final points = <Offset>[];
    for (var i = 0; i < values.length; i++) {
      final x = values.length == 1
          ? plot.left
          : plot.left + plot.width * (i / (values.length - 1));
      points.add(Offset(x, _yFor(values[i], plot, scaleMax)));
    }
    if (points.length == 1) {
      return <Offset>[
        Offset(plot.left, points.first.dy),
        Offset(plot.right, points.first.dy),
      ];
    }
    return points;
  }

  double _yFor(double value, Rect plot, double scaleMax) {
    final normalized = (value.clamp(0.0, scaleMax) / scaleMax).toDouble();
    return plot.bottom - normalized * plot.height;
  }

  void _drawArea(Canvas canvas, List<Offset> points, Rect plot, Color color) {
    if (points.isEmpty) return;

    final line = _smoothPath(points);
    final fill = Path.from(line)
      ..lineTo(points.last.dx, plot.bottom)
      ..lineTo(points.first.dx, plot.bottom)
      ..close();

    final fillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [color.withValues(alpha: 0.32), color.withValues(alpha: 0.02)],
      ).createShader(plot);
    canvas.drawPath(fill, fillPaint);

    final linePaint = Paint()
      ..color = color.withValues(alpha: 0.95)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.9
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(line, linePaint);

    canvas.drawCircle(points.last, 2.8, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant _TrafficHistoryPainter oldDelegate) {
    return oldDelegate.samples != samples ||
        oldDelegate.downFallback != downFallback ||
        oldDelegate.upFallback != upFallback ||
        oldDelegate.downColor != downColor ||
        oldDelegate.upColor != upColor ||
        oldDelegate.gridColor != gridColor;
  }
}

// ---------------------------------------------------------------------------
// Shared painting helpers

Path _smoothPath(List<Offset> points) {
  final path = Path();
  if (points.isEmpty) return path;
  path.moveTo(points.first.dx, points.first.dy);
  if (points.length == 1) return path;

  for (var i = 0; i < points.length - 1; i++) {
    final p0 = i == 0 ? points[i] : points[i - 1];
    final p1 = points[i];
    final p2 = points[i + 1];
    final p3 = i + 2 < points.length ? points[i + 2] : p2;

    final control1 = Offset(
      p1.dx + (p2.dx - p0.dx) / 6,
      p1.dy + (p2.dy - p0.dy) / 6,
    );
    final control2 = Offset(
      p2.dx - (p3.dx - p1.dx) / 6,
      p2.dy - (p3.dy - p1.dy) / 6,
    );
    path.cubicTo(
      control1.dx,
      control1.dy,
      control2.dx,
      control2.dy,
      p2.dx,
      p2.dy,
    );
  }
  return path;
}

void _drawDashedLine(
  Canvas canvas,
  Offset start,
  Offset end,
  Paint paint, {
  double dash = 4,
  double gap = 5,
}) {
  final total = (end - start).distance;
  if (total <= 0) {
    canvas.drawLine(start, end, paint);
    return;
  }
  final direction = (end - start) / total;
  var travelled = 0.0;
  while (travelled < total) {
    final dashEnd = math.min(travelled + dash, total);
    canvas.drawLine(
      start + direction * travelled,
      start + direction * dashEnd,
      paint,
    );
    travelled = dashEnd + gap;
  }
}
