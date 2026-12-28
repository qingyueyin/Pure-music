import 'package:file_picker/file_picker.dart';
import 'package:pure_music/core/app_fonts.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/desktop_lyric_colors.dart';
import 'package:pure_music/core/enums.dart';
import 'package:pure_music/core/list_action_state.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/setting_action_state.dart';
import 'package:pure_music/core/sleep_blocker.dart';
import 'package:pure_music/core/theme.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/core/window_lifecycle.dart';
import 'package:pure_music/core/zh_converter.dart';
import 'package:pure_music/core/hotkeys.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/lyric/lyric_source.dart';
import 'package:pure_music/lyric/lyric_tag_word_format.dart';
import 'package:pure_music/component/motion.dart';
import 'package:pure_music/component/settings_tile.dart';
import 'package:pure_music/component/stacked_list_view.dart'
    show SmoothScrollListView;
import 'package:pure_music/play_service/play_service.dart';
import 'package:pure_music/play_service/taskbar_thumbnail_service.dart';
import 'package:pure_music/play_service/desktop_lyric_service.dart';
import 'package:pure_music/page/now_playing_page/component/lyric_view_controls.dart';
import 'package:pure_music/page/page_scaffold.dart';
import 'package:pure_music/page/settings_page/artist_alias_editor.dart';
import 'package:pure_music/services/native/platform_service.dart';
import 'package:pure_music/page/settings_page/artist_no_split_editor.dart';
import 'package:pure_music/page/settings_page/artist_separator_editor.dart';
import 'package:pure_music/page/settings_page/settings_group_entry.dart';
import 'package:pure_music/page/settings_page/tabs/advanced_tab.dart';
import 'package:pure_music/page/settings_page/tabs/about_tab.dart';
import 'package:pure_music/page/settings_page/tabs/settings_section_header.dart';
import 'package:pure_music/page/settings_page/hotkey_settings.dart'
    show HotkeySettingsPanel, GlobalHotkeySettingsPanel;
import 'package:pure_music/page/settings_page/lastfm_settings.dart';
import 'package:pure_music/page/settings_page/backup_settings.dart';
import 'package:pure_music/page/settings_page/audio_output_settings.dart';
import 'package:pure_music/page/settings_page/other_settings.dart'
    show
        AudioEchoLogRecordControl,
        RememberPlaybackPositionControl,
        ReplayGainControl,
        SkipLeadingSilenceControl,
        MidiSoundfontControl,
        TransitionControl;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';
import 'package:path/path.dart' as path;
import 'package:pure_music/core/paths.dart' as app_paths;

class SettingsTabs extends StatefulWidget {
  const SettingsTabs({super.key});

  @override
  State<SettingsTabs> createState() => _SettingsTabsState();
}

class _SettingsTabsState extends State<SettingsTabs> {
  int _currentIndex = 0;

  static const _tabs = [
    _SettingsTab('外观', Symbols.palette),
    _SettingsTab('歌词', Symbols.lyrics),
    _SettingsTab('播放', Symbols.play_circle),
    _SettingsTab('桌面歌词', Symbols.desktop_windows),
    _SettingsTab('高级', Symbols.settings),
    _SettingsTab('关于', Symbols.info),
  ];

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8.0,
          runSpacing: 8.0,
          children: List.generate(_tabs.length, (i) {
            final selected = _currentIndex == i;
            final canSwitch = canSwitchTab(
              currentIndex: _currentIndex,
              targetIndex: i,
            );
            return _settingsTabButton(scheme, i, selected, canSwitch);
          }),
        ),
        const SizedBox(height: 24.0),
        Expanded(
          child: DirectionalTabView(
            index: _currentIndex,
            children: const [
              _AppearanceTabContent(),
              _LyricsTabContent(),
              _PlaybackTabContent(),
              _DesktopLyricTabContent(),
              AdvancedTabContent(),
              AboutTabContent(),
            ],
          ),
        ),
      ],
    );
  }

  Widget _settingsTabButton(
    ColorScheme scheme,
    int i,
    bool selected,
    bool canSwitch,
  ) {
    return OutlinedButton.icon(
      onPressed: canSwitch ? () => setState(() => _currentIndex = i) : null,
      icon: Icon(_tabs[i].icon, size: 18),
      label: Text(_tabs[i].label),
      style: ButtonStyle(
        foregroundColor: WidgetStatePropertyAll(
          selected ? scheme.onSecondaryContainer : scheme.onSurface,
        ),
        backgroundColor: WidgetStatePropertyAll(
          selected ? scheme.secondaryContainer : scheme.surfaceContainerHighest,
        ),
        side: WidgetStatePropertyAll(
          BorderSide(color: selected ? scheme.primary : scheme.outline),
        ),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: AppRadius.smCircular),
        ),
        padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        ),
      ),
    );
  }
}

class _SettingsTab {
  final String label;
  final IconData icon;
  const _SettingsTab(this.label, this.icon);
}

class _AppearanceTabContent extends StatelessWidget {
  const _AppearanceTabContent();

  @override
  Widget build(BuildContext context) {
    return const SmoothScrollListView(
      padding: EdgeInsets.only(bottom: 96.0, right: 20),
      children: [
        _GroupEntry(
          icon: Symbols.palette,
          title: '主题',
          subtitle: '明暗模式与主题色',
          groupId: 'appearance-theme',
        ),
        SizedBox(height: 8.0),
        _GroupEntry(
          icon: Symbols.wallpaper,
          title: '应用背景',
          subtitle: '窗口透明、背景图片、顶栏与侧栏材质',
          groupId: 'appearance-background',
        ),
        SizedBox(height: 8.0),
        _GroupEntry(
          icon: Symbols.view_agenda,
          title: '界面动效',
          subtitle: '列表滚动与页面过渡',
          groupId: 'appearance-list',
        ),
        SizedBox(height: 8.0),
        _GroupEntry(
          icon: Symbols.auto_awesome,
          title: '播放界面',
          subtitle: '播放页背景与配色',
          groupId: 'appearance-player',
        ),
      ],
    );
  }
}

class _ThemeOptionControl extends StatefulWidget {
  const _ThemeOptionControl();

  @override
  State<_ThemeOptionControl> createState() => _ThemeOptionControlState();
}

class _ThemeOptionControlState extends State<_ThemeOptionControl> {
  final settings = AppSettings.instance;
  Future<void> _setThemeOption(ThemeOption option) async {
    if (option == settings.themeOption) return;
    setState(() => settings.themeOption = option);
    ThemeProvider.instance.applyThemeOption(option);
    await settings.saveSettings();
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '明暗模式',
      action: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SegmentedButton<ThemeOption>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: ThemeOption.system, label: Text('跟随系统')),
              ButtonSegment(value: ThemeOption.light, label: Text('浅色模式')),
              ButtonSegment(value: ThemeOption.dark, label: Text('深色模式')),
            ],
            selected: {settings.themeOption},
            onSelectionChanged: (selected) => _setThemeOption(selected.first),
          ),
        ],
      ),
    );
  }
}

class _ThemeColorModeControl extends StatefulWidget {
  const _ThemeColorModeControl();

  @override
  State<_ThemeColorModeControl> createState() => _ThemeColorModeControlState();
}

class _ThemeColorModeControlState extends State<_ThemeColorModeControl> {
  final settings = AppSettings.instance;
  bool _updating = false;

  Future<void> _setColorMode(ThemeColorMode mode) async {
    if (_updating || mode == settings.themeColorMode) return;
    final previous = settings.themeColorMode;
    setState(() {
      _updating = true;
      settings.themeColorMode = mode;
    });
    ThemeProvider.instance.applyThemeColorMode(mode);
    try {
      if (!await settings.saveSettings()) {
        settings.themeColorMode = previous;
        ThemeProvider.instance.applyThemeColorMode(previous);
        if (mounted) {
          showTextOnSnackBar('配色设置保存失败', variant: ToastVariant.error);
        }
      }
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '配色方式',
      subtitle: settings.themeColorMode == ThemeColorMode.independent
          ? '灰底，主题色只作强调'
          : '用主题色生成整套颜色',
      action: SegmentedButton<ThemeColorMode>(
        showSelectedIcon: false,
        segments: const [
          ButtonSegment(value: ThemeColorMode.material3, label: Text('生成配色')),
          ButtonSegment(value: ThemeColorMode.independent, label: Text('直接强调')),
        ],
        selected: {settings.themeColorMode},
        onSelectionChanged: _updating
            ? null
            : (selected) => _setColorMode(selected.first),
      ),
    );
  }
}

class _AppBackgroundControl extends StatefulWidget {
  const _AppBackgroundControl();

  @override
  State<_AppBackgroundControl> createState() => _AppBackgroundControlState();
}

class _AppBackgroundControlState extends State<_AppBackgroundControl> {
  final settings = AppSettings.instance;
  bool _updating = false;
  double? _opacityBeforeDrag;
  double? _blurBeforeDrag;
  double? _windowOpacityBeforeDrag;
  double? _windowBlurBeforeDrag;

  Future<void> _setTransparent(bool value) async {
    if (_updating) return;
    setState(() => _updating = true);
    final previousTransparent = settings.appWindowTransparent;
    try {
      settings.appWindowTransparent = value;
      AppSettings.backgroundNotifier.rebuild();
      if (!await settings.saveSettings()) {
        settings.appWindowTransparent = previousTransparent;
        AppSettings.backgroundNotifier.rebuild();
        if (mounted) {
          setState(() {});
          showTextOnSnackBar('透明窗口设置保存失败', variant: ToastVariant.error);
        }
      }
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  Future<void> _pickImage() async {
    if (_updating) return;
    setState(() => _updating = true);
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        allowMultiple: false,
      );
      final selectedPath = result == null || result.files.isEmpty
          ? null
          : result.files.single.path;
      if (selectedPath == null || !mounted) return;

      final previousPath = settings.appBackgroundImagePath;
      settings.appBackgroundImagePath = selectedPath;
      AppSettings.backgroundNotifier.rebuild();
      setState(() {});
      if (!await settings.saveSettings()) {
        settings.appBackgroundImagePath = previousPath;
        AppSettings.backgroundNotifier.rebuild();
        if (mounted) {
          setState(() {});
          showTextOnSnackBar('背景图片保存失败', variant: ToastVariant.error);
        }
      }
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  Future<void> _clearImage() async {
    final previous = settings.appBackgroundImagePath;
    if (previous == null || _updating) return;
    setState(() => _updating = true);
    settings.appBackgroundImagePath = null;
    AppSettings.backgroundNotifier.rebuild();
    try {
      if (!await settings.saveSettings()) {
        settings.appBackgroundImagePath = previous;
        AppSettings.backgroundNotifier.rebuild();
        if (mounted) {
          showTextOnSnackBar('背景设置保存失败', variant: ToastVariant.error);
        }
      }
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  void _setOpacity(double value) {
    if (_updating) return;
    _opacityBeforeDrag ??= settings.appBackgroundImageOpacity;
    setState(() => settings.appBackgroundImageOpacity = value);
    AppSettings.backgroundNotifier.rebuild();
  }

  Future<void> _saveOpacity(double value) async {
    final previous = _opacityBeforeDrag;
    _opacityBeforeDrag = null;
    if (previous == null) return;
    setState(() => _updating = true);
    try {
      if (await settings.saveSettings()) return;
      settings.appBackgroundImageOpacity = previous;
      AppSettings.backgroundNotifier.rebuild();
      if (mounted) {
        showTextOnSnackBar('背景强度保存失败', variant: ToastVariant.error);
      }
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  void _setBlur(double value) {
    if (_updating) return;
    _blurBeforeDrag ??= settings.appBackgroundImageBlur;
    setState(() => settings.appBackgroundImageBlur = value);
    AppSettings.backgroundNotifier.rebuild();
  }

  Future<void> _saveBlur(double value) async {
    final previous = _blurBeforeDrag;
    _blurBeforeDrag = null;
    if (previous == null) return;
    setState(() => _updating = true);
    try {
      if (await settings.saveSettings()) return;
      settings.appBackgroundImageBlur = previous;
      AppSettings.backgroundNotifier.rebuild();
      if (mounted) {
        showTextOnSnackBar('背景模糊保存失败', variant: ToastVariant.error);
      }
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  void _setWindowOpacity(double value) {
    if (_updating) return;
    _windowOpacityBeforeDrag ??= settings.appWindowOpacity;
    setState(() => settings.appWindowOpacity = value);
    AppSettings.backgroundNotifier.rebuild();
  }

  Future<void> _saveWindowOpacity(double value) async {
    final previous = _windowOpacityBeforeDrag;
    _windowOpacityBeforeDrag = null;
    if (previous == null) return;
    setState(() => _updating = true);
    try {
      if (await settings.saveSettings()) return;
      settings.appWindowOpacity = previous;
      AppSettings.backgroundNotifier.rebuild();
      if (mounted) {
        setState(() {});
        showTextOnSnackBar('透明度保存失败', variant: ToastVariant.error);
      }
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  void _setWindowBlur(double value) {
    if (_updating) return;
    _windowBlurBeforeDrag ??= settings.appWindowBlur;
    setState(() => settings.appWindowBlur = value);
    AppSettings.backgroundNotifier.rebuild();
  }

  Future<void> _saveWindowBlur(double value) async {
    final previous = _windowBlurBeforeDrag;
    _windowBlurBeforeDrag = null;
    if (previous == null) return;
    setState(() => _updating = true);
    try {
      if (await settings.saveSettings()) return;
      settings.appWindowBlur = previous;
      AppSettings.backgroundNotifier.rebuild();
      if (mounted) {
        setState(() {});
        showTextOnSnackBar('模糊度保存失败', variant: ToastVariant.error);
      }
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final imagePath = settings.appBackgroundImagePath;
    final transparent = settings.appWindowTransparent;
    return Column(
      children: [
        SettingsTile(
          description: '窗口背景',
          subtitle: transparent ? '透明' : '不透明',
          action: SegmentedButton<bool>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: false, label: Text('不透明')),
              ButtonSegment(value: true, label: Text('透明')),
            ],
            selected: {transparent},
            onSelectionChanged: _updating
                ? null
                : (selected) => _setTransparent(selected.first),
          ),
        ),
        const SizedBox(height: 16),
        SettingsTile(
          description: '背景图片',
          subtitle: imagePath == null ? '未设置，使用主题背景' : path.basename(imagePath),
          action: _backgroundImageActions(imagePath, transparent),
        ),
        if (transparent) ..._windowTransparentSliders(),
        if (imagePath != null && !transparent) ..._imageSliders(),
      ],
    );
  }

  List<Widget> _windowTransparentSliders() {
    final opacityPct = '${(settings.appWindowOpacity * 100).round()}%';
    final blurLabel = settings.appWindowBlur == 0
        ? '不模糊'
        : '${settings.appWindowBlur.round()}';
    return [
      const SizedBox(height: 16),
      _backgroundSliderTile(
        description: '透明度',
        subtitle: opacityPct,
        value: settings.appWindowOpacity,
        min: 0.1,
        max: 1.0,
        divisions: 18,
        label: opacityPct,
        onChanged: _updating ? null : _setWindowOpacity,
        onChangeEnd: _updating ? null : _saveWindowOpacity,
      ),
      const SizedBox(height: 16),
      _backgroundSliderTile(
        description: '模糊度',
        subtitle: blurLabel,
        value: settings.appWindowBlur,
        min: 0,
        max: 30,
        divisions: 15,
        label: blurLabel,
        onChanged: _updating ? null : _setWindowBlur,
        onChangeEnd: _updating ? null : _saveWindowBlur,
      ),
    ];
  }

  List<Widget> _imageSliders() {
    final opacityPct = '${(settings.appBackgroundImageOpacity * 100).round()}%';
    final blurLabel = settings.appBackgroundImageBlur == 0
        ? '不模糊'
        : '${settings.appBackgroundImageBlur.round()}';
    return [
      const SizedBox(height: 16),
      _backgroundSliderTile(
        description: '背景强度',
        subtitle: opacityPct,
        value: settings.appBackgroundImageOpacity,
        min: 0.1,
        max: 0.6,
        divisions: 10,
        label: opacityPct,
        onChanged: _updating ? null : _setOpacity,
        onChangeEnd: _updating ? null : _saveOpacity,
      ),
      const SizedBox(height: 16),
      _backgroundSliderTile(
        description: '背景模糊',
        subtitle: blurLabel,
        value: settings.appBackgroundImageBlur,
        min: 0,
        max: 30,
        divisions: 15,
        label: blurLabel,
        onChanged: _updating ? null : _setBlur,
        onChangeEnd: _updating ? null : _saveBlur,
      ),
    ];
  }

  Widget _backgroundImageActions(String? imagePath, bool transparent) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          tooltip: '选择背景图片',
          onPressed: _updating || transparent ? null : _pickImage,
          icon: _updating
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Symbols.wallpaper),
        ),
        IconButton(
          tooltip: '恢复默认背景',
          onPressed: imagePath == null || _updating || transparent
              ? null
              : _clearImage,
          icon: const Icon(Symbols.restart_alt),
        ),
      ],
    );
  }

  Widget _backgroundSliderTile({
    required String description,
    required String subtitle,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required String label,
    required ValueChanged<double>? onChanged,
    required ValueChanged<double>? onChangeEnd,
  }) {
    return SettingsTile(
      description: description,
      subtitle: subtitle,
      action: SizedBox(
        width: 160,
        child: Slider(
          value: value,
          min: min,
          max: max,
          divisions: divisions,
          label: label,
          onChanged: onChanged,
          onChangeEnd: onChangeEnd,
        ),
      ),
    );
  }
}

enum _ChromeSurface { titleBar, sidebar }

class _ChromeFrostedSwitch extends StatefulWidget {
  const _ChromeFrostedSwitch({required this.surface});

  final _ChromeSurface surface;

  @override
  State<_ChromeFrostedSwitch> createState() => _ChromeFrostedSwitchState();
}

class _ChromeFrostedSwitchState extends State<_ChromeFrostedSwitch> {
  final settings = AppSettings.instance;
  bool _updating = false;

  bool get _value => switch (widget.surface) {
    _ChromeSurface.titleBar => settings.enableTitleBarFrostedGlass,
    _ChromeSurface.sidebar => settings.enableSidebarFrostedGlass,
  };

  String get _description => switch (widget.surface) {
    _ChromeSurface.titleBar => '顶栏毛玻璃',
    _ChromeSurface.sidebar => '侧栏毛玻璃',
  };

  String get _subtitle => switch (widget.surface) {
    _ChromeSurface.titleBar => '关闭时使用 MD3 实心顶栏',
    _ChromeSurface.sidebar => '关闭时使用 MD3 实心侧栏',
  };

  void _setValue(bool value) {
    switch (widget.surface) {
      case _ChromeSurface.titleBar:
        settings.enableTitleBarFrostedGlass = value;
      case _ChromeSurface.sidebar:
        settings.enableSidebarFrostedGlass = value;
    }
  }

  Future<void> _setEnabled(bool value) async {
    if (_updating || value == _value) return;
    final previous = _value;
    setState(() {
      _updating = true;
      _setValue(value);
    });
    AppSettings.backgroundNotifier.rebuild();
    try {
      if (await settings.saveSettings()) return;
      _setValue(previous);
      AppSettings.backgroundNotifier.rebuild();
      if (mounted) {
        setState(() {});
        showTextOnSnackBar('材质设置保存失败', variant: ToastVariant.error);
      }
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: _description,
      subtitle: _subtitle,
      action: Switch(value: _value, onChanged: _updating ? null : _setEnabled),
    );
  }
}

class _MonetProgressBarSwitch extends StatefulWidget {
  const _MonetProgressBarSwitch();

  @override
  State<_MonetProgressBarSwitch> createState() =>
      _MonetProgressBarSwitchState();
}

class _MonetProgressBarSwitchState extends State<_MonetProgressBarSwitch> {
  final settings = AppSettings.instance;

  Future<void> _setEnabled(bool value) async {
    setState(() => settings.useMaterialYouForProgressBar = value);
    AppSettings.rebuildNotifier.rebuild();
    await settings.saveSettings();
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '主题色进度条',
      subtitle: '进度条使用主题色',
      action: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Switch(
            value: settings.useMaterialYouForProgressBar,
            onChanged: _setEnabled,
          ),
        ],
      ),
    );
  }
}

