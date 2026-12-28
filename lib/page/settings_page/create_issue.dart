import 'dart:convert';
import 'dart:io';

import 'package:pure_music/core/application_log.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/core/setting_action_state.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/component/settings_tile.dart';
import 'package:pure_music/core/hotkeys.dart';
import 'package:pure_music/play_service/audio_echo_log_recorder.dart';
import 'package:pure_music/play_service/play_service.dart';
import 'package:pure_music/core/log/issue_crash.dart';
import 'package:pure_music/core/log/issue_report.dart';
import 'package:pure_music/core/log/issue_timeline.dart';
import 'package:pure_music/core/log/log_format.dart';
import 'package:pure_music/core/log/log_record.dart';
import 'package:pure_music/core/utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:go_router/go_router.dart';
import 'package:pure_music/core/paths.dart' as app_paths;
import 'package:flutter/services.dart';
import 'package:pure_music/services/native/platform_service.dart';

class CreateIssueTile extends StatelessWidget {
  const CreateIssueTile({super.key});

  @override
  Widget build(BuildContext context) {
    return SettingsTile(
      description: '报告问题',
      action: FilledButton.icon(
        onPressed: enableIssueReporting
            ? () => context.push(app_paths.SETTINGS_ISSUE_PAGE)
            : null,
        label: const Text('创建问题'),
        icon: const Icon(Symbols.help),
      ),
    );
  }
}

class SettingsIssuePage extends StatefulWidget {
  const SettingsIssuePage({super.key});

  @override
  State<SettingsIssuePage> createState() => _SettingsIssuePageState();
}

class _SettingsIssuePageState extends State<SettingsIssuePage> {
  static const _maxSnapshotChars = 60 * 1024;
  static const _echoReserveChars = 6 * 1024;

  final titleEditingController = TextEditingController();
  final descEditingController = TextEditingController();
  final logEditingController = TextEditingController();
  bool _logExpanded = true;
  bool _isPreparingLog = false;

  String _buildEnvironmentInfo() {
    final locale = WidgetsBinding.instance.platformDispatcher.locale;
    return [
      'OS: ${Platform.operatingSystem}',
      'OS Version: ${Platform.operatingSystemVersion}',
      'Runtime: ${Platform.version}',
      'Locale: ${locale.toLanguageTag()}',
    ].join('\n');
  }

  String _buildAppInfo() {
    const mode = kReleaseMode
        ? 'release'
        : kProfileMode
        ? 'profile'
        : 'debug';
    return [
      'App Version: ${AppSettings.version}',
      'Build Mode: $mode',
    ].join('\n');
  }

  String _buildPreferenceSnapshot() {
    final pref = AppPreference.instance;
    final pb = pref.playbackPref;
    final np = pref.nowPlayingPagePref;
    final map = <String, Object?>{
      'playback': {
        'playMode': pb.playMode.name,
        'volumeDsp': pb.volumeDsp,
        'eqPreampDb': pb.eqPreampDb,
        'eqAutoGainEnabled': pb.eqAutoGainEnabled,
        'eqAutoHeadroomDb': pb.eqAutoHeadroomDb,
        'reinitOnSetSource': pb.reinitOnSetSource,
        'replayGainEnabled': pb.replayGainEnabled,
        'replayGainMode': pb.replayGainMode.name,
        'skipLeadingSilence': pb.skipLeadingSilence,
        'transitionMode': pb.transitionMode.name,
        'transitionFadeOutMs': pb.transitionFadeOutMs,
        'transitionFadeInMs': pb.transitionFadeInMs,
      },
      'nowPlaying': {
        'nowPlayingViewMode': np.nowPlayingViewMode.name,
        'backgroundMode': np.backgroundMode.name,
        'lyricTextAlign': np.lyricTextAlign.name,
        'lyricFontSize': np.lyricFontSize,
        'translationFontSize': np.translationFontSize,
        'showLyricTranslation': np.showLyricTranslation,
        'lyricFontWeight': np.lyricFontWeight,
        'enableLyricBlur': np.enableLyricBlur,
      },
    };
    return const JsonEncoder.withIndent('  ').convert(map);
  }

