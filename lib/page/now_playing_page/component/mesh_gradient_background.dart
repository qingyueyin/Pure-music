import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable, listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:pure_music/page/now_playing_page/component/audio_reactive_flow.dart';
import 'package:pure_music/page/now_playing_page/component/now_playing_background_inputs.dart';

const _kDarkMeshScrim = Color(0x38171717);
const _kLightMeshScrim = Color(0x2AF0F0F0);
const _kMeshRenderExtent = 360.0;
const _kMeshColorCount = 4;
const _kShaderColorCount = 4;
const _kMeshClockPeriodMilliseconds = 1 << 26;

double _meshClockSeconds() {
  final milliseconds = DateTime.now().millisecondsSinceEpoch;
  return (milliseconds % _kMeshClockPeriodMilliseconds) / 1000.0;
}

double _followAudio(
  double current,
  double target,
  double deltaSeconds,
  double attack,
  double release,
) {
  if (!deltaSeconds.isFinite || deltaSeconds <= 0) return current;
  final tau = target > current ? attack : release;
  return current + (target - current) * (1 - exp(-deltaSeconds / tau));
}

typedef _OklabColor = ({double l, double a, double b});

double _srgbToLinear(double value) {
  return value <= 0.04045
      ? value / 12.92
      : pow((value + 0.055) / 1.055, 2.4).toDouble();
}

double _cbrt(double value) {
  return value < 0
      ? -pow(-value, 1.0 / 3.0).toDouble()
      : pow(value, 1.0 / 3.0).toDouble();
}

_OklabColor _toOklab(Color color) {
  final r = _srgbToLinear(color.r);
  final g = _srgbToLinear(color.g);
  final b = _srgbToLinear(color.b);
  final l = _cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  final m = _cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  final s = _cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  return (
    l: 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
    a: 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
    b: 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
  );
}

double _linearToSrgb(double value) {
  final clamped = value.clamp(0.0, 1.0);
  return clamped <= 0.0031308
      ? 12.92 * clamped
      : 1.055 * pow(clamped, 1.0 / 2.4).toDouble() - 0.055;
}

