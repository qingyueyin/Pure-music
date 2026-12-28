import 'dart:async';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/native/folder_picker_windows.dart';
import 'package:pure_music/core/list_action_state.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/core/window_lifecycle.dart';
import 'package:pure_music/component/build_index_state_view.dart';
import 'package:pure_music/component/index_progress_view.dart';
import 'package:pure_music/component/motion.dart';
import 'package:pure_music/library/audio_library.dart';
import 'package:pure_music/library/playlist.dart';
import 'package:pure_music/lyric/lyric_source.dart';
import 'package:pure_music/core/paths.dart' as app_paths;
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:window_manager/window_manager.dart';

class WelcomingPage extends StatelessWidget {
  const WelcomingPage({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: scheme.surface,
      appBar: const PreferredSize(
        preferredSize: Size.fromHeight(48.0),
        child: _TitleBar(),
      ),
      body: LayoutBuilder(
        builder: (context, constraints) => _welcomeBody(scheme, constraints),
      ),
    );
  }


  Widget _welcomeBody(ColorScheme scheme, BoxConstraints constraints) {
    final horizontalPadding = constraints.maxWidth < 520 ? 20.0 : 48.0;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        horizontalPadding,
        24.0,
        horizontalPadding,
        24.0,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: (constraints.maxHeight - 48.0).clamp(0.0, double.infinity),
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560.0),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _headline(scheme),
                const SizedBox(height: 16),
                const FolderSelectorView(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _headline(ColorScheme scheme) {
    return Column(
      children: [
        Text(
          '你的音乐放在哪些文件夹呢？',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: scheme.onSurface,
            fontWeight: AppType.weightBold,
            fontSize: AppType.hero,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          '软件会扫描这些文件夹（包括所有子文件夹）下的音乐并建立索引。',
          textAlign: TextAlign.center,
          style: TextStyle(color: scheme.onSurface),
        ),
      ],
    );
  }
}

class FolderSelectorView extends StatefulWidget {
  const FolderSelectorView({super.key});

  @override
  State<FolderSelectorView> createState() => _FolderSelectorViewState();
}

class _FolderSelectorViewState extends State<FolderSelectorView> {
  bool selecting = true;
  bool _isCommittingChoice = false;
  bool _isPickingFolder = false;
  final List<String> folders = [];
  late final applicationSupportDirectory = getAppDataDir();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final viewSize = MediaQuery.sizeOf(context);
    final width = (viewSize.width - 80.0).clamp(280.0, 400.0).toDouble();
    final height = (viewSize.height - 260.0).clamp(260.0, 400.0).toDouble();
    return SizedBox(
      width: width,
      height: height,
      child: AnimatedSwitcher(
        duration: MotionDuration.xFast,
        switchInCurve: MotionCurve.standard,
        switchOutCurve: MotionCurve.standard,
        child: selecting ? folderSelector(scheme) : _indexBuilder(),
      ),
    );
  }

