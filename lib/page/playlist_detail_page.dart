import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/component/danger_confirm_dialog.dart';
import 'package:pure_music/core/enums.dart';
import 'package:pure_music/core/list_action_state.dart';
import 'package:pure_music/core/mouse_back_exit.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/library/audio_library.dart';
import 'package:pure_music/library/audio_sort.dart';
import 'package:pure_music/library/playlist.dart';
import 'package:pure_music/page/playlist_cover_picker.dart';
import 'package:pure_music/component/audio_tile.dart';
import 'package:pure_music/component/quiet_empty_state.dart';
import 'package:pure_music/page/uni_detail_page.dart';
import 'package:pure_music/page/uni_page.dart';
import 'package:pure_music/page/uni_page_components.dart';
import 'package:pure_music/component/stacked_list_view.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

class PlaylistDetailPage extends StatefulWidget {
  const PlaylistDetailPage({super.key, required this.playlist});

  final Playlist playlist;

  @override
  State<PlaylistDetailPage> createState() => _PlaylistDetailPageState();
}

class _PlaylistDetailPageState extends State<PlaylistDetailPage> {
  final multiSelectController = MultiSelectController<Audio>();
  bool _isReordering = false;
  bool _isRemovingSelected = false;
  bool _isPickingCover = false;
  late Future<ImageProvider?> _primaryPicFuture;
  final _reorderScrollController = SmoothScrollController();
  String _searchQuery = '';

  Future<ImageProvider?> _loadPrimaryPic() async {
    final custom = await widget.playlist.resolveCoverProvider();
    if (custom != null) return custom;
    return widget.playlist.firstAudio?.mediumCover;
  }

  void _refreshCoverFutures() {
    _primaryPicFuture = _loadPrimaryPic();
  }

  @override
  void initState() {
    super.initState();
    _refreshCoverFutures();
  }

