import 'dart:async';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:pure_music/component/danger_confirm_dialog.dart';
import 'package:pure_music/component/settings_tile.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/native/bass/bass_player.dart';
import 'package:pure_music/play_service/play_service.dart';

/// 输出设备选择。共享和 WASAPI 独占模式分别保存设备 key。
class AudioOutputSettingsPanel extends StatefulWidget {
  const AudioOutputSettingsPanel({super.key});

  @override
  State<AudioOutputSettingsPanel> createState() =>
      _AudioOutputSettingsPanelState();
}

class _AudioOutputSettingsPanelState extends State<AudioOutputSettingsPanel> {
  late final PlaybackService _service;
  late final ValueNotifier<bool> _exclusiveMode;
  late final ValueNotifier<int> _deviceRevision;
  var _exclusive = false;
  var _autoSwitch = true;
  String _selected = '';
  List<AudioOutputDevice> _devices = const [];

  @override
  void initState() {
    super.initState();
    _service = PlayService.instance.playbackService;
    _exclusiveMode = _service.wasapiExclusive;
    _deviceRevision = _service.outputDeviceRevision;
    _exclusive = _exclusiveMode.value;
    _autoSwitch = AppPreference.instance.playbackPref.autoSwitchOutputDevice;
    _selected = _currentKey;
    _exclusiveMode.addListener(_onModeChanged);
    _deviceRevision.addListener(_onDevicesChanged);
    _reload();
  }

  @override
  void dispose() {
    _exclusiveMode.removeListener(_onModeChanged);
    _deviceRevision.removeListener(_onDevicesChanged);
    super.dispose();
  }

  String get _currentKey => _exclusive
      ? AppPreference.instance.playbackPref.wasapiOutputDevice
      : AppPreference.instance.playbackPref.sharedOutputDevice;

  void _onModeChanged() {
    if (!mounted) return;
    setState(() {
      _exclusive = _exclusiveMode.value;
      _selected = _currentKey;
      _reload();
    });
  }

  void _onDevicesChanged() {
    if (!mounted) return;
    setState(() {
      _selected = _currentKey;
      _reload();
    });
  }

  void _reload() {
    try {
      _devices = _service.listOutputDevices(exclusive: _exclusive);
    } catch (error, trace) {
      log.settings.warn('legacy', '枚举输出设备失败', error: error, stackTrace: trace);
      _devices = const [];
    }
    // 旧配置可能存的是 BASS 自带的 Default 条目，等同于“系统默认设备”。
    if (_selected.isNotEmpty) {
      final defaultKey = _exclusive
          ? _service.defaultWasapiDeviceKey
          : _service.defaultSharedDeviceKey;
      if (_selected == defaultKey) _selected = '';
    }
  }

  String get _subtitle {
    if (_selected.isEmpty) return '系统默认设备';
    final found = _devices
        .where((device) => device.key == _selected)
        .firstOrNull;
    return found == null ? '设备不可用，将使用系统默认' : found.name;
  }

  Future<void> _pick() async {
    _reload();
    final pick = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('选择输出设备'),
        children: [
          _DeviceOption(
            label: '系统默认设备',
            selected: _selected.isEmpty,
            onTap: () => Navigator.pop(context, ''),
          ),
          for (final device in _devices)
            _DeviceOption(
              label: device.name.isEmpty ? '未命名设备' : device.name,
              note: _deviceNote(device),
              selected: _selected == device.key,
              onTap: () => Navigator.pop(context, device.key),
            ),
          if (_devices.isEmpty)
            const Padding(
              padding: EdgeInsets.fromLTRB(24, 8, 24, 16),
              child: Text(
                '没有读到可用设备。请确认音频驱动正常；独占模式下列表会改用 WASAPI 设备。',
                style: TextStyle(fontSize: AppType.caption),
              ),
            ),
        ],
      ),
    );
    if (pick == null || !mounted) return;
    await _service.setOutputDevice(pick);
    if (!mounted) return;
    setState(() => _selected = _currentKey);
  }

  String? _deviceNote(AudioOutputDevice device) {
    final notes = <String>[];
    if (!_exclusive &&
        AppPreference.instance.playbackPref.deviceAudioProfiles.containsKey(
          device.key,
        )) {
      notes.add('已记忆 EQ');
    }
    return notes.isEmpty ? null : notes.join(' · ');
  }

  int get _profileCount =>
      AppPreference.instance.playbackPref.deviceAudioProfiles.length;

  Future<void> _manageProfiles() async {
    await showDialog<void>(
      context: context,
      builder: (context) => _DeviceAudioProfilesDialog(service: _service),
    );
    if (!mounted) return;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsTile(
          description: '输出设备',
          subtitle: _subtitle,
          action: TextButton(onPressed: _pick, child: const Text('选择')),
        ),
        const SizedBox(height: 16.0),
        SettingsTile(
          description: '自动切换输出设备',
          subtitle: _exclusive
              ? '独占模式下不自动切换'
              : _autoSwitch
              ? '已记忆设备接入时自动切到它；关闭后只按当前选择输出'
              : '设备接入时保持当前输出',
          action: Switch(
            value: _autoSwitch,
            onChanged: (value) {
              setState(() => _autoSwitch = value);
              AppPreference.instance.playbackPref.autoSwitchOutputDevice =
                  value;
              AppPreference.instance.save();
            },
          ),
        ),
        const SizedBox(height: 16.0),
        SettingsTile(
          description: '已记忆的设备',
          subtitle: _profileCount == 0
              ? '使用过的设备会自动记忆'
              : '$_profileCount 台设备，可单独关闭自动切换',
          action: TextButton(
            onPressed: _profileCount == 0 ? null : _manageProfiles,
            child: const Text('管理'),
          ),
        ),
      ],
    );
  }
}

