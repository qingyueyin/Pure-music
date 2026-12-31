import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:pure_music/core/hotkey_binding.dart';
import 'package:pure_music/core/artist_name_splitter.dart';
import 'package:pure_music/core/setting_action_state.dart';
import 'package:pure_music/core/settings/settings_decoder.dart';
import 'package:pure_music/core/settings/settings_types.dart';
import 'package:pure_music/core/window_placement.dart';
import 'package:pure_music/core/enums.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/core/zh_converter.dart';
import 'package:pure_music/services/native/platform_service.dart';
import 'package:pure_music/lyric/lyric_source.dart';
import 'package:pure_music/lyric/lyric_tag_word_format.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:github/github.dart';
import 'package:path/path.dart' as path;
import 'package:window_manager/window_manager.dart';

export 'settings/settings_decoder.dart';
export 'settings/settings_types.dart';

const bool portableBuild = bool.fromEnvironment(
  'PORTABLE_BUILD',
  defaultValue: true,
);

const bool enableOnlineLyricWriting = true;

String resolveAppDataPath({
  required bool usePortableData,
  required String executablePath,
  required Map<String, String> environment,
}) {
  final exeBase = path.basename(executablePath).toLowerCase();
  if (usePortableData &&
      exeBase != 'dart.exe' &&
      exeBase != 'flutter_tester.exe') {
    return path.join(path.dirname(executablePath), 'data');
  }

  final localAppData = environment['LOCALAPPDATA'];
  if (localAppData != null && localAppData.trim().isNotEmpty) {
    return path.join(localAppData, 'pure_music');
  }

  final userProfile = environment['USERPROFILE'];
  if (userProfile != null && userProfile.trim().isNotEmpty) {
    return path.join(userProfile, 'AppData', 'Local', 'pure_music');
  }

  final appData = environment['APPDATA'];
  if (appData != null && appData.trim().isNotEmpty) {
    return path.join(appData, 'pure_music');
  }

  throw StateError('Unable to determine app data directory');
}

List<String> appDataPathCandidates({
  required bool usePortableData,
  required String executablePath,
  required Map<String, String> environment,
}) {
  final preferred = resolveAppDataPath(
    usePortableData: usePortableData,
    executablePath: executablePath,
    environment: environment,
  );
  final fallback = resolveAppDataPath(
    usePortableData: false,
    executablePath: executablePath,
    environment: environment,
  );
  return [
    preferred,
    if (path.normalize(preferred).toLowerCase() !=
        path.normalize(fallback).toLowerCase())
      fallback,
  ];
}

Future<Directory>? _appDataDirectoryFuture;

Future<Directory> getAppDataDir() {
  return _appDataDirectoryFuture ??= _resolveAppDataDir();
}

Future<Directory> _resolveAppDataDir() async {
  final executable = Platform.resolvedExecutable;
  final candidates = appDataPathCandidates(
    usePortableData: portableBuild,
    executablePath: executable,
    environment: Platform.environment,
  );
  Object? lastError;
  for (final candidate in candidates) {
    try {
      final directory = await Directory(candidate).create(recursive: true);
      await _verifyWritableDirectory(directory);
      return directory;
    } catch (error) {
      lastError = error;
    }
  }
  throw StateError('Unable to create writable app data directory: $lastError');
}

Future<void> _verifyWritableDirectory(Directory directory) async {
  final probe = File(
    path.join(
      directory.path,
      '.pure_music_write_test_${pid}_${DateTime.now().microsecondsSinceEpoch}',
    ),
  );
  try {
    await probe.writeAsBytes(const <int>[], flush: true);
  } finally {
    try {
      if (await probe.exists()) await probe.delete();
    } catch (_) {}
  }
}

Future<Directory> _settingsDirectory() async {
  final root = await getAppDataDir();
  return Directory(path.join(root.path, 'settings'));
}

Future<Directory> getSettingsDir() async =>
    (await _settingsDirectory()).create(recursive: true);

final Map<String, Future<void>> _atomicWriteQueues = <String, Future<void>>{};

Future<void> _writeTextFileAtomicallyNow(
  String filePath,
  String content,
) async {
  final tmpPath = '$filePath.tmp.${DateTime.now().microsecondsSinceEpoch}.$pid';
  final tmp = File(tmpPath);
  try {
    await tmp.writeAsString(content, flush: true);
    await tmp.rename(filePath);
  } catch (_) {
    try {
      if (await tmp.exists()) await tmp.delete();
    } catch (_) {}
    rethrow;
  }
}

Future<void> writeTextFileAtomically(String filePath, String content) {
  final queueKey = path.normalize(path.absolute(filePath)).toLowerCase();
  final previous = _atomicWriteQueues[queueKey];
  late Future<void> current;
  current = _writeQueuedTextFile(
    previous: previous,
    filePath: filePath,
    content: content,
    queueKey: queueKey,
    current: () => current,
  );
  _atomicWriteQueues[queueKey] = current;
  return current;
}

Future<void> _writeQueuedTextFile({
  required Future<void>? previous,
  required String filePath,
  required String content,
  required String queueKey,
  required Future<void> Function() current,
}) async {
  try {
    if (previous != null) {
      try {
        await previous;
      } catch (_) {}
    }
    await File(filePath).parent.create(recursive: true);
    await _writeTextFileAtomicallyNow(filePath, content);
  } finally {
    if (identical(_atomicWriteQueues[queueKey], current())) {
      final removed = _atomicWriteQueues.remove(queueKey);
      if (removed != null) unawaited(removed);
    }
  }
}

Future<Directory> getCacheDir() async {
  final root = await getAppDataDir();
  return Directory(path.join(root.path, 'cache')).create(recursive: true);
}

Future<Directory> getDbDir() async {
  final root = await getAppDataDir();
  return Directory(path.join(root.path, 'db')).create(recursive: true);
}

class RebuildNotifier extends ChangeNotifier {
  void rebuild() => notifyListeners();
}

/// 全局歌词匹配方式。
enum LyricMatchMode {
  /// 先找本地，本地没有再去在线源。
  localFirst,

  /// 先找在线源，在线失败再回本地。
  onlineFirst,

  /// 只用本地 / 内嵌。
  localOnly,

  /// 只用在线源。
  onlineOnly,
}

/// 单个在线歌词源在自动匹配和手动搜索里的使用方式。
enum OnlineLyricSourceMode {
  /// 参与自动匹配，也出现在手动搜索里。
  auto,

  /// 只出现在手动搜索里，不参与自动匹配。
  manualOnly,

  /// 完全关闭。
  off,
}

enum LyricLookupStep { local, online }

/// 本地 / 在线的尝试顺序，纯函数，方便单测。
List<LyricLookupStep> lyricLookupSteps(LyricMatchMode mode) => switch (mode) {
  LyricMatchMode.localFirst => const [
    LyricLookupStep.local,
    LyricLookupStep.online,
  ],
  LyricMatchMode.onlineFirst => const [
    LyricLookupStep.online,
    LyricLookupStep.local,
  ],
  LyricMatchMode.localOnly => const [LyricLookupStep.local],
  LyricMatchMode.onlineOnly => const [LyricLookupStep.online],
};

/// 读全局匹配方式：新键优先，否则按旧 `LocalLyricFirst` 迁移，都没有返回 null。
/// 纯函数，方便单测。
@visibleForTesting
LyricMatchMode? lyricMatchModeFromSettings(
  Object? modeValue,
  Object? legacyLocalLyricFirst,
) {
  if (modeValue != null) {
    return normalizedSettingEnumValue(
      modeValue,
      LyricMatchMode.values,
      fallback: LyricMatchMode.localFirst,
    );
  }
  if (legacyLocalLyricFirst != null) {
    return normalizedBoolSetting(legacyLocalLyricFirst, defaultValue: true)
        ? LyricMatchMode.localFirst
        : LyricMatchMode.onlineFirst;
  }
  return null;
}

typedef _SettingsSnapshot = ({
  String local,
  List<int>? original,
  bool backupPending,
});

class AppSettings {
  static final rebuildNotifier = RebuildNotifier();
  static final backgroundNotifier = RebuildNotifier();
  static final listMotionNotifier = RebuildNotifier();
  static const String version = String.fromEnvironment(
    'APP_VERSION',
    defaultValue: '2.2.5',
  );

  static GitHub? _github;
  static GitHub get github {
    _github ??= GitHub();
    return _github!;
  }

  static void closeGithub() {
    _github?.dispose();
    _github = null;
  }