Color _fromOklab(_OklabColor lab) {
  final l_ = lab.l + 0.3963377774 * lab.a + 0.2158037573 * lab.b;
  final m_ = lab.l - 0.1055613458 * lab.a - 0.0638541728 * lab.b;
  final s_ = lab.l - 0.0894841775 * lab.a - 1.2914855480 * lab.b;
  final l = l_ * l_ * l_;
  final m = m_ * m_ * m_;
  final s = s_ * s_ * s_;
  return Color.from(
    alpha: 1.0,
    red: _linearToSrgb(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
    green: _linearToSrgb(
      -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
    ),
    blue: _linearToSrgb(
      -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
    ),
  );
}

Size _meshRenderSize(Size viewport) {
  if (viewport.isEmpty) return Size.zero;
  if (viewport.width >= viewport.height) {
    return Size(_kMeshRenderExtent, _kMeshRenderExtent / viewport.aspectRatio);
  }
  return Size(_kMeshRenderExtent * viewport.aspectRatio, _kMeshRenderExtent);
}

class _MeshAnimationController {
  final ValueNotifier<bool> isAnimating = ValueNotifier(false);

  void start() {
    if (!isAnimating.value) isAnimating.value = true;
  }

  void stop() {
    if (isAnimating.value) isAnimating.value = false;
  }

  void dispose() => isAnimating.dispose();
}

bool _isMeshChromatic(Color color) {
  final hsl = HSLColor.fromColor(color);
  if (hsl.saturation <= 0.18) return false;
  final hsv = HSVColor.fromColor(color);
  return hsv.saturation * hsv.value >= 0.06;
}

List<Color> _adjustMeshColors(List<Color> colors, Brightness brightness) {
  if (colors.isEmpty) return colors;
  final isDark = brightness == Brightness.dark;
  // 纯黑/灰封面才收成灰阶。暗的紫、橙要保住色相，不能整块洗灰。
  if (isDark &&
      colors.every(
        (color) =>
            !_isMeshChromatic(color) && color.computeLuminance() <= 0.008,
      )) {
    const levels = <double>[0.10, 0.19, 0.14, 0.07];
    return List<Color>.generate(
      levels.length,
      (index) => Color.from(
        alpha: 1.0,
        red: levels[index],
        green: levels[index],
        blue: levels[index],
      ),
      growable: false,
    );
  }
  final stats = _meshLuminanceStats(colors);
  final darkLuminanceLimit = stats.hasBrightPalette
      ? const <double>[0.26, 0.34, 0.30, 0.32]
      : const <double>[0.13, 0.22, 0.17, 0.20];
  final darkLuminanceFloor = stats.hasBrightPalette
      ? const <double>[0.10, 0.16, 0.12, 0.14]
      : const <double>[0.06, 0.10, 0.08, 0.09];
  final mapped = [
    for (final entry in colors.indexed)
      _mapMeshColor(
        entry,
        isDark: isDark,
        stats: stats,
        darkLimit: darkLuminanceLimit,
        darkFloor: darkLuminanceFloor,
      ),
  ].toList(growable: false);
  return _separateMeshColors(
    mapped,
    isDark: isDark,
    darkLimit: darkLuminanceLimit,
    darkFloor: darkLuminanceFloor,
  );
}

({double average, double min, double max, bool hasBrightPalette})
_meshLuminanceStats(List<Color> colors) {
  final luminances = colors.map((color) => color.computeLuminance()).toList();
  final average =
      luminances.reduce((left, right) => left + right) / luminances.length;
  final minL = luminances.reduce((left, right) => left < right ? left : right);
  final maxL = luminances.reduce((left, right) => left > right ? left : right);
  final hasNeutralAnchor = colors.any(
    (color) => HSLColor.fromColor(color).saturation <= 0.18,
  );
  return (
    average: average,
    min: minL,
    max: maxL,
    hasBrightPalette:
        average >= 0.34 &&
        minL >= 0.16 &&
        maxL - minL <= 0.24 &&
        hasNeutralAnchor,
  );
}

Color _mapMeshColor(
  (int, Color) entry, {
  required bool isDark,
  required ({double average, double min, double max, bool hasBrightPalette})
  stats,
  required List<double> darkLimit,
  required List<double> darkFloor,
}) {
  final (index, color) = entry;
  final hsl = HSLColor.fromColor(color);
  final saturation = stats.hasBrightPalette && hsl.saturation > 0.08
      ? (hsl.saturation * 1.18 + 0.04).clamp(0.0, 0.68)
      : hsl.saturation.clamp(0.0, 0.78);
  final adjusted = hsl.withSaturation(saturation).toColor();
  if (!isDark) {
    return HSLColor.fromColor(
      adjusted,
    ).withLightness((hsl.lightness * 0.82 + 0.12).clamp(0.34, 0.82)).toColor();
  }
  final capped = _capMeshLuminance(adjusted, darkLimit[index]);
  if (_isMeshChromatic(capped) &&
      capped.computeLuminance() < darkFloor[index]) {
    return _liftMeshLuminance(capped, darkFloor[index]);
  }
  return capped;
}

/// 四色太接近时按槽位拉开明度和色相，避免整屏只剩一个颜色的观感。
/// 第 0 个是封面主色（shader 权重 1.6 倍），保持原样，其余三个向外扩散。
List<Color> _separateMeshColors(
  List<Color> colors, {
  required bool isDark,
  required List<double> darkLimit,
  required List<double> darkFloor,
}) {
  if (colors.length != _kMeshColorCount) return colors;
  final labs = [for (final color in colors) _toOklab(color)];
  var spread = 0.0;
  for (var i = 0; i < labs.length; i++) {
    for (var j = i + 1; j < labs.length; j++) {
      final dl = labs[i].l - labs[j].l;
      final da = labs[i].a - labs[j].a;
      final db = labs[i].b - labs[j].b;
      spread = max(spread, sqrt(dl * dl + da * da + db * db));
    }
  }
  const targetSpread = 0.11;
  if (spread >= targetSpread) return colors;
  final strength = 1.0 - spread / targetSpread;
  const lightness = <double>[0.0, 0.14, -0.075, 0.075];
  const hueTwist = <double>[0.0, 10.0, -8.0, 14.0];
  const chromaBoost = <double>[1.0, 1.4, 1.15, 1.3];
  final adjusted = <Color>[];
  for (var index = 0; index < _kMeshColorCount; index++) {
    final lab = labs[index];
    final chroma = sqrt(lab.a * lab.a + lab.b * lab.b);
    final angle =
        (chroma < 0.012 ? 0.0 : hueTwist[index] * strength) * pi / 180.0;
    final cosine = cos(angle);
    final sine = sin(angle);
    final scale = 1.0 + (chromaBoost[index] - 1.0) * strength;
    final a = (lab.a * cosine - lab.b * sine) * scale;
    final b = (lab.a * sine + lab.b * cosine) * scale;
    final l = (lab.l + lightness[index] * strength).clamp(
      0.0,
      isDark ? 1.0 : 0.93,
    );
    final color = _fromOklab((l: l, a: a, b: b));
    if (!isDark) {
      adjusted.add(color);
      continue;
    }
    final capped = _capMeshLuminance(color, darkLimit[index]);
    adjusted.add(
      _isMeshChromatic(capped) && capped.computeLuminance() < darkFloor[index]
          ? _liftMeshLuminance(capped, darkFloor[index])
          : capped,
    );
  }
  return adjusted;
}

Color _capMeshLuminance(Color color, double limit) {
  if (color.computeLuminance() <= limit) return color;
  var lower = 0.0;
  var upper = 1.0;
  for (var attempt = 0; attempt < 9; attempt++) {
    final scale = (lower + upper) * 0.5;
    final candidate = color.withValues(
      red: color.r * scale,
      green: color.g * scale,
      blue: color.b * scale,
    );
    if (candidate.computeLuminance() > limit) {
      upper = scale;
    } else {
      lower = scale;
    }
  }
  return color.withValues(
    red: color.r * lower,
    green: color.g * lower,
    blue: color.b * lower,
  );
}

Color _liftMeshLuminance(Color color, double floor) {
  if (color.computeLuminance() >= floor) return color;
  final hsl = HSLColor.fromColor(color);
  var lower = hsl.lightness;
  var upper = 1.0;
  if (hsl.withLightness(upper).toColor().computeLuminance() < floor) {
    return hsl.withLightness(upper).toColor();
  }
  for (var attempt = 0; attempt < 9; attempt++) {
    final mid = (lower + upper) * 0.5;
    final candidate = hsl.withLightness(mid).toColor();
    if (candidate.computeLuminance() < floor) {
      lower = mid;
    } else {
      upper = mid;
    }
  }
  return hsl.withLightness(upper).toColor();
}

// 传 OkLab，shader 内混色后转回 sRGB。
List<_OklabColor> _meshShaderColors(List<Color> colors) {
  if (colors.length != _kShaderColorCount) return const <_OklabColor>[];
  return [for (final color in colors) _toOklab(color)];
}

/// 播放页下半区前景色安全档位：和背景主色（调色板第一颗，按主题明暗调整后）
/// 对比不足时，从原色向黑白逐步混合到能读；调色板为空原样返回。
Color resolvePlayerSafeForeground({
  required Color foreground,
  required List<Color> palette,
  required Brightness brightness,
}) {
  if (palette.isEmpty) return foreground;
  const target = 4.5;
  final adjusted = _adjustMeshColors([palette.first], brightness).first;
  final scrim = brightness == Brightness.dark
      ? _kDarkMeshScrim
      : _kLightMeshScrim;
  final backdrop = Color.alphaBlend(scrim, adjusted);
  if (_contrastRatio(foreground, backdrop) >= target) return foreground;
  var best = foreground;
  var bestRatio = _contrastRatio(foreground, backdrop);
  for (var step = 1; step <= 32; step++) {
    final mix = step / 32;
    final darker = Color.lerp(foreground, Colors.black, mix)!;
    final lighter = Color.lerp(foreground, Colors.white, mix)!;
    final darkerRatio = _contrastRatio(darker, backdrop);
    final lighterRatio = _contrastRatio(lighter, backdrop);
    final candidate = darkerRatio >= lighterRatio ? darker : lighter;
    final candidateRatio = darkerRatio >= lighterRatio
        ? darkerRatio
        : lighterRatio;
    if (candidateRatio > bestRatio) {
      best = candidate;
      bestRatio = candidateRatio;
    }
    if (darkerRatio >= target || lighterRatio >= target) {
      return candidate;
    }
  }
  return best;
}

double _contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final lighter = la > lb ? la : lb;
  final darker = la > lb ? lb : la;
  return (lighter + 0.05) / (darker + 0.05);
}

