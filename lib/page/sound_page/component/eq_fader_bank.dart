import 'package:flutter/material.dart';
import 'package:pure_music/component/motion.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/equalizer_action_state.dart';

const double _valueSlot = 20;
const double _valueGap = 6;
const double _freqGap = 8;
const double _freqSlot = 18;
const double _thumbHeight = 16;
const double _stepDb = 0.5;

/// 十段竖推子。拖动改增益，双击归零，左侧是 dB 刻度。
class EqFaderBank extends StatelessWidget {
  const EqFaderBank({
    super.key,
    required this.gains,
    required this.height,
    required this.onChanged,
    required this.onChangeEnd,
    this.enabled = true,
  });

  final List<double> gains;
  final double height;
  final void Function(int band, double value) onChanged;
  final VoidCallback onChangeEnd;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final trackHeight = height - _valueSlot - _valueGap - _freqGap - _freqSlot;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: SizedBox(
          height: height,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final scaleWidth = constraints.maxWidth < 420 ? 26.0 : 32.0;
              return Stack(
                children: [
                  Positioned(
                    left: scaleWidth + 8,
                    right: 0,
                    top: _valueSlot + _valueGap + trackHeight / 2,
                    child: IgnorePointer(
                      child: Container(
                        height: 1,
                        color: scheme.onSurface.withValues(alpha: 0.1),
                      ),
                    ),
                  ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: scaleWidth,
                        child: Padding(
                          padding: const EdgeInsets.only(
                            top: _valueSlot + _valueGap,
                            bottom: _freqGap + _freqSlot,
                          ),
                          child: _DbScale(trackHeight: trackHeight),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Row(
                          children: [
                            for (var band = 0; band < gains.length; band++)
                              Expanded(
                                child: _EqFader(
                                  label: eqBandLabels[band],
                                  gain: gains[band],
                                  trackHeight: trackHeight,
                                  enabled: enabled,
                                  onChanged: (value) => onChanged(band, value),
                                  onChangeEnd: onChangeEnd,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _DbScale extends StatelessWidget {
  const _DbScale({required this.trackHeight});

  final double trackHeight;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final style = TextStyle(
      color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
      fontSize: AppType.microlabel,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    const labelHeight = 14.0;
    Widget label(String text, double db) {
      final center =
          (eqGainMaxDb - db) /
              (eqGainMaxDb - eqGainMinDb) *
              (trackHeight - _thumbHeight) +
          _thumbHeight / 2;
      final top = (center - labelHeight / 2).clamp(
        0.0,
        trackHeight - labelHeight,
      );
      return Positioned(
        top: top,
        left: 0,
        right: 6,
        child: SizedBox(
          height: labelHeight,
          child: Align(
            alignment: Alignment.centerRight,
            child: Text(text, maxLines: 1, style: style),
          ),
        ),
      );
    }

    return Stack(
      clipBehavior: Clip.none,
      children: [
        label('+15', 15),
        label('+10', 10),
        label('+5', 5),
        label('0', 0),
        label('-5', -5),
        label('-10', -10),
        label('-15', -15),
      ],
    );
  }
}

class _EqFader extends StatefulWidget {
  const _EqFader({
    required this.label,
    required this.gain,
    required this.trackHeight,
    required this.onChanged,
    required this.onChangeEnd,
    this.enabled = true,
  });

  final String label;
  final double gain;
  final double trackHeight;
  final ValueChanged<double> onChanged;
  final VoidCallback onChangeEnd;
  final bool enabled;

  @override
  State<_EqFader> createState() => _EqFaderState();
}

class _EqFaderState extends State<_EqFader> {
  bool _dragging = false;

  String get _valueText {
    if (!_dragging && widget.gain.abs() < 0.01) return '';
    final abs = widget.gain.abs();
    final body = abs == abs.roundToDouble()
        ? abs.toStringAsFixed(0)
        : abs.toStringAsFixed(1);
    if (abs < 0.01) return '0';
    return '${widget.gain > 0 ? '+' : '-'}$body';
  }

  double _valueFor(double dy) {
    final usable = widget.trackHeight - _thumbHeight;
    final clamped = (dy - _thumbHeight / 2).clamp(0.0, usable);
    final raw = eqGainMaxDb - clamped / usable * (eqGainMaxDb - eqGainMinDb);
    final stepped = (raw / _stepDb).round() * _stepDb;
    return stepped.clamp(eqGainMinDb, eqGainMaxDb).toDouble();
  }

  void _setFrom(double dy) {
    if (!widget.enabled) return;
    final value = _valueFor(dy);
    if ((value - widget.gain).abs() < 0.001) return;
    widget.onChanged(value);
  }

  void _reset() {
    if (!widget.enabled) return;
    widget.onChanged(0);
    widget.onChangeEnd();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final active = _dragging || widget.gain.abs() > 0.01;
    final top =
        (eqGainMaxDb - widget.gain.clamp(eqGainMinDb, eqGainMaxDb)) /
        (eqGainMaxDb - eqGainMinDb) *
        (widget.trackHeight - _thumbHeight);
    return Column(
      children: [
        SizedBox(
          height: _valueSlot,
          child: Center(
            child: Text(
              _valueText,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.clip,
              style: TextStyle(
                color: _dragging ? scheme.primary : scheme.onSurfaceVariant,
                fontSize: AppType.microlabel,
                fontWeight: AppType.weightMedium,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
        const SizedBox(height: _valueGap),
        SizedBox(
          height: widget.trackHeight,
          child: MouseRegion(
            cursor: widget.enabled
                ? SystemMouseCursors.resizeUpDown
                : SystemMouseCursors.basic,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onVerticalDragDown: widget.enabled
                  ? (details) {
                      setState(() => _dragging = true);
                      _setFrom(details.localPosition.dy);
                    }
                  : null,
              onVerticalDragUpdate: widget.enabled
                  ? (details) => _setFrom(details.localPosition.dy)
                  : null,
              onVerticalDragEnd: widget.enabled
                  ? (_) {
                      setState(() => _dragging = false);
                      widget.onChangeEnd();
                    }
                  : null,
              onVerticalDragCancel: widget.enabled
                  ? () {
                      setState(() => _dragging = false);
                      widget.onChangeEnd();
                    }
                  : null,
              onDoubleTap: widget.enabled ? _reset : null,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Center(
                    child: Container(
                      width: 3,
                      height: widget.trackHeight,
                      decoration: BoxDecoration(
                        color: scheme.onSurface.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(1.5),
                      ),
                    ),
                  ),
                  Positioned(
                    top: top,
                    left: 0,
                    right: 0,
                    child: Center(
                      child: AnimatedContainer(
                        duration: MotionDuration.fast,
                        width: _dragging ? 26 : 22,
                        height: _thumbHeight,
                        decoration: BoxDecoration(
                          color: active
                              ? scheme.primary
                              : scheme.onSurfaceVariant.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(3),
                        ),
                        child: Center(
                          child: Container(
                            width: 10,
                            height: 1,
                            color: active
                                ? scheme.onPrimary.withValues(alpha: 0.7)
                                : scheme.surface.withValues(alpha: 0.9),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: _freqGap),
        SizedBox(
          height: _freqSlot,
          child: Center(
            child: Text(
              widget.label,
              maxLines: 1,
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: AppType.microlabel,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
