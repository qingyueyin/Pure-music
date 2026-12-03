import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:pure_music/component/settings_tile.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/paths.dart' as app_paths;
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
    // WASAPI 列表里的默认设备是真实设备，保持原选择。
    if (!_exclusive &&
        _selected.isNotEmpty &&
        _selected == _service.defaultSharedDeviceKey) {
      _selected = '';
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

  void _openSoundDevices() {
    context.push('${app_paths.SOUND_PAGE}?tab=devices');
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
          description: '设备音效配置',
          subtitle: _profileCount == 0
              ? '使用过的设备会自动记忆，可单独关闭自动切换'
              : '$_profileCount 台设备，在声音页统一管理',
          action: TextButton(
            onPressed: _openSoundDevices,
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