enum _MotionEffect {
  stackedScroll,
  contentTransition,
  nowPlayingOpen,
  interactiveSurface,
  coverPointerSheen,
  detailHeaderCollapse,
  dataTransition,
}

class _MotionEffectSwitch extends StatefulWidget {
  const _MotionEffectSwitch({required this.effect});

  final _MotionEffect effect;

  @override
  State<_MotionEffectSwitch> createState() => _MotionEffectSwitchState();
}

class _MotionEffectSwitchState extends State<_MotionEffectSwitch> {
  final settings = AppSettings.instance;
  bool _updating = false;

  bool get _value => switch (widget.effect) {
    _MotionEffect.stackedScroll => settings.enableStackedScrollEffect,
    _MotionEffect.contentTransition => settings.enableContentTransitionMotion,
    _MotionEffect.nowPlayingOpen => settings.enableNowPlayingOpenMotion,
    _MotionEffect.interactiveSurface => settings.enableInteractiveSurfaceMotion,
    _MotionEffect.coverPointerSheen => settings.enableCoverPointerSheen,
    _MotionEffect.detailHeaderCollapse =>
      settings.enableDetailHeaderCollapseMotion,
    _MotionEffect.dataTransition => settings.enableDataTransitionMotion,
  };

  String get _description => switch (widget.effect) {
    _MotionEffect.stackedScroll => '堆叠滚动',
    _MotionEffect.contentTransition => '内容切换过渡',
    _MotionEffect.nowPlayingOpen => '播放页展开',
    _MotionEffect.interactiveSurface => '卡片交互',
    _MotionEffect.coverPointerSheen => '封面光斑',
    _MotionEffect.detailHeaderCollapse => '详情头部收拢',
    _MotionEffect.dataTransition => '数据更新过渡',
  };

  String get _subtitle => switch (widget.effect) {
    _MotionEffect.stackedScroll => '列表滚动时使用堆叠与平滑滚动',
    _MotionEffect.contentTransition => '页面切换时使用层级推入',
    _MotionEffect.nowPlayingOpen => '从迷你播放条张开成播放页，关闭后改为淡入',
    _MotionEffect.interactiveSurface => '专辑、艺术家、歌单和文件夹卡片的悬停与按压',
    _MotionEffect.coverPointerSheen => '鼠标在专辑封面上时显示跟随光晕',
    _MotionEffect.detailHeaderCollapse => '详情页头部随滚动收拢',
    _MotionEffect.dataTransition => '统计页数值更新时使用过渡',
  };

  void _setValue(bool value) {
    switch (widget.effect) {
      case _MotionEffect.stackedScroll:
        settings.enableStackedScrollEffect = value;
      case _MotionEffect.contentTransition:
        settings.enableContentTransitionMotion = value;
      case _MotionEffect.nowPlayingOpen:
        settings.enableNowPlayingOpenMotion = value;
      case _MotionEffect.interactiveSurface:
        settings.enableInteractiveSurfaceMotion = value;
      case _MotionEffect.coverPointerSheen:
        settings.enableCoverPointerSheen = value;
      case _MotionEffect.detailHeaderCollapse:
        settings.enableDetailHeaderCollapseMotion = value;
      case _MotionEffect.dataTransition:
        settings.enableDataTransitionMotion = value;
    }
  }

  Future<void> _setEnabled(bool value) async {
    if (_updating || value == _value) return;
    final previous = _value;
    setState(() {
      _updating = true;
      _setValue(value);
    });
    AppSettings.listMotionNotifier.rebuild();
    try {
      if (await settings.saveSettings()) return;
      _setValue(previous);
      AppSettings.listMotionNotifier.rebuild();
      if (mounted) {
        setState(() {});
        showTextOnSnackBar('动效设置保存失败', variant: ToastVariant.error);
      }
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: _description,
      subtitle: _subtitle,
      action: Switch(value: _value, onChanged: _updating ? null : _setEnabled),
    );
  }
}

class _WavyProgressBarSwitch extends StatefulWidget {
  const _WavyProgressBarSwitch();

  @override
  State<_WavyProgressBarSwitch> createState() => _WavyProgressBarSwitchState();
}

class _WavyProgressBarSwitchState extends State<_WavyProgressBarSwitch> {
  final settings = AppSettings.instance;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabledModes = settings.wavyBarEnabledModes;

    return SettingsTile(
      description: '波浪进度条',
      action: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: AppRadius.smCircular,
          border: Border.all(color: scheme.outline),
        ),
        child: ToggleButtons(
          isSelected: NowPlayingMode.values
              .map((m) => enabledModes.contains(m))
              .toList(),
          onPressed: (i) {
            setState(() {
              final mode = NowPlayingMode.values[i];
              if (enabledModes.contains(mode)) {
                enabledModes.remove(mode);
              } else {
                enabledModes.add(mode);
              }
            });
            settings.saveSettings();
          },
          borderRadius: AppRadius.smCircular,
          fillColor: scheme.primaryContainer,
          selectedColor: scheme.onPrimaryContainer,
          color: scheme.onSurface,
          borderColor: Colors.transparent,
          selectedBorderColor: Colors.transparent,
          constraints: const BoxConstraints(minHeight: 32, minWidth: 72),
          textStyle: const TextStyle(
            fontSize: AppType.body,
            fontWeight: AppType.weightMedium,
          ),
          children: const [Text('竖屏'), Text('横屏'), Text('横屏沉浸')],
        ),
      ),
    );
  }
}

class _SpectrumBarSwitch extends StatefulWidget {
  const _SpectrumBarSwitch();

  @override
  State<_SpectrumBarSwitch> createState() => _SpectrumBarSwitchState();
}

class _SpectrumBarSwitchState extends State<_SpectrumBarSwitch> {
  final settings = AppSettings.instance;

  Future<void> _setEnabled(bool value) async {
    setState(() => settings.showSpectrumBar = value);
    AppSettings.rebuildNotifier.rebuild();
    final saved = await settings.saveSettings();
    if (!saved && mounted) {
      setState(() => settings.showSpectrumBar = !value);
      AppSettings.rebuildNotifier.rebuild();
      showTextOnSnackBar('频谱条设置保存失败', variant: ToastVariant.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '频谱条',
      subtitle: settings.showSpectrumBar ? '播放页进度条上方显示柱状频谱' : '不在播放页显示频谱',
      action: Switch(value: settings.showSpectrumBar, onChanged: _setEnabled),
    );
  }
}

class _CirclePlaybackCoverSwitch extends StatefulWidget {
  const _CirclePlaybackCoverSwitch();

  @override
  State<_CirclePlaybackCoverSwitch> createState() =>
      _CirclePlaybackCoverSwitchState();
}

class _CirclePlaybackCoverSwitchState
    extends State<_CirclePlaybackCoverSwitch> {
  final settings = AppSettings.instance;

  Future<void> _setEnabled(bool value) async {
    setState(() => settings.circlePlaybackCover = value);
    AppSettings.rebuildNotifier.rebuild();
    final saved = await settings.saveSettings();
    if (!saved && mounted) {
      setState(() => settings.circlePlaybackCover = !value);
      AppSettings.rebuildNotifier.rebuild();
      showTextOnSnackBar('圆形封面设置保存失败', variant: ToastVariant.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '圆形播放页封面',
      subtitle: settings.circlePlaybackCover ? '播放页封面使用圆形裁剪' : '播放页封面使用圆角矩形',
      action: Switch(
        value: settings.circlePlaybackCover,
        onChanged: _setEnabled,
      ),
    );
  }
}

class _PauseCoverScaleSwitch extends StatefulWidget {
  const _PauseCoverScaleSwitch();

  @override
  State<_PauseCoverScaleSwitch> createState() =>
      _PauseCoverScaleSwitchState();
}

class _PauseCoverScaleSwitchState extends State<_PauseCoverScaleSwitch> {
  final settings = AppSettings.instance;

  Future<void> _setEnabled(bool value) async {
    setState(() => settings.pauseCoverScale = value);
    AppSettings.rebuildNotifier.rebuild();
    final saved = await settings.saveSettings();
    if (!saved && mounted) {
      setState(() => settings.pauseCoverScale = !value);
      AppSettings.rebuildNotifier.rebuild();
      showTextOnSnackBar('暂停缩放设置保存失败', variant: ToastVariant.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '暂停时缩放封面',
      subtitle: settings.pauseCoverScale ? '播放时恢复大小，暂停时缩小封面' : '暂停时封面保持原大小',
      action: Switch(
        value: settings.pauseCoverScale,
        onChanged: _setEnabled,
      ),
    );
  }
}

class _SpectrumBarMonetSwitch extends StatefulWidget {
  const _SpectrumBarMonetSwitch();

  @override
  State<_SpectrumBarMonetSwitch> createState() =>
      _SpectrumBarMonetSwitchState();
}

class _SpectrumBarMonetSwitchState extends State<_SpectrumBarMonetSwitch> {
  final settings = AppSettings.instance;

  Future<void> _setEnabled(bool value) async {
    setState(() => settings.useMaterialYouForSpectrumBar = value);
    AppSettings.rebuildNotifier.rebuild();
    final saved = await settings.saveSettings();
    if (!saved && mounted) {
      setState(() => settings.useMaterialYouForSpectrumBar = !value);
      AppSettings.rebuildNotifier.rebuild();
      showTextOnSnackBar('主题色频谱设置保存失败', variant: ToastVariant.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '主题色频谱',
      subtitle: '频谱条使用主题色',
      action: Switch(
        value: settings.useMaterialYouForSpectrumBar,
        onChanged: _setEnabled,
      ),
    );
  }
}

class _TopBarLyricAnimationSelector extends StatefulWidget {
  const _TopBarLyricAnimationSelector();

  @override
  State<_TopBarLyricAnimationSelector> createState() =>
      _TopBarLyricAnimationSelectorState();
}

class _TopBarLyricAnimationSelectorState
    extends State<_TopBarLyricAnimationSelector> {
  final settings = AppSettings.instance;

  Future<void> _setAnimation(TopBarLyricAnimation animation) async {
    if (animation == settings.topBarLyricAnimation) return;
    setState(() => settings.topBarLyricAnimation = animation);
    await settings.saveSettings();
  }

  @override
  Widget build(BuildContext context) {
    const animationItems = {
      TopBarLyricAnimation.slideUp: '上划',
      TopBarLyricAnimation.slideDown: '下划',
      TopBarLyricAnimation.slideLeft: '左划',
      TopBarLyricAnimation.slideRight: '右划',
      TopBarLyricAnimation.fade: '淡入淡出',
      TopBarLyricAnimation.absorb: '吸收',
    };

    final current = settings.topBarLyricAnimation;

    return SettingsTile(
      description: '顶部歌词切换动画',
      action: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SegmentedButton<TopBarLyricAnimation>(
              segments: [
                for (final e in animationItems.entries)
                  ButtonSegment(value: e.key, label: Text(e.value)),
              ],
              selected: {current},
              onSelectionChanged: (v) => _setAnimation(v.first),
              showSelectedIcon: false,
            ),
          ),
        ],
      ),
    );
  }
}

class _MonetLyricsSwitch extends StatefulWidget {
  const _MonetLyricsSwitch();

  @override
  State<_MonetLyricsSwitch> createState() => _MonetLyricsSwitchState();
}

class _MonetLyricsSwitchState extends State<_MonetLyricsSwitch> {
  final settings = AppSettings.instance;

  Future<void> _setEnabled(bool value) async {
    setState(() => settings.useMaterialYouForLyrics = value);
    LyricViewController.instance.triggerRebuild();
    await settings.saveSettings();
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '主题色歌词',
      subtitle: '歌词高亮使用主题色',
      action: Switch(
        value: settings.useMaterialYouForLyrics,
        onChanged: _setEnabled,
      ),
    );
  }
}

class _MonetTransitionSwitch extends StatefulWidget {
  const _MonetTransitionSwitch();

  @override
  State<_MonetTransitionSwitch> createState() => _MonetTransitionSwitchState();
}

class _MonetTransitionSwitchState extends State<_MonetTransitionSwitch> {
  final settings = AppSettings.instance;

  Future<void> _setEnabled(bool value) async {
    setState(() => settings.useMaterialYouForTransition = value);
    LyricViewController.instance.triggerRebuild();
    await settings.saveSettings();
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '主题色间奏',
      subtitle: '前奏与间奏使用主题色',
      action: Switch(
        value: settings.useMaterialYouForTransition,
        onChanged: _setEnabled,
      ),
    );
  }
}

class _MonetControlsSwitch extends StatefulWidget {
  const _MonetControlsSwitch();

  @override
  State<_MonetControlsSwitch> createState() => _MonetControlsSwitchState();
}

class _MonetControlsSwitchState extends State<_MonetControlsSwitch> {
  final settings = AppSettings.instance;

  Future<void> _setEnabled(bool value) async {
    setState(() => settings.useMaterialYouForControls = value);
    AppSettings.rebuildNotifier.rebuild();
    await settings.saveSettings();
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '主题色控件',
      subtitle: '播放页控件使用主题色',
      action: Switch(
        value: settings.useMaterialYouForControls,
        onChanged: _setEnabled,
      ),
    );
  }
}

class _DuetModeSwitch extends StatefulWidget {
  const _DuetModeSwitch();

  @override
  State<_DuetModeSwitch> createState() => _DuetModeSwitchState();
}

class _DuetModeSwitchState extends State<_DuetModeSwitch> {
  final nowPlayingPagePref = AppPreference.instance.nowPlayingPagePref;

  Future<void> _setEnabled(bool value) async {
    setState(() => nowPlayingPagePref.showLyricDuet = value);
    LyricViewController.instance.showLyricDuet = value;
    LyricViewController.instance.triggerRebuild();
    await AppPreference.instance.save();
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '对唱模式（实验）',
      subtitle: '播放页内歌词按歌手标签分角色显示',
      action: Switch(
        value: nowPlayingPagePref.showLyricDuet,
        onChanged: _setEnabled,
      ),
    );
  }
}

class _GlowEffectSwitch extends StatefulWidget {
  const _GlowEffectSwitch();

  @override
  State<_GlowEffectSwitch> createState() => _GlowEffectSwitchState();
}

class _GlowEffectSwitchState extends State<_GlowEffectSwitch> {
  final nowPlayingPagePref = AppPreference.instance.nowPlayingPagePref;

  Future<void> _setEnabled(bool value) async {
    setState(() => nowPlayingPagePref.enableLyricGlow = value);
    LyricViewController.instance.enableLyricGlow = value;
    LyricViewController.instance.triggerRebuild();
    await AppPreference.instance.save();
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '辉光缩放',
      subtitle: '逐字歌词中，较长的字会放大并带辉光',
      action: Switch(
        value: nowPlayingPagePref.enableLyricGlow,
        onChanged: _setEnabled,
      ),
    );
  }
}

class _RubyPositionSetting extends StatefulWidget {
  const _RubyPositionSetting();

  @override
  State<_RubyPositionSetting> createState() => _RubyPositionSettingState();
}

class _RubyPositionSettingState extends State<_RubyPositionSetting> {
  @override
  Widget build(BuildContext context) {
    final rubyPosition = AppPreference.instance.nowPlayingPagePref.rubyPosition;

    return SettingsTile(
      description: '注音位置',
      subtitle: '当前：${rubyPosition.displayName}',
      action: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SegmentedButton<RubyPosition>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment<RubyPosition>(
                value: RubyPosition.above,
                label: Text('注音在上'),
              ),
              ButtonSegment<RubyPosition>(
                value: RubyPosition.below,
                label: Text('注音在下'),
              ),
              ButtonSegment<RubyPosition>(
                value: RubyPosition.belowTranslation,
                label: Text('注音在翻译下'),
              ),
            ],
            selected: {rubyPosition},
            onSelectionChanged: (newSelection) {
              final newPos = newSelection.first;
              AppPreference.instance.nowPlayingPagePref.rubyPosition = newPos;
              LyricViewController.instance.setRubyPosition(newPos);
              AppPreference.instance.save();
              setState(() {});
            },
          ),
        ],
      ),
    );
  }
}

class _LiftStyleSelector extends StatefulWidget {
  const _LiftStyleSelector();

  @override
  State<_LiftStyleSelector> createState() => _LiftStyleSelectorState();
}

class _LiftStyleSelectorState extends State<_LiftStyleSelector> {
  final nowPlayingPagePref = AppPreference.instance.nowPlayingPagePref;

  @override
  Widget build(BuildContext context) {
    final style = nowPlayingPagePref.liftStyle;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SettingsTile(
          description: '逐字上抬',
          action: SegmentedButton<LyricLiftStyle>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment<LyricLiftStyle>(
                value: LyricLiftStyle.vertical,
                label: Text('垂直'),
              ),
              ButtonSegment<LyricLiftStyle>(
                value: LyricLiftStyle.cosine,
                label: Text('余弦'),
              ),
            ],
            selected: {style},
            onSelectionChanged: (newSelection) {
              setState(() => nowPlayingPagePref.liftStyle = newSelection.first);
              LyricViewController.instance.triggerRebuild();
              AppPreference.instance.save();
            },
          ),
        ),
        if (style == LyricLiftStyle.vertical || style == LyricLiftStyle.cosine)
          ..._liftPeakTiles(),
      ],
    );
  }

  List<Widget> _liftPeakTiles() {
    return [
      const SizedBox(height: 16.0),
      SettingsTile(
        description: '上抬幅度',
        subtitle: '${nowPlayingPagePref.liftPeak.toStringAsFixed(1)}x',
        action: SizedBox(
          width: 140,
          child: Slider(
            value: nowPlayingPagePref.liftPeak,
            min: 0.5,
            max: 6.0,
            divisions: 55,
            label: '${nowPlayingPagePref.liftPeak.toStringAsFixed(1)}x',
            onChanged: (v) {
              setState(() => nowPlayingPagePref.liftPeak = v);
              LyricViewController.instance.triggerRebuild();
              AppPreference.instance.save();
            },
          ),
        ),
      ),
    ];
  }
}