class MeshGradientBackground extends StatelessWidget {
  final NowPlayingBackgroundInputs inputs;
  final Color fallbackColor;

  const MeshGradientBackground({
    super.key,
    required this.inputs,
    required this.fallbackColor,
  });

  static const shaderAssetPath = 'assets/shaders/soft_mesh_gradient.frag';

  // 程序常驻复用；着色器实例归挂载它的 State 所有，最小化卸掉背景时随 State 释放。
  static ui.FragmentProgram? _cachedProgram;

  static Future<ui.FragmentProgram?> _fragmentProgram() async {
    final cached = _cachedProgram;
    if (cached != null) return cached;
    try {
      return _cachedProgram = await ui.FragmentProgram.fromAsset(
        shaderAssetPath,
      );
    } catch (_) {
      // 加载失败先退回纯色，下次挂载再试。
      return null;
    }
  }

  static Future<void> precache() async {
    await _fragmentProgram();
    await _warmUpShaderPipeline();
  }

  /// 着色器管线要等第一次真正绘制才编译，1920 宽窗口下那一帧 raster 会到 200ms 以上。
  /// 启动时先画一次 16x16 的离屏场景：Picture.toImage 走 CPU 光栅，编译不到 GPU 管线，
  /// 必须经 Scene.toImage 才会落到真实光栅线程。
  static Future<void> _warmUpShaderPipeline() async {
    try {
      final program = await _fragmentProgram();
      if (program == null) return;
      for (final scrim in const [_kDarkMeshScrim, _kLightMeshScrim]) {
        final shader = program.fragmentShader();
        shader
          ..setFloat(0, 1.0)
          ..setFloat(1, 1.0)
          ..setFloat(2, 0.0)
          ..setFloat(3, 0.0);
        for (var i = 0; i < _kShaderColorCount * 3; i++) {
          shader.setFloat(4 + i, 0.5);
        }
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder).drawRect(
          const ui.Rect.fromLTWH(0.0, 0.0, 16.0, 16.0),
          ui.Paint()
            ..shader = shader
            ..colorFilter = ui.ColorFilter.mode(scrim, ui.BlendMode.srcOver),
        );
        final picture = recorder.endRecording();
        final builder = ui.SceneBuilder()..addPicture(ui.Offset.zero, picture);
        final scene = builder.build();
        final image = await scene.toImage(16, 16);
        image.dispose();
        scene.dispose();
        picture.dispose();
        shader.dispose();
      }
    } catch (_) {
      // 预热失败不影响正常绘制，首次进入时再编译
    }
  }

  @override
  Widget build(BuildContext context) {
    return MeshGradientBackgroundInternal(
      inputs: inputs,
      fallbackColor: fallbackColor,
    );
  }
}

class MeshGradientBackgroundInternal extends StatefulWidget {
  final NowPlayingBackgroundInputs inputs;
  final Color fallbackColor;
  final void Function(String)? onError;

  const MeshGradientBackgroundInternal({
    super.key,
    required this.inputs,
    required this.fallbackColor,
    this.onError,
  });

  @override
  State<MeshGradientBackgroundInternal> createState() =>
      _MeshGradientBackgroundInternalState();
}

