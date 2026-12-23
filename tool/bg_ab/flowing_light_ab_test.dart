// 离屏 A/B 是 test-only 工具，用 visibleForTesting 的生产辅助函数是故意的。
// ignore_for_file: invalid_use_of_visible_for_testing_member

// 流光背景离屏 A/B：同一份绘制代码跑三套 FlowingLightTuning，出静态帧对照图。
//
//   flutter test tool/bg_ab/flowing_light_ab_test.dart
//
// 产物（默认 build/bg-ab/，可用 BG_AB_OUT 覆盖）：
//   before-<viewport>-<dpr>.png     FlowingLightTuning.legacy（256 / 1÷8 / 66ms≈13fps）
//   after-<viewport>-<dpr>.png      FlowingLightTuning.current（512 / 1÷4 / 33ms≈32fps）
//   structure-<viewport>-<dpr>.png  after 再把主层模糊降到 0.45（柔性层不动），
//                                   看封面结构进主层之后的样子（含三层边界的可见度）
//   edges-<viewport>-<dpr>.png      structure 再开 coverViewportEdges，
//                                   把柔层贴图边界推出视口，验证直边能不能消掉
//   summary.json                    每个组合的取景、sigma、纹理尺寸、耗时
//
// 三套参数用同一个封面、同一个固定运动时间，所以图与图之间只差纹理/模糊/出帧。
//
// 两点限制，写报告时不能省：
// 1. flutter_tester 没有 FragmentProgram 支持（ImageFilter.isShaderFilterSupported=false），
//    预模糊走 ImageFilter.blur 回退路径，没有生产着色器里的 1.16 色度提亮。
//    三张图都走同一条回退路径，所以「彼此之间的差异」可信，绝对值与真机有细微差别。
// 2. 这是 Skia 软件光栅：像素结果可信，耗时只能当同一光栅器下的相对差，不是 GPU raster。
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pure_music/native/bass/bass_player.dart';
import 'package:pure_music/page/now_playing_page/component/flowing_light_background.dart';
import 'package:pure_music/page/now_playing_page/component/now_playing_background_inputs.dart';

/// 真实封面取自仓库自带的展示图：DIE WITH A SMILE 的封面在左侧，
/// 纹理密度（人脸、布料、文字）接近库里的 500px 母带，用来看放大后的质感差别。
const _sourceImage = 'page/docs/public/showcase/immersive-landscape.png';
const _coverCrop = Rect.fromLTWH(244, 212, 500, 500);

/// 固定的运动时间：让三层旋转角一致，避免「角度不同」被误读成「质感不同」。
const _motionTime = 3.7;

const _viewports = <({Size size, double dpr})>[
  (size: Size(1280, 756), dpr: 1.0),
  (size: Size(2560, 1440), dpr: 2.75),
];

const _configs =
    <({String name, FlowingLightTuning tuning, List<int> viewports})>[
      (
        name: 'before',
        tuning: FlowingLightTuning.legacy,
        viewports: <int>[0, 1],
      ),
      (
        name: 'after',
        tuning: FlowingLightTuning.current,
        viewports: <int>[0, 1],
      ),
      (
        name: 'structure',
        tuning: FlowingLightTuning(
          decodeSize: 512,
          downsampleLow: 4.0,
          downsampleHigh: 6.0,
          frameInterval: Duration(milliseconds: 33),
          primaryBlurScale: 0.45,
        ),
        viewports: <int>[0, 1],
      ),
      // 落地候选 A：柔层压 alpha，让主层结构透出来（边界处不折缝），内存/耗时都不变。
      (
        name: 'blend',
        tuning: FlowingLightTuning(
          decodeSize: 512,
          downsampleLow: 4.0,
          downsampleHigh: 6.0,
          frameInterval: Duration(milliseconds: 33),
          primaryBlurScale: 0.6,
          softLayerAlpha: 168,
        ),
        viewports: <int>[0, 1],
      ),
      // 落地候选 B：structure 再开 coverViewportEdges，把柔层贴图边界推出视口。
      (
        name: 'edges',
        tuning: FlowingLightTuning(
          decodeSize: 512,
          downsampleLow: 4.0,
          downsampleHigh: 6.0,
          frameInterval: Duration(milliseconds: 33),
          primaryBlurScale: 0.45,
          coverViewportEdges: true,
        ),
        viewports: <int>[0, 1],
      ),
      // 天花板档：解码 1024、取景 1÷2。只在 1280×756 出图，看「再往上还有多少肉」。
      (
        name: 'large',
        tuning: FlowingLightTuning(
          decodeSize: 1024,
          downsampleLow: 2.0,
          downsampleHigh: 3.0,
          frameInterval: Duration(milliseconds: 33),
        ),
        viewports: <int>[0],
      ),
    ];