  Widget _indexBuilder() {
    return FutureBuilder(
      future: applicationSupportDirectory,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (!snapshot.hasData) {
          return const Center(
            child: IndexProgressView(errorMessage: appDataDirError),
          );
        }
        return BuildIndexStateView(
          indexPath: snapshot.data!,
          folders: folders,
          whenIndexBuilt: () => _onIndexBuilt(context),
        );
      },
    );
  }

  Future<void> _onIndexBuilt(BuildContext context) async {
    final preference = AppPreference.instance;
    await Future.wait([
      AudioLibrary.initFromIndex(),
      readPlaylists(),
      readLyricSources(),
    ]);
    if (WindowLifecycleService.instance.isExiting) return;
    final settingsSaved = await AppSettings.instance.saveSettings();
    if (!settingsSaved) {
      throw StateError('保存应用设置失败');
    }
    if (WindowLifecycleService.instance.isExiting) return;
    final oldUserFolders = List<String>.from(preference.userFolders);
    preference.userFolders = List.from(folders);
    final preferenceSaved = await preference.save();
    if (!preferenceSaved) {
      preference.userFolders = oldUserFolders;
      throw StateError('保存文件夹设置失败');
    }
    if (WindowLifecycleService.instance.isExiting) return;
    WindowLifecycleService.instance.markLibraryReady();
    if (context.mounted) {
      context.go(app_paths.AUDIOS_PAGE);
    }
  }

  Widget folderSelector(ColorScheme scheme) {
    return Column(
      children: [
        Wrap(
          spacing: 8.0,
          runSpacing: 8.0,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _addFolderButton(),
            if (folders.isNotEmpty) _FolderCountPill(count: folders.length),
            if (folders.isEmpty) _skipButton() else _scanButton(),
          ],
        ),
        const SizedBox(height: 16.0),
        Expanded(child: _folderList(scheme)),
      ],
    );
  }

  Widget _addFolderButton() {
    return FilledButton.icon(
      onPressed: _isCommittingChoice || _isPickingFolder ? null : _pickFolders,
      icon: _isPickingFolder
          ? const SizedBox(
              width: 18.0,
              height: 18.0,
              child: CircularProgressIndicator(strokeWidth: 2.0),
            )
          : const Icon(Symbols.create_new_folder),
      label: Text(_isPickingFolder ? '选择中' : '添加文件夹'),
    );
  }

  Future<void> _pickFolders() async {
    setState(() => _isPickingFolder = true);
    await Future<void>.delayed(Duration.zero);
    try {
      final paths = pickMultipleDirectories(title: '选择文件夹');
      if (paths.isEmpty || !mounted) return;
      final nextFolders = appendUniquePendingFolders(
        current: folders,
        incoming: paths,
      );
      setState(() {
        folders
          ..clear()
          ..addAll(nextFolders);
      });
    } finally {
      if (mounted) {
        setState(() => _isPickingFolder = false);
      }
    }
  }

  Widget _skipButton() {
    return FilledButton.tonalIcon(
      onPressed: _isCommittingChoice || _isPickingFolder
          ? null
          : _skipWithoutScan,
      icon: _isCommittingChoice
          ? const SizedBox(
              width: 18.0,
              height: 18.0,
              child: CircularProgressIndicator(strokeWidth: 2.0),
            )
          : const Icon(Symbols.skip_next),
      label: Text(_isCommittingChoice ? '准备中' : '跳过'),
    );
  }

  Future<void> _skipWithoutScan() async {
    setState(() => _isCommittingChoice = true);
    try {
      await Future.wait([readPlaylists(), readLyricSources()]);
      if (WindowLifecycleService.instance.isExiting) return;
      final preference = AppPreference.instance;
      final oldUserFolders = List<String>.from(preference.userFolders);
      preference.userFolders = List.from(folders);
      final saved = await preference.save();
      if (!saved) {
        preference.userFolders = oldUserFolders;
        throw StateError('保存文件夹设置失败');
      }
      if (WindowLifecycleService.instance.isExiting) return;
      WindowLifecycleService.instance.markLibraryReady();
      if (mounted) {
        context.go(app_paths.AUDIOS_PAGE);
      }
    } finally {
      if (mounted) {
        setState(() => _isCommittingChoice = false);
      }
    }
  }


  Future<void> _beginScan() async {
    setState(() => _isCommittingChoice = true);
    try {
      if (mounted) setState(() => selecting = false);
    } finally {
      if (mounted && selecting) {
        setState(() => _isCommittingChoice = false);
      }
    }
  }

  Widget _scanIcon() {
    if (!_isCommittingChoice) return const Icon(Symbols.travel_explore);
    return const SizedBox(
      width: 18.0,
      height: 18.0,
      child: CircularProgressIndicator(strokeWidth: 2.0),
    );
  }

  Widget _scanButton() {
    return FilledButton.icon(
      onPressed: _isCommittingChoice || _isPickingFolder ? null : _beginScan,
      icon: _scanIcon(),
      label: Text(_isCommittingChoice ? '准备中' : '扫描'),
    );
  }


  void _removeFolder(int i) {
    setState(() => folders.removeAt(i));
  }

  Widget _folderList(ColorScheme scheme) {
    if (folders.isEmpty) return const _EmptyFolderState();
    return ListView.builder(
      itemCount: folders.length,
      itemBuilder: (context, i) => Material(
        type: MaterialType.transparency,
        shape: RoundedRectangleBorder(borderRadius: AppRadius.smCircular),
        clipBehavior: Clip.hardEdge,
        child: ListTile(
          title: Text(
            AppPreference.instance.folderAliases[pendingFolderKey(
                  folders[i],
                )] ??
                folders[i],
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: TextButton.icon(
            style: TextButton.styleFrom(
              foregroundColor: scheme.error,
              visualDensity: VisualDensity.compact,
            ),
            onPressed:
                canRemovePendingFolder(
                  isCommitting: _isCommittingChoice,
                  isPickingFolder: _isPickingFolder,
                )
                ? () => _removeFolder(i)
                : null,
            icon: const Icon(Symbols.remove_circle, size: 18),
            label: const Text('移除'),
          ),
        ),
      ),
    );
  }
}

