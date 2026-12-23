import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

/// 主题种子色最大色度（百分比，0-100）。
const double seedChromaCap = 45.0;

/// 封面整张平均明度低于该值（CIE L*，0-100）时按深色封面处理。
const double darkCoverToneThreshold = 40.0;

double linearizeSrgbChannel(int channel) {
  final value = channel.clamp(0, 255) / 255.0;
  if (value <= 0.04045) return value / 12.92;
  return math.pow((value + 0.055) / 1.055, 2.4).toDouble();
}

/// sRGB 转线性光后的 BT.709 相对亮度。
double linearLightLuminance(int r, int g, int b) {
  return 0.2126 * linearizeSrgbChannel(r) +
      0.7152 * linearizeSrgbChannel(g) +
      0.0722 * linearizeSrgbChannel(b);
}

double luminanceToTone(double luminance) {
  final y = luminance.clamp(0.0, 1.0);
  if (y <= 0.008856) return (903.3 * y).clamp(0.0, 100.0);
  return (116.0 * math.pow(y, 1 / 3) - 16.0).clamp(0.0, 100.0);
}

double toneToLuminance(double tone) {
  final t = tone.clamp(0.0, 100.0);
  if (t <= 8.0) return t / 903.3;
  final x = (t + 16.0) / 116.0;
  return x * x * x;
}

double contrastRatioForLuminance(double a, double b) {
  final lighter = math.max(a, b);
  final darker = math.min(a, b);
  return (lighter + 0.05) / (darker + 0.05);
}

double contrastRatio(Color a, Color b) =>
    contrastRatioForLuminance(a.computeLuminance(), b.computeLuminance());

class CoverToneMetrics {
  const CoverToneMetrics({
    required this.averageTone,
    required this.averageLuminance,
    required this.topLuminance,
  });

  /// 整张封面逐像素的平均明度（CIE L*，0-100）。
  final double averageTone;
  final double averageLuminance;

  /// 封面居中正方形顶部 1/10 行的线性光平均亮度。
  final double topLuminance;

  bool get prefersDark => averageTone < darkCoverToneThreshold;

  bool get topIsLight => topLuminance > 0.4;

  Color get contrastingTextColor =>
      prefersDark ? const Color(0xffffffff) : const Color(0xff000000);
}

/// 从 rawRgba 像素计算整张封面平均明度和顶部 1/10 行的线性光亮度。
CoverToneMetrics? computeCoverToneMetrics(
  Uint8List rgba, {
  required int width,
  required int height,
}) {
  if (width <= 0 || height <= 0 || rgba.length < width * height * 4) {
    return null;
  }
  var luminanceSum = 0.0;
  var toneSum = 0.0;
  var weightSum = 0.0;
  for (var i = 0; i + 3 < rgba.length; i += 4) {
    final alpha = rgba[i + 3] / 255.0;
    if (alpha <= 0) continue;
    final luminance = linearLightLuminance(rgba[i], rgba[i + 1], rgba[i + 2]);
    luminanceSum += luminance * alpha;
    toneSum += luminanceToTone(luminance) * alpha;
    weightSum += alpha;
  }
  if (weightSum <= 0) return null;

  final side = math.min(width, height);
  final left = (width - side) ~/ 2;
  final top = (height - side) ~/ 2;
  final rows = math.max(1, side ~/ 10);
  var topSum = 0.0;
  var topWeight = 0.0;
  for (var y = top; y < top + rows && y < height; y++) {
    for (var x = left; x < left + side && x < width; x++) {
      final i = (y * width + x) * 4;
      final alpha = rgba[i + 3] / 255.0;
      if (alpha <= 0) continue;
      topSum += linearLightLuminance(rgba[i], rgba[i + 1], rgba[i + 2]) * alpha;
      topWeight += alpha;
    }
  }
  if (topWeight <= 0) return null;

  return CoverToneMetrics(
    averageTone: toneSum / weightSum,
    averageLuminance: luminanceSum / weightSum,
    topLuminance: topSum / topWeight,
  );
}

/// 按整张封面平均明度选黑或白文字；若不满足 [minContrast]，回退到与背景对比最高的黑白。
Color contrastingTextColorForCover(
  CoverToneMetrics metrics, {
  Color? background,
  double minContrast = 4.5,
}) {
  final preferred = metrics.contrastingTextColor;
  if (background == null) return preferred;
  final preferredRatio = contrastRatio(preferred, background);
  if (preferredRatio >= minContrast) return preferred;
  final blackRatio = contrastRatio(const Color(0xff000000), background);
  final whiteRatio = contrastRatio(const Color(0xffffffff), background);
  return blackRatio >= whiteRatio
      ? const Color(0xff000000)
      : const Color(0xffffffff);
}

/// 根据背景线性光亮度选对比文字色。
Color contrastingTextColor(Color background) =>
    background.computeLuminance() > 0.179
    ? const Color(0xff000000)
    : const Color(0xffffffff);

/// 把颜色色度（max-min 通道差，按 0-100 计）钳到上限，保持色相与明度。
Color clampSeedChroma(Color color, {double maxChroma = seedChromaCap}) {
  final r = (color.r * 255).round();
  final g = (color.g * 255).round();
  final b = (color.b * 255).round();
  final maxChannel = math.max(r, math.max(g, b));
  final minChannel = math.min(r, math.min(g, b));
  final chroma = (maxChannel - minChannel) / 255.0;
  final limit = (maxChroma / 100.0).clamp(0.0, 1.0);
  if (chroma <= limit || chroma <= 0) return color;
  final scale = limit / chroma;
  final gray = (maxChannel + minChannel) / 2.0;
  return Color.fromARGB(
    (color.a * 255).round(),
    (gray + (r - gray) * scale).round().clamp(0, 255),
    (gray + (g - gray) * scale).round().clamp(0, 255),
    (gray + (b - gray) * scale).round().clamp(0, 255),
  );
}