void main() {
  testWidgets('流光背景 A/B 静态帧', (tester) async {
    final outDir = Directory(Platform.environment['BG_AB_OUT'] ?? 'build/bg-ab')
      ..createSync(recursive: true);
    // 真异步（文件 I/O、解码、PNG 编码）必须全在 runAsync 里，fake async 区域里等不到。
    final cover = (await tester.runAsync(_loadCroppedCover))!;

    // 先空跑一轮把 JIT / 引擎预热掉，否则第一组的 firstFrame 会被启动开销污染。
    await _render(
      tester,
      tuning: FlowingLightTuning.legacy,
      cover: cover,
      viewport: const Size(1280, 756),
      dpr: 1,
    );

    final summary = <Map<String, Object?>>[];
    for (
      var viewportIndex = 0;
      viewportIndex < _viewports.length;
      viewportIndex++
    ) {
      final viewport = _viewports[viewportIndex];
      for (final config in _configs) {
        if (!config.viewports.contains(viewportIndex)) continue;
        final result = await _render(
          tester,
          tuning: config.tuning,
          cover: cover,
          viewport: viewport.size,
          dpr: viewport.dpr,
        );
        final name =
            '${config.name}-'
            '${viewport.size.width.round()}x${viewport.size.height.round()}'
            '-dpr${viewport.dpr}.png';
        final path = '${outDir.path}/$name';
        final png = result.png;
        await tester.runAsync(() => File(path).writeAsBytes(png));
        stdout.writeln(
          '$name  decode=${config.tuning.decodeSize} '
          'blur=${config.tuning.primaryBlurScale}'
          '/${config.tuning.softBlurScale} '
          'softAlpha=${config.tuning.softLayerAlpha} '
          'edges=${config.tuning.coverViewportEdges} '
          'sigma=${result.primarySigma.toStringAsFixed(2)} '
          'screenBlur=${result.equivalentScreenBlurPx.toStringAsFixed(0)}px '
          'tex=${result.primaryTexture.width}+${result.softTexture.width} '
          '= ${(result.textureBytesTotal / 1024).round()}KB '
          'firstFrame=${result.firstFrameMs.toStringAsFixed(0)}ms '
          'capture p50=${result.captureP50Ms.toStringAsFixed(1)}ms',
        );
        summary.add(<String, Object?>{
          'file': name,
          'config': config.name,
          'viewport':
              '${viewport.size.width.round()}x'
              '${viewport.size.height.round()}',
          'dpr': viewport.dpr,
          'decodeSize': config.tuning.decodeSize,
          'downsampleLow': config.tuning.downsampleLow,
          'downsampleHigh': config.tuning.downsampleHigh,
          'frameIntervalMs': config.tuning.frameInterval.inMilliseconds,
          'primaryBlurScale': config.tuning.primaryBlurScale,
          'softBlurScale': config.tuning.softBlurScale,
          'softLayerAlpha': config.tuning.softLayerAlpha,
          'coverViewportEdges': config.tuning.coverViewportEdges,
          'crop': result.crop,
          'overscan': result.overscan,
          'primarySigmaTexels': result.primarySigma,
          'softSigmaTexels': result.softSigma,
          'screenPixelsPerTexel': result.screenPixelsPerTexel,
          'equivalentScreenBlurPx': result.equivalentScreenBlurPx,
          'primaryTexture':
              '${result.primaryTexture.width}'
              'x${result.primaryTexture.height}',
          'softTexture':
              '${result.softTexture.width}'
              'x${result.softTexture.height}',
          'textureBytesTotal': result.textureBytesTotal,
          'firstFrameMs': result.firstFrameMs,
          'captureP50Ms': result.captureP50Ms,
          'captureP95Ms': result.captureP95Ms,
        });
      }
    }
    // 预模糊是一次性成本（切封面/改窗口尺寸才跑），单独量：同一段调用序列的复制品，
    // 尺寸和 sigma 用生产公式算出来的值。
    final prefilterBench = await tester.runAsync(
      () => _benchPrefilter(cover, const Size(1280, 756), 1.0),
    );
    stdout.writeln('prefilter bench: $prefilterBench');
    final summaryJson = const JsonEncoder.withIndent('  ').convert(
      <String, Object?>{'prefilterBenchMs': prefilterBench, 'frames': summary},
    );
    final summaryPath = '${outDir.path}/summary.json';
    await tester.runAsync(() => File(summaryPath).writeAsString(summaryJson));
  }, timeout: const Timeout(Duration(minutes: 5)));
}