class _FolderCountPill extends StatelessWidget {
  const _FolderCountPill({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Text(
      '$count 个文件夹',
      style: TextStyle(
        color: scheme.onSurfaceVariant,
        fontSize: AppType.caption,
      ),
    );
  }
}

class _EmptyFolderState extends StatelessWidget {
  const _EmptyFolderState();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Symbols.folder_open, size: 32, color: scheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(
              '还没有选择音乐文件夹',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: scheme.onSurface,
                fontWeight: AppType.weightSemibold,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '添加文件夹后再扫描曲库',
              textAlign: TextAlign.center,
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _TitleBar extends StatelessWidget {
  const _TitleBar();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return DragToMoveArea(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 4.0),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(child: _brand(scheme)),
            const SizedBox(width: 8.0),
            const _WindowControlls(),
          ],
        ),
      ),
    );
  }

  Widget _brand(ColorScheme scheme) {
    return Row(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8.0),
          child: Image.asset('app_icon.ico', width: 24, height: 24),
        ),
        Text(
          'Pure Music',
          style: TextStyle(
            color: scheme.onSurface,
            fontSize: AppType.subtitle,
          ),
        ),
      ],
    );
  }


}

class _WindowControlls extends StatefulWidget {
  const _WindowControlls();

  @override
  State<_WindowControlls> createState() => __WindowControllsState();
}

class __WindowControllsState extends State<_WindowControlls>
    with WindowListener {
  bool _isMaximized = false;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    _updateMaximizedState();
  }

  Future<void> _updateMaximizedState() async {
    final isMaximized = await windowManager.isMaximized();
    if (mounted) {
      setState(() {
        _isMaximized = isMaximized;
      });
    }
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowMaximize() {
    setState(() {
      _isMaximized = true;
    });
  }

  @override
  void onWindowUnmaximize() {
    setState(() {
      _isMaximized = false;
    });
  }

  @override
  void onWindowRestore() {
    _updateMaximizedState();
  }

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8.0,
      children: [
        IconButton(
          tooltip: '最小化',
          onPressed: windowManager.minimize,
          icon: const Icon(Symbols.remove),
        ),
        IconButton(
          tooltip: _isMaximized ? '还原' : '最大化',
          onPressed: _isMaximized
              ? windowManager.unmaximize
              : windowManager.maximize,
          icon: Icon(
            _isMaximized ? Symbols.fullscreen_exit : Symbols.fullscreen,
          ),
        ),
        IconButton(
          tooltip: '退出',
          onPressed: WindowLifecycleService.instance.requestClose,
          icon: const Icon(Symbols.close),
        ),
      ],
    );
  }
}
