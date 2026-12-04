import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/page/sound_page/component/sound_sections.dart';

/// 专业模式 - 设备档案。
class SoundDevicesPanel extends StatelessWidget {
  const SoundDevicesPanel({
    super.key,
    required this.exclusive,
    required this.hasProfile,
    required this.outputDeviceLabel,
    required this.outputDeviceSystemName,
    required this.outputDeviceNote,
    required this.autoSwitchOutputDevice,
    required this.activeKey,
    required this.profiles,
    required this.currentAutoSwitch,
    required this.onPickOutputDevice,
    required this.onAutoSwitchOutputDeviceChanged,
    required this.onRemember,
    required this.onApplyAll,
    required this.onForgetCurrent,
    required this.onCurrentAutoSwitchChanged,
    required this.onAutoSwitchChanged,
    required this.onEditDevice,
    required this.onForget,
    required this.onClearAll,
  });

  final bool exclusive;
  final bool hasProfile;
  final String outputDeviceLabel;
  final String outputDeviceSystemName;
  final String outputDeviceNote;
  final bool autoSwitchOutputDevice;
  final String activeKey;
  final List<MapEntry<String, DeviceAudioProfile>> profiles;
  final bool currentAutoSwitch;
  final VoidCallback onPickOutputDevice;
  final ValueChanged<bool> onAutoSwitchOutputDeviceChanged;
  final VoidCallback onRemember;
  final VoidCallback onApplyAll;
  final VoidCallback onForgetCurrent;
  final ValueChanged<bool> onCurrentAutoSwitchChanged;
  final void Function(String key, bool value) onAutoSwitchChanged;
  final ValueChanged<String> onEditDevice;
  final ValueChanged<String> onForget;
  final VoidCallback onClearAll;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SoundSection(
          title: '输出设备',
          first: true,
          trailing: SoundStatText(exclusive ? 'WASAPI 独占' : '共享输出'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          outputDeviceLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: scheme.onSurface,
                            fontSize: AppType.body,
                            fontWeight: AppType.weightMedium,
                          ),
                        ),
                        if (outputDeviceSystemName.isNotEmpty &&
                            outputDeviceSystemName != outputDeviceLabel)
                          Text(
                            outputDeviceSystemName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: scheme.onSurfaceVariant,
                              fontSize: AppType.microlabel,
                            ),
                          ),
                        if (outputDeviceNote.isNotEmpty)
                          Text(
                            outputDeviceNote,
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
                  const SizedBox(width: 12),
                  if (!exclusive && hasProfile)
                    TextButton(
                      onPressed: () => onEditDevice(activeKey),
                      child: const Text('编辑'),
                    ),
                  TextButton(
                    onPressed: onPickOutputDevice,
                    child: const Text('选择'),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Divider(
                height: 1,
                color: scheme.onSurface.withValues(alpha: 0.06),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '自动切换输出设备',
                          style: TextStyle(
                            color: scheme.onSurface,
                            fontSize: AppType.caption,
                          ),
                        ),
                        Text(
                          exclusive
                              ? '独占模式下不自动切换'
                              : autoSwitchOutputDevice
                              ? '已记忆设备接入时自动切到它；关闭后只按当前选择输出'
                              : '设备接入时保持当前输出',
                          style: TextStyle(
                            color: scheme.onSurfaceVariant,
                            fontSize: AppType.microlabel,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: autoSwitchOutputDevice,
                    onChanged: exclusive
                        ? null
                        : onAutoSwitchOutputDeviceChanged,
                  ),
                ],
              ),
            ],
          ),
        ),
        SoundSection(
          title: '本设备音效',
          trailing: SoundStatText(hasProfile ? '已记忆' : '未记忆'),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.tonalIcon(
                onPressed: exclusive ? null : onRemember,
                icon: const Icon(Symbols.bookmark_add, size: 18),
                label: const Text('记住当前设置'),
              ),
              OutlinedButton.icon(
                onPressed: exclusive || !hasProfile ? null : onApplyAll,
                icon: const Icon(Symbols.sync, size: 18),
                label: const Text('应用到所有设备'),
              ),
              TextButton.icon(
                onPressed: exclusive || !hasProfile ? null : onForgetCurrent,
                icon: const Icon(Symbols.delete_outline, size: 18),
                label: const Text('忘记本设备'),
              ),
              if (!exclusive && hasProfile)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '接入时自动切换',
                      style: TextStyle(
                        color: scheme.onSurfaceVariant,
                        fontSize: AppType.microlabel,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Switch(
                      value: currentAutoSwitch,
                      onChanged: onCurrentAutoSwitchChanged,
                    ),
                  ],
                ),
            ],
          ),
        ),
        SoundSection(
          title: '已记忆的设备',
          trailing: profiles.isEmpty
              ? null
              : TextButton(
                  onPressed: onClearAll,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: scheme.error,
                  ),
                  child: const Text('清空全部'),
                ),
          child: profiles.isEmpty
              ? Text(
                  '还没有设备配置。调整 EQ 或音效后会自动保存到当前设备。',
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: AppType.caption,
                  ),
                )
              : Column(
                  children: [
                    for (final entry in profiles)
                      _profileRow(context, entry, entry.key == activeKey),
                  ],
                ),
        ),
        const SizedBox(height: Spacing.xl),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Symbols.info, size: 14, color: scheme.onSurfaceVariant),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '共享模式下同名同驱动的设备共用一份配置；独占模式使用端点 ID，各占一份。',
                style: TextStyle(
                  color: scheme.onSurfaceVariant,
                  fontSize: AppType.microlabel,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _profileRow(
    BuildContext context,
    MapEntry<String, DeviceAudioProfile> entry,
    bool active,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final profile = entry.value;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(14, 8, 6, 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.28),
        borderRadius: AppRadius.mdCircular,
      ),
      child: Row(
        children: [
          Icon(
            Symbols.speaker,
            size: 18,
            color: active ? scheme.primary : scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        _profileDisplayName(
                          profile.alias.isNotEmpty
                              ? profile.alias
                              : profile.deviceName,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: scheme.onSurface,
                          fontSize: AppType.caption,
                          fontWeight: active
                              ? AppType.weightSemibold
                              : AppType.weightRegular,
                        ),
                      ),
                    ),
                    if (active) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          '当前',
                          style: TextStyle(
                            color: scheme.primary,
                            fontSize: AppType.microlabel,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                Text(
                  _profileSubtitle(profile),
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
          Tooltip(
            message: '接入时自动切换',
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '自动切换',
                  style: TextStyle(
                    color: scheme.onSurfaceVariant,
                    fontSize: AppType.microlabel,
                  ),
                ),
                Switch(
                  value: profile.autoSwitch,
                  onChanged: (value) => onAutoSwitchChanged(entry.key, value),
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: () => onEditDevice(entry.key),
            tooltip: '名称与备注',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Symbols.edit, size: 18),
          ),
          IconButton(
            onPressed: () => onForget(entry.key),
            tooltip: '忘记',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Symbols.close, size: 18),
          ),
        ],
      ),
    );
  }

  /// 驱动把系统默认设备命名为 Default，展示时与页头保持一致。
  static String _profileDisplayName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return '未命名设备';
    if (trimmed.toLowerCase() == 'default') return '系统默认设备';
    return trimmed;
  }

  /// 备注和最近使用时间合成一行；有别名时把系统原名一起带上。
  static String _profileSubtitle(DeviceAudioProfile profile) {
    final parts = <String>[
      if (profile.alias.isNotEmpty) _profileDisplayName(profile.deviceName),
      if (profile.note.isNotEmpty) profile.note,
      _formatUpdatedAt(profile.updatedAtMs),
    ];
    return parts.join(' · ');
  }

  static String _formatUpdatedAt(int ms) {
    if (ms <= 0) return '尚未使用';
    final time = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final date = DateTime(time.year, time.month, time.day);
    final today = DateTime(now.year, now.month, now.day);
    final days = today.difference(date).inDays;
    final clock =
        '${time.hour.toString().padLeft(2, '0')}:'
        '${time.minute.toString().padLeft(2, '0')}';
    if (days == 0) return '今天 $clock 使用';
    if (days == 1) return '昨天 $clock 使用';
    return '${time.year}-${time.month.toString().padLeft(2, '0')}-'
        '${time.day.toString().padLeft(2, '0')} 使用';
  }
}