/// 复制 `_prefilterCoverImage` 的调用序列（pad → 高斯模糊 → toImage），
/// 量「切封面时那一次预模糊」在不同解码尺寸下的耗时。flutter_tester 无 FragmentProgram，
/// 这里和回退路径一样用 ImageFilter.blur，生产上车的是可分离着色器，所以只看倍率不看绝对值。
Future<Map<String, Object?>> _benchPrefilter(
  Uint8List cover,
  Size viewport,
  double dpr,
) async {
  final codec = await ui.instantiateImageCodec(cover);
  final frame = await codec.getNextFrame();
  final source = frame.image;
  final out = <String, Object?>{};
  for (final config in _configs) {
    final tuning = config.tuning;
    final decode = await _resize(source, tuning.decodeSize);
    final footprint = flowingLightTextureFootprint(viewport, dpr, tuning);
    final primary = await _benchBlur(
      decode,
      footprint.primaryTexture,
      footprint.primarySigma,
    );
    final softSource = await _resize(decode, max(1, decode.width ~/ 2));
    final soft = await _benchBlur(
      softSource,
      footprint.softTexture,
      footprint.softSigma,
    );
    out[config.name] = <String, Object?>{
      'primaryTexture': footprint.primaryTexture.width,
      'primarySigmaTexels': footprint.primarySigma,
      'primaryMs': primary,
      'softTexture': footprint.softTexture.width,
      'softSigmaTexels': footprint.softSigma,
      'softMs': soft,
      'totalMs': primary + soft,
    };
    decode.dispose();
    softSource.dispose();
  }
  source.dispose();
  codec.dispose();
  return out;
}