  @override
  void dispose() {
    MouseBackExit.unregister(_clearSearchOnBack);
    multiSelectController.dispose();
    _reorderScrollController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant PlaylistDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playlist != widget.playlist) {
      _refreshCoverFutures();
      _setSearchQuery('');
    }
  }

  void _setSearchQuery(String value) {
    setState(() => _searchQuery = value);
    if (_searchQuery.isEmpty) {
      MouseBackExit.unregister(_clearSearchOnBack);
    } else {
      MouseBackExit.register(_clearSearchOnBack);
    }
  }

  bool _clearSearchOnBack() {
    if (!mounted || _searchQuery.isEmpty) return false;
    _setSearchQuery('');
    return true;
  }

  Future<void> _changeCover() async {
    if (_isPickingCover) return;
    setState(() => _isPickingCover = true);
    try {
      await showCoverPicker(context, widget.playlist);
      if (!mounted) return;
      _refreshCoverFutures();
      setState(() {});
    } finally {
      if (mounted) setState(() => _isPickingCover = false);
    }
  }

  void _onSortChanged() {
    setState(() {
      _isReordering = false;
    });
  }

  Future<bool> _confirmRemoveSelectedAudios(List<Audio> audios) async {
    final count = audios.length;
    final message = count == 1
        ? '将从歌单“${widget.playlist.name}”移除选中歌曲，不会删除本地音乐文件。'
        : '将从歌单“${widget.playlist.name}”移除 $count 首歌曲，不会删除本地音乐文件。';

    return showDangerConfirmDialog(
      context: context,
      title: '从歌单移除歌曲？',
      message: message,
      confirmLabel: '移除',
    );
  }

  List<SortMethodDesc<Audio>> _playlistSortMethods() {
    return [
      _audioTextSort(
        Symbols.title,
        '标题',
        (audio) => audio.title,
        audioTitleSortValue,
      ),
      _audioTextSort(
        Symbols.artist,
        '艺术家',
        (audio) => audio.artist,
        audioArtistSortValue,
      ),
      _audioTextSort(
        Symbols.album,
        '专辑',
        (audio) => audio.album,
        audioAlbumSortValue,
      ),
      SortMethodDesc<Audio>(
        icon: Symbols.add_circle,
        name: '添加时间',
        method: (list, order) {
          sortByIntegerThenNatural(
            list,
            valueOf: (audio) =>
                widget.playlist.addedAt(audio.path).millisecondsSinceEpoch,
            tieBreakOf: audioTitleSortValue,
            descending: order == SortOrder.decending,
          );
        },
      ),
      SortMethodDesc<Audio>(
        icon: Symbols.add,
        name: '创建时间',
        method: (list, order) {
          sortByIntegerThenNatural(
            list,
            valueOf: (audio) => audio.created,
            tieBreakOf: audioTitleSortValue,
            descending: order == SortOrder.decending,
          );
        },
      ),
      SortMethodDesc<Audio>(
        icon: Symbols.edit,
        name: '修改时间',
        method: (list, order) {
          sortByIntegerThenNatural(
            list,
            valueOf: (audio) => audio.modified,
            tieBreakOf: audioTitleSortValue,
            descending: order == SortOrder.decending,
          );
        },
      ),
      SortMethodDesc<Audio>(
        icon: Symbols.timer,
        name: '时长',
        method: (list, order) {
          sortByIntegerThenNatural(
            list,
            valueOf: (audio) => audio.duration,
            tieBreakOf: audioTitleSortValue,
            descending: order == SortOrder.decending,
          );
        },
      ),
      SortMethodDesc<Audio>(
        icon: Symbols.bar_chart,
        name: '播放次数',
        method: (list, order) {
          sortByIntegerThenNatural(
            list,
            valueOf: (audio) => audio.playCount,
            tieBreakOf: audioTitleSortValue,
            descending: order == SortOrder.decending,
          );
        },
      ),
      SortMethodDesc<Audio>(
        icon: Symbols.drag_indicator,
        name: '自定义',
        method: (list, order) {},
      ),
    ];
  }

  SortMethodDesc<Audio> _audioTextSort(
    IconData icon,
    String name,
    String Function(Audio audio) valueOf,
    String Function(Audio audio) sortValueOf,
  ) {
    return SortMethodDesc<Audio>(
      icon: icon,
      name: name,
      alphabetValueOf: valueOf,
      method: (list, order) {
        sortNaturallyBy(
          list,
          sortValueOf,
          descending: order == SortOrder.decending,
        );
      },
    );
  }

  Future<void> _removeAudioFromPlaylist(Audio removedAudio) async {
    final oldPaths = List<String>.from(widget.playlist.paths);
    setState(() {
      widget.playlist.removeByPath(removedAudio.path);
      _refreshCoverFutures();
    });
    final saved = await savePlaylists();
    if (!mounted) return;
    if (!saved) {
      setState(() {
        widget.playlist.replacePaths(oldPaths);
        _refreshCoverFutures();
      });
      showTextOnSnackBar('保存歌单失败', variant: ToastVariant.error);
      return;
    }
    showTextOnSnackBar('已从歌单移除');
  }

  Future<void> _removeSelectedAudios() async {
    if (_isRemovingSelected) return;
    final selected = List<Audio>.from(multiSelectController.selected);
    final confirmed = await _confirmRemoveSelectedAudios(selected);
    if (!confirmed || !mounted) return;
    setState(() => _isRemovingSelected = true);
    try {
      final oldPaths = List<String>.from(widget.playlist.paths);
      setState(() {
        for (final item in selected) {
          widget.playlist.removeByPath(item.path);
        }
        _refreshCoverFutures();
      });
      final saved = await savePlaylists();
      if (!mounted) return;
      if (!saved) {
        setState(() {
          widget.playlist.replacePaths(oldPaths);
          _refreshCoverFutures();
        });
        showTextOnSnackBar('保存歌单失败', variant: ToastVariant.error);
        return;
      }
      showTextOnSnackBar('已从歌单移除');
      multiSelectController.useMultiSelectView(false);
      multiSelectController.clear();
    } finally {
      if (mounted) {
        setState(() => _isRemovingSelected = false);
      }
    }
  }

  List<Widget> _multiSelectActions(
    List<Audio> contentList,
    ColorScheme scheme,
  ) {
    return [
      ListenableBuilder(
        listenable: multiSelectController,
        builder: (context, _) => IconButton.filled(
          tooltip: '移除选中歌曲',
          iconSize: 20,
          style: AppButton.iconSquare.copyWith(
            backgroundColor: WidgetStatePropertyAll(scheme.error),
            foregroundColor: WidgetStatePropertyAll(scheme.onError),
          ),
          onPressed:
              multiSelectController.selected.isEmpty || _isRemovingSelected
              ? null
              : _removeSelectedAudios,
          icon: _isRemovingSelected
              ? const SizedBox(
                  width: 20.0,
                  height: 20.0,
                  child: CircularProgressIndicator(strokeWidth: 2.0),
                )
              : const Icon(Symbols.delete),
        ),
      ),
      if (!_isRemovingSelected)
        AddAllToPlaylist(
          multiSelectController: multiSelectController,
          excludedPlaylist: widget.playlist,
          label: '添加到其他歌单',
        ),
      if (!_isRemovingSelected)
        MultiSelectSelectOrClearAll(
          multiSelectController: multiSelectController,
          contentList: contentList,
        ),
      if (!_isRemovingSelected)
        MultiSelectExit(multiSelectController: multiSelectController),
    ];
  }

  Widget _reorderButton(ColorScheme scheme) {
    return FilledButton.tonalIcon(
      onPressed: () => setState(() => _isReordering = !_isReordering),
      icon: Icon(_isReordering ? Symbols.check : Symbols.reorder, size: 20),
      label: Text(_isReordering ? '完成' : '排序'),
      style: AppButton.pageAction.copyWith(
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: AppRadius.smCircular),
        ),
        backgroundColor: WidgetStatePropertyAll(
          _isReordering ? scheme.tertiaryContainer : scheme.secondaryContainer,
        ),
        foregroundColor: WidgetStatePropertyAll(
          _isReordering
              ? scheme.onTertiaryContainer
              : scheme.onSecondaryContainer,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final allAudios = widget.playlist.audios;
    final contentList = _filteredAudios(allAudios);
    final scheme = Theme.of(context).colorScheme;
    final pref = AppPreference.instance.playlistDetailPagePref;
    final sortMethods = _playlistSortMethods();
    final currMethodIndex = pref.sortMethod.clamp(0, sortMethods.length - 1);
    final isCustomSort = currMethodIndex == sortMethods.length - 1;
    final canSortSongs = hasEnoughItemsToSort(contentList.length);
    final canReorder =
        isCustomSort && hasEnoughItemsToReorder(contentList.length);
    return UniDetailPage<Playlist, Audio, Object>(
      pref: pref,
      primaryContent: widget.playlist,
      primaryPic: _primaryPicFuture,
      primaryPicSeed: widget.playlist.previewCover,
      picShape: PicShape.rrect,
      heroTag: widget.playlist.heroTag,
      title: widget.playlist.name,
      subtitle: _searchQuery.isEmpty
          ? '${allAudios.length} 首乐曲'
          : '${contentList.length} / ${allAudios.length} 首乐曲',
      secondaryContent: contentList,
      secondaryContentBuilder: (context, audio, i, msc, _) => AudioTile(
        audioIndex: i,
        playlist: contentList,
        multiSelectController: msc,
        onRemoveFromPlaylist: _removeAudioFromPlaylist,
      ),
      enablePlayAll: contentList.isNotEmpty,
      enableShufflePlay: contentList.isNotEmpty,
      enableSortMethod: canSortSongs,
      enableSortOrder: canSortSongs,
      enableSecondaryContentViewSwitch: contentList.isNotEmpty,
      enableSearch: true,
      searchQuery: _searchQuery,
      onSearchChanged: _setSearchQuery,
      multiSelectController: multiSelectController,
      multiSelectViewActions: _multiSelectActions(contentList, scheme),
      sortMethods: sortMethods,
      onSortMethodChanged: _onSortChanged,
      onPrimaryPicTap: _isPickingCover ? null : _changeCover,
      primaryPicBusy: _isPickingCover,
      locateButtonsController: _reorderScrollController,
      bodyOverride: _bodyOverride(contentList, scheme, canReorder),
      extraActions: canReorder ? [_reorderButton(scheme)] : null,
    );
  }

  List<Audio> _filteredAudios(List<Audio> allAudios) {
    if (_searchQuery.isEmpty) return allAudios;
    final q = _searchQuery.toLowerCase();
    return allAudios
        .where(
          (audio) =>
              audio.title.toLowerCase().contains(q) ||
              audio.artist.toLowerCase().contains(q) ||
              audio.album.toLowerCase().contains(q),
        )
        .toList();
  }

  Widget? _bodyOverride(
    List<Audio> contentList,
    ColorScheme scheme,
    bool canReorder,
  ) {
    if (contentList.isEmpty) return const _EmptyPlaylistBody();
    if (!_isReordering || !canReorder) return null;
    return ListenableBuilder(
      listenable: AppSettings.listMotionNotifier,
      builder: (context, _) => _buildReorderBody(contentList, scheme),
    );
  }

  Widget _buildReorderBody(List<Audio> contentList, ColorScheme scheme) {
    final enableStackedEffect =
        AppSettings.instance.enableStackedScrollEffect &&
        !MediaQuery.disableAnimationsOf(context);

    return ReorderableListView.builder(
      scrollController: _reorderScrollController,
      physics: enableStackedEffect ? const SmoothScrollPhysics() : null,
      padding: const EdgeInsets.only(bottom: 96.0),
      buildDefaultDragHandles: false,
      itemCount: contentList.length,
      onReorderItem: (oldIndex, newIndex) {
        final oldPaths = widget.playlist.paths;
        final paths = List<String>.of(oldPaths);
        if (paths.length == contentList.length) {
          paths.insert(newIndex, paths.removeAt(oldIndex));
        } else {
          // 搜索和缺失曲目会使显示下标与歌单路径错位，只交换可见位置。
          final library = AudioLibrary.instance;
          final slots = <int>[];
          for (var i = 0; i < paths.length; i++) {
            final audio = library.audioByPath(paths[i]);
            if (identical(audio, contentList[slots.length])) {
              slots.add(i);
              if (slots.length == contentList.length) break;
            }
          }
          if (slots.length != contentList.length) return;
          final visible = [for (final i in slots) paths[i]];
          visible.insert(newIndex, visible.removeAt(oldIndex));
          for (var i = 0; i < slots.length; i++) {
            paths[slots[i]] = visible[i];
          }
        }
        setState(() {
          widget.playlist.replacePaths(paths);
          _refreshCoverFutures();
        });
        savePlaylists().then((saved) {
          if (saved || !mounted) return;
          setState(() {
            widget.playlist.replacePaths(oldPaths);
            _refreshCoverFutures();
          });
          showTextOnSnackBar('保存歌单失败', variant: ToastVariant.error);
        });
      },
      proxyDecorator: (child, index, animation) => Material(
        elevation: 4,
        borderRadius: AppRadius.smCircular,
        child: child,
      ),
      itemBuilder: (context, i) {
        final audio = contentList[i];
        final position = enableStackedEffect
            ? Scrollable.of(context).position
            : null;
        return _ReorderItem(
          key: ValueKey(audio.path),
          audio: audio,
          index: i,
          colorScheme: scheme,
          scrollPosition: position,
        );
      },
    );
  }
}

