import 'dart:async';
import 'dart:collection';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:pure_music/core/app_fonts.dart';
import 'package:pure_music/core/enums.dart';
import 'package:pure_music/core/lyric_render_config.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/theme.dart';
import 'package:pure_music/core/route_visibility.dart';
import 'package:pure_music/core/window_render_gate.dart';
import 'package:pure_music/lyric/lyric_manual_offset.dart';
import 'package:pure_music/lyric/lrc.dart';
import 'package:pure_music/lyric/lyric.dart';
import 'package:pure_music/lyric/ttml.dart';
import 'package:pure_music/native/bass/bass_player.dart' show PlayerState;
import 'package:pure_music/page/now_playing_page/component/collapsible_lyric_controls.dart';
import 'package:pure_music/page/now_playing_page/component/lyric_stagger_motion.dart';
import 'package:pure_music/page/now_playing_page/component/lyric_view_controls.dart';
import 'package:pure_music/page/now_playing_page/component/lyric_view_tile.dart';
import 'package:pure_music/page/now_playing_page/component/lyrics_line_widget.dart';
import 'package:pure_music/page/now_playing_page/component/lyric_painter_params.dart';
import 'package:pure_music/page/now_playing_page/component/lyrics_line_painter.dart';
import 'package:pure_music/page/now_playing_page/component/lyric_viewport_strategy.dart';
import 'package:pure_music/page/now_playing_page/component/value_transition.dart';
import 'package:pure_music/play_service/lyric_service.dart'
    show
        lyricHighlightCatchUpDurationMs,
        lyricHighlightDeadlineMsForLine,
        lyricHighlightFinishLeadMs,
        lyricWordPreSwitchMs;
import 'package:pure_music/play_service/play_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:provider/provider.dart';
import 'package:pure_music/core/perf_probe.dart';

const _opacityBase = 0.88;
const _opacityMinClamp = 0.30;
const _opacityMaxClamp = 0.90;
const _staggerMaxMs = 600;
const _shaderFadeInWithBlur = 0.05;
const _shaderFadeInWithoutBlur = 0.05;
const _shaderFadeOutWithBlur = 0.80;
const _shaderFadeOutWithoutBlur = 0.95;
const _lyricOffsetCacheCapacity = 6;

// 行距→透明度/错峰延迟只与行距有关，预生成查表，行切换时不再逐行 pow。
const _distanceTableSize = 64;

final List<double> _distanceOpacityTable = List<double>.generate(
  _distanceTableSize,
  (d) => d == 0
      ? 1.0
      : pow(_opacityBase, d).toDouble().clamp(
          _opacityMinClamp,
          _opacityMaxClamp,
        ).toDouble(),
);

final List<Duration> _smoothStaggerDelayTable = List<Duration>.generate(
  _distanceTableSize,
  (d) => Duration(
    milliseconds: (30 * (d + 1) * (5 + d) ~/ 5).clamp(0, _staggerMaxMs),
  ),
);

int _distanceIndex(int dist) =>
    dist < _distanceTableSize ? dist : _distanceTableSize - 1;

double _distanceOpacity(int dist) => _distanceOpacityTable[_distanceIndex(dist)];

Duration _smoothStaggerDelay(int dist) =>
    _smoothStaggerDelayTable[_distanceIndex(dist)];

/// 逐字高亮 60fps 足够：窗口不再每个 vsync 都出帧，高刷屏省一半以上合成。
@visibleForTesting
const lyricLineFrameInterval = Duration(milliseconds: 16);

/// 歌词位置跟随 vsync：位置每帧都前进，144Hz 屏上步长约 6.9ms，
/// 不会出现 16ms 定时器那种可见台阶。
/// 紧急回退：设置 PURE_MUSIC_EXPERIMENT_LYRIC_VSYNC=0 走 16ms Timer 旧路径。
final bool _lyricVsyncExperiment =
    Platform.environment['PURE_MUSIC_EXPERIMENT_LYRIC_VSYNC'] != '0';
final Duration _lyricVsyncInterval = Duration(
  milliseconds:
      int.tryParse(
        Platform.environment['PURE_MUSIC_EXPERIMENT_LYRIC_VSYNC_MS'] ?? '',
      ) ??
      6,
);

bool alwaysShowLyricViewControls = false;

bool shouldForceLyricScrollForPositionSync(
  PlayerState state, {
  bool needsInitialScroll = false,
}) {
  // 播放中的位置校准不能强行跟唱，否则用户翻歌词会被立刻拽回当前句。
  return needsInitialScroll;
}

@visibleForTesting
bool shouldRunLyricPositionResyncTimer({
  required bool windowFramesEnabled,
  required bool disposed,
}) {
  return windowFramesEnabled && !disposed;
}

bool shouldIgnoreLyricFollowWhileUserScrolling({
  required bool isUserDragging,
}) => isUserDragging;

bool shouldForceLyricScrollForViewportChange({
  bool needsInitialScroll = false,
}) => needsInitialScroll;

@visibleForTesting
bool shouldEnqueuePlayingLyricResync({
  required bool forceScroll,
  required bool needsInitialScroll,
  required bool isPlaying,
}) {
  return !forceScroll && !needsInitialScroll && isPlaying;
}

double lyricStaggerJumpDeltaY({required double from, required double to}) {
  final delta = to - from;
  return delta.abs() - 0.2 > 1e-6 ? delta : 0;
}

double lyricLineLayoutWidth(double viewportWidth) {
  final width = viewportWidth - transitionTileMargin * 2;
  return width < 1.0 ? 1.0 : width;
}

/// 滚动停在半像素上时，所有行会一起抖。
double lyricSnapScrollOffset(double offset, double devicePixelRatio) {
  final scale = devicePixelRatio <= 0 ? 1.0 : devicePixelRatio;
  return (offset * scale).round() / scale;
}

/// 往下一句时不允许把列表往上拽（画面上就是所有行先向下推）。
double lyricClampScrollForLineAdvance({
  required double from,
  required double to,
  required int fromIndex,
  required int toIndex,
}) {
  if (toIndex > fromIndex && to < from) return from;
  if (toIndex < fromIndex && to > from) return from;
  return to;
}

/// 与 ListView padding 同一套，避免跟唱少算一段把整列拽下去。
double lyricListTopPadding({
  required double viewportHeight,
  required bool centerVertically,
  required bool enableEdgeSpacer,
  required double alignment,
}) {
  final spacer = centerVertically ? viewportHeight / 2.0 : 0.0;
  final extraTop = enableEdgeSpacer ? viewportHeight : 0.0;
  final alignTop = (!centerVertically && !enableEdgeSpacer)
      ? viewportHeight * alignment.clamp(0.0, 1.0)
      : 0.0;
  return spacer + extraTop + alignTop;
}

double lyricListBottomPadding({
  required double viewportHeight,
  required bool centerVertically,
  required bool enableEdgeSpacer,
  required double alignment,
}) {
  final spacer = centerVertically ? viewportHeight / 2.0 : 0.0;
  final extraBottom = enableEdgeSpacer ? viewportHeight : 0.0;
  final alignBottom = (!centerVertically && !enableEdgeSpacer)
      ? viewportHeight * (1.0 - alignment.clamp(0.0, 1.0))
      : 0.0;
  return spacer + extraBottom + alignBottom;
}

/// 与 getOffsetToReveal(alignment) 一致：用行上 alignment 那一点，不用行中心。
double lyricScrollOffsetToAlignLine({
  required double topPadding,
  required double lineTop,
  required double lineHeight,
  required double viewportHeight,
  required double alignment,
}) {
  final a = alignment.clamp(0.0, 1.0);
  return topPadding + lineTop + lineHeight * a - viewportHeight * a;
}

/// 往下一句时，滚动位置不能比出发时更小，否则整列会先被拽下去。
double lyricScrollOffsetWithoutRetreat({
  required double from,
  required double candidate,
  required bool advancing,
}) {
  if (advancing && candidate < from) return from;
  if (!advancing && candidate > from) return from;
  return candidate;
}

const lyricScrollSettlePx = 2.0;

bool shouldSnapLyricScroll({
  required double distancePx,
  required bool forceJump,
  required bool animatingToSameTarget,
  bool isAnimating = false,
}) {
  if (distancePx < lyricScrollSettlePx) {
    if (isAnimating && !animatingToSameTarget) return false;
    return true;
  }
  if (forceJump && !animatingToSameTarget) return true;
  return false;
}

bool shouldFollowLyricLineScroll({
  required bool forceScroll,
  required bool needsInitialScroll,
  required bool mainLineChanged,
}) {
  return forceScroll || needsInitialScroll || mainLineChanged;
}

@visibleForTesting
bool shouldForceLyricScrollAfterOffsetsComputed({
  required bool needsInitialScroll,
  required bool isUserDragging,
}) {
  return needsInitialScroll && !isUserDragging;
}

@visibleForTesting
bool shouldFinishInitialLyricScroll({
  required bool hasContentDimensions,
  required double viewportDimension,
  required double targetHeight,
  required double requestedOffset,
  required double appliedOffset,
}) {
  return hasContentDimensions &&
      viewportDimension.isFinite &&
      viewportDimension > 1 &&
      targetHeight.isFinite &&
      targetHeight > 0 &&
      requestedOffset.isFinite &&
      appliedOffset.isFinite &&
      (requestedOffset - appliedOffset).abs() < lyricScrollSettlePx;
}

bool shouldRestartLyricScroll({
  required bool animatingToSameTarget,
  required bool forceJump,
  bool isAnimating = false,
  double distancePx = 0,
}) {
  if (animatingToSameTarget) return false;
  if (isAnimating && distancePx < lyricScrollSettlePx) return false;
  return true;
}

bool shouldApplyPlaybackLyricResync({
  required int currentIndex,
  required int resyncIndex,
  required bool isPlaying,
  bool usesAuthoredTiming = false,
}) {
  if (usesAuthoredTiming) return true;
  if (resyncIndex == currentIndex) return true;
  if (!isPlaying) return true;
  if (resyncIndex < currentIndex) return false;
  return resyncIndex == currentIndex + 1;
}

bool shouldScheduleQueuedLyricLineUpdate({
  required bool awaitingAppliedUpdateFrame,
  required bool alreadyScheduledForGeneration,
}) {
  if (awaitingAppliedUpdateFrame || alreadyScheduledForGeneration) {
    return false;
  }
  return true;
}

@visibleForTesting
List<LyricLineUpdate> lyricLineUpdateQueueAfterEnqueue({
  required Iterable<LyricLineUpdate> queued,
  required LyricLineUpdate update,
  required int currentIndex,
  required bool isPlaying,
  int? currentPositionMs,
  int? currentGeneration,
}) {
  final next = List<LyricLineUpdate>.of(queued);
  if (update.usesAuthoredTiming) {
    final last = next.isEmpty ? null : next.last;
    final queuedGeneration = last?.generation;
    final generation = currentGeneration == null
        ? queuedGeneration
        : queuedGeneration == null
        ? currentGeneration
        : max(currentGeneration, queuedGeneration);
    if (generation != null && update.generation != null) {
      if (update.generation! < generation) return next;
      if (update.generation! > generation) return [update];
    }
    final position =
        last != null && (generation == null || last.generation == generation)
        ? last.positionMs
        : currentPositionMs;
    if (isPlaying &&
        position != null &&
        update.positionMs != null &&
        update.positionMs! < position) {
      return next;
    }
    return [update];
  }
  if (isPlaying && update.primaryIndex < currentIndex) return next;
  if (next.isEmpty) {
    next.add(update);
    return next;
  }

  final last = next.last;
  if (update.primaryIndex < last.primaryIndex) return next;
  if (update.primaryIndex == last.primaryIndex) {
    final lastPosition = last.positionMs;
    final updatePosition = update.positionMs;
    if (lastPosition != null &&
        updatePosition != null &&
        updatePosition < lastPosition) {
      return next;
    }
    next[next.length - 1] = update;
    return next;
  }

  next.add(update);
  return next;
}

bool shouldDiscardQueuedLyricUpdatesForResync({
  required bool forceScroll,
  required int currentIndex,
  required int resyncIndex,
}) {
  if (!forceScroll) return false;
  return (resyncIndex - currentIndex).abs() > 1;
}

@visibleForTesting
int lyricDisplayPrimaryIndex({
  required int fallbackPrimaryIndex,
  required int lineCount,
  required Set<int> groupedLines,
}) {
  if (lineCount <= 0) return 0;
  if (groupedLines.isNotEmpty) {
    return groupedLines.reduce(min);
  }
  return fallbackPrimaryIndex.clamp(0, lineCount - 1).toInt();
}

/// 滚动锚点仍冻在组首句；组内已显示的句子用主行距离，才能切到主行缩放和重要性。
@visibleForTesting
int lyricLineVisualDistance({
  required int index,
  required int mainLine,
  required Set<int> parallelGroupLines,
}) {
  if (parallelGroupLines.contains(index)) return 0;
  return (index - mainLine).abs();
}

/// 并行已经很多、或组高度超出预算时，先收已有 bg，把位置让给主行。
@visibleForTesting
Set<int> lyricBackgroundLinesToEvict({
  required Set<int> groupLines,
  required Set<int> mainActiveLines,
  required Set<int> backgroundLines,
  required double Function(int index) lineHeight,
  double? heightBudget,
  int crowdedCount = 3,
}) {
  if (groupLines.length < 2) return const <int>{};
  final withBg = groupLines.where(backgroundLines.contains).toList()..sort();
  if (withBg.isEmpty) return const <int>{};
  final crowded = groupLines.length >= crowdedCount;
  final overBudget =
      heightBudget != null &&
      groupLines.fold<double>(
            0.0,
            (total, index) => total + lineHeight(index),
          ) >
          heightBudget;
  if (!crowded && !overBudget) return const <int>{};
  final keep = mainActiveLines.isEmpty
      ? groupLines.reduce(max)
      : mainActiveLines.reduce(max);
  return {
    for (final index in withBg)
      if (index != keep) index,
  };
}

class _LyricOffsetCacheKey {
  const _LyricOffsetCacheKey({
    required this.lyric,
    required this.widthPx,
    required this.config,
    required this.fontFamily,
  });

  final Lyric lyric;
  final int widthPx;
  final LyricRenderConfig config;
  final String? fontFamily;

  @override
  bool operator ==(Object other) {
    return other is _LyricOffsetCacheKey &&
        identical(other.lyric, lyric) &&
        other.widthPx == widthPx &&
        other.config == config &&
        other.fontFamily == fontFamily;
  }

  @override
  int get hashCode =>
      Object.hash(identityHashCode(lyric), widthPx, config, fontFamily);
}

class _LyricOffsetCacheEntry {
  _LyricOffsetCacheEntry({
    required this.offsets,
    required this.heights,
    required this.backgroundVocalHeights,
    required this.maxWidth,
    required this.viewportHeight,
  });

  final List<double> offsets;
  final List<double> heights;
  final List<double> backgroundVocalHeights;
  final double maxWidth;
  double viewportHeight;
}

class _LyricScrollRequest {
  const _LyricScrollRequest({
    required this.lineIndex,
    required this.useStagger,
    required this.duration,
    required this.updateGeneration,
  });

  final int lineIndex;
  final bool useStagger;
  final Duration? duration;
  final int updateGeneration;
}

enum LyricScrollState { idle, userDragging, programScrolling }

class VerticalLyricView extends StatefulWidget {
  const VerticalLyricView({
    super.key,
    this.showControls = true,
    this.enableSeekOnTap = true,
    this.centerVertically = true,
    this.currentLineAlignment = 0.35,
    this.enableEdgeSpacer = false,
  });

  final bool showControls;
  final bool enableSeekOnTap;
  final bool centerVertically;
  final double currentLineAlignment;
  final bool enableEdgeSpacer;

