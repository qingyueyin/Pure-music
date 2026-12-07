import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:provider/provider.dart';

import 'package:pure_music/native/bass/bass_player.dart';
import 'package:pure_music/core/perf_probe.dart';
import 'package:pure_music/play_service/playback_service.dart';
import 'package:pure_music/core/window_render_gate.dart';

@visibleForTesting
void clearSpectrumFrameForTesting(Float32List values) {
  values.fillRange(0, values.length, 0.0);
}

/// 播放页进度条上方的柱状频谱条。
///
/// 数据来自 [PlaybackService.spectrumDisplayStream]（约 15~120Hz），
/// 组件内部按屏幕帧率做帧间插值；绘制单独放在一个重绘岛里，不牵动页面其它部分。
class SpectrumBar extends StatefulWidget {
  const SpectrumBar({super.key, required this.color, this.height = 16.0});

  /// 柱条基准色（跟随播放页底部控件前景色）。
  final Color color;

  final double height;

  @override
  State<SpectrumBar> createState() => _SpectrumBarState();
}

class _SpectrumBarState extends State<SpectrumBar>
    with SingleTickerProviderStateMixin {
  static const _lerpDurationMs = 110.0;
  static const _maxStepSeconds = 0.1;
  static const _settleEpsilon = 0.004;
  // 插值按 30fps 刷新即可，避免 144Hz 屏上白跑 4 倍绘制
  static const _paintInterval = Duration(milliseconds: 50);

  late final PlaybackService _playback;
  StreamSubscription<Float32List>? _subscription;
  final _repaint = _RepaintTick();
  final _frame = _SpectrumFrame();
  Ticker? _ticker;
  Duration _lastTick = Duration.zero;
  Duration? _lastPaint;

  Float32List _from = Float32List(0);
  Float32List _to = Float32List(0);
  double _t = 1.0;
  bool _reduceMotion = false;
  bool _windowFramesEnabled = true;
  bool _backgroundIdle = false;
  bool _tickerModeEnabled = true;

  @override
  void initState() {
    super.initState();
    _playback = context.read<PlaybackService>();
    _windowFramesEnabled = WindowRenderGate.instance.framesEnabled.value;
    _backgroundIdle = WindowRenderGate.instance.backgroundIdle.value;
    WindowRenderGate.instance.framesEnabled.addListener(_onWindowFramesChanged);
    WindowRenderGate.instance.backgroundIdle.addListener(
      _onBackgroundIdleChanged,
    );
    _syncSpectrumSubscription();
    _playback.playerStateNotifier.addListener(_onPlayerStateChanged);
  }

  void _onBackgroundIdleChanged() {
    if (!mounted) return;
    _backgroundIdle = WindowRenderGate.instance.backgroundIdle.value;
    _syncSpectrumSubscription();
    if (_backgroundIdle) {
      _ticker?.stop();
      _lastTick = Duration.zero;
      _lastPaint = null;
      _clearFrameToBaseline();
    }
  }

  void _onWindowFramesChanged() {
    if (!mounted) return;
    _windowFramesEnabled = WindowRenderGate.instance.framesEnabled.value;
    if (!_windowFramesEnabled) {
      _subscription?.cancel();
      _subscription = null;
      _ticker?.stop();
      _lastTick = Duration.zero;
      _lastPaint = null;
      _clearFrameToBaseline();
      return;
    }
    _syncSpectrumSubscription();
  }

  void _syncSpectrumSubscription() {
    final shouldListen =
        _windowFramesEnabled &&
        !_backgroundIdle &&
        !_reduceMotion &&
        _tickerModeEnabled &&
        PerfLayers.spectrum;
    if (shouldListen) {
      _subscription ??= _playback.spectrumDisplayStream.listen(_onData);
      return;
    }
    _subscription?.cancel();
    _subscription = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final tickerModeEnabled = TickerMode.valuesOf(context).enabled;
    if (tickerModeEnabled != _tickerModeEnabled) {
      _tickerModeEnabled = tickerModeEnabled;
      if (!tickerModeEnabled) {
        _ticker?.stop();
        _lastTick = Duration.zero;
        _lastPaint = null;
        _clearFrameToBaseline();
      }
      _syncSpectrumSubscription();
    }
    final reduce = MediaQuery.disableAnimationsOf(context);
    if (reduce != _reduceMotion) {
      _reduceMotion = reduce;
      if (reduce) {
        _ticker?.stop();
        _lastTick = Duration.zero;
        _lastPaint = null;
        _clearFrameToBaseline();
      }
      _syncSpectrumSubscription();
    }
  }

  @override
  void dispose() {
    WindowRenderGate.instance.framesEnabled.removeListener(
      _onWindowFramesChanged,
    );
    WindowRenderGate.instance.backgroundIdle.removeListener(
      _onBackgroundIdleChanged,
    );
    _playback.playerStateNotifier.removeListener(_onPlayerStateChanged);
    _subscription?.cancel();
    _ticker?.dispose();
    _repaint.dispose();
    super.dispose();
  }

  void _onData(Float32List data) {
    if (!mounted || !_windowFramesEnabled || !_tickerModeEnabled) return;
    if (data.isEmpty) return;
    if (_frame.values.length != data.length) {
      _frame.values = Float32List(data.length);
      _from = Float32List(data.length);
      _to = Float32List(data.length);
      _frame.values.setAll(0, data);
      _repaint.bump();
      return;
    }
    if (_reduceMotion) {
      _frame.values.setAll(0, data);
      _repaint.bump();
      return;
    }
    _from.setAll(0, _frame.values);
    _to.setAll(0, data);
    _t = 0.0;
    _ensureTicker();
  }

  void _onPlayerStateChanged() {
    if (!mounted) return;
    if (_playback.playerStateNotifier.value == PlayerState.playing) return;
    // 暂停/停止后把柱条收回到基线
    var alreadyIdle = true;
    for (var i = 0; i < _frame.values.length; i++) {
      if (_frame.values[i] > _settleEpsilon) {
        alreadyIdle = false;
        break;
      }
    }
    if (alreadyIdle) return;
    if (_reduceMotion) {
      _clearFrameToBaseline();
      return;
    }
    _from.setAll(0, _frame.values);
    _to.fillRange(0, _to.length, 0.0);
    _t = 0.0;
    _ensureTicker();
  }

  void _clearFrameToBaseline() {
    if (_frame.values.isEmpty) return;
    clearSpectrumFrameForTesting(_frame.values);
    if (_from.length == _frame.values.length) {
      clearSpectrumFrameForTesting(_from);
    }
    if (_to.length == _frame.values.length) {
      clearSpectrumFrameForTesting(_to);
    }
    _t = 1.0;
    _repaint.bump();
  }

  void _ensureTicker() {
    if (!_tickerModeEnabled) return;
    final ticker = _ticker ??= createTicker(_onTick);
    if (!ticker.isActive) {
      _lastTick = Duration.zero;
      _lastPaint = null;
      ticker.start();
    }
  }

  void _onTick(Duration elapsed) {
    final lastPaint = _lastPaint;
    if (lastPaint != null && elapsed - lastPaint < _paintInterval) return;
    _lastPaint = elapsed;
    var dtSeconds = _lastTick == Duration.zero
        ? 0.016
        : (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;
    if (dtSeconds > _maxStepSeconds) dtSeconds = _maxStepSeconds;
    _t = (_t + dtSeconds * 1000.0 / _lerpDurationMs).clamp(0.0, 1.0).toDouble();

    for (var i = 0; i < _frame.values.length; i++) {
      _frame.values[i] = _from[i] + (_to[i] - _from[i]) * _t;
    }
    _repaint.bump();

    if (_t >= 1.0) {
      var settled = true;
      for (var i = 0; i < _frame.values.length; i++) {
        if ((_frame.values[i] - _to[i]).abs() > _settleEpsilon) {
          settled = false;
          break;
        }
      }
      if (settled) {
        _frame.values.setAll(0, _to);
        _repaint.bump();
        _ticker?.stop();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    PerfProbe.countBuild('SpectrumBar');
    if (!PerfLayers.spectrum) return const SizedBox.shrink();
    final content = SizedBox(
      height: widget.height,
      width: double.infinity,
      child: CustomPaint(
        painter: _SpectrumBarsPainter(
          frame: _frame,
          color: widget.color,
          repaint: _repaint,
        ),
      ),
    );
    // 不再单独成层：同帧脏层越多，引擎每帧的临时分配越多（见 MEM_LOOP）
    return content;
  }
}

/// 每帧一次的重绘通知（内容本身无意义）。
class _RepaintTick extends ChangeNotifier {
  void bump() => notifyListeners();
}

/// 画笔一直拿着这个对象，里面的数组可以换，不会画到旧的空数据上。
class _SpectrumFrame {
  Float32List values = Float32List(0);
}

class _SpectrumBarsPainter extends CustomPainter {
  _SpectrumBarsPainter({
    required this.frame,
    required this.color,
    required Listenable repaint,
  }) : super(repaint: repaint);

  final _SpectrumFrame frame;
  final Color color;

  static const _maxBarWidth = 8.0;
  static const _widthRatio = 0.58;
  static const _minBar = 3.5;
  static const _barCount = 64;
  static const _alphaLevels = 12;
  static const _visualGain = 1.25;
  static const _visualCurve = 0.9;
  static final List<double> _curveTable = List<double>.generate(
    1001,
    (i) => math.pow(i / 1000, _visualCurve).toDouble(),
  );
  static const _minAlpha = 0.3;
  static const _maxAlpha = 0.68;

  final Paint _barPaint = Paint()..isAntiAlias = true;
  // 每帧 64 根柱的高度和透明度档位；预分配，绘制中不再建对象。
  final Float32List _barHeights = Float32List(_barCount);
  final Uint8List _barLevels = Uint8List(_barCount);
  // 12 档透明度颜色只在建 painter 时算一次，每帧只换 Paint.color。
  late final List<Color> _levelColors = List<Color>.generate(_alphaLevels, (
    level,
  ) {
    final t = level / (_alphaLevels - 1);
    return color.withValues(
      alpha: _minAlpha + (_maxAlpha - _minAlpha) * t,
    );
  }, growable: false);

  @override
  void paint(Canvas canvas, Size size) {
    final values = frame.values;
    if (values.isEmpty || size.width <= 0 || size.height <= 0) return;
    final sourceCount = values.length;
    final count = math.min(sourceCount, _barCount);
    final slot = size.width / count;
    final stretched = slot * _widthRatio;
    final barWidth = stretched > _maxBarWidth ? _maxBarWidth : stretched;
    if (barWidth <= 0.4) return;
    final maxHeight = size.height;
    if (maxHeight <= _minBar) return;
    final radius = Radius.circular(barWidth > 4.0 ? 2.0 : barWidth / 2);
    final inset = (slot - barWidth) / 2;
    // rawValue^0.9 查表：0.001 精度内曲线无肉眼差，30fps 下省每柱一次 pow
    for (var i = 0; i < count; i++) {
      final sourceIndex = count == sourceCount
          ? i
          : (i * sourceCount ~/ count).clamp(0, sourceCount - 1);
      final raw = values[sourceIndex];
      final rawValue = raw <= 0.0
          ? 0.0
          : raw >= 1.0
          ? 1.0
          : raw;
      var value = _curveTable[(rawValue * 1000).round()] * _visualGain;
      if (value > 1.0) value = 1.0;
      _barHeights[i] = _minBar + (maxHeight - _minBar) * value;
      _barLevels[i] = (value * (_alphaLevels - 1)).round();
    }
    // 直接 drawRRect，不用 Path：每帧 12 个 SkPath 是原生分配，回收依赖
    // GC finalizer，滞后时表现为 private 持续上涨（实测 +13.4MB/min）。
    for (var level = 0; level < _alphaLevels; level++) {
      _barPaint.color = _levelColors[level];
      for (var i = 0; i < count; i++) {
        if (_barLevels[i] != level) continue;
        final barHeight = _barHeights[i];
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(
              i * slot + inset,
              size.height - barHeight,
              barWidth,
              barHeight,
            ),
            radius,
          ),
          _barPaint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SpectrumBarsPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.frame.values.length != frame.values.length;
}
