import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:pure_music/component/settings_tile.dart';
import 'package:pure_music/core/paths.dart' as app_paths;
import 'package:pure_music/core/preference.dart';

/// 声音页设备档案的入口。
class AudioOutputSettingsPanel extends StatelessWidget {
  const AudioOutputSettingsPanel({super.key});

  @override
  Widget build(BuildContext context) {
    final count =
        AppPreference.instance.playbackPref.deviceAudioProfiles.length;
    return SettingsTile(
      description: '设备音效配置',
      subtitle: count == 0 ? '使用过的设备会自动记忆，在声音页统一管理' : '$count 台设备，在声音页统一管理',
      action: TextButton(
        onPressed: () => context.push('${app_paths.SOUND_PAGE}?tab=devices'),
        child: const Text('管理'),
      ),
    );
  }
}
