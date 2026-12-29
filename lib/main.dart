import 'dart:async';
import 'dart:io';
import 'dart:ui' show FlutterView, PlatformDispatcher;

import 'package:pure_music/core/application_log.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/core/setting_action_state.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/upgrade_maintenance.dart';
import 'package:pure_music/core/cache.dart';
import 'package:path/path.dart' as path;
import 'package:pure_music/entry.dart';
import 'package:pure_music/page/updating_page.dart';
import 'package:pure_music/core/hotkeys.dart';
import 'package:pure_music/core/immersive.dart';
import 'package:pure_music/core/memory_monitor.dart';
import 'package:pure_music/core/now_playing_perf_auto.dart';
import 'package:pure_music/core/sidebar_perf_auto.dart';
import 'package:pure_music/native/rust/api/logger.dart';
import 'package:pure_music/native/rust/frb_generated.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:pure_music/core/app_fonts.dart';
import 'package:pure_music/core/theme.dart';
import 'package:pure_music/core/log/log_record.dart';
import 'package:pure_music/core/log/rust_log_line.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/core/window_lifecycle.dart';
import 'package:pure_music/core/window_render_gate.dart';
import 'package:pure_music/remote/remote_library.dart';
import 'package:pure_music/core/window_placement.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';
import 'package:pure_music/core/perf_probe.dart';

// 第二次启动由原生窗口转发到已有实例，这里只负责把窗口显示出来
const _singleInstanceChannel = MethodChannel('pure_music/single_instance');
// 显示器休眠/唤醒、分辨率变化时由原生侧发来，Dart 侧主动补一帧。
const _displayWakeChannel = MethodChannel('pure_music/display_wake');

bool _windowShellReady = false;
bool _showRequestPending = false;

const _browserUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/138.0.0.0 Safari/537.36';

class _BrowserHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)..userAgent = _browserUserAgent;
  }
}

Future<void> initWindow() async {
  await windowManager.ensureInitialized();
  await windowManager.setPreventClose(true);
  final minimumSize = Size(
    minimumWindowSizeSetting.width,
    minimumWindowSizeSetting.height,
  );
  final view = WidgetsBinding.instance.platformDispatcher.views.first;
  final targetSize = _clampWindowSize(
    AppSettings.instance.windowSize,
    minimumSize,
    view,
  );
  final restorePlacementPx = _restoreWindowPhysicalRect();
  final restorePosition = restorePlacementPx == null
      ? _restoreWindowPosition(targetSize, view)
      : null;

  WindowOptions windowOptions = WindowOptions(
    minimumSize: minimumSize,
    size: targetSize,
    center: restorePosition == null && restorePlacementPx == null,
    skipTaskbar: false,
    titleBarStyle: TitleBarStyle.hidden,
  );
  unawaited(
    windowManager.waitUntilReadyToShow(windowOptions, () async {
      if (WindowLifecycleService.instance.isExiting) return;
      if (restorePosition != null) {
        await windowManager.setPosition(restorePosition);
        if (WindowLifecycleService.instance.isExiting) return;
      }
      await _applyStartupPlacement(restorePlacementPx);
      if (WindowLifecycleService.instance.isExiting) return;
      // 冷启动首个内容帧有约 180ms 的一次性开销（纹理/字形/管线初始化）。
      // 等首屏画稳再显示窗口，避免把这段卡顿暴露成「窗口打开就僵住」。
      await _waitForUiSettled();
      if (WindowLifecycleService.instance.isExiting) return;
      await windowManager.show();
      if (WindowLifecycleService.instance.isExiting) return;
      if (AppSettings.instance.isWindowMaximized) {
        await windowManager.maximize();
        if (WindowLifecycleService.instance.isExiting) return;
      }
      if (AppSettings.instance.windowAlwaysOnTop) {
        await windowManager.setAlwaysOnTop(true);
        if (WindowLifecycleService.instance.isExiting) return;
      }
      await windowManager.focus();
    }),
  );
}

