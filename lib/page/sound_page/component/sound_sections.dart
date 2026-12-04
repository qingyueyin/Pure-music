import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:pure_music/component/motion.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/equalizer_action_state.dart';

String formatEqFrequency(double hz) {
  if (hz < 1000) return '${hz.round()} Hz';
  final value = hz / 1000;
  final text = value == value.roundToDouble()
      ? value.toStringAsFixed(0)
      : value.toStringAsFixed(1);
  return '$text kHz';
}

String formatEqGain(double value) => '${value.toStringAsFixed(1)} dB';

/// 顶部的简单 / 专业切换。
class SoundModeSwitch extends StatelessWidget {
  const SoundModeSwitch({
    super.key,
    required this.advanced,
    required this.onChanged,
  });

  final bool advanced;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      height: 32,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: AppRadius.smCircular,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _segment(context, '简单', !advanced, () => onChanged(false)),
          _segment(context, '专业', advanced, () => onChanged(true)),
        ],
      ),
    );
  }

  Widget _segment(
    BuildContext context,
    String label,
    bool selected,
    VoidCallback onTap,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: selected ? null : onTap,
      child: AnimatedContainer(
        duration: MotionDuration.fast,
        curve: MotionCurve.standard,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? scheme.surface : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: AppType.caption,
            fontWeight: selected
                ? AppType.weightSemibold
                : AppType.weightRegular,
            color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

/// 设备、EQ 开关与独占提示。
class SoundContextBar extends StatelessWidget {
  const SoundContextBar({
    super.key,
    required this.deviceName,
    required this.exclusive,
    required this.hasProfile,
    required this.eqEnabled,
    required this.effectsActive,
    required this.onEqEnabledChanged,
    required this.onOpenEffects,
    this.enabled = true,
  });

  final String deviceName;
  final bool exclusive;
  final bool hasProfile;
  final bool eqEnabled;
  final bool effectsActive;
  final ValueChanged<bool> onEqEnabledChanged;
  final VoidCallback onOpenEffects;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final detail = <String>[
      exclusive ? '独占' : '共享',
      if (!exclusive && hasProfile) '已记忆',
    ].join(' · ');
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 6, 8, 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: AppRadius.mdCircular,
      ),
      child: Row(
        children: [
          Icon(
            exclusive ? Symbols.headset : Symbols.speaker,
            size: 18,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  deviceName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: scheme.onSurface,
                    fontSize: AppType.caption,
                    fontWeight: AppType.weightMedium,
                  ),
                ),
                Text(
                  detail,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: AppType.microlabel,
                  ),
                ),
              ],
            ),
          ),
          if (effectsActive && !exclusive)
            IconButton(
              onPressed: onOpenEffects,
              tooltip: '音效设置',
              visualDensity: VisualDensity.compact,
              icon: Icon(Symbols.tune, size: 18, color: scheme.primary),
            ),
          const SizedBox(width: 4),
          Text(
            '均衡器',
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: AppType.caption,
            ),
          ),
          Switch(
            value: eqEnabled,
            onChanged: enabled ? onEqEnabledChanged : null,
          ),
        ],
      ),
    );
  }
}

/// 独占模式下 EQ / DSP 的提示条。
class SoundNoticeBar extends StatelessWidget {
  const SoundNoticeBar({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer.withValues(alpha: 0.6),
        borderRadius: AppRadius.mdCircular,
      ),
      child: Row(
        children: [
          Icon(Symbols.info, size: 16, color: scheme.onSecondaryContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                color: scheme.onSecondaryContainer,
                fontSize: AppType.microlabel,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 专业模式下的三个分段。
class SoundTabBar extends StatelessWidget {
  const SoundTabBar({super.key, required this.index, required this.onChanged});

  final int index;
  final ValueChanged<int> onChanged;

  static const _items = <({IconData icon, String label})>[
    (icon: Symbols.equalizer, label: '均衡器'),
    (icon: Symbols.tune, label: '音效'),
    (icon: Symbols.headset, label: '设备'),
  ];

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: 42,
      child: Row(
        children: [
          for (var i = 0; i < _items.length; i++)
            _tab(context, scheme, i, _items[i].icon, _items[i].label),
        ],
      ),
    );
  }

  Widget _tab(
    BuildContext context,
    ColorScheme scheme,
    int value,
    IconData icon,
    String label,
  ) {
    final selected = value == index;
    final color = selected ? scheme.onSurface : scheme.onSurfaceVariant;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: selected ? null : () => onChanged(value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              width: 2,
              color: selected ? scheme.primary : Colors.transparent,
            ),
          ),
        ),
        child: Row(
          children: [
            Icon(icon, size: 18, color: color),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: color,
                fontSize: AppType.caption,
                fontWeight: selected
                    ? AppType.weightSemibold
                    : AppType.weightRegular,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 细线分隔的区块：标题 + 内容。
class SoundSection extends StatelessWidget {
  const SoundSection({
    super.key,
    required this.title,
    required this.child,
    this.trailing,
    this.first = false,
  });

  final String title;
  final Widget child;
  final Widget? trailing;
  final bool first;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: EdgeInsets.only(top: first ? 4 : Spacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!first)
            Divider(
              height: 1,
              thickness: 1,
              color: scheme.onSurface.withValues(alpha: 0.06),
            ),
          Padding(
            padding: EdgeInsets.only(top: first ? 0 : Spacing.md),
            child: Row(
              children: [
                Text(
                  title,
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: AppType.caption,
                    fontWeight: AppType.weightSemibold,
                    letterSpacing: 0.3,
                  ),
                ),
                const Spacer(),
                ?trailing,
              ],
            ),
          ),
          const SizedBox(height: Spacing.md),
          child,
        ],
      ),
    );
  }
}