  @override
  State<VerticalLyricView> createState() => _VerticalLyricViewState();
}

class _VerticalLyricViewState extends State<VerticalLyricView>
    with AutomaticKeepAliveClientMixin {
  bool isHovering = false;
  final lyricViewController = LyricViewController.instance;

  /// 仅当正在播放且有歌词时保持存活，避免无歌词时占用内存
  @override
  bool get wantKeepAlive {
    final playing = PlayService.instance.playbackService.nowPlaying != null;
    final hasLyric = PlayService.instance.lyricService.hasLyric;
    return playing && hasLyric;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    PerfProbe.countBuild('VerticalLyricView');
    const loadingWidget = Center(
      child: SizedBox(
        width: 24,
        height: 24,
        child: CircularProgressIndicator(),
      ),
    );

    return MouseRegion(
      onEnter: (_) {
        setState(() {
          isHovering = true;
        });
      },
      onExit: (_) {
        setState(() {
          isHovering = false;
        });
      },
      child: Material(
        type: MaterialType.transparency,
        child: ScrollConfiguration(
          behavior: const ScrollBehavior().copyWith(scrollbars: false),
          child: ChangeNotifierProvider.value(
            value: lyricViewController,
            child: ListenableBuilder(
              listenable: Listenable.merge([
                PlayService.instance.lyricService,
                lyricViewController,
              ]),
              builder: (context, _) => FutureBuilder(
                key: ValueKey(
                  PlayService.instance.lyricService.currLyricFuture,
                ),
                future: PlayService.instance.lyricService.currLyricFuture,
                builder: (context, snapshot) {
                  final lyricNullable = snapshot.data;
                  final scheme = Theme.of(context).colorScheme;
                  final noLyricWidget = Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text('无歌词', style: TextStyle(fontSize: 22)),
                        const SizedBox(height: 8),
                        Text(
                          '试试右下角菜单切换网络来源',
                          style: TextStyle(
                            fontSize: 13,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  );

                  return Stack(
                    children: [
                      switch (snapshot.connectionState) {
                        ConnectionState.none => loadingWidget,
                        ConnectionState.waiting => loadingWidget,
                        ConnectionState.active => loadingWidget,
                        ConnectionState.done =>
                          lyricNullable == null
                              ? noLyricWidget
                              : _VerticalLyricScrollView(
                                  lyric: lyricNullable,
                                  enableSeekOnTap: widget.enableSeekOnTap,
                                  centerVertically: widget.centerVertically,
                                  currentLineAlignment:
                                      widget.currentLineAlignment,
                                  enableEdgeSpacer: widget.enableEdgeSpacer,
                                ),
                      },
                      // 调整歌词偏移时不跟鼠标离开一起收起，否则栏会消失、退不出来。
                      if (widget.showControls &&
                          (isHovering ||
                              alwaysShowLyricViewControls ||
                              lyricViewController.offsetAdjusting))
                        const Align(
                          key: ValueKey('lyric_controls'),
                          alignment: Alignment.bottomRight,
                          child: CollapsibleLyricControls(),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _VerticalLyricScrollView extends StatefulWidget {
  const _VerticalLyricScrollView({
    required this.lyric,
    required this.enableSeekOnTap,
    required this.centerVertically,
    required this.currentLineAlignment,
    required this.enableEdgeSpacer,
  });

  final Lyric lyric;
  final bool enableSeekOnTap;
  final bool centerVertically;
  final double currentLineAlignment;
  final bool enableEdgeSpacer;

  @override
  State<_VerticalLyricScrollView> createState() =>
      _VerticalLyricScrollViewState();
}

class _VerticalLyricScrollViewState extends State<_VerticalLyricScrollView>
    with TickerProviderStateMixin, RouteAware {
  static final LinkedHashMap<_LyricOffsetCacheKey, _LyricOffsetCacheEntry>
  _offsetCache = LinkedHashMap();

  final playbackService = PlayService.instance.playbackService;
  final lyricService = PlayService.instance.lyricService;
  final _userScrollTracker = LyricUserScrollTracker();
  late final ValueNotifier<double> _sharedLyricPositionMs;
  Timer? _sharedLyricPositionTimer;
  Ticker? _sharedLyricPositionTicker;
  Timer? _sharedLyricWakeTimer;
  Duration? _sharedLyricLastPaint;
  final Stopwatch _sharedLyricClock = Stopwatch();
  Duration _sharedLyricLastTick = Duration.zero;
  // 逐字高亮 60fps 足够，高刷屏上不必每帧都去取播放位置
  bool _resumeSharedLyricFromFrozen = false;
  late StreamSubscription<LyricLineUpdate> lyricLineStreamSubscription;
  Timer? _positionResyncTimer;
  Timer? _positionResyncStopTimer;
  Timer? _playbackResyncTimer;
  late final ScrollController scrollController;
  LyricViewController? _lyricViewController;
  PageRoute<dynamic>? _route;
  late final VoidCallback _contentResyncListener;
  late final VoidCallback _positionResyncListener;
  bool _disposed = false;
  Timer? _ensureVisibleTimer;
  Timer? _userScrollHoldTimer;
  Timer? _sizeChangeTimer;
  /// 窗口宽高变化后等布局稳定再回锚当前句；拖动改窗口时逐帧回锚会抖。
  bool _viewportAnchorPending = false;
  Timer? _idleCleanupTimer;
  bool _didIdleCleanup = false;
  LyricScrollState _scrollState = LyricScrollState.idle;
  int _mainLine = 0;
  int _jumpTriggerId = 0;
  double _jumpDeltaY = 0.0;
  int _staggerVisibleStartIndex = 0;
  int _staggerFromIndex = -1;
  bool _pendingStaggerScroll = false;
  bool _postDragSkipPending = false;

  int _programmaticScrollDepth = 0;

  // 同一帧只应用一条普通行更新，保留连续换行的视觉状态。
  final Queue<LyricLineUpdate> _pendingLyricLineUpdates = Queue();
  int _lyricLineUpdateGeneration = 0;
  int? _scheduledLyricLineUpdateGeneration;
  int _lyricLineUpdateFrameToken = 0;
  int? _awaitingLyricLineUpdateFrameToken;

  /// TTML 当前并行组；[_mainLine] 仍只负责主行布局。
  final Set<int> _parallelGroupLines = {};
  final Set<int> _mainActiveLyricLines = {};
  final Set<int> _backgroundActiveLyricLines = {};
  final Set<int> _activeLyricLines = {};
  int? _tailHighlightCatchUpLine;
  final Set<int> _departingBackgroundVocalLines = {};
  final Map<int, ValueNotifier<double>> _backgroundExitValues = {};
  final Map<int, int> _backgroundExitStartedMs = {};
  final Stopwatch _backgroundExitClock = Stopwatch();
  late final AnimationController _backgroundVocalExitController;
  int _pendingScrollRetries = 0;
  static const int _maxPendingScrollRetries = 90;
  LyricViewportRange _viewportRange = const LyricViewportRange(
    start: 0,
    end: 0,
  );

  /// 标记是否需要执行首次进入页面时的定位滚动。
  /// forceEmitCurrentLine 与 _scrollToCurrent 不在同一时机就绪，
  /// 需要在收到歌词行更新后补一次滚动。
  bool _needsInitialScroll = true;
  double _displayPositionMs = 0.0;
  int? _lastTtmlGeneration;
  int _lastPositionResyncMs = 0;
  int _positionResyncExtensionCount = 0;
  static const int _maxPositionResyncExtensions = 5;

  final Map<int, GlobalKey> _lineKeys = {};
  static const int _lineKeyRetainRadius = 80;

  Lyric? _highlightDeadlineLyric;
  final Map<int, double?> _highlightDeadlineCache = {};

  Lyric? _effectTimingLyric;
  final Map<int, _LineEffectTiming> _effectTimingCache = {};

  GlobalKey _keyForLine(int index) {
    // 切句时不能把已建行的 key 拿掉，否则上面的行会拆掉重建，整列先往下跳。
    return _lineKeys[index] ??= GlobalKey();
  }

  void _pruneLineKeys() {
    _lineKeys.removeWhere(
      (index, _) =>
          (index - _mainLine).abs() > _lineKeyRetainRadius &&
          !_parallelGroupLines.contains(index) &&
          !_activeLyricLines.contains(index),
    );
  }

  /// ValueTransition 驱动的平滑滚动
  late ValueTransition<double> _scrollTransition;
  Ticker? _scrollTicker;
  bool _scrollTickerActive = false;
  Duration _lastTickElapsed = Duration.zero;

  List<double>? _cachedOffsets;
  List<double>? _cachedHeights;
  List<double>? _cachedBackgroundVocalHeights;
  double _cachedMaxWidth = 0.0;
  /// 当前 [_cachedOffsets] 是按多宽量出来的；窗口变宽后要和 [_cachedMaxWidth] 对上才敢回锚。
  double _offsetsComputedWidth = 0.0;
  double _cachedViewportHeight = 0.0;
  String? _cachedLyricFontFamily;
  LyricRenderConfig? _cachedRenderConfig;

  @override
  void initState() {
    super.initState();
    _displayPositionMs = lyricTimelineMsDouble(playbackService.position);
    _sharedLyricPositionMs = ValueNotifier(_displayPositionMs);
    final initialOffset = _restoreCachedInitialPosition();
    scrollController = ScrollController(initialScrollOffset: initialOffset);
    _scrollTransition = ValueTransition<double>(
      begin: 0,
      interpolator: lyricSmoothTransitionInterpolator,
      duration: const Duration(milliseconds: 300),
    );
    _backgroundVocalExitController = AnimationController(
      vsync: this,
      duration: lyricBackgroundVocalExitDuration,
    )..addListener(_updateBackgroundExitValues);
    lyricLineStreamSubscription = lyricService.lyricLineStream.listen(
      _updateNextLyricLine,
    );
    WindowRenderGate.instance.framesEnabled.addListener(_onWindowFramesEnabled);
    WindowRenderGate.instance.backgroundIdle.addListener(
      _onWindowFramesEnabled,
    );
    _contentResyncListener = _queueContentResync;
    _positionResyncListener = _queuePositionResync;
    playbackService.nowPlayingNotifier.addListener(_contentResyncListener);
    playbackService.positionSyncNotifier.addListener(_positionResyncListener);
    playbackService.playerStateNotifier.addListener(_syncSharedLyricTicker);
    lyricService.addListener(_contentResyncListener);
    LyricManualOffset.instance.addListener(_onManualOffset);
    _syncSharedLyricTicker();
    _startPositionResyncWindow();
    _initLyricView();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      lyricService.forceEmitCurrentLine();
      _syncToPlaybackPosition(duration: Duration.zero);
    });

    // 启动空闲检测（一次性定时器，活动时重置）
    _scheduleIdleCleanup();
  }

  bool get _needsSharedLyricPosition =>
      widget.lyric.isWordByWord && widget.lyric.lines.isNotEmpty;

  /// 定时器不吃 TickerMode：最小化/托盘靠 framesEnabled，整窗被盖住靠
  /// backgroundIdle，两条都要认。
  bool get _windowTickersEnabled {
    final gate = WindowRenderGate.instance;
    return gate.framesEnabled.value && !gate.backgroundIdle.value;
  }

  void _syncSharedLyricTicker() {
    final shouldRun =
        !_disposed &&
        _windowTickersEnabled &&
        _needsSharedLyricPosition &&
        playbackService.playerState == PlayerState.playing;
    if (!shouldRun) {
      if (_sharedLyricPositionTimer != null ||
          _sharedLyricPositionTicker?.isActive == true) {
        _resumeSharedLyricFromFrozen = true;
      }
      _stopSharedLyricTimer();
      _sharedLyricLastTick = Duration.zero;
      _sharedLyricLastPaint = null;
      return;
    }
    if (_lyricVsyncExperiment) {
      _sharedLyricWakeTimer?.cancel();
      _sharedLyricWakeTimer = null;
      final ticker = _sharedLyricPositionTicker;
      if (ticker == null) {
        _sharedLyricLastTick = Duration.zero;
        _sharedLyricLastPaint = null;
        _sharedLyricPositionTicker = createTicker(_onSharedLyricTick)..start();
      } else if (!ticker.isActive) {
        // 空闲停车后重新起表；elapsed 从 0 计，上一轮的节流基准一起清掉。
        _sharedLyricLastTick = Duration.zero;
        _sharedLyricLastPaint = null;
        ticker.start();
      }
      return;
    }
    if (_sharedLyricPositionTimer != null) return;
    _sharedLyricLastTick = Duration.zero;
    _sharedLyricClock
      ..reset()
      ..start();
    _sharedLyricPositionTimer = Timer.periodic(
      lyricLineFrameInterval,
      (_) => _onSharedLyricTick(_sharedLyricClock.elapsed),
    );
  }

  void _stopSharedLyricTimer() {
    _sharedLyricWakeTimer?.cancel();
    _sharedLyricWakeTimer = null;
    _sharedLyricPositionTimer?.cancel();
    _sharedLyricPositionTimer = null;
    _sharedLyricPositionTicker?.dispose();
    _sharedLyricPositionTicker = null;
    _sharedLyricClock.stop();
  }

  void _onSharedLyricTick(Duration elapsed) {
    if (_disposed || !mounted) return;
    if (_lyricVsyncExperiment) {
      final lastPaint = _sharedLyricLastPaint;
      if (lastPaint != null && elapsed - lastPaint < _lyricVsyncInterval) {
        return;
      }
      _sharedLyricLastPaint = elapsed;
    }
    if (_resumeSharedLyricFromFrozen) {
      _resumeSharedLyricFromFrozen = false;
      _sharedLyricLastTick = elapsed;
      return;
    }
    final delta = _sharedLyricLastTick == Duration.zero
        ? Duration.zero
        : elapsed - _sharedLyricLastTick;
    _sharedLyricLastTick = elapsed;
    final previousMs = _sharedLyricPositionMs.value;
    final predictedMs =
        previousMs + delta.inMicroseconds / 1000.0 * playbackService.rate.value;
    final nativeMs = lyricTimelineMsDouble(playbackService.position);
    final nextMs = lyricMonotonicPlaybackMs(
      previousMs: previousMs,
      predictedMs: predictedMs,
      nativeMs: nativeMs,
    );
    if (nextMs == previousMs) return;
    if (!_sharedLyricVisualNeedsFrame(nextMs) &&
        (nextMs - previousMs).abs() < 100) {
      _parkSharedLyricTicker(nextMs);
      return;
    }
    _sharedLyricPositionMs.value = nextMs;
  }

  bool _sharedLyricVisualNeedsFrame(double nowMs) {
    final lines = widget.lyric.lines;
    final indices = <int>{
      _mainLine,
      ..._mainActiveLyricLines,
      ..._backgroundActiveLyricLines,
    };
    final config =
        _lyricViewController?.renderConfig ??
        LyricViewController.instance.renderConfig;
    final liftActive = config.liftStyle == LyricLiftStyle.vertical;
    final liftPeak = config.liftPeak;
    final enableGlow = config.enableGlow;
    for (final i in indices) {
      if (i < 0 || i >= lines.length) continue;
      final line = lines[i];
      if (line is! SyncLyricLine) continue;
      final timing = _effectTimingFor(i, line);
      if (lyricLineEffectsNeedFrame(
        words: timing.words,
        nowMs: nowMs,
        lineMedianDuration: timing.medianDuration,
        enableGlow: enableGlow,
        liftActive: liftActive && i == _mainLine,
        liftPeak: liftPeak,
      )) {
        return true;
      }
    }
    if (enableGlow && _inTailHighlightWindow(nowMs)) return true;
    return false;
  }

  _LineEffectTiming _effectTimingFor(int index, SyncLyricLine line) {
    if (!identical(_effectTimingLyric, widget.lyric)) {
      _effectTimingLyric = widget.lyric;
      _effectTimingCache.clear();
    }
    final cached = _effectTimingCache[index];
    if (cached != null && identical(cached.line, line)) return cached;
    final timing = _LineEffectTiming(
      line,
      [...line.words, ...line.bgWords],
      lyricMedianWordDuration(line.words),
    );
    _effectTimingCache[index] = timing;
    return timing;
  }

  /// 最后一段高亮在下一行切换前补齐，并留 200ms 发光淡出。
  bool _inTailHighlightWindow(double nowMs) {
    final windowStart = _tailHighlightWindowStartMs();
    if (windowStart == null) return false;
    return nowMs >= windowStart &&
        nowMs <=
            windowStart +
                lyricHighlightCatchUpDurationMs +
                lyricHighlightFinishLeadMs +
                lyricGlowHoldFadeMs;
  }

  /// 行尾补齐只在最后一个词压到下一行切换点时才发生，画家也是这么判的。
  double? _tailHighlightWindowStartMs() {
    final deadline = _highlightDeadlineForLine(_mainLine);
    if (deadline == null) return null;
    final lines = widget.lyric.lines;
    if (_mainLine < 0 || _mainLine >= lines.length) return null;
    final line = lines[_mainLine];
    if (line is! SyncLyricLine || line.words.isEmpty) return null;
    final last = line.words.last;
    final lastEnd =
        (last.start.inMilliseconds + last.length.inMilliseconds).toDouble();
    if (lastEnd < deadline - lyricHighlightFinishLeadMs) return null;
    return deadline - lyricHighlightCatchUpDurationMs;
  }

  /// 没有词在唱、也没有收尾动画时把 vsync 表停掉：停表就不再向引擎要帧，
  /// 间奏和句间空白只按其他定时器的低频节奏出帧。
  void _parkSharedLyricTicker(double nowMs) {
    if (!_lyricVsyncExperiment) return;
    final ticker = _sharedLyricPositionTicker;
    if (ticker == null || !ticker.isActive) return;
    ticker.stop();
    _sharedLyricLastTick = Duration.zero;
    _sharedLyricLastPaint = null;
    _scheduleSharedLyricWake(nowMs);
  }

  /// 定时器只做复查，不出帧；最近的下一个动画点更早时按它精确唤醒，
  /// 其余情况 250ms 兜底复查一次，避免漏事件把逐字高亮冻住。
  void _scheduleSharedLyricWake(double nowMs) {
    _sharedLyricWakeTimer?.cancel();
    _sharedLyricWakeTimer = null;
    final rate = playbackService.rate.value;
    final safeRate = rate <= 0 ? 1.0 : rate;
    var delayMs = 250.0;
    final nextMs = _nextSharedLyricFrameMs(nowMs);
    if (nextMs != null) {
      final eventDelay = (nextMs - nowMs) / safeRate - 4.0;
      if (eventDelay < delayMs) delayMs = eventDelay;
    }
    _sharedLyricWakeTimer = Timer(
      Duration(milliseconds: delayMs.clamp(1.0, 250.0).round()),
      _onSharedLyricWake,
    );
  }

  void _onSharedLyricWake() {
    _sharedLyricWakeTimer = null;
    if (_disposed || !mounted || !_windowTickersEnabled) return;
    if (playbackService.playerState != PlayerState.playing) return;
    final nativeMs = lyricTimelineMsDouble(playbackService.position);
    if (!_sharedLyricVisualNeedsFrame(nativeMs)) {
      _scheduleSharedLyricWake(nativeMs);
      return;
    }
    if ((nativeMs - _sharedLyricPositionMs.value).abs() > 0.5) {
      _sharedLyricPositionMs.value = nativeMs;
    }
    _sharedLyricLastTick = Duration.zero;
    _sharedLyricLastPaint = null;
    final ticker = _sharedLyricPositionTicker;
    if (ticker == null) {
      _syncSharedLyricTicker();
    } else if (!ticker.isActive) {
      ticker.start();
    }
  }

  /// 停车后下一次需要出帧的播放位置；没有可预期的动画点就返回 null。
  double? _nextSharedLyricFrameMs(double nowMs) {
    final lines = widget.lyric.lines;
    final indices = <int>{
      _mainLine,
      ..._mainActiveLyricLines,
      ..._backgroundActiveLyricLines,
    };
    final config =
        _lyricViewController?.renderConfig ??
        LyricViewController.instance.renderConfig;
    final enableGlow = config.enableGlow;
    double? next;
    void consider(double ms) {
      if (ms <= nowMs) return;
      if (next == null || ms < next!) next = ms;
    }

    for (final i in indices) {
      if (i < 0 || i >= lines.length) continue;
      final line = lines[i];
      if (line is! SyncLyricLine) continue;
      final timing = _effectTimingFor(i, line);
      for (final word in timing.words) {
        final start = word.start.inMilliseconds.toDouble();
        consider(start);
        consider(start + word.length.inMilliseconds);
      }
      if (enableGlow) {
        var lastEnd = 0.0;
        for (final word in line.words) {
          final end =
              (word.start.inMilliseconds + word.length.inMilliseconds)
                  .toDouble();
          if (end > lastEnd) lastEnd = end;
        }
        if (lastEnd > 0) consider(lastEnd - lyricHighlightCatchUpDurationMs);
      }
      if (lyricLineHasBackgroundVocal(line)) {
        final bgStart = lyricBackgroundStartMs(line);
        consider(bgStart);
        consider(bgStart + lyricBackgroundVocalEntryDuration.inMilliseconds);
      }
    }
    if (enableGlow) {
      final windowStart = _tailHighlightWindowStartMs();
      if (windowStart != null) consider(windowStart);
    }
    return next;
  }

  double _restoreCachedInitialPosition() {
    final update = lyricService.lineUpdateForLyric(
      widget.lyric,
      playbackService.position,
    );
    if (update != null) {
      _mainLine =
          _nearestRenderableLineIndex(
            update.primaryIndex,
            preferForward: true,
          ) ??
          0;
    }

    final config = LyricViewController.instance.renderConfig;
    final fontFamily = ThemeProvider.instance.resolvedLyricFontFamily;
    _LyricOffsetCacheKey? cacheKey;
    _LyricOffsetCacheEntry? cached;
    for (final entry in _offsetCache.entries.toList().reversed) {
      if (identical(entry.key.lyric, widget.lyric) &&
          entry.key.config == config &&
          entry.key.fontFamily == fontFamily &&
          entry.value.viewportHeight > 0) {
        cacheKey = entry.key;
        cached = entry.value;
        break;
      }
    }
    if (cacheKey == null || cached == null || cached.offsets.isEmpty) {
      return 0.0;
    }

    _offsetCache.remove(cacheKey);
    _offsetCache[cacheKey] = cached;
    _cachedOffsets = cached.offsets;
    _cachedHeights = cached.heights;
    _cachedBackgroundVocalHeights = cached.backgroundVocalHeights;
    _cachedMaxWidth = cached.maxWidth;
    _cachedViewportHeight = cached.viewportHeight;
    _cachedLyricFontFamily = cacheKey.fontFamily;

    final lineIndex = _mainLine.clamp(0, cached.offsets.length - 1);
    final viewport = cached.viewportHeight;
    final alignment = widget.currentLineAlignment;
    return max(
      0.0,
      lyricScrollOffsetToAlignLine(
        topPadding: lyricListTopPadding(
          viewportHeight: viewport,
          centerVertically: widget.centerVertically,
          enableEdgeSpacer: widget.enableEdgeSpacer,
          alignment: alignment,
        ),
        lineTop: cached.offsets[lineIndex],
        lineHeight: cached.heights[lineIndex],
        viewportHeight: viewport,
        alignment: alignment,
      ),
    );
  }

  @override
  void activate() {
    super.activate();
    _discardPendingLyricLineUpdates();
    _needsInitialScroll = true;
    _startPositionResyncWindow();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || !mounted) return;
      _syncToPlaybackPosition(duration: Duration.zero);
    });
  }

  /// 标记活动时间（切歌、滚动、行变化），重置空闲检测
  void _markActivity() {
    _didIdleCleanup = false;
    _scheduleIdleCleanup();
  }

  void _scheduleIdleCleanup() {
    _idleCleanupTimer?.cancel();
    _idleCleanupTimer = Timer(const Duration(seconds: 5), () {
      if (!_disposed && mounted && !_didIdleCleanup) {
        _didIdleCleanup = true;
        // 播放中不清歌词缓存：扫光和发光每帧都要查表，清了会让整行重新排版，
        // 内存反而被频繁分配顶高。暂停或离开播放页后由内存监控按压力回收。
        final state = playbackService.playerState;
        if (state != PlayerState.playing && state != PlayerState.stalled) {
          LyricsLinePainter.trimPool();
          LyricsLineWidget.clearBlurFilterCache();
        }
      }
    });
  }

  void _onManualOffset() {
    if (_disposed || !mounted) return;
    _queuePositionResync();
  }

  void _queueContentResync() {
    _queuePlaybackResync(forceScroll: true);
  }

  void _queuePositionResync() {
    _queuePlaybackResync(
      forceScroll: shouldForceLyricScrollForPositionSync(
        playbackService.playerState,
        needsInitialScroll: _needsInitialScroll,
      ),
    );
  }

  void _queuePlaybackResync({required bool forceScroll}) {
    if (_disposed || !mounted) return;
    // 隐藏期写 _sharedLyricPositionMs 会触发整页重绘，和换出节奏对打。
    if (!shouldAcceptLyricUiUpdate(
      windowFramesEnabled: _windowTickersEnabled,
    )) {
      _discardPendingLyricLineUpdates();
      return;
    }
    _sharedLyricPositionMs.value = lyricTimelineMsDouble(
      playbackService.position,
    );
    _syncSharedLyricTicker();
    if (forceScroll) {
      _discardPendingLyricLineUpdates();
      _needsInitialScroll = true;
    }
    _pendingScrollRetries = 0;
    _startPositionResyncWindow();
    _playbackResyncTimer?.cancel();
    _playbackResyncTimer = Timer(const Duration(milliseconds: 16), () {
      if (_disposed || !mounted) return;
      _syncToPlaybackPosition(
        duration: Duration.zero,
        forceScroll: forceScroll,
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_disposed || !mounted) return;
        _syncToPlaybackPosition(
          duration: Duration.zero,
          forceScroll: forceScroll,
        );
      });
    });
  }

  bool get _hasPendingLyricLineUpdates =>
      _pendingLyricLineUpdates.isNotEmpty ||
      _awaitingLyricLineUpdateFrameToken != null;

  void _discardPendingLyricLineUpdates() {
    _pendingLyricLineUpdates.clear();
    _awaitingLyricLineUpdateFrameToken = null;
    _lyricLineUpdateGeneration++;
  }

  void _onWindowFramesEnabled() {
    _syncSharedLyricTicker();
    if (!_windowTickersEnabled) {
      _stopPositionResyncWindow();
      _discardPendingLyricLineUpdates();
      return;
    }
    if (!shouldAcceptLyricUiUpdate(
      windowFramesEnabled: WindowRenderGate.instance.shouldRender,
    )) {
      _discardPendingLyricLineUpdates();
      return;
    }
    if (_disposed || !mounted) return;
    _startPositionResyncWindow();
    lyricService.forceEmitCurrentLine();
    _syncToPlaybackPosition(duration: Duration.zero, forceScroll: true);
  }

  void _enqueueLyricLineUpdate(LyricLineUpdate update) {
    if (update.sourceLyric != null &&
        !identical(update.sourceLyric, widget.lyric)) {
      return;
    }
    if (!shouldAcceptLyricUiUpdate(
      windowFramesEnabled: WindowRenderGate.instance.shouldRender,
    )) {
      _discardPendingLyricLineUpdates();
      return;
    }
    final queued = lyricLineUpdateQueueAfterEnqueue(
      queued: _pendingLyricLineUpdates,
      update: update,
      currentIndex: _mainLine,
      isPlaying: playbackService.playerState == PlayerState.playing,
      currentPositionMs: _displayPositionMs.round(),
      currentGeneration: _lastTtmlGeneration,
    );
    _pendingLyricLineUpdates
      ..clear()
      ..addAll(queued);
    _scheduleNextLyricLineUpdate();
  }

  void _ensureFrameScheduled() {
    if (!SchedulerBinding.instance.hasScheduledFrame) {
      SchedulerBinding.instance.scheduleFrame();
    }
  }

  void _scheduleNextLyricLineUpdate() {
    final generation = _lyricLineUpdateGeneration;
    if (!shouldScheduleQueuedLyricLineUpdate(
      awaitingAppliedUpdateFrame: _awaitingLyricLineUpdateFrameToken != null,
      alreadyScheduledForGeneration:
          _scheduledLyricLineUpdateGeneration == generation,
    )) {
      return;
    }
    _scheduledLyricLineUpdateGeneration = generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scheduledLyricLineUpdateGeneration == generation) {
        _scheduledLyricLineUpdateGeneration = null;
      }
      if (_disposed || !mounted || generation != _lyricLineUpdateGeneration) {
        return;
      }
      if (_pendingLyricLineUpdates.isEmpty) return;
      if (_awaitingLyricLineUpdateFrameToken != null) return;

      final update = _pendingLyricLineUpdates.removeFirst();
      _applyLyricLineUpdate(update, forceScroll: false);
      final frameToken = ++_lyricLineUpdateFrameToken;
      _awaitingLyricLineUpdateFrameToken = frameToken;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_awaitingLyricLineUpdateFrameToken == frameToken) {
          _awaitingLyricLineUpdateFrameToken = null;
        }
        if (_disposed || !mounted || generation != _lyricLineUpdateGeneration) {
          return;
        }
        if (_pendingLyricLineUpdates.isNotEmpty) {
          _scheduleNextLyricLineUpdate();
        }
      });
      _ensureFrameScheduled();
    });
    _ensureFrameScheduled();
  }

  static double _sineOutInterpolator(double t, double start, double end) {
    return start + (end - start) * sin(t * 3.141592653589793 / 2);
  }

  static Duration _scrollDurationForDistance(double distPx) {
    return Duration(
      milliseconds: ((440.0 + (distPx / 1200.0).clamp(0.0, 1.0) * 160.0))
          .round()
          .clamp(440, 600),
    );
  }

  double _snappedScrollOffset(double offset) {
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    return lyricSnapScrollOffset(offset, dpr);
  }

  // 上下渐隐遮罩的 shader 每帧都会重建：尺寸和模糊开关不变就复用同一个。
  Shader? _maskShaderCache;
  Rect? _maskShaderBounds;
  bool? _maskShaderEnableBlur;

  Shader _lyricMaskShader(Rect bounds, {required bool enableBlur}) {
    final cached = _maskShaderCache;
    if (cached != null &&
        _maskShaderBounds == bounds &&
        _maskShaderEnableBlur == enableBlur) {
      return cached;
    }
    if (!PerfLayers.mask) {
      // 排查用：关掉边缘遮罩，整块可见。
      final shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Colors.black, Colors.black],
      ).createShader(bounds);
      _maskShaderCache = shader;
      _maskShaderBounds = bounds;
      _maskShaderEnableBlur = enableBlur;
      return shader;
    }
    // 开启模糊模式 → 加大边缘渐隐；关闭 → 缩小边缘渐隐、外层硬边。
    // 开启了歌词模糊 → 加大边缘渐隐（和模糊效果协同）
    // 关闭 → 仅保留很小的边缘淡出以免生硬裁切
    final fadeIn = enableBlur
        ? _shaderFadeInWithBlur
        : _shaderFadeInWithoutBlur;
    final fadeOut = enableBlur
        ? _shaderFadeOutWithBlur
        : _shaderFadeOutWithoutBlur;
    final shader = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: const [
        Colors.transparent,
        Colors.black,
        Colors.black,
        Colors.transparent,
      ],
      stops: [0.0, fadeIn, fadeOut, 1.0],
    ).createShader(bounds);
    _maskShaderCache = shader;
    _maskShaderBounds = bounds;
    _maskShaderEnableBlur = enableBlur;
    return shader;
  }

  /// 启动 ValueTransition 驱动的滚动 Ticker
  void _startScrollTicker() {
    if (_scrollTickerActive) return;
    _scrollTicker?.dispose();
    _lastTickElapsed = Duration.zero;
    _scrollTicker = createTicker(_onScrollTick);
    _scrollTicker!.start();
    _scrollTickerActive = true;
  }

  /// 停止滚动 Ticker
  void _stopScrollTicker() {
    _scrollTicker?.stop();
    _scrollTicker?.dispose();
    _scrollTicker = null;
    _scrollTickerActive = false;
  }

  /// 每帧回调: 更新 ValueTransition 并应用滚动位置
  void _onScrollTick(Duration elapsed) {
    if (_disposed || !mounted) return;
    final delta = elapsed - _lastTickElapsed;
    _lastTickElapsed = elapsed;
    _scrollTransition.update(delta);
    if (scrollController.hasClients) {
      // 动画期间按连续值走：每帧再取整到设备像素，120Hz 下一段 12px 的滚动会有
      // 四十多帧原地不动、然后一帧跳一格，整列看着就是抖。落位在停下的那一帧再取整。
      _runProgrammaticScroll(
        () => scrollController.jumpTo(_scrollTransition.value),
      );
    }
    if (!_scrollTransition.isActive) {
      if (scrollController.hasClients) {
        final snapped = _snappedScrollOffset(scrollController.offset);
        if ((snapped - scrollController.offset).abs() > 0.01) {
          _runProgrammaticScroll(() => scrollController.jumpTo(snapped));
        }
      }
      _stopScrollTicker();
      _collapseDepartingBackgroundVocal();
    }
  }

  void _runProgrammaticScroll(void Function() action) {
    _programmaticScrollDepth++;
    try {
      action();
    } finally {
      _programmaticScrollDepth--;
    }
  }

  void _collapseDepartingBackgroundVocal() {
    if (_departingBackgroundVocalLines.isEmpty || _disposed || !mounted) {
      return;
    }
    if (_backgroundVocalExitController.isAnimating) return;
    var driveMs = 0.0;
    for (final index in _departingBackgroundVocalLines) {
      // 还在组里的行已经钉在 0，不用再为它出帧。
      if (_parallelGroupLines.contains(index)) continue;
      final remaining = _backgroundExitRemainingMs(index);
      if (remaining > driveMs) driveMs = remaining;
    }
    if (driveMs <= 0) return;
    _backgroundVocalExitController.value = 0;
    _backgroundVocalExitController
        .animateTo(
          1.0,
          duration: Duration(microseconds: (driveMs * 1000).round()),
          curve: Curves.linear,
        )
        .whenCompleteOrCancel(() {
          if (_disposed || !mounted) return;
          _updateBackgroundExitValues();
          setState(() {
            _finishDepartingBackgroundVocal();
          });
          // 退场期间又有行进来时接着把剩余的帧推完，别停在半路。
          _collapseDepartingBackgroundVocal();
        });
  }

  double _backgroundExitElapsedMs(int index) {
    final startMs = _backgroundExitStartedMs[index];
    // 没有起始时间说明它入队时就已经是 0 高度，按已退完处理。
    if (startMs == null) {
      return lyricBackgroundVocalExitDuration.inMilliseconds.toDouble();
    }
    return (_backgroundExitClock.elapsedMilliseconds - startMs).toDouble();
  }

  double _backgroundExitRemainingMs(int index) {
    final remaining =
        lyricBackgroundVocalExitDuration.inMilliseconds -
        _backgroundExitElapsedMs(index);
    return remaining <= 0 ? 0 : remaining;
  }

  void _discardDepartingBackgroundVocal() {
    _backgroundVocalExitController.stop();
    for (final value in _backgroundExitValues.values) {
      value.dispose();
    }
    _backgroundExitValues.clear();
    _backgroundExitStartedMs.clear();
    _backgroundExitClock
      ..stop()
      ..reset();
    _departingBackgroundVocalLines.clear();
  }

  void _finishDepartingBackgroundVocal() {
    final keep = _departingBackgroundVocalLines
        .where(
          (index) =>
              _parallelGroupLines.contains(index) ||
              _backgroundExitRemainingMs(index) > 0,
        )
        .toSet();
    if (keep.isEmpty) {
      _discardDepartingBackgroundVocal();
      return;
    }
    for (final index in _backgroundExitValues.keys.toList()) {
      if (keep.contains(index)) continue;
      _backgroundExitValues.remove(index)!.dispose();
      _backgroundExitStartedMs.remove(index);
    }
    for (final index in keep) {
      // 已经退完但仍留在组里的行钉在 0，否则会被重新算出满高度。
      if (!_parallelGroupLines.contains(index)) continue;
      _backgroundExitValues[index]?.value = 0;
    }
    _departingBackgroundVocalLines
      ..clear()
      ..addAll(keep);
    _backgroundVocalExitController.stop();
    _backgroundVocalExitController.value = 1;
  }

  double _backgroundVocalFactorForLine(int index) {
    final lines = widget.lyric.lines;
    if (index < 0 || index >= lines.length) return 0.0;
    final line = lines[index];
    if (line is! SyncLyricLine) return 0.0;
    return lyricBackgroundHeightFactor(
      currentTimeMs: _displayPositionMs,
      startMs: lyricBackgroundStartMs(line),
      endMs: lyricBackgroundEndMs(line),
      isMainLine: index == _mainLine || _parallelGroupLines.contains(index),
      isBackgroundActive: _backgroundActiveLyricLines.contains(index),
      isBackgroundVisible: widget.lyric is Ttml
          ? _parallelGroupLines.contains(index)
          : null,
      exitVisibility: _backgroundExitValues[index]?.value,
    );
  }

  void _prepareBackgroundExitValues(Set<int> next) {
    _backgroundVocalExitController.stop();
    final previousNow = _backgroundExitClock.isRunning
        ? _backgroundExitClock.elapsedMilliseconds
        : 0;
    for (final index in _backgroundExitValues.keys.toList()) {
      if (!next.contains(index)) {
        _backgroundExitValues.remove(index)!.dispose();
        _backgroundExitStartedMs.remove(index);
      }
    }
    if (next.isEmpty) {
      _backgroundExitClock
        ..stop()
        ..reset();
      return;
    }
    if (!_backgroundExitClock.isRunning) {
      _backgroundExitClock.start();
    }
    final now = _backgroundExitClock.elapsedMilliseconds;
    if (previousNow != now) {
      for (final index in _backgroundExitStartedMs.keys.toList()) {
        if (!_backgroundExitValues.containsKey(index)) continue;
        final elapsed = previousNow - _backgroundExitStartedMs[index]!;
        _backgroundExitStartedMs[index] = now - elapsed;
      }
    }
    for (final index in next) {
      if (_backgroundExitValues.containsKey(index)) continue;
      final startVisibility = _backgroundVocalFactorForLine(index);
      if (startVisibility <= 0.001) continue;
      final elapsed = lyricBackgroundExitElapsedMs(startVisibility);
      _backgroundExitValues[index] = ValueNotifier(startVisibility);
      _backgroundExitStartedMs[index] = now - elapsed.round();
    }
  }

  void _updateBackgroundExitValues() {
    final now = _backgroundExitClock.elapsedMilliseconds;
    for (final entry in _backgroundExitValues.entries) {
      final elapsed = now - _backgroundExitStartedMs[entry.key]!;
      entry.value.value = lyricBackgroundExitVisibility(elapsed.toDouble());
    }
  }

  void _computeOffsets(double maxWidth) {
    if (maxWidth <= 0) return;

    final lines = widget.lyric.lines;

    final controller = context.read<LyricViewController>();
    final config = controller.renderConfig;
    final fontFamily = ThemeProvider.instance.resolvedLyricFontFamily;
    final cacheKey = _LyricOffsetCacheKey(
      lyric: widget.lyric,
      widthPx: maxWidth.round(),
      config: config,
      fontFamily: fontFamily,
    );
    final cached = _offsetCache.remove(cacheKey);
    if (cached != null) {
      _offsetCache[cacheKey] = cached;
      _cachedOffsets = cached.offsets;
      _cachedHeights = cached.heights;
      _cachedBackgroundVocalHeights = cached.backgroundVocalHeights;
      _cachedLyricFontFamily = fontFamily;
      _offsetsComputedWidth = maxWidth;
      _markOffsetsComputed();
      return;
    }

    final baseSize = config.baseFontSize;
    final weight = config.fontWeight;
    final primaryHeight = config.primaryLineHeight(weight);
    final translationHeight = config.translationLineHeight(weight);
    final letterSpacing = config.letterSpacing(
      fontSize: baseSize,
      weight: weight,
    );
    final discreteWeight = config.discreteFontWeight(weight);

    final mainSize = config.primaryFontSize(isMainLine: true);
    final mainTransSize = lyricLayoutFontSize(
      mainFontSize: config.translationFontSize(isMainLine: true),
      subFontSize: config.translationFontSize(isMainLine: false),
    );
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    TextStyle measureTextStyle({
      required double fontSize,
      required FontWeight fontWeight,
      required double height,
      required double letterSpacing,
      List<FontVariation>? fontVariations,
    }) {
      final family = lyricRenderFontFamily(fontFamily);
      num axis = fontWeight.value;
      for (final variation in fontVariations ?? const <FontVariation>[]) {
        if (variation.axis == 'wght') axis = variation.value;
      }
      return TextStyle(
        fontFamily: family,
        fontFamilyFallback: appFontFamilyFallback(family),
        fontSize: fontSize,
        fontWeight: fontWeight,
        height: height,
        letterSpacing: letterSpacing,
        fontVariations: lyricWeightVariations(family, axis),
      );
    }

    final painter = LyricsLinePainter.obtainTextPainter();

    final lineLayoutWidth = lyricLineLayoutWidth(maxWidth);

    double measureSyncLine(SyncLyricLine line, bool isMain) {
      if (line.words.isEmpty) {
        return lyricTransitionLayoutHeight(line, isMain: isMain);
      }
      return LyricsLinePainter(
        params: LyricPainterParams(
          line: line,
          currentTimeMs: 0.0,
          blurSigma: 0.0,
          config: config,
          isMainLine: isMain,
          isHighlightActive: false,
          accelerateTailHighlight: false,
          useMaterialYouColor: AppSettings.instance.useMaterialYouForLyrics,
          fontFamily: fontFamily,
          agent: line.agent,
          opacity: 1.0,
          lineMedianWordDuration: Duration.zero,
        ),
        scheme: scheme,
      ).measureHeight(
        lineLayoutWidth,
        reserveBackgroundVocalHeight: lyricLineHasBackgroundVocal(line),
      );
    }

    double measureLine(LyricLine line, bool isMain) {
      final isLineByLine =
          line is SyncLyricLine &&
          config.displayMode == LyricDisplayMode.lineByLine;
      final transitionHeight = lyricTransitionLayoutHeight(
        line,
        isMain: isMain,
      );
      if (transitionHeight > 0) return transitionHeight;

      if (line is SyncLyricLine && !isLineByLine) {
        if (line.words.isEmpty) return 0.0;
      } else if (line is LrcLine) {
        if (line.isBlank) return 0.0;
      }

      final primarySize = mainSize;
      final transSize = mainTransSize;
      final contentWidth = lineLayoutWidth - 24.0;

      double h = 0.0;

      final double vertPad;
      if (line is SyncLyricLine && !isLineByLine) {
        vertPad = config.syncVerticalPadding(isMainLine: true);
      } else {
        vertPad = config.lrcVerticalPadding();
      }

      String text = '';
      if (line is SyncLyricLine) {
        text = line.content;
      } else if (line is LrcLine) {
        text = line.content.split('┃').first;
      }

      painter.text = TextSpan(
        text: text,
        style: measureTextStyle(
          fontSize: primarySize,
          fontVariations: [FontVariation('wght', weight.toDouble())],
          fontWeight: discreteWeight,
          height: primaryHeight,
          letterSpacing: letterSpacing,
        ),
      );
      painter.layout(maxWidth: contentWidth);
      h += painter.height;

      final hasTranslation = line is SyncLyricLine && !isLineByLine
          ? line.translation != null
          : (line is LrcLine || (line is SyncLyricLine && isLineByLine)) &&
                line.translation != null &&
                line.translation!.trim().isNotEmpty;
      final hasRoman = line.romanLyric != null && line.romanLyric!.isNotEmpty;
      final vvActiveTracks = config.normalizedLineOrder.where((t) {
        switch (t) {
          case LyricLineTrack.original:
            return true;
          case LyricLineTrack.translation:
            return config.showTranslation && hasTranslation;
          case LyricLineTrack.romanization:
            return config.showRoman && hasRoman;
        }
      }).toList();
      final vvPreTracks = vvActiveTracks
          .takeWhile((t) => t != LyricLineTrack.original)
          .toList();
      final vvPostTracks = vvActiveTracks
          .skipWhile((t) => t != LyricLineTrack.original)
          .skip(1)
          .toList();

      // pre-original tracks
      double vvPreBase = h;
      for (final track in vvPreTracks) {
        if (h > vvPreBase) h += 2.0;
        if (track == LyricLineTrack.translation) {
          final translationWeight = (weight - 50).clamp(100, 900);
          if (line is SyncLyricLine &&
              !isLineByLine &&
              line.translation != null) {
            painter.text = TextSpan(
              text: line.translation!,
              style: measureTextStyle(
                fontSize: transSize,
                fontVariations: [
                  FontVariation('wght', translationWeight.toDouble()),
                ],
                fontWeight:
                    FontWeight.values[(((translationWeight / 100).round() - 1)
                        .clamp(0, 8))],
                height: translationHeight,
                letterSpacing: letterSpacing,
              ),
            );
            painter.layout(maxWidth: contentWidth);
            h += painter.height;
          } else if (line is LrcLine) {
            final parts = line.content.split('┃');
            for (int i = 1; i < parts.length; i++) {
              painter.text = TextSpan(
                text: parts[i],
                style: measureTextStyle(
                  fontSize: transSize,
                  fontVariations: [
                    FontVariation('wght', translationWeight.toDouble()),
                  ],
                  fontWeight:
                      FontWeight.values[(((translationWeight / 100).round() - 1)
                          .clamp(0, 8))],
                  height: translationHeight,
                  letterSpacing: letterSpacing,
                ),
              );
              painter.layout(maxWidth: contentWidth);
              h += painter.height;
            }
          }
        } else if (track == LyricLineTrack.romanization) {
          final String? roman;
          if (line is SyncLyricLine) {
            roman = line.romanLyric;
          } else if (line is LrcLine) {
            roman = line.romanLyric;
          } else {
            roman = null;
          }
          if (roman != null && roman.isNotEmpty) {
            final romanWeight = (weight - 150).clamp(100, 900);
            painter.text = TextSpan(
              text: roman,
              style: measureTextStyle(
                fontSize: transSize * 0.85,
                fontVariations: [FontVariation('wght', romanWeight.toDouble())],
                fontWeight: FontWeight
                    .values[(((romanWeight / 100).round() - 1).clamp(0, 8))],
                height: translationHeight,
                letterSpacing: letterSpacing,
              ),
            );
            painter.layout(maxWidth: contentWidth);
            h += painter.height;
          }
        }
      }

      // post-original tracks
      if (vvPostTracks.isNotEmpty) {
        final gap = line is SyncLyricLine && !isLineByLine
            ? config.syncTranslationGap(isMainLine: true)
            : config.lrcTranslationGap(isMainLine: true, translationIndex: 0);
        h += gap;
        var vvPostPrev = false;
        for (final track in vvPostTracks) {
          if (vvPostPrev) h += 4.0;
          vvPostPrev = true;
          if (track == LyricLineTrack.translation) {
            final translationWeight = (weight - 50).clamp(100, 900);
            if (line is SyncLyricLine &&
                !isLineByLine &&
                line.translation != null) {
              painter.text = TextSpan(
                text: line.translation!,
                style: measureTextStyle(
                  fontSize: transSize,
                  fontVariations: [
                    FontVariation('wght', translationWeight.toDouble()),
                  ],
                  fontWeight:
                      FontWeight.values[(((translationWeight / 100).round() - 1)
                          .clamp(0, 8))],
                  height: translationHeight,
                  letterSpacing: letterSpacing,
                ),
              );
              painter.layout(maxWidth: contentWidth);
              h += painter.height;
            } else if (line is LrcLine ||
                (line is SyncLyricLine && isLineByLine)) {
              final parts = line is LrcLine
                  ? line.content.split('┃')
                  : <String>[];
              if (line.translation != null &&
                  line.translation!.trim().isNotEmpty &&
                  !parts.contains(line.translation!)) {
                parts.add(line.translation!);
              }
              for (int i = 1; i < parts.length; i++) {
                painter.text = TextSpan(
                  text: parts[i],
                  style: measureTextStyle(
                    fontSize: transSize,
                    fontVariations: [
                      FontVariation('wght', translationWeight.toDouble()),
                    ],
                    fontWeight:
                        FontWeight.values[(((translationWeight / 100).round() -
                                1)
                            .clamp(0, 8))],
                    height: translationHeight,
                    letterSpacing: letterSpacing,
                  ),
                );
                painter.layout(maxWidth: contentWidth);
                h += painter.height;
              }
            }
          } else if (track == LyricLineTrack.romanization) {
            final String? roman;
            if (line is SyncLyricLine) {
              roman = line.romanLyric;
            } else if (line is LrcLine) {
              roman = line.romanLyric;
            } else {
              roman = null;
            }
            if (roman != null && roman.isNotEmpty) {
              final romanWeight = (weight - 150).clamp(100, 900);
              painter.text = TextSpan(
                text: roman,
                style: measureTextStyle(
                  fontSize: transSize * 0.85,
                  fontVariations: [
                    FontVariation('wght', romanWeight.toDouble()),
                  ],
                  fontWeight: FontWeight
                      .values[(((romanWeight / 100).round() - 1).clamp(0, 8))],
                  height: translationHeight,
                  letterSpacing: letterSpacing,
                ),
              );
              painter.layout(maxWidth: contentWidth);
              h += painter.height;
            }
          }
        }
      }

      h += vertPad * 2;
      return h;
    }

    double measureBackgroundVocalHeight(LyricLine line) {
      if (line is! SyncLyricLine) return 0.0;
      final hasText = line.bgText != null && line.bgText!.isNotEmpty;
      final bgRomanLyric = line.bg?.romanLyric;
      final hasRoman =
          config.showRoman && bgRomanLyric != null && bgRomanLyric.isNotEmpty;
      final hasTranslation =
          line.bgTranslation != null && line.bgTranslation!.isNotEmpty;
      if (!hasText && !hasRoman && !hasTranslation && line.bgWords.isEmpty) {
        return 0.0;
      }

      final bgFontSize = mainSize * 0.60;
      final bgWeight = config.discreteFontWeight(
        (config.fontWeight - 150).clamp(100, 900),
      );
      var height = 0.0;
      if (hasText || line.bgWords.isNotEmpty) {
        painter.text = TextSpan(
          text: hasText
              ? line.bgText!
              : line.bgWords.map((word) => word.content).join(),
          style: measureTextStyle(
            fontSize: bgFontSize,
            fontWeight: bgWeight,
            height: primaryHeight,
            letterSpacing: config.letterSpacing(fontSize: bgFontSize),
          ),
        );
        painter.layout(maxWidth: maxWidth);
        height += bgFontSize * 0.80 + painter.height;
      }
      if (hasRoman) {
        painter.text = TextSpan(
          text: bgRomanLyric,
          style: measureTextStyle(
            fontSize: bgFontSize * 0.85,
            fontWeight: bgWeight,
            height: primaryHeight,
            letterSpacing: config.letterSpacing(fontSize: bgFontSize * 0.85),
          ),
        );
        painter.layout(maxWidth: maxWidth);
        height += bgFontSize * 0.45 + painter.height;
      }
      if (hasTranslation) {
        painter.text = TextSpan(
          text: line.bgTranslation!,
          style: measureTextStyle(
            fontSize: bgFontSize * 0.90,
            fontWeight: bgWeight,
            height: primaryHeight,
            letterSpacing: config.letterSpacing(fontSize: bgFontSize * 0.90),
          ),
        );
        painter.layout(maxWidth: maxWidth);
        height += bgFontSize * 0.45 + painter.height;
      }
      return height;
    }

    final offsets = <double>[];
    final heights = <double>[];
    final backgroundVocalHeights = <double>[];
    double currentOffset = 0.0;

    for (int i = 0; i < lines.length; i++) {
      offsets.add(currentOffset);
      final preciseSyncMeasure =
          lines[i] is SyncLyricLine &&
          config.displayMode != LyricDisplayMode.lineByLine;
      final hAsMain = preciseSyncMeasure
          ? measureSyncLine(lines[i] as SyncLyricLine, true)
          : measureLine(lines[i], true);
      heights.add(hAsMain);
      final hAsSub = preciseSyncMeasure
          ? measureSyncLine(lines[i] as SyncLyricLine, false)
          : measureLine(lines[i], false);
      backgroundVocalHeights.add(measureBackgroundVocalHeight(lines[i]));
      currentOffset += hAsSub;
    }

    _cachedOffsets = offsets;
    _cachedHeights = heights;
    _cachedBackgroundVocalHeights = backgroundVocalHeights;
    _cachedLyricFontFamily = fontFamily;
    _offsetCache[cacheKey] = _LyricOffsetCacheEntry(
      offsets: offsets,
      heights: heights,
      backgroundVocalHeights: backgroundVocalHeights,
      maxWidth: maxWidth,
      viewportHeight: _cachedViewportHeight,
    );
    while (_offsetCache.length > _lyricOffsetCacheCapacity) {
      _offsetCache.remove(_offsetCache.keys.first);
    }
    LyricsLinePainter.recycleTextPainter(painter);

    _offsetsComputedWidth = maxWidth;
    _markOffsetsComputed();
  }

  void _markOffsetsComputed() {
    _pendingScrollRetries = 0;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || !mounted) return;
      // 宽度变化后的回锚要等新行高量完再跳，否则用的还是旧偏移。
      if (_viewportAnchorPending) {
        if (_offsetsComputedWidth != _cachedMaxWidth) {
          // 这次量的是上一版宽度，等下一次量完再收尾。
          return;
        }
        _viewportAnchorPending = false;
        _sizeChangeTimer?.cancel();
        _sizeChangeTimer = null;
        if (_scrollState == LyricScrollState.userDragging) return;
        _syncToPlaybackPosition(duration: Duration.zero, forceScroll: true);
        return;
      }
      final forceScroll = shouldForceLyricScrollAfterOffsetsComputed(
        needsInitialScroll: _needsInitialScroll,
        isUserDragging: _scrollState == LyricScrollState.userDragging,
      );
      _syncToPlaybackPosition(
        duration: Duration.zero,
        forceScroll: forceScroll,
      );
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (_route != route) {
      final oldRoute = _route;
      if (oldRoute != null) {
        routeVisibilityObserver.unsubscribe(this);
      }
      _route = route is PageRoute<dynamic> ? route : null;
      final pageRoute = _route;
      if (pageRoute != null) {
        routeVisibilityObserver.subscribe(this, pageRoute);
      }
    }

    final controller = context.read<LyricViewController>();
    if (_lyricViewController == controller) return;

    _lyricViewController?.removeListener(_scheduleEnsureCurrentVisible);
    _lyricViewController = controller;
    _lyricViewController?.addListener(_scheduleEnsureCurrentVisible);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncToPlaybackPosition(duration: Duration.zero);
    });
  }

  void _syncWhenRouteVisible() {
    if (_disposed || !mounted) return;
    _discardPendingLyricLineUpdates();
    _userScrollTracker.end();
    _userScrollHoldTimer?.cancel();
    _userScrollHoldTimer = null;
    _scrollState = LyricScrollState.idle;
    _needsInitialScroll = true;
    setState(() {
      _pendingStaggerScroll = false;
      _jumpDeltaY = 0;
      _jumpTriggerId++;
    });
    lyricService.forceEmitCurrentLine();
    _startPositionResyncWindow();
    _syncToPlaybackPosition(duration: Duration.zero);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || !mounted) return;
      _syncToPlaybackPosition(duration: Duration.zero);
    });
  }

  @override
  void didPush() {
    _syncWhenRouteVisible();
  }

  @override
  void didPopNext() {
    _syncWhenRouteVisible();
  }

  @override
  void didUpdateWidget(covariant _VerticalLyricScrollView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.lyric != widget.lyric) {
      // 切歌时标记活动
      _markActivity();
      _discardPendingLyricLineUpdates();

      // 切歌时取消所有待处理的 Timer/Ticker，避免泄漏
      _stopScrollTicker();
      _ensureVisibleTimer?.cancel();
      _ensureVisibleTimer = null;
      _userScrollHoldTimer?.cancel();
      _userScrollHoldTimer = null;
      _userScrollTracker.end();
      _scrollState = LyricScrollState.idle;
      _sizeChangeTimer?.cancel();
      _sizeChangeTimer = null;
      _viewportAnchorPending = false;

      _cachedMaxWidth = 0.0;
      _cachedOffsets = null;
      _cachedHeights = null;
      _cachedBackgroundVocalHeights = null;
      _offsetsComputedWidth = 0.0;
      _cachedViewportHeight = 0.0;
      _cachedLyricFontFamily = null;
      _cachedRenderConfig = null;
      _needsInitialScroll = true;
      _displayPositionMs = lyricTimelineMsDouble(playbackService.position);
      _pendingScrollRetries = 0;
      _mainLine = 0;
      _pendingStaggerScroll = false;
      _postDragSkipPending = false;
      _jumpDeltaY = 0;
      _jumpTriggerId++;
      _parallelGroupLines.clear();
      _mainActiveLyricLines.clear();
      _backgroundActiveLyricLines.clear();
      _lastTtmlGeneration = null;
      _activeLyricLines.clear();
      _tailHighlightCatchUpLine = null;
      _discardDepartingBackgroundVocal();
      _viewportRange = const LyricViewportRange(start: 0, end: 0);
      _lineKeys.clear();
      _startPositionResyncWindow();

      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_disposed || !mounted) return;
        _initLyricView();
        _syncToPlaybackPosition(duration: Duration.zero);
      });
    }
  }

  void _scheduleEnsureCurrentVisible() {
    _ensureVisibleTimer?.cancel();
    _ensureVisibleTimer = Timer(const Duration(milliseconds: 150), () {
      if (_disposed || !mounted) return;
      _cachedMaxWidth = 0.0;
      _cachedViewportHeight = 0.0;
      _cachedBackgroundVocalHeights = null;
      final oldMainLine = _mainLine;
      setState(() {
        _pendingStaggerScroll = false;
        _jumpDeltaY = 0;
        _jumpTriggerId++;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_disposed || !mounted) return;
        if (_mainLine >= widget.lyric.lines.length) {
          _mainLine = oldMainLine.clamp(0, widget.lyric.lines.length - 1);
        }
        _syncToPlaybackPosition(duration: Duration.zero);
      });
    });
  }

  /// 窗口宽高变化会改折行、行高和上下留白，当前句的滚动目标也跟着变。
  /// 等尺寸稳定后再回锚一次，拖动窗口时逐帧跳会抖。
  void _scheduleViewportAnchor() {
    _viewportAnchorPending = true;
    _sizeChangeTimer?.cancel();
    _sizeChangeTimer = Timer(const Duration(milliseconds: 160), () {
      _sizeChangeTimer = null;
      _anchorCurrentLineAfterViewportChange();
    });
  }

  void _anchorCurrentLineAfterViewportChange() {
    if (_disposed || !mounted || !_viewportAnchorPending) return;
    // 窗口被折叠到 0 宽时不回锚，也不无限重试。
    if (_cachedMaxWidth <= 0) {
      _viewportAnchorPending = false;
      return;
    }
    // 宽度变了但行高还没按新宽度量完，先用旧偏移跳会落错位置；
    // 等 _markOffsetsComputed 收尾，或者再等一轮。
    if (_cachedOffsets == null || _offsetsComputedWidth != _cachedMaxWidth) {
      _sizeChangeTimer?.cancel();
      _sizeChangeTimer = Timer(const Duration(milliseconds: 160), () {
        _sizeChangeTimer = null;
        _anchorCurrentLineAfterViewportChange();
      });
      return;
    }
    _viewportAnchorPending = false;
    // 用户正在手动滚歌词时不抢位置，松手后的释放定时器会自己回到当前句。
    if (_scrollState == LyricScrollState.userDragging) return;
    _syncToPlaybackPosition(duration: Duration.zero, forceScroll: true);
  }

  int _firstVisibleLineIndex() {
    if (!scrollController.hasClients) return _viewportRange.start;
    final viewportContext =
        scrollController.position.context.notificationContext;
    final viewportBox = viewportContext?.findRenderObject() as RenderBox?;
    if (viewportBox == null || !viewportBox.hasSize) {
      return _viewportRange.start;
    }

    final viewportTop = viewportBox.localToGlobal(Offset.zero).dy;
    final viewportBottom = viewportTop + viewportBox.size.height;
    int? firstVisible;
    for (final entry in _lineKeys.entries) {
      final lineContext = entry.value.currentContext;
      final lineBox = lineContext?.findRenderObject() as RenderBox?;
      if (lineBox == null || !lineBox.hasSize) continue;
      final lineTop = lineBox.localToGlobal(Offset.zero).dy;
      final lineBottom = lineTop + lineBox.size.height;
      if (lineBottom > viewportTop && lineTop < viewportBottom) {
        firstVisible = firstVisible == null
            ? entry.key
            : min(firstVisible, entry.key);
      }
    }
    return firstVisible ?? _viewportRange.start;
  }

  double? _staggerTargetOffset(int toIndex) {
    if (!scrollController.hasClients) return null;
    final offsets = _cachedOffsets;
    final heights = _cachedHeights;
    final fromIndex = _staggerFromIndex;
    if (offsets == null ||
        heights == null ||
        fromIndex < 0 ||
        toIndex < 0 ||
        fromIndex >= offsets.length ||
        toIndex >= offsets.length ||
        fromIndex >= heights.length ||
        toIndex >= heights.length) {
      return null;
    }
    final target = _targetScrollOffsetFor(toIndex);
    if (target == null) return null;
    // 按缓存表算绝对位置：相对差值会把间奏行收缩时的补偿一直留在滚动位置里，越播越偏。
    return _snappedScrollOffset(
      lyricClampScrollForLineAdvance(
        from: scrollController.offset,
        to: target,
        fromIndex: fromIndex,
        toIndex: toIndex,
      ),
    );
  }

  double? _targetScrollOffsetFor(int lineIndex) {
    if (!scrollController.hasClients) return null;
    if (_cachedOffsets == null ||
        _cachedHeights == null ||
        lineIndex < 0 ||
        lineIndex >= _cachedOffsets!.length ||
        lineIndex >= _cachedHeights!.length) {
      return null;
    }
    final viewport = scrollController.position.viewportDimension;
    final alignment = widget.currentLineAlignment;
    final topPadding = _snappedScrollOffset(
      lyricListTopPadding(
        viewportHeight: viewport,
        centerVertically: widget.centerVertically,
        enableEdgeSpacer: widget.enableEdgeSpacer,
        alignment: alignment,
      ),
    );
    final lineTop = _cachedOffsets![lineIndex];
    final lineHeight = _cachedHeights![lineIndex];
    return _snappedScrollOffset(
      lyricScrollOffsetToAlignLine(
        topPadding: topPadding,
        lineTop: lineTop,
        lineHeight: lineHeight,
        viewportHeight: viewport,
        alignment: alignment,
      ),
    );
  }

  void _markInitialScrollFinished({
    required double requestedOffset,
    required double targetHeight,
  }) {
    if (!scrollController.hasClients) return;
    final position = scrollController.position;
    if (!shouldFinishInitialLyricScroll(
      hasContentDimensions: position.hasContentDimensions,
      viewportDimension: position.viewportDimension,
      targetHeight: targetHeight,
      requestedOffset: requestedOffset,
      appliedOffset: position.pixels,
    )) {
      return;
    }
    _needsInitialScroll = false;
    _positionResyncExtensionCount = 0;
  }

  void _prepareForcedLyricFollow() {
    _pendingScrollRetries = 0;
    _userScrollHoldTimer?.cancel();
    _userScrollHoldTimer = null;
    _userScrollTracker.end();
    _stopScrollTicker();
    _postDragSkipPending = false;
    _pendingStaggerScroll = false;
    if (_scrollState == LyricScrollState.userDragging) {
      _scrollState = LyricScrollState.idle;
    }
  }

  void _staggerScrollTo(
    double targetOffset, {
    bool clearPendingStagger = true,
  }) {
    if (!scrollController.hasClients) return;
    if (clearPendingStagger) {
      _pendingStaggerScroll = false;
    }
    final from = scrollController.offset;
    final to = targetOffset.clamp(
      scrollController.position.minScrollExtent,
      scrollController.position.maxScrollExtent,
    );
    _jumpDeltaY = lyricStaggerJumpDeltaY(from: from, to: to);
    if (_jumpDeltaY != 0) {
      _jumpTriggerId++;
      final triggerId = _jumpTriggerId;
      setState(() {});
      _runProgrammaticScroll(() => scrollController.jumpTo(to));
      _userScrollHoldTimer?.cancel();
      _userScrollHoldTimer = null;
      _scrollTransition.jumpTo(to);
      _stopScrollTicker();
      _collapseDepartingBackgroundVocal();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_disposed || !mounted) return;
        if (_jumpTriggerId != triggerId || _jumpDeltaY == 0) return;
        setState(() => _jumpDeltaY = 0);
      });
    } else {
      _jumpDeltaY = 0;
      _collapseDepartingBackgroundVocal();
    }
  }

  /// 上面的行变高或变矮时，滚动跟着平移同样的距离，当前行停在原地。
  void _offsetScrollForLineHeightDelta(int lineIndex, double delta) {
    if (delta.abs() < 0.01 || !scrollController.hasClients) return;
    if (_scrollState == LyricScrollState.userDragging) return;
    if (lineIndex > _mainLine) return;
    final align = lineIndex == _mainLine
        ? widget.currentLineAlignment.clamp(0.0, 1.0)
        : 1.0;
    final applied = delta * align;
    if (applied.abs() < 0.01) return;
    final position = scrollController.position;
    if (!position.hasContentDimensions) return;
    final next = (scrollController.offset + applied)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    final actual = next - scrollController.offset;
    if (actual.abs() < 0.01) return;
    if (_scrollTransition.isActive) {
      _scrollTransition.shiftBy(actual);
    }
    _runProgrammaticScroll(
      () => scrollController.jumpTo(_snappedScrollOffset(next)),
    );
  }

  /// ValueTransition 驱动的丝滑滚动
  void _animateTo(double targetOffset, {Duration? duration}) {
    if (!scrollController.hasClients) return;
    final minExtent = scrollController.position.minScrollExtent;
    final maxExtent = scrollController.position.maxScrollExtent;
    final to = _snappedScrollOffset(targetOffset.clamp(minExtent, maxExtent));
    final from = scrollController.offset;
    final dist = (to - from).abs();
    final forceJump = duration != null && duration.inMilliseconds <= 16;
    final isAnimating = _scrollTransition.isActive;
    final animatingToSameTarget =
        isAnimating &&
        (to - _scrollTransition.target).abs() < lyricScrollSettlePx;
    if (shouldSnapLyricScroll(
      distancePx: dist,
      forceJump: forceJump,
      animatingToSameTarget: animatingToSameTarget,
      isAnimating: isAnimating,
    )) {
      _runProgrammaticScroll(() => scrollController.jumpTo(to));
      _scrollTransition.jumpTo(to);
      _stopScrollTicker();
      if (_scrollState == LyricScrollState.programScrolling) {
        _scrollState = LyricScrollState.idle;
      }
      _collapseDepartingBackgroundVocal();
      return;
    }
    if (!shouldRestartLyricScroll(
      animatingToSameTarget: animatingToSameTarget,
      forceJump: forceJump,
      isAnimating: isAnimating,
      distancePx: dist,
    )) {
      return;
    }

    _scrollTransition.begin = from;
    final style = context.read<LyricViewController>().renderConfig.staggerStyle;
    _scrollTransition.interpolator = style == LyricStaggerStyle.smooth
        ? lyricSmoothTransitionInterpolator
        : _sineOutInterpolator;
    _scrollTransition.duration =
        duration ??
        (style == LyricStaggerStyle.smooth
            ? lyricSmoothTransitionDuration
            : _scrollDurationForDistance(dist));
    _scrollTransition.start(to);
    _startScrollTicker();

    if (_scrollState != LyricScrollState.userDragging) {
      _scrollState = LyricScrollState.programScrolling;
    }
  }

  void _handleUserScrollPhase(LyricUserScrollPhase phase) {
    switch (phase) {
      case LyricUserScrollPhase.ignored:
        return;
      case LyricUserScrollPhase.started:
        _beginUserScrolling();
      case LyricUserScrollPhase.updated:
        _markActivity();
        _scheduleUserScrollRelease();
      case LyricUserScrollPhase.ended:
        _scheduleUserScrollRelease();
    }
  }

  void _beginUserScrolling() {
    _markActivity();
    if (_scrollState != LyricScrollState.userDragging) {
      _stopScrollTicker();
      _discardDepartingBackgroundVocal();
      setState(() {
        _scrollState = LyricScrollState.userDragging;
        _pendingStaggerScroll = false;
        _postDragSkipPending = true;
        _jumpDeltaY = 0;
        _jumpTriggerId++;
      });
    }
    // 手动滚动一开始就挂上兜底释放：漏掉一次结束通知也会自动解锁。
    _scheduleUserScrollRelease();
  }

  void _scheduleUserScrollRelease() {
    final renderConfig = context.read<LyricViewController>().renderConfig;
    final viewportStrategy = LyricViewportStrategy(
      leadingLines: renderConfig.viewportLeadingLines,
      trailingLines: renderConfig.viewportTrailingLines,
      overscanScreens: renderConfig.viewportOverscanScreens,
      userScrollHoldDuration: renderConfig.userScrollHoldDuration,
    );
    final holdDuration = renderConfig.staggerStyle == LyricStaggerStyle.spring
        ? const Duration(seconds: 3)
        : viewportStrategy.userScrollHoldDuration;
    _userScrollHoldTimer?.cancel();
    _userScrollHoldTimer = Timer(holdDuration, () {
      if (!mounted) return;
      _userScrollHoldTimer = null;
      // 滚动结束通知可能被漏掉，这里强制收尾，避免一直停在手动滚动、跟随再也不恢复。
      _userScrollTracker.end();
      if (_scrollState != LyricScrollState.userDragging) {
        _postDragSkipPending = false;
        return;
      }
      setState(() {
        _scrollState = LyricScrollState.idle;
        _pendingStaggerScroll = false;
        _postDragSkipPending = false;
      });
      _updateViewportRange(force: true);
      _scrollToCurrent();
    });
  }

  void _updateViewportRange({bool force = false}) {
    final renderConfig = context.read<LyricViewController>().renderConfig;
    final viewportStrategy = LyricViewportStrategy(
      leadingLines: renderConfig.viewportLeadingLines,
      trailingLines: renderConfig.viewportTrailingLines,
      overscanScreens: renderConfig.viewportOverscanScreens,
      userScrollHoldDuration: renderConfig.userScrollHoldDuration,
    );
    if (!force && !viewportStrategy.shouldRealign(_viewportRange, _mainLine)) {
      return;
    }
    _viewportRange = viewportStrategy.rangeForMainLine(
      mainLine: _mainLine,
      totalLines: widget.lyric.lines.length,
    );
  }

  void _scheduleScrollToLine(_LyricScrollRequest request) {
    if (_disposed || request.updateGeneration != _lyricLineUpdateGeneration) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || !mounted) return;
      _scrollToLine(request);
    });
    _ensureFrameScheduled();
  }

  void _scrollToCurrent([Duration? duration]) {
    _scrollToLine(
      _LyricScrollRequest(
        lineIndex: _mainLine,
        useStagger: _pendingStaggerScroll,
        duration: duration,
        updateGeneration: _lyricLineUpdateGeneration,
      ),
    );
  }

  void _scrollToLine(_LyricScrollRequest request) {
    if (_disposed || request.updateGeneration != _lyricLineUpdateGeneration) {
      return;
    }
    // 手动滚动状态只在不缺释放定时器时才算数，避免一次漏通知把跟随永久锁死。
    if (_scrollState == LyricScrollState.userDragging &&
        !_userScrollTracker.isActive &&
        _userScrollHoldTimer == null) {
      _scrollState = LyricScrollState.idle;
      _postDragSkipPending = false;
    }
    if (shouldIgnoreLyricFollowWhileUserScrolling(
      isUserDragging: _scrollState == LyricScrollState.userDragging,
    )) {
      return;
    }
    if (!scrollController.hasClients) {
      if (_pendingScrollRetries < _maxPendingScrollRetries) {
        _pendingScrollRetries++;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_disposed || !mounted) return;
          _scrollToLine(request);
        });
      }
      return;
    }
    _pendingScrollRetries = 0;

    _scrollState = LyricScrollState.programScrolling;

    final useStagger = request.useStagger && !_needsInitialScroll;
    final duration = _needsInitialScroll ? Duration.zero : request.duration;
    if (useStagger) {
      final staggerTarget =
          _staggerTargetOffset(request.lineIndex) ??
          _targetScrollOffsetFor(request.lineIndex);
      if (staggerTarget != null) {
        _staggerScrollTo(
          staggerTarget,
          clearPendingStagger: request.lineIndex == _mainLine,
        );
        _scrollState = LyricScrollState.idle;
        return;
      }
    }
    final targetContext = _lineKeys[request.lineIndex]?.currentContext;
    if (targetContext != null && targetContext.mounted) {
      RenderBox? targetObject;
      try {
        targetObject = targetContext.findRenderObject() as RenderBox?;
      } catch (_) {}
      if (targetObject != null &&
          targetObject.hasSize &&
          targetObject.size.height > 0) {
        final viewport = RenderAbstractViewport.of(targetObject);
        final revealed = viewport.getOffsetToReveal(
          targetObject,
          widget.currentLineAlignment,
        );
        _animateTo(revealed.offset, duration: duration);
        if (request.lineIndex == _mainLine) {
          _markInitialScrollFinished(
            requestedOffset: revealed.offset,
            targetHeight: targetObject.size.height,
          );
        }
        return;
      }
    }

    final cachedTarget = _targetScrollOffsetFor(request.lineIndex);
    if (cachedTarget != null) {
      _animateTo(cachedTarget, duration: duration);
      return;
    }

    if (_pendingScrollRetries < _maxPendingScrollRetries) {
      _pendingScrollRetries++;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_disposed || !mounted) return;
        if (_cachedOffsets == null && _cachedMaxWidth > 0) {
          _computeOffsets(_cachedMaxWidth);
        }
        _scrollToLine(request);
      });
    }
  }

  void _initLyricView() {
    _updateViewportRange(force: true);
  }

  void _seekToLyricLine(int i) {
    _discardPendingLyricLineUpdates();
    _pendingStaggerScroll = false;
    _jumpDeltaY = 0;
    _jumpTriggerId++;
    playbackService.seek(widget.lyric.lines[i].start.inMilliseconds / 1000);
    setState(() {
      _mainLine = i;
      _updateViewportRange(force: true);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed || !mounted) return;
      _scrollToCurrent();
    });
  }

  void _seekToLyricLineWithOriginalIndex(LyricLine line) {
    final originalIndex = widget.lyric.lines.indexOf(line);
    if (originalIndex >= 0) {
      _seekToLyricLine(originalIndex);
    }
  }

  double _lineGapSecondsFor(int lineIndex) {
    final lines = widget.lyric.lines;
    if (lineIndex <= 0 || lineIndex >= lines.length) return 0.0;
    var previousIndex = lineIndex - 1;
    while (previousIndex >= 0 && _isLineBlankFiltered(lines[previousIndex])) {
      previousIndex--;
    }
    if (previousIndex < 0) return 0.0;
    final current = lines[lineIndex];
    final previous = lines[previousIndex];
    return lyricGapSecondsForLine(
      lineStart: current.start,
      previousStart: previous.start,
      previousLength: previous.length,
    );
  }

  /// 判断一行是否已被 blankMetadataLines 清空（不需要渲染）
  bool _isLineBlankFiltered(LyricLine line) {
    if (line is SyncLyricLine) {
      return line.words.isEmpty && line.length <= const Duration(seconds: 3);
    } else if (line is LrcLine) {
      return line.isBlank &&
          (line.length <= const Duration(seconds: 3) ||
              line.start > Duration.zero);
    }
    return false;
  }

  int? _nearestRenderableLineIndex(
    int lineIndex, {
    bool preferForward = false,
  }) {
    final lines = widget.lyric.lines;
    if (lines.isEmpty) return null;
    final clamped = lineIndex.clamp(0, lines.length - 1).toInt();
    if (!_isLineBlankFiltered(lines[clamped])) return clamped;
    if (preferForward) {
      for (int i = clamped + 1; i < lines.length; i++) {
        if (!_isLineBlankFiltered(lines[i])) return i;
      }
      for (int i = clamped - 1; i >= 0; i--) {
        if (!_isLineBlankFiltered(lines[i])) return i;
      }
    } else {
      for (int i = clamped - 1; i >= 0; i--) {
        if (!_isLineBlankFiltered(lines[i])) return i;
      }
      for (int i = clamped + 1; i < lines.length; i++) {
        if (!_isLineBlankFiltered(lines[i])) return i;
      }
    }
    return null;
  }

  double? _highlightDeadlineForLine(int lineIndex) {
    // 只和歌词内容有关，换歌词时整体作废；行切换不再逐行往后扫。
    if (!identical(_highlightDeadlineLyric, widget.lyric)) {
      _highlightDeadlineLyric = widget.lyric;
      _highlightDeadlineCache.clear();
    }
    return _highlightDeadlineCache.putIfAbsent(
      lineIndex,
      () => lyricHighlightDeadlineMsForLine(
        widget.lyric,
        lineIndex,
      )?.toDouble(),
    );
  }

  Set<int> _renderableLineIndices(List<int> indices) {
    final lines = widget.lyric.lines;
    if (lines.isEmpty || indices.isEmpty) return const <int>{};
    return indices
        .where(
          (i) => i >= 0 && i < lines.length && !_isLineBlankFiltered(lines[i]),
        )
        .toSet();
  }

  double _lineHeightFor(int index) {
    final lineContext = _lineKeys[index]?.currentContext;
    final lineBox = lineContext != null && lineContext.mounted
        ? lineContext.findRenderObject() as RenderBox?
        : null;
    if (lineBox != null && lineBox.hasSize && lineBox.size.height > 0) {
      return lineBox.size.height;
    }
    final lineHeight =
        _cachedHeights != null && index >= 0 && index < _cachedHeights!.length
        ? _cachedHeights![index]
        : 96.0;
    return lineHeight;
  }

  double? _parallelLineHeightBudget() {
    final viewportHeight = _cachedViewportHeight > 0
        ? _cachedViewportHeight
        : scrollController.hasClients
        ? scrollController.position.viewportDimension
        : 0.0;
    if (viewportHeight <= 0) return null;
    final alignment = widget.currentLineAlignment.clamp(0.0, 1.0).toDouble();
    final availableBelow = viewportHeight * (1.0 - alignment);
    return availableBelow * 0.90;
  }

  int? _tailHighlightCatchUpLineFor(
    Set<int> candidates, {
    Set<int>? visibleCandidates,
  }) {
    if (candidates.length <= 1) return null;
    final heightBudget = _parallelLineHeightBudget();
    if (heightBudget == null) return null;

    final totalHeight = candidates.fold<double>(
      0.0,
      (total, index) => total + _lineHeightFor(index),
    );
    if (totalHeight <= heightBudget) return null;
    final tail = candidates.reduce(max);
    if (visibleCandidates == null || visibleCandidates.contains(tail)) {
      return tail;
    }
    return visibleCandidates.isEmpty ? null : visibleCandidates.reduce(max);
  }

  Set<int> _fitParallelLines(Set<int> candidates, Set<int> activeLines) {
    if (candidates.length <= 1) return candidates;
    final heightBudget = _parallelLineHeightBudget();
    if (heightBudget == null) return candidates;

    final sorted = candidates.toList()..sort();
    final totalHeight = sorted.fold<double>(
      0.0,
      (total, index) => total + _lineHeightFor(index),
    );
    if (totalHeight <= heightBudget) return candidates;

    final activeCandidates = activeLines.where(candidates.contains).toSet();
    final anchor = activeCandidates.isEmpty
        ? sorted.last
        : activeCandidates.reduce(max);
    final selected = <int>{};
    var usedHeight = 0.0;

    final priority = sorted.toList()
      ..sort((a, b) {
        if (a == anchor) return -1;
        if (b == anchor) return 1;
        final aActive = activeCandidates.contains(a);
        final bActive = activeCandidates.contains(b);
        if (aActive != bActive) return aActive ? -1 : 1;
        final distance = (a - anchor).abs().compareTo((b - anchor).abs());
        return distance != 0 ? distance : a.compareTo(b);
      });
    for (final index in priority) {
      final lineHeight = _lineHeightFor(index);
      if (selected.isNotEmpty && usedHeight + lineHeight > heightBudget) {
        continue;
      }
      selected.add(index);
      usedHeight += lineHeight;
    }
    if (selected.isEmpty) selected.add(anchor);
    return selected;
  }

  ({
    int primaryIndex,
    Set<int> groupLines,
    Set<int> mainActiveLines,
    Set<int> backgroundActiveLines,
    Set<int> activeLines,
    int? tailCatchUpLine,
  })
  _displayLineUpdate(LyricLineUpdate update) {
    final lines = widget.lyric.lines;
    final positionMs =
        update.positionMs?.toDouble() ??
        lyricTimelineMsDouble(playbackService.position);
    final layoutLines = _renderableLineIndices(update.layoutIndices);
    final mainActiveLines = _renderableLineIndices(update.mainActiveIndices);
    final backgroundActiveLines = _renderableLineIndices(
      update.backgroundActiveIndices,
    );
    final activeLines = <int>{...mainActiveLines, ...backgroundActiveLines};
    final groupCandidates = layoutLines;
    final groupLines = update.usesAuthoredTiming
        ? groupCandidates
        : _fitParallelLines(groupCandidates, mainActiveLines);
    final primaryIndex = lyricDisplayPrimaryIndex(
      fallbackPrimaryIndex: update.primaryIndex,
      lineCount: lines.length,
      groupedLines: groupLines,
    );
    if (update.usesAuthoredTiming) {
      return (
        primaryIndex: primaryIndex,
        groupLines: groupLines,
        mainActiveLines: mainActiveLines,
        backgroundActiveLines: backgroundActiveLines,
        activeLines: activeLines,
        tailCatchUpLine: null,
      );
    }
    var tailCatchUp = _tailHighlightCatchUpLineFor(
      groupCandidates,
      visibleCandidates: groupLines,
    );
    if (tailCatchUp == null && groupLines.length > 1) {
      final nextTriggerMs = _nextNonGroupLineTriggerMs(lines, groupCandidates);
      if (nextTriggerMs != null && positionMs >= nextTriggerMs) {
        tailCatchUp = groupLines.reduce(max);
      }
    }
    return (
      primaryIndex: primaryIndex,
      groupLines: groupLines,
      mainActiveLines: mainActiveLines,
      backgroundActiveLines: backgroundActiveLines,
      activeLines: activeLines,
      tailCatchUpLine: tailCatchUp,
    );
  }

  double? _nextNonGroupLineTriggerMs(
    List<LyricLine> lines,
    Set<int> groupLines,
  ) {
    final lastIndex = groupLines.reduce(max);
    for (var i = lastIndex + 1; i < lines.length; i++) {
      if (_isLineBlankFiltered(lines[i])) continue;
      final line = lines[i];
      if (line is SyncLyricLine && line.words.isNotEmpty) {
        return (line.words.first.start.inMilliseconds - lyricWordPreSwitchMs)
            .toDouble();
      }
      return line.start.inMilliseconds.toDouble();
    }
    return null;
  }

  void _syncToPlaybackPosition({Duration? duration, bool forceScroll = true}) {
    if (_disposed || !mounted) return;
    final update = lyricService.lineUpdateForLyric(
      widget.lyric,
      playbackService.position,
    );
    if (update == null) {
      if (forceScroll) _discardPendingLyricLineUpdates();
      lyricService.forceEmitCurrentLine();
      return;
    }
    if (forceScroll && update.usesAuthoredTiming) {
      _discardPendingLyricLineUpdates();
    }
    if (shouldEnqueuePlayingLyricResync(
      forceScroll: forceScroll,
      needsInitialScroll: _needsInitialScroll,
      isPlaying: playbackService.playerState == PlayerState.playing,
    )) {
      _enqueueLyricLineUpdate(update);
      return;
    }
    final resyncIndex =
        _nearestRenderableLineIndex(
          _displayLineUpdate(update).primaryIndex,
          preferForward: forceScroll || _needsInitialScroll,
        ) ??
        _mainLine;
    if (shouldDiscardQueuedLyricUpdatesForResync(
      forceScroll: forceScroll,
      currentIndex: _mainLine,
      resyncIndex: resyncIndex,
    )) {
      _discardPendingLyricLineUpdates();
    } else if (_hasPendingLyricLineUpdates) {
      return;
    }
    _applyLyricLineUpdate(update, forceScroll: forceScroll, duration: duration);
  }

  void _startPositionResyncWindow() {
    if (!shouldRunLyricPositionResyncTimer(
      windowFramesEnabled: _windowTickersEnabled,
      disposed: _disposed,
    )) {
      return;
    }
    _positionResyncTimer ??= Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => _resyncFromPositionTick(playbackService.position),
    );
    _positionResyncStopTimer?.cancel();
    _positionResyncStopTimer = Timer(const Duration(seconds: 4), () {
      _positionResyncTimer?.cancel();
      _positionResyncTimer = null;
      _positionResyncStopTimer = null;
      if (_needsInitialScroll &&
          mounted &&
          !_disposed &&
          _positionResyncExtensionCount < _maxPositionResyncExtensions) {
        _positionResyncExtensionCount++;
        _startPositionResyncWindow();
      }
    });
  }

  void _stopPositionResyncWindow() {
    _positionResyncTimer?.cancel();
    _positionResyncTimer = null;
    _positionResyncStopTimer?.cancel();
    _positionResyncStopTimer = null;
  }

  void _resyncFromPositionTick(double position) {
    if (!shouldAcceptLyricUiUpdate(
      windowFramesEnabled: _windowTickersEnabled,
    )) {
      return;
    }
    if (_disposed || !mounted) return;
    if (_hasPendingLyricLineUpdates) {
      if (_needsInitialScroll &&
          !shouldIgnoreLyricFollowWhileUserScrolling(
            isUserDragging: _scrollState == LyricScrollState.userDragging,
          )) {
        _scrollToCurrent(Duration.zero);
      }
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _lastPositionResyncMs < 200) return;
    _lastPositionResyncMs = nowMs;
    final preferUpcoming = _needsInitialScroll;
    final update = lyricService.lineUpdateForLyric(widget.lyric, position);
    if (update == null) return;
    final displayUpdate = _displayLineUpdate(update);
    final nextMainLine = _nearestRenderableLineIndex(
      displayUpdate.primaryIndex,
      preferForward: preferUpcoming,
    );
    if (nextMainLine == null) return;
    final positionMs = lyricTimelineMsDouble(position);
    final positionChanged = (_displayPositionMs - positionMs).abs() > 0.5;
    if (nextMainLine == _mainLine &&
        setEquals(_parallelGroupLines, displayUpdate.groupLines) &&
        setEquals(_mainActiveLyricLines, displayUpdate.mainActiveLines) &&
        setEquals(
          _backgroundActiveLyricLines,
          displayUpdate.backgroundActiveLines,
        ) &&
        setEquals(_activeLyricLines, displayUpdate.activeLines) &&
        _tailHighlightCatchUpLine == displayUpdate.tailCatchUpLine &&
        (playbackService.playerState == PlayerState.playing ||
            !positionChanged)) {
      if (_needsInitialScroll &&
          !shouldIgnoreLyricFollowWhileUserScrolling(
            isUserDragging: _scrollState == LyricScrollState.userDragging,
          )) {
        _scrollToCurrent(Duration.zero);
      }
      return;
    }
    if (_needsInitialScroll) {
      if (shouldIgnoreLyricFollowWhileUserScrolling(
        isUserDragging: _scrollState == LyricScrollState.userDragging,
      )) {
        return;
      }
      _syncToPlaybackPosition(duration: Duration.zero, forceScroll: true);
      return;
    }
    if (!shouldApplyPlaybackLyricResync(
      currentIndex: _mainLine,
      resyncIndex: nextMainLine,
      isPlaying: playbackService.playerState == PlayerState.playing,
      usesAuthoredTiming: update.usesAuthoredTiming,
    )) {
      return;
    }
    _enqueueLyricLineUpdate(update);
  }

  void _applyLyricLineUpdate(
    LyricLineUpdate update, {
    bool forceScroll = false,
    Duration? duration,
  }) {
    if (_disposed || !mounted) return;
    var resetVoiceLayout = forceScroll;
    if (update.sourceLyric != null &&
        !identical(update.sourceLyric, widget.lyric)) {
      return;
    }
    if (update.usesAuthoredTiming && update.generation != null) {
      if (_lastTtmlGeneration != null &&
          update.generation! < _lastTtmlGeneration!) {
        return;
      }
      if (update.generation != _lastTtmlGeneration) {
        resetVoiceLayout = true;
        _discardDepartingBackgroundVocal();
      }
      _lastTtmlGeneration = update.generation;
    }
    if (forceScroll) _discardDepartingBackgroundVocal();
    final lines = widget.lyric.lines;
    if (lines.isEmpty) return;

    final positionMs =
        update.positionMs?.toDouble() ??
        lyricTimelineMsDouble(playbackService.position);
    final displayUpdate = _displayLineUpdate(update);
    final positionChanged = (_displayPositionMs - positionMs).abs() > 0.5;
    final nextGroupLines = displayUpdate.groupLines;
    final nextMainActiveLines = displayUpdate.mainActiveLines;
    final nextBackgroundActiveLines = displayUpdate.backgroundActiveLines;
    final nextActiveLines = displayUpdate.activeLines;
    final nextTailHighlightCatchUpLine = displayUpdate.tailCatchUpLine;
    final nextMainLine = displayUpdate.primaryIndex;
    final preferForward = forceScroll || _needsInitialScroll;
    final renderableMainLine = _nearestRenderableLineIndex(
      nextMainLine,
      preferForward: preferForward,
    );
    if (renderableMainLine == null) return;
    if (renderableMainLine == _mainLine &&
        setEquals(_parallelGroupLines, nextGroupLines) &&
        setEquals(_mainActiveLyricLines, nextMainActiveLines) &&
        setEquals(_backgroundActiveLyricLines, nextBackgroundActiveLines) &&
        setEquals(_activeLyricLines, nextActiveLines) &&
        _tailHighlightCatchUpLine == nextTailHighlightCatchUpLine) {
      if (resetVoiceLayout ||
          positionChanged &&
              (_needsInitialScroll ||
                  playbackService.playerState != PlayerState.playing)) {
        setState(() {
          _displayPositionMs = positionMs;
        });
      }
      if (forceScroll || _needsInitialScroll) {
        if (forceScroll) {
          _prepareForcedLyricFollow();
        }
        _scheduleScrollToLine(
          _LyricScrollRequest(
            lineIndex: renderableMainLine,
            useStagger: false,
            duration: duration,
            updateGeneration: _lyricLineUpdateGeneration,
          ),
        );
      }
      return;
    }
    final previousMainLine = _mainLine;
    final mainLineChanged = previousMainLine != renderableMainLine;
    bool hasBackgroundVocal(int index) {
      final line = lines[index];
      return line is SyncLyricLine && lyricLineHasBackgroundVocal(line);
    }

    final leftGroupBg = _parallelGroupLines
        .difference(nextGroupLines)
        .where(hasBackgroundVocal);
    final crowdedBg = update.usesAuthoredTiming
        ? lyricBackgroundLinesToEvict(
            groupLines: nextGroupLines,
            mainActiveLines: nextMainActiveLines,
            backgroundLines: {
              for (final index in nextGroupLines)
                if (hasBackgroundVocal(index)) index,
            },
            lineHeight: _lineHeightFor,
            heightBudget: _parallelLineHeightBudget(),
          )
        : const <int>{};
    final nextDepartingBackgroundVocalLines = resetVoiceLayout
        ? <int>{}
        : <int>{
            ..._departingBackgroundVocalLines.where(
              (index) => lyricBackgroundExitStillDeparting(
                exitElapsedMs: _backgroundExitElapsedMs(index),
                inGroup: nextGroupLines.contains(index),
              ),
            ),
            ...leftGroupBg,
            ...crowdedBg,
          };
    final startBackgroundVocalExit = !setEquals(
      _departingBackgroundVocalLines,
      nextDepartingBackgroundVocalLines,
    );
    if (startBackgroundVocalExit) {
      _prepareBackgroundExitValues(nextDepartingBackgroundVocalLines);
    }

    final renderConfig = context.read<LyricViewController>().renderConfig;
    final shouldStagger = canStartLyricStagger(
      enabled:
          !forceScroll &&
          renderConfig.enableStaggeredAnimation &&
          renderConfig.staggerStyle == LyricStaggerStyle.spring,
      previousIndex: _mainLine,
      nextIndex: renderableMainLine,
      isUserDragging: _scrollState == LyricScrollState.userDragging,
      skipNextAfterDrag: _postDragSkipPending,
    );
    if (shouldStagger) {
      _staggerFromIndex = previousMainLine;
      _staggerVisibleStartIndex = _firstVisibleLineIndex();
    }
    final viewportStrategy = LyricViewportStrategy(
      leadingLines: renderConfig.viewportLeadingLines,
      trailingLines: renderConfig.viewportTrailingLines,
      overscanScreens: renderConfig.viewportOverscanScreens,
      userScrollHoldDuration: renderConfig.userScrollHoldDuration,
    );
    final followDecision = viewportStrategy.followDecision(
      currentRange: _viewportRange,
      nextMainLine: renderableMainLine,
      totalLines: lines.length,
    );
    final shouldScroll = shouldFollowLyricLineScroll(
      forceScroll: forceScroll,
      needsInitialScroll: _needsInitialScroll,
      mainLineChanged: mainLineChanged,
    );
    _pendingStaggerScroll = shouldScroll && shouldStagger;

    if (forceScroll) {
      _prepareForcedLyricFollow();
    }

    setState(() {
      _mainLine = renderableMainLine;
      _displayPositionMs = positionMs;
      _sharedLyricPositionMs.value = positionMs.toDouble();
      _departingBackgroundVocalLines
        ..clear()
        ..addAll(nextDepartingBackgroundVocalLines);
      _parallelGroupLines
        ..clear()
        ..addAll(nextGroupLines);
      _mainActiveLyricLines
        ..clear()
        ..addAll(nextMainActiveLines);
      _backgroundActiveLyricLines
        ..clear()
        ..addAll(nextBackgroundActiveLines);
      _activeLyricLines
        ..clear()
        ..addAll(nextActiveLines);
      _tailHighlightCatchUpLine = nextTailHighlightCatchUpLine;
      _pruneLineKeys();
      _viewportRange = forceScroll
          ? viewportStrategy.rangeForMainLine(
              mainLine: renderableMainLine,
              totalLines: lines.length,
            )
          : followDecision.nextRange;
      if (forceScroll && _scrollState == LyricScrollState.userDragging) {
        _scrollState = LyricScrollState.idle;
      }
    });
    // 停车期间行切换也要把位置驱动拉起来，否则新句的逐字高亮不会走。
    _syncSharedLyricTicker();

    if (startBackgroundVocalExit && _departingBackgroundVocalLines.isNotEmpty) {
      _collapseDepartingBackgroundVocal();
    }

    if (shouldScroll) {
      _scheduleScrollToLine(
        _LyricScrollRequest(
          lineIndex: renderableMainLine,
          useStagger: shouldStagger,
          duration: duration,
          updateGeneration: _lyricLineUpdateGeneration,
        ),
      );
    } else {
      _pendingStaggerScroll = false;
    }
  }

  void _updateNextLyricLine(LyricLineUpdate update) {
    if (_disposed || !mounted) return;
    if (widget.lyric.lines.isEmpty ||
        update.primaryIndex < 0 ||
        update.primaryIndex >= widget.lyric.lines.length) {
      _syncToPlaybackPosition(forceScroll: false);
      return;
    }
    // 播放中的回退行只可能来自用户拖动进度条，防抖队列会把它丢弃，
    // 这里直接强制定位回目标行。
    if (playbackService.playerState == PlayerState.playing &&
        update.primaryIndex < _mainLine) {
      _queuePlaybackResync(forceScroll: true);
      return;
    }
    _enqueueLyricLineUpdate(update);
  }

  @override
  Widget build(BuildContext context) {
    PerfProbe.countBuild('LyricScrollView');
    final renderConfig = context.watch<LyricViewController>().renderConfig;
    final viewportStrategy = LyricViewportStrategy(
      leadingLines: renderConfig.viewportLeadingLines,
      trailingLines: renderConfig.viewportTrailingLines,
      overscanScreens: renderConfig.viewportOverscanScreens,
      userScrollHoldDuration: renderConfig.userScrollHoldDuration,
    );
    final usesAuthoredTiming = widget.lyric is Ttml;
    final freezeParallelGroup =
        !usesAuthoredTiming && _parallelGroupLines.length > 1;
    final lyricFontFamily = context
        .watch<ThemeProvider>()
        .resolvedLyricFontFamily;
    // 错峰配置每帧都要用，提到 build 顶部，行内不再重复读 provider。
    final staggerEnabled = renderConfig.enableStaggeredAnimation;
    final staggerStyle = renderConfig.staggerStyle;
    return LayoutBuilder(
      builder: (context, constraints) {
        final annotationVisibilityChanged =
            _cachedRenderConfig?.showTranslation !=
                renderConfig.showTranslation ||
            _cachedRenderConfig?.showRoman != renderConfig.showRoman;
        final needsOffsets =
            _cachedOffsets == null ||
            constraints.maxWidth != _cachedMaxWidth ||
            _cachedLyricFontFamily != lyricFontFamily ||
            annotationVisibilityChanged;
        if (needsOffsets) {
          _cachedMaxWidth = constraints.maxWidth;
          _cachedLyricFontFamily = lyricFontFamily;
          _cachedRenderConfig = renderConfig;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (_disposed || !mounted) return;
            _computeOffsets(constraints.maxWidth);
          });
          // 宽度变化会重算折行和行高，当前句的偏移跟着变；等尺寸稳定后回锚。
          // 第一次布局（offsets 还是 null）交给初始滚动，不在这里抢。
          if (_cachedOffsets != null) {
            _scheduleViewportAnchor();
          }
        }

        final viewportHeight = constraints.maxHeight;
        final viewportHeightChanged =
            viewportHeight.isFinite &&
            viewportHeight > 0 &&
            (viewportHeight - _cachedViewportHeight).abs() > 0.5;
        if (viewportHeightChanged) {
          _cachedViewportHeight = viewportHeight;
          _scheduleViewportAnchor();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (_disposed || !mounted) return;
            _syncToPlaybackPosition(
              duration: Duration.zero,
              forceScroll: shouldForceLyricScrollForViewportChange(
                needsInitialScroll: _needsInitialScroll,
              ),
            );
          });
        }
        final extraTopPadding = lyricListTopPadding(
          viewportHeight: viewportHeight,
          centerVertically: widget.centerVertically,
          enableEdgeSpacer: widget.enableEdgeSpacer,
          alignment: widget.currentLineAlignment,
        );
        final extraBottomPadding = lyricListBottomPadding(
          viewportHeight: viewportHeight,
          centerVertically: widget.centerVertically,
          enableEdgeSpacer: widget.enableEdgeSpacer,
          alignment: widget.currentLineAlignment,
        );
        final userIsDragging = _scrollState == LyricScrollState.userDragging;
        // 行内容宽度：视口宽减去行左右内边距，直接传给行，行内不再套 LayoutBuilder。
        final lineWidth = constraints.maxWidth - transitionTileMargin * 2;
        return Stack(
          clipBehavior: Clip.none,
          children: [
            KeyedSubtree(
              key: const ValueKey('lyric_list_view'),
              child: Container(
                color: Colors.transparent,
                child: NotificationListener<ScrollNotification>(
                  onNotification: (notification) {
                    if (_programmaticScrollDepth > 0) return false;
                    if (notification is ScrollStartNotification &&
                        notification.dragDetails != null) {
                      _handleUserScrollPhase(_userScrollTracker.start());
                    } else if (notification is ScrollUpdateNotification &&
                        notification.dragDetails != null) {
                      _handleUserScrollPhase(_userScrollTracker.update());
                    } else if (notification is UserScrollNotification) {
                      _handleUserScrollPhase(
                        lyricPhaseForUserScrollNotification(
                          tracker: _userScrollTracker,
                          idle: notification.direction == ScrollDirection.idle,
                        ),
                      );
                    } else if (notification is ScrollEndNotification) {
                      _handleUserScrollPhase(_userScrollTracker.end());
                    }
                    return false;
                  },
                  child: _LyricEdgeMask(
                    enabled: PerfLayers.mask,
                    shaderCallback: (Rect bounds) => _lyricMaskShader(
                      bounds,
                      enableBlur: renderConfig.enableBlur,
                    ),
                    blendMode: BlendMode.dstIn,
                    child: ListView.builder(
                      key: const ValueKey('lyric_list_view_inner'),
                      controller: scrollController,
                      addAutomaticKeepAlives: true, // 改为 true，保持 Widget 状态
                      // 每行单独成层：只有正在唱的那行每帧重画，其它行由引擎复用。
                      addRepaintBoundaries: true,
                      scrollCacheExtent: ScrollCacheExtent.pixels(
                        viewportStrategy.cacheExtent(constraints.maxHeight),
                      ),
                      padding: EdgeInsets.only(
                        top: _snappedScrollOffset(extraTopPadding),
                        bottom: _snappedScrollOffset(extraBottomPadding),
                      ),
                      itemCount: widget.lyric.lines.length,
                      itemBuilder: (context, i) {
                        final line = widget.lyric.lines[i];

                        // 空白行/元数据行：不渲染（已被 blankMetadataLines 清空）
                        if (_isLineBlankFiltered(line)) {
                          return const SizedBox.shrink();
                        }

                        final signedDist = i - _mainLine;
                        final dist = signedDist.abs();
                        final isGroupLine = _parallelGroupLines.contains(i);
                        final isMainActiveLine = _mainActiveLyricLines.contains(
                          i,
                        );
                        final isBackgroundActiveLine =
                            _backgroundActiveLyricLines.contains(i);
                        final isActiveLine =
                            isMainActiveLine || isBackgroundActiveLine;
                        final usesSharedLyricPosition = usesAuthoredTiming
                            ? isActiveLine
                            : i == _mainLine &&
                                  line is SyncLyricLine &&
                                  line.words.isNotEmpty;
                        final highlightDeadlineMs = _highlightDeadlineForLine(
                          i,
                        );
                        final opacity = dist == 0 || isGroupLine || isActiveLine
                            ? 1.0
                            : _distanceOpacity(dist);
                        final staggerDelay = !staggerEnabled
                            ? Duration.zero
                            : staggerStyle == LyricStaggerStyle.spring
                            ? lyricSpringItemDelay(
                                itemIndex: i,
                                visibleStartIndex: _staggerVisibleStartIndex,
                              )
                            : _smoothStaggerDelay(dist);
                        Widget lineWidget = SizedBox(
                          key: _keyForLine(i),
                          child: LyricsLineWidget(
                            key: ValueKey(
                              'lyric_line_${identityHashCode(widget.lyric)}_$i',
                            ),
                            line: line,
                            opacity: opacity,
                            lineWidth: lineWidth,
                            distance: lyricLineVisualDistance(
                              index: i,
                              mainLine: _mainLine,
                              parallelGroupLines: _parallelGroupLines,
                            ),
                            positionMs: _displayPositionMs,
                            positionListenable: usesSharedLyricPosition
                                ? _sharedLyricPositionMs
                                : null,
                            isHighlightActive: usesAuthoredTiming
                                ? isGroupLine
                                : isGroupLine || isMainActiveLine,
                            isMainVocalActive: usesAuthoredTiming
                                ? isMainActiveLine
                                : null,
                            isBackgroundActive: isBackgroundActiveLine,
                            usesAuthoredTiming: usesAuthoredTiming,
                            isBackgroundVisible: usesAuthoredTiming
                                ? isGroupLine
                                : null,
                            accelerateTailHighlight:
                                i == _tailHighlightCatchUpLine,
                            staggerDelay: staggerDelay,
                            lineGapSeconds: _lineGapSecondsFor(i),
                            jumpTriggerId: _jumpTriggerId,
                            jumpDeltaY: _jumpDeltaY,
                            isUserScrolling: userIsDragging,
                            freezeHeight: freezeParallelGroup && isGroupLine,
                            reserveBackgroundVocalHeight:
                                lyricLineHasBackgroundVocal(line),
                            highlightDeadlineMs: highlightDeadlineMs,
                            backgroundVocalVisibilityListenable:
                                _backgroundExitValues[i],
                            onTap: widget.enableSeekOnTap
                                ? () => _seekToLyricLineWithOriginalIndex(line)
                                : null,
                            onSeekCollapseHeightDelta: (delta) =>
                                _offsetScrollForLineHeightDelta(i, delta),
                          ),
                        );
                        return lineWidget;
                      },
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _discardPendingLyricLineUpdates();
    if (_cachedOffsets != null &&
        _cachedHeights != null &&
        _cachedBackgroundVocalHeights != null &&
        _cachedMaxWidth > 0 &&
        _cachedViewportHeight > 0) {
      final cacheKey = _LyricOffsetCacheKey(
        lyric: widget.lyric,
        widthPx: _cachedMaxWidth.round(),
        config: LyricViewController.instance.renderConfig,
        fontFamily: ThemeProvider.instance.resolvedLyricFontFamily,
      );
      final cached = _offsetCache[cacheKey];
      if (cached != null) {
        cached.viewportHeight = _cachedViewportHeight;
      }
    }
    _stopScrollTicker();
    _sharedLyricPositionTicker?.dispose();
    _sharedLyricPositionTicker = null;
    _lineKeys.clear();
    _ensureVisibleTimer?.cancel();
    _userScrollHoldTimer?.cancel();
    _sizeChangeTimer?.cancel();
    _playbackResyncTimer?.cancel();
    _idleCleanupTimer?.cancel(); // 取消空闲检测
    _discardDepartingBackgroundVocal();
    _backgroundVocalExitController.dispose();
    _lyricViewController?.removeListener(_scheduleEnsureCurrentVisible);
    routeVisibilityObserver.unsubscribe(this);
    playbackService.nowPlayingNotifier.removeListener(_contentResyncListener);
    playbackService.positionSyncNotifier.removeListener(
      _positionResyncListener,
    );
    playbackService.playerStateNotifier.removeListener(_syncSharedLyricTicker);
    lyricService.removeListener(_contentResyncListener);
    LyricManualOffset.instance.removeListener(_onManualOffset);
    WindowRenderGate.instance.framesEnabled.removeListener(
      _onWindowFramesEnabled,
    );
    WindowRenderGate.instance.backgroundIdle.removeListener(
      _onWindowFramesEnabled,
    );
    lyricLineStreamSubscription.cancel();
    _stopSharedLyricTimer();
    _sharedLyricPositionMs.dispose();
    _stopPositionResyncWindow();
    scrollController.dispose();

    // 清空 TextPainter 对象池，释放内存
    LyricsLinePainter.clearPool();
    LyricsLineWidget.clearBlurFilterCache();
    super.dispose();
  }
}

/// 每行逐字特效的合并词表与中位时长：换歌词才失效，逐帧查表不再现拼列表。
class _LineEffectTiming {
  const _LineEffectTiming(this.line, this.words, this.medianDuration);

  final SyncLyricLine line;
  final List<SyncLyricWord> words;
  final Duration medianDuration;
}

/// 歌词区上下边缘渐隐遮罩。
///
/// 排查开关：`PerfLayers.mask` 关闭时直接返回子树，用来量 ShaderMask 的
/// `dstIn` 整层 saveLayer 每帧吃掉多少时间（只改渐隐层的去留，不动别的）。
class _LyricEdgeMask extends StatelessWidget {
  const _LyricEdgeMask({
    required this.enabled,
    required this.shaderCallback,
    required this.blendMode,
    required this.child,
  });

  final bool enabled;
  final ShaderCallback shaderCallback;
  final BlendMode blendMode;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    return ShaderMask(
      shaderCallback: shaderCallback,
      blendMode: blendMode,
      child: child,
    );
  }
}