/// 等首屏画稳再放行显示窗口。
///
/// 判据：至少 12 帧、且最近连续 4 帧 build+raster 都低于 16ms。首帧那次
/// 一次性开销会把计数清零，所以不会在卡顿帧之前提前放行。
/// 曲库特别大时启动可能长时间不平稳，用 1.2 秒兜底，避免窗口一直不出现。
Future<void> _waitForUiSettled() {
  final completer = Completer<void>();
  final watch = Stopwatch()..start();
  var frames = 0;
  var calm = 0;
  late final void Function(List<FrameTiming>) onTimings;
  late final Timer timeout;

  void finish(String reason) {
    if (completer.isCompleted) return;
    timeout.cancel();
    SchedulerBinding.instance.removeTimingsCallback(onTimings);
    PerfProbe.event('startup.window_show', {
      'reason': reason,
      'frames': frames,
      'elapsedMs': watch.elapsedMicroseconds / 1000,
    });
    completer.complete();
  }

  onTimings = (timings) {
    for (final timing in timings) {
      frames++;
      final work = timing.buildDuration + timing.rasterDuration;
      calm = work < const Duration(milliseconds: 16) ? calm + 1 : 0;
    }
    if (frames >= 12 && calm >= 4) finish('settled');
  };

  SchedulerBinding.instance.addTimingsCallback(onTimings);
  timeout = Timer(const Duration(milliseconds: 1200), () => finish('timeout'));
  return completer.future;
}

Size _clampWindowSize(Size target, Size minimumSize, FlutterView view) {
  final dpr = view.display.devicePixelRatio;
  final virtual = windowsVirtualScreen();
  final maxW = virtual != null
      ? virtual.width / dpr
      : view.display.size.width / dpr - 16.0;
  final maxH = virtual != null
      ? virtual.height / dpr
      : view.display.size.height / dpr - 16.0;
  return Size(
    target.width
        .clamp(
          minimumSize.width,
          maxW.clamp(minimumSize.width, double.infinity),
        )
        .toDouble(),
    target.height
        .clamp(
          minimumSize.height,
          maxH.clamp(minimumSize.height, double.infinity),
        )
        .toDouble(),
  );
}

Offset? _restoreWindowPosition(Size targetSize, FlutterView view) {
  final saved = AppSettings.instance.windowPosition;
  if (saved == null) return null;
  final screen = windowsVirtualScreen();
  if (screen == null) return saved;
  if (windowPlacementIsOnscreen(
    position: saved,
    size: targetSize,
    devicePixelRatio: view.display.devicePixelRatio,
    screen: screen,
  )) {
    return saved;
  }
  return null;
}

WindowPhysicalRect? _restoreWindowPhysicalRect() {
  final saved = AppSettings.instance.windowPlacementPx;
  if (saved == null) return null;
  final screen = windowsVirtualScreen();
  if (screen == null) return null;
  // 宽高超出虚拟屏视为坏数据，防止超大整数经 FFI 的 Int32 截断后摆出畸形窗口
  if (saved.width > screen.width || saved.height > screen.height) {
    return null;
  }
  if (windowPhysicalRectIsOnscreen(rect: saved, screen: screen)) {
    return saved;
  }
  return null;
}

Future<void> _applyStartupPlacement(WindowPhysicalRect? saved) async {
  try {
    final hwnd = await windowManager.getId();
    if (hwnd <= 0) return;
    final target = saved ?? windowsWindowPhysicalRect(hwnd);
    if (target == null) return;
    final rect = fitWindowToWorkArea(target);
    if (saved == null && rect == target) return;
    if (!setWindowsWindowPhysicalRect(hwnd: hwnd, rect: rect)) return;
    // 跨屏移动会触发 WM_DPICHANGED，引擎按建议矩形重设窗口，
    // 让出一个事件循环回合后再按保存值摆放一次兜底
    await Future<void>.delayed(Duration.zero);
    setWindowsWindowPhysicalRect(hwnd: hwnd, rect: rect);
  } catch (_) {
    // 句柄或 FFI 不可用时保持系统默认位置
  }
}

Future<void> loadPrefFont() async {
  final settings = AppSettings.instance;
  Future<void> load(String? family, String? path) async {
    if (family == null || path == null) return;
    try {
      await loadAppFontFile(family: family, path: path);
    } catch (err, trace) {
      log.app.error('legacy', err.toString(), stackTrace: trace);
    }
  }

  final uiFamily = settings.fontFamily;
  final lyricFamily = settings.lyricFontFamily;
  if (uiFamily != null && lyricFamily != null && uiFamily != lyricFamily) {
    await Future.wait([
      load(uiFamily, settings.fontPath),
      load(lyricFamily, settings.lyricFontPath),
    ]);
  } else {
    // 同名字体按顺序加载，界面字体失败后仍可用歌词字体路径重试。
    await load(uiFamily, settings.fontPath);
    await load(lyricFamily, settings.lyricFontPath);
  }
  ThemeProvider.instance.applyLoadedFonts();
}