  ThemeOption themeOption = ThemeOption.system;
  ThemeColorMode themeColorMode = ThemeColorMode.material3;

  List<String> artistSeparator = ['/', '、'];
  List<String> artistNoSplitNames = [];
  bool enableFeatArtistSplit = false;
  Map<String, String> artistAliases = {};

  LyricMatchMode lyricMatchMode = LyricMatchMode.localFirst;

  static const List<LyricSourceType> _onlineLyricSourceTypes = [
    LyricSourceType.qq,
    LyricSourceType.kugou,
    LyricSourceType.ne,
    LyricSourceType.amll,
  ];

  List<LyricSourceType> onlineLyricSourceOrder = List.of(
    _onlineLyricSourceTypes,
  );
  Map<LyricSourceType, OnlineLyricSourceMode> onlineLyricSourceModes = {
    for (final source in _onlineLyricSourceTypes)
      source: OnlineLyricSourceMode.auto,
  };

  /// 参与自动匹配的在线源，按用户顺序。
  List<LyricSourceType> get autoOnlineLyricSourcesInOrder => [
    for (final source in onlineLyricSourceOrder)
      if (onlineLyricSourceModes[source] == OnlineLyricSourceMode.auto)
        source,
  ];

  /// 弹窗里可查询的在线源（自动 + 仅手动），按用户顺序。
  List<LyricSourceType> get searchableOnlineLyricSourcesInOrder => [
    for (final source in onlineLyricSourceOrder)
      if (onlineLyricSourceModes[source] != OnlineLyricSourceMode.off)
        source,
  ];

  bool isOnlineLyricSourceAvailable(LyricSourceType source) =>
      onlineLyricSourceModes[source] != OnlineLyricSourceMode.off;

  bool showTranslation = true;
  bool showRomanization = true;
  bool keepLyricMetadata = true;
  bool lyricBalancedWrap = true;
  bool showDesktopLyricRoman = true;
  int desktopLyricRomanPosition = 1;
  bool desktopShowTranslation = true;
  int desktopLyricTranslationPosition = 1;
  bool desktopShowNowPlayingInfo = true;
  bool desktopAutoHideSongInfo = false;
  bool desktopShowNextSongPreview = false;
  bool desktopDuetMode = false; // 对唱模式：解析歌手标签并分角色显示
  bool desktopHideOnPause = false;
  bool desktopHoverHide = false;
  bool desktopHoverUnlock = true;
  bool desktopFullscreenHide = false;
  double desktopLineGap = 4.0;
  bool desktopEnableStroke = true;

  /// 桌面歌词描边颜色（ARGB），默认半透明黑。
  int desktopStrokeColor = 0xD9000000;
  bool desktopEnablePinTop = true;
  bool desktopUseVerticalDisplayMode = false;
  bool desktopShowDoubleLine = false;
  bool desktopUseMultiLineMode = false;
  bool desktopHidePlayedLines = false;
  double desktopLyricFontSize = 22.0;
  double desktopTranslationFontSize = 18.0;
  int desktopLyricFontWeight = 700;
  double desktopBackgroundOpacity = 0.0;
  double desktopFontOpacity = 1.0;
  int desktopLyricTextAlign = 1;
  DesktopLyricAnimation desktopLyricAnimation = DesktopLyricAnimation.slideUp;
  LyricStaggerStyle desktopMultiLineAnimation = LyricStaggerStyle.smooth;
  int? desktopPlayedColor;
  int? desktopUnplayedColor;
  bool desktopFollowThemeColor = true;
  bool desktopIconFollowThemeColor = true;
  DesktopLyricBrightnessMode desktopLyricBrightnessMode =
      DesktopLyricBrightnessMode.follow;
  /// 上次退出时桌面歌词的开关状态，只记录用户意图，启动时是否沿用由
  /// [desktopLyricRestoreOnLaunch] 决定。
  bool desktopLyricEnabled = false;
  /// 启动时按上次状态恢复桌面歌词，默认关闭。
  bool desktopLyricRestoreOnLaunch = false;
  ZhConversionMode zhConversionMode = ZhConversionMode.none;
  int promptWriteLyricToTagDelay = 15;
  LyricWriteMode lyricWriteMode = LyricWriteMode.ask;
  int autoWriteLyricToTagDelay = 30;
  bool writeTtmlLyricToTag = true;
  LyricTagWordFormat lyricTagWordFormat = LyricTagWordFormat.enhanced;
  bool lyricTagIncludeTranslation = true;
  bool lyricTagIncludeRomanization = true;
  bool autoSaveExternalLyric = false;
  bool useMaterialYouForLyrics = false;
  bool useMaterialYouForProgressBar = false;
  bool useMaterialYouForTransition = false;
  bool useMaterialYouForControls = false;
  bool keepPitch = true;
  bool lastFmEnabled = false;
  Set<NowPlayingMode> wavyBarEnabledModes = defaultWavyBarEnabledModes();
  bool showSpectrumBar = false;
  bool useMaterialYouForSpectrumBar = false;
  bool circlePlaybackCover = false;
  bool pauseCoverScale = true;
  TopBarLyricAnimation topBarLyricAnimation = TopBarLyricAnimation.slideUp;
  bool enableCoverColorExtraction = true;
  ThemeColorSource themeColorSource = ThemeColorSource.cover;
  bool enableStackedScrollEffect = true;
  bool enableContentTransitionMotion = true;
  bool enableNowPlayingOpenMotion = true;
  bool enableInteractiveSurfaceMotion = true;
  bool enableCoverPointerSheen = true;
  bool enableDetailHeaderCollapseMotion = true;
  bool enableDataTransitionMotion = true;
  bool alwaysShowNowPlayingControls = true;
  bool alwaysShowNowPlayingTransport = false;
  bool globalHotkeysEnabled = false;
  Map<HotkeyAction, HotkeyBinding> inAppHotkeys = defaultInAppHotkeys();
  Map<HotkeyAction, HotkeyBinding> globalHotkeys = defaultGlobalHotkeys();
  int? customCoverColor;
  String? appBackgroundImagePath;
  double appBackgroundImageOpacity = 0.22;
  double appBackgroundImageBlur = 0;
  bool appWindowTransparent = false;
  double appWindowOpacity = 1.0;
  double appWindowBlur = 0;
  bool enableTitleBarFrostedGlass = false;
  bool enableSidebarFrostedGlass = false;
  Size windowSize = const Size(1280, 756);
  Offset? windowPosition;
  // 多屏混合缩放下逻辑坐标会随各屏 DPI 漂移，另存一份物理像素矩形用于还原
  ({int x, int y, int width, int height})? windowPlacementPx;
  bool isWindowMaximized = false;
  WindowCloseBehavior windowCloseBehavior = WindowCloseBehavior.exit;
  // 没选过时，第一次点关闭会询问；选过或在设置里改过则为 true
  bool windowCloseBehaviorChosen = false;
  bool windowAlwaysOnTop = false;
  bool preventSleepOnNowPlaying = false;
  // 2.3.5 的激进内存管理：最小化/托盘 5 分钟后无条件换出工作集。
  bool aggressiveMemoryTrim = false;
  bool rememberPlaybackPosition = false;

  String? midiSoundfontPath;

  String? fontFamily;
  String? fontPath;
  bool lyricFontFollowsUi = true;
  String? lyricFontFamily;
  String? lyricFontPath;

  late String artistSplitPattern = _patternFromSeparators(artistSeparator);
  String? _cachedArtistSplitPattern;
  RegExp? _cachedArtistSplitRegex;

  static final RegExp _neverMatchingSplitRegex = RegExp('(?!x)x');

  List<String> get effectiveArtistSeparators {
    if (!enableFeatArtistSplit) return artistSeparator;
    return [...artistSeparator, ...ArtistNameSplitter.featSeparators];
  }

  String get artistSplitSignature {
    final aliases = artistAliases.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    return json.encode({
      'separators': artistSeparator,
      'noSplit': artistNoSplitNames,
      'feat': enableFeatArtistSplit,
      'aliases': {for (final entry in aliases) entry.key: entry.value},
    });
  }

  void syncArtistSplitPattern() {
    artistSplitPattern = _patternFromSeparators(effectiveArtistSeparators);
    _cachedArtistSplitPattern = null;
    _cachedArtistSplitRegex = null;
  }

  static String _patternFromSeparators(List<String> separators) {
    return separators.map(RegExp.escape).join('|');
  }