class _StaggerStyleSelector extends StatefulWidget {
  const _StaggerStyleSelector();

  @override
  State<_StaggerStyleSelector> createState() => _StaggerStyleSelectorState();
}

class _StaggerStyleSelectorState extends State<_StaggerStyleSelector> {
  final nowPlayingPagePref = AppPreference.instance.nowPlayingPagePref;

  @override
  Widget build(BuildContext context) {
    final style = nowPlayingPagePref.staggerStyle;

    return SettingsTile(
      description: '歌词行动效',
      action: SegmentedButton<LyricStaggerStyle>(
        showSelectedIcon: false,
        segments: const [
          ButtonSegment<LyricStaggerStyle>(
            value: LyricStaggerStyle.smooth,
            label: Text('平滑'),
          ),
          ButtonSegment<LyricStaggerStyle>(
            value: LyricStaggerStyle.spring,
            label: Text('弹簧'),
          ),
        ],
        selected: {style},
        onSelectionChanged: (newSelection) {
          setState(() => nowPlayingPagePref.staggerStyle = newSelection.first);
          LyricViewController.instance.triggerRebuild();
          AppPreference.instance.save();
        },
      ),
    );
  }
}

class _DurationFeatherSwitch extends StatefulWidget {
  const _DurationFeatherSwitch();

  @override
  State<_DurationFeatherSwitch> createState() => _DurationFeatherSwitchState();
}

class _DurationFeatherSwitchState extends State<_DurationFeatherSwitch> {
  final nowPlayingPagePref = AppPreference.instance.nowPlayingPagePref;

  Future<void> _setEnabled(bool value) async {
    setState(() => nowPlayingPagePref.durationFeather = value);
    LyricViewController.instance.triggerRebuild();
    await AppPreference.instance.save();
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '羽化随字时长',
      subtitle: '慢字边缘更柔和，快字更锐利',
      action: Switch(
        value: nowPlayingPagePref.durationFeather,
        onChanged: _setEnabled,
      ),
    );
  }
}

class _ThemeColorSourceControl extends StatefulWidget {
  const _ThemeColorSourceControl();

  @override
  State<_ThemeColorSourceControl> createState() =>
      _ThemeColorSourceControlState();
}

class _ThemeColorSourceControlState extends State<_ThemeColorSourceControl> {
  final settings = AppSettings.instance;
  bool _isPickingColor = false;
  bool _updating = false;

  void _refreshTheme() {
    final audio = PlayService.instance.playbackService.nowPlaying;
    if (audio != null) {
      ThemeProvider.instance.applyThemeFromAudio(audio);
    } else {
      ThemeProvider.instance.applyThemeOption(settings.themeOption);
    }
  }

  Future<Color?> _openColorPicker() async {
    return showDialog<Color>(
      context: context,
      builder: (context) => const _ThemeColorPickerDialog(),
    );
  }

  Future<void> _pickCustomColor() async {
    if (_isPickingColor) return;
    setState(() => _isPickingColor = true);
    try {
      final result = await _openColorPicker();
      if (result == null || !mounted) return;
      final previous = settings.customCoverColor;
      setState(() => settings.customCoverColor = result.toARGB32());
      _refreshTheme();
      if (!await settings.saveSettings()) {
        settings.customCoverColor = previous;
        _refreshTheme();
        if (mounted) {
          setState(() {});
          showTextOnSnackBar('主题色保存失败', variant: ToastVariant.error);
        }
      }
    } finally {
      if (mounted) {
        setState(() => _isPickingColor = false);
      }
    }
  }

  Future<void> _setSource(ThemeColorSource source) async {
    if (_updating || _isPickingColor) return;
    if (source == settings.themeColorSource) return;

    final previousSource = settings.themeColorSource;
    final previousExtraction = settings.enableCoverColorExtraction;
    final previousCustomColor = settings.customCoverColor;
    setState(() {
      _updating = true;
      settings.themeColorSource = source;
      settings.enableCoverColorExtraction = source == ThemeColorSource.cover;
      if (source == ThemeColorSource.custom) {
        settings.customCoverColor ??= AppSettings.getWindowsTheme();
      }
    });
    _refreshTheme();
    try {
      if (!await settings.saveSettings()) {
        settings.themeColorSource = previousSource;
        settings.enableCoverColorExtraction = previousExtraction;
        settings.customCoverColor = previousCustomColor;
        _refreshTheme();
        if (mounted) {
          showTextOnSnackBar('主题色来源保存失败', variant: ToastVariant.error);
        }
      }
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final source = settings.themeColorSource;
    final customColor = Color(
      settings.customCoverColor ?? AppSettings.getWindowsTheme(),
    );
    final scheme = Theme.of(context).colorScheme;

    return Column(
      children: [
        SettingsTile(
          description: '主题色来源',
          subtitle: switch (source) {
            ThemeColorSource.cover => '当前封面',
            ThemeColorSource.system => '系统强调色',
            ThemeColorSource.custom => '固定颜色',
          },
          action: SegmentedButton<ThemeColorSource>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: ThemeColorSource.cover, label: Text('封面')),
              ButtonSegment(value: ThemeColorSource.system, label: Text('系统')),
              ButtonSegment(value: ThemeColorSource.custom, label: Text('自定义')),
            ],
            selected: {source},
            onSelectionChanged: _updating || _isPickingColor
                ? null
                : (selected) => _setSource(selected.first),
          ),
        ),
        if (source == ThemeColorSource.custom) ...[
          const SizedBox(height: 16),
          _customColorTile(scheme, customColor),
        ],
      ],
    );
  }

  Widget _customColorTile(ColorScheme scheme, Color customColor) {
    return SettingsTile(
      description: '自定义颜色',
      subtitle: _colorToHex(customColor),
      action: OutlinedButton.icon(
        onPressed: _isPickingColor || _updating ? null : _pickCustomColor,
        style: OutlinedButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          shape: RoundedRectangleBorder(borderRadius: AppRadius.smCircular),
        ),
        icon: _isPickingColor
            ? const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : _colorDot(scheme, customColor),
        label: Text(_isPickingColor ? '选择中' : '选择'),
      ),
    );
  }

  Widget _colorDot(ColorScheme scheme, Color customColor) {
    return Container(
      width: 18,
      height: 18,
      decoration: BoxDecoration(
        color: customColor,
        shape: BoxShape.circle,
        border: Border.all(color: scheme.outline.withValues(alpha: 0.6)),
      ),
    );
  }
}

/// 自定义主题色选择对话框 — HSV 色域 + 色相条 + Hex 输入
class _ThemeColorPickerDialog extends StatefulWidget {
  const _ThemeColorPickerDialog();

  @override
  State<_ThemeColorPickerDialog> createState() =>
      _ThemeColorPickerDialogState();
}

class _ThemeColorPickerDialogState extends State<_ThemeColorPickerDialog> {
  late HSVColor _hsv;
  late TextEditingController _hexCtrl;

  @override
  void initState() {
    super.initState();
    final custom = AppSettings.instance.customCoverColor;
    final color = custom != null
        ? Color(custom)
        : Color(AppSettings.getWindowsTheme());
    _hsv = HSVColor.fromColor(color);
    _hexCtrl = TextEditingController(text: _colorToHex(color));
  }

  @override
  void dispose() {
    _hexCtrl.dispose();
    super.dispose();
  }

  void _updateColor(HSVColor hsv) {
    setState(() {
      _hsv = hsv;
      _hexCtrl.text = _colorToHex(hsv.toColor());
    });
  }

  bool get _hasValidHex => _parseHex(_hexCtrl.text) != null;

  void _onHexSubmitted(String text) {
    final parsed = _parseHex(text);
    if (parsed != null) {
      _updateColor(HSVColor.fromColor(parsed));
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = _hsv.toColor();
    final size = MediaQuery.of(context).size;
    final dialogWidth = (size.width - 64).clamp(260.0, 360.0).toDouble();
    final pickerSize = (dialogWidth - 32).clamp(220.0, 300.0).toDouble();
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: const Text('选择颜色'),
      content: SizedBox(
        width: dialogWidth,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _hsvBoard(pickerSize),
              const SizedBox(height: 12),
              _hueRow(scheme, color),
              const SizedBox(height: 16),
              _hexField(scheme),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _hasValidHex
              ? () => Navigator.of(context).pop(color)
              : null,
          child: const Text('确定'),
        ),
      ],
    );
  }

  Widget _hsvBoard(double pickerSize) {
    return ClipRRect(
      borderRadius: AppRadius.smCircular,
      child: SizedBox(
        width: pickerSize,
        height: pickerSize * 0.7,
        child: _HsvPicker(hsv: _hsv, onChanged: _updateColor),
      ),
    );
  }

  Widget _hueRow(ColorScheme scheme, Color color) {
    return Row(
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(color: scheme.outline.withValues(alpha: 0.4)),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: ClipRRect(
            borderRadius: AppRadius.smCircular,
            child: SizedBox(
              height: 20,
              child: _HueSlider(
                hue: _hsv.hue,
                onChanged: (hue) => _updateColor(_hsv.withHue(hue)),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _hexField(ColorScheme scheme) {
    return Row(
      children: [
        Text(
          '#',
          style: TextStyle(
            color: scheme.onSurface,
            fontSize: AppType.sectionTitle,
            fontWeight: AppType.weightMedium,
          ),
        ),
        const SizedBox(width: 4),
        Expanded(child: _hexTextField(scheme)),
      ],
    );
  }

  Widget _hexTextField(ColorScheme scheme) {
    return Focus(
      onFocusChange: HotkeysHelper.onFocusChanges,
      child: TextField(
        controller: _hexCtrl,
        decoration: InputDecoration(
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 8,
          ),
          border: OutlineInputBorder(borderRadius: AppRadius.smCircular),
          hintText: 'RRGGBB',
          hintStyle: TextStyle(
            color: scheme.onSurfaceVariant.withValues(alpha: 0.5),
          ),
        ),
        style: const TextStyle(
          fontFamily: 'monospace',
          fontSize: AppType.subtitle,
          letterSpacing: 1.2,
        ),
        textCapitalization: TextCapitalization.characters,
        inputFormatters: [
          UpperCaseTextFormatter(),
          FilteringTextInputFormatter.allow(RegExp(r'[0-9A-Fa-f]')),
          LengthLimitingTextInputFormatter(6),
        ],
        onSubmitted: _onHexSubmitted,
        onChanged: (text) {
          if (text.length == 6) {
            _onHexSubmitted(text);
          } else {
            setState(() {});
          }
        },
      ),
    );
  }
}

/// 2D 色域选择：横轴 = 饱和度，纵轴 = 明度
class _HsvPicker extends StatelessWidget {
  final HSVColor hsv;
  final ValueChanged<HSVColor> onChanged;

  const _HsvPicker({required this.hsv, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final h = constraints.maxHeight;
        return GestureDetector(
          onPanDown: (d) => _pick(d.localPosition, w, h),
          onPanUpdate: (d) => _pick(d.localPosition, w, h),
          child: CustomPaint(
            painter: _HsvPainter(hsv),
            child: const RepaintBoundary(child: SizedBox.expand()),
          ),
        );
      },
    );
  }

  void _pick(Offset pos, double w, double h) {
    final saturation = (pos.dx / w).clamp(0.0, 1.0);
    final value = (1.0 - pos.dy / h).clamp(0.0, 1.0);
    onChanged(hsv.withSaturation(saturation).withValue(value));
  }
}

class _HsvPainter extends CustomPainter {
  final HSVColor hsv;
  _HsvPainter(this.hsv);

  @override
  void paint(Canvas canvas, Size size) {
    final hueColor = HSVColor.fromAHSV(1, hsv.hue, 1, 1).toColor();

    // 底层：从白到纯色（饱和度渐变）
    final satGradient = LinearGradient(
      colors: [Colors.white, hueColor],
      begin: Alignment.centerLeft,
      end: Alignment.centerRight,
    );
    canvas.drawRect(
      Offset.zero & size,
      Paint()..shader = satGradient.createShader(Offset.zero & size),
    );

    // 顶层：从透明到黑（明度渐变）
    const valGradient = LinearGradient(
      colors: [Colors.transparent, Colors.black],
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
    );
    canvas.drawRect(
      Offset.zero & size,
      Paint()..shader = valGradient.createShader(Offset.zero & size),
    );

    // 选取指示器
    final sx = hsv.saturation * size.width;
    final sy = (1.0 - hsv.value) * size.height;
    final indicator = Offset(sx, sy);
    canvas.drawCircle(
      indicator,
      6,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.fill,
    );
    canvas.drawCircle(
      indicator,
      6,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.3)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  @override
  bool shouldRepaint(_HsvPainter old) => old.hsv != hsv;
}

/// 色相选择条（0–360 度）
class _HueSlider extends StatelessWidget {
  final double hue;
  final ValueChanged<double> onChanged;

  const _HueSlider({required this.hue, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return GestureDetector(
          onPanDown: (d) => _pick(d.localPosition, constraints.maxWidth),
          onPanUpdate: (d) => _pick(d.localPosition, constraints.maxWidth),
          child: CustomPaint(
            painter: _HueBarPainter(hue),
            child: const SizedBox.expand(),
          ),
        );
      },
    );
  }

  void _pick(Offset pos, double w) {
    final hue = (pos.dx / w * 360).clamp(0.0, 360.0);
    onChanged(hue);
  }
}

class _HueBarPainter extends CustomPainter {
  final double hue;
  _HueBarPainter(this.hue);

  @override
  void paint(Canvas canvas, Size size) {
    // 色相渐变条
    final gradient = LinearGradient(
      colors: List.generate(
        12,
        (i) => HSVColor.fromAHSV(1, i * 30.0, 1, 1).toColor(),
      ),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(6)),
      Paint()..shader = gradient.createShader(Offset.zero & size),
    );

    // 指示器
    final x = (hue / 360) * size.width;
    canvas.drawCircle(
      Offset(x, size.height / 2),
      8,
      Paint()..color = Colors.white,
    );
    canvas.drawCircle(
      Offset(x, size.height / 2),
      8,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.25)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  @override
  bool shouldRepaint(_HueBarPainter old) => old.hue != hue;
}

String _colorToHex(Color color) {
  return color
      .toARGB32()
      .toRadixString(16)
      .padLeft(8, '0')
      .substring(2)
      .toUpperCase();
}

Color? _parseHex(String hex) {
  hex = hex.trim().replaceFirst('#', '');
  if (hex.length == 6) {
    final value = int.tryParse(hex, radix: 16);
    if (value != null) return Color(0xFF000000 | value);
  }
  if (hex.length == 3) {
    final r = hex[0];
    final g = hex[1];
    final b = hex[2];
    return _parseHex('$r$r$g$g$b$b');
  }
  return null;
}

class UpperCaseTextFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    return TextEditingValue(
      text: newValue.text.toUpperCase(),
      selection: newValue.selection,
    );
  }
}

class _LyricsTabContent extends StatelessWidget {
  const _LyricsTabContent();

  @override
  Widget build(BuildContext context) {
    return const SmoothScrollListView(
      padding: EdgeInsets.only(bottom: 96.0, right: 20),
      children: [
        _GroupEntry(
          icon: Symbols.download,
          title: '歌词来源',
          subtitle: '本地与在线歌词的查找顺序',
          groupId: 'lyric-source',
        ),
        SizedBox(height: 8.0),
        _GroupEntry(
          icon: Symbols.translate,
          title: '歌词内容',
          subtitle: '歌曲信息、文字转换与换行',
          groupId: 'lyric-content',
        ),
        SizedBox(height: 8.0),
        _GroupEntry(
          icon: Symbols.save,
          title: '歌词写入',
          subtitle: '标签写入与外部 LRC',
          groupId: 'lyric-writing',
        ),
        SizedBox(height: 8.0),
        SettingsSectionHeader('歌词显示'),
        SizedBox(height: 4.0),
        _GroupEntry(
          icon: Symbols.animation,
          title: '显示效果',
          subtitle: '辉光、注音、上抬',
          groupId: 'lyric-effect',
        ),
      ],
    );
  }
}

class _PlaybackTabContent extends StatelessWidget {
  const _PlaybackTabContent();

  @override
  Widget build(BuildContext context) {
    return const SmoothScrollListView(
      padding: EdgeInsets.only(bottom: 96.0, right: 20),
      children: [
        _GroupEntry(
          icon: Symbols.play_circle,
          title: '播放行为',
          subtitle: '进度记忆、ReplayGain、片头空白、MIDI、切歌过渡与输出设备',
          groupId: 'playback-behavior',
        ),
        SizedBox(height: 8.0),
        SettingsSectionHeader('第三方服务'),
        SizedBox(height: 4.0),
        _GroupEntry(
          icon: Symbols.graphic_eq,
          title: 'Last.fm',
          subtitle: '授权账号并提交播放记录',
          groupId: 'playback-lastfm',
        ),
        SizedBox(height: 8.0),
        SettingsSectionHeader('任务栏和热键'),
        SizedBox(height: 4.0),
        _GroupEntry(
          icon: Symbols.desktop_windows,
          title: '任务栏',
          subtitle: '播放按钮与封面预览',
          groupId: 'taskbar-control',
        ),
        SizedBox(height: 8.0),
        _GroupEntry(
          icon: Symbols.keyboard,
          title: '应用内快捷键',
          subtitle: '仅在窗口前台生效',
          groupId: 'inapp-hotkey',
        ),
        SizedBox(height: 8.0),
        _GroupEntry(
          icon: Symbols.keyboard_command_key,
          title: '全局热键',
          subtitle: '最小化后仍可使用',
          groupId: 'global-hotkey',
        ),
      ],
    );
  }
}

class _DesktopLyricTabContent extends StatefulWidget {
  const _DesktopLyricTabContent();

  @override
  State<_DesktopLyricTabContent> createState() =>
      _DesktopLyricTabContentState();
}

class _DesktopLyricTabContentState extends State<_DesktopLyricTabContent> {
  DesktopLyricService get _service => PlayService.instance.desktopLyricService;

  Future<void> _toggleDesktopLyric(bool enabled) async {
    if (_service.isKilling) return;
    if (enabled) {
      await _service.startDesktopLyric();
    } else {
      await _service.killDesktopLyric();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: _service,
      builder: (context, _) => _desktopLyricBody(scheme),
    );
  }