class _MeshGradientBackgroundInternalState
    extends State<MeshGradientBackgroundInternal>
    with TickerProviderStateMixin {
  List<Color> _paletteColors = [];

  double _transitionValue = 0.0;
  final ValueNotifier<double> _transitionValueNotifier = ValueNotifier(0.0);
  Ticker? _transitionTicker;
  List<Color> _prevPaletteColors = [];
  List<Color> _targetPaletteColors = [];
  bool _isTransitioning = false;
  bool _isFallbackPalette = false;
  bool _disposed = false;

  static const Duration _paletteTransitionDuration = Duration(
    milliseconds: 360,
  );
  static const Duration _kRotationTransitionDuration = Duration(
    milliseconds: 4000,
  );

  final _MeshAnimationController _meshController = _MeshAnimationController();

  int? _lastCoverHash;
  int? _lastPaletteSignature;

  List<Color> _paletteColorPool = const [];
  Timer? _rotationTimer;
  final Random _rotationRandom = Random();

  static const Duration _minRotationInterval = Duration(seconds: 60);
  static const Duration _maxRotationInterval = Duration(seconds: 90);

  final AudioReactiveFlowEngine _audioEngine = AudioReactiveFlowEngine(
    pulseAttackSeconds: .15,
    pulseReleaseTauSeconds: .50,
  );
  StreamSubscription<Float32List>? _spectrumSubscription;
  Stream<Float32List>? _subscribedStream;
  final Stopwatch _spectrumClock = Stopwatch();
  Duration? _lastSpectrumElapsed;
  DateTime? _spectrumPausedAt;
  bool _awaitingPlaybackSpectrum = false;
  final ValueNotifier<double> _audioBeat = ValueNotifier(0);
  final ValueNotifier<double> _audioTimeScale = ValueNotifier(1);

  @override
  void initState() {
    super.initState();
    _syncPaletteFromInputs(animate: false);
    _updateColorPool(widget.inputs.preExtractedColors);
    _bindPlayerStateListenable();
    _syncMeshController();
  }

  void _completePaletteTransition() {
    if (_disposed || !mounted) return;
    setState(() {
      _transitionValue = 1.0;
      _transitionValueNotifier.value = 1.0;
      _paletteColors = List.from(_targetPaletteColors);
      _prevPaletteColors = [];
      _targetPaletteColors = [];
      _isTransitioning = false;
      _isFallbackPalette = false;
    });
    _syncMeshController();
  }

  @override
  void didUpdateWidget(covariant MeshGradientBackgroundInternal oldWidget) {
    super.didUpdateWidget(oldWidget);
    final newBytes = widget.inputs.albumCoverBytes;
    if (!identical(newBytes, oldWidget.inputs.albumCoverBytes)) {
      _coverBytesChanged(newBytes);
      _updateColorPool(widget.inputs.preExtractedColors);
    } else if (!identical(
      widget.inputs.preExtractedColors,
      oldWidget.inputs.preExtractedColors,
    )) {
      if (!_syncPaletteFromInputs(animate: true)) {
        _showFallbackPalette();
      }
      _updateColorPool(widget.inputs.preExtractedColors);
    }

    final wasVisible = oldWidget.inputs.isVisible;
    final isVisible = widget.inputs.isVisible;

    if (wasVisible && !isVisible && _isTransitioning) {
      _transitionTicker?.dispose();
      _transitionTicker = null;
      _transitionValue = 1;
      _transitionValueNotifier.value = 1;
      _paletteColors = List<Color>.from(_targetPaletteColors);
      _prevPaletteColors = [];
      _targetPaletteColors = [];
      _isTransitioning = false;
    } else if (!wasVisible && isVisible) {
      _syncPaletteFromInputs(animate: false);
    }

    if (!identical(
      widget.inputs.playerStateListenable,
      oldWidget.inputs.playerStateListenable,
    )) {
      oldWidget.inputs.playerStateListenable?.removeListener(
        _onPlayerStateListenable,
      );
      _bindPlayerStateListenable();
    }

    if (oldWidget.inputs.trackId != widget.inputs.trackId) {
      _audioEngine.resetForTrackChange();
      _lastSpectrumElapsed = null;
    }

    if (oldWidget.inputs.enableAnimation != widget.inputs.enableAnimation ||
        oldWidget.inputs.isVisible != widget.inputs.isVisible ||
        oldWidget.inputs.isPlaybackActive != widget.inputs.isPlaybackActive ||
        oldWidget.inputs.audioReactiveFlow != widget.inputs.audioReactiveFlow ||
        !identical(
          widget.inputs.spectrumStream,
          oldWidget.inputs.spectrumStream,
        ) ||
        !identical(
          widget.inputs.albumCoverBytes,
          oldWidget.inputs.albumCoverBytes,
        ) ||
        !identical(
          widget.inputs.preExtractedColors,
          oldWidget.inputs.preExtractedColors,
        )) {
      _syncMeshController();
    }
  }

  void _coverBytesChanged(Uint8List? newBytes) {
    if (newBytes == null || newBytes.isEmpty) {
      _lastCoverHash = null;
      if (!_syncPaletteFromInputs(animate: true)) {
        _showFallbackPalette();
      }
      return;
    }
    final newHash = _computeHash(newBytes);
    if (_lastCoverHash == newHash) return;
    _lastCoverHash = newHash;

    if (!_syncPaletteFromInputs(animate: true)) {
      _showFallbackPalette();
    }
  }

  void _showFallbackPalette() {
    _lastPaletteSignature = null;
    _setPaletteColors(
      List.filled(_kMeshColorCount, widget.fallbackColor),
      isFallback: true,
    );
  }

  bool _syncPaletteFromInputs({required bool animate}) {
    if (!widget.inputs.isVisible || _disposed) return false;
    final colors = widget.inputs.preExtractedColors;
    if (colors == null || colors.isEmpty) return false;

    final target = _padPalette(colors);
    final signature = _paletteSignature(target);
    if (_lastPaletteSignature == signature) return true;
    _lastPaletteSignature = signature;

    if (animate && !_isFallbackPalette && _paletteColors.isNotEmpty) {
      _applyPaletteColors(target);
    } else {
      _setPaletteColors(target);
    }
    return true;
  }

  void _setPaletteColors(List<Color> colors, {bool isFallback = false}) {
    final target = _padPalette(colors);
    _transitionTicker?.dispose();
    _transitionTicker = null;
    _transitionValue = 0.0;
    _transitionValueNotifier.value = 0.0;
    _paletteColors = target;
    _isFallbackPalette = isFallback;
    _prevPaletteColors = [];
    _targetPaletteColors = [];
    _isTransitioning = false;
  }

  void _applyPaletteColors(List<Color> colors, {Duration? duration}) {
    final target = _padPalette(colors);
    final displayedColors = _currentDisplayedPalette();
    final transitionDuration = duration ?? _paletteTransitionDuration;
    _isFallbackPalette = false;
    _lastPaletteSignature = _paletteSignature(target);
    _transitionTicker?.dispose();
    _transitionTicker = null;
    _transitionValue = 0.0;
    _transitionValueNotifier.value = 0.0;

    setState(() {
      _prevPaletteColors = displayedColors.isEmpty
          ? List.filled(_kMeshColorCount, widget.fallbackColor)
          : _padPalette(displayedColors);
      _targetPaletteColors = target;
      _isTransitioning = true;
    });
    _syncMeshController();

    _transitionTicker = createTicker((elapsed) {
      if (_disposed || !mounted) {
        _transitionTicker?.dispose();
        _transitionTicker = null;
        return;
      }
      final value = (elapsed.inMicroseconds / transitionDuration.inMicroseconds)
          .clamp(0.0, 1.0);
      if (value >= 1.0) {
        _transitionTicker?.dispose();
        _transitionTicker = null;
        _completePaletteTransition();
        return;
      }
      _transitionValue = value;
      _transitionValueNotifier.value = value;
    });
    _transitionTicker?.start();
  }

  int _computeHash(Uint8List bytes) {
    var hash = bytes.length;
    final step = (bytes.length / 512).ceil();
    for (var i = 0; i < bytes.length; i += step) {
      hash = 0x1fffffff & (hash * 31 + bytes[i]);
    }
    return hash;
  }

  List<Color> _padPalette(List<Color> colors) {
    if (colors.isEmpty) {
      final fallback = widget.fallbackColor;
      return List.filled(_kMeshColorCount, fallback);
    }
    final padded = colors.take(_kMeshColorCount).toList();
    while (padded.length < _kMeshColorCount) {
      padded.add(colors[padded.length % colors.length]);
    }
    if (colors.length <= _kMeshColorCount) return padded;
    // 8 色盘只取前 4 时，别把日落这种高彩点丢掉。
    var accent = colors.first;
    var accentScore = -1.0;
    for (final color in colors) {
      if (!_isMeshChromatic(color)) continue;
      final hsv = HSVColor.fromColor(color);
      final score = hsv.saturation * hsv.value;
      if (score > accentScore) {
        accent = color;
        accentScore = score;
      }
    }
    if (accentScore < 0) return padded;
    if (padded.any((color) => color.toARGB32() == accent.toARGB32())) {
      return padded;
    }
    padded[_kMeshColorCount - 1] = accent;
    return padded;
  }

  int _paletteSignature(List<Color> colors) {
    var hash = 0x1fffffff & colors.length;
    for (final color in colors) {
      hash = 0x1fffffff & (hash * 31 + color.toARGB32());
    }
    return hash;
  }

  static double _smoothstep(double t) {
    return t * t * (3.0 - 2.0 * t);
  }

  List<Color> _interpolateColors(double t) {
    if (_prevPaletteColors.isEmpty || _targetPaletteColors.isEmpty) {
      return _paletteColors.isEmpty
          ? List.filled(_kMeshColorCount, widget.fallbackColor)
          : _paletteColors;
    }
    final count = _prevPaletteColors.length.clamp(
      0,
      _targetPaletteColors.length,
    );
    if (count <= 0) {
      return _targetPaletteColors;
    }
    final smoothedT = _smoothstep(t);
    return List.generate(count, (i) {
      final prev = _prevPaletteColors[i];
      final target = _targetPaletteColors[i];
      return Color.lerp(prev, target, smoothedT)!;
    });
  }

  List<Color> _currentDisplayedPalette() {
    if (_isTransitioning &&
        _prevPaletteColors.isNotEmpty &&
        _targetPaletteColors.isNotEmpty) {
      return _interpolateColors(_transitionValue);
    }
    if (_paletteColors.isNotEmpty) return _paletteColors;
    return const [];
  }

  void _bindPlayerStateListenable() {
    widget.inputs.playerStateListenable?.addListener(_onPlayerStateListenable);
  }

  void _onPlayerStateListenable() {
    if (_disposed || !mounted) return;
    _syncMeshController();
  }

  void _syncAudioSubscription() {
    final stream = widget.inputs.spectrumStream;
    final shouldListen =
        stream != null &&
        widget.inputs.audioReactiveFlow &&
        widget.inputs.enableAnimation &&
        widget.inputs.isVisible &&
        widget.inputs.isPlaybackActive;
    if (shouldListen) {
      if (identical(_subscribedStream, stream) &&
          _spectrumSubscription != null) {
        return;
      }
      // 流对象换了（例如播放服务重建）要重新订阅，并从旧基线重置。
      _spectrumSubscription?.cancel();
      _spectrumSubscription = null;
      final pausedAt = _spectrumPausedAt;
      if (_subscribedStream != null ||
          pausedAt == null ||
          DateTime.now().difference(pausedAt) > const Duration(seconds: 10)) {
        _audioEngine.reset();
      } else {
        _audioEngine.resumeFromPause();
      }
      _subscribedStream = stream;
      _awaitingPlaybackSpectrum = true;
      _lastSpectrumElapsed = null;
      _spectrumClock
        ..reset()
        ..start();
      _spectrumSubscription = stream.listen(_handleSpectrum);
      return;
    }
    if (_spectrumSubscription != null) {
      _spectrumPausedAt = DateTime.now();
    }
    _subscribedStream = null;
    _spectrumSubscription?.cancel();
    _spectrumSubscription = null;
    // 暂停/离开时保留当前值，恢复后从这里接续；只有关掉音频响应才回中性。
    if (!widget.inputs.audioReactiveFlow) {
      _audioBeat.value = 0;
      _audioTimeScale.value = 1;
    }
  }

  void _handleSpectrum(Float32List bands) {
    if (_disposed || !mounted || !widget.inputs.audioReactiveFlow) return;
    final response = AudioReactiveFlowResponse.fromBands(bands);
    if (_awaitingPlaybackSpectrum) {
      if (response.isNearlySilent) return;
      _awaitingPlaybackSpectrum = false;
    }
    final elapsed = _spectrumClock.elapsed;
    final previous = _lastSpectrumElapsed;
    _lastSpectrumElapsed = elapsed;
    final dtSeconds = previous == null
        ? null
        : (elapsed - previous).inMicroseconds / Duration.microsecondsPerSecond;
    _audioEngine.update(response, dtSeconds: dtSeconds);
    final raw =
        _audioEngine.levelLow * .65 +
        _audioEngine.levelMid * .30 +
        _audioEngine.levelHigh * .05;
    final energy = audioReactiveFlowLevel(raw);
    // 频谱只有 23Hz，绘制值再过一层平滑，暂停/切歌恢复时不会一步跳到位。
    final followSeconds = dtSeconds ?? 1 / 23;
    _audioBeat.value = _followAudio(
      _audioBeat.value,
      _audioEngine.beatPulse,
      followSeconds,
      .06,
      .20,
    );
    _audioTimeScale.value = _followAudio(
      _audioTimeScale.value,
      1 + energy * .55,
      followSeconds,
      .20,
      .40,
    );
  }

  void _syncMeshController() {
    final shouldRun =
        widget.inputs.isVisible &&
        (widget.inputs.shouldAnimate || _isTransitioning);
    if (shouldRun) {
      _meshController.start();
    } else {
      _meshController.stop();
    }
    _syncAudioSubscription();
    _syncRotationTimer();
  }

  void _updateColorPool(List<Color>? colors) {
    if (colors == null || colors.length <= _kMeshColorCount) {
      _paletteColorPool = const [];
      _stopRotationTimer();
      return;
    }
    _paletteColorPool = List<Color>.unmodifiable(colors);
    _stopRotationTimer();
    _syncRotationTimer();
  }

  void _syncRotationTimer() {
    final canRotate =
        !_disposed &&
        widget.inputs.isVisible &&
        _paletteColorPool.length > _kMeshColorCount;
    if (!canRotate) {
      _stopRotationTimer();
      return;
    }
    _rotationTimer ??= Timer(_nextRotationDelay(), _rotateColorPool);
  }

  Duration _nextRotationDelay() {
    final span = _maxRotationInterval - _minRotationInterval;
    final jitterMs = _rotationRandom.nextInt(span.inMilliseconds + 1);
    return _minRotationInterval + Duration(milliseconds: jitterMs);
  }

  void _rotateColorPool() {
    _rotationTimer = null;
    if (_disposed || !mounted) return;
    final pool = _paletteColorPool;
    if (!widget.inputs.isVisible || pool.length <= _kMeshColorCount) {
      _syncRotationTimer();
      return;
    }
    final current = _currentDisplayedPalette();
    final base = current.length == _kMeshColorCount
        ? current
        : _padPalette(current);
    // 第 0 个槽位是调色板主色，只轮换辅助色。
    final slot = 1 + _rotationRandom.nextInt(_kMeshColorCount - 1);
    final replacement = pool[_rotationRandom.nextInt(pool.length)];
    if (base[slot].toARGB32() == replacement.toARGB32()) {
      _syncRotationTimer();
      return;
    }
    final next = List<Color>.of(base);
    next[slot] = replacement;
    _applyPaletteColors(next, duration: _kRotationTransitionDuration);
    _syncRotationTimer();
  }

  void _stopRotationTimer() {
    _rotationTimer?.cancel();
    _rotationTimer = null;
  }

  @override
  void dispose() {
    _disposed = true;
    widget.inputs.playerStateListenable?.removeListener(
      _onPlayerStateListenable,
    );
    _stopRotationTimer();
    _spectrumSubscription?.cancel();
    _spectrumSubscription = null;
    _subscribedStream = null;
    _meshController.dispose();
    _transitionTicker?.dispose();
    _paletteColors = const [];
    _prevPaletteColors = const [];
    _targetPaletteColors = const [];
    _transitionValueNotifier.dispose();
    _audioBeat.dispose();
    _audioTimeScale.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final brightness = Theme.of(context).brightness;
    final scrimColor = brightness == Brightness.dark
        ? _kDarkMeshScrim
        : _kLightMeshScrim;
    final transitionFromColors = _isTransitioning
        ? _meshShaderColors(_adjustMeshColors(_prevPaletteColors, brightness))
        : null;
    final transitionToColors = _isTransitioning
        ? _meshShaderColors(_adjustMeshColors(_targetPaletteColors, brightness))
        : null;
    final meshColors =
        transitionToColors ??
        _meshShaderColors(
          _adjustMeshColors(_currentDisplayedPalette(), brightness),
        );

    return Stack(
      fit: StackFit.expand,
      children: [
        Container(color: widget.fallbackColor),
        _buildMesh(
          meshColors,
          transitionFromColors: transitionFromColors,
          transitionToColors: transitionToColors,
          scrimColor: scrimColor,
        ),
      ],
    );
  }

  Widget _buildMesh(
    List<_OklabColor> colors, {
    List<_OklabColor>? transitionFromColors,
    List<_OklabColor>? transitionToColors,
    required Color scrimColor,
  }) {
    if (colors.length != _kShaderColorCount) {
      return Container(color: widget.fallbackColor);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final renderSize = _meshRenderSize(constraints.biggest);
        final gradient = _SoftMeshGradient(
          colors: colors,
          transitionFromColors: transitionFromColors,
          transitionToColors: transitionToColors,
          colorTransition: _isTransitioning ? _transitionValueNotifier : null,
          controller: _meshController,
          scrimColor: scrimColor,
          timeScale: _audioTimeScale,
          beat: _audioBeat,
        );
        return FittedBox(
          fit: BoxFit.fill,
          child: SizedBox.fromSize(
            size: renderSize,
            // 不再单独成层：同帧脏层越多，引擎每帧的临时分配越多
            child: gradient,
          ),
        );
      },
    );
  }
}