  List<String> splitArtistNames(String raw) {
    return ArtistNameSplitter.split(
      raw,
      separators: effectiveArtistSeparators,
      noSplitNames: artistNoSplitNames,
      aliases: artistAliases,
    );
  }

  /// 缓存的正则，避免每个 Audio 构造时重新编译；分隔符改了要跟着换
  RegExp get artistSplitRegex {
    final pattern = artistSplitPattern;
    if (pattern.isEmpty) return _neverMatchingSplitRegex;
    final cached = _cachedArtistSplitRegex;
    if (cached != null && _cachedArtistSplitPattern == pattern) {
      return cached;
    }
    _cachedArtistSplitPattern = pattern;
    return _cachedArtistSplitRegex = RegExp(pattern, caseSensitive: false);
  }

  static final AppSettings _instance = AppSettings._();

  static AppSettings get instance => _instance;

  static final _startupNotices = <String>[];
  static const _lockWait = Duration(seconds: 1);
  static final _settingsQueues = <String, Future<void>>{};
  static final _snapshots = <String, _SettingsSnapshot>{};

  static String? takeStartupNotice() {
    if (_startupNotices.isEmpty) return null;
    final notice = _startupNotices.join('\n');
    _startupNotices.clear();
    return notice;
  }

  static ThemeMode getWindowsThemeMode() {
    final systemTheme = PlatformService.instance.getSystemTheme();

    final isDarkMode =
        (((5 * systemTheme.fore.$3) +
            (2 * systemTheme.fore.$2) +
            systemTheme.fore.$4) >
        (8 * 128));
    return isDarkMode ? ThemeMode.dark : ThemeMode.light;
  }

  static int getWindowsTheme() {
    final systemTheme = PlatformService.instance.getSystemTheme();
    return Color.fromARGB(
      systemTheme.accent.$1,
      systemTheme.accent.$2,
      systemTheme.accent.$3,
      systemTheme.accent.$4,
    ).toARGB32();
  }

  AppSettings._();

  @visibleForTesting
  static Future<void> readFromSettingsMapForTest(
    Map<String, dynamic> settingsMap,
  ) => _readFromSettingsMap(settingsMap);

  static Future<void> _readFromSettingsMap(
    Map<String, dynamic> settingsMap,
  ) async {
    _readThemeMotionHotkeySettings(settingsMap);
    _readLyricPreferenceSettings(settingsMap);
    _readLyricConversionAndDelaySettings(settingsMap);
    _readLyricTagSettings(settingsMap);
    _readMaterialScrobbleSettings(settingsMap);
    _readCoverColorSettings(settingsMap);
    _readBackgroundGlassSettings(settingsMap);
    _readWindowPlaybackSettings(settingsMap);
    _readDesktopLyricVisibilitySettings(settingsMap);
    _readDesktopLyricBehaviorSettings(settingsMap);
    _readDesktopLyricLayoutSettings(settingsMap);
    _readDesktopLyricTypographySettings(settingsMap);
    _readDesktopLyricColorSettings(settingsMap);
    _readFontSettings(settingsMap);
  }

  static void _readThemeMotionHotkeySettings(Map<String, dynamic> settingsMap) {
    final to = settingsMap['ThemeOption'];
    if (to != null) {
      _instance.themeOption = normalizedThemeOption(to);
    }
    _instance.themeColorMode = normalizedThemeColorMode(
      settingsMap['ThemeColorMode'],
    );
    final stackedScrollEffect = normalizedBoolSetting(
      settingsMap['EnableStackedScrollEffect'],
      defaultValue: true,
    );
    _instance.enableStackedScrollEffect = stackedScrollEffect;
    _instance.enableContentTransitionMotion = normalizedBoolSetting(
      settingsMap['EnableContentTransitionMotion'],
      defaultValue: true,
    );
    _instance.enableNowPlayingOpenMotion = normalizedBoolSetting(
      settingsMap['EnableNowPlayingOpenMotion'],
      defaultValue: true,
    );
    _instance.enableInteractiveSurfaceMotion = normalizedBoolSetting(
      settingsMap['EnableInteractiveSurfaceMotion'],
      defaultValue: stackedScrollEffect,
    );
    _instance.enableCoverPointerSheen = normalizedBoolSetting(
      settingsMap['EnableCoverPointerSheen'],
      defaultValue: stackedScrollEffect,
    );
    _instance.enableDetailHeaderCollapseMotion = normalizedBoolSetting(
      settingsMap['EnableDetailHeaderCollapseMotion'],
      defaultValue: stackedScrollEffect,
    );
    _instance.enableDataTransitionMotion = normalizedBoolSetting(
      settingsMap['EnableDataTransitionMotion'],
      defaultValue: stackedScrollEffect,
    );
    _instance.alwaysShowNowPlayingControls = normalizedBoolSetting(
      settingsMap['AlwaysShowNowPlayingControls'],
      defaultValue: true,
    );
    _instance.alwaysShowNowPlayingTransport = normalizedBoolSetting(
      settingsMap['AlwaysShowNowPlayingTransport'],
      defaultValue: false,
    );
    _instance.circlePlaybackCover = normalizedBoolSetting(
      settingsMap['CirclePlaybackCover'],
      defaultValue: false,
    );
    _instance.pauseCoverScale = normalizedBoolSetting(
      settingsMap['PauseCoverScale'],
      defaultValue: true,
    );
    _instance.globalHotkeysEnabled = normalizedBoolSetting(
      settingsMap['GlobalHotkeysEnabled'],
      defaultValue: false,
    );
    _instance.inAppHotkeys = decodeInAppHotkeys(settingsMap['InAppHotkeys']);
    _instance.globalHotkeys = decodeGlobalHotkeys(settingsMap['GlobalHotkeys']);
  }

  static List<LyricSourceType> _normalizedOnlineLyricSourceOrder(
    Object? value,
  ) {
    final result = <LyricSourceType>[];
    if (value is Iterable) {
      for (final item in value) {
        final source = normalizedSettingEnumValue(item, LyricSourceType.values);
        if (source != null &&
            _onlineLyricSourceTypes.contains(source) &&
            !result.contains(source)) {
          result.add(source);
        }
      }
    }
    for (final source in _onlineLyricSourceTypes) {
      if (!result.contains(source)) result.add(source);
    }
    return result;
  }

  static Map<LyricSourceType, OnlineLyricSourceMode>
  _normalizedOnlineLyricSourceModes(Object? value) {
    final result = <LyricSourceType, OnlineLyricSourceMode>{
      for (final source in _onlineLyricSourceTypes)
        source: OnlineLyricSourceMode.auto,
    };
    if (value is Map) {
      for (final entry in value.entries) {
        final source = normalizedSettingEnumValue(
          entry.key,
          LyricSourceType.values,
        );
        if (source == null || !_onlineLyricSourceTypes.contains(source)) {
          continue;
        }
        final mode = normalizedSettingEnumValue(
          entry.value,
          OnlineLyricSourceMode.values,
        );
        if (mode != null) result[source] = mode;
      }
    }
    return result;
  }

  /// 旧配置 `OnlineLyricSourceEnabled` → 每源三态；空集合按旧逻辑保底第一个源。
  @visibleForTesting
  static Map<LyricSourceType, OnlineLyricSourceMode>
  onlineLyricSourceModesFromLegacyEnabled(
    Object? value,
    List<LyricSourceType> order,
  ) {
    final enabled = <LyricSourceType>{};
    if (value is Iterable) {
      for (final item in value) {
        final source = normalizedSettingEnumValue(item, LyricSourceType.values);
        if (source != null && _onlineLyricSourceTypes.contains(source)) {
          enabled.add(source);
        }
      }
    }
    // 旧版保证至少开一个源，迁移时保留这个行为。
    if (enabled.isEmpty) enabled.add(order.first);
    return {
      for (final source in _onlineLyricSourceTypes)
        source: enabled.contains(source)
            ? OnlineLyricSourceMode.auto
            : OnlineLyricSourceMode.off,
    };
  }

