import 'dart:async';

import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/enums.dart';
import 'package:pure_music/core/list_action_state.dart';
import 'package:pure_music/library/audio_library.dart';
import 'package:pure_music/library/hidden_songs.dart';
import 'package:pure_music/library/playlist.dart';
import 'package:pure_music/page/uni_page.dart';
import 'package:pure_music/play_service/play_service.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/core/menu_styles.dart';
import 'package:pure_music/component/danger_confirm_dialog.dart';
import 'package:pure_music/component/motion.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

class ShufflePlay<T> extends StatelessWidget {
  final List<T> contentList;
  const ShufflePlay({super.key, required this.contentList});

  @override
  Widget build(BuildContext context) {
    final enabled = contentList.isNotEmpty;

    return FilledButton.icon(
      onPressed: enabled
          ? () {
              PlayService.instance.playbackService.shuffleAndPlay(
                contentList as List<Audio>,
              );
              showTextOnSnackBar('已随机播放', variant: ToastVariant.success);
            }
          : null,
      icon: const Icon(Symbols.shuffle, size: 20),
      label: const Text('随机播放'),
      style: AppButton.pageAction,
    );
  }
}

class PlayAll<T> extends StatelessWidget {
  final List<T> contentList;

  const PlayAll({super.key, required this.contentList});

  @override
  Widget build(BuildContext context) {
    final enabled = contentList.isNotEmpty;

    return FilledButton.icon(
      onPressed: enabled
          ? () {
              final playbackService = PlayService.instance.playbackService;
              playbackService.useShuffle(false);
              playbackService.setPlayMode(PlayMode.forward);
              playbackService.play(0, contentList as List<Audio>);
              showTextOnSnackBar('已列表循环', variant: ToastVariant.success);
            }
          : null,
      icon: const Icon(Symbols.play_arrow, size: 20),
      label: const Text('列表循环'),
      style: AppButton.pageAction,
    );
  }
}

class SortMethodComboBox<T> extends StatelessWidget {
  final List<T> contentList;
  final List<SortMethodDesc<T>> sortMethods;
  final SortMethodDesc<T> currSortMethod;
  final void Function(SortMethodDesc<T> sortMethod) setSortMethod;
  const SortMethodComboBox({
    super.key,
    required this.sortMethods,
    required this.contentList,
    required this.currSortMethod,
    required this.setSortMethod,
  });

  @override
  Widget build(BuildContext context) {
    return MenuAnchor(
      style: appMenuStyle,
      menuChildren: [
        for (final sortMethod in sortMethods) _sortMenuItem(sortMethod),
      ],
      builder: (context, menuController, _) =>
          _sortAnchorButton(context, menuController),
    );
  }

  Widget _sortMenuItem(SortMethodDesc<T> sortMethod) {
    final selected = identical(sortMethod, currSortMethod);
    return MenuItemButton(
      style: const ButtonStyle(
        padding: WidgetStatePropertyAll(EdgeInsets.all(12)),
      ),
      leadingIcon: Icon(sortMethod.icon),
      trailingIcon: selected ? const Icon(Symbols.check) : null,
      onPressed: selected ? null : () => setSortMethod(sortMethod),
      child: Text(sortMethod.name),
    );
  }

  Widget _sortAnchorButton(
    BuildContext context,
    MenuController menuController,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return FilledButton.tonal(
      onPressed: () {
        if (menuController.isOpen) {
          menuController.close();
        } else {
          menuController.open();
        }
      },
      style: AppButton.pageAction.copyWith(
        backgroundColor: WidgetStatePropertyAll(scheme.secondaryContainer),
        foregroundColor: WidgetStatePropertyAll(scheme.onSecondaryContainer),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: AppRadius.smCircular),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Symbols.sort, size: 20),
          const SizedBox(width: 4.0),
          Text(currSortMethod.name),
          const SizedBox(width: 4.0),
          AnimatedRotation(
            duration: MotionDuration.fast,
            curve: MotionCurve.standard,
            turns: menuController.isOpen ? 0.5 : 0.0,
            child: const Icon(Symbols.arrow_drop_down, size: 20),
          ),
        ],
      ),
    );
  }
}