class _ReorderItem extends StatelessWidget {
  const _ReorderItem({
    super.key,
    required this.audio,
    required this.index,
    required this.colorScheme,
    this.scrollPosition,
  });

  final Audio audio;
  final int index;
  final ColorScheme colorScheme;
  final ScrollPosition? scrollPosition;

  Widget _dragHandle(ColorScheme scheme) {
    return ReorderableDragStartListener(
      index: index,
      child: Padding(
        padding: const EdgeInsets.all(12.0),
        child: Icon(Symbols.drag_indicator, color: scheme.onSurfaceVariant),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = colorScheme;
    final child = SizedBox(
      height: 64,
      child: Material(
        color: Colors.transparent,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8.0),
          child: Row(
            children: [
              _dragHandle(scheme),
              const SizedBox(width: 8.0),
              Expanded(child: _titles(scheme)),
            ],
          ),
        ),
      ),
    );
    final sp = scrollPosition;
    if (sp == null) return child;
    return AnimatedBuilder(
      animation: sp,
      child: child,
      builder: (context, child) {
        final offset = sp.pixels;
        final viewportHeight = sp.viewportDimension;
        if (viewportHeight < 128) return child!;
        return StackedItemTransform(
          itemTop: index * 64 - offset,
          itemExtent: 64,
          viewportHeight: viewportHeight,
          child: child!,
        );
      },
    );
  }

  Widget _titles(ColorScheme scheme) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          audio.title,
          style: TextStyle(color: scheme.onSurface, fontSize: AppType.subtitle),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 4.0),
        Text(
          '${audio.artist} - ${audio.album}',
          style: TextStyle(
            color: scheme.onSurfaceVariant,
            fontSize: AppType.body,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
  }
}

class _EmptyPlaylistBody extends StatelessWidget {
  const _EmptyPlaylistBody();

  @override
  Widget build(BuildContext context) {
    return const QuietEmptyState(
      icon: Symbols.playlist_add,
      title: '这个歌单还没有歌曲',
      message: '可以从歌曲菜单或搜索结果里把音乐加入歌单。',
    );
  }
}
