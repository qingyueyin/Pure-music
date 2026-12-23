import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

const lyricSmoothTransitionDuration = Duration(milliseconds: 700);
const lyricSmoothTransitionCurve = Cubic(0.25, 0.0, 0.2, 1.0);

/// 紧急回退：设为 1 时回到固定弹簧和间奏点阵固定三等分退场。
bool get useLegacyLyricTiming =>
    Platform.environment['PURE_MUSIC_EXPERIMENT_LYRIC_TIMING_LEGACY'] == '1';

/// 切行缩放/浮起/模糊共用弹簧（不按行距变化时的回退值）。
const lyricLineSwitchSpring = SpringDescription(
  mass: 1,
  stiffness: 100,
  damping: 18,
);

/// 行位移用略过阻尼：zeta 1.1 不回弹，k=100 比 200 慢一档，切行距离改成真实行距后不会甩出去。
const lyricLinePositionSpring = SpringDescription(
  mass: 1,
  stiffness: 100,
  damping: 22,
);

/// 间奏点阵收尾最多提前量。
const double lyricMaxEndOffsetSeconds = 0.5;

/// 行距（相邻两行之间的时间间隔，秒）映射成弹簧响应参数。
double lyricTimingResponse(double gapSeconds) {
  final clamped = gapSeconds.isFinite
      ? gapSeconds.clamp(0.0, 0.75)
      : 0.0;
  return ((clamped - 0.2) / 0.55).clamp(0.0, 1.0);
}

double lyricTimingRatio(double gapSeconds) {
  return (1.0 - lyricTimingResponse(gapSeconds)) * 0.12 + 0.78;
}

double lyricTimingFrequency(double gapSeconds) {
  return 2.0 * math.pi / (lyricTimingResponse(gapSeconds) * 0.27 + 0.48);
}

/// 按行距生成弹簧：行距宽更软，行距窄更紧。
SpringDescription lyricSpringForGap(double gapSeconds, {double mass = 1.0}) {
  final ratio = lyricTimingRatio(gapSeconds);
  final frequency = lyricTimingFrequency(gapSeconds);
  final stiffness = frequency * frequency;
  return SpringDescription(
    mass: mass,
    stiffness: stiffness,
    damping: 2.0 * ratio * math.sqrt(mass * stiffness),
  );
}

/// 欠阻尼弹簧从位移 1 收敛到 0.001 所需的时长（秒）。
double lyricSettlingDurationSeconds(double gapSeconds) {
  final ratio = lyricTimingRatio(gapSeconds);
  final b = ratio / math.sqrt(1.0 - ratio * ratio);
  return -math.log(0.001 / (1.0 + b.abs())) /
      (lyricTimingFrequency(gapSeconds) * ratio);
}

/// 相邻两行之间的人声结束到下一行开始的时间，负值按 0 处理。
double lyricGapSecondsForLine({
  required Duration lineStart,
  required Duration previousStart,
  required Duration previousLength,
}) {
  final gapMs = (lineStart - previousStart - previousLength).inMilliseconds;
  return gapMs <= 0 ? 0.0 : gapMs / 1000.0;
}

/// 间奏三点按各自收敛时长错开启动（dot3 最早），同时收尾。
const List<double> lyricInstrumentalDotGaps = <double>[0.0, 0.45, 0.75];

double lyricInstrumentalDotExitStart(
  int staggerIndex,
  double exitFraction,
  double exitEnd,
) {
  final index = staggerIndex.clamp(0, lyricInstrumentalDotGaps.length - 1);
  final total = lyricSettlingDurationSeconds(lyricInstrumentalDotGaps.last);
  final duration = lyricSettlingDurationSeconds(
    lyricInstrumentalDotGaps[index],
  );
  final span = exitFraction * (duration / total).clamp(0.0, 1.0);
  return (exitEnd - span).clamp(0.0, exitEnd);
}

double lyricSmoothTransitionInterpolator(double t, double start, double end) {
  final progress = lyricSmoothTransitionCurve.transform(t);
  return start + (end - start) * progress;
}

int lyricStaggerDelayMs({
  required int itemIndex,
  required int visibleStartIndex,
}) {
  final distance = (itemIndex - visibleStartIndex).abs();
  var step = 50.0;
  var total = 0.0;
  for (var i = 0; i < distance; i++) {
    total += step;
    step /= 1.05;
  }
  return total.toInt();
}

Duration lyricSpringItemDelay({
  required int itemIndex,
  required int visibleStartIndex,
}) {
  return Duration(
    milliseconds: lyricStaggerDelayMs(
      itemIndex: itemIndex,
      visibleStartIndex: visibleStartIndex,
    ),
  );
}

/// 从补偿位移回到 0 时不允许越过终点，避免整列下沉。
double lyricStaggerClampedOffset(double value, double origin) {
  if (origin >= 0) {
    return value < 0 ? 0.0 : value;
  }
  return value > 0 ? 0.0 : value;
}