  static void _readLyricPreferenceSettings(Map<String, dynamic> settingsMap) {
    final sep = settingsMap['ArtistSeparator'];
    if (sep != null) {
      _instance.artistSeparator = normalizedArtistSeparators(sep);
    }
    final noSplit = settingsMap['ArtistNoSplitNames'];
    if (noSplit != null) {
      _instance.artistNoSplitNames = uniqueTextListItems(
        noSplit is Iterable ? noSplit.whereType<String>() : const <String>[],
      );
    }
    if (settingsMap['EnableFeatArtistSplit'] != null) {
      _instance.enableFeatArtistSplit = normalizedBoolSetting(
        settingsMap['EnableFeatArtistSplit'],
        defaultValue: false,
      );
    }
    if (settingsMap['ArtistAliases'] != null) {
      _instance.artistAliases = normalizedArtistAliases(
        settingsMap['ArtistAliases'],
      );
    }
    _instance.syncArtistSplitPattern();

    final modeValue = settingsMap['LyricMatchMode'];
    final llf = settingsMap['LocalLyricFirst'];
    _instance.lyricMatchMode =
        lyricMatchModeFromSettings(modeValue, llf) ??
        _instance.lyricMatchMode;

    final sourceOrder = settingsMap['OnlineLyricSourceOrder'];
    final sourceModes = settingsMap['OnlineLyricSourceModes'];
    final enabledSources = settingsMap['OnlineLyricSourceEnabled'];
    final legacyPreferred = settingsMap['PreferredOnlineSource'];
    if (sourceOrder != null) {
      _instance.onlineLyricSourceOrder = _normalizedOnlineLyricSourceOrder(
        sourceOrder,
      );
    } else if (legacyPreferred != null) {
      final preferred = normalizedSettingEnumValue(
        legacyPreferred,
        LyricSourceType.values,
        fallback: LyricSourceType.qq,
      )!;
      _instance.onlineLyricSourceOrder = [
        if (_onlineLyricSourceTypes.contains(preferred)) preferred,
        for (final source in _onlineLyricSourceTypes)
          if (source != preferred) source,
      ];
    }
    if (sourceModes != null) {
      _instance.onlineLyricSourceModes = _normalizedOnlineLyricSourceModes(
        sourceModes,
      );
    } else if (enabledSources != null) {
      _instance.onlineLyricSourceModes = onlineLyricSourceModesFromLegacyEnabled(
        enabledSources,
        _instance.onlineLyricSourceOrder,
      );
    } else if (legacyPreferred != null) {
      _instance.onlineLyricSourceModes = {
        for (final source in _onlineLyricSourceTypes)
          source: OnlineLyricSourceMode.auto,
      };
    }

    final st = settingsMap['ShowTranslation'];
    if (st != null) {
      _instance.showTranslation = normalizedBoolSetting(st, defaultValue: true);
    }
    final sr = settingsMap['ShowRomanization'];
    if (sr != null) {
      _instance.showRomanization = normalizedBoolSetting(
        sr,
        defaultValue: true,
      );
    }
    final klm = settingsMap['KeepLyricMetadata'];
    if (klm != null) {
      _instance.keepLyricMetadata = normalizedBoolSetting(
        klm,
        defaultValue: true,
      );
    }
    final lbw = settingsMap['LyricBalancedWrap'];
    if (lbw != null) {
      _instance.lyricBalancedWrap = normalizedBoolSetting(
        lbw,
        defaultValue: true,
      );
    }
  }

  static void _readLyricConversionAndDelaySettings(
    Map<String, dynamic> settingsMap,
  ) {
    final zcm = settingsMap['ZhConversionMode'];
    if (zcm != null) {
      final modeName = normalizedSettingEnumName(zcm);
      _instance.zhConversionMode =
          normalizedSettingEnumValue(zcm, ZhConversionMode.values) ??
          switch (modeName) {
            't2s' => ZhConversionMode.traditionalToSimplified,
            's2t' => ZhConversionMode.simplifiedToTraditional,
            _ => ZhConversionMode.none,
          };
    }

    final pwd = settingsMap['PromptWriteLyricToTagDelay'];
    if (pwd != null) {
      _instance.promptWriteLyricToTagDelay = normalizedBoundedIntSetting(
        pwd,
        defaultValue: 15,
        min: 5,
        max: 60,
      );
    }

    final lwm = settingsMap['LyricWriteMode'];
    if (lwm != null) {
      _instance.lyricWriteMode = normalizedSettingEnumValue(
        lwm,
        LyricWriteMode.values,
        fallback: LyricWriteMode.ask,
      )!;
    } else if (normalizedBoolSetting(
      settingsMap['AutoWriteLyricToTag'],
      defaultValue: false,
    )) {
      _instance.lyricWriteMode = LyricWriteMode.auto;
    } else {
      _instance.lyricWriteMode = LyricWriteMode.ask;
    }

    final awd = settingsMap['AutoWriteLyricToTagDelay'];
    if (awd != null) {
      _instance.autoWriteLyricToTagDelay = normalizedBoundedIntSetting(
        awd,
        defaultValue: 30,
        min: 10,
        max: 120,
      );
    }

    _instance.writeTtmlLyricToTag = normalizedBoolSetting(
      settingsMap['WriteTtmlLyricToTag'],
      defaultValue: true,
    );
  }

  static void _readLyricTagSettings(Map<String, dynamic> settingsMap) {
    final ltwf = settingsMap['LyricTagWordFormat'];
    if (ltwf != null) {
      _instance.lyricTagWordFormat = normalizedSettingEnumValue(
        ltwf,
        LyricTagWordFormat.values,
        fallback: LyricTagWordFormat.enhanced,
      )!;
    }

    final ltit = settingsMap['LyricTagIncludeTranslation'];
    if (ltit != null) {
      _instance.lyricTagIncludeTranslation = normalizedBoolSetting(
        ltit,
        defaultValue: true,
      );
    }

    final ltir = settingsMap['LyricTagIncludeRomanization'];
    if (ltir != null) {
      _instance.lyricTagIncludeRomanization = normalizedBoolSetting(
        ltir,
        defaultValue: true,
      );
    }

    final asel = settingsMap['AutoSaveExternalLyric'];
    if (asel != null) {
      _instance.autoSaveExternalLyric = normalizedBoolSetting(
        asel,
        defaultValue: false,
      );
    }
  }

  static void _readMaterialScrobbleSettings(Map<String, dynamic> settingsMap) {
    final umyl = settingsMap['UseMaterialYouForLyrics'];
    if (umyl != null) {
      _instance.useMaterialYouForLyrics = normalizedBoolSetting(
        umyl,
        defaultValue: false,
      );
    }

    final umypb = settingsMap['UseMaterialYouForProgressBar'];
    if (umypb != null) {
      _instance.useMaterialYouForProgressBar = normalizedBoolSetting(
        umypb,
        defaultValue: false,
      );
    }

    final ssb = settingsMap['ShowSpectrumBar'];
    if (ssb != null) {
      _instance.showSpectrumBar = normalizedBoolSetting(
        ssb,
        defaultValue: false,
      );
    }

    final umysb = settingsMap['UseMaterialYouForSpectrumBar'];
    if (umysb != null) {
      _instance.useMaterialYouForSpectrumBar = normalizedBoolSetting(
        umysb,
        defaultValue: false,
      );
    }

    final umyt = settingsMap['UseMaterialYouForTransition'];
    if (umyt != null) {
      _instance.useMaterialYouForTransition = normalizedBoolSetting(
        umyt,
        defaultValue: false,
      );
    }

    final umyc = settingsMap['UseMaterialYouForControls'];
    if (umyc != null) {
      _instance.useMaterialYouForControls = normalizedBoolSetting(
        umyc,
        defaultValue: false,
      );
    }

    final kp = settingsMap['KeepPitch'];
    if (kp != null) {
      _instance.keepPitch = normalizedBoolSetting(kp, defaultValue: true);
    }

    _instance.lastFmEnabled = normalizedBoolSetting(
      settingsMap['LastFmEnabled'],
      defaultValue: false,
    );

    if (settingsMap.containsKey('WavyBarEnabledModes')) {
      _instance.wavyBarEnabledModes = normalizedWavyBarEnabledModes(
        settingsMap['WavyBarEnabledModes'],
      );
    }
  }