class PresetChipData {
  const PresetChipData({required this.name, required this.selected});

  final String name;
  final bool selected;
}

/// 简单与专业共用的预设行。横向滚动，滚轮可以直接推。
class SoundPresetStrip extends StatefulWidget {
  const SoundPresetStrip({
    super.key,
    required this.chips,
    required this.onSelected,
    required this.onSave,
    this.more,
    this.enabled = true,
  });

  final List<PresetChipData> chips;
  final ValueChanged<int> onSelected;
  final VoidCallback onSave;
  final Widget? more;
  final bool enabled;

  @override
  State<SoundPresetStrip> createState() => _SoundPresetStripState();
}

class _SoundPresetStripState extends State<SoundPresetStrip> {
  final ScrollController _controller = ScrollController();
  final Map<int, GlobalKey> _chipKeys = <int, GlobalKey>{};
  int? _revealedSelection;
  bool _atStart = true;
  bool _atEnd = true;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_syncEdges);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncEdges();
      _revealSelected();
    });
  }

  @override
  void didUpdateWidget(covariant SoundPresetStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    _chipKeys.removeWhere((index, _) => index >= widget.chips.length);
    WidgetsBinding.instance.addPostFrameCallback((_) => _revealSelected());
  }

  @override
  void dispose() {
    _controller.removeListener(_syncEdges);
    _controller.dispose();
    super.dispose();
  }

  /// 选中项变化时把对应芯片滚到中间，避免选中预设藏在视口外。
  void _revealSelected() {
    if (!mounted || !_controller.hasClients) return;
    final index = widget.chips.indexWhere((chip) => chip.selected);
    if (index < 0 || index == _revealedSelection) return;
    final chipContext = _chipKeys[index]?.currentContext;
    if (chipContext == null) return;
    final chipBox = chipContext.findRenderObject();
    final viewportBox = _controller.position.context.notificationContext
        ?.findRenderObject();
    if (chipBox is! RenderBox || viewportBox is! RenderBox) return;
    final firstReveal = _revealedSelection == null;
    _revealedSelection = index;
    final position = _controller.position;
    final chipOffset = chipBox
        .localToGlobal(Offset.zero, ancestor: viewportBox)
        .dx;
    final target =
        (position.pixels +
                chipOffset +
                chipBox.size.width / 2 -
                viewportBox.size.width / 2)
            .clamp(position.minScrollExtent, position.maxScrollExtent);
    if (firstReveal) {
      _controller.jumpTo(target);
      _syncEdges();
      return;
    }
    _controller.animateTo(
      target,
      duration: MotionDuration.base,
      curve: MotionCurve.standard,
    );
  }

  /// 只有还能滚的一侧才渐隐，滚动到头恢复实色。
  void _syncEdges() {
    if (!mounted || !_controller.hasClients) return;
    final position = _controller.position;
    final atStart = position.pixels <= position.minScrollExtent + 0.5;
    final atEnd = position.pixels >= position.maxScrollExtent - 0.5;
    if (atStart == _atStart && atEnd == _atEnd) return;
    setState(() {
      _atStart = atStart;
      _atEnd = atEnd;
    });
  }

  Shader _edgeFade(Rect bounds) {
    final fade = bounds.width <= 0
        ? 0.0
        : (24 / bounds.width).clamp(0.0, 0.5);
    return LinearGradient(
      begin: Alignment.centerLeft,
      end: Alignment.centerRight,
      colors: [
        _atStart ? const Color(0xFFFFFFFF) : const Color(0x00FFFFFF),
        const Color(0xFFFFFFFF),
        const Color(0xFFFFFFFF),
        _atEnd ? const Color(0xFFFFFFFF) : const Color(0x00FFFFFF),
      ],
      stops: [0, fade, 1 - fade, 1],
    ).createShader(bounds);
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_controller.hasClients) return;
    final position = _controller.position;
    final delta = event.scrollDelta.dy != 0
        ? event.scrollDelta.dy
        : event.scrollDelta.dx;
    if (delta == 0) return;
    if (delta > 0 && position.pixels >= position.maxScrollExtent) return;
    if (delta < 0 && position.pixels <= position.minScrollExtent) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      final target = (position.pixels + delta).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      _controller.jumpTo(target);
    });
  }

  Widget _chip(ColorScheme scheme, int index) {
    final chip = widget.chips[index];
    return GestureDetector(
      key: _chipKeys.putIfAbsent(index, () => GlobalKey()),
      behavior: HitTestBehavior.opaque,
      onTap: widget.enabled && !chip.selected
          ? () => widget.onSelected(index)
          : null,
      child: AnimatedContainer(
        duration: MotionDuration.fast,
        curve: MotionCurve.standard,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: chip.selected
              ? scheme.primary.withValues(alpha: 0.14)
              : scheme.surfaceContainerHighest.withValues(alpha: 0.4),
          borderRadius: BorderRadius.circular(17),
          border: Border.all(
            color: chip.selected
                ? scheme.primary.withValues(alpha: 0.45)
                : Colors.transparent,
          ),
        ),
        child: Text(
          chip.name,
          style: TextStyle(
            fontSize: AppType.caption,
            color: chip.selected ? scheme.primary : scheme.onSurfaceVariant,
            fontWeight: chip.selected
                ? AppType.weightSemibold
                : AppType.weightRegular,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        Expanded(
          child: SizedBox(
            height: 34,
            child: Listener(
              onPointerSignal: _onPointerSignal,
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(context).copyWith(
                  dragDevices: const {
                    PointerDeviceKind.touch,
                    PointerDeviceKind.mouse,
                    PointerDeviceKind.stylus,
                    PointerDeviceKind.invertedStylus,
                    PointerDeviceKind.trackpad,
                  },
                ),
                child: ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: _edgeFade,
                  child: NotificationListener<ScrollMetricsNotification>(
                    onNotification: (_) {
                      WidgetsBinding.instance.addPostFrameCallback(
                        (_) => _syncEdges(),
                      );
                      return false;
                    },
                    child: SingleChildScrollView(
                      controller: _controller,
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (
                            var index = 0;
                            index < widget.chips.length;
                            index++
                          ) ...[
                            if (index > 0) const SizedBox(width: 8),
                            _chip(scheme, index),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        IconButton(
          onPressed: widget.enabled ? widget.onSave : null,
          tooltip: '保存为预设',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Symbols.bookmark_add, size: 20),
        ),
        ?widget.more,
      ],
    );
  }
}

/// 简单模式的分组旋钮。
class MacroToneRow extends StatelessWidget {
  const MacroToneRow({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    required this.onChangeEnd,
    required this.onReset,
    this.enabled = true,
  });

  final String label;
  final double value;
  final ValueChanged<double> onChanged;
  final VoidCallback onChangeEnd;
  final VoidCallback onReset;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        SizedBox(
          width: 40,
          child: Text(
            label,
            style: TextStyle(
              color: scheme.onSurface,
              fontSize: AppType.caption,
              fontWeight: AppType.weightMedium,
            ),
          ),
        ),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
              thumbShape: const RoundSliderThumbShape(
                enabledThumbRadius: 7,
                disabledThumbRadius: 5,
              ),
            ),
            child: Slider(
              min: -12,
              max: 12,
              divisions: 48,
              value: value.clamp(-12.0, 12.0).toDouble(),
              label: formatEqGain(value),
              onChanged: enabled ? onChanged : null,
              onChangeEnd: enabled ? (_) => onChangeEnd() : null,
            ),
          ),
        ),
        SizedBox(
          width: 60,
          child: Text(
            formatEqGain(value),
            textAlign: TextAlign.end,
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: AppType.caption,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
        IconButton(
          onPressed: enabled && value.abs() > 0.01 ? onReset : null,
          tooltip: '归零',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Symbols.restart_alt, size: 18),
        ),
      ],
    );
  }
}

