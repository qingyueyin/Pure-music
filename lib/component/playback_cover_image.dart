import 'package:flutter/material.dart';

/// 播放中的曲目共用同一张缺省封面。裁剪与旋转由各自的封面框负责。
class PlaybackCoverImage extends StatelessWidget {
  const PlaybackCoverImage({
    super.key,
    required this.image,
    required this.circle,
    this.filterQuality = FilterQuality.medium,
  });

  final ImageProvider<Object>? image;
  final bool circle;
  final FilterQuality filterQuality;

  @override
  Widget build(BuildContext context) {
    if (image == null) return _vinyl(context);
    return Image(
      image: image!,
      fit: BoxFit.cover,
      gaplessPlayback: true,
      filterQuality: filterQuality,
      errorBuilder: (context, _, _) => _vinyl(context),
    );
  }

  Widget _vinyl(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return CustomPaint(
      size: Size.infinite,
      painter: _VinylPainter(
        label: Color.lerp(scheme.primary, Colors.white, 0.36)!,
        sleeve: circle ? null : scheme.surfaceContainerHighest,
      ),
    );
  }
}

class _VinylPainter extends CustomPainter {
  const _VinylPainter({required this.label, required this.sleeve});

  final Color label;
  final Color? sleeve;

  static const _sheen = SweepGradient(
    colors: [
      Color(0xff141416),
      Color(0xff48484c),
      Color(0xff19191b),
      Color(0xff0a0a0c),
      Color(0xff141416),
      Color(0xff525256),
      Color(0xff19191b),
      Color(0xff0a0a0c),
      Color(0xff141416),
    ],
    stops: [0, 0.14, 0.22, 0.4, 0.5, 0.64, 0.72, 0.9, 1],
  );

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final bounds = Offset.zero & size;
    final center = bounds.center;
    final radius = size.shortestSide * (sleeve == null ? 0.5 : 0.43);
    if (sleeve != null) canvas.drawRect(bounds, Paint()..color = sleeve!);
    canvas.drawCircle(
      center,
      radius,
      Paint()..shader = _sheen.createShader(bounds),
    );

    // 缩略图上减少纹路，避免密集的同心圆产生摩尔纹。
    final groove = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.75
      ..color = const Color(0x20ffffff);
    final spacing = (radius / 60).clamp(2.5, 5.0);
    for (var r = radius * 0.96; r > radius * 0.38; r -= spacing) {
      canvas.drawCircle(center, r, groove);
    }
    final black = Paint()..color = const Color(0xff101012);
    canvas.drawCircle(center, radius * 0.36, black);
    canvas.drawCircle(center, radius * 0.32, Paint()..color = label);
    canvas.drawCircle(center, radius * 0.28, groove);
    canvas.drawCircle(center, radius * 0.04, black);
  }

  @override
  bool shouldRepaint(_VinylPainter oldDelegate) =>
      label != oldDelegate.label || sleeve != oldDelegate.sleeve;
}