  String _buildSettingsSnapshot() {
    final s = AppSettings.instance;
    return const JsonEncoder.withIndent('  ').convert({
      'appBackgroundImagePath': s.appBackgroundImagePath,
      'appBackgroundImageOpacity': s.appBackgroundImageOpacity,
      'appBackgroundImageBlur': s.appBackgroundImageBlur,
      'appWindowTransparent': s.appWindowTransparent,
      'appWindowOpacity': s.appWindowOpacity,
      'appWindowBlur': s.appWindowBlur,
      'themeOption': s.themeOption.name,
      'themeColorMode': s.themeColorMode.name,
      'themeColorSource': s.themeColorSource.name,
      'enableCoverColorExtraction': s.enableCoverColorExtraction,
      'customCoverColor': s.customCoverColor,
      'windowCloseBehavior': s.windowCloseBehavior.name,
      'windowCloseBehaviorChosen': s.windowCloseBehaviorChosen,
      'rememberPlaybackPosition': s.rememberPlaybackPosition,
    });
  }

  String _buildNowPlayingSnapshot() {
    final pb = PlayService.instance.playbackService;
    final now = pb.nowPlaying;
    final base = <String, Object?>{
      'playerState': pb.playerState.name,
      'position': pb.position,
      'length': pb.length,
      'exclusive': pb.wasapiExclusive.value,
      'pitch': pb.pitch.value,
      'rate': pb.rate.value,
      'shuffle': pb.shuffle.value,
      'playlistIndex': pb.playlistIndex,
      'playlistLen': pb.playlist.value.length,
      'bass': pb.bassDebugStateLine,
      'smartTransition': pb.smartTransitionDiagnostics,
    };
    if (now == null) {
      base['nowPlaying'] = null;
      return const JsonEncoder.withIndent('  ').convert(base);
    }
    base['nowPlaying'] = {
      'track': now.track,
      'duration': now.duration,
      'bitrate': now.bitrate,
      'sampleRate': now.sampleRate,
    };
    return const JsonEncoder.withIndent('  ').convert(base);
  }

  String _buildDescTemplate() {
    return [
      '### 问题描述',
      '',
      '### 复现步骤',
      '1. ',
      '2. ',
      '',
      '### 期望结果',
      '',
      '### 实际结果',
      '',
      '### 发生频率',
      '',
      '### 其他补充（可选）',
      '',
    ].join('\n');
  }

  List<LogRecord> _dedupeRecords(List<LogRecord> records, Set<String> seen) {
    final kept = <LogRecord>[];
    for (final record in records) {
      final key = redactDiagnosticData(
        '${formatLogTime(record.time)} '
        '${record.level.name.toUpperCase()} '
        '${record.module.wire} ${record.event} | ${record.message}',
      );
      if (seen.add(key)) {
        kept.add(record);
      }
    }
    return kept;
  }

  (String, String?) _splitApplicationLog(String content) {
    const crashMarker = '\nCRASH_LOG_PATH=';
    final crashIndex = content.indexOf(crashMarker);
    if (crashIndex < 0) return (content, null);
    return (
      content.substring(0, crashIndex),
      content.substring(crashIndex + 1),
    );
  }

  Future<String> _buildLogSnapshotFull() async {
    final parts = <String>[];
    parts.addAll(_snapshotPreamble());
    var budget = _maxSnapshotChars - parts.join('\n').length;
    if (budget < 0) budget = 0;
    final echoReserve = budget > _echoReserveChars + 2048
        ? _echoReserveChars
        : 0;
    var usable = budget - echoReserve;
    usable = await _appendApplicationLog(parts, usable);
    await _appendEchoLog(parts, echoReserve + (usable > 0 ? usable : 0));
    return parts.join('\n');
  }