class SortOrderSwitch<T> extends StatelessWidget {
  final SortOrder sortOrder;
  final void Function(SortOrder order) setSortOrder;
  const SortOrderSwitch({
    super.key,
    required this.sortOrder,
    required this.setSortOrder,
  });

  @override
  Widget build(BuildContext context) {
    var isAscending = sortOrder == SortOrder.ascending;
    return IconButton.filledTonal(
      tooltip: "切换排序顺序（${isAscending ? "升序" : "降序"}）",
      onPressed: () =>
          setSortOrder(isAscending ? SortOrder.decending : SortOrder.ascending),
      iconSize: 20,
      style: AppButton.iconSquare,
      icon: AnimatedSwitcher(
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : MotionDuration.fast,
        switchInCurve: MotionCurve.standard,
        switchOutCurve: MotionCurve.standard,
        transitionBuilder: (child, animation) => FadeTransition(
          opacity: animation,
          child: ScaleTransition(scale: animation, child: child),
        ),
        child: Icon(
          isAscending ? Symbols.arrow_upward : Symbols.arrow_downward,
          key: ValueKey(isAscending),
        ),
      ),
    );
  }
}

class ContentViewSwitch<T> extends StatelessWidget {
  final ContentView contentView;
  final void Function(ContentView contentView) setContentView;
  const ContentViewSwitch({
    super.key,
    required this.contentView,
    required this.setContentView,
  });

  @override
  Widget build(BuildContext context) {
    var isListView = contentView == ContentView.list;
    return IconButton.filledTonal(
      tooltip: "切换页面视图（${isListView ? "列表" : "表格"}）",
      onPressed: () =>
          setContentView(isListView ? ContentView.table : ContentView.list),
      iconSize: 20,
      style: AppButton.iconSquare,
      icon: AnimatedSwitcher(
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : MotionDuration.fast,
        switchInCurve: MotionCurve.standard,
        switchOutCurve: MotionCurve.standard,
        transitionBuilder: (child, animation) => FadeTransition(
          opacity: animation,
          child: ScaleTransition(scale: animation, child: child),
        ),
        child: Icon(
          isListView ? Symbols.list : Symbols.table,
          key: ValueKey(isListView),
        ),
      ),
    );
  }
}

List<Audio> _uniqueAudiosByPath(Iterable<Audio> audios) {
  final map = <String, Audio>{};
  for (final audio in audios) {
    map[audio.path] = audio;
  }
  return map.values.toList();
}

int _addMissingAudiosToPlaylist(Playlist playlist, Iterable<Audio> audios) {
  var addedCount = 0;
  for (final audio in _uniqueAudiosByPath(audios)) {
    if (!playlist.containsPath(audio.path)) {
      playlist.addPath(audio.path);
      addedCount++;
    }
  }
  return addedCount;
}

int _addableAudioCount(Playlist playlist, Iterable<Audio> audios) {
  var count = 0;
  for (final audio in _uniqueAudiosByPath(audios)) {
    if (!playlist.containsPath(audio.path)) count++;
  }
  return count;
}

class AddAllToPlaylist extends StatefulWidget {
  const AddAllToPlaylist({
    super.key,
    required this.multiSelectController,
    this.excludedPlaylist,
    this.label = '添加到歌单',
  });

  final MultiSelectController<Audio> multiSelectController;

  /// 目标歌单列表中需要排除的歌单（当前正在查看的歌单）。
  final Playlist? excludedPlaylist;

  /// 按钮文案，默认“添加到歌单”。
  final String label;

  @override
  State<AddAllToPlaylist> createState() => _AddAllToPlaylistState();
}

class _AddAllToPlaylistState extends State<AddAllToPlaylist> {
  Playlist? _addingPlaylist;

