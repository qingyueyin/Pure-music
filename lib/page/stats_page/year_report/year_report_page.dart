import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/gestures.dart';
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
import 'package:pure_music/library/audio_library.dart';
import 'package:pure_music/page/stats_page/stats_shared.dart';
import 'package:pure_music/page/stats_page/year_report/year_report_data.dart';
import 'package:pure_music/remote/remote_library.dart';
import 'package:pure_music/services/native/playback_stats_service.dart';

enum _Chapter {
  overview('序章', Symbols.auto_stories),
  rhythm('节拍', Symbols.graphic_eq),
  podium('加冕', Symbols.emoji_events),
  moment('高光', Symbols.auto_awesome),
  habits('相伴', Symbols.nights_stay),
  summary('证书', Symbols.workspace_premium);

  const _Chapter(this.label, this.icon);

  final String label;
  final IconData icon;
}

/// 年度报告自己的字号刻度：统计页的 AppType 停在 32 号，
/// 整屏页面需要更大的跨度，才撑得出主角与配角的对比。
abstract final class _Yr {
  /// 年份、日期这类整页主角。
  static const double mega = 104;

  /// 关键数字。
  static const double number = 40;

  /// 章节标题。
  static const double display = 46;

  /// 段落领句。
  static const double statement = 30;

  /// 冠军曲名、章节内的次主角。
  static const double lead = 21;

  static const double body = 15;
  static const double meta = 12.5;
  static const double micro = 11;
}

/// 年度收听报告：整屏分页的沉浸式报告。
///
/// 每章占满一屏，用滚轮或方向键翻页；宽窗口左侧固定章节目录，中窗口用顶部 chip 条，
/// 窄窗口只保留返回按钮。视觉全部走主题 token 与统计页现成组件。
class YearReportPage extends StatefulWidget {
  const YearReportPage({super.key, this.year});

  final int? year;

  @override
  State<YearReportPage> createState() => _YearReportPageState();
}