  List<String> _snapshotPreamble() {
    return [
      '== APP ==',
      _buildAppInfo(),
      '',
      '== ENV ==',
      _buildEnvironmentInfo(),
      '',
      '== PREF ==',
      _buildPreferenceSnapshot(),
      '',
      '== SETTINGS ==',
      _buildSettingsSnapshot(),
      '',
      '== NOW_PLAYING ==',
      _buildNowPlayingSnapshot(),
      '',
      '== LOG_GUIDE ==',
      issueLogGuide,
      '',
    ];
  }

  Future<int> _appendApplicationLog(List<String> parts, int usable) async {
    final applicationLog = await applicationLogOutput.readForExport();
    String? crashBody;
    final merged = <LogRecord>[];
    final seen = <String>{};
    if (applicationLog != null) {
      final (appBody, splitCrash) = _splitApplicationLog(applicationLog);
      crashBody = splitCrash;
      merged.addAll(_dedupeRecords(parseLog(appBody), seen));
    }
    merged.addAll(_dedupeRecords(LogMemory.instance.records, seen));
    parts.add('== APPLICATION_LOG ==');
    var piece = fitIssueLogToBudget(merged, usable);
    usable -= piece.length;
    parts.add(piece);
    parts.add('');
    if (crashBody != null && usable > 0) {
      parts.add('== CRASH_LOG ==');
      piece = redactDiagnosticData(renderIssueCrashLog(crashBody));
      if (piece.length > usable) piece = truncateIssueTail(piece, usable);
      usable -= piece.length;
      parts.add(piece);
      parts.add('');
    }
    return usable;
  }

  Future<void> _appendEchoLog(List<String> parts, int echoBudget) async {
    if (echoBudget <= 0) return;
    parts.add('== AUDIO_ECHO_LOG ==');
    final echoLog = await AudioEchoLogRecorder.instance.readLatestLog();
    final header =
        'AUDIO_ECHO_LOG_PATH='
        '${AudioEchoLogRecorder.instance.latestLogPath ?? '-'}';
    var piece = redactDiagnosticData(
      echoLog == null ? header : '$header\n$echoLog',
    );
    if (piece.length > echoBudget) {
      piece = truncateIssueTail(piece, echoBudget);
    }
    parts.add(piece);
    parts.add('');
  }

  void _ensureFieldsPrepared() {
    if (descEditingController.text.trim().isEmpty) {
      descEditingController.text = _buildDescTemplate();
    }
  }

  Future<void> _fillAndCopyLogSnapshot() async {
    if (_isPreparingLog) return;
    if (!enableIssueReporting) {
      showTextOnSnackBar('未启用 Issue 上报');
      return;
    }
    setState(() => _isPreparingLog = true);
    await Future<void>.delayed(Duration.zero);
    try {
      _ensureFieldsPrepared();
      final snapshot = await _buildLogSnapshotFull();
      logEditingController.text = snapshot;
      await Clipboard.setData(ClipboardData(text: snapshot));
      if (mounted) showTextOnSnackBar('已复制日志到剪贴板');
    } catch (_) {
      if (mounted) showTextOnSnackBar('日志获取失败', variant: ToastVariant.error);
    } finally {
      if (mounted) {
        setState(() => _isPreparingLog = false);
      }
    }
  }

  (String owner, String repo) _parseRepoSlug(String raw) {
    final trimmed = raw.trim();
    final parts = trimmed.split('/');
    if (parts.length == 2 && parts[0].isNotEmpty && parts[1].isNotEmpty) {
      return (parts[0], parts[1]);
    }
    return ('qingyueyin', 'Pure-music');
  }