  Future<void> _addToPlaylist(Playlist playlist) async {
    if (_addingPlaylist != null) return;

    final selected = _uniqueAudiosByPath(widget.multiSelectController.selected);
    if (selected.isEmpty) return;
    setState(() => _addingPlaylist = playlist);
    try {
      final oldPaths = List<String>.from(playlist.paths);
      final addedCount = _addMissingAudiosToPlaylist(playlist, selected);
      if (addedCount == 0) {
        if (!mounted) return;
        showTextOnSnackBar('已在歌单中');
        return;
      }
      final saved = await savePlaylists();
      if (!mounted) return;
      if (!saved) {
        playlist.replacePaths(oldPaths);
        showTextOnSnackBar('保存歌单失败', variant: ToastVariant.error);
        return;
      }
      showTextOnSnackBar('已添加到歌单', variant: ToastVariant.success);
    } finally {
      if (mounted) {
        setState(() => _addingPlaylist = null);
      }
    }
  }

  List<Playlist> _targetPlaylists() {
    final excluded = widget.excludedPlaylist;
    if (excluded == null) return playlists;
    return [
      for (final playlist in playlists)
        if (!identical(playlist, excluded)) playlist,
    ];
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.multiSelectController,
      builder: (context, _) {
        final selectedAudios = _uniqueAudiosByPath(
          widget.multiSelectController.selected,
        );
        final targetPlaylists = _targetPlaylists();
        final addableCounts = targetPlaylists
            .map((playlist) => _addableAudioCount(playlist, selectedAudios))
            .toList(growable: false);
        return MenuAnchor(
          style: appMenuStyle,
          menuChildren: [
            for (var i = 0; i < targetPlaylists.length; i++)
              _playlistMenuItem(
                targetPlaylists[i],
                addableCounts[i],
                selectedAudios,
              ),
          ],
          builder: (context, controller, _) => _addMenuButton(
            controller,
            selectedAudios,
            addableCounts,
            widget.label,
          ),
        );
      },
    );
  }

  Widget _playlistMenuItem(
    Playlist playlist,
    int addableCount,
    List<Audio> selectedAudios,
  ) {
    final isAdding = identical(_addingPlaylist, playlist);
    final allAlreadyAdded = selectedAudios.isNotEmpty && addableCount == 0;
    return MenuItemButton(
      style: const ButtonStyle(
        padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 20)),
      ),
      onPressed: _addingPlaylist == null && addableCount > 0
          ? () => _addToPlaylist(playlist)
          : null,
      leadingIcon: isAdding
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(allAlreadyAdded ? Symbols.check : Symbols.queue_music),
      child: Text(playlist.name),
    );
  }

  Widget _addMenuButton(
    MenuController controller,
    List<Audio> selectedAudios,
    List<int> addableCounts,
    String label,
  ) {
    final enabled = canOpenAddToPlaylistMenu(
      hasSelectedAudios: selectedAudios.isNotEmpty,
      isAdding: _addingPlaylist != null,
      addableCounts: addableCounts,
    );
    final isAdding = _addingPlaylist != null;
    return FilledButton.icon(
      onPressed: enabled
          ? () {
              if (controller.isOpen) {
                controller.close();
              } else {
                controller.open();
              }
            }
          : null,
      icon: isAdding
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Symbols.add, size: 20),
      label: Text(isAdding ? '添加中' : label),
      style: AppButton.pageAction,
    );
  }
}

class AddSelectedAudiosToPlaylist<T> extends StatefulWidget {
  const AddSelectedAudiosToPlaylist({
    super.key,
    required this.multiSelectController,
    required this.toAudios,
  });

  final MultiSelectController<T> multiSelectController;
  final List<Audio> Function(Set<T> selected) toAudios;

  @override
  State<AddSelectedAudiosToPlaylist<T>> createState() =>
      _AddSelectedAudiosToPlaylistState<T>();
}

