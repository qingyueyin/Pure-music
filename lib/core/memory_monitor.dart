import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';
import 'package:pure_music/core/cache.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/core/window_frame_probe.dart';
import 'package:pure_music/core/window_render_gate.dart';
import 'package:pure_music/library/audio_library.dart';
import 'package:pure_music/native/bass/bass_player.dart';
import 'package:pure_music/page/now_playing_page/component/lyrics_line_painter.dart';
import 'package:pure_music/page/now_playing_page/component/lyrics_line_widget.dart';
import 'package:pure_music/play_service/play_service.dart';
import 'package:win32/win32.dart' as win32;
import 'package:window_manager/window_manager.dart';

/// 托盘整段时间都保持工作集上限。窗口打开后才放开。
bool traySessionKeepsWorkingSetCap({required bool trayResident}) =>
    trayResident;

/// 托盘上限还按着的时候，后续清理不能用「清空工作集配额」把它冲掉。
bool followUpTrimMayDropWorkingSetCap({required bool trayClampHeld}) =>
    !trayClampHeld;

typedef _SetProcessWorkingSetSizeNative =
    ffi.Int32 Function(ffi.IntPtr, ffi.IntPtr, ffi.IntPtr);
typedef _SetProcessWorkingSetSizeDart = int Function(int, int, int);

/// 定时看 RSS，只回收冷封面；窗口不可见时不按 RSS 瘦身。
/// 最小化/托盘前 5 分钟保持热状态，只清缓存；超过后才深度清理并换出工作集。
/// 失焦 30 秒且被前台窗口完全挡住时只清缓存，不换出工作集，回来能立刻重绘。
class MemoryMonitorService {
  static final instance = MemoryMonitorService._();
  MemoryMonitorService._() {
    // 门闩回到可见也算一次恢复，用来丢弃看门狗里过期的 await 结果。
    WindowRenderGate.instance.framesEnabled.addListener(
      _onFramesEnabledChanged,
    );
  }

  Timer? _timer;
  Timer? _settleTrimTimer;
  Timer? _settleTrimFollowUpTimer;
  Timer? _hiddenTrimTimer;
  Timer? _hiddenWatchdogTimer;
  Timer? _hiddenDeepCleanTimer;
  Timer? _backgroundIdleRestoreTimer;
  Timer? _backgroundIdleDeepCleanTimer;
  Timer? _backgroundIdleTrimTimer;
  bool _hiddenWatchdogBusy = false;
  int _hiddenTrimTicks = 0;
  int _hiddenEpoch = 0;
  /// 最小化后的深度清理只装一次；看门狗每 5 秒复查，不能反复重置 5 分钟倒计时。
  bool _minimizedTrimArmed = false;
  DateTime? _lastTrimLogAt;
  DateTime? _lastTrimWarnAt;
  DateTime? _lastDetailLogAt;
  DateTime? _lastWorkingSetTrimAt;

  /// 头段快速换出的次数，以及掉幅低于多少就认为页立刻被拉回。
  static const _hiddenFastTrimTicks = 8;
  static const _minTrimDropBytes = 10 * 1024 * 1024;

  /// 短时间最小化保持热状态，超过这个时长才深度清理并换出工作集。
  static const _hiddenDeepCleanDelay = Duration(minutes: 5);

  /// 省内存模式：隐藏（最小化/托盘/被挡住）1 分钟就清理，比普通模式激进。
  static const _aggressiveDeepCleanDelay = Duration(minutes: 1);
  Listenable? _hiddenNowPlaying;
  String? _hiddenSongPath;
  DateTime? _lastTier1CleanupAt;
  DateTime? _lastTier2CleanupAt;
  DateTime? _lastTier3CleanupAt;
  DateTime? _lastPlayingLightCleanupAt;

  static ffi.DynamicLibrary? _kernel32;
  static _SetProcessWorkingSetSizeDart? _setProcessWorkingSetSize;