  Future<void> _openIssueLink() async {
    if (!enableIssueReporting) {
      showTextOnSnackBar('未启用 Issue 上报');
      return;
    }
    final title = titleEditingController.text.trim();
    if (title.isEmpty) {
      showTextOnSnackBar('请先填写问题标题');
      return;
    }
    if (_isPreparingLog) return;
    _ensureFieldsPrepared();
    setState(() => _isPreparingLog = true);
    var copiedLog = false;
    try {
      logEditingController.text = await _buildLogSnapshotFull();
      await Clipboard.setData(ClipboardData(text: logEditingController.text));
      copiedLog = logEditingController.text.trim().isNotEmpty;
    } catch (_) {
      if (logEditingController.text.trim().isNotEmpty) {
        try {
          await Clipboard.setData(
            ClipboardData(text: logEditingController.text),
          );
          copiedLog = true;
        } catch (_) {
          copiedLog = false;
        }
      }
    }
    try {
      final (owner, repo) = _parseRepoSlug(
        AppPreference.instance.updateRepoSlug,
      );
      final uri = buildBugIssueUri(
        owner: owner,
        repo: repo,
        fields: parseIssueFormFields(
          title: title,
          description: descEditingController.text,
          version: AppSettings.version,
          windowsVersion: Platform.operatingSystemVersion,
        ),
      );
      final opened = await PlatformService.instance.launchInBrowser(
        uri.toString(),
      );
      if (!opened) {
        showTextOnSnackBar('打开链接失败', variant: ToastVariant.error);
      } else if (copiedLog) {
        showTextOnSnackBar('已复制日志。请粘贴到 GitHub 的「完整日志」，并补全安装方式和问题分类。');
      } else {
        showTextOnSnackBar(
          '已打开 GitHub。日志复制失败，请稍后点「获取日志」再粘贴。',
          variant: ToastVariant.error,
        );
      }
    } catch (_) {
      showTextOnSnackBar('打开链接失败', variant: ToastVariant.error);
    } finally {
      if (mounted) setState(() => _isPreparingLog = false);
    }
  }

  @override
  void initState() {
    super.initState();
  }