bool canStartLyricStagger({
  required bool enabled,
  required int previousIndex,
  required int nextIndex,
  required bool isUserDragging,
  required bool skipNextAfterDrag,
}) {
  if (!enabled || isUserDragging || skipNextAfterDrag) return false;
  if (previousIndex < 0 || nextIndex < 0 || previousIndex == nextIndex) {
    return false;
  }
  return (nextIndex - previousIndex).abs() <= 10;
}

enum LyricUserScrollPhase { ignored, started, updated, ended }

class LyricUserScrollTracker {
  bool _isActive = false;

  bool get isActive => _isActive;

  LyricUserScrollPhase start() {
    if (_isActive) return LyricUserScrollPhase.updated;
    _isActive = true;
    return LyricUserScrollPhase.started;
  }

  LyricUserScrollPhase update() {
    if (!_isActive) return LyricUserScrollPhase.ignored;
    return LyricUserScrollPhase.updated;
  }

  LyricUserScrollPhase end() {
    if (!_isActive) return LyricUserScrollPhase.ignored;
    _isActive = false;
    return LyricUserScrollPhase.ended;
  }
}

/// 滚轮没有 dragDetails，不能走 update()，否则永远进不了用户翻看 hold。
LyricUserScrollPhase lyricPhaseForUserScrollNotification({
  required LyricUserScrollTracker tracker,
  required bool idle,
}) => idle ? tracker.end() : tracker.start();

class LyricStaggerTransition extends StatefulWidget {
  const LyricStaggerTransition({
    super.key,
    required this.enabled,
    required this.generation,
    required this.shiftY,
    required this.delay,
    this.gapSeconds = 0.0,
    required this.child,
  });

  final bool enabled;
  final int generation;
  final double shiftY;
  final Duration delay;
  final double gapSeconds;
  final Widget child;

  @override
  State<LyricStaggerTransition> createState() => _LyricStaggerTransitionState();
}

class _LyricStaggerTransitionState extends State<LyricStaggerTransition>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  Timer? _delayTimer;
  double _originY = 0;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController.unbounded(vsync: this);
    _scheduleTransition();
  }

  @override
  void didUpdateWidget(covariant LyricStaggerTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.enabled != oldWidget.enabled) {
      _scheduleTransition();
      return;
    }
    if (widget.generation != oldWidget.generation) {
      // 新补偿只要过跳过阈值就接上剩余弹簧，避免 0.2~0.5 的切行把回弹掐掉。
      _scheduleTransition(composeCurrent: widget.shiftY.abs() >= 0.2);
    }
  }

  void _scheduleTransition({bool composeCurrent = false}) {
    if (!widget.enabled || widget.generation <= 0) {
      _delayTimer?.cancel();
      _controller.stop();
      _controller.value = 0;
      return;
    }
    // 如果动画正在进行中且 shiftY 很小，继续当前动画而不是中断
    if (!composeCurrent &&
        widget.shiftY.abs() < 0.2 &&
        _controller.isAnimating) {
      return;
    }
    // 小位移时直接跳到目标，不启动弹簧
    if (!composeCurrent && widget.shiftY.abs() < 0.2) {
      _delayTimer?.cancel();
      _controller.stop();
      _controller.value = 0;
      return;
    }

    final velocity = composeCurrent ? _controller.velocity : 0.0;
    final start = composeCurrent
        ? _controller.value + widget.shiftY
        : widget.shiftY;
    final springRunning =
        composeCurrent && _delayTimer == null && _controller.isAnimating;
    _delayTimer?.cancel();
    _controller.stop();
    _controller.value = start;
    final generation = widget.generation;
    _originY = start;
    if (springRunning || widget.delay <= Duration.zero) {
      _startSpring(generation, velocity: velocity);
      return;
    }
    _delayTimer = Timer(widget.delay, () => _startSpring(generation));
  }

  void _startSpring(int generation, {double velocity = 0}) {
    if (!mounted || !widget.enabled || generation != widget.generation) return;
    final spring = useLegacyLyricTiming
        ? lyricLinePositionSpring
        : lyricSpringForGap(widget.gapSeconds);
    final future = _controller.animateWith(
      SpringSimulation(
        spring,
        _controller.value,
        0,
        velocity,
        tolerance: const Tolerance(distance: 0.05, velocity: 0.1),
      ),
    );
    future.whenComplete(() {
      if (!mounted || generation != widget.generation) return;
      if (!_controller.isAnimating && _controller.value.abs() < 0.05) {
        _controller.value = 0;
      }
    });
  }

  double _snappedOffsetY() {
    final raw = lyricStaggerClampedOffset(_controller.value, _originY);
    if (!_controller.isAnimating && raw.abs() < 0.05) return 0.0;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final scale = dpr <= 0 ? 1.0 : dpr;
    final snapped = (raw * scale).round() / scale;
    return snapped.abs() < 0.01 ? 0.0 : snapped;
  }

  @override
  void dispose() {
    _delayTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _controller,
    builder: (context, child) =>
        Transform.translate(
          offset: Offset(0, _snappedOffsetY()),
          filterQuality: FilterQuality.none,
          child: child,
        ),
    child: widget.child,
  );
}