class _SoftMeshGradient extends StatefulWidget {
  final List<_OklabColor> colors;
  final List<_OklabColor>? transitionFromColors;
  final List<_OklabColor>? transitionToColors;
  final ValueListenable<double>? colorTransition;
  final _MeshAnimationController? controller;
  final Color scrimColor;
  final ValueListenable<double> timeScale;
  final ValueListenable<double> beat;

  const _SoftMeshGradient({
    required this.colors,
    this.transitionFromColors,
    this.transitionToColors,
    this.colorTransition,
    this.controller,
    required this.scrimColor,
    required this.timeScale,
    required this.beat,
  });

  @override
  State<_SoftMeshGradient> createState() => _SoftMeshGradientState();
}

class _SoftMeshGradientState extends State<_SoftMeshGradient> {
  // 重绘压到 24fps，时间按真实步进累积。
  static const Duration _frameInterval = Duration(milliseconds: 42);

  final Stopwatch _clock = Stopwatch();
  Timer? _timer;
  late final ValueNotifier<double> _time;
  late final ValueNotifier<int> _paintEpoch;
  late final Listenable _repaint;
  late final _SoftMeshGradientPainter _painter;
  Duration _lastElapsed = Duration.zero;
  VoidCallback? _controllerListener;
  bool _tickerModeEnabled = true;
  ui.FragmentShader? _shader;