class _AddSelectedAudiosToPlaylistState<T>
    extends State<AddSelectedAudiosToPlaylist<T>> {
  Playlist? _addingPlaylist;

  Future<void> _addToPlaylist(Playlist playlist) async {
    if (_addingPlaylist != null) return;

    final selectedAudios = _uniqueAudiosByPath(
      widget.toAudios(widget.multiSelectController.selected),
    );
    if (selectedAudios.isEmpty) return;
    setState(() => _addingPlaylist = playlist);
    try {
      final oldPaths = List<String>.from(playlist.paths);
      final addedCount = _addMissingAudiosToPlaylist(playlist, selectedAudios);
      if (addedCount == 0) {
        if (!mounted) return;
        showTextOnSnackBar('已在歌单中');
        return;
      }
      final saved = await savePlaylists();
      if (!mounted) return;
      if (!saved) {
        playlist.replacePaths(oldPaths);
        showTextOnSnackBar('保存歌单失败', variant: ToastVariant.error);
        return;
      }
      showTextOnSnackBar('已添加到歌单');
    } finally {
      if (mounted) {
        setState(() => _addingPlaylist = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.multiSelectController,
      builder: (context, _) {
        final selectedAudios = _uniqueAudiosByPath(
          widget.toAudios(widget.multiSelectController.selected),
        );
        final addableCounts = playlists
            .map((playlist) => _addableAudioCount(playlist, selectedAudios))
            .toList(growable: false);
        return MenuAnchor(
          style: appMenuStyle,
          menuChildren: [
            for (var i = 0; i < playlists.length; i++)
              _playlistMenuItem(playlists[i], addableCounts[i], selectedAudios),
          ],
          builder: (context, controller, _) =>
              _addMenuButton(controller, selectedAudios, addableCounts),
        );
      },
    );
  }

  Widget _playlistMenuItem(
    Playlist playlist,
    int addableCount,
    List<Audio> selectedAudios,
  ) {
    final isAdding = identical(_addingPlaylist, playlist);
    final allAlreadyAdded = selectedAudios.isNotEmpty && addableCount == 0;
    return MenuItemButton(
      style: const ButtonStyle(
        padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 20)),
      ),
      onPressed: _addingPlaylist == null && addableCount > 0
          ? () => _addToPlaylist(playlist)
          : null,
      leadingIcon: isAdding
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(allAlreadyAdded ? Symbols.check : Symbols.queue_music),
      child: Text(playlist.name),
    );
  }

  Widget _addMenuButton(
    MenuController controller,
    List<Audio> selectedAudios,
    List<int> addableCounts,
  ) {
    final enabled = canOpenAddToPlaylistMenu(
      hasSelectedAudios: selectedAudios.isNotEmpty,
      isAdding: _addingPlaylist != null,
      addableCounts: addableCounts,
    );
    final isAdding = _addingPlaylist != null;
    return FilledButton.icon(
      onPressed: enabled
          ? () {
              if (controller.isOpen) {
                controller.close();
              } else {
                controller.open();
              }
            }
          : null,
      icon: isAdding
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Symbols.add, size: 20),
      label: Text(isAdding ? '添加中' : '添加到歌单'),
      style: AppButton.pageAction,
    );
  }
}

class MultiSelectPlaySelectedAudios<T> extends StatelessWidget {
  const MultiSelectPlaySelectedAudios({
    super.key,
    required this.multiSelectController,
    required this.toAudios,
    this.shuffle = false,
  });

  final MultiSelectController<T> multiSelectController;
  final List<Audio> Function(Set<T> selected) toAudios;
  final bool shuffle;

  void _playSelected(List<Audio> audios) {
    if (shuffle) {
      PlayService.instance.playbackService.shuffleAndPlay(audios);
      showTextOnSnackBar('已随机播放', variant: ToastVariant.success);
    } else {
      PlayService.instance.playbackService.play(0, audios);
      showTextOnSnackBar('已开始播放', variant: ToastVariant.success);
    }
    multiSelectController.useMultiSelectView(false);
    multiSelectController.clear();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: multiSelectController,
      builder: (context, _) {
        final audios = _uniqueAudiosByPath(
          toAudios(multiSelectController.selected),
        );
        return FilledButton.icon(
          onPressed: audios.isEmpty ? null : () => _playSelected(audios),
          icon: Icon(shuffle ? Symbols.shuffle : Symbols.play_arrow, size: 20),
          label: Text(shuffle ? '随机播放' : '播放'),
          style: AppButton.pageAction,
        );
      },
    );
  }
}