class _YearReportPageState extends State<YearReportPage>
    with SingleTickerProviderStateMixin {
  final PageController _pager = PageController();
  final GlobalKey _certKey = GlobalKey();
  Timer? _wheelQuiet;
  Timer? _revealTimer;
  bool _wheelArmed = true;
  double _wheelDelta = 0;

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
  final Set<int> _revealed = {0};

  bool get _reduceMotion =>
      !AppSettings.instance.enableContentTransitionMotion ||
      MediaQuery.disableAnimationsOf(context);

  @override
  void initState() {
    super.initState();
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

  void _goToChapter(int raw) {
    if (!_pager.hasClients) return;
    final target = math.min(
      math.max(raw, 0),
      _Chapter.values.length - 1,
    );
    if (target == _activeChapter) return;
    for (var i = 0; i < target; i++) {
      _revealed.add(i);
    }
    _revealTimer?.cancel();
    setState(() => _activeChapter = target);
    if (_reduceMotion) {
      _revealed.add(target);
      _pager.jumpToPage(target);
      return;
    }
    _pager.animateToPage(
      target,
      duration: MotionDuration.base,
      curve: MotionCurve.emphasized,
    );
    if (!_revealed.contains(target)) {
      _revealTimer = Timer(MotionDuration.fast, () {
        if (!mounted || _activeChapter != target) return;
        setState(() => _revealed.add(target));
      });
    }
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (_intro.isAnimating) {
      _intro.value = 1;
      _wheelArmed = false;
      _wheelDelta = 0;
      _wheelQuiet?.cancel();
      _wheelQuiet = Timer(const Duration(milliseconds: 140), () {
        _wheelArmed = true;
      });
      return;
    }
    final dy = event.scrollDelta.dy;
    if (dy == 0) return;
    _wheelQuiet?.cancel();
    _wheelQuiet = Timer(const Duration(milliseconds: 90), () {
      _wheelArmed = true;
      _wheelDelta = 0;
    });
    if (!_wheelArmed) return;
    if (_wheelDelta != 0 && dy.sign != _wheelDelta.sign) _wheelDelta = 0;
    _wheelDelta += dy;
    if (_wheelDelta.abs() < 32) return;
    final forward = _wheelDelta > 0;
    _wheelDelta = 0;
    _wheelArmed = false;
    _goToChapter(_activeChapter + (forward ? 1 : -1));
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
    if (key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.pageDown) {
      _goToChapter(_activeChapter + 1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.pageUp) {
      _goToChapter(_activeChapter - 1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.home) {
      _goToChapter(0);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.end) {
      _goToChapter(_Chapter.values.length - 1);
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
    _wheelQuiet?.cancel();
    _revealTimer?.cancel();
    _pager.dispose();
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
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerSignal: _handlePointerSignal,
          child: Stack(
            children: [
              Positioned.fill(
                child: _ReportBackground(variant: _activeChapter),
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
      ),
    );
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
                onSelected: _goToChapter,
              ),
              Expanded(child: _pagerView(report)),
            ],
          );
        }
        return Column(
          children: [
            if (constraints.maxWidth >= 640)
              _ChapterChips(
                active: _activeChapter,
                onSelected: _goToChapter,
              ),
            Expanded(child: _pagerView(report)),
          ],
        );
      },
    );
  }

  Widget _pagerView(YearReport report) {
    return PageView.builder(
      controller: _pager,
      scrollDirection: Axis.vertical,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: _Chapter.values.length,
      itemBuilder: (context, index) => _page(index, report),
    );
  }

  Widget _page(int index, YearReport report) {
    final Widget section = switch (index) {
      0 => _overviewSection(report),
      1 => _rhythmSection(report),
      2 => _podiumSection(report),
      3 => _momentSection(report),
      4 => _habitsSection(report),
      _ => _summarySection(report),
    };
    return _pageFit(
      _Reveal(show: _revealed.contains(index), child: section),
    );
  }

  Widget _pageFit(Widget child) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final horizontal = constraints.maxWidth >= 640
            ? Spacing.xl
            : Spacing.lg;
        final vertical = constraints.maxHeight >= 640 ? Spacing.xl : Spacing.md;
        final width = math.min(
          math.max(0.0, constraints.maxWidth - horizontal * 2),
          880.0,
        );
        final height = math.max(0.0, constraints.maxHeight - vertical * 2);
        return Padding(
          padding: EdgeInsets.symmetric(
            horizontal: horizontal,
            vertical: vertical,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: width, maxHeight: height),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.center,
                child: SizedBox(width: width, child: child),
              ),
            ),
          ),
        );
      },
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
                fontSize: _Yr.micro,
                letterSpacing: 6,
                fontWeight: AppType.weightSemibold,
                color: scheme.primary.withValues(alpha: 0.9),
              ),
            ),
            const SizedBox(height: Spacing.lg),
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(
                  '${report.year}',
                  style: TextStyle(
                    fontSize: _Yr.mega,
                    height: 0.92,
                    fontWeight: AppType.weightBold,
                    letterSpacing: -5,
                    color: scheme.onSurface,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 12, left: 8),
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
            const SizedBox(height: Spacing.xl),
            Text(
              report.isPartialYear && first != null
                  ? '故事从 ${first.month} 月 ${first.day} 日开始。'
                  : '这一年的声音，都在这里。',
              style: TextStyle(
                fontSize: _Yr.statement,
                height: 1.35,
                fontWeight: AppType.weightSemibold,
                letterSpacing: -0.4,
                color: scheme.onSurface,
              ),
            ),
            const SizedBox(height: Spacing.md),
            Text(
              '${report.totalPlays} 次播放，'
              '${formatDuration(report.totalSeconds)}。'
              '音乐陪你走过了 ${report.activeDays} 天。',
              style: TextStyle(
                fontSize: _Yr.body,
                height: 1.75,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: Spacing.xl * 1.5),
            _keyNumbers(report),
          ],
        );
        final cover = song == null
            ? null
            : SizedBox(
                width: wide ? 232 : null,
                child: _BigCover(
                  audio: song.audio,
                  size: wide ? 232 : 180,
                  label: '年度歌曲',
                  title: song.audio.title,
                  artist: song.audio.artist,
                ),
              );
        if (!wide) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              text,
              if (cover != null) ...[
                const SizedBox(height: Spacing.xl * 1.5),
                Center(child: cover),
              ],
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: text),
            const SizedBox(width: Spacing.xl * 1.5),
            cover ?? const SizedBox.shrink(),
          ],
        );
      },
    );
  }

  /// 序章底部的一行关键数字：三格裸数字，靠竖线分组，不套卡片。
  Widget _keyNumbers(YearReport report) {
    final style = TextStyle(
      fontSize: _Yr.number,
      height: 1,
      fontWeight: AppType.weightBold,
      letterSpacing: -1.5,
      color: Theme.of(context).colorScheme.onSurface,
    );
    return _numberRow(
      [
        _CountUp(
          value: report.totalPlays,
          show: _revealed.contains(0),
          style: style,
        ),
        Text(formatDuration(report.totalSeconds), style: style),
        _CountUp(
          value: report.activeDays,
          show: _revealed.contains(0),
          style: style,
        ),
      ],
      const ['次播放', '累计收听', '天有音乐'],
    );
  }

  /// 一行裸数字：竖线分组，窄窗口改成竖排。
  Widget _numberRow(List<Widget> values, List<String> labels) {
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final single = constraints.maxWidth < 520;
        final cells = <Widget>[];
        for (var i = 0; i < values.length; i++) {
          if (i > 0) {
            cells.add(
              single
                  ? const SizedBox(height: Spacing.lg)
                  : Container(
                      width: 1,
                      height: 44,
                      margin: const EdgeInsets.symmetric(
                        horizontal: Spacing.lg,
                      ),
                      color: scheme.outlineVariant.withValues(alpha: 0.35),
                    ),
            );
          }
          cells.add(
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                values[i],
                const SizedBox(height: 6),
                Text(
                  labels[i],
                  style: TextStyle(
                    fontSize: _Yr.meta,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          );
        }
        if (single) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: cells,
          );
        }
        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: cells,
          ),
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 第一章：岁月的节拍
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
    final peakHourPlays = report.hourlyPlays.isEmpty
        ? 0
        : report.hourlyPlays[peakHour];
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
        const _ChapterHeader(
          index: 0,
          title: '岁月的节拍',
          subtitle: '一年十二个月，一天二十四小时',
        ),
        const SizedBox(height: Spacing.xl),
        Text(
          '$span，你最常在${_hourLabel(peakHour)}听歌。',
          style: TextStyle(
            fontSize: _Yr.statement,
            height: 1.35,
            fontWeight: AppType.weightSemibold,
            letterSpacing: -0.4,
            color: scheme.onSurface,
          ),
        ),
        const SizedBox(height: Spacing.md),
        Text(
          maxMonth == 0
              ? '还没有足够的播放记录'
              : '$peakMonth 月最投入，${_hourLabel(peakHour)}攒下了 $peakHourPlays 次播放。',
          style: TextStyle(
            fontSize: _Yr.body,
            height: 1.75,
            color: scheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: Spacing.xl * 1.5),
        _chartBlock(
          title: '月度播放',
          child: _RibbonBand(
            values: months,
            show: show,
            peakIndex: peakMonth - 1,
            peakLabel: '$peakMonth 月 · $maxMonth 次',
            height: 64,
            ticks: const [(0, '1 月'), (5, '6 月'), (11, '12 月')],
          ),
        ),
        const SizedBox(height: Spacing.xl * 1.5),
        _chartBlock(
          title: '时段分布',
          child: _RibbonBand(
            values: report.hourlyPlays,
            show: show,
            peakIndex: peakHour,
            peakLabel: '$peakHourPlays 次',
            height: 64,
            ticks: const [(0, '0 点'), (6, '6 点'), (12, '12 点'), (18, '18 点')],
          ),
        ),
      ],
    );
  }

  /// 图表区：标题与说明同一行，图单独占满宽度，不套圆角卡片。
  Widget _chartBlock({
    required String title,
    String note = '',
    required Widget child,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              title,
              style: TextStyle(
                fontSize: _Yr.lead,
                fontWeight: AppType.weightSemibold,
                color: scheme.onSurface,
              ),
            ),
            const Spacer(),
            Text(
              note,
              style: TextStyle(
                fontSize: _Yr.meta,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        const SizedBox(height: Spacing.lg),
        child,
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 第二章：年度加冕
  // ---------------------------------------------------------------------------

  Widget _podiumSection(YearReport report) {
    final scheme = Theme.of(context).colorScheme;
    List<Widget> buildBlocks(bool stacked) => [
      _PodiumBlock(
        label: '年度歌曲',
        stacked: stacked,
        entries: [
          for (final track in report.topTracks)
            _PodiumEntry(
              title: track.audio.title,
              subtitle: track.audio.artist,
              plays: track.plays,
              audio: track.audio,
            ),
        ],
      ),
      _PodiumBlock(
        label: '年度歌手',
        stacked: stacked,
        entries: [
          for (final artist in report.topArtists)
            _PodiumEntry(
              title: artist.name,
              subtitle: '歌手',
              plays: artist.plays,
              audio: artist.audio,
              circle: true,
            ),
        ],
      ),
      _PodiumBlock(
        label: '年度专辑',
        stacked: stacked,
        entries: [
          for (final album in report.topAlbums)
            _PodiumEntry(
              title: album.name,
              subtitle: album.artist,
              plays: album.plays,
              audio: album.audio,
            ),
        ],
      ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _ChapterHeader(
          index: 1,
          title: '年度加冕',
          subtitle: '歌曲 · 歌手 · 专辑',
        ),
        const SizedBox(height: Spacing.xl),
        LayoutBuilder(
          builder: (context, constraints) {
            if (constraints.maxWidth >= 720) {
              final columns = buildBlocks(true);
              return IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < columns.length; i++) ...[
                      if (i > 0)
                        Container(
                          width: 1,
                          margin: const EdgeInsets.symmetric(
                            horizontal: Spacing.lg,
                          ),
                          color: scheme.outlineVariant.withValues(alpha: 0.3),
                        ),
                      Expanded(child: columns[i]),
                    ],
                  ],
                ),
              );
            }
            final rows = buildBlocks(false);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < rows.length; i++) ...[
                  if (i > 0) ...[
                    const SizedBox(height: Spacing.lg),
                    Container(
                      height: 1,
                      color: scheme.outlineVariant.withValues(alpha: 0.3),
                    ),
                    const SizedBox(height: Spacing.lg),
                  ],
                  rows[i],
                ],
              ],
            );
          },
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 第三章：高光之日
  // ---------------------------------------------------------------------------

  Widget _momentSection(YearReport report) {
    final scheme = Theme.of(context).colorScheme;
    final day = report.busiestDay;
    final loop = report.loop;
    if (day == null) {
      return _emptySection(
        index: 2,
        title: '高光之日',
        subtitle: '播放最多的一天',
        text: '这一年还没有足够的数据',
      );
    }
    final loopTrack = day.topTrackPlays >= 2 ? day.topTrack : null;
    final spotlight = loopTrack?.audio ?? day.lastAudio;
    final dateStyle = TextStyle(
      fontSize: _Yr.mega,
      height: 0.92,
      fontWeight: AppType.weightBold,
      letterSpacing: -5,
      color: scheme.onSurface,
    );
    final unitStyle = TextStyle(
      fontSize: AppType.hero,
      fontWeight: AppType.weightSemibold,
      color: scheme.onSurfaceVariant,
    );
    final lead = spotlight == null
        ? null
        : _BigCover(
            audio: spotlight,
            size: 220,
            label: loopTrack != null ? '当天循环最多' : '那天最后听的是',
          );
    final headline = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text('${day.day.month}', style: dateStyle),
            Padding(
              padding: const EdgeInsets.only(bottom: 12, left: 4, right: 8),
              child: Text('月', style: unitStyle),
            ),
            Text('${day.day.day}', style: dateStyle),
            Padding(
              padding: const EdgeInsets.only(bottom: 12, left: 4),
              child: Text('日', style: unitStyle),
            ),
          ],
        ),
        const SizedBox(height: Spacing.sm),
        Text(
          weekdayLabel(day.day.weekday),
          style: TextStyle(fontSize: _Yr.meta, color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: Spacing.xl),
        Text(
          '这一天，你播放了 ${day.plays} 次。',
          style: TextStyle(
            fontSize: _Yr.statement,
            height: 1.35,
            fontWeight: AppType.weightSemibold,
            letterSpacing: -0.4,
            color: scheme.onSurface,
          ),
        ),
      ],
    );
    final body = LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 720) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              headline,
              if (lead != null) ...[const SizedBox(height: Spacing.xl), lead],
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: headline),
            const SizedBox(width: Spacing.xl * 1.5),
            lead ?? const SizedBox.shrink(),
          ],
        );
      },
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _ChapterHeader(index: 2, title: '高光之日', subtitle: '播放最多的一天'),
        const SizedBox(height: Spacing.xl * 1.5),
        body,
        const SizedBox(height: Spacing.xl * 1.5),
        _numberRow(
          [
            Text(
              '${day.plays}',
              style: TextStyle(
                fontSize: _Yr.number,
                height: 1,
                fontWeight: AppType.weightBold,
                letterSpacing: -1.5,
                color: scheme.onSurface,
              ),
            ),
            Text(
              '${day.trackCount}',
              style: TextStyle(
                fontSize: _Yr.number,
                height: 1,
                fontWeight: AppType.weightBold,
                letterSpacing: -1.5,
                color: scheme.onSurface,
              ),
            ),
            Text(
              day.lastPlayedAt == null ? '—' : _clock(day.lastPlayedAt!),
              style: TextStyle(
                fontSize: _Yr.number,
                height: 1,
                fontWeight: AppType.weightBold,
                letterSpacing: -1.5,
                color: scheme.onSurface,
              ),
            ),
          ],
          const ['次播放', '首不同的歌', '听到这个点'],
        ),
        if (loop != null) ...[
          const SizedBox(height: Spacing.xl * 1.5),
          Container(
            padding: const EdgeInsets.only(top: Spacing.lg),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(
                  color: scheme.outlineVariant.withValues(alpha: 0.3),
                ),
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Symbols.repeat, size: 20, color: scheme.primary),
                const SizedBox(width: Spacing.md),
                Expanded(
                  child: Text(
                    _loopSentence(loop, day),
                    style: TextStyle(
                      fontSize: _Yr.body,
                      height: 1.7,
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
  // 第四章：朝夕相伴
  // ---------------------------------------------------------------------------

  Widget _habitsSection(YearReport report) {
    final scheme = Theme.of(context).colorScheme;
    final first = report.firstPlayedAt;
    final latest = report.latestNight;
    final facts = <String>[
      if (first != null)
        '第一次播放是 ${_monthDay(first)} ${_clock(first)}，'
            '听的是《${report.firstAudio?.title ?? '—'}》。',
      if (latest != null)
        '最晚的一次是 ${_monthDay(latest.playedAt)} '
            '${_clock(latest.playedAt)}，还在听《${latest.audio.title}》。',
      '平均每个有音乐的日子，你播放了 '
          '${report.averagePlaysPerActiveDay.toStringAsFixed(1)} 次。',
    ];
    final style = TextStyle(
      fontSize: _Yr.number,
      height: 1,
      fontWeight: AppType.weightBold,
      letterSpacing: -1.5,
      color: scheme.onSurface,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _ChapterHeader(index: 3, title: '朝夕相伴', subtitle: '那些只有数据记得的事'),
        const SizedBox(height: Spacing.xl),
        Text(
          report.maxStreakDays >= 3
              ? '最长的一次，你连着 ${report.maxStreakDays} 天打开了它。'
              : '${report.activeDays} 天里，音乐一直放着。',
          style: TextStyle(
            fontSize: _Yr.statement,
            height: 1.35,
            fontWeight: AppType.weightSemibold,
            letterSpacing: -0.4,
            color: scheme.onSurface,
          ),
        ),
        const SizedBox(height: Spacing.xl),
        for (var i = 0; i < facts.length; i++)
          _FactRow(index: i + 1, text: facts[i]),
        const SizedBox(height: Spacing.xl * 1.5),
        Container(
          height: 1,
          color: scheme.outlineVariant.withValues(alpha: 0.3),
        ),
        const SizedBox(height: Spacing.xl * 1.5),
        _numberRow(
          [
            Text('${report.activeDays}', style: style),
            Text('${report.maxStreakDays}', style: style),
            Text('${report.trackCount}', style: style),
            Text('${report.artistCount}', style: style),
          ],
          const ['天在听', '天连续', '首歌', '位歌手'],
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
        const SizedBox(height: Spacing.xl),
        Center(
          child: RepaintBoundary(
            key: _certKey,
            child: _Certificate(report: report),
          ),
        ),
        const SizedBox(height: Spacing.xl),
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
        const SizedBox(height: Spacing.sm),
        Text(
          '用 ${report.trackCount} 首歌、${formatDuration(report.totalSeconds)}，'
          '换来这一张。',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: _Yr.meta, color: scheme.onSurfaceVariant),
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
    final prefix = sameDay ? '就是这一天，' : '另一天 ${_monthDay(loop.day)}，';
    return '$prefix你把《${loop.track.audio.title}》循环了 '
        '${loop.track.plays} 遍。';
  }
}

// -----------------------------------------------------------------------------
// 共享小组件
// -----------------------------------------------------------------------------

class _CountUp extends StatelessWidget {
  const _CountUp({
    required this.value,
    required this.show,
    required this.style,
  });

  final int value;
  final bool show;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: show ? value.toDouble() : 0),
      duration: reduceMotion ? Duration.zero : MotionDuration.xSlow,
      curve: Curves.easeOutCubic,
      builder: (context, animated, _) {
        return Text('${animated.round()}', style: style);
      },
    );
  }
}

class _BigCover extends StatelessWidget {
  const _BigCover({
    required this.audio,
    required this.size,
    required this.label,
    this.title,
    this.artist,
  });

  final Audio audio;
  final double size;
  final String label;

  /// 覆盖封面下的曲名，专辑和歌手用得到。
  final String? title;
  final String? artist;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            boxShadow: [
              BoxShadow(
                color: scheme.shadow.withValues(alpha: 0.28),
                blurRadius: 40,
                spreadRadius: -8,
                offset: const Offset(0, 18),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: _CoverThumb(audio: audio, size: size, radius: 20),
        ),
        const SizedBox(height: Spacing.lg),
        Text(
          label,
          style: TextStyle(
            fontSize: _Yr.micro,
            letterSpacing: 4,
            fontWeight: AppType.weightSemibold,
            color: scheme.primary.withValues(alpha: 0.9),
          ),
        ),
        const SizedBox(height: Spacing.xs),
        Text(
          title ?? audio.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: _Yr.lead,
            height: 1.25,
            fontWeight: AppType.weightSemibold,
            letterSpacing: -0.2,
            color: scheme.onSurface,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          artist ?? audio.artist,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: _Yr.meta, color: scheme.onSurfaceVariant),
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
          '第 $numeral 乐章',
          style: TextStyle(
            fontSize: _Yr.micro,
            letterSpacing: 5,
            fontWeight: AppType.weightSemibold,
            color: scheme.primary.withValues(alpha: 0.85),
          ),
        ),
        const SizedBox(height: Spacing.md),
        Text(
          title,
          style: TextStyle(
            fontSize: _Yr.display,
            height: 1.05,
            fontWeight: AppType.weightBold,
            letterSpacing: -1.2,
            color: scheme.onSurface,
          ),
        ),
        const SizedBox(height: Spacing.sm),
        Text(
          subtitle,
          style: TextStyle(
            fontSize: _Yr.meta,
            letterSpacing: 0.5,
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class _Certificate extends StatelessWidget {
  const _Certificate({required this.report});

  final YearReport report;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final song = report.song;
    final artist = report.artist;
    final album = report.album;
    final day = report.busiestDay;
    final paperTop = Color.alphaBlend(
      scheme.primaryContainer.withValues(alpha: dark ? 0.5 : 0.65),
      scheme.surfaceContainerHigh,
    );
    final paperBottom = Color.alphaBlend(
      scheme.tertiaryContainer.withValues(alpha: dark ? 0.22 : 0.25),
      scheme.surfaceContainerLow,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        // 按 720 的设计宽度排版，宽度不够时等比缩小；高度交给外层的 FittedBox。
        final s = (constraints.maxWidth / 720).clamp(0.45, 1.0);
        final rows = <(String, String, String)>[
          if (song != null) ('年度歌曲', song.audio.title, '${song.plays} 次'),
          if (artist != null) ('年度歌手', artist.name, '${artist.plays} 次'),
          if (album != null)
            ('年度专辑', '${album.name} · ${album.artist}', '${album.plays} 次'),
          if (day != null)
            (
              '高光之日',
              '${day.day.month} 月 ${day.day.day} 日 · '
                  '${weekdayLabel(day.day.weekday)}',
              '${day.plays} 次',
            ),
        ];
        return Container(
          width: 720 * s,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [paperTop, paperBottom],
            ),
            border: Border.all(color: scheme.primary.withValues(alpha: 0.3)),
          ),
          padding: EdgeInsets.fromLTRB(44 * s, 36 * s, 44 * s, 30 * s),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Text(
                    'PURE MUSIC',
                    style: TextStyle(
                      fontSize: 10 * s,
                      letterSpacing: 6 * s,
                      fontWeight: AppType.weightSemibold,
                      color: scheme.primary,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    '${report.year} 年度收听报告',
                    style: TextStyle(
                      fontSize: 10 * s,
                      letterSpacing: 2 * s,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              SizedBox(height: 24 * s),
              Text(
                '${report.year}',
                style: TextStyle(
                  fontSize: 104 * s,
                  height: 0.84,
                  fontWeight: AppType.weightBold,
                  letterSpacing: -5 * s,
                  color: scheme.onSurface,
                ),
              ),
              SizedBox(height: 6 * s),
              Text(
                '${report.totalPlays} 次播放 · '
                '${formatDuration(report.totalSeconds)} 累计 · '
                '${report.activeDays} 天有音乐',
                style: TextStyle(
                  fontSize: 12 * s,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              SizedBox(height: 22 * s),
              if (song != null)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    _CoverThumb(
                      audio: song.audio,
                      size: 132 * s,
                      radius: 12 * s,
                    ),
                    SizedBox(width: 24 * s),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '这一年的主题曲',
                            style: TextStyle(
                              fontSize: 9 * s,
                              letterSpacing: 4 * s,
                              fontWeight: AppType.weightSemibold,
                              color: scheme.primary,
                            ),
                          ),
                          SizedBox(height: 6 * s),
                          Text(
                            song.audio.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 24 * s,
                              height: 1.2,
                              fontWeight: AppType.weightBold,
                              letterSpacing: -0.4 * s,
                              color: scheme.onSurface,
                            ),
                          ),
                          SizedBox(height: 4 * s),
                          Text(
                            song.audio.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12 * s,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              SizedBox(height: 24 * s),
              Container(
                height: 1,
                color: scheme.outlineVariant.withValues(alpha: 0.6),
              ),
              SizedBox(height: 12 * s),
              for (final row in rows)
                _CertLine(
                  label: row.$1,
                  value: row.$2,
                  trailing: row.$3,
                  scale: s,
                ),
              SizedBox(height: 12 * s),
              Container(
                height: 1,
                color: scheme.outlineVariant.withValues(alpha: 0.6),
              ),
              SizedBox(height: 12 * s),
              Row(
                children: [
                  Text(
                    'PURE MUSIC · ${report.year}',
                    style: TextStyle(
                      fontSize: 9 * s,
                      letterSpacing: 3 * s,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    _certMood(report),
                    style: TextStyle(
                      fontSize: 9 * s,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 证书页脚的一句总括，按数据挑一个说法。
String _certMood(YearReport report) {
  final hour = report.peakHour;
  if (hour >= 22 || hour < 4) return '撑到深夜的那些歌';
  if (hour < 10) return '从清晨开始的一天';
  if (hour < 14) return '午间的固定曲目';
  return '傍晚最常按下播放';
}

class _CertLine extends StatelessWidget {
  const _CertLine({
    required this.label,
    required this.value,
    required this.trailing,
    required this.scale,
  });

  final String label;
  final String value;
  final String trailing;
  final double scale;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final s = scale;
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 5 * s),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 86 * s,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 10 * s,
                letterSpacing: 1.5 * s,
                fontWeight: AppType.weightSemibold,
                color: scheme.primary,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14 * s,
                height: 1.4,
                fontWeight: AppType.weightMedium,
                color: scheme.onSurface,
              ),
            ),
          ),
          SizedBox(width: 12 * s),
          Text(
            trailing,
            style: TextStyle(
              fontSize: 11 * s,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _FactRow extends StatelessWidget {
  const _FactRow({required this.index, required this.text});

  final int index;
  final String text;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 30,
            child: Text(
              '$index'.padLeft(2, '0'),
              style: TextStyle(
                fontSize: _Yr.micro,
                height: 1.7,
                fontWeight: AppType.weightSemibold,
                letterSpacing: 1,
                color: scheme.primary.withValues(alpha: 0.8),
              ),
            ),
          ),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: _Yr.body,
                height: 1.7,
                color: scheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 一条榜单条目：第一名放大展示，其余压成行。
class _PodiumEntry {
  const _PodiumEntry({
    required this.title,
    required this.subtitle,
    required this.plays,
    this.audio,
    this.circle = false,
  });

  final String title;
  final String subtitle;
  final int plays;
  final Audio? audio;
  final bool circle;
}

class _PodiumBlock extends StatelessWidget {
  const _PodiumBlock({
    required this.label,
    required this.entries,
    this.stacked = false,
  });

  final String label;
  final List<_PodiumEntry> entries;

  /// 三列并排时竖着摆冠军，窄窗口仍横排堆叠。
  final bool stacked;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (entries.isEmpty) {
      return Text(
        '$label还没有数据',
        style: TextStyle(fontSize: _Yr.meta, color: scheme.onSurfaceVariant),
      );
    }
    final champion = entries.first;
    final rest = entries.skip(1).toList();

    Widget cover(double size) {
      if (champion.audio != null) {
        return _CoverThumb(
          audio: champion.audio,
          size: size,
          circle: champion.circle,
          radius: stacked ? 16 : 12,
        );
      }
      return Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(stacked ? 16 : 12),
        ),
        child: Icon(
          Symbols.music_note,
          size: size * 0.3,
          color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
        ),
      );
    }

    Widget plays(double fontSize) {
      return Row(
        mainAxisSize: stacked ? MainAxisSize.min : MainAxisSize.max,
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Text(
            '${champion.plays}',
            style: TextStyle(
              fontSize: fontSize,
              height: 1,
              fontWeight: AppType.weightBold,
              letterSpacing: -1,
              color: scheme.primary,
            ),
          ),
          const SizedBox(width: 4),
          Text(
            '次播放',
            style: TextStyle(
              fontSize: _Yr.meta,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      );
    }

    if (stacked) {
      const coverSize = 108.0;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: _Yr.lead,
              fontWeight: AppType.weightSemibold,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: Spacing.md),
          Center(child: cover(coverSize)),
          const SizedBox(height: Spacing.md),
          Text(
            champion.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 23,
              height: 1.2,
              fontWeight: AppType.weightBold,
              letterSpacing: -0.4,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            champion.subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: _Yr.meta, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: Spacing.sm),
          Center(child: plays(28)),
          for (var i = 0; i < rest.length; i++) ...[
            const SizedBox(height: Spacing.sm),
            _RunnerRow(rank: i + 2, entry: rest[i]),
          ],
        ],
      );
    }

    const coverSize = 96.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: _Yr.lead,
            fontWeight: AppType.weightSemibold,
            color: scheme.onSurface,
          ),
        ),
        const SizedBox(height: Spacing.sm),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            cover(coverSize),
            const SizedBox(width: Spacing.lg),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    champion.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 24,
                      height: 1.2,
                      fontWeight: AppType.weightBold,
                      letterSpacing: -0.5,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    champion.subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: _Yr.meta,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  plays(28),
                ],
              ),
            ),
          ],
        ),
        for (var i = 0; i < rest.length; i++) ...[
          const SizedBox(height: Spacing.sm),
          _RunnerRow(rank: i + 2, entry: rest[i]),
        ],
      ],
    );
  }
}

class _RunnerRow extends StatelessWidget {
  const _RunnerRow({required this.rank, required this.entry});

  final int rank;
  final _PodiumEntry entry;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        SizedBox(
          width: 44,
          height: 40,
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '$rank',
              style: TextStyle(
                fontSize: 34,
                height: 1,
                letterSpacing: -1.5,
                fontWeight: AppType.weightBold,
                color: scheme.onSurface.withValues(alpha: 0.16),
              ),
            ),
          ),
        ),
        if (entry.audio != null)
          _CoverThumb(
            audio: entry.audio,
            size: 40,
            circle: entry.circle,
            radius: 8,
          )
        else
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              Symbols.music_note,
              size: 16,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
            ),
          ),
        const SizedBox(width: Spacing.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                entry.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: _Yr.body,
                  fontWeight: AppType.weightMedium,
                  color: scheme.onSurface,
                ),
              ),
              Text(
                entry.subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: _Yr.micro,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: Spacing.md),
        Text(
          '${entry.plays}',
          style: TextStyle(
            fontSize: _Yr.body,
            fontWeight: AppType.weightSemibold,
            color: scheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

/// 一条连续色带：段宽均分，段高和深浅一起表示强度。
/// 比柱状图少一层坐标轴感，精确读数只留在峰值上。
class _RibbonBand extends StatelessWidget {
  const _RibbonBand({
    required this.values,
    required this.show,
    required this.peakIndex,
    required this.peakLabel,
    required this.height,
    this.ticks = const [],
  });

  final List<int> values;
  final bool show;
  final int peakIndex;
  final String peakLabel;
  final double height;

  /// 底部刻度：(段序号, 文案)。
  final List<(int, String)> ticks;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final maxValue = values.fold<int>(
      0,
      (max, value) => value > max ? value : max,
    );
    if (maxValue <= 0) {
      return Text(
        '还没有数据',
        style: TextStyle(fontSize: _Yr.meta, color: scheme.onSurfaceVariant),
      );
    }
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: show ? 1 : 0),
      duration: reduceMotion ? Duration.zero : MotionDuration.xSlow,
      curve: Curves.easeOutCubic,
      builder: (context, t, _) {
        return LayoutBuilder(
          builder: (context, metrics) {
            final width = metrics.maxWidth;
            final slot = width / values.length;
            const labelWidth = 148.0;
            final labelLeft = ((peakIndex + 0.5) * slot - labelWidth / 2).clamp(
              0.0,
              width - labelWidth,
            );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  height: 18,
                  child: Stack(
                    children: [
                      Positioned(
                        left: labelLeft,
                        width: labelWidth,
                        top: 0,
                        child: Text(
                          peakLabel,
                          textAlign: TextAlign.center,
                          maxLines: 1,
                          overflow: TextOverflow.clip,
                          style: TextStyle(
                            fontSize: 10,
                            height: 1.2,
                            fontWeight: AppType.weightSemibold,
                            letterSpacing: 0.6,
                            color: scheme.tertiary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 6),
                SizedBox(
                  height: height,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      for (var i = 0; i < values.length; i++)
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 1),
                            child: Align(
                              alignment: Alignment.bottomCenter,
                              child: FractionallySizedBox(
                                widthFactor: 1,
                                heightFactor:
                                    (0.05 + 0.95 * values[i] / maxValue) * t,
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: scheme.primary.withValues(
                                      alpha: values[i] == 0
                                          ? 0.05
                                          : i == peakIndex
                                          ? 0.95
                                          : 0.26 + 0.5 * values[i] / maxValue,
                                    ),
                                    borderRadius: const BorderRadius.vertical(
                                      top: Radius.circular(2),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (ticks.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  SizedBox(
                    height: 14,
                    child: Stack(
                      children: [
                        for (final (index, text) in ticks)
                          Positioned(
                            left: ((index + 0.5) * slot - 30).clamp(
                              0.0,
                              width - 60,
                            ),
                            width: 60,
                            top: 0,
                            child: Text(
                              text,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 10,
                                height: 1.2,
                                fontWeight: AppType.weightMedium,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ],
            );
          },
        );
      },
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

/// 年度报告背景：用当前主题的配色铺一层静态光斑，换章时按构图淡入切换。
/// 不挂着色器、不挂 Ticker，翻页时零重绘；颜色跟随应用主题的明暗与主色。
class _ReportBackground extends StatelessWidget {
  const _ReportBackground({this.variant = 0});

  /// 章节序号，决定光斑构图，让每章背景不一样。
  final int variant;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final veil = dark ? const [0.6, 0.82, 0.96] : const [0.78, 0.9, 0.97];
    return Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(color: scheme.surface),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 700),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInOutCubic,
          layoutBuilder: (currentChild, previousChildren) => Stack(
            fit: StackFit.expand,
            children: [...previousChildren, ?currentChild],
          ),
          child: RepaintBoundary(
            key: ValueKey('$variant#$dark'),
            child: _ThemeWash(
              colors: [
                scheme.primary,
                scheme.tertiary,
                scheme.primaryContainer,
                scheme.secondary,
              ],
              dark: dark,
              variant: variant,
            ),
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
  }
}

/// 四层径向渐变叠出来的静态光斑，颜色全来自主题配色。
class _ThemeWash extends StatelessWidget {
  const _ThemeWash({
    required this.colors,
    required this.dark,
    required this.variant,
  });

  final List<Color> colors;
  final bool dark;
  final int variant;

  /// 四套构图轮换：换章时光斑位置跟着变，六章不会是同一个背景。
  static const _layouts = <List<(Alignment, double)>>[
    [
      (Alignment(-0.9, -1.0), 1.2),
      (Alignment(1.0, -0.25), 0.95),
      (Alignment(-0.55, 0.95), 1.05),
      (Alignment(1.05, 1.0), 0.8),
    ],
    [
      (Alignment(0.95, -1.0), 1.15),
      (Alignment(-1.0, -0.1), 1.0),
      (Alignment(0.6, 0.9), 1.1),
      (Alignment(-0.8, 1.0), 0.85),
    ],
    [
      (Alignment(-0.2, -1.1), 1.25),
      (Alignment(1.05, 0.35), 1.0),
      (Alignment(-1.05, 0.5), 0.95),
      (Alignment(0.35, 1.05), 0.9),
    ],
    [
      (Alignment(-1.0, -0.55), 1.05),
      (Alignment(0.85, -0.95), 1.1),
      (Alignment(0.15, 0.85), 1.15),
      (Alignment(1.0, 0.75), 0.85),
    ],
  ];

  @override
  Widget build(BuildContext context) {
    final layout = _layouts[variant.abs() % _layouts.length];
    final base = dark ? 0.52 : 0.3;
    return Stack(
      fit: StackFit.expand,
      children: [
        for (var i = 0; i < layout.length; i++)
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: layout[i].$1,
                  radius: layout[i].$2,
                  colors: [
                    colors[i % colors.length].withValues(
                      alpha: base * (1 - i * 0.16),
                    ),
                    colors[i % colors.length].withValues(
                      alpha: base * 0.34 * (1 - i * 0.16),
                    ),
                    colors[i % colors.length].withValues(alpha: 0),
                  ],
                  stops: const [0, 0.45, 1],
                ),
              ),
            ),
          ),
      ],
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