void _installGlobalErrorLogging() {
  final previousFlutterError = FlutterError.onError;
  FlutterError.onError = (details) {
    applicationLogOutput.recordUnhandledSync(
      source: 'flutter',
      error: details.exception,
      stackTrace: details.stack,
    );
    log.app.error(
      'legacy',
      '[flutter] unhandled framework error',
      error: details.exception,
      stackTrace: details.stack,
    );
    previousFlutterError?.call(details);
  };
  final previousPlatformError = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stackTrace) {
    applicationLogOutput.recordUnhandledSync(
      source: 'platform',
      error: error,
      stackTrace: stackTrace,
    );
    log.app.fatal(
      'legacy',
      '[platform] unhandled asynchronous error',
      error: error,
      stackTrace: stackTrace,
    );
    return previousPlatformError?.call(error, stackTrace) ?? false;
  };
}

Future<void> main() async {
  HttpOverrides.global = _BrowserHttpOverrides();
  WidgetsFlutterBinding.ensureInitialized();
  // 最早期就挂上，避免原生 show 请求在 RustLib.init 期间被丢掉
  _singleInstanceChannel.setMethodCallHandler((call) async {
    if (call.method == 'show') await _showExistingWindow();
  });
  // 息屏唤醒不改变焦点和可见性，Dart 侧收不到事件；原生转告后补一帧。
  // 隐藏窗口不在这里恢复，恢复只走 show/restore 这些确认过窗口状态的路径。
  _displayWakeChannel.setMethodCallHandler((call) async {
    if (call.method == 'wake' && !WindowLifecycleService.instance.isExiting) {
      WindowRenderGate.instance.onDisplayWake();
    }
  });
  await applicationLogOutput.init();
  _installGlobalErrorLogging();
  _startAliveHeartbeat();
  try {
    await _runApplication();
  } catch (error, stackTrace) {
    applicationLogOutput.recordUnhandledSync(
      source: 'startup',
      error: error,
      stackTrace: stackTrace,
    );
    log.app.fatal(
      'legacy',
      '[startup] unhandled error',
      error: error,
      stackTrace: stackTrace,
    );
    await applicationLogOutput.flush();
    rethrow;
  }
}

/// 存活心跳：每 10 秒直接写一行文件日志并落盘，不经过内存环形缓冲。
/// 进程被无声终止时，最后一跳就是死亡时间的上界；界面线程卡死同样会断跳，
/// 两者靠进程是否还在来区分。
void _startAliveHeartbeat() {
  Timer.periodic(const Duration(seconds: 10), (_) {
    applicationLogOutput.writeRecord(
      LogRecord(
        time: DateTime.now(),
        level: LogLevel.info,
        module: LogModule.app,
        event: 'alive',
        message: '[alive] tick',
      ),
    );
    unawaited(applicationLogOutput.flush());
  });
}

/// 安装包把 rust 库放在 exe 的 dll\ 子目录，这里按完整路径点名加载。
/// 否则裸文件名会走系统搜索顺序，exe 目录下残留的同名旧 DLL（旧布局
/// 升级、手工拷贝）会抢先加载，绑定哈希对不上直接起不来。
/// 没有 dll\ 布局时（开发构建）返回 null，走默认解析。
ExternalLibrary? _bundledRustLibrary() {
  try {
    final candidate = File(
      path.join(
        File(Platform.resolvedExecutable).parent.path,
        'dll',
        'rust_lib_pure_music.dll',
      ),
    );
    if (!candidate.existsSync()) return null;
    return ExternalLibrary.open(
      candidate.path,
      debugInfo: 'bundled dll\\rust_lib_pure_music.dll',
    );
  } catch (_) {
    return null;
  }
}

