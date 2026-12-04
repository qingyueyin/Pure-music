import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/equalizer_action_state.dart';

const double _curveMinHz = 20;
const double _curveMaxHz = 20000;
const double _curvePadLeft = 34;
const double _curvePadRight = 12;
const double _curvePadTop = 14;
const double _curvePadBottom = 22;

class _CurveGeometry {
  _CurveGeometry(this.size, {this.showFrequencyLabels = true});

  final Size size;
  final bool showFrequencyLabels;

  double get left => _curvePadLeft;
  double get right => size.width - _curvePadRight;
  double get top => _curvePadTop;
  double get bottom =>
      size.height - (showFrequencyLabels ? _curvePadBottom : 8);

  double xFor(double hz) {
    final ratio =
        math.log(hz / _curveMinHz) / math.log(_curveMaxHz / _curveMinHz);
    return left + (right - left) * ratio;
  }

  double yFor(double gain) {
    final ratio = (eqGainMaxDb - gain) / (eqGainMaxDb - eqGainMinDb);
    return top + (bottom - top) * ratio;
  }

  double gainFor(double y) {
    final ratio = ((y - top) / (bottom - top)).clamp(0.0, 1.0);
    return eqGainMaxDb - ratio * (eqGainMaxDb - eqGainMinDb);
  }

  int nearestBand(double x) {
    var best = 0;
    var bestDistance = double.infinity;
    for (var i = 0; i < eqBandFrequenciesHz.length; i++) {
      final distance = (xFor(eqBandFrequenciesHz[i]) - x).abs();
      if (distance < bestDistance) {
        best = i;
        bestDistance = distance;
      }
    }
    return best;
  }
}

/// 可拖动的 10 段均衡器曲线。上下拖动节点调增益，滚轮微调 0.5 dB。
class EqCurveEditor extends StatefulWidget {
  const EqCurveEditor({
    super.key,
    required this.gains,
    required this.enabled,
    required this.selectedBand,
    required this.onSelectedBandChanged,
    required this.onGainChanged,
    required this.onGainChangeEnd,
    this.highlightSelection = true,
    this.highlightedBands = const <int>{},
    this.showFrequencyLabels = true,
  });

  final List<double> gains;
  final bool enabled;
  final int selectedBand;
  final ValueChanged<int> onSelectedBandChanged;
  final void Function(int band, double gain) onGainChanged;
  final VoidCallback onGainChangeEnd;

  /// 关闭后不画选中节点外圈、引导线和加粗频段标签，用于只读预览。
  final bool highlightSelection;

  /// 需要轻微高亮的频段，用于宏旋钮拖动时指示影响的频段。
  final Set<int> highlightedBands;

  /// 画布内是否画频率刻度。专业模式由下方频段条代替，避免同一行频率出现两次。
  final bool showFrequencyLabels;

  @override
  State<EqCurveEditor> createState() => _EqCurveEditorState();
}

class _EqCurveEditorState extends State<EqCurveEditor> {
  int? _draggingBand;
  Timer? _wheelSaveTimer;
  bool _pointerActive = false;

  _CurveGeometry _geometry(Size size) =>
      _CurveGeometry(size, showFrequencyLabels: widget.showFrequencyLabels);

  void _setPointerActive(bool active) {
    if (_pointerActive == active) return;
    setState(() => _pointerActive = active);
  }

  @override
  void dispose() {
    if (_wheelSaveTimer?.isActive ?? false) {
      _wheelSaveTimer!.cancel();
      widget.onGainChangeEnd();
    }
    super.dispose();
  }

  void _selectAt(double x, Size size) {
    final band = _geometry(size).nearestBand(x);
    if (band != widget.selectedBand) widget.onSelectedBandChanged(band);
  }

  void _updateGain(int band, double gain) {
    final next = (gain * 10).round() / 10;
    final clamped = next.clamp(eqGainMinDb, eqGainMaxDb).toDouble();
    if ((widget.gains[band] - clamped).abs() < 0.001) return;
    widget.onGainChanged(band, clamped);
  }

