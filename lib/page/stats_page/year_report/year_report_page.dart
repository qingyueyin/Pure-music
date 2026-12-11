import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:pure_music/component/motion.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/paths.dart' as app_paths;
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/window_render_gate.dart';
import 'package:pure_music/library/audio_library.dart';
import 'package:pure_music/page/stats_page/stats_shared.dart';
import 'package:pure_music/page/stats_page/year_report/year_report_data.dart';
import 'package:pure_music/page/uni_detail_header_blur.dart';
import 'package:pure_music/remote/remote_library.dart';
import 'package:pure_music/services/native/playback_stats_service.dart';

enum _Chapter {
  overview('概览', Symbols.dashboard),
  podium('年度三甲', Symbols.emoji_events),
  moment('特别一次', Symbols.auto_awesome),
  summary('年度总结', Symbols.summarize);

  const _Chapter(this.label, this.icon);

  final String label;
  final IconData icon;
}

/// 年度收听报告：整屏沉浸式长页。
///
/// 桌面端连续滚动，不劫持滚轮；宽窗口左侧固定章节目录，中窗口用顶部 chip 条，
/// 窄窗口只保留返回按钮。视觉全部走主题 token 与统计页现成组件。
class YearReportPage extends StatefulWidget {
  const YearReportPage({super.key, this.year});

  final int? year;

  @override
  State<YearReportPage> createState() => _YearReportPageState();
}