/// 十段频段条，点格选中。
class BandStrip extends StatelessWidget {
  const BandStrip({
    super.key,
    required this.gains,
    required this.selected,
    required this.onSelected,
  });

  final List<double> gains;
  final int selected;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        for (var i = 0; i < eqBandCount; i++)
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 1),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => onSelected(i),
                child: AnimatedContainer(
                  duration: MotionDuration.fast,
                  curve: MotionCurve.standard,
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  decoration: BoxDecoration(
                    color: i == selected
                        ? scheme.secondaryContainer
                        : Colors.transparent,
                    borderRadius: AppRadius.xsCircular,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          eqBandLabels[i],
                          style: TextStyle(
                            color: i == selected
                                ? scheme.onSecondaryContainer
                                : scheme.onSurfaceVariant,
                            fontSize: AppType.microlabel,
                          ),
                        ),
                      ),
                      const SizedBox(height: 2),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          gains.length > i
                              ? gains[i].toStringAsFixed(1)
                              : '0.0',
                          style: TextStyle(
                            color: i == selected
                                ? scheme.onSecondaryContainer
                                : gains.length > i && gains[i].abs() > 0.01
                                ? scheme.onSurface
                                : scheme.onSurfaceVariant,
                            fontSize: AppType.caption,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            fontWeight: i == selected
                                ? AppType.weightSemibold
                                : AppType.weightRegular,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// 一组等宽数值标签，用于页头摘要。
class SoundStatText extends StatelessWidget {
  const SoundStatText(this.text, {super.key, this.emphasized = false});

  final String text;
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Text(
      text,
      style: TextStyle(
        color: emphasized ? scheme.onSurface : scheme.onSurfaceVariant,
        fontSize: AppType.microlabel,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  }
}
