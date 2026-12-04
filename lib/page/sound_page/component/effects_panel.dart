import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:pure_music/core/audio_dsp_settings.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/page/sound_page/component/sound_sections.dart';

/// 专业模式 - 音效。纯展示，状态与落盘由声音页负责。
class SoundEffectsPanel extends StatelessWidget {
  const SoundEffectsPanel({
    super.key,
    required this.effects,
    required this.onChanged,
    required this.onCommit,
    required this.onReset,
    this.busy = false,
  });

  final AudioDspSettings effects;
  final ValueChanged<AudioDspSettings> onChanged;
  final VoidCallback onCommit;
  final VoidCallback onReset;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final active = effects.enabled;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(14, 6, 8, 6),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
            borderRadius: AppRadius.mdCircular,
          ),
          child: Row(
            children: [
              Icon(
                Symbols.tune,
                size: 18,
                color: active ? scheme.primary : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '音效处理',
                      style: TextStyle(
                        color: scheme.onSurface,
                        fontSize: AppType.caption,
                        fontWeight: AppType.weightMedium,
                      ),
                    ),
                    Text(
                      active ? '滤波、染色与峰值限制已参与输出' : '当前关闭，调整参数不会生效',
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
              IconButton(
                onPressed: busy || (effects.isNeutral && !effects.enabled)
                    ? null
                    : onReset,
                tooltip: '恢复默认音效',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Symbols.restart_alt, size: 18),
              ),
              Switch(
                value: active,
                onChanged: busy
                    ? null
                    : (value) {
                        onChanged(effects.copyWith(enabled: value));
                        onCommit();
                      },
              ),
            ],
          ),
        ),
        Opacity(
          opacity: active ? 1 : 0.5,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SoundSection(
                title: '滤波',
                child: Column(
                  children: [
                    _FrequencySlider(
                      label: '高通',
                      value: effects.highPassHz,
                      min: dspHighPassMinHz,
                      max: math.min(
                        dspHighPassMaxHz,
                        effects.lowPassHz - dspMinimumPassBandGapHz,
                      ),
                      enabled: !busy,
                      onChanged: (value) =>
                          onChanged(effects.copyWith(highPassHz: value)),
                      onCommit: onCommit,
                    ),
                    _FrequencySlider(
                      label: '低通',
                      value: effects.lowPassHz,
                      min: math.max(
                        dspLowPassMinHz,
                        effects.highPassHz + dspMinimumPassBandGapHz,
                      ),
                      max: dspLowPassMaxHz,
                      enabled: !busy,
                      onChanged: (value) =>
                          onChanged(effects.copyWith(lowPassHz: value)),
                      onCommit: onCommit,
                    ),
                  ],
                ),
              ),
              SoundSection(
                title: '音色',
                child: Column(
                  children: [
                    _PercentSlider(
                      label: '驱动',
                      value: effects.drive,
                      enabled: !busy,
                      onChanged: (value) =>
                          onChanged(effects.copyWith(drive: value)),
                      onCommit: onCommit,
                    ),
                    _PercentSlider(
                      label: '混响',
                      value: effects.reverb,
                      enabled: !busy,
                      onChanged: (value) =>
                          onChanged(effects.copyWith(reverb: value)),
                      onCommit: onCommit,
                    ),
                    _PercentSlider(
                      label: '冲量',
                      value: effects.punch,
                      enabled: !busy,
                      onChanged: (value) =>
                          onChanged(effects.copyWith(punch: value)),
                      onCommit: onCommit,
                    ),
                  ],
                ),
              ),
              SoundSection(
                title: '保护',
                trailing: Text(
                  '${effects.limiterCeilingDb.toStringAsFixed(1)} dB',
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: AppType.microlabel,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Text(
                          '峰值限制器',
                          style: TextStyle(
                            color: scheme.onSurface,
                            fontSize: AppType.caption,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            effects.limiterEnabled ? '已开启' : '已关闭',
                            style: TextStyle(
                              color: scheme.onSurfaceVariant,
                              fontSize: AppType.microlabel,
                            ),
                          ),
                        ),
                        Switch(
                          value: effects.limiterEnabled,
                          onChanged: busy
                              ? null
                              : (value) {
                                  onChanged(
                                    effects.copyWith(limiterEnabled: value),
                                  );
                                  onCommit();
                                },
                        ),
                      ],
                    ),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        '限制输出峰值不超过上限，避免削波失真。',
                        style: TextStyle(
                          color: scheme.onSurfaceVariant,
                          fontSize: AppType.microlabel,
                        ),
                      ),
                    ),
                    if (effects.limiterEnabled)
                      _CeilingSlider(
                        value: effects.limiterCeilingDb,
                        enabled: !busy,
                        onChanged: (value) => onChanged(
                          effects.copyWith(limiterCeilingDb: value),
                        ),
                        onCommit: onCommit,
                      ),
                  ],
                ),
              ),
              const SizedBox(height: Spacing.xl),
              Row(
                children: [
                  Icon(Symbols.info, size: 14, color: scheme.onSurfaceVariant),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '处理顺序：EQ → 滤波 → 染色 → 压缩 → 输出 → 峰值限制器',
                      style: TextStyle(
                        color: scheme.onSurfaceVariant,
                        fontSize: AppType.microlabel,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _FrequencySlider extends StatelessWidget {
  const _FrequencySlider({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    required this.onCommit,
    this.enabled = true,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final ValueChanged<double> onChanged;
  final VoidCallback onCommit;
  final bool enabled;

  double get _ratio => max / min;

  double _toPosition(double hz) {
    final clamped = hz.clamp(min, max).toDouble();
    return math.log(clamped / min) / math.log(_ratio);
  }

  double _toFrequency(double position) {
    return min * math.pow(_ratio, position.clamp(0.0, 1.0));
  }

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
            ),
          ),
        ),
        Expanded(
          child: Slider(
            min: 0,
            max: 1,
            value: _toPosition(value),
            onChanged: enabled
                ? (position) => onChanged(_toFrequency(position))
                : null,
            onChangeEnd: enabled ? (_) => onCommit() : null,
          ),
        ),
        SizedBox(
          width: 66,
          child: Text(
            formatEqFrequency(value),
            textAlign: TextAlign.end,
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: AppType.caption,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }
}

class _PercentSlider extends StatelessWidget {
  const _PercentSlider({
    required this.label,
    required this.value,
    required this.onChanged,
    required this.onCommit,
    this.enabled = true,
  });

  final String label;
  final double value;
  final ValueChanged<double> onChanged;
  final VoidCallback onCommit;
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
            ),
          ),
        ),
        Expanded(
          child: Slider(
            min: 0,
            max: 1,
            value: value.clamp(0.0, 1.0).toDouble(),
            onChanged: enabled ? onChanged : null,
            onChangeEnd: enabled ? (_) => onCommit() : null,
          ),
        ),
        SizedBox(
          width: 66,
          child: Text(
            '${(value * 100).round()}%',
            textAlign: TextAlign.end,
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: AppType.caption,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }
}

class _CeilingSlider extends StatelessWidget {
  const _CeilingSlider({
    required this.value,
    required this.onChanged,
    required this.onCommit,
    this.enabled = true,
  });

  final double value;
  final ValueChanged<double> onChanged;
  final VoidCallback onCommit;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        SizedBox(
          width: 40,
          child: Text(
            '上限',
            style: TextStyle(
              color: scheme.onSurface,
              fontSize: AppType.caption,
            ),
          ),
        ),
        Expanded(
          child: Slider(
            min: -12,
            max: -0.1,
            value: value.clamp(-12.0, -0.1).toDouble(),
            onChanged: enabled ? onChanged : null,
            onChangeEnd: enabled ? (_) => onCommit() : null,
          ),
        ),
        SizedBox(
          width: 66,
          child: Text(
            '${value.toStringAsFixed(1)} dB',
            textAlign: TextAlign.end,
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: AppType.caption,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }
}