Future<void> _runApplication() async {
  // 曲库封面快速滚动要靠这个缓存复用，太小会整屏「失忆」重解码。
  PaintingBinding.instance.imageCache.maximumSize = 64;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 24 << 20;
  try {
    await RustLib.init(externalLibrary: _bundledRustLibrary());
  } catch (e, s) {
    log.app.error('legacy', 'RustLib.init failed: $e\n$s');
    rethrow;
  }
  _listenRustLogger();
  await HotkeysHelper.unregisterAll();
  final String supportPath;
  final Directory settingsDir;
  try {
    supportPath = (await getAppDataDir()).path;
    settingsDir = await getSettingsDir();
  } catch (error, trace) {
    log.app.error(
      'startup.data_directory',
      '无法打开应用数据目录',
      error: error,
      stackTrace: trace,
    );
    await windowManager.ensureInitialized();
    runApp(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        navigatorKey: routerKey,
        scaffoldMessengerKey: scaffoldMessengerKey,
        home: const Scaffold(body: Center(child: AppDataErrorView())),
      ),
    );
    await windowManager.show();
    await windowManager.focus();
    _windowShellReady = true;
    return;
  }
  final welcome = await _loadSettingsAndCaches(supportPath, settingsDir);
  if (!await _initWindowShell()) return;
  MemoryMonitorService.instance.start();
  runApp(Entry(welcome: welcome));
  _windowShellReady = true;
  if (_showRequestPending) {
    _showRequestPending = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(WindowLifecycleService.instance.showWindow());
    });
  }
  NowPlayingPerfAuto.schedule();
  NowPlayingPerfAuto.scheduleNavigation();
  SidebarPerfAuto.schedule();
}

void _listenRustLogger() {
  _rustLoggerSub = initRustLogger().listen((line) {
    final parsed = parseRustLogLine(line);
    if (parsed == null) {
      log.rust.info('legacy', line);
      return;
    }
    log.write(parsed);
  });
}

Future<bool> _loadSettingsAndCaches(
  String supportPath,
  Directory settingsDir,
) async {
  CoverImageCache.instance.configure(indexPath: supportPath);
  if (File(path.join(settingsDir.path, 'settings.json')).existsSync()) {
    await AppSettings.readFromJson();
    await loadPrefFont();
  }
  if (File(path.join(settingsDir.path, 'app_preference.json')).existsSync()) {
    await AppPreference.read();
    // 升级后的一次性轻量维护（日志过期清理 + WAL checkpoint）
    await UpgradeMaintenance.runIfNeeded();
  }
  await HotkeysHelper.registerHotKeys();
  await AlbumColorCache.instance.init();
  try {
    await RemoteLibrary.instance.init();
  } catch (e, s) {
    log.app.error('legacy', 'RemoteLibrary.init failed: $e\n$s');
  }
  // 只看 index.json 会把「已经在用远程源」或「只有 library.sqlite」的老用户
  // 也当成首次启动，于是每次开都要再问一遍文件夹。
  final hasLocalIndex =
      File(path.join(supportPath, 'index.json')).existsSync() ||
      File(path.join(supportPath, 'library.sqlite')).existsSync();
  final hasRemoteSource = RemoteLibrary.instance.sources.isNotEmpty;
  return !hasLocalIndex && !hasRemoteSource;
}

Future<bool> _initWindowShell() async {
  await initWindow();
  await WindowLifecycleService.instance.init(
    disposeRuntimeResources: disposeRuntimeResources,
  );
  if (WindowLifecycleService.instance.isExiting) return false;
  await ImmersiveModeController.instance.init();
  if (WindowLifecycleService.instance.isExiting) return false;
  if (AppSettings.instance.appWindowTransparent) {
    await windowManager.setBackgroundColor(Colors.transparent);
  }
  return true;
}

// 窗口壳没就绪前先记下请求，首帧后再执行
Future<void> _showExistingWindow() async {
  if (!_windowShellReady) {
    _showRequestPending = true;
    return;
  }
  await WindowLifecycleService.instance.showWindow();
}

StreamSubscription<String>? _rustLoggerSub;

Future<void> disposeRuntimeResources() async {
  MemoryMonitorService.instance.stop();
  final rustLoggerSub = _rustLoggerSub;
  _rustLoggerSub = null;
  if (rustLoggerSub != null) {
    unawaited(rustLoggerSub.cancel().catchError((_) {}));
  }
  await applicationLogOutput.flush();
}
