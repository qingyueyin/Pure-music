import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:pure_music/component/motion.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/paths.dart' as app_paths;
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/core/window_render_gate.dart';
import 'package:pure_music/library/audio_library.dart';
import 'package:pure_music/page/stats_page/stats_shared.dart';
import 'package:pure_music/page/stats_page/year_report/year_report_data.dart';
import 'package:pure_music/page/uni_detail_header_blur.dart';
import 'package:pure_music/remote/remote_library.dart';
import 'package:pure_music/services/native/playback_stats_service.dart';

enum _Chapter {
  overview('序章', Symbols.auto_stories),
  rhythm('节奏', Symbols.graphic_eq),
  podium('三甲', Symbols.emoji_events),
  moment('特别一天', Symbols.auto_awesome),
  habits('习惯', Symbols.nights_stay),
  summary('证书', Symbols.workspace_premium);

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
  final GlobalKey _certKey = GlobalKey();
  final List<GlobalKey> _sectionKeys = List.generate(
    _Chapter.values.length,
    (_) => GlobalKey(),
  );

  /// 开场遮幕：年份浮出后再把页面交出去。初始值 1 表示不播。
  late final AnimationController _intro = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
    value: 1,
  );

  late final int _year = widget.year ?? yearReportYear(DateTime.now());
  YearReport? _report;
  bool _loading = true;
  bool _failed = false;
  bool _saving = false;
  int _activeChapter = 0;
  double _viewportWidth = 0;
  double _viewportHeight = 0;
  final Set<int> _revealed = {0};

  bool get _reduceMotion =>
      !AppSettings.instance.enableContentTransitionMotion ||
      MediaQuery.disableAnimationsOf(context);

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

  void _syncViewport(double width, double height) {
    if (width == _viewportWidth && height == _viewportHeight) return;
    _viewportWidth = width;
    _viewportHeight = height;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _handleScroll();
    });
  }

  void _handleScroll() {
    if (!_scroll.hasClients || _viewportHeight <= 0) return;
    final height = _viewportHeight;
    var active = 0;
    var changed = false;
    for (var i = 0; i < _sectionKeys.length; i++) {
      final context = _sectionKeys[i].currentContext;
      if (context == null) continue;
      final box = context.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      if (top < height * 0.45) active = i;
      if (top < height * 0.82 && _revealed.add(i)) changed = true;
    }
    if (active != _activeChapter) {
      _activeChapter = active;
      changed = true;
    }
    if (changed) setState(() {});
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

  Future<void> _saveCertificate() async {
    if (_saving) return;
    final boundary = _certKey.currentContext?.findRenderObject();
    if (boundary is! RenderRepaintBoundary) return;
    setState(() => _saving = true);
    try {
      final image = await boundary.toImage(pixelRatio: 2.5);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      if (data == null) throw StateError('生成图片失败');
      final target = await FilePicker.platform.saveFile(
        dialogTitle: '保存年度报告',
        fileName: 'Pure Music ${_report?.year ?? _year} 年度报告.png',
        type: FileType.custom,
        allowedExtensions: ['png'],
      );
      if (target == null) return;
      final path = target.toLowerCase().endsWith('.png')
          ? target
          : '$target.png';
      await File(path).writeAsBytes(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        flush: true,
      );
      if (!mounted) return;
      showTextOnSnackBar('已保存年度报告', variant: ToastVariant.success);
    } catch (error) {
      if (!mounted) return;
      showTextOnSnackBar('保存失败：$error', variant: ToastVariant.error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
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
              child: _ReportBackground(audio: _backgroundAudio(report)),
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
                              icon: Symbols.music_off,
                              title: '$_year 年还没有收听记录',
                              subtitle: '播放几首歌之后再回来看看',
                            )
                          : _content(report),
                    ),
                  ],
                ),
              ),
            ),
            if (report != null && !closed && !_failed && !report.isEmpty)
              Positioned.fill(
                child: IgnorePointer(
                  ignoring: _intro.value >= 1,
                  child: _IntroVeil(
                    animation: _intro,
                    year: report.year,
                    subtitle: _introSubtitle(report),
                    onSkip: () => _intro.value = 1,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Audio? _backgroundAudio(YearReport? report) {
    if (report == null) return null;
    return switch (_Chapter.values[_activeChapter]) {
      _Chapter.overview => report.song?.audio ?? report.album?.audio,
      _Chapter.rhythm => report.song?.audio ?? report.album?.audio,
      _Chapter.podium => report.artist?.audio ?? report.song?.audio,
      _Chapter.moment =>
        report.busiestDay?.topTrack?.audio ?? report.song?.audio,
      _Chapter.habits => report.latestNight?.audio ?? report.song?.audio,
      _Chapter.summary => report.album?.audio ?? report.song?.audio,
    };
  }

  String _introSubtitle(YearReport report) {
    final first = report.firstPlayedAt;
    if (report.isPartialYear && first != null) {
      return '故事从 ${first.month} 月 ${first.day} 日开始';
    }
    return '这一年的声音，都在这里';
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
    return LayoutBuilder(
      builder: (context, constraints) {
        _syncViewport(constraints.maxWidth, constraints.maxHeight);
        final minHeight = (constraints.maxHeight - 48).clamp(0.0, 820.0);
        return SingleChildScrollView(
          key: _viewportKey,
          controller: _scroll,
          padding: const EdgeInsets.fromLTRB(
            Spacing.lg,
            Spacing.sm,
            Spacing.lg,
            Spacing.xl * 2,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 880),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _section(
                    0,
                    minHeight,
                    _Reveal(
                      show: _revealed.contains(0),
                      child: _overviewSection(report),
                    ),
                  ),
                  _section(
                    1,
                    minHeight,
                    _Reveal(
                      show: _revealed.contains(1),
                      child: _rhythmSection(report),
                    ),
                  ),
                  _section(
                    2,
                    minHeight,
                    _Reveal(
                      show: _revealed.contains(2),
                      child: _podiumSection(report),
                    ),
                  ),
                  _section(
                    3,
                    minHeight,
                    _Reveal(
                      show: _revealed.contains(3),
                      child: _momentSection(report),
                    ),
                  ),
                  _section(
                    4,
                    minHeight,
                    _Reveal(
                      show: _revealed.contains(4),
                      child: _habitsSection(report),
                    ),
                  ),
                  _section(
                    5,
                    minHeight,
                    _Reveal(
                      show: _revealed.contains(5),
                      child: _summarySection(report),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _section(int index, double minHeight, Widget child) {
    return Container(
      key: _sectionKeys[index],
      constraints: BoxConstraints(minHeight: minHeight),
      padding: const EdgeInsets.symmetric(vertical: Spacing.xl),
      child: Center(child: child),
    );
  }

  // ---------------------------------------------------------------------------
  // 序章
  // ---------------------------------------------------------------------------

  Widget _overviewSection(YearReport report) {
    final scheme = Theme.of(context).colorScheme;
    final first = report.firstPlayedAt;
    final song = report.song;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 760;
        final text = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'PURE MUSIC · 年度收听报告',
              style: TextStyle(
                fontSize: AppType.microlabel,
                letterSpacing: 5,
                fontWeight: AppType.weightSemibold,
                color: scheme.primary.withValues(alpha: 0.9),
              ),
            ),
            const SizedBox(height: Spacing.md),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  '${report.year}',
                  style: TextStyle(
                    fontSize: AppType.display * 2.8,
                    height: 1,
                    fontWeight: AppType.weightBold,
                    letterSpacing: -2,
                    color: scheme.onSurface,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 8, left: 4),
                  child: Text(
                    '年',
                    style: TextStyle(
                      fontSize: AppType.hero,
                      fontWeight: AppType.weightSemibold,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: Spacing.md),
            Text(
              report.isPartialYear && first != null
                  ? '故事从 ${first.month} 月 ${first.day} 日开始'
                  : '这一年的声音，都在这里',
              style: TextStyle(
                fontSize: AppType.hero,
                height: 1.3,
                fontWeight: AppType.weightSemibold,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: Spacing.md),
            Text(
              '${formatCount(report.totalPlays)} 次播放，'
              '${formatDuration(report.totalSeconds)}。'
              '音乐陪你走过了 ${report.activeDays} 天。',
              style: TextStyle(
                fontSize: AppType.subtitle,
                height: 1.6,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: Spacing.xl),
            _heroStats(report, scheme),
          ],
        );
        final cover = song == null
            ? null
            : _BigCover(
                audio: song.audio,
                size: wide ? 220 : 150,
                label: '年度歌曲',
              );
        if (!wide) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              text,
              if (cover != null) ...[
                const SizedBox(height: Spacing.xl),
                Center(child: cover),
              ],
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(child: text),
            const SizedBox(width: Spacing.xl),
            cover ?? const SizedBox.shrink(),
          ],
        );
      },
    );
  }

  Widget _heroStats(YearReport report, ColorScheme scheme) {
    return Wrap(
      spacing: Spacing.xl,
      runSpacing: Spacing.md,
      children: [
        _HeroStat(
          value: _CountUp(
            value: report.totalPlays,
            show: _revealed.contains(0),
            style: TextStyle(
              fontSize: AppType.display * 1.1,
              height: 1,
              fontWeight: AppType.weightBold,
              color: scheme.onSurface,
            ),
          ),
          label: '次播放',
        ),
        _HeroStat(
          value: Text(
            formatDuration(report.totalSeconds),
            style: TextStyle(
              fontSize: AppType.display * 1.1,
              height: 1,
              fontWeight: AppType.weightBold,
              color: scheme.onSurface,
            ),
          ),
          label: '收听时长',
        ),
        _HeroStat(
          value: _CountUp(
            value: report.activeDays,
            show: _revealed.contains(0),
            suffix: ' 天',
            style: TextStyle(
              fontSize: AppType.display * 1.1,
              height: 1,
              fontWeight: AppType.weightBold,
              color: scheme.onSurface,
            ),
          ),
          label: '有音乐的日子',
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 第一章：节奏
  // ---------------------------------------------------------------------------

  Widget _rhythmSection(YearReport report) {
    final scheme = Theme.of(context).colorScheme;
    final show = _revealed.contains(1);
    final months = report.monthlyPlays;
    final maxMonth = months.fold<int>(
      0,
      (max, value) => value > max ? value : max,
    );
    final peakMonth = months.indexOf(maxMonth) + 1;
    final peakHour = report.peakHour;
    final firstMonth = months.indexWhere((value) => value > 0) + 1;
    final lastMonth = months.lastIndexWhere((value) => value > 0) + 1;
    final span = firstMonth == 0
        ? '这一年'
        : firstMonth == lastMonth
        ? '$firstMonth 月'
        : '$firstMonth 月到 $lastMonth 月';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _ChapterHeader(index: 0, title: '节奏', subtitle: '一年十二个月，一天二十四小时'),
        const SizedBox(height: Spacing.lg),
        Text(
          '$span，你最常在${_hourLabel(peakHour)}听歌。',
          style: TextStyle(
            fontSize: AppType.hero,
            height: 1.4,
            fontWeight: AppType.weightSemibold,
            color: scheme.onSurface,
          ),
        ),
        const SizedBox(height: Spacing.lg),
        LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= 760;
            final monthly = _chartCard(
              title: '月度播放',
              subtitle: maxMonth == 0 ? '还没有数据' : '$peakMonth 月最多',
              child: _MonthlyChart(
                values: months,
                show: show,
                peakMonth: peakMonth,
              ),
            );
            final hourly = _chartCard(
              title: '时段分布',
              subtitle: '${_hourLabel(peakHour)}最多',
              child: _HourlyChart(
                values: report.hourlyPlays,
                show: show,
                peakHour: peakHour,
              ),
            );
            if (!wide) {
              return Column(
                children: [
                  monthly,
                  const SizedBox(height: Spacing.md),
                  hourly,
                ],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 3, child: monthly),
                const SizedBox(width: Spacing.md),
                Expanded(flex: 2, child: hourly),
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _chartCard({
    required String title,
    required String subtitle,
    required Widget child,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return statsCard(
      context,
      padding: const EdgeInsets.fromLTRB(
        Spacing.md,
        Spacing.md,
        Spacing.md,
        Spacing.sm,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: AppType.body,
                    fontWeight: AppType.weightSemibold,
                    color: scheme.onSurface,
                  ),
                ),
              ),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: AppType.caption,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: Spacing.md),
          child,
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 第二章：年度三甲
  // ---------------------------------------------------------------------------

  Widget _podiumSection(YearReport report) {
    final groups = <Widget>[
      _PodiumGroup(
        label: '年度歌曲',
        icon: Symbols.music_note,
        rows: [
          for (var i = 0; i < report.topTracks.length; i++)
            _PodiumRow(
              rank: i + 1,
              title: report.topTracks[i].audio.title,
              subtitle: report.topTracks[i].audio.artist,
              plays: report.topTracks[i].plays,
              audio: report.topTracks[i].audio,
            ),
        ],
      ),
      _PodiumGroup(
        label: '年度歌手',
        icon: Symbols.person,
        rows: [
          for (var i = 0; i < report.topArtists.length; i++)
            _PodiumRow(
              rank: i + 1,
              title: report.topArtists[i].name,
              subtitle: '歌手',
              plays: report.topArtists[i].plays,
              audio: report.topArtists[i].audio,
              circle: true,
            ),
        ],
      ),
      _PodiumGroup(
        label: '年度专辑',
        icon: Symbols.album,
        rows: [
          for (var i = 0; i < report.topAlbums.length; i++)
            _PodiumRow(
              rank: i + 1,
              title: report.topAlbums[i].name,
              subtitle: report.topAlbums[i].artist,
              plays: report.topAlbums[i].plays,
              audio: report.topAlbums[i].audio,
            ),
        ],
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
              return IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < groups.length; i++) ...[
                      if (i > 0) const SizedBox(width: Spacing.md),
                      Expanded(child: groups[i]),
                    ],
                  ],
                ),
              );
            }
            return Column(
              children: [
                for (var i = 0; i < groups.length; i++) ...[
                  if (i > 0) const SizedBox(height: Spacing.md),
                  groups[i],
                ],
              ],
            );
          },
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 第三章：特别的一天
  // ---------------------------------------------------------------------------

  Widget _momentSection(YearReport report) {
    final scheme = Theme.of(context).colorScheme;
    final day = report.busiestDay;
    final loop = report.loop;
    if (day == null) {
      return _emptySection(
        index: 2,
        title: '特别的一天',
        subtitle: '播放最多的一天',
        text: '这一年还没有足够的数据',
      );
    }
    final dayCard = statsCard(
      context,
      padding: const EdgeInsets.all(Spacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${day.day.month} 月 ${day.day.day} 日',
            style: TextStyle(
              fontSize: AppType.display * 2,
              height: 1.05,
              fontWeight: AppType.weightBold,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: Spacing.xs),
          Text(
            weekdayLabel(day.day.weekday),
            style: TextStyle(
              fontSize: AppType.body,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Spacing.lg),
          Divider(color: scheme.outlineVariant.withValues(alpha: 0.4)),
          const SizedBox(height: Spacing.md),
          Text(
            '这一天，你播放了 ${day.plays} 次',
            style: TextStyle(
              fontSize: AppType.hero,
              fontWeight: AppType.weightSemibold,
              color: scheme.onSurface,
            ),
          ),
          if (day.lastPlayedAt != null) ...[
            const SizedBox(height: Spacing.xs),
            Text(
              '${day.trackCount} 首歌，一直听到 ${_clock(day.lastPlayedAt!)}',
              style: TextStyle(
                fontSize: AppType.body,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ] else ...[
            const SizedBox(height: Spacing.xs),
            Text(
              '${day.trackCount} 首歌',
              style: TextStyle(
                fontSize: AppType.body,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
    final loopTrack = day.topTrackPlays >= 2 ? day.topTrack : null;
    final spotlight = loopTrack?.audio ?? day.lastAudio;
    final trackCard = statsCard(
      context,
      padding: const EdgeInsets.all(Spacing.lg),
      child: spotlight == null
          ? Text(
              '这一天没有留下完整的曲目记录',
              style: TextStyle(
                fontSize: AppType.body,
                color: scheme.onSurfaceVariant,
              ),
            )
          : Row(
              children: [
                _CoverThumb(audio: spotlight, size: 72),
                const SizedBox(width: Spacing.lg),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        loopTrack != null ? '当天循环最多' : '那天最后听的是',
                        style: TextStyle(
                          fontSize: AppType.microlabel,
                          letterSpacing: 3,
                          fontWeight: AppType.weightSemibold,
                          color: scheme.primary.withValues(alpha: 0.9),
                        ),
                      ),
                      const SizedBox(height: Spacing.xs),
                      Text(
                        spotlight.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.hero,
                          height: 1.2,
                          fontWeight: AppType.weightSemibold,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: Spacing.xs),
                      Text(
                        loopTrack != null
                            ? '${spotlight.artist} · '
                                  '${day.topTrackPlays} 遍'
                            : '${spotlight.artist} · '
                                  '当天共 ${day.trackCount} 首歌',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: AppType.body,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _ChapterHeader(index: 2, title: '特别的一天', subtitle: '播放最多的一天'),
        const SizedBox(height: Spacing.lg),
        LayoutBuilder(
          builder: (context, constraints) {
            if (constraints.maxWidth >= 760) {
              return IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(flex: 2, child: dayCard),
                    const SizedBox(width: Spacing.md),
                    Expanded(flex: 3, child: trackCard),
                  ],
                ),
              );
            }
            return Column(
              children: [
                dayCard,
                const SizedBox(height: Spacing.md),
                trackCard,
              ],
            );
          },
        ),
        if (loop != null) ...[
          const SizedBox(height: Spacing.md),
          statsCard(
            context,
            padding: const EdgeInsets.all(Spacing.lg),
            child: Row(
              children: [
                Icon(Symbols.repeat, size: 24, color: scheme.primary),
                const SizedBox(width: Spacing.md),
                Expanded(
                  child: Text(
                    _loopSentence(loop, day),
                    style: TextStyle(
                      fontSize: AppType.body,
                      height: 1.6,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 第四章：听歌习惯
  // ---------------------------------------------------------------------------

  Widget _habitsSection(YearReport report) {
    final scheme = Theme.of(context).colorScheme;
    final first = report.firstPlayedAt;
    final latest = report.latestNight;
    final loop = report.loop;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _ChapterHeader(index: 3, title: '听歌习惯', subtitle: '那些只有数据记得的事'),
        const SizedBox(height: Spacing.lg),
        buildMetricGrid(
          context,
          columnsFor: (width) => width >= 840 ? 3 : (width >= 520 ? 2 : 1),
          tiles: (width) => [
            buildMetricTile(
              context,
              width: width,
              icon: Symbols.calendar_month,
              color: scheme.primary,
              label: '活跃天数',
              value: '${report.activeDays} 天',
            ),
            buildMetricTile(
              context,
              width: width,
              icon: Symbols.local_fire_department,
              color: scheme.tertiary,
              label: '最长连续',
              value: '${report.maxStreakDays} 天',
            ),
            buildMetricTile(
              context,
              width: width,
              icon: Symbols.bedtime,
              color: scheme.secondary,
              label: '最晚一次',
              value: latest == null ? '—' : _clock(latest.playedAt),
            ),
            buildMetricTile(
              context,
              width: width,
              icon: Symbols.repeat,
              color: scheme.primary,
              label: '单曲循环',
              value: loop == null ? '—' : '${loop.track.plays} 遍',
            ),
            buildMetricTile(
              context,
              width: width,
              icon: Symbols.music_note,
              color: scheme.tertiary,
              label: '听过歌曲',
              value: '${report.trackCount} 首',
            ),
            buildMetricTile(
              context,
              width: width,
              icon: Symbols.person,
              color: scheme.secondary,
              label: '听过歌手',
              value: '${report.artistCount} 位',
            ),
            buildMetricTile(
              context,
              width: width,
              icon: Symbols.album,
              color: scheme.primary,
              label: '听过专辑',
              value: '${report.albumCount} 张',
            ),
          ],
        ),
        const SizedBox(height: Spacing.lg),
        statsCard(
          context,
          padding: const EdgeInsets.all(Spacing.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (first != null)
                _FactRow(
                  icon: Symbols.play_circle,
                  text:
                      '第一次播放是 ${_monthDay(first)} ${_clock(first)}，'
                      '听的是《${report.firstAudio?.title ?? '—'}》。',
                ),
              if (latest != null)
                _FactRow(
                  icon: Symbols.nightlight,
                  text:
                      '最晚的一次是 ${_monthDay(latest.playedAt)} '
                      '${_clock(latest.playedAt)}，'
                      '还在听《${latest.audio.title}》。',
                ),
              _FactRow(
                icon: Symbols.speed,
                text:
                    '平均每个有音乐的日子，你播放了 '
                    '${report.averagePlaysPerActiveDay.toStringAsFixed(1)} 次。',
              ),
              _FactRow(
                icon: Symbols.hourglass_top,
                text:
                    '把总时长连起来，相当于 '
                    '${report.totalDays.toStringAsFixed(1)} 天。',
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 第五章：年度证书
  // ---------------------------------------------------------------------------

  Widget _summarySection(YearReport report) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _ChapterHeader(index: 4, title: '年度证书', subtitle: '把这一年收好'),
        const SizedBox(height: Spacing.lg),
        RepaintBoundary(
          key: _certKey,
          child: Container(
            color: scheme.surface,
            padding: const EdgeInsets.all(Spacing.md),
            child: _Certificate(report: report),
          ),
        ),
        const SizedBox(height: Spacing.lg),
        Wrap(
          spacing: Spacing.md,
          runSpacing: Spacing.sm,
          alignment: WrapAlignment.center,
          children: [
            FilledButton.icon(
              onPressed: _saving ? null : _saveCertificate,
              icon: Icon(
                _saving ? Symbols.hourglass_top : Symbols.download,
                size: 18,
              ),
              label: Text(_saving ? '正在保存…' : '保存为图片'),
            ),
            TextButton.icon(
              onPressed: _close,
              icon: const Icon(Symbols.arrow_back, size: 18),
              label: const Text('返回统计'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _emptySection({
    required int index,
    required String title,
    required String subtitle,
    required String text,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ChapterHeader(index: index, title: title, subtitle: subtitle),
        const SizedBox(height: Spacing.lg),
        Text(
          text,
          style: TextStyle(
            fontSize: AppType.body,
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
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 40, color: scheme.onSurfaceVariant),
          const SizedBox(height: Spacing.md),
          Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: AppType.hero,
              fontWeight: AppType.weightSemibold,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: Spacing.xs),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: AppType.body,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  String _loopSentence(YearReportLoop loop, YearReportDay day) {
    final sameDay =
        loop.day.year == day.day.year &&
        loop.day.month == day.day.month &&
        loop.day.day == day.day.day;
    final prefix = sameDay ? '就是这一天，' : '${_monthDay(loop.day)}，';
    return '$prefix你把《${loop.track.audio.title}》听了 '
        '${loop.track.plays} 遍。';
  }
}

// -----------------------------------------------------------------------------
// 共享小组件
// -----------------------------------------------------------------------------

class _HeroStat extends StatelessWidget {
  const _HeroStat({required this.value, required this.label});

  final Widget value;
  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        value,
        const SizedBox(height: Spacing.xs),
        Text(
          label,
          style: TextStyle(
            fontSize: AppType.caption,
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class _CountUp extends StatelessWidget {
  const _CountUp({
    required this.value,
    required this.show,
    required this.style,
    this.suffix = '',
  });

  final int value;
  final bool show;
  final TextStyle style;
  final String suffix;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: show ? value.toDouble() : 0),
      duration: reduceMotion ? Duration.zero : MotionDuration.xSlow,
      curve: Curves.easeOutCubic,
      builder: (context, animated, _) {
        return Text('${animated.round()}$suffix', style: style);
      },
    );
  }
}

class _BigCover extends StatelessWidget {
  const _BigCover({
    required this.audio,
    required this.size,
    required this.label,
  });

  final Audio audio;
  final double size;
  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            borderRadius: AppRadius.mdCircular,
            boxShadow: [
              BoxShadow(
                color: scheme.shadow.withValues(alpha: 0.18),
                blurRadius: 28,
                offset: const Offset(0, 12),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: _CoverThumb(audio: audio, size: size, radius: AppRadius.md),
        ),
        const SizedBox(height: Spacing.md),
        Text(
          label,
          style: TextStyle(
            fontSize: AppType.microlabel,
            letterSpacing: 4,
            fontWeight: AppType.weightSemibold,
            color: scheme.primary.withValues(alpha: 0.9),
          ),
        ),
        const SizedBox(height: Spacing.xs),
        Text(
          audio.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: AppType.body,
            fontWeight: AppType.weightSemibold,
            color: scheme.onSurface,
          ),
        ),
        Text(
          audio.artist,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: AppType.caption,
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class _CoverThumb extends StatefulWidget {
  const _CoverThumb({
    required this.audio,
    required this.size,
    this.circle = false,
    this.radius = AppRadius.sm,
  });

  final Audio? audio;
  final double size;
  final bool circle;
  final double radius;

  @override
  State<_CoverThumb> createState() => _CoverThumbState();
}

class _CoverThumbState extends State<_CoverThumb> {
  Future<ImageProvider?>? _cover;

  @override
  void initState() {
    super.initState();
    _cover = widget.audio?.mediumCover;
  }

  @override
  void didUpdateWidget(_CoverThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.audio?.path == widget.audio?.path) return;
    _cover = widget.audio?.mediumCover;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final size = widget.size;
    final fallback = ColoredBox(
      color: scheme.surfaceContainerHighest,
      child: Icon(
        Symbols.music_note,
        size: size * 0.4,
        color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
      ),
    );
    final future = _cover;
    final child = future == null
        ? fallback
        : FutureBuilder<ImageProvider?>(
            future: future,
            builder: (context, snapshot) {
              final provider = snapshot.data;
              if (provider == null) return fallback;
              return Image(
                image: provider,
                width: size,
                height: size,
                fit: BoxFit.cover,
                errorBuilder: (context, error, stackTrace) => fallback,
              );
            },
          );
    return ClipRRect(
      borderRadius: widget.circle
          ? BorderRadius.circular(size / 2)
          : BorderRadius.circular(widget.radius),
      child: SizedBox(width: size, height: size, child: child),
    );
  }
}

class _ChapterHeader extends StatelessWidget {
  const _ChapterHeader({
    required this.index,
    required this.title,
    required this.subtitle,
  });

  final int index;
  final String title;
  final String subtitle;

  static const _numerals = ['一', '二', '三', '四', '五'];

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

class _YearSeal extends StatelessWidget {
  const _YearSeal({required this.year});

  final int year;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: 64,
      height: 64,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: scheme.primary.withValues(alpha: 0.55),
          width: 1.5,
        ),
      ),
      child: Center(
        child: Text(
          '$year',
          style: TextStyle(
            fontSize: AppType.caption,
            fontWeight: AppType.weightSemibold,
            letterSpacing: 1,
            color: scheme.primary,
          ),
        ),
      ),
    );
  }
}

class _Certificate extends StatelessWidget {
  const _Certificate({required this.report});

  final YearReport report;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final song = report.song;
    final artist = report.artist;
    final album = report.album;
    final day = report.busiestDay;
    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: AppRadius.mdCircular,
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.6)),
      ),
      padding: const EdgeInsets.all(Spacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '年度收听证书',
                      style: TextStyle(
                        fontSize: AppType.microlabel,
                        letterSpacing: 5,
                        fontWeight: AppType.weightSemibold,
                        color: scheme.primary.withValues(alpha: 0.9),
                      ),
                    ),
                    const SizedBox(height: Spacing.sm),
                    Text(
                      'PURE MUSIC · ${report.year}',
                      style: TextStyle(
                        fontSize: AppType.caption,
                        letterSpacing: 2,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              _YearSeal(year: report.year),
            ],
          ),
          const SizedBox(height: Spacing.xl),
          Text(
            '${report.year}',
            style: TextStyle(
              fontSize: AppType.display * 2.4,
              height: 1,
              fontWeight: AppType.weightBold,
              letterSpacing: -1.5,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: Spacing.md),
          Text(
            '这一年，你在 Pure Music 里播放了 '
            '${formatCount(report.totalPlays)} 次，'
            '共 ${formatDuration(report.totalSeconds)}。',
            style: TextStyle(
              fontSize: AppType.subtitle,
              height: 1.6,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: Spacing.xl),
          Divider(color: scheme.outlineVariant.withValues(alpha: 0.5)),
          _CertRow(
            label: '年度歌曲',
            value: song == null
                ? '—'
                : '${song.audio.title} · ${song.audio.artist}',
          ),
          _CertRow(label: '年度歌手', value: artist?.name ?? '—'),
          _CertRow(
            label: '年度专辑',
            value: album == null ? '—' : '${album.name} · ${album.artist}',
          ),
          _CertRow(
            label: '特别的一天',
            value: day == null
                ? '—'
                : '${day.day.month} 月 ${day.day.day} 日，'
                      '${day.plays} 次播放',
          ),
          Divider(color: scheme.outlineVariant.withValues(alpha: 0.5)),
          const SizedBox(height: Spacing.md),
          Row(
            children: [
              Text(
                'PURE MUSIC · ${report.year}',
                style: TextStyle(
                  fontSize: AppType.microlabel,
                  letterSpacing: 2,
                  fontWeight: AppType.weightSemibold,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              Text(
                '数据来自本地播放记录',
                style: TextStyle(
                  fontSize: AppType.microlabel,
                  color: scheme.onSurfaceVariant.withValues(alpha: 0.8),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CertRow extends StatelessWidget {
  const _CertRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 88,
            child: Text(
              label,
              style: TextStyle(
                fontSize: AppType.caption,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontSize: AppType.body,
                fontWeight: AppType.weightSemibold,
                color: scheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _FactRow extends StatelessWidget {
  const _FactRow({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: scheme.primary),
          const SizedBox(width: Spacing.md),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: AppType.body,
                height: 1.6,
                color: scheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PodiumGroup extends StatelessWidget {
  const _PodiumGroup({
    required this.label,
    required this.icon,
    required this.rows,
  });

  final String label;
  final IconData icon;
  final List<_PodiumRow> rows;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return statsCard(
      context,
      padding: const EdgeInsets.all(Spacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, size: 18, color: scheme.primary),
              const SizedBox(width: Spacing.sm),
              Text(
                label,
                style: TextStyle(
                  fontSize: AppType.body,
                  fontWeight: AppType.weightSemibold,
                  color: scheme.onSurface,
                ),
              ),
            ],
          ),
          const SizedBox(height: Spacing.sm),
          if (rows.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: Spacing.md),
              child: Text(
                '还没有数据',
                style: TextStyle(
                  fontSize: AppType.caption,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            )
          else
            for (var i = 0; i < rows.length; i++) ...[
              if (i > 0)
                Divider(
                  height: Spacing.md,
                  color: scheme.outlineVariant.withValues(alpha: 0.35),
                ),
              rows[i],
            ],
        ],
      ),
    );
  }
}

class _PodiumRow extends StatelessWidget {
  const _PodiumRow({
    required this.rank,
    required this.title,
    required this.subtitle,
    required this.plays,
    required this.audio,
    this.circle = false,
  });

  final int rank;
  final String title;
  final String subtitle;
  final int plays;
  final Audio? audio;
  final bool circle;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
      child: Row(
        children: [
          SizedBox(
            width: 24,
            child: Text(
              '0$rank',
              style: TextStyle(
                fontSize: AppType.microlabel,
                letterSpacing: 1,
                fontWeight: AppType.weightSemibold,
                color: scheme.primary.withValues(alpha: 0.8),
              ),
            ),
          ),
          _CoverThumb(audio: audio, size: 44, circle: circle),
          const SizedBox(width: Spacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.body,
                    fontWeight: AppType.weightSemibold,
                    color: scheme.onSurface,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.caption,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: Spacing.sm),
          Text(
            '$plays 次',
            style: TextStyle(
              fontSize: AppType.caption,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _MonthlyChart extends StatelessWidget {
  const _MonthlyChart({
    required this.values,
    required this.show,
    required this.peakMonth,
  });

  final List<int> values;
  final bool show;
  final int peakMonth;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final maxValue = values.fold<int>(
      0,
      (max, value) => value > max ? value : max,
    );
    return SizedBox(
      height: 150,
      child: TweenAnimationBuilder<double>(
        tween: Tween<double>(begin: 0, end: show ? 1 : 0),
        duration: reduceMotion ? Duration.zero : MotionDuration.xSlow,
        curve: Curves.easeOutCubic,
        builder: (context, t, _) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (var i = 0; i < values.length; i++)
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: Column(
                      children: [
                        Expanded(
                          child: Align(
                            alignment: Alignment.bottomCenter,
                            child: FractionallySizedBox(
                              heightFactor: maxValue == 0
                                  ? 0
                                  : (values[i] / maxValue) * t,
                              child: Container(
                                decoration: BoxDecoration(
                                  color: i + 1 == peakMonth
                                      ? scheme.primary
                                      : scheme.primary.withValues(alpha: 0.28),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '${i + 1}',
                          style: TextStyle(
                            fontSize: AppType.microlabel,
                            color: i + 1 == peakMonth
                                ? scheme.onSurface
                                : scheme.onSurfaceVariant.withValues(
                                    alpha: 0.5,
                                  ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _HourlyChart extends StatelessWidget {
  const _HourlyChart({
    required this.values,
    required this.show,
    required this.peakHour,
  });

  final List<int> values;
  final bool show;
  final int peakHour;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final maxValue = values.fold<int>(
      0,
      (max, value) => value > max ? value : max,
    );
    return SizedBox(
      height: 150,
      child: TweenAnimationBuilder<double>(
        tween: Tween<double>(begin: 0, end: show ? 1 : 0),
        duration: reduceMotion ? Duration.zero : MotionDuration.xSlow,
        curve: Curves.easeOutCubic,
        builder: (context, t, _) {
          return Column(
            children: [
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    for (var i = 0; i < values.length; i++)
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 1.5),
                          child: Align(
                            alignment: Alignment.bottomCenter,
                            child: FractionallySizedBox(
                              heightFactor: maxValue == 0
                                  ? 0
                                  : (values[i] / maxValue) * t,
                              child: Container(
                                decoration: BoxDecoration(
                                  color: i == peakHour
                                      ? scheme.tertiary
                                      : scheme.tertiary.withValues(alpha: 0.3),
                                  borderRadius: BorderRadius.circular(3),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  for (final hour in const [0, 6, 12, 18, 23])
                    Text(
                      '$hour',
                      style: TextStyle(
                        fontSize: AppType.microlabel,
                        color: hour == peakHour
                            ? scheme.onSurface
                            : scheme.onSurfaceVariant.withValues(alpha: 0.5),
                      ),
                    ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}

class _Reveal extends StatefulWidget {
  const _Reveal({required this.show, required this.child});

  final bool show;
  final Widget child;

  @override
  State<_Reveal> createState() => _RevealState();
}

class _RevealState extends State<_Reveal> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: MotionDuration.xSlow,
  );
  late final Animation<double> _animation = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
  );

  @override
  void initState() {
    super.initState();
    if (widget.show) _controller.value = 1;
  }

  @override
  void didUpdateWidget(_Reveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.show && !oldWidget.show) {
      if (MediaQuery.disableAnimationsOf(context)) {
        _controller.value = 1;
      } else {
        _controller.forward();
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _animation,
      builder: (context, child) {
        return Opacity(
          opacity: _animation.value,
          child: Transform.translate(
            offset: Offset(0, (1 - _animation.value) * 24),
            child: child,
          ),
        );
      },
      child: widget.child,
    );
  }
}

class _IntroVeil extends StatelessWidget {
  const _IntroVeil({
    required this.animation,
    required this.year,
    required this.subtitle,
    required this.onSkip,
  });

  final Animation<double> animation;
  final int year;
  final String subtitle;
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
                      const SizedBox(height: Spacing.md),
                      Text(
                        '$year',
                        style: TextStyle(
                          fontSize: AppType.display * 2.6,
                          height: 1,
                          fontWeight: AppType.weightBold,
                          letterSpacing: -2,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: Spacing.md),
                      Container(width: 48, height: 2, color: scheme.primary),
                      const SizedBox(height: Spacing.md),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: AppType.body,
                          color: scheme.onSurfaceVariant,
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
    return Container(
      width: 200,
      padding: const EdgeInsets.fromLTRB(
        Spacing.md,
        Spacing.lg,
        Spacing.sm,
        Spacing.lg,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: Spacing.sm),
            child: Text(
              '$year',
              style: TextStyle(
                fontSize: AppType.display,
                height: 1,
                fontWeight: AppType.weightBold,
                color: scheme.onSurface,
              ),
            ),
          ),
          const SizedBox(height: Spacing.xs),
          Padding(
            padding: const EdgeInsets.only(left: Spacing.sm),
            child: Text(
              '目 录',
              style: TextStyle(
                fontSize: AppType.microlabel,
                letterSpacing: 4,
                fontWeight: AppType.weightSemibold,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: Spacing.lg),
          for (var i = 0; i < _Chapter.values.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: Spacing.xs),
              child: _railItem(context, i, scheme),
            ),
        ],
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
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(
        Spacing.lg,
        Spacing.xs,
        Spacing.lg,
        Spacing.xs,
      ),
      child: Row(
        children: [
          for (var i = 0; i < _Chapter.values.length; i++)
            Padding(
              padding: const EdgeInsets.only(right: Spacing.sm),
              child: ChoiceChip(
                selected: i == active,
                onSelected: (_) => onSelected(i),
                avatar: Icon(
                  _Chapter.values[i].icon,
                  size: 16,
                  color: i == active
                      ? scheme.onSecondaryContainer
                      : scheme.onSurfaceVariant,
                ),
                label: Text(_Chapter.values[i].label),
                showCheckmark: false,
              ),
            ),
        ],
      ),
    );
  }
}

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
    if (oldWidget.audio?.path == widget.audio?.path) return;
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
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 700),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInOutCubic,
                layoutBuilder: (currentChild, previousChildren) => Stack(
                  fit: StackFit.expand,
                  children: [...previousChildren, ?currentChild],
                ),
                child: RepaintBoundary(
                  key: ValueKey(widget.audio?.path ?? ''),
                  child: DetailCoverAtmosphere(pic: cover),
                ),
              ),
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
          ],
        );
      },
    );
  }
}

String _monthDay(DateTime date) => '${date.month} 月 ${date.day} 日';

String _clock(DateTime date) =>
    '${date.hour.toString().padLeft(2, '0')}:'
    '${date.minute.toString().padLeft(2, '0')}';

String _hourLabel(int hour) {
  if (hour < 6) return '凌晨 ${hour == 0 ? 12 : hour} 点';
  if (hour < 9) return '早上 $hour 点';
  if (hour < 12) return '上午 $hour 点';
  if (hour < 14) return '中午 ${hour == 12 ? 12 : hour - 12} 点';
  if (hour < 18) return '下午 ${hour - 12} 点';
  if (hour < 23) return '晚上 ${hour - 12} 点';
  return '深夜 11 点';
}