  static void _readCoverColorSettings(Map<String, dynamic> settingsMap) {
    final tbla = settingsMap['TopBarLyricAnimation'];
    if (tbla != null) {
      final storedName = normalizedSettingEnumName(tbla);
      _instance.topBarLyricAnimation = switch (storedName) {
        'flipx' => TopBarLyricAnimation.slideLeft,
        'flipy' => TopBarLyricAnimation.slideRight,
        _ => normalizedSettingEnumValue(
          tbla,
          TopBarLyricAnimation.values,
          fallback: TopBarLyricAnimation.slideUp,
        )!,
      };
    }

    final ecce = settingsMap['EnableCoverColorExtraction'];
    if (ecce != null) {
      _instance.enableCoverColorExtraction = normalizedBoolSetting(
        ecce,
        defaultValue: true,
      );
    }

    if (settingsMap.containsKey('CustomCoverColor')) {
      _instance.customCoverColor = normalizedOptionalColorSetting(
        settingsMap['CustomCoverColor'],
      );
    }

    final storedSource = normalizedThemeColorSource(
      settingsMap['ThemeColorSource'],
    );
    if (storedSource != null) {
      _instance.themeColorSource = storedSource;
      _instance.enableCoverColorExtraction =
          storedSource == ThemeColorSource.cover;
    } else if (settingsMap.containsKey('EnableCoverColorExtraction') ||
        settingsMap.containsKey('CustomCoverColor')) {
      if (_instance.enableCoverColorExtraction) {
        _instance.themeColorSource = ThemeColorSource.cover;
      } else if (_instance.customCoverColor != null) {
        _instance.themeColorSource = ThemeColorSource.custom;
      } else {
        _instance.themeColorSource = ThemeColorSource.system;
      }
    }
  }

  static void _readBackgroundGlassSettings(Map<String, dynamic> settingsMap) {
    _instance.appBackgroundImagePath = normalizedPathSetting(
      settingsMap['AppBackgroundImagePath'],
    );
    final backgroundOpacity = settingsMap['AppBackgroundImageOpacity'];
    _instance.appBackgroundImageOpacity = backgroundOpacity is num
        ? backgroundOpacity.clamp(0.1, 0.6).toDouble()
        : 0.22;
    final backgroundBlur = settingsMap['AppBackgroundImageBlur'];
    _instance.appBackgroundImageBlur = backgroundBlur is num
        ? backgroundBlur.clamp(0.0, 30.0).toDouble()
        : 0.0;
    _instance.appWindowTransparent = normalizedBoolSetting(
      settingsMap['AppWindowTransparent'],
      defaultValue: false,
    );
    final windowOpacity = settingsMap['AppWindowOpacity'];
    _instance.appWindowOpacity = windowOpacity is num
        ? windowOpacity.clamp(0.1, 1.0).toDouble()
        : 1.0;
    final windowBlur = settingsMap['AppWindowBlur'];
    _instance.appWindowBlur = windowBlur is num
        ? windowBlur.clamp(0.0, 30.0).toDouble()
        : 0.0;
    _instance.enableTitleBarFrostedGlass = normalizedBoolSetting(
      settingsMap['EnableTitleBarFrostedGlass'],
      defaultValue: false,
    );
    _instance.enableSidebarFrostedGlass = normalizedBoolSetting(
      settingsMap['EnableSidebarFrostedGlass'],
      defaultValue: false,
    );
  }

  static void _readWindowPlaybackSettings(Map<String, dynamic> settingsMap) {
    final sizeStr = settingsMap['WindowSize'];
    if (sizeStr != null) {
      final size = normalizedWindowSizeSetting(sizeStr);
      _instance.windowSize = Size(size.width, size.height);
    }

    final position = normalizedWindowPositionSetting(
      settingsMap['WindowPosition'],
    );
    if (position != null) {
      _instance.windowPosition = Offset(position.x, position.y);
    }

    _instance.windowPlacementPx = normalizedWindowPlacementPxSetting(
      settingsMap['WindowPlacementPx'],
    );

    final isMaximized = settingsMap['IsWindowMaximized'];
    if (isMaximized != null) {
      _instance.isWindowMaximized = normalizedBoolSetting(
        isMaximized,
        defaultValue: false,
      );
    }

    _instance.windowCloseBehavior =
        normalizedSettingEnumValue(
          settingsMap['WindowCloseBehavior'],
          WindowCloseBehavior.values,
        ) ??
        WindowCloseBehavior.exit;
    _instance.windowCloseBehaviorChosen = normalizedBoolSetting(
      settingsMap['WindowCloseBehaviorChosen'],
      defaultValue: false,
    );
    _instance.windowAlwaysOnTop = normalizedBoolSetting(
      settingsMap['WindowAlwaysOnTop'],
      defaultValue: false,
    );
    _instance.preventSleepOnNowPlaying = normalizedBoolSetting(
      settingsMap['PreventSleepOnNowPlaying'],
      defaultValue: false,
    );
    _instance.aggressiveMemoryTrim = normalizedBoolSetting(
      settingsMap['AggressiveMemoryTrim'],
      defaultValue: false,
    );
    _instance.rememberPlaybackPosition = normalizedBoolSetting(
      settingsMap['RememberPlaybackPosition'],
      defaultValue: false,
    );
    _instance.midiSoundfontPath = normalizedPathSetting(
      settingsMap['MidiSoundfontPath'],
    );
  }

  static void _readDesktopLyricVisibilitySettings(
    Map<String, dynamic> settingsMap,
  ) {
    final sdlr = settingsMap['ShowDesktopLyricRoman'];
    if (sdlr != null) {
      _instance.showDesktopLyricRoman = normalizedBoolSetting(
        sdlr,
        defaultValue: true,
      );
    }

    final dlrp = settingsMap['DesktopLyricRomanPosition'];
    if (dlrp != null) {
      _instance.desktopLyricRomanPosition = normalizedBoundedIntSetting(
        dlrp,
        defaultValue: 1,
        min: 0,
        max: 2,
      );
    }

    final dst = settingsMap['DesktopShowTranslation'];
    if (dst != null) {
      _instance.desktopShowTranslation = normalizedBoolSetting(
        dst,
        defaultValue: true,
      );
    }

    final dltp = settingsMap['DesktopLyricTranslationPosition'];
    if (dltp != null) {
      _instance.desktopLyricTranslationPosition = normalizedBoundedIntSetting(
        dltp,
        defaultValue: 1,
        min: 0,
        max: 1,
      );
    }

    final dsnp = settingsMap['DesktopShowNowPlayingInfo'];
    if (dsnp != null) {
      _instance.desktopShowNowPlayingInfo = normalizedBoolSetting(
        dsnp,
        defaultValue: true,
      );
    }

    final dash = settingsMap['DesktopAutoHideSongInfo'];
    if (dash != null) {
      _instance.desktopAutoHideSongInfo = normalizedBoolSetting(
        dash,
        defaultValue: false,
      );
    }

    final dsnsp = settingsMap['DesktopShowNextSongPreview'];
    if (dsnsp != null) {
      _instance.desktopShowNextSongPreview = normalizedBoolSetting(
        dsnsp,
        defaultValue: false,
      );
    }
    final ddm = settingsMap['DesktopDuetMode'];
    if (ddm != null) {
      _instance.desktopDuetMode = normalizedBoolSetting(
        ddm,
        defaultValue: false,
      );
    }
  }

  static void _readDesktopLyricBehaviorSettings(
    Map<String, dynamic> settingsMap,
  ) {
    final dhop = settingsMap['DesktopHideOnPause'];
    if (dhop != null) {
      _instance.desktopHideOnPause = normalizedBoolSetting(
        dhop,
        defaultValue: false,
      );
    }

    final dhh = settingsMap['DesktopHoverHide'];
    if (dhh != null) {
      _instance.desktopHoverHide = normalizedBoolSetting(
        dhh,
        defaultValue: false,
      );
    }

    final dhu = settingsMap['DesktopHoverUnlock'];
    if (dhu != null) {
      _instance.desktopHoverUnlock = normalizedBoolSetting(
        dhu,
        defaultValue: true,
      );
    }

    final dfh = settingsMap['DesktopFullscreenHide'];
    if (dfh != null) {
      _instance.desktopFullscreenHide = normalizedBoolSetting(
        dfh,
        defaultValue: false,
      );
    }

    final des = settingsMap['DesktopEnableStroke'];
    if (des != null) {
      _instance.desktopEnableStroke = normalizedBoolSetting(
        des,
        defaultValue: true,
      );
    }

    final dsc = settingsMap['DesktopStrokeColor'];
    if (dsc is int) {
      _instance.desktopStrokeColor = dsc.toUnsigned(32);
    }

    final dept = settingsMap['DesktopEnablePinTop'];
    if (dept != null) {
      _instance.desktopEnablePinTop = normalizedBoolSetting(
        dept,
        defaultValue: true,
      );
    }

    final dle = settingsMap['DesktopLyricEnabled'];
    if (dle != null) {
      _instance.desktopLyricEnabled = normalizedBoolSetting(
        dle,
        defaultValue: false,
      );
    }

    final dler = settingsMap['DesktopLyricRestoreOnLaunch'];
    if (dler != null) {
      _instance.desktopLyricRestoreOnLaunch = normalizedBoolSetting(
        dler,
        defaultValue: false,
      );
    }
  }