  Widget _desktopLyricBody(ColorScheme scheme) {
    final running = _service.isRunning;
    final busy = _service.isKilling;
    return SmoothScrollListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: [
        SettingsTile(
          description: '桌面歌词',
          action: Switch(
            value: running,
            onChanged: busy ? null : _toggleDesktopLyric,
          ),
        ),
        const SizedBox(height: 16),
        if (running && _service.isLocked) ...[
          _DesktopLyricUnlockTile(onUnlock: _service.sendUnlockMessage),
          const SizedBox(height: 16),
        ],
        if (!running)
          Padding(
            padding: const EdgeInsets.only(bottom: 16),
            child: Text(
              '桌面歌词未启动，修改将在下次启动时生效',
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: AppType.caption,
              ),
            ),
          ),
        const SizedBox(height: 8),
        ..._desktopLyricGroups(),
      ],
    );
  }

  List<Widget> _desktopLyricGroups() {
    return const [
      SettingsSectionHeader('内容与布局'),
      SizedBox(height: 4),
      _GroupEntry(
        icon: Symbols.lyrics,
        title: '歌词内容',
        subtitle: '翻译、注音、歌名',
        groupId: 'desktop-basic',
      ),
      SizedBox(height: 8),
      _GroupEntry(
        icon: Symbols.view_week,
        title: '布局与动画',
        subtitle: '竖排、双行、对齐',
        groupId: 'desktop-display',
      ),
      SizedBox(height: 8),
      _GroupEntry(
        icon: Symbols.desktop_windows,
        title: '窗口行为',
        subtitle: '暂停、全屏、置顶',
        groupId: 'desktop-window',
      ),
      SizedBox(height: 8),
      SettingsSectionHeader('视觉样式'),
      SizedBox(height: 4),
      _GroupEntry(
        icon: Symbols.format_size,
        title: '文字样式',
        subtitle: '字号、粗细、描边',
        groupId: 'desktop-style',
      ),
      SizedBox(height: 8),
      _GroupEntry(
        icon: Symbols.palette,
        title: '颜色',
        subtitle: '主题色或自定义',
        groupId: 'desktop-color',
      ),
    ];
  }
}

class _DesktopLyricPreview extends StatelessWidget {
  const _DesktopLyricPreview();

  static const _mainLyric = '时光的河入海流';
  static const _romanLyric = 'shí guāng de hé';
  static const _translation = 'The river of time flows';
  static const _nextLyric = '终于我们分头走';
  static const _nextRomanLyric = 'zhong yu wo men';
  static const _nextTranslation = 'At last, we walk apart';

  static final _alphanumeric = RegExp(
    r'''^[A-Za-z0-9 !"'?.,:;()\[\]\-《》「」（）：/“”]+$''',
  );

  FontWeight _weight(int w) {
    final clamped = w.clamp(100, 900);
    return switch (clamped) {
      100 => FontWeight.w100,
      200 => FontWeight.w200,
      300 => FontWeight.w300,
      400 => FontWeight.w400,
      500 => FontWeight.w500,
      600 => FontWeight.w600,
      700 => FontWeight.w700,
      800 => FontWeight.w800,
      _ => FontWeight.w900,
    };
  }

  Widget _verticalText(String text, TextStyle style) {
    return Flex(
      direction: Axis.vertical,
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        for (final char in text.split(''))
          if (_alphanumeric.hasMatch(char))
            RotatedBox(quarterTurns: 1, child: Text(char, style: style))
          else
            Text(char, style: style),
      ],
    );
  }

  Widget _lineText(String text, TextStyle style, bool vertical) {
    if (!vertical) {
      return Text(
        text,
        style: style,
        maxLines: 1,
        overflow: TextOverflow.clip,
        softWrap: false,
      );
    }
    return _verticalText(text, style);
  }

  @override
  Widget build(BuildContext context) {
    final settings = AppSettings.instance;
    final scheme = Theme.of(context).colorScheme;
    final colors = resolveDesktopLyricColors(
      followThemeColor: settings.desktopFollowThemeColor,
      brightnessMode: settings.desktopLyricBrightnessMode,
      scheme: scheme,
      customPlayedColor: settings.desktopPlayedColor,
      customUnplayedColor: settings.desktopUnplayedColor,
    );
    final vertical = settings.desktopUseVerticalDisplayMode;
    return Container(
      height: vertical ? 190 : 130,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: scheme.surfaceContainer.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.4)),
      ),
      padding: const EdgeInsets.all(12),
      child: Opacity(
        opacity: settings.desktopFontOpacity,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: SizedBox(
            width: vertical ? 110 : 320,
            height: vertical ? 150 : 80,
            child: _previewInner(settings, colors.played, colors.unplayed),
          ),
        ),
      ),
    );
  }

  List<Shadow>? _strokeShadows() {
    final settings = AppSettings.instance;
    if (!settings.desktopEnableStroke) return null;
    final outlineColor = Color(settings.desktopStrokeColor.toUnsigned(32));
    return [
      for (final (dx, dy) in const [
        (1.0, 0.0),
        (-1.0, 0.0),
        (0.0, 1.0),
        (0.0, -1.0),
      ])
        Shadow(color: outlineColor, offset: Offset(dx, dy), blurRadius: 1),
    ];
  }

  TextStyle _previewStyle(Color color, double fontSize, List<Shadow>? shadows) {
    return TextStyle(
      fontSize: fontSize,
      color: color,
      fontWeight: _weight(AppSettings.instance.desktopLyricFontWeight),
      height: 1.1,
      shadows: shadows,
    );
  }

  List<Widget> _lineChildren(Color color) {
    final settings = AppSettings.instance;
    final vertical = settings.desktopUseVerticalDisplayMode;
    final shadows = _strokeShadows();
    final mainStyle = _previewStyle(
      color,
      settings.desktopLyricFontSize,
      shadows,
    );
    final subStyle = _previewStyle(
      color,
      settings.desktopTranslationFontSize,
      shadows,
    );
    final hasRoman = settings.showDesktopLyricRoman;
    final hasTranslation = settings.desktopShowTranslation;
    final translationPosition = vertical
        ? settings.desktopLyricTranslationPosition
        : 1;
    final romanPosition =
        hasTranslation || settings.desktopLyricRomanPosition != 2
        ? settings.desktopLyricRomanPosition
        : 1;
    return _lineChildrenFor(
      _mainLyric,
      _romanLyric,
      _translation,
      vertical,
      hasRoman,
      hasTranslation,
      romanPosition,
      translationPosition,
      mainStyle,
      subStyle,
    );
  }

  List<Widget> _nextLineChildren(Color color) {
    final settings = AppSettings.instance;
    final vertical = settings.desktopUseVerticalDisplayMode;
    final shadows = _strokeShadows();
    final mainStyle = _previewStyle(
      color,
      settings.desktopLyricFontSize,
      shadows,
    );
    final subStyle = _previewStyle(
      color,
      settings.desktopTranslationFontSize,
      shadows,
    );
    final hasRoman = settings.showDesktopLyricRoman;
    final hasTranslation = settings.desktopShowTranslation;
    final translationPosition = vertical
        ? settings.desktopLyricTranslationPosition
        : 1;
    final romanPosition =
        hasTranslation || settings.desktopLyricRomanPosition != 2
        ? settings.desktopLyricRomanPosition
        : 1;
    return _lineChildrenFor(
      _nextLyric,
      _nextRomanLyric,
      _nextTranslation,
      vertical,
      hasRoman,
      hasTranslation,
      romanPosition,
      translationPosition,
      mainStyle,
      subStyle,
    );
  }

  List<Widget> _lineChildrenFor(
    String lyric,
    String roman,
    String translation,
    bool vertical,
    bool hasRoman,
    bool hasTranslation,
    int romanPosition,
    int translationPosition,
    TextStyle mainStyle,
    TextStyle subStyle,
  ) {
    return [
      if (hasRoman && romanPosition == 0) _lineText(roman, subStyle, vertical),
      if (hasTranslation && translationPosition == 0)
        _lineText(translation, subStyle, vertical),
      _lineText(lyric, mainStyle, vertical),
      if (hasRoman && romanPosition == 1) _lineText(roman, subStyle, vertical),
      if (hasTranslation && translationPosition == 1)
        _lineText(translation, subStyle, vertical),
      if (hasRoman && romanPosition == 2) _lineText(roman, subStyle, vertical),
    ];
  }

  Widget _lineBlock(List<Widget> children, int alignment, bool vertical) {
    final crossAxis = switch (alignment) {
      0 => CrossAxisAlignment.start,
      1 => CrossAxisAlignment.center,
      _ => CrossAxisAlignment.end,
    };
    return Align(
      alignment: vertical
          ? switch (alignment) {
              0 => Alignment.topCenter,
              1 => Alignment.center,
              _ => Alignment.bottomCenter,
            }
          : switch (alignment) {
              0 => Alignment.centerLeft,
              1 => Alignment.center,
              _ => Alignment.centerRight,
            },
      child: Flex(
        direction: vertical ? Axis.horizontal : Axis.vertical,
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: crossAxis,
        children: children,
      ),
    );
  }

  Widget _previewInner(AppSettings settings, Color played, Color unplayed) {
    final vertical = settings.desktopUseVerticalDisplayMode;
    final currentAlign = settings.desktopLyricTextAlign == 3
        ? 0
        : settings.desktopLyricTextAlign;
    final nextAlign = settings.desktopLyricTextAlign == 3
        ? 2
        : settings.desktopLyricTextAlign;
    final current = _lineBlock(_lineChildren(played), currentAlign, vertical);
    if (!settings.desktopShowDoubleLine) return current;
    return Flex(
      direction: vertical ? Axis.horizontal : Axis.vertical,
      children: [
        Expanded(child: current),
        Expanded(
          child: _lineBlock(_nextLineChildren(unplayed), nextAlign, vertical),
        ),
      ],
    );
  }
}

class _DesktopLyricUnlockTile extends StatelessWidget {
  const _DesktopLyricUnlockTile({required this.onUnlock});

  final VoidCallback onUnlock;

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '桌面歌词已锁定',
      subtitle: '解锁后可拖动或点击',
      action: Switch(value: true, onChanged: (_) => onUnlock()),
    );
  }
}

class _DesktopColorSetting extends StatelessWidget {
  final String label;
  final int? color;
  final double opacity;
  final VoidCallback onPickColor;

  const _DesktopColorSetting({
    required this.label,
    required this.color,
    required this.opacity,
    required this.onPickColor,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final displayColor = color != null
        ? Color((color! | 0xFF000000).toUnsigned(32))
        : null;

    return SettingsTile(
      description: label,
      subtitle: color == null ? '跟随主题' : '自定义 · ${(opacity * 100).round()}%',
      action: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _swatch(scheme, displayColor),
          const SizedBox(width: 8),
          OutlinedButton(
            onPressed: onPickColor,
            style: OutlinedButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              shape: RoundedRectangleBorder(borderRadius: AppRadius.smCircular),
            ),
            child: const Text('自定义'),
          ),
        ],
      ),
    );
  }

  Widget _swatch(ColorScheme scheme, Color? displayColor) {
    return InkWell(
      onTap: onPickColor,
      borderRadius: AppRadius.smCircular,
      child: Container(
        width: 32,
        height: 32,
        decoration: BoxDecoration(
          color: (displayColor ?? scheme.primary).withValues(alpha: opacity),
          borderRadius: AppRadius.xsCircular,
          border: displayColor == null
              ? Border.all(color: scheme.outline.withValues(alpha: 0.4))
              : null,
        ),
        child: displayColor == null
            ? Icon(
                Icons.not_interested,
                size: 16,
                color: scheme.onSurfaceVariant,
              )
            : null,
      ),
    );
  }
}

class _DesktopColorResult {
  final Color color;
  final double opacity;
  const _DesktopColorResult(this.color, this.opacity);
}

/// Desktop 歌词颜色选择器 — HSV 色域 + 色相条 + Hex 输入 + 不透明度
class _DesktopColorPickerDialog extends StatefulWidget {
  final Color initialColor;
  final double initialOpacity;
  final String label;
  const _DesktopColorPickerDialog({
    required this.initialColor,
    required this.initialOpacity,
    required this.label,
  });

  @override
  State<_DesktopColorPickerDialog> createState() =>
      _DesktopColorPickerDialogState();
}

class _DesktopColorPickerDialogState extends State<_DesktopColorPickerDialog> {
  late HSVColor _hsv;
  late TextEditingController _hexCtrl;
  late double _opacity;

  @override
  void initState() {
    super.initState();
    _hsv = HSVColor.fromColor(widget.initialColor);
    _hexCtrl = TextEditingController(text: _colorToHex(widget.initialColor));
    _opacity = widget.initialOpacity;
  }

  @override
  void dispose() {
    _hexCtrl.dispose();
    super.dispose();
  }

  void _updateColor(HSVColor hsv) {
    setState(() {
      _hsv = hsv;
      _hexCtrl.text = _colorToHex(hsv.toColor());
    });
  }

  bool get _hasValidHex => _parseHex(_hexCtrl.text) != null;

  void _onHexSubmitted(String text) {
    final parsed = _parseHex(text);
    if (parsed != null) {
      _updateColor(HSVColor.fromColor(parsed));
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = _hsv.toColor();
    final size = MediaQuery.of(context).size;
    final dialogWidth = (size.width - 64).clamp(260.0, 360.0).toDouble();
    final pickerSize = (dialogWidth - 32).clamp(220.0, 300.0).toDouble();
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: Text(widget.label),
      content: SizedBox(
        width: dialogWidth,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _hsvBoard(pickerSize),
              const SizedBox(height: 12),
              _hueRow(scheme, color),
              const SizedBox(height: 16),
              _hexField(scheme),
            ],
          ),
        ),
      ),
      actions: [_opacityActions(scheme, color)],
    );
  }

  Widget _hsvBoard(double pickerSize) {
    return ClipRRect(
      borderRadius: AppRadius.smCircular,
      child: SizedBox(
        width: pickerSize,
        height: pickerSize * 0.7,
        child: _HsvPicker(hsv: _hsv, onChanged: _updateColor),
      ),
    );
  }

  Widget _hueRow(ColorScheme scheme, Color color) {
    return Row(
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: color.withValues(alpha: _opacity),
            shape: BoxShape.circle,
            border: Border.all(color: scheme.outline.withValues(alpha: 0.4)),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: ClipRRect(
            borderRadius: AppRadius.smCircular,
            child: SizedBox(
              height: 20,
              child: _HueSlider(
                hue: _hsv.hue,
                onChanged: (hue) => _updateColor(_hsv.withHue(hue)),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _hexField(ColorScheme scheme) {
    return Row(
      children: [
        Text(
          '#',
          style: TextStyle(
            color: scheme.onSurface,
            fontSize: AppType.sectionTitle,
            fontWeight: AppType.weightMedium,
          ),
        ),
        const SizedBox(width: 4),
        Expanded(child: _hexTextField(scheme)),
      ],
    );
  }

  Widget _hexTextField(ColorScheme scheme) {
    return Focus(
      onFocusChange: HotkeysHelper.onFocusChanges,
      child: TextField(
        controller: _hexCtrl,
        decoration: InputDecoration(
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 8,
          ),
          border: OutlineInputBorder(borderRadius: AppRadius.smCircular),
          hintText: 'RRGGBB',
          hintStyle: TextStyle(
            color: scheme.onSurfaceVariant.withValues(alpha: 0.5),
          ),
        ),
        style: const TextStyle(
          fontFamily: 'monospace',
          fontSize: AppType.subtitle,
          letterSpacing: 1.2,
        ),
        textCapitalization: TextCapitalization.characters,
        inputFormatters: [
          UpperCaseTextFormatter(),
          FilteringTextInputFormatter.allow(RegExp(r'[0-9A-Fa-f]')),
          LengthLimitingTextInputFormatter(6),
        ],
        onSubmitted: _onHexSubmitted,
        onChanged: (text) {
          if (text.length == 6) {
            _onHexSubmitted(text);
          } else {
            setState(() {});
          }
        },
      ),
    );
  }

  Widget _opacityActions(ColorScheme scheme, Color color) {
    return Row(
      children: [
        const SizedBox(width: 4),
        Text(
          '不透明度',
          style: TextStyle(
            fontSize: AppType.caption,
            color: scheme.onSurfaceVariant,
          ),
        ),
        Expanded(
          child: Slider(
            value: _opacity,
            min: 0,
            max: 1,
            divisions: 20,
            onChanged: (v) => setState(() => _opacity = v),
          ),
        ),
        SizedBox(
          width: 36,
          child: Text(
            '${(_opacity * 100).round()}%',
            style: TextStyle(
              fontSize: AppType.caption,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _hasValidHex
              ? () => Navigator.of(
                  context,
                ).pop(_DesktopColorResult(color, _opacity))
              : null,
          child: const Text('确定'),
        ),
      ],
    );
  }
}

class _TaskbarThumbnailControl extends StatefulWidget {
  const _TaskbarThumbnailControl();

  @override
  State<_TaskbarThumbnailControl> createState() =>
      _TaskbarThumbnailControlState();
}

class _TaskbarThumbnailControlState extends State<_TaskbarThumbnailControl> {
  final pref = AppPreference.instance;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        SettingsTile(
          description: '任务栏播放控制',
          subtitle: pref.taskbarPlaybackControls ? '显示上一首、播放和下一首按钮' : '隐藏播放按钮',
          action: Switch(
            value: pref.taskbarPlaybackControls,
            onChanged: (value) => setState(() {
              TaskbarThumbnailService.instance.setPlaybackControlsEnabled(
                value,
              );
            }),
          ),
        ),
        const SizedBox(height: 16.0),
        SettingsTile(
          description: 'Alt+Tab 封面预览',
          subtitle: pref.taskbarCoverPreview ? '显示当前歌曲封面' : '显示窗口预览',
          action: Switch(
            value: pref.taskbarCoverPreview,
            onChanged: (value) => setState(() {
              TaskbarThumbnailService.instance.setCoverPreviewEnabled(value);
            }),
          ),
        ),
      ],
    );
  }
}

class _WindowCloseBehaviorControl extends StatefulWidget {
  const _WindowCloseBehaviorControl();

  @override
  State<_WindowCloseBehaviorControl> createState() =>
      _WindowCloseBehaviorControlState();
}

class _AggressiveMemoryTrimControl extends StatefulWidget {
  const _AggressiveMemoryTrimControl();

  @override
  State<_AggressiveMemoryTrimControl> createState() =>
      _AggressiveMemoryTrimControlState();
}

class _AggressiveMemoryTrimControlState
    extends State<_AggressiveMemoryTrimControl> {
  final settings = AppSettings.instance;

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '省内存模式',
      subtitle: '最小化、托盘或被挡住 1 分钟后清理并换出工作集，切歌后也会换出；回到前台会重新读盘，恢复稍慢',
      action: Switch(
        value: settings.aggressiveMemoryTrim,
        onChanged: (v) {
          setState(() => settings.aggressiveMemoryTrim = v);
          settings.saveSettings();
        },
      ),
    );
  }
}