class _YearReportPageState extends State<YearReportPage>
    with SingleTickerProviderStateMixin {
  final ScrollController _scroll = ScrollController();
  final GlobalKey _viewportKey = GlobalKey();
  final List<GlobalKey> _sectionKeys = List.generate(
    _Chapter.values.length,
    (_) => GlobalKey(),
  );

  /// 开场遮幕：年份浮出后再把页面交出去。初始值 1 表示不播。
  late final AnimationController _intro = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  )..value = 1;

  /// 已经播过入场动画的章节：滚动进视口才播，不重复播。
  final Set<int> _revealed = {0};
  bool _revealScheduled = false;
  double _viewportWidth = 0;
  double _viewportHeight = 0;

  YearReport? _report;
  bool _loading = true;
  bool _failed = false;
  int _activeChapter = 0;
  int? _pendingChapter;
  bool _chapterUpdateScheduled = false;

  int get _year => widget.year ?? yearReportYear(DateTime.now());

  bool get _reduceMotion =>
      MediaQuery.disableAnimationsOf(context) ||
      !AppSettings.instance.enableContentTransitionMotion;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_handleScroll);
    if (!kDebugMode && !yearReportWindowOpen(DateTime.now())) {
      _loading = false;
      return;
    }
    _load();
  }

  Future<void> _load() async {
    try {
      final entries = await PlaybackStatsService.instance.exportPlayHistory();
      final remote = await RemoteLibrary.instance.playHistory();
      final report = buildYearReport(
        year: _year,
        history: [
          ...entries,
          for (final entry in remote.entries)
            PlayHistoryRecord(path: entry.key, playedAt: entry.value),
        ],
        // audioByPath 已通过 remoteAudioResolver 覆盖远程曲目
        audioOf: AudioLibrary.instance.audioByPath,
      );
      if (!mounted) return;
      setState(() {
        _report = report;
        _loading = false;
      });
      _startIntro();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  void _close() {
    if (context.canPop()) {
      context.pop();
      return;
    }
    context.go(app_paths.STATS_PAGE);
  }

  void _startIntro() {
    if (_reduceMotion) {
      _intro.value = 1;
      return;
    }
    _intro.value = 0;
    _intro.forward();
  }

  /// 视口尺寸变化（窗口缩放、首帧布局）后重新判断哪些章节该露出来。
  void _syncViewport(double width, double height) {
    if (width == _viewportWidth && height == _viewportHeight) return;
    _viewportWidth = width;
    _viewportHeight = height;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _handleScroll();
    });
  }

  void _scheduleReveal() {
    if (_revealScheduled) return;
    _revealScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _revealScheduled = false;
      if (mounted) setState(() {});
    });
  }

  void _handleScroll() {
    if (!mounted || !_scroll.hasClients) return;
    final viewport = _viewportKey.currentContext?.findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) return;
    final viewportTop = viewport.localToGlobal(Offset.zero).dy;
    final threshold = viewportTop + 120;
    final revealLine = viewportTop + viewport.size.height * 0.82;
    var revealedNew = false;
    for (var i = 0; i < _sectionKeys.length; i++) {
      if (_revealed.contains(i)) continue;
      final box = _sectionKeys[i].currentContext?.findRenderObject();
      if (box is! RenderBox || !box.hasSize) continue;
      if (box.localToGlobal(Offset.zero).dy <= revealLine) {
        _revealed.add(i);
        revealedNew = true;
      }
    }
    if (revealedNew) _scheduleReveal();
    var active = 0;
    for (var i = 0; i < _sectionKeys.length; i++) {
      final box = _sectionKeys[i].currentContext?.findRenderObject();
      if (box is! RenderBox || !box.hasSize) continue;
      if (box.localToGlobal(Offset.zero).dy <= threshold) active = i;
    }
    if (_scroll.position.pixels >= _scroll.position.maxScrollExtent - 8) {
      active = _sectionKeys.length - 1;
    }
    if (active != _activeChapter) {
      // 滚动位置的通知可能发生在布局阶段，延到帧末再改状态。
      _pendingChapter = active;
      if (_chapterUpdateScheduled) return;
      _chapterUpdateScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _chapterUpdateScheduled = false;
        final next = _pendingChapter;
        _pendingChapter = null;
        if (!mounted || next == null || next == _activeChapter) return;
        setState(() => _activeChapter = next);
      });
    } else {
      _pendingChapter = null;
    }
  }

  void _jumpTo(int index) {
    final target = _sectionKeys[index].currentContext;
    if (target == null) return;
    final revealedBefore = _revealed.length;
    for (var i = 0; i <= index; i++) {
      _revealed.add(i);
    }
    if (index != _activeChapter || _revealed.length != revealedBefore) {
      setState(() => _activeChapter = index);
    }
    Scrollable.ensureVisible(
      target,
      alignment: 0,
      duration: _reduceMotion ? Duration.zero : MotionDuration.base,
      curve: Curves.easeOutCubic,
    );
  }

  void _scrollBy(double delta) {
    if (!_scroll.hasClients) return;
    final target = (_scroll.offset + delta).clamp(
      0.0,
      _scroll.position.maxScrollExtent,
    );
    _scroll.animateTo(
      target,
      duration: _reduceMotion ? Duration.zero : MotionDuration.fast,
      curve: Curves.easeOutCubic,
    );
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (_intro.isAnimating && key != LogicalKeyboardKey.escape) {
      _intro.value = 1;
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      _close();
      return KeyEventResult.handled;
    }
    if (!_scroll.hasClients) return KeyEventResult.ignored;
    final page = _scroll.position.viewportDimension * 0.85;
    if (key == LogicalKeyboardKey.pageDown) {
      _scrollBy(page);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.pageUp) {
      _scrollBy(-page);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.home) {
      _scrollBy(-_scroll.position.maxScrollExtent);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.end) {
      _scrollBy(_scroll.position.maxScrollExtent);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    _scroll.removeListener(_handleScroll);
    _scroll.dispose();
    _intro.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final report = _report;
    final closed = !kDebugMode && !yearReportWindowOpen(DateTime.now());
    return Scaffold(
      backgroundColor: scheme.surface,
      body: Focus(
        autofocus: true,
        onKeyEvent: _handleKey,
        child: Stack(
          children: [
            Positioned.fill(
              child: _ReportBackground(
                audio: report?.song?.audio ?? report?.album?.audio,
              ),
            ),
            Positioned.fill(
              child: SafeArea(
                child: Column(
                  children: [
                    _topBar(scheme),
                    Expanded(
                      child: closed
                          ? _messageView(
                              icon: Symbols.event_busy,
                              title: '$_year 年度报告已结束',
                              subtitle: '每年 12 月 1 日至次年 1 月 31 日开放',
                            )
                          : _loading
                          ? _messageView(
                              icon: Symbols.hourglass_top,
                              title: '正在整理 $_year 年的收听记录',
                              subtitle: '数据都在本地运算',
                            )
                          : _failed
                          ? _messageView(
                              icon: Symbols.error_outline,
                              title: '报告加载失败',
                              subtitle: '回到统计页刷新后再试一次',
                            )
                          : report == null || report.isEmpty
                          ? _messageView(
                              icon: Symbols.nightlife,
                              title: '$_year 年还没有收听记录',
                              subtitle: '播放几首歌之后再回来看看',
                            )
                          : _content(report),
                    ),
                  ],
                ),
              ),
            ),
            if (report != null && !report.isEmpty && !closed)
              Positioned.fill(
                child: _IntroVeil(
                  animation: _intro,
                  year: _year,
                  onSkip: () => _intro.value = 1,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _topBar(ColorScheme scheme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.sm,
        Spacing.sm,
        Spacing.lg,
        Spacing.sm,
      ),
      child: Row(
        children: [
          IconButton.filledTonal(
            onPressed: _close,
            icon: const Icon(Symbols.arrow_back, size: 20),
            tooltip: '返回',
            style: IconButton.styleFrom(
              shape: RoundedRectangleBorder(borderRadius: AppRadius.smCircular),
            ),
          ),
          const SizedBox(width: Spacing.md),
          Expanded(
            child: Text(
              '$_year 年度收听报告',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppType.subtitle,
                fontWeight: AppType.weightSemibold,
                color: scheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _content(YearReport report) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final useRail =
            constraints.maxWidth >= 1100 && constraints.maxHeight >= 360;
        if (useRail) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _ChapterRail(
                year: report.year,
                active: _activeChapter,
                onSelected: _jumpTo,
              ),
              Expanded(child: _scrollView(report)),
            ],
          );
        }
        return Column(
          children: [
            if (constraints.maxWidth >= 640)
              _ChapterChips(active: _activeChapter, onSelected: _jumpTo),
            Expanded(child: _scrollView(report)),
          ],
        );
      },
    );
  }

  Widget _scrollView(YearReport report) {
    return KeyedSubtree(
      key: _viewportKey,
      child: LayoutBuilder(
        builder: (context, constraints) {
          _syncViewport(constraints.maxWidth, constraints.maxHeight);
          // 一章一屏：内容在章节里垂直居中，滚动节奏自然放慢。
          final sectionHeight = (constraints.maxHeight - Spacing.xl * 2).clamp(
            320.0,
            820.0,
          );
          return Scrollbar(
            controller: _scroll,
            child: SingleChildScrollView(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(
                Spacing.lg,
                Spacing.sm,
                Spacing.lg,
                Spacing.xl,
              ),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 880),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _section(0, sectionHeight, _overviewSection(report)),
                      _section(1, sectionHeight, _podiumSection(report)),
                      _section(2, sectionHeight, _momentSection(report)),
                      _section(3, sectionHeight, _summarySection(report)),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _section(int index, double minHeight, Widget child) {
    return KeyedSubtree(
      key: _sectionKeys[index],
      child: _Reveal(
        show: _revealed.contains(index),
        reduceMotion: _reduceMotion,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: minHeight),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: Spacing.lg),
                child: child,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _overviewSection(YearReport report) {
    final scheme = Theme.of(context).colorScheme;
    final firstPlayedAt = report.firstPlayedAt;
    final partialYear =
        firstPlayedAt != null &&
        firstPlayedAt.year == report.year &&
        firstPlayedAt.month > 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _hero(report),
        const SizedBox(height: Spacing.lg),
        buildMetricGrid(
          context,
          columnsFor: (modeWidth) =>
              modeWidth >= 840 ? 3 : (modeWidth >= 520 ? 2 : 1),
          tiles: (width) => [
            buildMetricTile(
              context,
              width: width,
              icon: Symbols.play_arrow,
              color: scheme.primary,
              label: '总播放',
              value: '${formatCount(report.totalPlays)} 次',
            ),
            buildMetricTile(
              context,
              width: width,
              icon: Symbols.schedule,
              color: scheme.tertiary,
              label: '预估收听时长',
              value: formatDuration(report.totalSeconds),
            ),
            buildMetricTile(
              context,
              width: width,
              icon: Symbols.calendar_month,
              color: scheme.secondary,
              label: '首次播放',
              value: firstPlayedAt == null
                  ? '—'
                  : '${firstPlayedAt.year}.'
                        '${firstPlayedAt.month.toString().padLeft(2, '0')}.'
                        '${firstPlayedAt.day.toString().padLeft(2, '0')}',
            ),
          ],
        ),
        if (partialYear) ...[
          const SizedBox(height: Spacing.sm),
          Text(
            '数据自 ${report.year} 年 ${firstPlayedAt.month} 月起统计',
            style: TextStyle(
              fontSize: AppType.caption,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }

  Widget _hero(YearReport report) {
    final scheme = Theme.of(context).colorScheme;
    final song = report.song;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final stacked = width < 820;
        final coverSize = width >= 840
            ? 280.0
            : width >= 640
            ? 200.0
            : 160.0;
        final text = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '年度收听报告',
              style: TextStyle(
                fontSize: AppType.microlabel,
                letterSpacing: 6,
                fontWeight: AppType.weightSemibold,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: Spacing.md),
            Text(
              '${report.year}',
              style: TextStyle(
                fontSize: stacked ? 56 : 76,
                height: 0.95,
                fontWeight: AppType.weightBold,
                letterSpacing: -2,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: Spacing.md),
            Container(
              width: 56,
              height: 2,
              decoration: BoxDecoration(
                color: scheme.primary.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(1),
              ),
            ),
            const SizedBox(height: Spacing.lg),
            Text.rich(
              TextSpan(
                children: [
                  const TextSpan(text: '这一年，你播放了 '),
                  TextSpan(
                    text: '${formatCount(report.totalPlays)} 次',
                    style: TextStyle(
                      fontWeight: AppType.weightSemibold,
                      color: scheme.onSurface,
                    ),
                  ),
                  const TextSpan(text: '，累计 '),
                  TextSpan(
                    text: formatDuration(report.totalSeconds),
                    style: TextStyle(
                      fontWeight: AppType.weightSemibold,
                      color: scheme.onSurface,
                    ),
                  ),
                  const TextSpan(text: '。'),
                ],
              ),
              style: TextStyle(
                fontSize: AppType.body,
                height: 1.7,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        );
        final cover = _ReportCover(
          audio: song?.audio,
          size: coverSize,
          shadow: true,
        );
        if (stacked) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              text,
              const SizedBox(height: Spacing.lg),
              cover,
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(child: text),
            const SizedBox(width: Spacing.xl),
            cover,
          ],
        );
      },
    );
  }

  Widget _podiumSection(YearReport report) {
    final entries = [
      _PodiumEntry(
        label: '年度歌曲',
        icon: Symbols.music_note,
        audio: report.song?.audio,
        name: report.song?.audio.title ?? '—',
        plays: report.song?.plays,
      ),
      _PodiumEntry(
        label: '年度歌手',
        icon: Symbols.person,
        audio: report.artist?.audio,
        name: report.artist?.name ?? '—',
        plays: report.artist?.plays,
        circle: true,
      ),
      _PodiumEntry(
        label: '年度专辑',
        icon: Symbols.album,
        audio: report.album?.audio,
        name: report.album?.name ?? '—',
        plays: report.album?.plays,
      ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _ChapterHeader(index: 1, title: '年度三甲', subtitle: '歌曲 · 歌手 · 专辑'),
        const SizedBox(height: Spacing.lg),
        LayoutBuilder(
          builder: (context, constraints) {
            if (constraints.maxWidth >= 840) {
              final cardWidth = (constraints.maxWidth - Spacing.md * 2) / 3;
              final coverSize = cardWidth - Spacing.md * 2;
              return IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < entries.length; i++) ...[
                      if (i > 0) const SizedBox(width: Spacing.md),
                      Expanded(
                        child: _PodiumCard(
                          entry: entries[i],
                          rank: i + 1,
                          vertical: true,
                          coverSize: coverSize,
                        ),
                      ),
                    ],
                  ],
                ),
              );
            }
            return Column(
              children: [
                for (var i = 0; i < entries.length; i++) ...[
                  if (i > 0) const SizedBox(height: Spacing.sm),
                  _PodiumCard(
                    entry: entries[i],
                    rank: i + 1,
                    vertical: false,
                    coverSize: 96,
                  ),
                ],
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _momentSection(YearReport report) {
    final scheme = Theme.of(context).colorScheme;
    final moment = report.moment;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _ChapterHeader(index: 2, title: '特别一次', subtitle: '播放最多的一天'),
        const SizedBox(height: Spacing.lg),
        if (moment == null)
          statsCard(
            context,
            child: statsMessage(
              context,
              icon: Symbols.auto_awesome,
              text: '这一年还没有足够的数据',
            ),
          )
        else
          statsSplitRow(
            context,
            minWidth: 760,
            leadingFlex: 4,
            trailingFlex: 6,
            leading: statsCard(
              context,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${moment.playedAt.year} 年 '
                    '${moment.playedAt.month} 月 '
                    '${moment.playedAt.day} 日',
                    style: TextStyle(
                      fontSize: AppType.subtitle,
                      fontWeight: AppType.weightMedium,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: Spacing.sm),
                  Text(
                    '${moment.playedAt.hour.toString().padLeft(2, '0')}:'
                    '${moment.playedAt.minute.toString().padLeft(2, '0')}',
                    style: TextStyle(
                      fontSize: AppType.display * 1.5,
                      height: 1,
                      fontWeight: AppType.weightBold,
                      letterSpacing: -1,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: Spacing.sm),
                  Text(
                    '那可能是很特别的一天',
                    style: TextStyle(
                      fontSize: AppType.caption,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            trailing: statsCard(
              context,
              child: Row(
                children: [
                  _ReportCover(audio: moment.audio, size: 72),
                  const SizedBox(width: Spacing.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '收听了',
                          style: TextStyle(
                            fontSize: AppType.caption,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: Spacing.xs),
                        Text(
                          _momentLabel(moment.audio),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.subtitle,
                            color: scheme.onSurface,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _summarySection(YearReport report) {
    final scheme = Theme.of(context).colorScheme;
    final moment = report.moment;
    final momentLabel = moment == null
        ? '—'
        : '${moment.playedAt.month} 月 ${moment.playedAt.day} 日 '
              '${moment.playedAt.hour.toString().padLeft(2, '0')}:'
              '${moment.playedAt.minute.toString().padLeft(2, '0')}';
    final rows = [
      ('年度歌曲', report.song?.audio.title ?? '—'),
      ('年度歌手', report.artist?.name ?? '—'),
      ('年度专辑', report.album?.name ?? '—'),
      ('特别一次', momentLabel),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ChapterHeader(
          index: 3,
          title: '年度总结',
          subtitle: '${report.year} 年的声音档案',
        ),
        const SizedBox(height: Spacing.lg),
        Container(
          padding: const EdgeInsets.all(Spacing.xl),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow.withValues(alpha: 0.72),
            borderRadius: AppRadius.mdCircular,
            border: Border.all(color: scheme.primary.withValues(alpha: 0.22)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '年度收听证书 · ${report.year}',
                      style: TextStyle(
                        fontSize: AppType.microlabel,
                        letterSpacing: 3,
                        fontWeight: AppType.weightSemibold,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  _YearSeal(year: report.year),
                ],
              ),
              const SizedBox(height: Spacing.lg),
              LayoutBuilder(
                builder: (context, constraints) {
                  final heading = Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${report.year}',
                        style: TextStyle(
                          fontSize: AppType.display * 1.6,
                          height: 1,
                          fontWeight: AppType.weightBold,
                          letterSpacing: -1,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: Spacing.md),
                      Text(
                        '这一年，你把音乐留在了这些时刻。',
                        style: TextStyle(
                          fontSize: AppType.body,
                          height: 1.6,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  );
                  final list = Column(
                    children: [
                      for (var i = 0; i < rows.length; i++) ...[
                        if (i > 0)
                          Divider(
                            height: 1,
                            color: scheme.outlineVariant.withValues(
                              alpha: 0.45,
                            ),
                          ),
                        _SummaryRow(label: rows[i].$1, value: rows[i].$2),
                      ],
                    ],
                  );
                  if (constraints.maxWidth < 720) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        heading,
                        const SizedBox(height: Spacing.lg),
                        list,
                      ],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(flex: 4, child: heading),
                      const SizedBox(width: Spacing.xl),
                      Expanded(flex: 6, child: list),
                    ],
                  );
                },
              ),
              const SizedBox(height: Spacing.lg),
              Divider(
                height: 1,
                color: scheme.outlineVariant.withValues(alpha: 0.45),
              ),
              const SizedBox(height: Spacing.md),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'PURE MUSIC · ${report.year} 年度收听报告',
                      style: TextStyle(
                        fontSize: AppType.microlabel,
                        letterSpacing: 2,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Text(
                    '本地统计',
                    style: TextStyle(
                      fontSize: AppType.caption,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: Spacing.lg),
        Text(
          '统计数据均在本地运算 · 明年见',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: AppType.caption,
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _messageView({
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 44,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.5),
            ),
            const SizedBox(height: Spacing.lg),
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: AppType.sectionTitle,
                fontWeight: AppType.weightSemibold,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: Spacing.sm),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: AppType.caption,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 开场遮幕：先让年份单独站一会儿，再把页面淡出来。点一下直接跳过。
class _IntroVeil extends StatelessWidget {
  const _IntroVeil({
    required this.animation,
    required this.year,
    required this.onSkip,
  });

  final Animation<double> animation;
  final int year;
  final VoidCallback onSkip;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: animation,
      builder: (context, _) {
        final t = animation.value;
        if (t >= 1) return const SizedBox.shrink();
        final contentIn = Curves.easeOutCubic.transform(
          (t / 0.3).clamp(0.0, 1.0),
        );
        final veilOut = Curves.easeInOutCubic.transform(
          ((t - 0.52) / 0.48).clamp(0.0, 1.0),
        );
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onSkip,
          child: ColoredBox(
            color: scheme.surface.withValues(alpha: 1 - veilOut),
            child: Center(
              child: Opacity(
                opacity: (1 - veilOut) * contentIn,
                child: Transform.translate(
                  offset: Offset(0, (1 - contentIn) * 18 - veilOut * 26),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '年度收听报告',
                        style: TextStyle(
                          fontSize: AppType.microlabel,
                          letterSpacing: 6,
                          fontWeight: AppType.weightSemibold,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: Spacing.lg),
                      Text(
                        '$year',
                        style: TextStyle(
                          fontSize: AppType.display * 2.6,
                          height: 0.95,
                          fontWeight: AppType.weightBold,
                          letterSpacing: -2,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: Spacing.lg),
                      Container(
                        width: 72,
                        height: 2,
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: 0.6),
                          borderRadius: BorderRadius.circular(1),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 章节入场：滚进视口才淡入上浮，播一次就停。关掉内容动效时直接显示。
class _Reveal extends StatelessWidget {
  const _Reveal({
    required this.show,
    required this.reduceMotion,
    required this.child,
  });

  final bool show;
  final bool reduceMotion;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: show ? 1 : 0),
      duration: reduceMotion ? Duration.zero : MotionDuration.xSlow,
      curve: Curves.easeOutCubic,
      builder: (context, value, child) {
        final v = value.clamp(0.0, 1.0);
        if (v >= 1) return child!;
        return Opacity(
          opacity: v,
          child: Transform.translate(
            offset: Offset(0, 24 * (1 - v)),
            child: child,
          ),
        );
      },
      child: child,
    );
  }
}

/// 章节抬头：第几章、标题、副题，用字号和主色把节奏立起来。
class _ChapterHeader extends StatelessWidget {
  const _ChapterHeader({
    required this.index,
    required this.title,
    required this.subtitle,
  });

  final int index;
  final String title;
  final String subtitle;

  static const _numerals = ['一', '二', '三', '四'];

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final numeral = index >= 0 && index < _numerals.length
        ? _numerals[index]
        : '${index + 1}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '第 $numeral 章',
          style: TextStyle(
            fontSize: AppType.microlabel,
            letterSpacing: 4,
            fontWeight: AppType.weightSemibold,
            color: scheme.primary.withValues(alpha: 0.85),
          ),
        ),
        const SizedBox(height: Spacing.sm),
        Text(
          title,
          style: TextStyle(
            fontSize: AppType.display,
            height: 1.1,
            fontWeight: AppType.weightBold,
            letterSpacing: -0.5,
            color: scheme.onSurface,
          ),
        ),
        const SizedBox(height: Spacing.xs),
        Text(
          subtitle,
          style: TextStyle(
            fontSize: AppType.caption,
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

/// 年度总结卡上的圆形年份印章。
class _YearSeal extends StatelessWidget {
  const _YearSeal({required this.year});

  final int year;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: 58,
      height: 58,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: scheme.primary.withValues(alpha: 0.45),
          width: 1.5,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '$year',
            style: TextStyle(
              fontSize: AppType.caption,
              fontWeight: AppType.weightBold,
              letterSpacing: 0.5,
              color: scheme.primary,
            ),
          ),
          Text(
            '年度',
            style: TextStyle(
              fontSize: AppType.microlabel,
              letterSpacing: 2,
              color: scheme.primary.withValues(alpha: 0.75),
            ),
          ),
        ],
      ),
    );
  }
}

class _ChapterRail extends StatelessWidget {
  const _ChapterRail({
    required this.year,
    required this.active,
    required this.onSelected,
  });

  final int year;
  final int active;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      width: 200,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          Spacing.lg,
          Spacing.lg,
          Spacing.sm,
          Spacing.lg,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'PURE MUSIC',
              style: TextStyle(
                fontSize: AppType.microlabel,
                letterSpacing: 4,
                fontWeight: AppType.weightSemibold,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: Spacing.sm),
            Text(
              '$year',
              style: TextStyle(
                fontSize: AppType.display,
                height: 1,
                fontWeight: AppType.weightBold,
                letterSpacing: -0.5,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: Spacing.xl),
            Text(
              '目 录',
              style: TextStyle(
                fontSize: AppType.microlabel,
                letterSpacing: 4,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
              ),
            ),
            const SizedBox(height: Spacing.sm),
            for (var i = 0; i < _Chapter.values.length; i++) ...[
              if (i > 0) const SizedBox(height: Spacing.xs),
              _railItem(context, i, scheme),
            ],
            const Spacer(),
            Text(
              '滚动浏览，点击跳转',
              style: TextStyle(
                fontSize: AppType.caption,
                color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _railItem(BuildContext context, int index, ColorScheme scheme) {
    final chapter = _Chapter.values[index];
    final selected = index == active;
    final foreground = selected
        ? scheme.onSecondaryContainer
        : scheme.onSurfaceVariant;
    return Material(
      color: selected ? scheme.secondaryContainer : Colors.transparent,
      borderRadius: AppRadius.smCircular,
      child: InkWell(
        onTap: () => onSelected(index),
        borderRadius: AppRadius.smCircular,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.md,
            vertical: 10,
          ),
          child: Row(
            children: [
              Icon(chapter.icon, size: 18, color: foreground),
              const SizedBox(width: Spacing.sm),
              Expanded(
                child: Text(
                  chapter.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.body,
                    fontWeight: selected
                        ? AppType.weightSemibold
                        : AppType.weightRegular,
                    color: foreground,
                  ),
                ),
              ),
              const SizedBox(width: Spacing.sm),
              Text(
                '0${index + 1}',
                style: TextStyle(
                  fontSize: AppType.microlabel,
                  letterSpacing: 1,
                  fontWeight: AppType.weightSemibold,
                  color: foreground.withValues(alpha: selected ? 0.8 : 0.45),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChapterChips extends StatelessWidget {
  const _ChapterChips({required this.active, required this.onSelected});

  final int active;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.lg,
        Spacing.xs,
        Spacing.lg,
        Spacing.sm,
      ),
      child: Wrap(
        spacing: Spacing.sm,
        runSpacing: Spacing.sm,
        children: [
          for (var i = 0; i < _Chapter.values.length; i++)
            OutlinedButton.icon(
              onPressed: () => onSelected(i),
              icon: Icon(_Chapter.values[i].icon, size: 18),
              label: Text(_Chapter.values[i].label),
              style: OutlinedButton.styleFrom(
                foregroundColor: i == active
                    ? scheme.onSecondaryContainer
                    : scheme.onSurfaceVariant,
                backgroundColor: i == active ? scheme.secondaryContainer : null,
                side: BorderSide(
                  color: i == active
                      ? Colors.transparent
                      : scheme.outlineVariant,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: AppRadius.smCircular,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _PodiumEntry {
  const _PodiumEntry({
    required this.label,
    required this.icon,
    required this.audio,
    required this.name,
    required this.plays,
    this.circle = false,
  });

  final String label;
  final IconData icon;
  final Audio? audio;
  final String name;
  final int? plays;
  final bool circle;
}

class _PodiumCard extends StatelessWidget {
  const _PodiumCard({
    required this.entry,
    required this.rank,
    required this.vertical,
    required this.coverSize,
  });

  final _PodiumEntry entry;
  final int rank;
  final bool vertical;
  final double coverSize;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final meta = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Text(
              '0$rank',
              style: TextStyle(
                fontSize: AppType.caption,
                letterSpacing: 2,
                fontWeight: AppType.weightBold,
                color: scheme.primary.withValues(alpha: 0.8),
              ),
            ),
            const SizedBox(width: Spacing.sm),
            Flexible(
              child: _EntryLabel(icon: entry.icon, text: entry.label),
            ),
          ],
        ),
        const SizedBox(height: Spacing.xs),
        Text(
          entry.name,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: AppType.subtitle,
            fontWeight: AppType.weightSemibold,
            color: scheme.onSurface,
          ),
        ),
        if (entry.plays != null) ...[
          const SizedBox(height: Spacing.xs),
          Text(
            '播放 ${formatCount(entry.plays!)} 次',
            style: TextStyle(
              fontSize: AppType.caption,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
    return statsCard(
      context,
      child: vertical
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _ReportCover(
                  audio: entry.audio,
                  size: coverSize,
                  circle: entry.circle,
                ),
                const SizedBox(height: Spacing.md),
                meta,
              ],
            )
          : Row(
              children: [
                _ReportCover(
                  audio: entry.audio,
                  size: coverSize,
                  circle: entry.circle,
                ),
                const SizedBox(width: Spacing.md),
                Expanded(child: meta),
              ],
            ),
    );
  }
}

class _EntryLabel extends StatelessWidget {
  const _EntryLabel({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 16, color: scheme.primary),
        const SizedBox(width: 6),
        Text(
          text,
          style: TextStyle(
            fontSize: AppType.microlabel,
            letterSpacing: 1.5,
            fontWeight: AppType.weightMedium,
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class _SummaryRow extends StatelessWidget {
  const _SummaryRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.md),
      child: Row(
        children: [
          SizedBox(
            width: 72,
            child: Text(
              label,
              style: TextStyle(
                fontSize: AppType.caption,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(width: Spacing.md),
          Expanded(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
              style: TextStyle(fontSize: AppType.body, color: scheme.onSurface),
            ),
          ),
        ],
      ),
    );
  }
}

class _ReportCover extends StatefulWidget {
  const _ReportCover({
    required this.audio,
    required this.size,
    this.circle = false,
    this.shadow = false,
  });

  final Audio? audio;
  final double size;
  final bool circle;
  final bool shadow;

  @override
  State<_ReportCover> createState() => _ReportCoverState();
}

class _ReportCoverState extends State<_ReportCover> {
  ImageProvider? _image;

  @override
  void initState() {
    super.initState();
    _image = widget.audio?.cachedLargeCover;
    _load();
  }

  @override
  void didUpdateWidget(_ReportCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.audio, widget.audio)) return;
    setState(() => _image = widget.audio?.cachedLargeCover);
    _load();
  }

  Future<void> _load() async {
    final audio = widget.audio;
    if (audio == null) return;
    final image = await audio.largeCover;
    if (mounted && identical(widget.audio, audio) && image != null) {
      setState(() => _image = image);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final radius = widget.circle ? widget.size / 2 : AppRadius.md;
    return Container(
      width: widget.size,
      height: widget.size,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(radius),
        boxShadow: widget.shadow
            ? [
                BoxShadow(
                  color: scheme.shadow.withValues(alpha: 0.22),
                  blurRadius: 48,
                  offset: const Offset(0, 18),
                ),
              ]
            : null,
      ),
      child: _image == null
          ? Icon(
              Symbols.music_note,
              size: widget.size * 0.28,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.5),
            )
          : Image(image: _image!, fit: BoxFit.cover, gaplessPlayback: true),
    );
  }
}

/// 报告底色：年度歌曲封面模糊铺满，再叠主题色蒙层与光晕。
class _ReportBackground extends StatefulWidget {
  const _ReportBackground({this.audio});

  final Audio? audio;

  @override
  State<_ReportBackground> createState() => _ReportBackgroundState();
}

class _ReportBackgroundState extends State<_ReportBackground> {
  Future<ImageProvider?>? _cover;

  @override
  void initState() {
    super.initState();
    _cover = widget.audio?.mediumCover;
  }

  @override
  void didUpdateWidget(_ReportBackground oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.audio, widget.audio)) return;
    _cover = widget.audio?.mediumCover;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final veil = dark ? const [0.6, 0.82, 0.96] : const [0.78, 0.9, 0.97];
    final cover = _cover;
    return ValueListenableBuilder<bool>(
      valueListenable: WindowRenderGate.instance.framesEnabled,
      builder: (context, framesEnabled, _) {
        return Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(color: scheme.surface),
            if (cover != null && framesEnabled)
              RepaintBoundary(child: DetailCoverAtmosphere(pic: cover)),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    for (final alpha in veil)
                      scheme.surface.withValues(alpha: alpha),
                  ],
                  stops: const [0, 0.55, 1],
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: const Alignment(-0.75, -0.9),
                  radius: 1.1,
                  colors: [
                    scheme.primary.withValues(alpha: dark ? 0.26 : 0.16),
                    scheme.primary.withValues(alpha: 0),
                  ],
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: const Alignment(0.85, 0.95),
                  radius: 1.0,
                  colors: [
                    scheme.tertiary.withValues(alpha: dark ? 0.2 : 0.12),
                    scheme.tertiary.withValues(alpha: 0),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

String _momentLabel(Audio audio) {
  final artist = audio.artist.trim();
  return artist.isEmpty ? audio.title : '$artist - ${audio.title}';
}