  /// 把工作集页换出到备用列表。只动内存页，不碰音频缓冲，也不丢缓存数据。
  /// 返回本次 RSS 掉幅（字节）；换出失败返回 -1。
  int _trimWorkingSet() {
    final watch = Stopwatch()..start();
    try {
      _kernel32 ??= ffi.DynamicLibrary.open('kernel32.dll');
      _setProcessWorkingSetSize ??= _kernel32!
          .lookupFunction<
            _SetProcessWorkingSetSizeNative,
            _SetProcessWorkingSetSizeDart
          >('SetProcessWorkingSetSize');
      final before = ProcessInfo.currentRss;
      // 传 -1/-1 等于 EmptyWorkingSet。
      final ok = _setProcessWorkingSetSize!(-1, -1, -1);
      final after = ProcessInfo.currentRss;
      watch.stop();
      if (ok != 0) _lastWorkingSetTrimAt = DateTime.now();
      _logTrim(ok, before, after, watch.elapsedMilliseconds);
      return ok == 0 ? -1 : before - after;
    } catch (e) {
      watch.stop();
      _setProcessWorkingSetSize = null;
      _logTrimWarn('trim failed: $e');
      return -1;
    }
  }

  /// 距离上一次工作集换出过了多久；-1 表示这次运行还没换出过。
  /// 恢复日志用它判断「慢」是不是因为页面刚被换出、要从备用列表/页面文件拉回来。
  int get msSinceWorkingSetTrim {
    final at = _lastWorkingSetTrimAt;
    if (at == null) return -1;
    return DateTime.now().difference(at).inMilliseconds;
  }

  /// 系统可用物理内存低于 1.5GB 才算紧张。
  /// 工作集换出只是把页挪到备用列表，提交内存并没有减少；不紧张时换出纯亏——
  /// 用户切回来要把几百 MB 页重新拉进工作集，恢复就慢。真正紧张时再做。
  bool _systemMemoryIsTight() {
    const tightBytes = 1536 * 1024 * 1024;
    final status = calloc<win32.MEMORYSTATUSEX>();
    try {
      status.ref.dwLength = ffi.sizeOf<win32.MEMORYSTATUSEX>();
      if (win32.GlobalMemoryStatusEx(status) == 0) return false;
      return status.ref.ullAvailPhys < tightBytes;
    } catch (_) {
      return false;
    } finally {
      calloc.free(status);
    }
  }

  /// 换出后立刻回读 RSS。成功路径 30 秒最多一条；失败必须留痕。
  void _logTrim(int ok, int before, int after, int elapsedMs) {
    final now = DateTime.now();
    final last = _lastTrimLogAt;
    if (ok != 0 &&
        last != null &&
        now.difference(last) < const Duration(seconds: 30)) {
      return;
    }
    _lastTrimLogAt = now;
    const mb = 1024 * 1024;
    log.memory.info(
      'legacy',
      '[mem] trim ok=$ok rss ${before ~/ mb}→${after ~/ mb}MB ${elapsedMs}ms',
    );
  }

  /// 换出失败、看门狗异常各留一条，30 秒节流。
  void _logTrimWarn(String message) {
    final now = DateTime.now();
    final last = _lastTrimWarnAt;
    if (last != null && now.difference(last) < const Duration(seconds: 30)) {
      return;
    }
    _lastTrimWarnAt = now;
    log.memory.warn('legacy', '[mem] $message');
  }