class _PreventSleepOnNowPlayingControl extends StatefulWidget {
  const _PreventSleepOnNowPlayingControl();

  @override
  State<_PreventSleepOnNowPlayingControl> createState() =>
      _PreventSleepOnNowPlayingControlState();
}

class _PreventSleepOnNowPlayingControlState
    extends State<_PreventSleepOnNowPlayingControl> {
  final settings = AppSettings.instance;

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '播放页防休眠',
      subtitle: '仅在播放页时阻止系统休眠',
      action: Switch(
        value: settings.preventSleepOnNowPlaying,
        onChanged: (v) {
          setState(() => settings.preventSleepOnNowPlaying = v);
          SleepBlocker.instance.reevaluate();
          settings.saveSettings();
        },
      ),
    );
  }
}

class _WindowCloseBehaviorControlState
    extends State<_WindowCloseBehaviorControl> {
  final settings = AppSettings.instance;
  bool _updating = false;

  Future<void> _setBehavior(WindowCloseBehavior behavior) async {
    if (_updating) return;
    if (behavior == settings.windowCloseBehavior &&
        settings.windowCloseBehaviorChosen) {
      return;
    }
    final previous = settings.windowCloseBehavior;
    final previousChosen = settings.windowCloseBehaviorChosen;
    setState(() {
      _updating = true;
      settings.windowCloseBehavior = behavior;
      settings.windowCloseBehaviorChosen = true;
    });
    try {
      final trayUpdated = await WindowLifecycleService.instance.syncTrayIcon();
      if (!trayUpdated && behavior == WindowCloseBehavior.minimizeToTray) {
        await _restoreBehavior(previous, previousChosen);
        _showSaveError('通知区初始化失败');
        return;
      }
      if (!await settings.saveSettings()) {
        await _restoreBehavior(previous, previousChosen);
        _showSaveError('关闭行为保存失败');
        return;
      }
      WindowLifecycleService.instance.closeChoiceRevision.value++;
    } finally {
      if (mounted) setState(() => _updating = false);
    }
  }

  Future<void> _restoreBehavior(
    WindowCloseBehavior behavior,
    bool chosen,
  ) async {
    settings.windowCloseBehavior = behavior;
    settings.windowCloseBehaviorChosen = chosen;
    await WindowLifecycleService.instance.syncTrayIcon();
    if (mounted) setState(() {});
  }

  void _showSaveError(String message) {
    if (mounted) showTextOnSnackBar(message, variant: ToastVariant.error);
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: WindowLifecycleService.instance.closeChoiceRevision,
      builder: (context, _, _) {
        final chosen = settings.windowCloseBehaviorChosen;
        final behavior = settings.windowCloseBehavior;
        return SettingsTile(
          description: '关闭主窗口时',
          subtitle: chosen
              ? (behavior == WindowCloseBehavior.exit
                    ? '退出程序并停止播放'
                    : '隐藏到通知区并继续播放')
              : '关闭时会先询问，选定后记住',
          action: SegmentedButton<WindowCloseBehavior>(
            showSelectedIcon: false,
            emptySelectionAllowed: !chosen,
            segments: const [
              ButtonSegment(
                value: WindowCloseBehavior.exit,
                label: Text('退出程序'),
              ),
              ButtonSegment(
                value: WindowCloseBehavior.minimizeToTray,
                label: Text('通知区'),
              ),
            ],
            selected: chosen ? {behavior} : const <WindowCloseBehavior>{},
            onSelectionChanged: _updating
                ? null
                : (value) => _setBehavior(value.first),
          ),
        );
      },
    );
  }
}

class _WindowAlwaysOnTopControl extends StatefulWidget {
  const _WindowAlwaysOnTopControl();

  @override
  State<_WindowAlwaysOnTopControl> createState() =>
      _WindowAlwaysOnTopControlState();
}

class _WindowAlwaysOnTopControlState extends State<_WindowAlwaysOnTopControl> {
  final settings = AppSettings.instance;

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '主窗口置顶',
      subtitle: '主窗口保持在其他窗口前面',
      action: Switch(
        value: settings.windowAlwaysOnTop,
        onChanged: (v) {
          setState(() => settings.windowAlwaysOnTop = v);
          windowManager.setAlwaysOnTop(v);
          settings.saveSettings();
        },
      ),
    );
  }
}

enum _FontTarget { ui, lyric }

class _FontPreviewCard extends StatelessWidget {
  const _FontPreviewCard();

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        borderRadius: AppRadius.smCircular,
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _FontPreviewSample(
            label: '界面',
            sample: '界面预览  ABC  あいう',
            fontFamily: theme.fontFamily,
          ),
          const SizedBox(height: 12),
          _FontPreviewSample(
            label: '歌词',
            sample: '时光的河入海流',
            fontFamily: theme.resolvedLyricFontFamily,
          ),
        ],
      ),
    );
  }
}

class _FontPreviewSample extends StatelessWidget {
  const _FontPreviewSample({
    required this.label,
    required this.sample,
    required this.fontFamily,
  });

  final String label;
  final String sample;
  final String? fontFamily;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
            color: scheme.onSurfaceVariant,
            fontSize: AppType.caption,
            fontWeight: AppType.weightSemibold,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          sample,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: scheme.onSurface,
            fontSize: AppType.sectionTitle,
            fontFamily: fontFamily,
            fontFamilyFallback: appFontFamilyFallback(fontFamily),
          ),
        ),
      ],
    );
  }
}

class _LyricFontFollowsUiSwitch extends StatefulWidget {
  const _LyricFontFollowsUiSwitch();

  @override
  State<_LyricFontFollowsUiSwitch> createState() =>
      _LyricFontFollowsUiSwitchState();
}

class _LyricFontFollowsUiSwitchState extends State<_LyricFontFollowsUiSwitch> {
  bool _saving = false;

  Future<void> _setFollows(bool value) async {
    if (_saving) return;
    final settings = AppSettings.instance;
    if (settings.lyricFontFollowsUi == value) return;
    final previous = settings.lyricFontFollowsUi;
    final previousLyricFamily = settings.lyricFontFamily;
    final previousLyricPath = settings.lyricFontPath;
    final copyUiFont = !value && settings.lyricFontFamily == null;
    setState(() {
      _saving = true;
      settings.lyricFontFollowsUi = value;
      if (copyUiFont) {
        settings.lyricFontFamily = settings.fontFamily;
        settings.lyricFontPath = settings.fontPath;
      }
    });
    final theme = ThemeProvider.instance;
    theme.changeLyricFontFollowsUi(value);
    if (copyUiFont) theme.changeLyricFontFamily(settings.lyricFontFamily);
    try {
      if (!await settings.saveSettings()) {
        settings.lyricFontFollowsUi = previous;
        settings.lyricFontFamily = previousLyricFamily;
        settings.lyricFontPath = previousLyricPath;
        theme.changeLyricFontFollowsUi(previous);
        if (copyUiFont) theme.changeLyricFontFamily(previousLyricFamily);
        if (mounted) {
          showTextOnSnackBar('保存字体设置失败', variant: ToastVariant.error);
        }
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final follows = context.watch<ThemeProvider>().lyricFontFollowsUi;
    return SettingsTile(
      description: '歌词字体跟随界面',
      subtitle: follows ? '播放页歌词使用界面字体' : '播放页歌词可单独选择字体',
      action: Switch(value: follows, onChanged: _saving ? null : _setFollows),
    );
  }
}

class _FontPickerTile extends StatefulWidget {
  const _FontPickerTile({required this.target});

  final _FontTarget target;

  @override
  State<_FontPickerTile> createState() => _FontPickerTileState();
}

class _FontPickerTileState extends State<_FontPickerTile> {
  String? _busyLabel;

  bool get _isBusy => _busyLabel != null;

  void _setBusyLabel(String? label) {
    if (mounted) setState(() => _busyLabel = label);
  }

  String? _currentFamily(ThemeProvider theme) => widget.target == _FontTarget.ui
      ? theme.fontFamily
      : theme.lyricFontFamily;

  void _applyTheme(String? family) {
    final theme = ThemeProvider.instance;
    if (widget.target == _FontTarget.ui) {
      theme.changeFontFamily(family);
    } else {
      theme.changeLyricFontFamily(family);
    }
  }

  void _writeSettings({String? family, String? path}) {
    final settings = AppSettings.instance;
    if (widget.target == _FontTarget.ui) {
      settings.fontFamily = family;
      settings.fontPath = path;
    } else {
      settings.lyricFontFamily = family;
      settings.lyricFontPath = path;
    }
  }

  Future<void> _selectFont() async {
    if (_isBusy) return;
    _setBusyLabel('获取中');
    try {
      final installedFont = await PlatformService.instance.getInstalledFonts();
      if (!mounted) return;
      if (installedFont.isEmpty) {
        showTextOnSnackBar('无法获取字体', variant: ToastVariant.error);
        return;
      }
      final theme = ThemeProvider.instance;
      final selection = await showDialog<_FontSelection>(
        context: context,
        builder: (context) => _FontSelector(
          installedFont: installedFont,
          currentFont: _currentFamily(theme),
        ),
      );
      if (!mounted || selection == null) return;
      if (selection.font == null) {
        await _restoreDefaultFont();
        return;
      }
      await _applySelectedFont(selection.font!);
    } finally {
      _setBusyLabel(null);
    }
  }

  ({String? family, String? path}) _currentFontSettings() {
    final settings = AppSettings.instance;
    if (widget.target == _FontTarget.ui) {
      return (family: settings.fontFamily, path: settings.fontPath);
    }
    return (family: settings.lyricFontFamily, path: settings.lyricFontPath);
  }

  Future<void> _restoreDefaultFont() async {
    final settings = AppSettings.instance;
    final old = _currentFontSettings();
    try {
      _setBusyLabel('恢复默认');
      _applyTheme(null);
      _setBusyLabel('保存中');
      _writeSettings(family: null, path: null);
      final saved = await settings.saveSettings();
      if (!saved) {
        _writeSettings(family: old.family, path: old.path);
        _applyTheme(old.family);
        showTextOnSnackBar('保存字体设置失败', variant: ToastVariant.error);
      } else if (mounted) {
        showTextOnSnackBar('已恢复默认字体', variant: ToastVariant.success);
      }
    } catch (err, trace) {
      log.settings.error('legacy', '恢复默认字体失败', error: err, stackTrace: trace);
      if (mounted) {
        showTextOnSnackBar('恢复默认字体失败，$logHint', variant: ToastVariant.error);
      }
    }
  }

  Future<void> _applySelectedFont(InstalledFontRecord selectedFont) async {
    final settings = AppSettings.instance;
    final old = _currentFontSettings();
    try {
      _setBusyLabel('应用中');
      await loadAppFontFile(
        family: selectedFont.fullName,
        path: selectedFont.path,
      );
      _applyTheme(selectedFont.fullName);
      _setBusyLabel('保存中');
      _writeSettings(family: selectedFont.fullName, path: selectedFont.path);
      final saved = await settings.saveSettings();
      if (!saved) {
        _writeSettings(family: old.family, path: old.path);
        _applyTheme(old.family);
        showTextOnSnackBar('保存字体设置失败', variant: ToastVariant.error);
      } else if (mounted) {
        showTextOnSnackBar('已应用字体');
      }
    } catch (err, trace) {
      log.settings.error('legacy', '应用字体失败', error: err, stackTrace: trace);
      if (mounted) {
        showTextOnSnackBar('应用字体失败，$logHint', variant: ToastVariant.error);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final current = _currentFamily(theme);
    final isUi = widget.target == _FontTarget.ui;
    return SettingsTile(
      description: isUi ? '界面字体' : '歌词字体',
      subtitle: _busyLabel ?? current ?? '默认字体',
      action: FilledButton.icon(
        onPressed: _isBusy ? null : _selectFont,
        label: Text(_busyLabel ?? '选择字体'),
        icon: _isBusy
            ? const SizedBox(
                width: 16.0,
                height: 16.0,
                child: CircularProgressIndicator(strokeWidth: 2.0),
              )
            : const Icon(Symbols.text_fields),
      ),
    );
  }
}

class _FontSelection {
  const _FontSelection(this.font);

  final InstalledFontRecord? font;
}

class _FontSelector extends StatefulWidget {
  const _FontSelector({required this.installedFont, required this.currentFont});

  final List<InstalledFontRecord> installedFont;
  final String? currentFont;

  @override
  State<_FontSelector> createState() => _FontSelectorState();
}

class _FontSelectorState extends State<_FontSelector> {
  final _queryController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _queryController.dispose();
    super.dispose();
  }

  List<InstalledFontRecord> get _filtered {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return widget.installedFont;
    return widget.installedFont
        .where((font) => font.fullName.toLowerCase().contains(q))
        .toList();
  }

  bool get _showDefault {
    final q = _query.trim().toLowerCase();
    return q.isEmpty || '默认字体'.contains(q);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final size = MediaQuery.sizeOf(context);
    final width = (size.width - 48.0).clamp(300.0, 520.0).toDouble();
    final height = (size.height - 96.0).clamp(320.0, 560.0).toDouble();
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(
        horizontal: 24.0,
        vertical: 24.0,
      ),
      shape: RoundedRectangleBorder(borderRadius: AppRadius.mdCircular),
      child: SizedBox(
        width: width,
        height: height,
        child: Padding(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _fontDialogHeader(scheme),
              _fontSearchField(),
              const SizedBox(height: 12.0),
              Expanded(child: _fontList(scheme)),
              const SizedBox(height: 16.0),
              _fontDialogActions(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _fontDialogActions() {
    return OverflowBar(
      alignment: MainAxisAlignment.end,
      spacing: 8.0,
      overflowSpacing: 8.0,
      children: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
      ],
    );
  }

  Widget _fontDialogHeader(ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12.0),
      child: Wrap(
        spacing: 8.0,
        runSpacing: 8.0,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            '选择字体',
            style: TextStyle(
              color: scheme.onSurface,
              fontSize: AppType.sectionTitle,
              fontWeight: AppType.weightBold,
            ),
          ),
          _CurrentFontPill(label: widget.currentFont ?? '默认'),
        ],
      ),
    );
  }

  Widget _fontSearchField() {
    return Focus(
      onFocusChange: HotkeysHelper.onFocusChanges,
      child: TextField(
        controller: _queryController,
        onChanged: (value) => setState(() => _query = value),
        decoration: InputDecoration(
          isDense: true,
          hintText: '搜索字体',
          prefixIcon: const Icon(Symbols.search, size: 20),
          prefixIconConstraints: const BoxConstraints(
            minWidth: 40,
            minHeight: 36,
          ),
          suffixIcon: _query.isEmpty ? null : _clearQueryButton(),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 8,
          ),
          border: OutlineInputBorder(borderRadius: AppRadius.smCircular),
        ),
      ),
    );
  }

  Widget _clearQueryButton() {
    return IconButton(
      icon: const Icon(Symbols.close, size: 18),
      onPressed: () {
        _queryController.clear();
        setState(() => _query = '');
      },
    );
  }

  Widget _fontList(ColorScheme scheme) {
    final showDefault = _showDefault;
    final itemCount = (showDefault ? 1 : 0) + _filtered.length;
    if (itemCount == 0) {
      return Center(
        child: Text(
          '没有匹配的字体',
          style: TextStyle(
            color: scheme.onSurfaceVariant,
            fontSize: AppType.body,
          ),
        ),
      );
    }
    return Material(
      type: MaterialType.transparency,
      child: ListView.builder(
        itemCount: itemCount,
        itemExtent: 56.0,
        itemBuilder: (context, i) {
          if (showDefault && i == 0) {
            return _defaultFontTile(scheme);
          }
          return _fontTile(scheme, _filtered[showDefault ? i - 1 : i]);
        },
      ),
    );
  }

  Widget _defaultFontTile(ColorScheme scheme) {
    final currentFont = widget.currentFont;
    final selected = currentFont == null;
    return ListTile(
      selected: selected,
      selectedTileColor: scheme.secondaryContainer.withValues(alpha: 0.45),
      shape: RoundedRectangleBorder(borderRadius: AppRadius.mdCircular),
      leading: Icon(
        selected ? Symbols.check_circle : Symbols.format_clear,
        color: selected ? scheme.primary : scheme.onSurfaceVariant,
      ),
      title: const Text('默认字体'),
      trailing: selected ? const Icon(Symbols.check) : null,
      onTap:
          !canResetOptionalSetting<String>(
            current: currentFont,
            isSaving: false,
          )
          ? null
          : () => Navigator.pop(context, const _FontSelection(null)),
    );
  }

  Widget _fontTile(ColorScheme scheme, InstalledFontRecord font) {
    final selected = font.fullName == widget.currentFont;
    final loaded = isAppFontLoaded(font.fullName);
    return ListTile(
      selected: selected,
      selectedTileColor: scheme.secondaryContainer.withValues(alpha: 0.45),
      shape: RoundedRectangleBorder(borderRadius: AppRadius.mdCircular),
      leading: Icon(
        selected ? Symbols.check_circle : Symbols.text_fields,
        color: selected ? scheme.primary : scheme.onSurfaceVariant,
      ),
      title: Text(
        font.fullName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: loaded
            ? TextStyle(
                fontFamily: font.fullName,
                fontFamilyFallback: appFontFamilyFallback(font.fullName),
              )
            : null,
      ),
      trailing: selected ? const Icon(Symbols.check) : null,
      onTap: selected
          ? null
          : () => Navigator.pop(context, _FontSelection(font)),
    );
  }
}

class _CurrentFontPill extends StatelessWidget {
  const _CurrentFontPill({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Text(
      '当前：$label',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: scheme.onSurfaceVariant,
        fontSize: AppType.caption,
      ),
    );
  }
}

const Map<OnlineLyricSourceMode, String> _lyricSourceModeLabels = {
  OnlineLyricSourceMode.auto: '自动',
  OnlineLyricSourceMode.manualOnly: '仅手动',
  OnlineLyricSourceMode.off: '关闭',
};

class DefaultLyricSourceControl extends StatefulWidget {
  const DefaultLyricSourceControl({super.key});

  @override
  State<DefaultLyricSourceControl> createState() =>
      _DefaultLyricSourceControlState();
}

class _DefaultLyricSourceControlState extends State<DefaultLyricSourceControl> {
  final settings = AppSettings.instance;

  static const Map<LyricSourceType, String> _sourceLabels = {
    LyricSourceType.qq: 'QQ',
    LyricSourceType.kugou: '酷狗',
    LyricSourceType.ne: '网易',
    LyricSourceType.amll: 'AMLL',
  };