  @override
  void dispose() {
    titleEditingController.dispose();
    descEditingController.dispose();
    logEditingController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(16.0),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wideEnough =
              constraints.maxWidth.isFinite && constraints.maxWidth >= 760.0;
          return wideEnough ? _buildLandscape(scheme) : _buildPortrait(scheme);
        },
      ),
    );
  }

  Widget _buildTitleRow() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact =
            constraints.maxWidth.isFinite && constraints.maxWidth < 520.0;
        if (compact) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _titleField(),
              const SizedBox(height: 8.0),
              _submitButton(stretch: true),
            ],
          );
        }
        return Row(
          children: [
            Expanded(child: _titleField()),
            const SizedBox(width: 8.0),
            _submitButton(),
          ],
        );
      },
    );
  }

  Widget _titleField() {
    return Focus(
      onFocusChange: HotkeysHelper.onFocusChanges,
      child: TextField(
        controller: titleEditingController,
        autofocus: true,
        decoration: const InputDecoration(
          hintText: '标题',
          border: OutlineInputBorder(),
        ),
      ),
    );
  }

  Widget _submitButton({bool stretch = false}) {
    final button = ValueListenableBuilder<TextEditingValue>(
      valueListenable: titleEditingController,
      builder: (context, value, _) {
        final canSubmit =
            enableIssueReporting &&
            !_isPreparingLog &&
            value.text.trim().isNotEmpty;
        return FilledButton.icon(
          onPressed: canSubmit ? _openIssueLink : null,
          icon: const Icon(Symbols.open_in_new),
          label: const Text('提交问题'),
        );
      },
    );
    return stretch ? SizedBox(width: double.infinity, child: button) : button;
  }

  Widget _buildDescriptionField() {
    return Focus(
      onFocusChange: HotkeysHelper.onFocusChanges,
      child: TextField(
        controller: descEditingController,
        textAlignVertical: const TextAlignVertical(y: -1),
        expands: true,
        maxLines: null,
        decoration: const InputDecoration(
          hintText: '描述',
          border: OutlineInputBorder(),
        ),
      ),
    );
  }

  Widget _buildLogField() {
    return Focus(
      onFocusChange: HotkeysHelper.onFocusChanges,
      child: TextField(
        controller: logEditingController,
        readOnly: !canEditTextValue(isBusy: _isPreparingLog),
        textAlignVertical: const TextAlignVertical(y: -1),
        expands: true,
        maxLines: null,
        decoration: const InputDecoration(
          hintText: '日志',
          border: OutlineInputBorder(),
        ),
      ),
    );
  }

  Widget _buildLogHeader(ColorScheme scheme) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact =
            constraints.maxWidth.isFinite && constraints.maxWidth < 460.0;
        if (compact) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _logHeaderTitle(scheme),
              Align(
                alignment: Alignment.centerRight,
                child: _logHeaderActions(),
              ),
            ],
          );
        }
        return Row(
          children: [
            _logHeaderTitle(scheme),
            const Spacer(),
            _logHeaderActions(),
          ],
        );
      },
    );
  }

  Widget _logHeaderTitle(ColorScheme scheme) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          icon: Icon(_logExpanded ? Symbols.expand_less : Symbols.expand_more),
          onPressed: () => setState(() => _logExpanded = !_logExpanded),
          visualDensity: VisualDensity.compact,
        ),
        Text(
          '日志（可选）',
          style: TextStyle(color: scheme.onSurface.withAlpha(191)),
        ),
      ],
    );
  }

  Widget _copyLogIcon() {
    if (!_isPreparingLog) {
      return const Icon(Symbols.content_copy, size: 18.0);
    }
    return const SizedBox(
      width: 18.0,
      height: 18.0,
      child: CircularProgressIndicator(strokeWidth: 2.0),
    );
  }

  Widget _logHeaderActions() {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: logEditingController,
      builder: (context, value, _) {
        return Wrap(
          spacing: 4.0,
          runSpacing: 4.0,
          alignment: WrapAlignment.end,
          children: [
            TextButton.icon(
              onPressed: !enableIssueReporting || _isPreparingLog
                  ? null
                  : _fillAndCopyLogSnapshot,
              icon: _copyLogIcon(),
              label: Text(_isPreparingLog ? '获取中' : '获取日志'),
            ),
            TextButton.icon(
              onPressed:
                  !canClearTextValue(text: value.text, isBusy: _isPreparingLog)
                  ? null
                  : () => logEditingController.clear(),
              icon: const Icon(Symbols.clear, size: 18.0),
              label: const Text('清空'),
            ),
          ],
        );
      },
    );
  }

  Widget _buildPortrait(ColorScheme scheme) {
    if (_logExpanded) {
      return Column(
        children: [
          _buildTitleRow(),
          const SizedBox(height: 8),
          Expanded(flex: 3, child: _buildDescriptionField()),
          const SizedBox(height: 8),
          _buildLogHeader(scheme),
          const SizedBox(height: 4),
          Expanded(flex: 2, child: _buildLogField()),
          const Padding(padding: EdgeInsets.only(bottom: 96.0)),
        ],
      );
    }
    return Column(
      children: [
        _buildTitleRow(),
        const SizedBox(height: 8),
        Expanded(child: _buildDescriptionField()),
        const SizedBox(height: 8),
        _buildLogHeader(scheme),
        const Padding(padding: EdgeInsets.only(bottom: 96.0)),
      ],
    );
  }

  Widget _buildLandscape(ColorScheme scheme) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: Column(
            children: [
              _buildTitleRow(),
              const SizedBox(height: 8),
              Expanded(child: _buildDescriptionField()),
            ],
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildLogHeader(scheme),
              const SizedBox(height: 4),
              Expanded(child: _buildLogField()),
            ],
          ),
        ),
      ],
    );
  }
}
