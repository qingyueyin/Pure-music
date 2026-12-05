import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:pure_music/component/motion.dart';
import 'package:pure_music/core/design_tokens.dart';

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
    (icon: Symbols.speaker, label: '设备'),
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