  void _handlePointerSignal(PointerSignalEvent event, Size size) {
    if (!widget.enabled || event is! PointerScrollEvent) return;
    if (event.scrollDelta.dy == 0) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (event) {
      if (event is! PointerScrollEvent) return;
      final geometry = _geometry(size);
      final band = geometry.nearestBand(event.localPosition.dx);
      final delta = event.scrollDelta.dy > 0 ? -0.5 : 0.5;
      widget.onSelectedBandChanged(band);
      _updateGain(band, widget.gains[band] + delta);
      _wheelSaveTimer?.cancel();
      _wheelSaveTimer = Timer(const Duration(milliseconds: 300), () {
        _wheelSaveTimer = null;
        widget.onGainChangeEnd();
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        return MouseRegion(
          cursor: widget.enabled
              ? SystemMouseCursors.resizeUpDown
              : SystemMouseCursors.basic,
          child: Listener(
            onPointerDown: (_) => _setPointerActive(true),
            onPointerUp: (_) => _setPointerActive(false),
            onPointerCancel: (_) => _setPointerActive(false),
            onPointerSignal: (event) => _handlePointerSignal(event, size),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: widget.enabled
                  ? (details) => _selectAt(details.localPosition.dx, size)
                  : null,
              onPanStart: widget.enabled
                  ? (details) {
                      final band = _geometry(
                        size,
                      ).nearestBand(details.localPosition.dx);
                      _draggingBand = band;
                      widget.onSelectedBandChanged(band);
                    }
                  : null,
              onPanUpdate: widget.enabled
                  ? (details) {
                      final band = _draggingBand;
                      if (band == null) return;
                      _updateGain(
                        band,
                        _geometry(size).gainFor(details.localPosition.dy),
                      );
                    }
                  : null,
              onPanEnd: widget.enabled
                  ? (_) {
                      if (_draggingBand == null) return;
                      _draggingBand = null;
                      widget.onGainChangeEnd();
                    }
                  : null,
              onPanCancel: widget.enabled
                  ? () {
                      if (_draggingBand == null) return;
                      _draggingBand = null;
                      widget.onGainChangeEnd();
                    }
                  : null,
              child: CustomPaint(
                painter: _EqCurvePainter(
                  gains: widget.gains,
                  enabled: widget.enabled,
                  selectedBand: widget.selectedBand,
                  scheme: scheme,
                  highlightSelection: widget.highlightSelection,
                  highlightedBands: widget.highlightedBands,
                  showFrequencyLabels: widget.showFrequencyLabels,
                  showValueLabel:
                      widget.enabled &&
                      widget.highlightSelection &&
                      _pointerActive,
                ),
                child: const SizedBox.expand(),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _EqCurvePainter extends CustomPainter {
  _EqCurvePainter({
    required List<double> gains,
    required this.enabled,
    required this.selectedBand,
    required this.scheme,
    required this.highlightSelection,
    required this.highlightedBands,
    required this.showFrequencyLabels,
    required this.showValueLabel,
  }) : gains = List<double>.of(gains);

  final List<double> gains;
  final bool enabled;
  final int selectedBand;
  final ColorScheme scheme;
  final bool highlightSelection;
  final Set<int> highlightedBands;
  final bool showFrequencyLabels;
  final bool showValueLabel;

  static const List<double> _gridGains = [12, 6, 0, -6, -12];

  @override
  void paint(Canvas canvas, Size size) {
    final geometry = _CurveGeometry(
      size,
      showFrequencyLabels: showFrequencyLabels,
    );
    final rect = Rect.fromLTRB(0, 0, size.width, size.height);
    canvas.save();
    canvas.clipRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(AppRadius.md)),
    );
    canvas.drawRect(
      rect,
      Paint()..color = scheme.surfaceContainerHighest.withValues(alpha: 0.35),
    );
    _paintGrid(canvas, geometry);
    _paintCurve(canvas, geometry);
    _paintNodes(canvas, geometry);
    canvas.restore();
  }

  void _paintGrid(Canvas canvas, _CurveGeometry geometry) {
    final linePaint = Paint()
      ..strokeWidth = 1
      ..color = scheme.onSurface.withValues(alpha: 0.06);
    final zeroPaint = Paint()
      ..strokeWidth = 1
      ..color = scheme.onSurface.withValues(alpha: 0.22);
    for (final gain in _gridGains) {
      final y = geometry.yFor(gain);
      canvas.drawLine(
        Offset(geometry.left, y),
        Offset(geometry.right, y),
        gain == 0 ? zeroPaint : linePaint,
      );
      _paintText(
        canvas,
        gain == 0 ? '0' : '${gain > 0 ? '+' : ''}${gain.toInt()}',
        Offset(geometry.left - 6, y),
        scheme.onSurfaceVariant,
        alignRight: true,
        centerVertically: true,
      );
    }
    final bandPaint = Paint()
      ..strokeWidth = 1
      ..color = scheme.onSurface.withValues(alpha: 0.05);
    final highlightPaint = Paint()
      ..color = scheme.primary.withValues(alpha: 0.05);
    for (var i = 0; i < eqBandFrequenciesHz.length; i++) {
      final x = geometry.xFor(eqBandFrequenciesHz[i]);
      if (highlightedBands.contains(i)) {
        final half = geometry.xFor(eqBandFrequenciesHz[i] * 1.14) - x;
        canvas.drawRect(
          Rect.fromLTRB(x - half, geometry.top, x + half, geometry.bottom),
          highlightPaint,
        );
      }
      canvas.drawLine(
        Offset(x, geometry.top),
        Offset(x, geometry.bottom),
        bandPaint,
      );
      final focused = highlightSelection && i == selectedBand;
      if (showFrequencyLabels) {
        _paintText(
          canvas,
          eqBandLabels[i],
          Offset(x, geometry.bottom + 5),
          focused ? scheme.primary : scheme.onSurfaceVariant,
          centerHorizontally: true,
          bold: focused,
        );
      }
    }
  }

  void _paintCurve(Canvas canvas, _CurveGeometry geometry) {
    final points = <Offset>[
      Offset(geometry.xFor(_curveMinHz), geometry.yFor(0)),
      for (var i = 0; i < gains.length; i++)
        Offset(geometry.xFor(eqBandFrequenciesHz[i]), geometry.yFor(gains[i])),
      Offset(geometry.xFor(_curveMaxHz), geometry.yFor(0)),
    ];
    final path = _smoothPath(points);
    final color = enabled
        ? scheme.primary
        : scheme.onSurface.withValues(alpha: 0.4);
    final fill = Path.from(path)
      ..lineTo(points.last.dx, geometry.yFor(0))
      ..lineTo(points.first.dx, geometry.yFor(0))
      ..close();
    canvas.drawPath(
      fill,
      Paint()..color = color.withValues(alpha: enabled ? 0.14 : 0.06),
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeJoin = StrokeJoin.round
        ..color = color,
    );
    if (highlightSelection) {
      final guideX = geometry.xFor(eqBandFrequenciesHz[selectedBand]);
      canvas.drawLine(
        Offset(guideX, geometry.top),
        Offset(guideX, geometry.bottom),
        Paint()
          ..strokeWidth = 1
          ..color = color.withValues(alpha: 0.35),
      );
    }
  }

  Path _smoothPath(List<Offset> points) {
    final path = Path()..moveTo(points.first.dx, points.first.dy);
    for (var i = 0; i < points.length - 1; i++) {
      final p0 = points[math.max(i - 1, 0)];
      final p1 = points[i];
      final p2 = points[i + 1];
      final p3 = points[math.min(i + 2, points.length - 1)];
      final c1 = p1 + (p2 - p0) / 6;
      final c2 = p2 - (p3 - p1) / 6;
      path.cubicTo(c1.dx, c1.dy, c2.dx, c2.dy, p2.dx, p2.dy);
    }
    return path;
  }

  void _paintNodes(Canvas canvas, _CurveGeometry geometry) {
    final color = enabled
        ? scheme.primary
        : scheme.onSurface.withValues(alpha: 0.4);
    for (var i = 0; i < gains.length; i++) {
      final center = Offset(
        geometry.xFor(eqBandFrequenciesHz[i]),
        geometry.yFor(gains[i]),
      );
      final selected = highlightSelection && i == selectedBand;
      if (selected) {
        canvas.drawCircle(
          center,
          9,
          Paint()..color = color.withValues(alpha: 0.16),
        );
      }
      canvas.drawCircle(center, selected ? 5.5 : 4, Paint()..color = color);
      canvas.drawCircle(
        center,
        selected ? 2.5 : 1.8,
        Paint()..color = scheme.surface,
      );
    }
    if (!showValueLabel) return;
    final value = gains[selectedBand];
    final label = '${value >= 0 ? '+' : ''}${value.toStringAsFixed(1)} dB';
    final center = Offset(
      geometry.xFor(eqBandFrequenciesHz[selectedBand]),
      geometry.yFor(value),
    );
    _paintPill(canvas, geometry, center, label);
  }

  void _paintPill(
    Canvas canvas,
    _CurveGeometry geometry,
    Offset center,
    String label,
  ) {
    final painter = _textPainter(
      label,
      scheme.onPrimary,
      bold: true,
      size: AppType.microlabel,
    );
    final width = painter.width + 12;
    const height = 18.0;
    var left = center.dx - width / 2;
    left = left.clamp(geometry.left, geometry.right - width).toDouble();
    var top = center.dy - height - 10;
    if (top < geometry.top) top = center.dy + 10;
    final rect = Rect.fromLTWH(left, top, width, height);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(9)),
      Paint()..color = scheme.primary,
    );
    painter.paint(
      canvas,
      Offset(
        rect.center.dx - painter.width / 2,
        rect.center.dy - painter.height / 2,
      ),
    );
  }

  TextPainter _textPainter(
    String text,
    Color color, {
    bool bold = false,
    double size = 9.5,
  }) {
    return TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: size,
          fontWeight: bold ? AppType.weightSemibold : AppType.weightRegular,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
  }

  void _paintText(
    Canvas canvas,
    String text,
    Offset anchor,
    Color color, {
    bool alignRight = false,
    bool centerHorizontally = false,
    bool centerVertically = false,
    bool bold = false,
  }) {
    final painter = _textPainter(text, color, bold: bold);
    var dx = anchor.dx;
    if (alignRight) dx -= painter.width;
    if (centerHorizontally) dx -= painter.width / 2;
    var dy = anchor.dy;
    if (centerVertically) dy -= painter.height / 2;
    painter.paint(canvas, Offset(dx, dy));
  }

  @override
  bool shouldRepaint(covariant _EqCurvePainter oldDelegate) {
    if (oldDelegate.enabled != enabled ||
        oldDelegate.selectedBand != selectedBand ||
        oldDelegate.scheme != scheme ||
        oldDelegate.highlightSelection != highlightSelection ||
        oldDelegate.showFrequencyLabels != showFrequencyLabels ||
        oldDelegate.showValueLabel != showValueLabel ||
        !setEquals(oldDelegate.highlightedBands, highlightedBands)) {
      return true;
    }
    if (oldDelegate.gains.length != gains.length) return true;
    for (var i = 0; i < gains.length; i++) {
      if ((oldDelegate.gains[i] - gains[i]).abs() > 0.0001) return true;
    }
    return false;
  }
}