  /// 内存明细：RSS、框架图片缓存、封面缓存分层、曲库和 BASS 句柄。
  /// 挂在 tier-3、background idle，以及 CP_MEMORY_LOG=1 时的每轮巡检上；
  /// 5 分钟一行，避免刷屏。压测靠它拿 BASS 的 created/freed/live 曲线。
  void _logMemoryDetail(String tag) {
    final now = DateTime.now();
    final last = _lastDetailLogAt;
    if (last != null && now.difference(last) < const Duration(minutes: 5)) {
      return;
    }
    _lastDetailLogAt = now;
    const mb = 1024 * 1024;
    const kb = 1024;
    final imageCache = PaintingBinding.instance.imageCache;
    final covers = CoverImageCache.instance.stats;
    log.memory.info(
      'legacy',
      '[mem] detail $tag rss=${ProcessInfo.currentRss ~/ mb}MB '
          'imageCache=${imageCache.currentSizeBytes ~/ kb}KB/${imageCache.currentSize} '
          'covers=${covers.smallEntries}/${covers.mediumEntries}/${covers.largeEntries} '
          'coverKB=${covers.smallBytes ~/ kb}/${covers.mediumBytes ~/ kb}/${covers.largeBytes ~/ kb} '
          'audios=${AudioLibrary.instance.audioCollection.length}',
    );
  }

  /// 最小化后先保持热状态，回来不用重新读盘；超过 5 分钟才深度清理并换出工作集。
  /// 深度清理后继续按 15 秒换出，长时间挂着内存保持在低位。
  void _holdWorkingSetWhileHidden() {
    _armSettleTrim();
    _watchHiddenSongChange();
    _scheduleDeepClean();
  }

  void _scheduleDeepClean() {
    _hiddenDeepCleanTimer?.cancel();
    final delay = AppSettings.instance.aggressiveMemoryTrim
        ? _aggressiveDeepCleanDelay
        : _hiddenDeepCleanDelay;
    _hiddenDeepCleanTimer = Timer(delay, () {
      _hiddenDeepCleanTimer = null;
      if (WindowRenderGate.instance.framesEnabled.value) return;
      _runDeepClean();
    });
  }

  void _runDeepClean({bool covered = false}) {
    final playingPath = PlayService.existingPlaybackService?.nowPlaying?.path;
    final aggressive = AppSettings.instance.aggressiveMemoryTrim;
    log.memory.info(
      'legacy',
      covered
          ? '[mem] covered deep clean aggressive=$aggressive'
          : '[mem] hidden deep clean aggressive=$aggressive',
    );
    AudioLibrary.instance.evictAllCoversExcept(
      playingPath,
      includeCollectionCovers: true,
    );
    AudioLibrary.instance.trimCollectionThumbnailRetention(32);
    CoverImageCache.instance.trimMemory(keepPath: playingPath);
    CoverImageCache.instance.trimSmall(keepEntries: 48);
    LyricsLinePainter.trimPool();
    LyricsLineWidget.clearBlurFilterCache();
    if (aggressive || _systemMemoryIsTight()) {
      // 被挡住时界面树还在，留着解码后的图片，露出后不用重新解码；
      // 工作集换出已经足够把任务管理器的「内存」压下去。
      if (!covered) {
        PaintingBinding.instance.imageCache.clear();
      }
      _trimWorkingSet();
      if (covered) {
        _scheduleBackgroundIdleTrim();
      } else {
        _scheduleHiddenTrim();
      }
    } else if (!covered) {
      _watchHiddenMemoryPressure();
    }
  }

  /// 深度清理后系统并不紧张：先保留工作集，之后每 30 秒复查一次，
  /// 真紧张了再换出并转入高频回收。这样短时间最小化再回来不会冷启动。
  void _watchHiddenMemoryPressure() {
    _hiddenTrimTimer?.cancel();
    _hiddenTrimTicks = 0;
    _hiddenTrimTimer = Timer.periodic(const Duration(seconds: 30), (timer) {
      if (WindowRenderGate.instance.framesEnabled.value) return;
      if (!AppSettings.instance.aggressiveMemoryTrim &&
          !_systemMemoryIsTight()) {
        return;
      }
      _trimWorkingSet();
      _scheduleHiddenTrim();
    });
  }

  /// 隐藏期间只清真正占内存的缓存，不换出工作集，保证回来时页面还是热的。
  void _trimHiddenCaches() {
    final playingPath = PlayService.existingPlaybackService?.nowPlaying?.path;
    AudioLibrary.instance.evictStaleCoverBytes();
    AudioLibrary.instance.trimCollectionThumbnailRetention(64);
    CoverImageCache.instance.trimSmall(keepEntries: 64);
    LyricsLinePainter.trimPool();
    if (playingPath == null) {
      CoverImageCache.instance.trimMemory();
    }
  }