  static const Map<LyricMatchMode, String> _matchModeLabels = {
    LyricMatchMode.localFirst: '本地优先',
    LyricMatchMode.onlineFirst: '在线优先',
    LyricMatchMode.localOnly: '只用本地',
    LyricMatchMode.onlineOnly: '只用在线',
  };

  static String _matchModeSubtitle(LyricMatchMode mode) => switch (mode) {
    LyricMatchMode.localFirst => '先找本地文件和内嵌词；没有再查在线源',
    LyricMatchMode.onlineFirst => '先查在线源；在线失败再回退本地',
    LyricMatchMode.localOnly => '只使用本地文件 / 内嵌歌词',
    LyricMatchMode.onlineOnly => '不读本地歌词，只查在线源',
  };

  Future<void> _setMatchMode(LyricMatchMode mode) async {
    if (mode == settings.lyricMatchMode) return;
    setState(() => settings.lyricMatchMode = mode);
    await settings.saveSettings();
    PlayService.instance.lyricService.updateLyric();
  }

  Future<void> _reorderOnlineSources(int oldIndex, int newIndex) async {
    final order = List<LyricSourceType>.of(settings.onlineLyricSourceOrder);
    final source = order.removeAt(oldIndex);
    order.insert(newIndex, source);
    setState(() => settings.onlineLyricSourceOrder = order);
    await settings.saveSettings();
  }

  Future<void> _setSourceMode(
    LyricSourceType source,
    OnlineLyricSourceMode mode,
  ) async {
    if (settings.onlineLyricSourceModes[source] == mode) return;
    setState(() => settings.onlineLyricSourceModes[source] = mode);
    await settings.saveSettings();
    PlayService.instance.lyricService.updateLyric();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mode = settings.lyricMatchMode;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsTile(
          description: '歌词匹配方式',
          subtitle: _matchModeSubtitle(mode),
          action: SegmentedButton<LyricMatchMode>(
            showSelectedIcon: false,
            segments: [
              for (final value in LyricMatchMode.values)
                ButtonSegment<LyricMatchMode>(
                  value: value,
                  label: Text(_matchModeLabels[value]!),
                ),
            ],
            selected: {mode},
            onSelectionChanged: (selection) => _setMatchMode(selection.first),
          ),
        ),
        const SizedBox(height: 16),
        Padding(
          padding: const EdgeInsets.only(left: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '在线来源',
                style: TextStyle(
                  color: scheme.onSurface,
                  fontSize: AppType.sectionTitle,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '拖动调整顺序；「自动」参与自动匹配，「仅手动」只在手动搜索里出现，「关闭」完全不用',
                style: TextStyle(
                  color: scheme.onSurfaceVariant,
                  fontSize: AppType.body,
                ),
              ),
              const SizedBox(height: 8),
              ReorderableListView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                buildDefaultDragHandles: false,
                itemCount: settings.onlineLyricSourceOrder.length,
                onReorderItem: _reorderOnlineSources,
                proxyDecorator: (child, index, animation) => Material(
                  elevation: 4,
                  borderRadius: AppRadius.smCircular,
                  child: child,
                ),
                itemBuilder: (context, index) {
                  final source = settings.onlineLyricSourceOrder[index];
                  return _LyricSourceRow(
                    key: ValueKey(source.name),
                    index: index,
                    label: _sourceLabels[source] ?? source.name,
                    mode:
                        settings.onlineLyricSourceModes[source] ??
                        OnlineLyricSourceMode.auto,
                    onModeChanged: (value) => _setSourceMode(source, value),
                  );
                },
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _LyricSourceRow extends StatefulWidget {
  const _LyricSourceRow({
    super.key,
    required this.index,
    required this.label,
    required this.mode,
    required this.onModeChanged,
  });

  final int index;
  final String label;
  final OnlineLyricSourceMode mode;
  final ValueChanged<OnlineLyricSourceMode> onModeChanged;

  @override
  State<_LyricSourceRow> createState() => _LyricSourceRowState();
}

class _LyricSourceRowState extends State<_LyricSourceRow> {
  bool _handleHovered = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final enabled = widget.mode != OnlineLyricSourceMode.off;
    final titleColor = enabled
        ? scheme.onSurface
        : scheme.onSurface.withValues(alpha: 0.45);
    final handleColor = enabled
        ? (_handleHovered ? scheme.onSurface : scheme.onSurfaceVariant)
        : scheme.onSurfaceVariant.withValues(alpha: 0.3);

    return ListTile(
      contentPadding: const EdgeInsets.only(left: 4, right: 4),
      leading: ReorderableDragStartListener(
        index: widget.index,
        child: MouseRegion(
          cursor: SystemMouseCursors.grab,
          onEnter: (_) => setState(() => _handleHovered = true),
          onExit: (_) => setState(() => _handleHovered = false),
          child: Icon(Symbols.drag_indicator, color: handleColor),
        ),
      ),
      title: Text(
        widget.label,
        style: TextStyle(color: titleColor, fontSize: AppType.body),
      ),
      trailing: SegmentedButton<OnlineLyricSourceMode>(
        showSelectedIcon: false,
        segments: [
          for (final value in OnlineLyricSourceMode.values)
            ButtonSegment<OnlineLyricSourceMode>(
              value: value,
              label: Text(_lyricSourceModeLabels[value]!),
            ),
        ],
        selected: {widget.mode},
        onSelectionChanged: (selection) =>
            widget.onModeChanged(selection.first),
      ),
    );
  }
}

class SettingsEmptyState extends StatelessWidget {
  const SettingsEmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  final IconData icon;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        borderRadius: AppRadius.smCircular,
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Row(
        children: [
          Icon(icon, color: scheme.onSurfaceVariant),
          const SizedBox(width: 12),
          Expanded(child: _texts(scheme)),
        ],
      ),
    );
  }

  Widget _texts(ColorScheme scheme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            color: scheme.onSurface,
            fontSize: AppType.subtitle,
            fontWeight: AppType.weightSemibold,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          subtitle,
          style: TextStyle(
            color: scheme.onSurfaceVariant,
            fontSize: AppType.body,
          ),
        ),
      ],
    );
  }
}

/// 设置分组入口行，点击进入对应二级页面
class _GroupEntry extends StatelessWidget {
  const _GroupEntry({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.groupId,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String groupId;

  @override
  Widget build(BuildContext context) {
    return SettingsGroupEntry(
      icon: icon,
      title: title,
      subtitle: subtitle,
      onTap: () => context.push('${app_paths.SETTINGS_GROUP_PAGE}/$groupId'),
    );
  }
}

/// 设置二级页面：分组内容
class SettingsGroupPage extends StatelessWidget {
  const SettingsGroupPage({super.key, required this.groupId});

  final String groupId;

  @override
  Widget build(BuildContext context) {
    final group = _settingsGroups[groupId];
    return PageScaffold(
      title: group?.title ?? '设置',
      subtitle: group?.subtitle,
      actions: const [],
      body: group?.body ?? const SizedBox.shrink(),
    );
  }
}

class _SettingsGroupDesc {
  final String title;
  final String subtitle;
  final Widget body;

  const _SettingsGroupDesc(this.title, this.subtitle, this.body);
}

const _settingsGroups = <String, _SettingsGroupDesc>{
  'appearance-theme': _SettingsGroupDesc(
    '主题',
    '明暗模式与主题色',
    _AppearanceThemeGroup(),
  ),
  'appearance-display': _SettingsGroupDesc(
    '显示模式',
    '明暗模式',
    _AppearanceDisplayGroup(),
  ),
  'appearance-color': _SettingsGroupDesc(
    '配色',
    '主题色来源',
    _AppearanceColorGroup(),
  ),
  'appearance-background': _SettingsGroupDesc(
    '应用背景',
    '窗口透明、背景图片、顶栏与侧栏材质',
    _AppearanceBackgroundGroup(),
  ),
  'appearance-list': _SettingsGroupDesc(
    '界面动效',
    '列表滚动与页面过渡',
    _AppearanceListGroup(),
  ),
  'appearance-monet': _SettingsGroupDesc(
    '播放界面配色',
    '主题色应用范围',
    _AppearanceMonetGroup(),
  ),
  'appearance-progress': _SettingsGroupDesc(
    '进度与顶部歌词',
    '波浪进度条与顶部歌词动画',
    _AppearanceProgressGroup(),
  ),
  'appearance-player': _SettingsGroupDesc(
    '播放界面',
    '播放页背景与配色',
    _AppearancePlayerGroup(),
  ),
  'lyric-source': _SettingsGroupDesc(
    '歌词来源',
    '本地与在线歌词的查找顺序',
    _LyricSourceGroup(),
  ),
  'lyric-content': _SettingsGroupDesc(
    '歌词内容',
    '歌曲信息、文字转换与换行',
    _LyricContentGroup(),
  ),
  'lyric-writing': _SettingsGroupDesc(
    '歌词写入',
    '标签写入与外部 LRC',
    _LyricWritingGroup(),
  ),
  'lyric-effect': _SettingsGroupDesc('显示效果', '辉光、注音、上抬', _LyricEffectGroup()),
  'playback-behavior': _SettingsGroupDesc(
    '播放行为',
    '进度记忆、ReplayGain、片头空白、MIDI、切歌过渡与输出设备',
    _PlaybackBehaviorGroup(),
  ),
  'playback-lastfm': _SettingsGroupDesc(
    'Last.fm',
    '授权账号并提交播放记录',
    _PlaybackLastFmGroup(),
  ),
  'taskbar-control': _SettingsGroupDesc(
    '任务栏',
    '播放按钮与封面预览',
    _TaskbarControlGroup(),
  ),
  'inapp-hotkey': _SettingsGroupDesc('应用内快捷键', '仅在窗口前台生效', _InAppHotkeyGroup()),
  'global-hotkey': _SettingsGroupDesc('全局热键', '最小化后仍可使用', _GlobalHotkeyGroup()),
  'desktop-basic': _SettingsGroupDesc('歌词内容', '翻译、注音、歌名', _DesktopBasicGroup()),
  'desktop-display': _SettingsGroupDesc(
    '布局与动画',
    '竖排、双行、对齐',
    _DesktopDisplayGroup(),
  ),
  'desktop-window': _SettingsGroupDesc(
    '窗口行为',
    '暂停、全屏、置顶',
    _DesktopWindowGroup(),
  ),
  'desktop-style': _SettingsGroupDesc('文字样式', '字号、粗细、描边', _DesktopStyleGroup()),
  'desktop-color': _SettingsGroupDesc('颜色', '主题色或自定义', _DesktopColorGroup()),
  'advanced-system': _SettingsGroupDesc(
    '系统行为',
    '关闭窗口、防休眠、内存与日志',
    _AdvancedSystemGroup(),
  ),
  'advanced-custom': _SettingsGroupDesc(
    '媒体解析',
    '艺术家名称分隔',
    _AdvancedLibraryGroup(),
  ),
  'advanced-font': _SettingsGroupDesc('字体', '界面与歌词字体', _AdvancedFontGroup()),
  'advanced-backup': _SettingsGroupDesc(
    '备份',
    '导出与导入用户数据',
    _AdvancedBackupGroup(),
  ),
};

/// 把桌面歌词配置同步到桌面歌词窗口
void syncDesktopLyricConfig(BuildContext context) {
  final settings = AppSettings.instance;
  final service = PlayService.instance.desktopLyricService;
  if (!service.isRunning) return;
  final useMultiLineMode = settings.desktopUseMultiLineMode;
  final showDoubleLine = settings.desktopShowDoubleLine && !useMultiLineMode;
  final scheme = Theme.of(context).colorScheme;
  final colors = resolveDesktopLyricColors(
    followThemeColor: settings.desktopFollowThemeColor,
    brightnessMode: settings.desktopLyricBrightnessMode,
    scheme: scheme,
    customPlayedColor: settings.desktopPlayedColor,
    customUnplayedColor: settings.desktopUnplayedColor,
  );
  service.sendConfig(
    lyricFontSize: settings.desktopLyricFontSize,
    translationFontSize: settings.desktopTranslationFontSize,
    lyricFontWeight: settings.desktopLyricFontWeight,
    showLyricTranslation: settings.desktopShowTranslation,
    showRoman: settings.showDesktopLyricRoman,
    romanPosition: settings.desktopLyricRomanPosition,
    translationPosition: settings.desktopUseVerticalDisplayMode
        ? settings.desktopLyricTranslationPosition
        : 1,
    showNowPlayingInfo: settings.desktopShowNowPlayingInfo,
    autoHideSongInfo: settings.desktopAutoHideSongInfo,
    showNextSongPreview: settings.desktopShowNextSongPreview,
    hideOnPause: settings.desktopHideOnPause,
    lyricTextAlign: showDoubleLine && settings.desktopLyricTextAlign == 3
        ? 3
        : settings.desktopLyricTextAlign.clamp(0, 2).toInt(),
    lyricAnimation: settings.desktopLyricAnimation.index,
    enableStroke: settings.desktopEnableStroke,
    strokeColor: settings.desktopStrokeColor,
    backgroundOpacity: settings.desktopBackgroundOpacity,
    playedColor: colors.played.toARGB32(),
    unplayedColor: colors.unplayed.toARGB32(),
    followThemeColor: settings.desktopFollowThemeColor,
    iconFollowThemeColor: settings.desktopIconFollowThemeColor,
    useLightOutline: shouldUseLightDesktopLyricOutline(colors.played),
    useVerticalDisplayMode: settings.desktopUseVerticalDisplayMode,
    showDoubleLine: showDoubleLine,
    hoverHide: settings.desktopHoverHide,
    hoverUnlock: settings.desktopHoverUnlock,
    fullscreenHide: settings.desktopFullscreenHide,
    lineGap: settings.desktopLineGap,
    enablePinTop: settings.desktopEnablePinTop,
    useMultiLineMode: useMultiLineMode,
    multiLineAnimation: settings.desktopMultiLineAnimation.index,
    hidePlayedLines: settings.desktopHidePlayedLines,
    fontOpacity: settings.desktopFontOpacity,
    duetMode: settings.desktopDuetMode,
  );
}

/// 桌面歌词分组页公共行为：修改后保存并同步到桌面歌词窗口
mixin _DesktopLyricConfigMixin<T extends StatefulWidget> on State<T> {
  void updateDesktopLyricConfig(VoidCallback fn) {
    setState(fn);
    AppSettings.instance.saveSettings();
    syncDesktopLyricConfig(context);
  }
}

class _AppearanceDisplayGroup extends StatelessWidget {
  const _AppearanceDisplayGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('显示模式'),
        SizedBox(height: 4.0),
        _ThemeOptionControl(),
      ],
    );
  }
}

class _AppearanceThemeGroup extends StatelessWidget {
  const _AppearanceThemeGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('主题'),
        SizedBox(height: 4.0),
        _ThemeOptionControl(),
        SizedBox(height: 16.0),
        _ThemeColorModeControl(),
        SizedBox(height: 16.0),
        _ThemeColorSourceControl(),
      ],
    );
  }
}

class _AppearanceColorGroup extends StatelessWidget {
  const _AppearanceColorGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('配色'),
        SizedBox(height: 4.0),
        _ThemeColorModeControl(),
        SizedBox(height: 16.0),
        _ThemeColorSourceControl(),
      ],
    );
  }
}

class _AppearanceBackgroundGroup extends StatelessWidget {
  const _AppearanceBackgroundGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('应用背景'),
        SizedBox(height: 4.0),
        _AppBackgroundControl(),
        SizedBox(height: 16.0),
        _ChromeFrostedSwitch(surface: _ChromeSurface.titleBar),
        SizedBox(height: 16.0),
        _ChromeFrostedSwitch(surface: _ChromeSurface.sidebar),
      ],
    );
  }
}

class _AppearanceListGroup extends StatelessWidget {
  const _AppearanceListGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('界面动效'),
        SizedBox(height: 4.0),
        _MotionEffectSwitch(effect: _MotionEffect.stackedScroll),
        SizedBox(height: 16.0),
        _MotionEffectSwitch(effect: _MotionEffect.contentTransition),
        SizedBox(height: 16.0),
        _MotionEffectSwitch(effect: _MotionEffect.nowPlayingOpen),
        SizedBox(height: 16.0),
        _MotionEffectSwitch(effect: _MotionEffect.interactiveSurface),
        SizedBox(height: 16.0),
        _MotionEffectSwitch(effect: _MotionEffect.coverPointerSheen),
        SizedBox(height: 16.0),
        _MotionEffectSwitch(effect: _MotionEffect.detailHeaderCollapse),
        SizedBox(height: 16.0),
        _MotionEffectSwitch(effect: _MotionEffect.dataTransition),
      ],
    );
  }
}

class _AppearanceMonetGroup extends StatelessWidget {
  const _AppearanceMonetGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('播放界面配色'),
        SizedBox(height: 4.0),
        _MonetProgressBarSwitch(),
        SizedBox(height: 16.0),
        _MonetLyricsSwitch(),
        SizedBox(height: 16.0),
        _MonetTransitionSwitch(),
        SizedBox(height: 16.0),
        _MonetControlsSwitch(),
      ],
    );
  }
}

class _AlwaysShowNowPlayingControlsSwitch extends StatefulWidget {
  const _AlwaysShowNowPlayingControlsSwitch();

  @override
  State<_AlwaysShowNowPlayingControlsSwitch> createState() =>
      _AlwaysShowNowPlayingControlsSwitchState();
}

class _AlwaysShowNowPlayingControlsSwitchState
    extends State<_AlwaysShowNowPlayingControlsSwitch> {
  final settings = AppSettings.instance;

  Future<void> _setEnabled(bool value) async {
    setState(() => settings.alwaysShowNowPlayingControls = value);
    AppSettings.rebuildNotifier.rebuild();
    final saved = await settings.saveSettings();
    if (!saved && mounted) {
      setState(() => settings.alwaysShowNowPlayingControls = !value);
      AppSettings.rebuildNotifier.rebuild();
      showTextOnSnackBar('播放控件设置保存失败', variant: ToastVariant.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '播放控件常驻',
      subtitle: settings.alwaysShowNowPlayingControls
          ? '播放页控件保持显示'
          : '空闲时隐藏，鼠标移动后显示',
      action: Switch(
        value: settings.alwaysShowNowPlayingControls,
        onChanged: _setEnabled,
      ),
    );
  }
}

class _AlwaysShowNowPlayingTransportSwitch extends StatefulWidget {
  const _AlwaysShowNowPlayingTransportSwitch();

  @override
  State<_AlwaysShowNowPlayingTransportSwitch> createState() =>
      _AlwaysShowNowPlayingTransportSwitchState();
}

class _AlwaysShowNowPlayingTransportSwitchState
    extends State<_AlwaysShowNowPlayingTransportSwitch> {
  final settings = AppSettings.instance;

  Future<void> _setEnabled(bool value) async {
    setState(() => settings.alwaysShowNowPlayingTransport = value);
    AppSettings.rebuildNotifier.rebuild();
    final saved = await settings.saveSettings();
    if (!saved && mounted) {
      setState(() => settings.alwaysShowNowPlayingTransport = !value);
      AppSettings.rebuildNotifier.rebuild();
      showTextOnSnackBar('播放键设置保存失败', variant: ToastVariant.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '播放键常驻',
      subtitle: settings.alwaysShowNowPlayingTransport ? '播放键保持显示' : '鼠标移上去时显示',
      action: Switch(
        value: settings.alwaysShowNowPlayingTransport,
        onChanged: _setEnabled,
      ),
    );
  }
}

class _AppearanceProgressGroup extends StatelessWidget {
  const _AppearanceProgressGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('进度与顶部歌词'),
        SizedBox(height: 4.0),
        _WavyProgressBarSwitch(),
        SizedBox(height: 16.0),
        _TopBarLyricAnimationSelector(),
      ],
    );
  }
}