  static void _readDesktopLyricLayoutSettings(
    Map<String, dynamic> settingsMap,
  ) {
    final dvu = settingsMap['DesktopUseVerticalDisplayMode'];
    if (dvu != null) {
      _instance.desktopUseVerticalDisplayMode = normalizedBoolSetting(
        dvu,
        defaultValue: false,
      );
    }

    final dsdl = settingsMap['DesktopShowDoubleLine'];
    if (dsdl != null) {
      _instance.desktopShowDoubleLine = normalizedBoolSetting(
        dsdl,
        defaultValue: false,
      );
    }

    final dum = settingsMap['DesktopUseMultiLineMode'];
    if (dum != null) {
      _instance.desktopUseMultiLineMode = normalizedBoolSetting(
        dum,
        defaultValue: false,
      );
    }
    if (_instance.desktopUseMultiLineMode) {
      _instance.desktopShowDoubleLine = false;
    }

    final dhpl = settingsMap['DesktopHidePlayedLines'];
    if (dhpl != null) {
      _instance.desktopHidePlayedLines = normalizedBoolSetting(
        dhpl,
        defaultValue: false,
      );
    }
  }

  static void _readDesktopLyricTypographySettings(
    Map<String, dynamic> settingsMap,
  ) {
    final dls = settingsMap['DesktopLyricFontSize'];
    if (dls is num && dls.isFinite) {
      _instance.desktopLyricFontSize = dls.clamp(12, 60).toDouble();
    }

    final dlg = settingsMap['DesktopLineGap'];
    if (dlg is num) {
      _instance.desktopLineGap = dlg.clamp(0, 16).toDouble();
    }

    final dts = settingsMap['DesktopTranslationFontSize'];
    if (dts is num && dts.isFinite) {
      _instance.desktopTranslationFontSize = dts.clamp(8, 48).toDouble();
    }

    final dlfw = settingsMap['DesktopLyricFontWeight'];
    if (dlfw is num && dlfw.isFinite) {
      _instance.desktopLyricFontWeight = dlfw.toInt().clamp(100, 900);
    }

    final dbo = settingsMap['DesktopBackgroundOpacity'];
    if (dbo is num && dbo.isFinite) {
      _instance.desktopBackgroundOpacity = dbo.clamp(0.0, 1.0).toDouble();
    }

    final dfo = settingsMap['DesktopFontOpacity'];
    if (dfo is num) {
      _instance.desktopFontOpacity = dfo.clamp(0, 1).toDouble();
    }

    final dlta = settingsMap['DesktopLyricTextAlign'];
    if (dlta is num && dlta.isFinite) {
      _instance.desktopLyricTextAlign = dlta.toInt().clamp(0, 3);
    }
    if (!_instance.desktopShowDoubleLine &&
        _instance.desktopLyricTextAlign == 3) {
      _instance.desktopLyricTextAlign = 1;
    }
  }

  static void _readDesktopLyricColorSettings(Map<String, dynamic> settingsMap) {
    _instance.desktopLyricAnimation =
        DesktopLyricAnimation.fromString(
          settingsMap['DesktopLyricAnimation']?.toString() ?? '',
        ) ??
        DesktopLyricAnimation.slideUp;
    _instance.desktopMultiLineAnimation =
        LyricStaggerStyle.fromString(
          settingsMap['DesktopMultiLineAnimation']?.toString() ?? '',
        ) ??
        LyricStaggerStyle.smooth;

    if (settingsMap.containsKey('DesktopPlayedColor') ||
        settingsMap.containsKey('DesktopTextColor')) {
      _instance.desktopPlayedColor = normalizedOptionalColorSetting(
        settingsMap.containsKey('DesktopPlayedColor')
            ? settingsMap['DesktopPlayedColor']
            : settingsMap['DesktopTextColor'],
      );
    }
    if (settingsMap.containsKey('DesktopUnplayedColor')) {
      _instance.desktopUnplayedColor = normalizedOptionalColorSetting(
        settingsMap['DesktopUnplayedColor'],
      );
    }

    final dftc = settingsMap['DesktopFollowThemeColor'];
    if (dftc != null) {
      _instance.desktopFollowThemeColor = normalizedBoolSetting(
        dftc,
        defaultValue: true,
      );
    }

    final difc = settingsMap['DesktopIconFollowThemeColor'];
    if (difc != null) {
      _instance.desktopIconFollowThemeColor = normalizedBoolSetting(
        difc,
        defaultValue: true,
      );
    }

    _instance.desktopLyricBrightnessMode =
        DesktopLyricBrightnessMode.fromString(
          settingsMap['DesktopLyricBrightnessMode']?.toString(),
        ) ??
        DesktopLyricBrightnessMode.follow;
  }

  static void _readFontSettings(Map<String, dynamic> settingsMap) {
    final ff = settingsMap['FontFamily'];
    final fp = settingsMap['FontPath'];
    if (ff != null || fp != null) {
      final fontFamily = normalizedStringSetting(ff);
      final fontPath = normalizedPathSetting(fp);
      if (fontFamily == null || fontPath == null) {
        _instance.fontFamily = null;
        _instance.fontPath = null;
      } else {
        _instance.fontFamily = fontFamily;
        _instance.fontPath = fontPath;
      }
    }

    final lff = settingsMap['LyricFontFamily'];
    final lfp = settingsMap['LyricFontPath'];
    if (lff != null || lfp != null) {
      final fontFamily = normalizedStringSetting(lff);
      final fontPath = normalizedPathSetting(lfp);
      if (fontFamily == null || fontPath == null) {
        _instance.lyricFontFamily = null;
        _instance.lyricFontPath = null;
      } else {
        _instance.lyricFontFamily = fontFamily;
        _instance.lyricFontPath = fontPath;
      }
    }

    if (settingsMap.containsKey('LyricFontFollowsUi')) {
      _instance.lyricFontFollowsUi = normalizedBoolSetting(
        settingsMap['LyricFontFollowsUi'],
        defaultValue: true,
      );
    } else {
      _instance.lyricFontFollowsUi = _instance.lyricFontFamily == null;
    }
  }

  static Future<void> readFromJson() => readSettingsFile(
    'settings.json',
    _readFromSettingsMap,
    snapshot: () => _instance._settingsMap(_instance.isWindowMaximized),
  );