  void _scheduleHiddenTrim() {
    _hiddenTrimTimer?.cancel();
    _hiddenTrimTicks = 0;
    _hiddenTrimTimer = Timer.periodic(const Duration(seconds: 3), (timer) {
      if (WindowRenderGate.instance.framesEnabled.value) return;
      final drop = _trimWorkingSet();
      _hiddenTrimTicks++;
      // 掉幅 <10MB 说明页立刻被拉回，再快也没用，直接退到长间隔。
      if (drop >= 0 && drop < _minTrimDropBytes) {
        _startSlowHiddenTrim();
        return;
      }
      if (_hiddenTrimTicks < _hiddenFastTrimTicks) return;
      // 落定后回到长间隔，别一直每 3 秒打扰系统。
      _startSlowHiddenTrim();
    });
  }

  void _startSlowHiddenTrim() {
    _hiddenTrimTimer?.cancel();
    _hiddenTrimTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (WindowRenderGate.instance.framesEnabled.value) return;
      _trimWorkingSet();
    });
  }

  void _armSettleTrim() {
    _settleTrimTimer?.cancel();
    _settleTrimTimer = Timer(const Duration(milliseconds: 1200), () {
      _settleTrimTimer = null;
      if (WindowRenderGate.instance.framesEnabled.value) return;
      _trimHiddenCaches();
    });
  }

  /// 最小化事件可能被焦点/恢复回调抢先，门闩会卡在可见而一次都不换出。
  /// 最小化期间每 5 秒核对真实窗口状态。
  void _startHiddenWatchdog() {
    _hiddenWatchdogTimer?.cancel();
    _hiddenWatchdogTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      unawaited(_reconcileHiddenWindow());
    });
  }

  void _onFramesEnabledChanged() {
    // 门闩任何一次变化都作废看门狗里在途的判定，避免把刚恢复的窗口按回隐藏。
    _hiddenEpoch++;
  }

  Future<void> _reconcileHiddenWindow() async {
    if (_hiddenWatchdogBusy) return;
    _hiddenWatchdogBusy = true;
    final epoch = _hiddenEpoch;
    try {
      final gate = WindowRenderGate.instance;
      if (gate.trayHidden.value) {
        // 转托盘后由托盘节奏负责，看门狗自停。
        _hiddenWatchdogTimer?.cancel();
        _hiddenWatchdogTimer = null;
        return;
      }
      final minimized = await windowManager.isMinimized();
      // 等结果期间已经恢复：epoch 变了就丢掉过期结果，别把门闩按回去。
      final stale = epoch != _hiddenEpoch || gate.trayHidden.value;
      WindowFrameProbe.watchdog(
        epoch: epoch,
        currentEpoch: _hiddenEpoch,
        minimized: minimized,
        stale: stale,
      );
      if (stale) return;
      if (minimized) {
        gate.setWindowMinimized(true);
        return;
      }
      gate.setWindowMinimized(false);
      stopHiddenTrim();
    } catch (e) {
      // 没有窗口插件（测试环境）时不再尝试。
      _logTrimWarn('watchdog failed: $e');
      _hiddenWatchdogTimer?.cancel();
      _hiddenWatchdogTimer = null;
    } finally {
      _hiddenWatchdogBusy = false;
    }
  }

  /// 隐藏时切歌会重新分配歌词、封面和缩略图，等 3 秒再清一次缓存，把旧的封面真正释放掉。
  void _watchHiddenSongChange() {
    final notifier = PlayService.existingPlaybackService?.nowPlayingNotifier;
    if (identical(notifier, _hiddenNowPlaying)) return;
    _hiddenNowPlaying?.removeListener(_onHiddenSongChanged);
    _hiddenNowPlaying = notifier;
    _hiddenSongPath = PlayService.existingPlaybackService?.nowPlaying?.path;
    notifier?.addListener(_onHiddenSongChanged);
  }

  void _onHiddenSongChanged() {
    final path = PlayService.existingPlaybackService?.nowPlaying?.path;
    if (path == _hiddenSongPath) return;
    _hiddenSongPath = path;
    if (WindowRenderGate.instance.framesEnabled.value) return;
    _armSettleTrim();
    // 切歌后的分配会持续几秒，3 秒那次之后再补一次。
    _settleTrimFollowUpTimer?.cancel();
    _settleTrimFollowUpTimer = Timer(const Duration(seconds: 8), () {
      _settleTrimFollowUpTimer = null;
      if (WindowRenderGate.instance.framesEnabled.value) return;
      _trimHiddenCaches();
    });
  }

  /// 回到前台：停掉隐藏期间的换出，缓存和页面都不动。
  void stopHiddenTrim() {
    _hiddenEpoch++;
    _minimizedTrimArmed = false;
    _settleTrimTimer?.cancel();
    _settleTrimTimer = null;
    _settleTrimFollowUpTimer?.cancel();
    _settleTrimFollowUpTimer = null;
    _hiddenDeepCleanTimer?.cancel();
    _hiddenDeepCleanTimer = null;
    _hiddenTrimTimer?.cancel();
    _hiddenTrimTimer = null;
    _hiddenWatchdogTimer?.cancel();
    _hiddenWatchdogTimer = null;
    _hiddenNowPlaying?.removeListener(_onHiddenSongChanged);
    _hiddenNowPlaying = null;
    _hiddenSongPath = null;
  }

  bool _cleanupDue(DateTime now, DateTime? lastRun, Duration cooldown) =>
      lastRun == null || now.difference(lastRun) >= cooldown;

  /// 播放中的画面会持续复用图片、文字和图形缓存，不能按 RSS 周期清空。
  bool _isPlaying() {
    try {
      final state = PlayService.existingPlaybackService?.playerState;
      return state == PlayerState.playing || state == PlayerState.stalled;
    } catch (_) {
      return false;
    }
  }

  void start() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 10), (_) {
      try {
        _checkMemoryPressure();
      } catch (e, trace) {
        log.memory.error('legacy', '[mem] monitor error: $e\n$trace');
      }
    });
    WindowRenderGate.instance.backgroundIdle.addListener(
      _onBackgroundIdleChanged,
    );
  }

  /// 窗口真被挡住时只回收缓存；工作集不动，露出后停掉跟进清理。
  void _onBackgroundIdleChanged() {
    final idle = WindowRenderGate.instance.backgroundIdle.value;
    if (idle) {
      LyricsLineWidget.clearBlurFilterCache();
      // 从 false→true 的这一次就先回收一遍缓存，别等到 60 秒后的第一次定时。
      _trimBackgroundIdle();
      // 被挡住期间还会切歌解码新封面，一次清理压不住；闲时每分钟复查一次。
      _backgroundIdleRestoreTimer?.cancel();
      _backgroundIdleRestoreTimer = Timer.periodic(
        const Duration(seconds: 60),
        (_) => _trimBackgroundIdle(),
      );
      log.memory.info('legacy', '[mem] background idle trim');
      _scheduleBackgroundIdleDeepClean();
      return;
    }
    _backgroundIdleRestoreTimer?.cancel();
    _backgroundIdleRestoreTimer = null;
    _cancelBackgroundIdleDeepClean();
  }

  void _trimBackgroundIdle() {
    if (!WindowRenderGate.instance.backgroundIdle.value) {
      _backgroundIdleRestoreTimer?.cancel();
      _backgroundIdleRestoreTimer = null;
      return;
    }
    // 被挡住不等于离开：用户随时会切回来。这里只回收缓存，不动工作集；
    // 换出几百 MB 会让下一次回到前台从冷页开始，体感就是「恢复慢」。
    AudioLibrary.instance.evictStaleCoverBytes();
    AudioLibrary.instance.trimCollectionThumbnailRetention(64);
    CoverImageCache.instance.trimSmall(keepEntries: 64);
    _logMemoryDetail('background idle');
  }

  /// 省内存模式：被别的窗口挡住超过 1 分钟就深度清理并换出工作集，
  /// 之后每 15 秒保持；窗口露出立即停。普通模式只回收缓存。
  void _scheduleBackgroundIdleDeepClean() {
    _backgroundIdleDeepCleanTimer?.cancel();
    _backgroundIdleDeepCleanTimer = null;
    if (!AppSettings.instance.aggressiveMemoryTrim) return;
    _backgroundIdleDeepCleanTimer = Timer(_aggressiveDeepCleanDelay, () {
      _backgroundIdleDeepCleanTimer = null;
      if (!WindowRenderGate.instance.backgroundIdle.value) return;
      if (!AppSettings.instance.aggressiveMemoryTrim) return;
      _runDeepClean(covered: true);
    });
  }

  void _cancelBackgroundIdleDeepClean() {
    _backgroundIdleDeepCleanTimer?.cancel();
    _backgroundIdleDeepCleanTimer = null;
    _backgroundIdleTrimTimer?.cancel();
    _backgroundIdleTrimTimer = null;
  }

  void _scheduleBackgroundIdleTrim() {
    _backgroundIdleTrimTimer?.cancel();
    _backgroundIdleTrimTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!WindowRenderGate.instance.backgroundIdle.value) {
        _backgroundIdleTrimTimer?.cancel();
        _backgroundIdleTrimTimer = null;
        return;
      }
      _trimWorkingSet();
    });
  }

  void _checkMemoryPressure() {
    // 窗口看不见时只是不画，这里不做瘦身，也不卡工作集。
    if (!WindowRenderGate.instance.framesEnabled.value) return;
    final now = DateTime.now();
    final playingPath = PlayService.existingPlaybackService?.nowPlaying?.path;
    // 实测这个应用播放/浏览时常驻 400–500MB。原来 550/700/800 高于常驻占用，
    // 等于从不触发。三档改到 420/540/660：正常使用能跑到 tier-1 缓存卫生，
    // 超过 540 再收冷封面，660 做泄漏兜底；tier-3 不换出工作集，
    // 真正的内存压力仍由 hidden deep clean 按系统可用内存处理。
    const tier1Threshold = 420;
    const tier2Threshold = 540;
    const tier3Threshold = 660;
    if (_isPlaying()) {
      // 播放中的常规轻清理：只回收过期封面。
      if (_cleanupDue(
        now,
        _lastPlayingLightCleanupAt,
        const Duration(minutes: 2),
      )) {
        _lastPlayingLightCleanupAt = now;
        AudioLibrary.instance.evictStaleCoverBytes();
        AudioLibrary.instance.trimCollectionThumbnailRetention(64);
      }
      // 播放中同样要按阈值兜底，否则一场长播下来只涨不落。
      // 播放常驻 400–500MB，三档与前台一致（420/540/660）；
      // tier-1 每 2 分钟最多一次，只做缓存卫生，不换出工作集。
      const playingTier1Threshold = 420;
      const playingTier2Threshold = 540;
      const playingTier3Threshold = 660;
      final playingRssMB = (ProcessInfo.currentRss / (1024 * 1024)).round();
      if (playingRssMB > playingTier3Threshold &&
          _cleanupDue(now, _lastTier3CleanupAt, const Duration(minutes: 5))) {
        _runTier3Cleanup(
          now,
          playingPath,
          playingRssMB,
          playingTier3Threshold,
          playing: true,
        );
      } else if (playingRssMB > playingTier2Threshold &&
          _cleanupDue(now, _lastTier2CleanupAt, const Duration(minutes: 10))) {
        _runTier2Cleanup(
          now,
          playingPath,
          playingRssMB,
          playingTier2Threshold,
          playing: true,
        );
      } else if (playingRssMB > playingTier1Threshold &&
          _cleanupDue(now, _lastTier1CleanupAt, const Duration(minutes: 2))) {
        _runTier1Cleanup(now, playing: true);
      }
      if (Platform.environment['CP_MEMORY_LOG'] == '1') {
        _logMemoryDetail('periodic');
        CoverImageCache.instance.logStats();
      }
      return;
    }
    final rssMB = (ProcessInfo.currentRss / (1024 * 1024)).round();
    if (rssMB > tier3Threshold &&
        _cleanupDue(now, _lastTier3CleanupAt, const Duration(minutes: 1))) {
      _runTier3Cleanup(now, playingPath, rssMB, tier3Threshold);
    } else if (rssMB > tier2Threshold &&
        _cleanupDue(now, _lastTier2CleanupAt, const Duration(minutes: 3))) {
      _runTier2Cleanup(now, playingPath, rssMB, tier2Threshold);
    } else if (rssMB > tier1Threshold &&
        _cleanupDue(now, _lastTier1CleanupAt, const Duration(minutes: 1))) {
      _runTier1Cleanup(now);
    }
    if (Platform.environment['CP_MEMORY_LOG'] == '1') {
      _logMemoryDetail('periodic');
      CoverImageCache.instance.logStats();
    }
  }

  void _reclaimColdCovers(
    String? playingPath,
    int thumbnailRetention, {
    bool includeLyricCaches = true,
  }) {
    CoverImageCache.instance.trimMemory(keepPath: playingPath);
    CoverImageCache.instance.trimSmall(keepEntries: 64);
    AudioLibrary.instance.trimCollectionThumbnailRetention(thumbnailRetention);
    // 播放中不动歌词排版缓存：那块有上限，清掉不会省多少，只会让下一帧
    // 把可见行整行重新排版，瞬态分配反而把内存顶得更高。
    if (includeLyricCaches) {
      LyricsLinePainter.trimPool();
      LyricsLineWidget.clearBlurFilterCache();
    }
    AudioLibrary.instance.evictStaleCoverBytes();
  }

  void _runTier3Cleanup(
    DateTime now,
    String? playingPath,
    int rssMB,
    int tier3Threshold, {
    bool playing = false,
  }) {
    _lastTier1CleanupAt = now;
    _lastTier2CleanupAt = now;
    _lastTier3CleanupAt = now;
    log.memory.warn(
      'legacy',
      '[mem] RSS ${rssMB}MB > $tier3Threshold, tier-3 emergency cleanup',
    );
    // 长时间浏览/播放后 Audio 会保留大量最近访问的封面；冷封面清理压不住时，
    // 只保留正在播放的那张，其余全部释放。
    AudioLibrary.instance.evictAllCoversExcept(
      playingPath,
      includeCollectionCovers: true,
    );
    _reclaimColdCovers(playingPath, 64, includeLyricCaches: !playing);
    _logMemoryDetail('tier-3');
  }

  void _runTier2Cleanup(
    DateTime now,
    String? playingPath,
    int rssMB,
    int tier2Threshold, {
    bool playing = false,
  }) {
    _lastTier1CleanupAt = now;
    _lastTier2CleanupAt = now;
    log.memory.warn(
      'legacy',
      '[mem] RSS ${rssMB}MB > $tier2Threshold, tier-2 cleanup',
    );
    _reclaimColdCovers(playingPath, 64, includeLyricCaches: !playing);
  }

  void _runTier1Cleanup(DateTime now, {bool playing = false}) {
    _lastTier1CleanupAt = now;
    AudioLibrary.instance.trimCollectionThumbnailRetention(96);
    if (!playing) {
      // 播放路径下只回收封面/缩略图；歌词排版缓存留到暂停后再清。
      LyricsLinePainter.trimPool();
    }
    AudioLibrary.instance.evictStaleCoverBytes();
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    WindowRenderGate.instance.backgroundIdle.removeListener(
      _onBackgroundIdleChanged,
    );
    _backgroundIdleRestoreTimer?.cancel();
    _backgroundIdleRestoreTimer = null;
    _cancelBackgroundIdleDeepClean();
    stopHiddenTrim();
  }

  void trimAfterSongChange() {
    final playingPath = PlayService.existingPlaybackService?.nowPlaying?.path;
    AudioLibrary.instance.evictStaleCoverBytes();
    AudioLibrary.instance.trimCollectionThumbnailRetention(64);
    CoverImageCache.instance.trimMemory(keepPath: playingPath);
    CoverImageCache.instance.trimSmall(keepEntries: 64);
    // 省内存模式：切歌后的 8 秒是自然空档，这时把工作集还给系统，
    // 实测 60 分钟 12 切歌能稳在 203/299MB（不开是 382/470）。
    // 代价是要重新触页（磁盘 I/O），属于「用 I/O 换内存」。
    if (AppSettings.instance.aggressiveMemoryTrim) {
      final dropped = _trimWorkingSet();
      log.memory.info(
        'legacy',
        '[mem] ws-trim after song change dropped=${dropped ~/ (1024 * 1024)}MB',
      );
    }

    // 保留歌词排版/发光缓存：切歌后大量汉字还会复用，清了只是把同样的
    // 排版工作再做一遍，内存收益有限。缓存本身有上限。
  }

  /// 离开播放页时只收当前用不到的大封面，歌词和曲库留着。
  void trimLeftNowPlayingPage() {
    final playingPath = PlayService.existingPlaybackService?.nowPlaying?.path;
    CoverImageCache.instance.trimMemory(keepPath: playingPath);
    LyricsLineWidget.clearBlurFilterCache();
  }

  /// 从托盘回到窗口后，把图片缓存额度恢复成启动时的上限。
  void restoreForegroundImageCache() {
    stopHiddenTrim();
    final cache = PaintingBinding.instance.imageCache;
    cache.maximumSize = 64;
    cache.maximumSizeBytes = 24 << 20;
  }

  /// 任务栏还原、焦点恢复共用的预热：恢复图片缓存额度，排一帧再等预热帧结束。
  /// 超时用 200ms 而不是托盘路径的 500ms，避免焦点回来时明显迟滞。
  Future<void> restoreForeground() async {
    restoreForegroundImageCache();
    WidgetsBinding.instance.scheduleFrame();
    await WindowRenderGate.instance.waitForWarmup(
      timeout: const Duration(milliseconds: 200),
    );
  }

  /// 托盘隐藏：界面树已整棵卸掉，先保持热状态，超过 5 分钟再清图片/排版缓存并换出工作集。
  void trimTrayHidden() {
    AudioLibrary.instance.evictStaleCoverBytes();
    AudioLibrary.instance.trimCollectionThumbnailRetention(64);
    CoverImageCache.instance.trimSmall(keepEntries: 64);
    LyricsLinePainter.trimPool();
    _holdWorkingSetWhileHidden();
  }

  /// 最小化：前 5 分钟保持热状态，只清冷缓存；超时才深度清理并换出工作集。
  void trimWindowMinimized() {
    // 入口事件和焦点看门狗可能同时报同一次最小化，重复进来会把 5 分钟倒计时重置。
    if (_minimizedTrimArmed) return;
    _minimizedTrimArmed = true;
    AudioLibrary.instance.evictStaleCoverBytes();
    AudioLibrary.instance.trimCollectionThumbnailRetention(64);
    CoverImageCache.instance.trimSmall(keepEntries: 64);
    LyricsLinePainter.trimPool();
    _holdWorkingSetWhileHidden();
    _startHiddenWatchdog();
  }

  /// 只回收冷封面和多余缩略图，不清图片缓存，也不动曲库。
  void trimAll() {
    final playingPath = PlayService.existingPlaybackService?.nowPlaying?.path;
    AudioLibrary.instance.evictStaleCoverBytes();
    CoverImageCache.instance.trimMemory(keepPath: playingPath);
    AudioLibrary.instance.trimCollectionThumbnailRetention(64);
  }
}