  void _onTick() {
    if (!mounted ||
        (widget.controller != null && !widget.controller!.isAnimating.value)) {
      _syncTicker();
      return;
    }
    final elapsed = _clock.elapsed;
    final deltaSeconds =
        (elapsed - _lastElapsed).inMicroseconds /
        Duration.microsecondsPerSecond;
    _lastElapsed = elapsed;
    if (deltaSeconds <= 0) return;
    // 音频只加快 shader 内部时间，避免响度把重绘频率顶上去。
    _time.value += deltaSeconds * widget.timeScale.value;
  }

  void _syncTicker() {
    final shouldRun =
        _tickerModeEnabled &&
        (widget.controller == null || widget.controller!.isAnimating.value);
    if (shouldRun && _timer == null) {
      _clock
        ..stop()
        ..reset()
        ..start();
      _lastElapsed = Duration.zero;
      _timer = Timer.periodic(_frameInterval, (_) => _onTick());
    } else if (!shouldRun && _timer != null) {
      _timer!.cancel();
      _timer = null;
      _clock.stop();
      _lastElapsed = Duration.zero;
    }
  }

  void _onControllerChanged() {
    _syncTicker();
  }

  void _bindController() {
    final controller = widget.controller;
    if (controller == null || _controllerListener != null) return;
    _controllerListener = _onControllerChanged;
    controller.isAnimating.addListener(_controllerListener!);
  }