class _DeviceOption extends StatelessWidget {
  const _DeviceOption({
    required this.label,
    required this.selected,
    required this.onTap,
    this.note,
  });

  final String label;
  final String? note;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      title: Text(label),
      subtitle: note == null
          ? null
          : Text(note!, style: const TextStyle(fontSize: AppType.caption)),
      trailing: selected ? const Icon(Icons.check) : null,
      onTap: onTap,
    );
  }
}

String _lastUsedLabel(int updatedAtMs) {
  if (updatedAtMs <= 0) return '未记录使用时间';
  final time = DateTime.fromMillisecondsSinceEpoch(updatedAtMs);
  final diff = DateTime.now().difference(time);
  if (diff.inMinutes < 1) return '刚刚使用';
  if (diff.inHours < 1) return '${diff.inMinutes} 分钟前使用';
  if (diff.inDays < 1) return '${diff.inHours} 小时前使用';
  if (diff.inDays < 30) return '${diff.inDays} 天前使用';
  final month = time.month.toString().padLeft(2, '0');
  final day = time.day.toString().padLeft(2, '0');
  return '${time.year}-$month-$day 使用';
}

class _DeviceAudioProfilesDialog extends StatefulWidget {
  const _DeviceAudioProfilesDialog({required this.service});

  final PlaybackService service;

  @override
  State<_DeviceAudioProfilesDialog> createState() =>
      _DeviceAudioProfilesDialogState();
}

class _DeviceAudioProfilesDialogState
    extends State<_DeviceAudioProfilesDialog> {
  void _setAutoSwitch(String key, bool value) {
    if (!widget.service.setDeviceAutoSwitch(key, value)) return;
    unawaited(AppPreference.instance.save());
    setState(() {});
  }

  Future<void> _forget(String key, String name) async {
    final confirmed = await showDangerConfirmDialog(
      context: context,
      title: '忘记设备',
      message: '将删除“$name”的 EQ 和音效配置，下次接入时按当前设置重新记忆。',
      confirmLabel: '忘记',
    );
    if (!confirmed || !mounted) return;
    widget.service.forgetDeviceProfile(key);
    unawaited(AppPreference.instance.save());
    setState(() {});
  }

  Future<void> _clearAll() async {
    final count = widget.service.deviceAudioProfiles.length;
    if (count == 0) return;
    final confirmed = await showDangerConfirmDialog(
      context: context,
      title: '清空设备记忆',
      message: '将删除 $count 台设备的 EQ 和音效配置。当前设备会按现在的参数重新记忆。',
      confirmLabel: '清空',
    );
    if (!confirmed || !mounted) return;
    widget.service.clearDeviceProfiles();
    unawaited(AppPreference.instance.save());
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final profiles = widget.service.deviceAudioProfiles;
    final activeKey = widget.service.activeAudioProfileKey;
    return AlertDialog(
      title: const Text('已记忆的设备'),
      content: SizedBox(
        width: 480,
        child: profiles.isEmpty
            ? const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('还没有设备配置。调整 EQ 或音效后会自动保存到当前设备。'),
              )
            : ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 380),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: profiles.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, index) {
                    final entry = profiles[index];
                    final profile = entry.value;
                    final name = profile.deviceName.isEmpty
                        ? '未命名设备'
                        : profile.deviceName;
                    final isActive = entry.key == activeKey;
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Row(
                        children: [
                          Flexible(
                            child: Text(name, overflow: TextOverflow.ellipsis),
                          ),
                          if (isActive) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: scheme.primaryContainer,
                                borderRadius: AppRadius.xsCircular,
                              ),
                              child: Text(
                                '当前',
                                style: TextStyle(
                                  color: scheme.onPrimaryContainer,
                                  fontSize: AppType.microlabel,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      subtitle: Text(
                        _lastUsedLabel(profile.updatedAtMs),
                        style: const TextStyle(fontSize: AppType.caption),
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Tooltip(
                            message: '接入时自动切换输出',
                            child: Switch(
                              value: profile.autoSwitch,
                              onChanged: (value) =>
                                  _setAutoSwitch(entry.key, value),
                            ),
                          ),
                          IconButton(
                            onPressed: () => _forget(entry.key, name),
                            tooltip: '忘记此设备',
                            icon: const Icon(Symbols.delete_outline),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
      ),
      actions: [
        TextButton(
          onPressed: profiles.isEmpty ? null : _clearAll,
          child: const Text('清空全部'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