Future<ui.Image> _resize(ui.Image source, int longest) async {
  final scale = longest / max(source.width, source.height);
  final width = max(1, (source.width * scale).round());
  final height = max(1, (source.height * scale).round());
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawImageRect(
    source,
    Rect.fromLTWH(0, 0, source.width.toDouble(), source.height.toDouble()),
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..filterQuality = FilterQuality.medium,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  return image;
}

/// 取 5 次的中位数，单位毫秒。
Future<double> _benchBlur(
  ui.Image source,
  ({int width, int height}) target,
  double sigma,
) async {
  final times = <double>[];
  for (var i = 0; i < 5; i++) {
    final sw = Stopwatch()..start();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawImage(
      source,
      const Offset(32, 32),
      Paint()..filterQuality = FilterQuality.medium,
    );
    final picture = recorder.endRecording();
    final padded = await picture.toImage(target.width, target.height);
    picture.dispose();
    final blurRecorder = ui.PictureRecorder();
    Canvas(blurRecorder).drawImage(
      padded,
      Offset.zero,
      Paint()
        ..filterQuality = FilterQuality.medium
        ..imageFilter = ui.ImageFilter.blur(
          sigmaX: sigma,
          sigmaY: sigma,
          tileMode: TileMode.clamp,
        ),
    );
    final blurPicture = blurRecorder.endRecording();
    final blurred = await blurPicture.toImage(target.width, target.height);
    blurPicture.dispose();
    sw.stop();
    blurred.dispose();
    padded.dispose();
    times.add(sw.elapsedMicroseconds / 1000);
  }
  times.sort();
  return times[times.length ~/ 2];
}

Future<Uint8List> _loadCroppedCover() async {
  final bytes = await File(_sourceImage).readAsBytes();
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  final source = frame.image;
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawImageRect(
    source,
    _coverCrop,
    Rect.fromLTWH(0, 0, _coverCrop.width, _coverCrop.height),
    Paint()..filterQuality = FilterQuality.high,
  );
  final picture = recorder.endRecording();
  final cropped = await picture.toImage(
    _coverCrop.width.round(),
    _coverCrop.height.round(),
  );
  picture.dispose();
  source.dispose();
  codec.dispose();
  final png = await cropped.toByteData(format: ui.ImageByteFormat.png);
  cropped.dispose();
  return png!.buffer.asUint8List();
}

class _RenderResult {
  _RenderResult({
    required this.png,
    required this.primarySigma,
    required this.softSigma,
    required this.crop,
    required this.overscan,
    required this.screenPixelsPerTexel,
    required this.equivalentScreenBlurPx,
    required this.primaryTexture,
    required this.softTexture,
    required this.textureBytesTotal,
    required this.firstFrameMs,
    required this.captureP50Ms,
    required this.captureP95Ms,
  });

  final Uint8List png;
  final double primarySigma;
  final double softSigma;
  final String crop;
  final String overscan;
  final double screenPixelsPerTexel;
  final double equivalentScreenBlurPx;
  final ({int width, int height}) primaryTexture;
  final ({int width, int height}) softTexture;
  final int textureBytesTotal;
  final double firstFrameMs;
  final double captureP50Ms;
  final double captureP95Ms;
}

Future<_RenderResult> _render(
  WidgetTester tester, {
  required FlowingLightTuning tuning,
  required Uint8List cover,
  required Size viewport,
  required double dpr,
}) async {
  tester.view.physicalSize = Size(viewport.width * dpr, viewport.height * dpr);
  tester.view.devicePixelRatio = dpr;
  addTearDown(tester.view.reset);

  final boundaryKey = GlobalKey();
  final stopwatch = Stopwatch()..start();

  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(size: viewport, devicePixelRatio: dpr),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Theme(
          data: ThemeData.dark(useMaterial3: true),
          child: RepaintBoundary(
            key: boundaryKey,
            child: SizedBox.fromSize(
              size: viewport,
              child: FlowingLightBackground(
                inputs: NowPlayingBackgroundInputs(
                  albumCoverBytes: cover,
                  enableAnimation: false,
                  isVisible: true,
                  playerState: PlayerState.paused,
                  trackId: 'bg-ab',
                ),
                tuning: tuning,
                debugMotionTime: _motionTime,
              ),
            ),
          ),
        ),
      ),
    ),
  );
  // 解码 + 预模糊是异步的：runAsync 里放真实等待，pump 只能在 fake async 区域外叫，
  // 两者混在一起会自锁（2026-12-24 踩过，整轮跑到 10 分钟超时）。
  var rendered = false;
  for (var i = 0; i < 60; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 16));
    rendered =
        await tester.runAsync(() => _looksRendered(boundaryKey)) ?? false;
    if (rendered) break;
  }
  stopwatch.stop();
  if (!rendered) {
    throw StateError('封面纹理 5 秒内没画上来，A/B 出图不可信');
  }
  final firstFrameMs = stopwatch.elapsedMicroseconds / 1000;

  final boundary =
      boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final captureTimes = <double>[];
  ui.Image? last;
  for (var i = 0; i < 12; i++) {
    // 先 pump 成「已绘制」，再取图；否则 toImage 会撞 !debugNeedsPaint 断言。
    await tester.pump(const Duration(milliseconds: 16));
    final ms = await tester.runAsync(() async {
      final sw = Stopwatch()..start();
      final image = await boundary.toImage(pixelRatio: dpr);
      sw.stop();
      last?.dispose();
      last = image;
      return sw.elapsedMicroseconds / 1000;
    });
    captureTimes.add(ms!);
  }
  final image = last!;
  Uint8List png = Uint8List(0);
  await tester.runAsync(() async {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    png = data!.buffer.asUint8List();
  });

  final footprint = flowingLightTextureFootprint(viewport, dpr, tuning);
  final textureBytesTotal =
      footprint.primaryTexture.width * footprint.primaryTexture.height * 4 +
      footprint.softTexture.width * footprint.softTexture.height * 4;
  captureTimes.sort();
  image.dispose();
  return _RenderResult(
    png: png,
    primarySigma: footprint.primarySigma,
    softSigma: footprint.softSigma,
    crop: '${footprint.crop.width.toInt()}x${footprint.crop.height.toInt()}',
    overscan:
        '${footprint.overscan.width.toInt()}x'
        '${footprint.overscan.height.toInt()}',
    screenPixelsPerTexel: footprint.screenPixelsPerTexel,
    equivalentScreenBlurPx:
        footprint.primarySigma * footprint.screenPixelsPerTexel,
    primaryTexture: footprint.primaryTexture,
    softTexture: footprint.softTexture,
    textureBytesTotal: textureBytesTotal,
    firstFrameMs: firstFrameMs,
    captureP50Ms: captureTimes[captureTimes.length ~/ 2],
    captureP95Ms:
        captureTimes[(captureTimes.length * 0.95).floor().clamp(
          0,
          captureTimes.length - 1,
        )],
  );
}

/// 采样判断画面是否已经有纹理（预模糊+封面已画上去）。
Future<bool> _looksRendered(GlobalKey boundaryKey) async {
  final boundary =
      boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
  if (boundary == null || boundary.debugNeedsPaint) return false;
  final image = await boundary.toImage(pixelRatio: 0.25);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  if (data == null) return false;
  final bytes = data.buffer.asUint8List();
  final seen = <int>{};
  for (var i = 0; i + 3 < bytes.length; i += 4 * 17) {
    seen.add((bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2]);
    if (seen.length > 200) return true;
  }
  return false;
}