  static Future<void> _acquireLock(
    RandomAccessFile lock,
    Stopwatch wait,
  ) async {
    while (wait.elapsed < _lockWait) {
      try {
        await lock.lock(FileLock.exclusive);
        return;
      } on FileSystemException catch (err) {
        // Windows ERROR_LOCK_VIOLATION，其他错误直接返回给调用方。
        if (err.osError?.errorCode != 33) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
    throw TimeoutException('等待设置文件锁超时', _lockWait);
  }

  static Future<T> _withSettingsFile<T>(
    String name,
    Future<T> Function(File) action,
  ) async {
    final wait = Stopwatch()..start();
    final previous = _settingsQueues[name];
    final done = Completer<void>();
    _settingsQueues[name] = done.future;
    try {
      if (previous != null) await previous.timeout(_lockWait);
      final dir = await _settingsDirectory();
      final source = File(path.join(dir.path, name));
      // 原子替换会换掉文件句柄，锁必须放在独立文件上。
      final lockFile = File('${source.path}.lock');
      RandomAccessFile lock;
      try {
        lock = await lockFile.open(mode: FileMode.append);
      } on PathNotFoundException {
        await dir.create(recursive: true);
        lock = await lockFile.open(mode: FileMode.append);
      }
      try {
        await _acquireLock(lock, wait);
        return await action(source);
      } finally {
        await lock.close();
      }
    } finally {
      // 排队超时也不能让后续请求越过仍在写盘的前一个请求。
      done.complete(previous);
    }
  }

  static Map<String, dynamic> _decodeSettings(String text) {
    final map = jsonDecode(text);
    if (map is! Map<String, dynamic>) {
      throw const FormatException('Expected a settings object');
    }
    return map;
  }

  static Future<void> readSettingsFile(
    String name,
    FutureOr<void> Function(Map<String, dynamic>) apply, {
    Future<void> Function()? finishLoading,
    required Map<String, Object?> Function() snapshot,
  }) async {
    List<int>? original;
    var backupPending = false;
    var readFailed = false;
    try {
      await _withSettingsFile(name, (source) async {
        if (!await source.exists()) return;
        final bytes = await source.readAsBytes();
        original = bytes;
        try {
          await apply(_decodeSettings(utf8.decode(bytes)));
        } catch (err, trace) {
          log.settings.error(
            'legacy',
            '$name 读取失败 (${err.runtimeType})',
            stackTrace: trace,
          );
          backupPending = !await _recoverSettings(source, bytes, err, apply);
        }
      });
    } on TimeoutException {
      readFailed = true;
      _startupNotices.add('$name 正被占用，读取超时，请稍后重新启动');
    } on FileSystemException catch (err, trace) {
      readFailed = true;
      log.settings.error(
        'legacy',
        '$name 读取失败 (${err.runtimeType})',
        stackTrace: trace,
      );
      _startupNotices.add('$name 读取失败，请检查磁盘空间和权限');
    }
    if (finishLoading != null) await finishLoading();
    if (readFailed && _snapshots.containsKey(name)) return;
    _snapshots[name] = (
      local: jsonEncode(snapshot()),
      original: original,
      backupPending: backupPending,
    );
  }

  static Future<bool> _recoverSettings(
    File source,
    List<int> bytes,
    Object err,
    FutureOr<void> Function(Map<String, dynamic>) apply,
  ) async {
    final name = path.basename(source.path);
    String? backup;
    try {
      backup = await _backupSettingsFile(source, bytes);
    } catch (backupErr, backupTrace) {
      log.settings.error(
        'legacy',
        '$name 备份失败 (${backupErr.runtimeType})',
        stackTrace: backupTrace,
      );
    }
    _startupNotices.add(
      backup == null
          ? '$name 读取和备份失败，已暂停保存该文件，请检查磁盘空间和权限后重新保存'
          : '部分设置无法读取，原文件已备份为 $backup',
    );
    if (err is FormatException) {
      try {
        final text = utf8.decode(bytes, allowMalformed: true);
        final recovered = _recoverSettingsFields(text);
        if (recovered.isNotEmpty) await apply(recovered);
      } catch (error, stack) {
        log.settings.error(
          'legacy',
          '$name 恢复失败 (${error.runtimeType})',
          stackTrace: stack,
        );
      }
    }
    return backup != null;
  }

  static Future<String> _backupSettingsFile(
    File source,
    List<int> bytes,
  ) async {
    var target = File('${source.path}.bak');
    for (var i = 1; await target.exists(); i++) {
      if (listEquals(bytes, await target.readAsBytes())) {
        return path.basename(target.path);
      }
      target = File('${source.path}.$i.bak');
    }
    final tmp = File('${target.path}.tmp.$pid');
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(target.path);
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      rethrow;
    }
    return path.basename(target.path);
  }

  // 仅在整份 JSON 解码失败后，逐个解码边界清晰的顶层字段。
  static Map<String, dynamic> _recoverSettingsFields(String text) {
    final result = <String, dynamic>{};
    final input = text.trimLeft();
    if (!input.startsWith('{')) return result;
    var start = 1;
    var depth = 0;
    var quoted = false;
    for (var i = start; i <= input.length; i++) {
      final c = i == input.length ? '}' : input[i];
      if (quoted) {
        if (c == '\\') i++;
        if (c == '"') quoted = false;
      } else if (c == '"') {
        quoted = true;
      } else if (c == '{' || c == '[') {
        depth++;
      } else if (depth == 0 && (c == ',' || c == '}')) {
        try {
          final field = input.substring(start, i);
          if (!field.contains('\uFFFD')) result.addAll(jsonDecode('{$field}'));
        } on FormatException {
          // 跳过坏字段，继续读下一个。
        }
        if (c == '}') break;
        start = i + 1;
      } else if (c == '}' || c == ']') {
        if (depth == 0) break;
        depth--;
      }
    }
    return result;
  }

  static void _mergeChanges(
    Map<String, dynamic> disk,
    Map<String, dynamic> before,
    Map<String, dynamic> after,
  ) {
    for (final key in before.keys) {
      if (!after.containsKey(key)) disk.remove(key);
    }
    final previousTrack = before['lastAudioPath'];
    final storedTrack = disk['lastAudioPath'];
    for (final entry in after.entries) {
      final key = entry.key;
      final old = before[key];
      final value = entry.value;
      // 换歌时整组替换队列和进度，避免把旧歌进度写到新歌。
      if (previousTrack != null && key.startsWith('last')) {
        if (previousTrack != after['lastAudioPath']) {
          disk[key] = value;
          continue;
        }
        if (storedTrack != previousTrack) continue;
      }
      if (old is Map<String, dynamic> && value is Map<String, dynamic>) {
        final current = disk[key];
        if (current is Map<String, dynamic>) {
          _mergeChanges(current, old, value);
          continue;
        }
      }
      if (old == value && before.containsKey(key)) continue;
      if ((old is List || old is Map) && jsonEncode(old) == jsonEncode(value)) {
        continue;
      }
      disk[key] = value;
    }
  }

  static Future<String?> _settingsToWrite(
    File source,
    _SettingsSnapshot? base,
    String content,
  ) async {
    final List<int> bytes;
    try {
      bytes = await source.readAsBytes();
    } on PathNotFoundException {
      return content;
    }
    if (base != null && listEquals(bytes, base.original)) {
      if (base.backupPending) await _backupSettingsFile(source, bytes);
      return content;
    }
    final Map<String, dynamic> disk;
    try {
      final text = utf8.decode(bytes);
      if (text == base?.local) return content;
      disk = _decodeSettings(text);
    } on FormatException {
      await _backupSettingsFile(source, bytes);
      return content;
    }
    if (base == null) return content;
    if (content == base.local) return null;
    _mergeChanges(disk, _decodeSettings(base.local), _decodeSettings(content));
    return jsonEncode(disk);
  }

  static Future<bool> writeSettingsFile(String name, String content) async {
    try {
      return await _withSettingsFile(name, (source) async {
        final output = await _settingsToWrite(source, _snapshots[name], content);
        if (output == null) return true;
        await _writeTextFileAtomicallyNow(source.path, output);
        // 合进来的其他实例设置不算本地修改。
        _snapshots[name] = (local: content, original: null, backupPending: false);
        return true;
      });
    } on TimeoutException {
      final message = '$name 正被占用，设置未保存，请稍后重试';
      log.settings.error('legacy', message);
      showTextOnSnackBar(message, variant: ToastVariant.error);
      return false;
    } on FileSystemException catch (err, trace) {
      log.settings.error(
        'legacy',
        '$name 保存失败 (${err.runtimeType})',
        stackTrace: trace,
      );
      return false;
    }
  }

  Map<String, Object?> _themeMotionHotkeySettingsMap() => {
    'Version': version,
    'ThemeOption': themeOption.index,
    'ThemeColorMode': themeColorMode.name,
    'EnableStackedScrollEffect': enableStackedScrollEffect,
    'EnableContentTransitionMotion': enableContentTransitionMotion,
    'EnableNowPlayingOpenMotion': enableNowPlayingOpenMotion,
    'EnableInteractiveSurfaceMotion': enableInteractiveSurfaceMotion,
    'EnableCoverPointerSheen': enableCoverPointerSheen,
    'EnableDetailHeaderCollapseMotion': enableDetailHeaderCollapseMotion,
    'EnableDataTransitionMotion': enableDataTransitionMotion,
    'AlwaysShowNowPlayingControls': alwaysShowNowPlayingControls,
    'AlwaysShowNowPlayingTransport': alwaysShowNowPlayingTransport,
    'CirclePlaybackCover': circlePlaybackCover,
    'PauseCoverScale': pauseCoverScale,
    ...encodeHotkeySettings(
      globalEnabled: globalHotkeysEnabled,
      inApp: inAppHotkeys,
      global: globalHotkeys,
    ),
  };

  Map<String, Object?> _lyricSettingsMap() => {
    'ArtistSeparator': artistSeparator,
    'ArtistNoSplitNames': artistNoSplitNames,
    'EnableFeatArtistSplit': enableFeatArtistSplit,
    'ArtistAliases': artistAliases,
    'LyricMatchMode': lyricMatchMode.name,
    'OnlineLyricSourceOrder': [
      for (final source in onlineLyricSourceOrder) source.name,
    ],
    'OnlineLyricSourceModes': {
      for (final source in _onlineLyricSourceTypes)
        source.name:
            (onlineLyricSourceModes[source] ?? OnlineLyricSourceMode.auto).name,
    },
    'ShowTranslation': showTranslation,
    'ShowRomanization': showRomanization,
    'KeepLyricMetadata': keepLyricMetadata,
    'LyricBalancedWrap': lyricBalancedWrap,
    'ZhConversionMode': zhConversionMode.name,
    'PromptWriteLyricToTagDelay': promptWriteLyricToTagDelay,
    'LyricWriteMode': lyricWriteMode.name,
    'AutoWriteLyricToTag': lyricWriteMode == LyricWriteMode.auto,
    'AutoWriteLyricToTagDelay': autoWriteLyricToTagDelay,
    'WriteTtmlLyricToTag': writeTtmlLyricToTag,
    'LyricTagWordFormat': lyricTagWordFormat.name,
    'LyricTagIncludeTranslation': lyricTagIncludeTranslation,
    'LyricTagIncludeRomanization': lyricTagIncludeRomanization,
    'AutoSaveExternalLyric': autoSaveExternalLyric,
  };

  Map<String, Object?> _desktopLyricSettingsMap() => {
    'DesktopLyricEnabled': desktopLyricEnabled,
    'DesktopLyricRestoreOnLaunch': desktopLyricRestoreOnLaunch,
    'ShowDesktopLyricRoman': showDesktopLyricRoman,
    'DesktopLyricRomanPosition': desktopLyricRomanPosition,
    'DesktopShowTranslation': desktopShowTranslation,
    'DesktopLyricTranslationPosition': desktopLyricTranslationPosition,
    'DesktopShowNowPlayingInfo': desktopShowNowPlayingInfo,
    'DesktopAutoHideSongInfo': desktopAutoHideSongInfo,
    'DesktopShowNextSongPreview': desktopShowNextSongPreview,
    'DesktopDuetMode': desktopDuetMode,
    'DesktopHideOnPause': desktopHideOnPause,
    'DesktopHoverHide': desktopHoverHide,
    'DesktopHoverUnlock': desktopHoverUnlock,
    'DesktopFullscreenHide': desktopFullscreenHide,
    'DesktopEnableStroke': desktopEnableStroke,
    'DesktopStrokeColor': desktopStrokeColor,
    'DesktopEnablePinTop': desktopEnablePinTop,
    'DesktopUseVerticalDisplayMode': desktopUseVerticalDisplayMode,
    'DesktopShowDoubleLine': desktopShowDoubleLine,
    'DesktopUseMultiLineMode': desktopUseMultiLineMode,
    'DesktopHidePlayedLines': desktopHidePlayedLines,
    'DesktopLineGap': desktopLineGap,
    'DesktopLyricFontSize': desktopLyricFontSize,
    'DesktopTranslationFontSize': desktopTranslationFontSize,
    'DesktopLyricFontWeight': desktopLyricFontWeight,
    'DesktopBackgroundOpacity': desktopBackgroundOpacity,
    'DesktopFontOpacity': desktopFontOpacity,
    'DesktopLyricTextAlign': desktopLyricTextAlign,
    'DesktopLyricAnimation': desktopLyricAnimation.name,
    'DesktopMultiLineAnimation': desktopMultiLineAnimation.name,
    'DesktopPlayedColor': desktopPlayedColor,
    'DesktopUnplayedColor': desktopUnplayedColor,
    'DesktopFollowThemeColor': desktopFollowThemeColor,
    'DesktopIconFollowThemeColor': desktopIconFollowThemeColor,
    'DesktopLyricBrightnessMode': desktopLyricBrightnessMode.name,
  };

  Map<String, Object?> _materialAppearanceSettingsMap() => {
    'UseMaterialYouForLyrics': useMaterialYouForLyrics,
    'UseMaterialYouForProgressBar': useMaterialYouForProgressBar,
    'UseMaterialYouForTransition': useMaterialYouForTransition,
    'UseMaterialYouForControls': useMaterialYouForControls,
    'KeepPitch': keepPitch,
    'LastFmEnabled': lastFmEnabled,
    'WavyBarEnabledModes': NowPlayingMode.toList(wavyBarEnabledModes),
    'ShowSpectrumBar': showSpectrumBar,
    'UseMaterialYouForSpectrumBar': useMaterialYouForSpectrumBar,
    'TopBarLyricAnimation': topBarLyricAnimation.name,
    'EnableCoverColorExtraction': enableCoverColorExtraction,
    'ThemeColorSource': themeColorSource.name,
    'CustomCoverColor': customCoverColor,
    'AppBackgroundImagePath': appBackgroundImagePath,
    'AppBackgroundImageOpacity': appBackgroundImageOpacity,
    'AppBackgroundImageBlur': appBackgroundImageBlur,
    'AppWindowTransparent': appWindowTransparent,
    'AppWindowOpacity': appWindowOpacity,
    'AppWindowBlur': appWindowBlur,
    'EnableTitleBarFrostedGlass': enableTitleBarFrostedGlass,
    'EnableSidebarFrostedGlass': enableSidebarFrostedGlass,
  };

  Map<String, Object?> _windowFontPlaybackSettingsMap() => {
    'WindowCloseBehavior': windowCloseBehavior.name,
    'WindowCloseBehaviorChosen': windowCloseBehaviorChosen,
    'WindowAlwaysOnTop': windowAlwaysOnTop,
    'FontFamily': fontFamily,
    'FontPath': fontPath,
    'LyricFontFollowsUi': lyricFontFollowsUi,
    'LyricFontFamily': lyricFontFamily,
    'LyricFontPath': lyricFontPath,
    'PreventSleepOnNowPlaying': preventSleepOnNowPlaying,
    'AggressiveMemoryTrim': aggressiveMemoryTrim,
    'RememberPlaybackPosition': rememberPlaybackPosition,
    'MidiSoundfontPath': midiSoundfontPath,
  };

  Map<String, Object?> _settingsMap(bool maximized) {
    final position = windowPosition;
    final placement = windowPlacementPx;
    return {
      ..._themeMotionHotkeySettingsMap(),
      ..._lyricSettingsMap(),
      ..._desktopLyricSettingsMap(),
      ..._materialAppearanceSettingsMap(),
      'IsWindowMaximized': maximized,
      ..._windowFontPlaybackSettingsMap(),
      'WindowSize': encodedWindowSizeSetting(
        windowSize.width,
        windowSize.height,
      ),
      if (position != null)
        'WindowPosition': encodedWindowPositionSetting(
          position.dx,
          position.dy,
        ),
      if (placement != null)
        'WindowPlacementPx': encodedWindowPlacementPxSetting(
          placement.x,
          placement.y,
          placement.width,
          placement.height,
        ),
    };
  }

  Future<bool> _writeSettingsFile({
    required bool isMaximized,
    required bool isFullScreen,
    required bool isMinimized,
  }) async {
    Size sizeToSave = windowSize;
    Offset? positionToSave = windowPosition;
    if (!isMaximized && !isFullScreen && !isMinimized) {
      final currentSize = await windowManager.getSize();
      if (currentSize.width >= minimumWindowSizeSetting.width &&
          currentSize.height >= minimumWindowSizeSetting.height) {
        sizeToSave = currentSize;
      }
      positionToSave = await windowManager.getPosition();
      try {
        final hwnd = await windowManager.getId();
        final rect = hwnd > 0 ? windowsWindowPhysicalRect(hwnd) : null;
        // 拿不到物理矩形时保留上一次记录的值，避免丢失可用位置
        if (rect != null) {
          windowPlacementPx = rect;
        }
      } catch (_) {
        // window_manager 不可用（如测试环境）时跳过
      }
    }
    final normalizedSize = normalizedWindowSizeSetting([
      sizeToSave.width,
      sizeToSave.height,
    ]);
    windowSize = Size(normalizedSize.width, normalizedSize.height);
    windowPosition = positionToSave;
    return writeSettingsFile(
      'settings.json',
      json.encode(_settingsMap(isMaximized)),
    );
  }

  Future<bool> saveSettings() async {
    try {
      final isMaximized = await windowManager.isMaximized();
      final isFullScreen = await windowManager.isFullScreen();
      final isMinimized = await windowManager.isMinimized();
      return await _writeSettingsFile(
        isMaximized: isMaximized,
        isFullScreen: isFullScreen,
        isMinimized: isMinimized,
      );
    } catch (err, trace) {
      log.settings.error('legacy', err.toString(), stackTrace: trace);
      return false;
    }
  }
}