class _NowPlayingBackgroundSettings extends StatefulWidget {
  const _NowPlayingBackgroundSettings();

  @override
  State<_NowPlayingBackgroundSettings> createState() =>
      _NowPlayingBackgroundSettingsState();
}

class _NowPlayingBackgroundSettingsState
    extends State<_NowPlayingBackgroundSettings> {
  final pref = AppPreference.instance.nowPlayingPagePref;

  Future<void> _setMode(NowPlayingBackgroundMode nextMode) async {
    if (nextMode == pref.backgroundMode) return;
    setState(() => pref.backgroundMode = nextMode);
    nowPlayingBackgroundModeNotifier.value = nextMode;
    await AppPreference.instance.save();
  }

  Future<void> _setAudioReactive(bool value) async {
    if (value == pref.audioReactiveFlow) return;
    setState(() => pref.audioReactiveFlow = value);
    nowPlayingAudioReactiveFlowNotifier.value = value;
    await AppPreference.instance.save();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SettingsTile(
          description: '播放页背景',
          subtitle: switch (pref.backgroundMode) {
            NowPlayingBackgroundMode.meshGradient => '封面取色网格渐变',
            NowPlayingBackgroundMode.flowingCover => '封面律动',
          },
          action: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SegmentedButton<NowPlayingBackgroundMode>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                    value: NowPlayingBackgroundMode.meshGradient,
                    label: Text('动态背景'),
                  ),
                  ButtonSegment(
                    value: NowPlayingBackgroundMode.flowingCover,
                    label: Text('律动背景'),
                  ),
                ],
                selected: {pref.backgroundMode},
                onSelectionChanged: (selected) => _setMode(selected.first),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16.0),
        SettingsTile(
          description: '音频律动',
          subtitle: pref.audioReactiveFlow ? '背景随音频起伏' : '背景按固定节奏流动',
          action: Switch(
            value: pref.audioReactiveFlow,
            onChanged: _setAudioReactive,
          ),
        ),
      ],
    );
  }
}

class _AppearancePlayerGroup extends StatelessWidget {
  const _AppearancePlayerGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('播放界面'),
        SizedBox(height: 4.0),
        _NowPlayingBackgroundSettings(),
        SizedBox(height: 16.0),
        _CirclePlaybackCoverSwitch(),
        SizedBox(height: 16.0),
        _PauseCoverScaleSwitch(),
        SizedBox(height: 16.0),
        _WavyProgressBarSwitch(),
        SizedBox(height: 16.0),
        _SpectrumBarSwitch(),
        SizedBox(height: 16.0),
        _SpectrumBarMonetSwitch(),
        SizedBox(height: 16.0),
        _MonetProgressBarSwitch(),
        SizedBox(height: 16.0),
        _TopBarLyricAnimationSelector(),
        SizedBox(height: 16.0),
        _MonetLyricsSwitch(),
        SizedBox(height: 16.0),
        _MonetTransitionSwitch(),
        SizedBox(height: 16.0),
        _MonetControlsSwitch(),
        SizedBox(height: 16.0),
        _AlwaysShowNowPlayingControlsSwitch(),
        SizedBox(height: 16.0),
        _AlwaysShowNowPlayingTransportSwitch(),
      ],
    );
  }
}

class _LyricSourceGroup extends StatelessWidget {
  const _LyricSourceGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('来源'),
        SizedBox(height: 4.0),
        DefaultLyricSourceControl(),
      ],
    );
  }
}

class _LyricContentGroup extends StatefulWidget {
  const _LyricContentGroup();

  @override
  State<_LyricContentGroup> createState() => _LyricContentGroupState();
}

class _LyricContentGroupState extends State<_LyricContentGroup> {
  final settings = AppSettings.instance;

  Future<void> _setZhConversionMode(ZhConversionMode mode) async {
    if (mode == settings.zhConversionMode) return;
    setState(() => settings.zhConversionMode = mode);
    LyricViewController.instance.triggerRebuild();
    await settings.saveSettings();
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: [
        const SettingsSectionHeader('歌曲信息'),
        const SizedBox(height: 4.0),
        SettingsTile(
          description: '保留歌曲信息',
          subtitle: settings.keepLyricMetadata ? '显示词曲作者等信息' : '隐藏歌曲信息',
          action: Switch(
            value: settings.keepLyricMetadata,
            onChanged: (value) {
              setState(() => settings.keepLyricMetadata = value);
              settings.saveSettings();
              PlayService.instance.lyricService
                  .reloadAfterMetadataSettingChange();
            },
          ),
        ),
        const SizedBox(height: 24.0),
        const SettingsSectionHeader('长句换行'),
        const SizedBox(height: 4.0),
        SettingsTile(
          description: '平衡换行',
          subtitle: settings.lyricBalancedWrap ? '长句按宽度均衡断行' : '保持原来的排版',
          action: Switch(
            value: settings.lyricBalancedWrap,
            onChanged: (value) {
              setState(() => settings.lyricBalancedWrap = value);
              settings.saveSettings();
              LyricViewController.instance.triggerRebuild();
            },
          ),
        ),
        const SizedBox(height: 24.0),
        const SettingsSectionHeader('文字转换'),
        const SizedBox(height: 4.0),
        SettingsTile(
          description: '歌词转换',
          action: SegmentedButton<ZhConversionMode>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: ZhConversionMode.none, label: Text('不转换')),
              ButtonSegment(
                value: ZhConversionMode.traditionalToSimplified,
                label: Text('繁转简'),
              ),
              ButtonSegment(
                value: ZhConversionMode.simplifiedToTraditional,
                label: Text('简转繁'),
              ),
            ],
            selected: {settings.zhConversionMode},
            onSelectionChanged: (selection) =>
                _setZhConversionMode(selection.first),
          ),
        ),
      ],
    );
  }
}

class _LyricWritingGroup extends StatefulWidget {
  const _LyricWritingGroup();

  @override
  State<_LyricWritingGroup> createState() => _LyricWritingGroupState();
}

class _LyricWritingGroupState extends State<_LyricWritingGroup> {
  final settings = AppSettings.instance;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: [
        const SettingsSectionHeader('写入方式'),
        const SizedBox(height: 4.0),
        ..._writeFormatTiles(),
        const SizedBox(height: 24.0),
        const SettingsSectionHeader('自动写入'),
        const SizedBox(height: 4.0),
        ..._autoWriteTiles(),
      ],
    );
  }

  List<Widget> _writeFormatTiles() {
    return [
      _writeFormatTile(),
      const SizedBox(height: 16.0),
      SettingsTile(
        description: '写入翻译',
        subtitle: '写入时包含翻译行',
        action: Switch(
          value: settings.lyricTagIncludeTranslation,
          onChanged: (value) {
            setState(() => settings.lyricTagIncludeTranslation = value);
            settings.saveSettings();
          },
        ),
      ),
      const SizedBox(height: 16.0),
      SettingsTile(
        description: '写入罗马音',
        subtitle: '写入时包含罗马音行',
        action: Switch(
          value: settings.lyricTagIncludeRomanization,
          onChanged: (value) {
            setState(() => settings.lyricTagIncludeRomanization = value);
            settings.saveSettings();
          },
        ),
      ),
    ];
  }

  Widget _writeFormatTile() {
    return SettingsTile(
      description: '写入格式',
      subtitle: '写入标签或导出 LRC 时的格式',
      action: SegmentedButton<LyricTagWordFormat>(
        showSelectedIcon: false,
        segments: const [
          ButtonSegment(
            value: LyricTagWordFormat.standard,
            label: Text('标准 LRC'),
          ),
          ButtonSegment(
            value: LyricTagWordFormat.wordByWord,
            label: Text('逐字 LRC'),
          ),
          ButtonSegment(
            value: LyricTagWordFormat.enhanced,
            label: Text('增强 LRC'),
          ),
        ],
        selected: {settings.lyricTagWordFormat},
        onSelectionChanged: (selection) {
          setState(() => settings.lyricTagWordFormat = selection.first);
          settings.saveSettings();
        },
      ),
    );
  }

  List<Widget> _autoWriteTiles() {
    final mode = settings.lyricWriteMode;
    return [
      SettingsTile(
        description: '写入策略',
        subtitle: switch (mode) {
          LyricWriteMode.ask => '空标签时询问是否写入',
          LyricWriteMode.auto => '空标签自动写入，已有歌词仍会询问覆盖',
          LyricWriteMode.always => '直接覆盖写入，不弹出提示',
          LyricWriteMode.off => '不写标签、不弹出提示',
        },
        action: SegmentedButton<LyricWriteMode>(
          showSelectedIcon: false,
          segments: const [
            ButtonSegment(value: LyricWriteMode.ask, label: Text('询问')),
            ButtonSegment(value: LyricWriteMode.auto, label: Text('自动')),
            ButtonSegment(value: LyricWriteMode.always, label: Text('始终')),
            ButtonSegment(value: LyricWriteMode.off, label: Text('关闭')),
          ],
          selected: {mode},
          onSelectionChanged: (selection) {
            setState(() => settings.lyricWriteMode = selection.first);
            settings.saveSettings();
            PlayService.instance.lyricService.resetLyricWritePrompts();
          },
        ),
      ),
      if (mode != LyricWriteMode.off) ...[
        const SizedBox(height: 16.0),
        _writeDelayTile(),
        const SizedBox(height: 16.0),
        SettingsTile(
          description: '写入 TTML 歌词',
          subtitle: '网络歌词为 TTML 格式时是否写入标签',
          action: Switch(
            value: settings.writeTtmlLyricToTag,
            onChanged: (value) {
              setState(() => settings.writeTtmlLyricToTag = value);
              settings.saveSettings();
            },
          ),
        ),
      ],
      const SizedBox(height: 16.0),
      SettingsTile(
        description: '自动保存外部 LRC',
        subtitle: '保存到歌曲目录，覆盖前备份原文件',
        action: Switch(
          value: settings.autoSaveExternalLyric,
          onChanged: (value) {
            setState(() => settings.autoSaveExternalLyric = value);
            settings.saveSettings();
          },
        ),
      ),
    ];
  }

  Widget _writeDelayTile() {
    final auto =
        settings.lyricWriteMode == LyricWriteMode.auto ||
        settings.lyricWriteMode == LyricWriteMode.always;
    final delay = auto
        ? settings.autoWriteLyricToTagDelay
        : settings.promptWriteLyricToTagDelay;
    return SettingsTile(
      description: auto ? '自动写入延迟' : '提示延迟',
      subtitle: auto ? '获取后等待 $delay 秒再写入' : '获取后等待 $delay 秒再提示',
      action: SizedBox(
        width: 140,
        child: Slider(
          value: delay.toDouble(),
          min: auto ? 10 : 5,
          max: auto ? 120 : 60,
          divisions: 11,
          label: '$delay秒',
          onChanged: (value) {
            setState(() {
              if (settings.lyricWriteMode == LyricWriteMode.auto ||
                  settings.lyricWriteMode == LyricWriteMode.always) {
                settings.autoWriteLyricToTagDelay = value.round();
              } else {
                settings.promptWriteLyricToTagDelay = value.round();
              }
            });
            settings.saveSettings();
          },
        ),
      ),
    );
  }
}

class _LyricEffectGroup extends StatelessWidget {
  const _LyricEffectGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('显示效果'),
        SizedBox(height: 4.0),
        _DuetModeSwitch(),
        SizedBox(height: 16.0),
        _GlowEffectSwitch(),
        SizedBox(height: 16.0),
        _RubyPositionSetting(),
        SizedBox(height: 16.0),
        _StaggerStyleSelector(),
        SizedBox(height: 16.0),
        _DurationFeatherSwitch(),
        SizedBox(height: 16.0),
        _LiftStyleSelector(),
      ],
    );
  }
}

class _PlaybackBehaviorGroup extends StatelessWidget {
  const _PlaybackBehaviorGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('播放行为'),
        SizedBox(height: 4.0),
        RememberPlaybackPositionControl(),
        SizedBox(height: 16.0),
        ReplayGainControl(),
        SizedBox(height: 16.0),
        SkipLeadingSilenceControl(),
        SizedBox(height: 16.0),
        MidiSoundfontControl(),
        SizedBox(height: 16.0),
        TransitionControl(),
        SizedBox(height: 16.0),
        AudioOutputSettingsPanel(),
      ],
    );
  }
}

class _PlaybackLastFmGroup extends StatelessWidget {
  const _PlaybackLastFmGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('Last.fm'),
        SizedBox(height: 4.0),
        LastFmSettingsPanel(),
      ],
    );
  }
}

class _TaskbarControlGroup extends StatelessWidget {
  const _TaskbarControlGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('任务栏'),
        SizedBox(height: 4.0),
        _TaskbarThumbnailControl(),
      ],
    );
  }
}

class _InAppHotkeyGroup extends StatelessWidget {
  const _InAppHotkeyGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('应用内快捷键'),
        SizedBox(height: 4.0),
        HotkeySettingsPanel(),
      ],
    );
  }
}

class _GlobalHotkeyGroup extends StatelessWidget {
  const _GlobalHotkeyGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('全局热键'),
        SizedBox(height: 4.0),
        GlobalHotkeySettingsPanel(),
      ],
    );
  }
}

class _DesktopBasicGroup extends StatefulWidget {
  const _DesktopBasicGroup();

  @override
  State<_DesktopBasicGroup> createState() => _DesktopBasicGroupState();
}

class _DesktopBasicGroupState extends State<_DesktopBasicGroup>
    with _DesktopLyricConfigMixin {
  final settings = AppSettings.instance;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: [
        const SettingsSectionHeader('歌词内容'),
        const SizedBox(height: 4.0),
        SettingsTile(
          description: '歌词翻译',
          action: Switch(
            value: settings.desktopShowTranslation,
            onChanged: (v) => updateDesktopLyricConfig(
              () => settings.desktopShowTranslation = v,
            ),
          ),
        ),
        const SizedBox(height: 16),
        SettingsTile(
          description: '注音',
          action: Switch(
            value: settings.showDesktopLyricRoman,
            onChanged: (v) => updateDesktopLyricConfig(
              () => settings.showDesktopLyricRoman = v,
            ),
          ),
        ),
        const SizedBox(height: 16),
        SettingsTile(
          description: '歌曲信息',
          subtitle: settings.desktopShowNowPlayingInfo ? '显示歌曲标题和艺人' : '隐藏',
          action: Switch(
            value: settings.desktopShowNowPlayingInfo,
            onChanged: (v) => updateDesktopLyricConfig(
              () => settings.desktopShowNowPlayingInfo = v,
            ),
          ),
        ),
        if (settings.desktopShowNowPlayingInfo) ...[
          const SizedBox(height: 16),
          SettingsTile(
            description: '歌曲信息自动隐藏',
            subtitle: '换歌时显示 5 秒后淡出',
            action: Switch(
              value: settings.desktopAutoHideSongInfo,
              onChanged: (v) => updateDesktopLyricConfig(
                () => settings.desktopAutoHideSongInfo = v,
              ),
            ),
          ),
          const SizedBox(height: 16),
          SettingsTile(
            description: '下一首预告',
            subtitle: '唱完前 5 秒显示下一首',
            action: Switch(
              value: settings.desktopShowNextSongPreview,
              onChanged: (v) => updateDesktopLyricConfig(
                () => settings.desktopShowNextSongPreview = v,
              ),
            ),
          ),
          const SizedBox(height: 16),
          // 对唱模式：渲染侧未实现，暂不展示开关
          // SettingsTile(
          //   description: '对唱模式',
          //   subtitle: '识别「歌手：」前缀，拆分为主/次文本分角色显示',
          //   action: Switch(
          //     value: settings.desktopDuetMode,
          //     onChanged: (v) => updateDesktopLyricConfig(
          //       () => settings.desktopDuetMode = v,
          //     ),
          //   ),
          // ),
        ],
      ],
    );
  }
}

class _DesktopDisplayGroup extends StatefulWidget {
  const _DesktopDisplayGroup();

  @override
  State<_DesktopDisplayGroup> createState() => _DesktopDisplayGroupState();
}