  void _unbindController(_MeshAnimationController? controller) {
    final listener = _controllerListener;
    if (controller != null && listener != null) {
      controller.isAnimating.removeListener(listener);
    }
    _controllerListener = null;
  }

  @override
  void initState() {
    super.initState();
    // 用持续时钟起步，播放页重建后不从同一帧重新开始。
    _time = ValueNotifier(_meshClockSeconds());
    _paintEpoch = ValueNotifier(0);
    _repaint = Listenable.merge([_time, _paintEpoch]);
    _painter = _SoftMeshGradientPainter(
      repaint: _repaint,
      time: _time,
      beat: widget.beat,
      scrimColor: widget.scrimColor,
    );
    _bindController();
    _syncTicker();
    _initShader();
  }

  /// 程序已预热时同步建实例，避免最小化恢复后先闪一帧纯色。
  void _initShader() {
    final cached = MeshGradientBackground._cachedProgram;
    if (cached != null) {
      _shader = cached.fragmentShader();
      return;
    }
    _loadShader();
  }

  Future<void> _loadShader() async {
    final program = await MeshGradientBackground._fragmentProgram();
    if (program == null || !mounted) return;
    setState(() {
      _shader = program.fragmentShader();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final tickerModeEnabled = TickerMode.valuesOf(context).enabled;
    if (_tickerModeEnabled == tickerModeEnabled) return;
    _tickerModeEnabled = tickerModeEnabled;
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant _SoftMeshGradient oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _unbindController(oldWidget.controller);
      _bindController();
    }
    _syncTicker();
  }

  @override
  void dispose() {
    _unbindController(widget.controller);
    _timer?.cancel();
    // 先断开绘制器引用再释放，避免卸载帧还拿着已销毁的 shader。
    _painter.shader = null;
    _shader?.dispose();
    _shader = null;
    _time.dispose();
    _paintEpoch.dispose();
    super.dispose();
  }

  void _syncPainter({
    required ui.FragmentShader shader,
    required List<_OklabColor> colors,
    required Color scrimColor,
  }) {
    final changed =
        !identical(_painter.shader, shader) ||
        _painter.scrimColor != scrimColor ||
        _painter.colorTransition != widget.colorTransition ||
        !listEquals(_painter.colors, colors) ||
        !listEquals(
          _painter.transitionFromColors,
          widget.transitionFromColors,
        ) ||
        !listEquals(_painter.transitionToColors, widget.transitionToColors);
    _painter
      ..shader = shader
      ..colors = colors
      ..transitionFromColors = widget.transitionFromColors
      ..transitionToColors = widget.transitionToColors
      ..colorTransition = widget.colorTransition
      ..scrimColor = scrimColor;
    if (changed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _paintEpoch.value++;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final shader = _shader;
    if (shader == null) return const SizedBox.expand();
    _syncPainter(
      shader: shader,
      colors: widget.colors,
      scrimColor: widget.scrimColor,
    );
    return CustomPaint(painter: _painter, child: const SizedBox.expand());
  }
}

class _SoftMeshGradientPainter extends CustomPainter {
  _SoftMeshGradientPainter({
    required Listenable repaint,
    required this.time,
    required this.beat,
    required Color scrimColor,
  }) : scrimColor = scrimColor,
       _paint = Paint()
         ..colorFilter = ColorFilter.mode(scrimColor, BlendMode.srcOver),
       super(repaint: repaint);

  ui.FragmentShader? shader;
  final ValueListenable<double> time;
  final ValueListenable<double> beat;
  List<_OklabColor> colors = const <_OklabColor>[];
  List<_OklabColor>? transitionFromColors;
  List<_OklabColor>? transitionToColors;
  ValueListenable<double>? colorTransition;
  Color scrimColor;
  final Paint _paint;
  Color? _filterColor;

  @override
  void paint(Canvas canvas, Size size) {
    final shader = this.shader;
    if (shader == null || colors.isEmpty) return;
    shader.setFloat(0, size.width);
    shader.setFloat(1, size.height);
    shader.setFloat(2, time.value);
    shader.setFloat(3, beat.value.clamp(0.0, 1.0));
    if (_filterColor != scrimColor) {
      _filterColor = scrimColor;
      _paint.colorFilter = ColorFilter.mode(scrimColor, BlendMode.srcOver);
    }

    var i = 4;
    final from = transitionFromColors;
    final to = transitionToColors;
    final transition = colorTransition;
    final t = transition == null
        ? 1.0
        : _paletteTransitionCurve(transition.value);
    final colorCount = from != null && to != null && from.length == to.length
        ? from.length
        : colors.length;
    for (var colorIndex = 0; colorIndex < colorCount; colorIndex++) {
      final color = colors[colorIndex];
      final l = from != null && to != null
          ? from[colorIndex].l + (to[colorIndex].l - from[colorIndex].l) * t
          : color.l;
      final a = from != null && to != null
          ? from[colorIndex].a + (to[colorIndex].a - from[colorIndex].a) * t
          : color.a;
      final b = from != null && to != null
          ? from[colorIndex].b + (to[colorIndex].b - from[colorIndex].b) * t
          : color.b;
      shader.setFloat(i, l);
      i++;
      shader.setFloat(i, a);
      i++;
      shader.setFloat(i, b);
      i++;
    }

    _paint.shader = shader;
    canvas.drawPaint(_paint);
  }

  @override
  bool shouldRepaint(covariant _SoftMeshGradientPainter oldDelegate) {
    return oldDelegate.shader != shader ||
        oldDelegate.time != time ||
        oldDelegate.beat != beat ||
        oldDelegate.colorTransition != colorTransition ||
        oldDelegate.scrimColor != scrimColor ||
        !listEquals(oldDelegate.transitionFromColors, transitionFromColors) ||
        !listEquals(oldDelegate.transitionToColors, transitionToColors) ||
        !listEquals(oldDelegate.colors, colors);
  }

  static double _paletteTransitionCurve(double t) {
    final remaining = 1.0 - t;
    return 1.0 - remaining * remaining * remaining;
  }
}