class MultiSelectSelectOrClearAll<T> extends StatelessWidget {
  final MultiSelectController<T> multiSelectController;
  final List<T> contentList;

  const MultiSelectSelectOrClearAll({
    super.key,
    required this.multiSelectController,
    required this.contentList,
  });

  void _toggleSelectAll(bool allSelected) {
    if (allSelected) {
      multiSelectController.clear();
    } else {
      multiSelectController.selectAll(contentList);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: multiSelectController,
      builder: (context, _) {
        final allSelected = areAllContentItemsSelected(
          contentList: contentList,
          selectedItems: multiSelectController.selected,
        );
        return IconButton.filledTonal(
          tooltip: allSelected ? '取消全选' : '全选',
          onPressed: contentList.isEmpty
              ? null
              : () => _toggleSelectAll(allSelected),
          iconSize: 20,
          icon: Icon(allSelected ? Symbols.deselect : Symbols.select_all),
          style: AppButton.iconSquare,
        );
      },
    );
  }
}

/// 多选视图中的「隐藏所选」：确认后把选中曲目移出曲库列表并清理播放队列。
class HideSelectedSongs extends StatefulWidget {
  const HideSelectedSongs({super.key, required this.multiSelectController});

  final MultiSelectController<Audio> multiSelectController;

  @override
  State<HideSelectedSongs> createState() => _HideSelectedSongsState();
}

class _HideSelectedSongsState extends State<HideSelectedSongs> {
  bool _hiding = false;

  Future<void> _hideSelected() async {
    if (_hiding) return;
    final selected = _uniqueAudiosByPath(widget.multiSelectController.selected);
    if (selected.isEmpty) return;
    final confirmed = await showDangerConfirmDialog(
      context: context,
      title: '隐藏选中的 ${selected.length} 首乐曲？',
      message:
          '它们将从曲库列表、专辑和歌手页中移除，文件不会删除；'
          '可在设置或文件夹页的「隐藏歌曲」里恢复。',
      confirmLabel: '隐藏',
    );
    if (!confirmed) return;
    setState(() => _hiding = true);
    try {
      await setSongsHidden(selected, hidden: true);
      widget.multiSelectController
        ..useMultiSelectView(false)
        ..clear();
      if (mounted) {
        showTextOnSnackBar('已隐藏 ${selected.length} 首，可在「隐藏歌曲」中恢复');
      }
    } catch (error, trace) {
      log.library.error('legacy', '批量隐藏歌曲失败', error: error, stackTrace: trace);
      if (mounted) {
        showTextOnSnackBar('隐藏失败，$logHint', variant: ToastVariant.error);
      }
    } finally {
      if (mounted) setState(() => _hiding = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return IconButton.filledTonal(
      tooltip: '隐藏所选',
      onPressed: _hiding ? null : () => unawaited(_hideSelected()),
      iconSize: 20,
      icon: const Icon(Symbols.visibility_off),
      style: AppButton.iconSquare,
    );
  }
}

class MultiSelectExit<T> extends StatelessWidget {
  final MultiSelectController<T> multiSelectController;

  const MultiSelectExit({super.key, required this.multiSelectController});

  @override
  Widget build(BuildContext context) {
    return IconButton.filledTonal(
      tooltip: '退出多选视图',
      onPressed: () {
        multiSelectController.useMultiSelectView(false);
        multiSelectController.clear();
      },
      iconSize: 20,
      icon: const Icon(Symbols.cancel),
      style: AppButton.iconSquare,
    );
  }
}