class _DesktopDisplayGroupState extends State<_DesktopDisplayGroup>
    with _DesktopLyricConfigMixin {
  final settings = AppSettings.instance;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: [
        const SettingsSectionHeader('布局与动画'),
        const SizedBox(height: 4.0),
        ..._translationPositionTiles(),
        ..._romanPositionTiles(),
        const SizedBox(height: 16),
        ..._layoutSwitchTiles(),
        ..._lineGapTiles(),
        _alignTile(),
        ..._switchAnimationTiles(),
        ..._multiLineTiles(),
      ],
    );
  }

  List<Widget> _translationPositionTiles() {
    if (!(settings.desktopShowTranslation &&
        settings.desktopUseVerticalDisplayMode)) {
      return const [];
    }
    return [
      SettingsTile(
        description: '翻译位置',
        action: SegmentedButton<int>(
          showSelectedIcon: false,
          segments: const [
            ButtonSegment(value: 0, label: Text('原文之前')),
            ButtonSegment(value: 1, label: Text('原文之后')),
          ],
          selected: {settings.desktopLyricTranslationPosition},
          onSelectionChanged: (v) => updateDesktopLyricConfig(
            () => settings.desktopLyricTranslationPosition = v.first,
          ),
        ),
      ),
      const SizedBox(height: 16),
    ];
  }

  List<Widget> _romanPositionTiles() {
    if (!settings.showDesktopLyricRoman) return const [];
    return [
      SettingsTile(
        description: '注音位置',
        action: SegmentedButton<int>(
          showSelectedIcon: false,
          segments: [
            const ButtonSegment(value: 0, label: Text('歌词上方')),
            const ButtonSegment(value: 1, label: Text('歌词下方')),
            if (settings.desktopShowTranslation)
              const ButtonSegment(value: 2, label: Text('翻译下方')),
          ],
          selected: {
            settings.desktopShowTranslation ||
                    settings.desktopLyricRomanPosition != 2
                ? settings.desktopLyricRomanPosition
                : 1,
          },
          onSelectionChanged: (v) => updateDesktopLyricConfig(
            () => settings.desktopLyricRomanPosition = v.first,
          ),
        ),
      ),
      const SizedBox(height: 16),
    ];
  }

  List<Widget> _layoutSwitchTiles() {
    return [
      SettingsTile(
        description: '竖排显示',
        subtitle: '歌词逐字竖排，英文和数字横排旋转',
        action: Switch(
          value: settings.desktopUseVerticalDisplayMode,
          onChanged: (v) => updateDesktopLyricConfig(
            () => settings.desktopUseVerticalDisplayMode = v,
          ),
        ),
      ),
      const SizedBox(height: 16),
      SettingsTile(
        description: '双行显示',
        subtitle: '同时显示当前行和下一行歌词',
        action: Switch(
          value: settings.desktopShowDoubleLine,
          onChanged: (v) => updateDesktopLyricConfig(() {
            settings.desktopShowDoubleLine = v;
            if (v) settings.desktopUseMultiLineMode = false;
            if (!v && settings.desktopLyricTextAlign == 3) {
              settings.desktopLyricTextAlign = 1;
            }
          }),
        ),
      ),
      const SizedBox(height: 16),
      SettingsTile(
        description: '多行模式',
        action: Switch(
          value: settings.desktopUseMultiLineMode,
          onChanged: (v) => updateDesktopLyricConfig(() {
            settings.desktopUseMultiLineMode = v;
            if (v) settings.desktopShowDoubleLine = false;
          }),
        ),
      ),
      const SizedBox(height: 16),
    ];
  }

  List<Widget> _lineGapTiles() {
    if (!settings.desktopUseMultiLineMode) return const [];
    return [
      SettingsTile(
        description: '歌词行距',
        subtitle: '${settings.desktopLineGap.toStringAsFixed(0)}px',
        action: SizedBox(
          width: 180,
          child: Slider(
            value: settings.desktopLineGap,
            min: 0,
            max: 16,
            divisions: 16,
            label: '${settings.desktopLineGap.toStringAsFixed(0)}px',
            onChanged: (v) {
              setState(() => settings.desktopLineGap = v);
              syncDesktopLyricConfig(context);
            },
            onChangeEnd: (_) => settings.saveSettings(),
          ),
        ),
      ),
      const SizedBox(height: 16),
    ];
  }

  Widget _alignTile() {
    return SettingsTile(
      description: '文字对齐',
      action: SegmentedButton<int>(
        showSelectedIcon: false,
        segments: [
          const ButtonSegment(value: 0, label: Text('左')),
          const ButtonSegment(value: 1, label: Text('中')),
          const ButtonSegment(value: 2, label: Text('右')),
          if (settings.desktopShowDoubleLine)
            const ButtonSegment(value: 3, label: Text('交错')),
        ],
        selected: {
          settings.desktopShowDoubleLine || settings.desktopLyricTextAlign != 3
              ? settings.desktopLyricTextAlign
              : 1,
        },
        onSelectionChanged: (v) => updateDesktopLyricConfig(
          () => settings.desktopLyricTextAlign = v.first,
        ),
      ),
    );
  }

  List<Widget> _switchAnimationTiles() {
    if (settings.desktopUseMultiLineMode) return const [];
    const animationItems = {
      DesktopLyricAnimation.slideUp: '上划',
      DesktopLyricAnimation.slideDown: '下划',
      DesktopLyricAnimation.slideLeft: '左划',
      DesktopLyricAnimation.slideRight: '右划',
      DesktopLyricAnimation.fade: '淡入淡出',
      DesktopLyricAnimation.absorb: '吸收',
    };
    return [
      const SizedBox(height: 16),
      SettingsTile(
        description: '切换动画',
        action: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SegmentedButton<DesktopLyricAnimation>(
                segments: [
                  for (final entry in animationItems.entries)
                    ButtonSegment(value: entry.key, label: Text(entry.value)),
                ],
                selected: {settings.desktopLyricAnimation},
                onSelectionChanged: (value) => updateDesktopLyricConfig(
                  () => settings.desktopLyricAnimation = value.first,
                ),
                showSelectedIcon: false,
              ),
            ),
          ],
        ),
      ),
    ];
  }

  List<Widget> _multiLineTiles() {
    if (!settings.desktopUseMultiLineMode) return const [];
    return [
      const SizedBox(height: 16),
      SettingsTile(
        description: '隐藏已播放歌词',
        action: Switch(
          value: settings.desktopHidePlayedLines,
          onChanged: (value) => updateDesktopLyricConfig(
            () => settings.desktopHidePlayedLines = value,
          ),
        ),
      ),
      if (!settings.desktopShowDoubleLine) ...[
        const SizedBox(height: 16),
        SettingsTile(
          description: '行切换动画',
          action: SegmentedButton<LyricStaggerStyle>(
            segments: const [
              ButtonSegment(value: LyricStaggerStyle.smooth, label: Text('平滑')),
              ButtonSegment(value: LyricStaggerStyle.spring, label: Text('弹簧')),
            ],
            selected: {settings.desktopMultiLineAnimation},
            onSelectionChanged: (value) => updateDesktopLyricConfig(
              () => settings.desktopMultiLineAnimation = value.first,
            ),
            showSelectedIcon: false,
          ),
        ),
      ],
    ];
  }
}

class _DesktopWindowGroup extends StatefulWidget {
  const _DesktopWindowGroup();

  @override
  State<_DesktopWindowGroup> createState() => _DesktopWindowGroupState();
}

class _DesktopWindowGroupState extends State<_DesktopWindowGroup>
    with _DesktopLyricConfigMixin {
  final settings = AppSettings.instance;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: [
        const SettingsSectionHeader('窗口行为'),
        const SizedBox(height: 4.0),
        SettingsTile(
          description: '暂停时隐藏',
          action: Switch(
            value: settings.desktopHideOnPause,
            onChanged: (v) =>
                updateDesktopLyricConfig(() => settings.desktopHideOnPause = v),
          ),
        ),
        const SizedBox(height: 16),
        SettingsTile(
          description: '锁定后鼠标移入时隐藏',
          action: Switch(
            value: settings.desktopHoverHide,
            onChanged: (v) =>
                updateDesktopLyricConfig(() => settings.desktopHoverHide = v),
          ),
        ),
        const SizedBox(height: 16),
        SettingsTile(
          description: '悬停解锁',
          subtitle: '锁定后鼠标停一会显示解锁按钮',
          action: Switch(
            value: settings.desktopHoverUnlock,
            onChanged: (v) =>
                updateDesktopLyricConfig(() => settings.desktopHoverUnlock = v),
          ),
        ),
        const SizedBox(height: 16),
        SettingsTile(
          description: '全屏时隐藏',
          action: Switch(
            value: settings.desktopFullscreenHide,
            onChanged: (v) => updateDesktopLyricConfig(
              () => settings.desktopFullscreenHide = v,
            ),
          ),
        ),
        const SizedBox(height: 16),
        SettingsTile(
          description: '启动时恢复上次状态',
          subtitle: '上次退出时开着，启动后自动开启',
          action: Switch(
            value: settings.desktopLyricRestoreOnLaunch,
            onChanged: (v) => updateDesktopLyricConfig(
              () => settings.desktopLyricRestoreOnLaunch = v,
            ),
          ),
        ),
        const SizedBox(height: 16),
        SettingsTile(
          description: '置顶显示',
          action: Switch(
            value: settings.desktopEnablePinTop,
            onChanged: (v) => updateDesktopLyricConfig(
              () => settings.desktopEnablePinTop = v,
            ),
          ),
        ),
      ],
    );
  }
}

class _DesktopStyleGroup extends StatefulWidget {
  const _DesktopStyleGroup();

  @override
  State<_DesktopStyleGroup> createState() => _DesktopStyleGroupState();
}

class _DesktopStyleGroupState extends State<_DesktopStyleGroup>
    with _DesktopLyricConfigMixin {
  final settings = AppSettings.instance;

  void _saveAndSync() {
    settings.saveSettings();
    syncDesktopLyricConfig(context);
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: [
        const SettingsSectionHeader('文字样式'),
        const SizedBox(height: 8),
        const _DesktopLyricPreview(),
        ..._styleSliderTiles(),
        const SizedBox(height: 16),
        SettingsTile(
          description: '文字描边',
          action: Switch(
            value: settings.desktopEnableStroke,
            onChanged: (value) => updateDesktopLyricConfig(
              () => settings.desktopEnableStroke = value,
            ),
          ),
        ),
        if (settings.desktopEnableStroke) ...[
          const SizedBox(height: 16),
          _DesktopColorSetting(
            label: '描边颜色',
            color: settings.desktopStrokeColor,
            opacity: ((settings.desktopStrokeColor >> 24) & 0xFF) / 255.0,
            onPickColor: _pickStrokeColor,
          ),
        ],
      ],
    );
  }

  Future<void> _pickStrokeColor() async {
    final current = settings.desktopStrokeColor;
    final result = await showDialog<_DesktopColorResult>(
      context: context,
      builder: (context) => _DesktopColorPickerDialog(
        initialColor: Color(current.toUnsigned(32)),
        initialOpacity: ((current >> 24) & 0xFF) / 255.0,
        label: '选择描边颜色',
      ),
    );
    if (!mounted || result == null) return;
    final alpha = (result.opacity * 255).round().clamp(0, 255);
    final argb = (alpha << 24) | (result.color.toARGB32() & 0x00FFFFFF);
    updateDesktopLyricConfig(() => settings.desktopStrokeColor = argb);
  }

  List<Widget> _styleSliderTiles() {
    return [..._fontSizeSliderTiles(), ..._weightOpacitySliderTiles()];
  }

  List<Widget> _fontSizeSliderTiles() {
    return [
      const SizedBox(height: 16),
      _styleSlider(
        description: '歌词字号',
        subtitle: '${settings.desktopLyricFontSize.toStringAsFixed(0)}px',
        value: settings.desktopLyricFontSize,
        min: 14,
        max: 48,
        divisions: 34,
        label: '${settings.desktopLyricFontSize.toStringAsFixed(0)}px',
        onChanged: (v) => setState(() {
          settings.desktopLyricFontSize = v;
          settings.desktopTranslationFontSize = (v - 4).clamp(10, 44);
        }),
        onChangeEnd: (_) => _saveAndSync(),
      ),
      const SizedBox(height: 16),
      _styleSlider(
        description: '翻译/注音字号',
        subtitle: '${settings.desktopTranslationFontSize.toStringAsFixed(0)}px',
        value: settings.desktopTranslationFontSize,
        min: 10,
        max: 44,
        divisions: 34,
        label: '${settings.desktopTranslationFontSize.toStringAsFixed(0)}px',
        onChanged: (v) =>
            setState(() => settings.desktopTranslationFontSize = v),
        onChangeEnd: (_) => _saveAndSync(),
      ),
    ];
  }

  List<Widget> _weightOpacitySliderTiles() {
    return [
      const SizedBox(height: 16),
      _styleSlider(
        description: '字重',
        subtitle: '${settings.desktopLyricFontWeight}',
        value: settings.desktopLyricFontWeight.toDouble(),
        min: 100,
        max: 900,
        divisions: 8,
        label: '${settings.desktopLyricFontWeight}',
        onChanged: (v) =>
            setState(() => settings.desktopLyricFontWeight = v.round()),
        onChangeEnd: (_) => _saveAndSync(),
      ),
      const SizedBox(height: 16),
      _styleSlider(
        description: '文字透明度',
        subtitle: '${(settings.desktopFontOpacity * 100).round()}%',
        value: settings.desktopFontOpacity,
        min: 0,
        max: 1,
        divisions: 20,
        label: '${(settings.desktopFontOpacity * 100).round()}%',
        onChanged: (value) {
          setState(() => settings.desktopFontOpacity = value);
          syncDesktopLyricConfig(context);
        },
        onChangeEnd: (_) => settings.saveSettings(),
      ),
    ];
  }

  Widget _styleSlider({
    required String description,
    required String subtitle,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required String label,
    required ValueChanged<double> onChanged,
    required ValueChanged<double> onChangeEnd,
  }) {
    return SettingsTile(
      description: description,
      subtitle: subtitle,
      action: SizedBox(
        width: 160,
        child: Slider(
          value: value,
          min: min,
          max: max,
          divisions: divisions,
          label: label,
          onChanged: onChanged,
          onChangeEnd: onChangeEnd,
        ),
      ),
    );
  }
}

class _DesktopColorGroup extends StatefulWidget {
  const _DesktopColorGroup();

  @override
  State<_DesktopColorGroup> createState() => _DesktopColorGroupState();
}

class _DesktopColorGroupState extends State<_DesktopColorGroup> {
  final settings = AppSettings.instance;
  double _playedOpacity = 1.0;
  double _unplayedOpacity = 1.0;

  @override
  void initState() {
    super.initState();
    _playedOpacity = _alphaFromColor(settings.desktopPlayedColor);
    _unplayedOpacity = _alphaFromColor(settings.desktopUnplayedColor);
  }

  double _alphaFromColor(int? color) {
    if (color == null) return 1.0;
    return ((color >> 24) & 0xFF) / 255.0;
  }

  Future<void> _pickDesktopColor(
    int? current,
    double opacity,
    ValueChanged<int> onPicked,
    ValueChanged<double> onChangedOpacity,
  ) async {
    final initial = current != null
        ? Color(current.toUnsigned(32))
        : Theme.of(context).colorScheme.primary;
    final result = await showDialog<_DesktopColorResult>(
      context: context,
      builder: (context) => _DesktopColorPickerDialog(
        initialColor: initial,
        initialOpacity: opacity,
        label: '选择颜色',
      ),
    );
    if (!mounted || result == null) return;
    final alpha = (result.opacity * 255).round().clamp(0, 255);
    final argb = (alpha << 24) | (result.color.toARGB32() & 0x00FFFFFF);
    _update(() {
      onPicked(argb);
      onChangedOpacity(result.opacity);
    });
  }

  void _update(VoidCallback fn) {
    setState(fn);
    AppSettings.instance.saveSettings();
    syncDesktopLyricConfig(context);
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: [
        const SettingsSectionHeader('颜色'),
        const SizedBox(height: 4.0),
        SettingsTile(
          description: '跟随主题色',
          action: Switch(
            value: settings.desktopFollowThemeColor,
            onChanged: (v) => _update(() {
              settings.desktopFollowThemeColor = v;
            }),
          ),
        ),
        const SizedBox(height: 16),
        SettingsTile(
          description: '图标跟随主题色',
          action: Switch(
            value: settings.desktopIconFollowThemeColor,
            onChanged: (v) => _update(() {
              settings.desktopIconFollowThemeColor = v;
            }),
          ),
        ),
        if (!settings.desktopFollowThemeColor) ..._customDesktopColorTiles(),
      ],
    );
  }

  List<Widget> _customDesktopColorTiles() {
    return [
      const SizedBox(height: 16),
      _brightnessModeTile(),
      const SizedBox(height: 16),
      _DesktopColorSetting(
        label: '已播放颜色',
        color: settings.desktopPlayedColor,
        opacity: _playedOpacity,
        onPickColor: () => _pickDesktopColor(
          settings.desktopPlayedColor,
          _playedOpacity,
          (color) => settings.desktopPlayedColor = color,
          (opacity) => _playedOpacity = opacity,
        ),
      ),
      const SizedBox(height: 16),
      _DesktopColorSetting(
        label: '未播放颜色',
        color: settings.desktopUnplayedColor,
        opacity: _unplayedOpacity,
        onPickColor: () => _pickDesktopColor(
          settings.desktopUnplayedColor,
          _unplayedOpacity,
          (color) => settings.desktopUnplayedColor = color,
          (opacity) => _unplayedOpacity = opacity,
        ),
      ),
    ];
  }

  Widget _brightnessModeTile() {
    return SettingsTile(
      description: '明暗配色',
      action: SegmentedButton<DesktopLyricBrightnessMode>(
        showSelectedIcon: false,
        segments: const [
          ButtonSegment(
            value: DesktopLyricBrightnessMode.follow,
            label: Text('跟随'),
          ),
          ButtonSegment(
            value: DesktopLyricBrightnessMode.light,
            label: Text('浅色'),
          ),
          ButtonSegment(
            value: DesktopLyricBrightnessMode.dark,
            label: Text('深色'),
          ),
        ],
        selected: {settings.desktopLyricBrightnessMode},
        onSelectionChanged: (value) => _update(() {
          settings.desktopLyricBrightnessMode = value.first;
          settings.desktopPlayedColor = null;
          settings.desktopUnplayedColor = null;
          _playedOpacity = 1.0;
          _unplayedOpacity = 1.0;
        }),
      ),
    );
  }
}

class _AdvancedSystemGroup extends StatelessWidget {
  const _AdvancedSystemGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('系统行为'),
        SizedBox(height: 4.0),
        _WindowCloseBehaviorControl(),
        SizedBox(height: 16.0),
        _WindowAlwaysOnTopControl(),
        SizedBox(height: 16.0),
        _PreventSleepOnNowPlayingControl(),
        SizedBox(height: 16.0),
        _AggressiveMemoryTrimControl(),
        SizedBox(height: 16.0),
        AudioEchoLogRecordControl(),
      ],
    );
  }
}

class _AdvancedLibraryGroup extends StatelessWidget {
  const _AdvancedLibraryGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('媒体解析'),
        SizedBox(height: 4.0),
        ArtistSeparatorEditor(),
        SizedBox(height: 16.0),
        FeatArtistSplitSwitch(),
        SizedBox(height: 16.0),
        ArtistNoSplitEditor(),
        SizedBox(height: 16.0),
        ArtistAliasEditor(),
      ],
    );
  }
}

class _AdvancedFontGroup extends StatelessWidget {
  const _AdvancedFontGroup();

  @override
  Widget build(BuildContext context) {
    final followsUi = context.watch<ThemeProvider>().lyricFontFollowsUi;
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: [
        const SettingsSectionHeader('字体'),
        const SizedBox(height: 4.0),
        const _FontPreviewCard(),
        const SizedBox(height: 16.0),
        const _FontPickerTile(target: _FontTarget.ui),
        const SizedBox(height: 16.0),
        const _LyricFontFollowsUiSwitch(),
        if (!followsUi) ...[
          const SizedBox(height: 16.0),
          const _FontPickerTile(target: _FontTarget.lyric),
        ],
      ],
    );
  }
}

class _AdvancedBackupGroup extends StatelessWidget {
  const _AdvancedBackupGroup();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 96.0, right: 20),
      children: const [
        SettingsSectionHeader('备份'),
        SizedBox(height: 4.0),
        BackupSettingsPanel(),
      ],
    );
  }
}
