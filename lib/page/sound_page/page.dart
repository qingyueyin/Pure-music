import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:pure_music/component/danger_confirm_dialog.dart';
import 'package:pure_music/core/hotkeys.dart';
import 'package:pure_music/component/motion.dart';
import 'package:pure_music/component/title_bar.dart';
import 'package:pure_music/core/audio_dsp_settings.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/eq_macro_tone.dart';
import 'package:pure_music/core/equalizer_action_state.dart';
import 'package:pure_music/core/equalizer_preset_parser.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/native/bass/bass_player.dart';
import 'package:pure_music/page/now_playing_page/component/eq_curve_editor.dart';
import 'package:pure_music/page/sound_page/component/devices_panel.dart';
import 'package:pure_music/page/sound_page/component/effects_panel.dart';
import 'package:pure_music/page/sound_page/component/sound_sections.dart';
import 'package:pure_music/play_service/play_service.dart';
import 'package:window_manager/window_manager.dart';

const _maxEqImportFileBytes = 8 * 1024 * 1024;
const _maxEqImportTotalBytes = 64 * 1024 * 1024;
const _maxEqImportFileCount = 2048;

/// 专业模式的三个分段。
enum SoundPageTab { equalizer, effects, devices }

class SoundPage extends StatefulWidget {
  const SoundPage({super.key, this.initialTab});

  /// 从设置页进入设备档案时直接停在设备分段。
  final SoundPageTab? initialTab;

  @override
  State<SoundPage> createState() => _SoundPageState();
}

class _SoundPageState extends State<SoundPage> {
  late List<double> _gains;
  late double _preampDb;
  late AudioDspSettings _effects;
  late final ValueNotifier<int> _deviceRevision;
  late final ValueNotifier<bool> _exclusiveMode;
  late bool _advanced;
  late SoundPageTab _tab;
  bool _isImportingWaveletEq = false;
  bool _isImportingFolder = false;
  int _selectedBand = 5;
  bool _gainExpanded = false;
  bool _curvePointerActive = false;
  final ScrollController _scrollController = ScrollController();
  EqMacroTone? _activeMacro;

  @override
  void initState() {
    super.initState();
    final playbackService = PlayService.instance.playbackService;
    _gains = List.from(playbackService.eqGains);
    _preampDb = playbackService.eqPreampDb;
    _effects = playbackService.audioEffects;
    _deviceRevision = playbackService.outputDeviceRevision;
    _exclusiveMode = playbackService.wasapiExclusive;
    _deviceRevision.addListener(_reloadFromService);
    _exclusiveMode.addListener(_onExclusiveModeChanged);
    _advanced =
        widget.initialTab != null ||
        AppPreference.instance.playbackPref.eqAdvancedMode;
    _tab = widget.initialTab ?? SoundPageTab.equalizer;
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _deviceRevision.removeListener(_reloadFromService);
    _exclusiveMode.removeListener(_onExclusiveModeChanged);
    super.dispose();
  }

  bool get _isImporting => _isImportingWaveletEq || _isImportingFolder;

  void _reloadFromService() {
    if (!mounted) return;
    final playbackService = PlayService.instance.playbackService;
    setState(() {
      _gains = List.from(playbackService.eqGains);
      _preampDb = playbackService.eqPreampDb;
      _effects = playbackService.audioEffects;
    });
  }

  void _onExclusiveModeChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _setAdvanced(bool advanced) {
    if (_advanced == advanced) return;
    setState(() => _advanced = advanced);
    AppPreference.instance.playbackPref.eqAdvancedMode = advanced;
    unawaited(AppPreference.instance.save());
  }

  void _openEffects() {
    if (!_advanced) {
      _setAdvanced(true);
    }
    setState(() => _tab = SoundPageTab.effects);
  }

  // ---------------------------------------------------------------------------
  // 预设
  // ---------------------------------------------------------------------------

  List<_PresetChoice> _presetChoices(PlaybackService playbackService) {
    return [
      for (final preset in builtInAudioPresets) _PresetChoice.builtIn(preset),
      for (final preset in playbackService.eqPresets)
        _PresetChoice.user(preset),
    ];
  }

  bool _isChoiceSelected(
    _PresetChoice choice,
    PlaybackService playbackService,
  ) {
    final builtIn = choice.builtIn;
    if (builtIn != null) {
      if (playbackService.eqGains.length != builtIn.gains.length) return false;
      for (var i = 0; i < builtIn.gains.length; i++) {
        if ((playbackService.eqGains[i] - builtIn.gains[i]).abs() > 0.05) {
          return false;
        }
      }
      return (playbackService.eqPreampDb - builtIn.preampDb).abs() <= 0.05;
    }
    final preset = choice.preset;
    if (preset != null) return _matchesCurrentGains(preset);
    return false;
  }

  int _selectedPresetIndex(
    List<_PresetChoice> choices,
    PlaybackService playbackService,
  ) {
    for (var i = 0; i < choices.length; i++) {
      if (_isChoiceSelected(choices[i], playbackService)) return i;
    }
    return -1;
  }

  Future<void> _applyChoice(
    _PresetChoice choice,
    PlaybackService playbackService,
  ) async {
    if (choice.builtIn != null) {
      await _applyBuiltInPreset(playbackService, choice.builtIn!);
      return;
    }
    if (choice.preset != null) {
      await _applyPreset(choice.preset!);
    }
  }

  Future<void> _applyPreset(EqPreset preset) async {
    final saved = await PlayService.instance.playbackService.applyEqPreset(
      preset,
    );
    if (!mounted) return;
    if (!saved) {
      showTextOnSnackBar('保存均衡器设置失败', variant: ToastVariant.error);
      return;
    }
    showTextOnSnackBar('已应用预设', variant: ToastVariant.success);
    setState(() {
      _gains = List.from(preset.gains);
      if (preset.hasAudioState) {
        _preampDb = preset.preampDb;
        _effects = preset.audioDspSettings;
      }
    });
  }

  Future<void> _applyBuiltInPreset(
    PlaybackService playbackService,
    BuiltInAudioPreset preset,
  ) async {
    final saved = await playbackService.applyBuiltInAudioPreset(preset);
    if (!mounted) return;
    if (!saved) {
      showTextOnSnackBar('保存均衡器设置失败', variant: ToastVariant.error);
      return;
    }
    setState(() {
      _gains = List.from(preset.gains);
      _preampDb = preset.preampDb;
      _effects = playbackService.audioEffects;
    });
  }

  Future<void> _deletePreset(EqPreset preset) async {
    final scheme = Theme.of(context).colorScheme;
    final confirmed = await showDangerConfirmDialog(
      context: context,
      title: '删除均衡器预设？',
      message: '这个预设会从列表中移除，不会改变当前正在播放的声音设置。',
      confirmLabel: '删除',
      details: Text(
        preset.name,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: scheme.onSurfaceVariant,
          fontSize: AppType.caption,
        ),
      ),
    );
    if (!confirmed || !mounted) return;
    final saved = await PlayService.instance.playbackService.removeEqPreset(
      preset.name,
    );
    if (!mounted) return;
    if (!saved) {
      showTextOnSnackBar('删除均衡器预设失败', variant: ToastVariant.error);
      return;
    }
    showTextOnSnackBar('已删除预设', variant: ToastVariant.success);
    setState(() {});
  }

  bool _matchesCurrentGains(EqPreset preset) {
    final playbackService = PlayService.instance.playbackService;
    if (preset.gains.length != playbackService.eqGains.length) return false;
    for (var i = 0; i < _gains.length; i++) {
      if ((preset.gains[i] - playbackService.eqGains[i]).abs() > 0.001) {
        return false;
      }
    }
    if (!preset.hasAudioState) return true;
    if (preset.eqEnabled != playbackService.eqEnabled) return false;
    if ((preset.preampDb - playbackService.eqPreampDb).abs() > 0.001) {
      return false;
    }
    if (preset.eqAutoGainEnabled != playbackService.eqAutoGainEnabled) {
      return false;
    }
    if ((preset.eqAutoHeadroomDb - playbackService.eqAutoHeadroomDb).abs() >
        0.001) {
      return false;
    }
    final currentEffects = playbackService.audioEffects;
    final presetEffects = preset.audioDspSettings;
    if (currentEffects.enabled != presetEffects.enabled ||
        currentEffects.limiterEnabled != presetEffects.limiterEnabled ||
        (currentEffects.highPassHz - presetEffects.highPassHz).abs() > 0.001 ||
        (currentEffects.lowPassHz - presetEffects.lowPassHz).abs() > 0.001 ||
        (currentEffects.drive - presetEffects.drive).abs() > 0.001 ||
        (currentEffects.reverb - presetEffects.reverb).abs() > 0.001 ||
        (currentEffects.punch - presetEffects.punch).abs() > 0.001 ||
        (currentEffects.limiterCeilingDb - presetEffects.limiterCeilingDb)
                .abs() >
            0.001) {
      return false;
    }
    return true;
  }

  void _savePreset() {
    final controller = TextEditingController();
    var isSaving = false;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => _savePresetDialog(
          dialogContext,
          controller,
          isSaving,
          (saving) => setDialogState(() => isSaving = saving),
        ),
      ),
    ).whenComplete(controller.dispose);
  }

  Widget _savePresetDialog(
    BuildContext dialogContext,
    TextEditingController controller,
    bool isSaving,
    void Function(bool saving) setSaving,
  ) {
    return AlertDialog(
      title: const Text('保存预设'),
      content: Focus(
        onFocusChange: HotkeysHelper.onFocusChanges,
        child: TextField(
          controller: controller,
          decoration: const InputDecoration(labelText: '预设名称'),
          autofocus: true,
          enabled: !isSaving,
        ),
      ),
      actions: [
        TextButton(
          onPressed: isSaving ? null : () => Navigator.of(dialogContext).pop(),
          child: const Text('取消'),
        ),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: controller,
          builder: (context, value, _) => _savePresetSubmitButton(
            dialogContext: dialogContext,
            value: value,
            isSaving: isSaving,
            setSaving: setSaving,
          ),
        ),
      ],
    );
  }

  Widget _savePresetSubmitButton({
    required BuildContext dialogContext,
    required TextEditingValue value,
    required bool isSaving,
    required void Function(bool saving) setSaving,
  }) {
    final playbackService = PlayService.instance.playbackService;
    final existingName = findEquivalentEqPresetName(
      existingNames: playbackService.eqPresets.map((e) => e.name),
      input: value.text,
    );
    final presetName = existingName ?? normalizedEqPresetName(value.text);
    final canSubmit = canSubmitEqPresetName(
      input: value.text,
      isSaving: isSaving,
    );
    return TextButton(
      onPressed: !canSubmit
          ? null
          : () => _submitSavedPreset(
              dialogContext: dialogContext,
              playbackService: playbackService,
              presetName: presetName,
              setSaving: setSaving,
            ),
      child: isSaving
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Text(existingName == null ? '保存' : '更新'),
    );
  }

  Future<void> _submitSavedPreset({
    required BuildContext dialogContext,
    required PlaybackService playbackService,
    required String presetName,
    required void Function(bool saving) setSaving,
  }) async {
    setSaving(true);
    final saved = await playbackService.saveEqPreset(presetName);
    if (!dialogContext.mounted) return;
    if (!saved) {
      setSaving(false);
      showTextOnSnackBar('保存均衡器预设失败', variant: ToastVariant.error);
      return;
    }
    Navigator.of(dialogContext).pop();
    if (!mounted) return;
    showTextOnSnackBar('已保存预设「$presetName」', variant: ToastVariant.success);
    setState(() {});
  }

  // ---------------------------------------------------------------------------
  // 导入
  // ---------------------------------------------------------------------------

  Future<void> _importWaveletEq() async {
    if (_isImporting) return;
    setState(() => _isImportingWaveletEq = true);

    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['txt'],
        dialogTitle: 'Select Wavelet GraphicEQ.txt',
      );

      if (result != null && result.files.isNotEmpty) {
        try {
          final pickedFile = result.files.first;
          final pickedPath = pickedFile.path;
          if (pickedPath == null || pickedPath.trim().isEmpty) return;
          final file = File(pickedPath);
          final bytes = await _readEqFileBytes(
            file,
            remainingBytes: _maxEqImportFileBytes,
          );
          if (bytes == null) {
            if (mounted) showTextOnSnackBar('EQ 文件过大，未导入');
            return;
          }
          final content = _decodeEqText(bytes);
          final fileName = _waveletPresetName(pickedFile.name);
          if (mounted) {
            final saved = await _applyWaveletEqFromContent(
              content,
              presetName: fileName,
            );
            if (!saved) showTextOnSnackBar('保存均衡器预设失败');
          }
        } catch (e, trace) {
          log.app.error('legacy', '导入均衡器预设失败', error: e, stackTrace: trace);
          if (mounted) {
            showTextOnSnackBar('导入均衡器预设失败，请查看日志');
          }
        }
      }
    } finally {
      if (mounted) {
        setState(() => _isImportingWaveletEq = false);
      }
    }
  }

  String _waveletPresetName(String fileName) {
    final name = fileName
        .replaceFirst(RegExp(r'\.txt$', caseSensitive: false), '')
        .trim();
    return name.isEmpty ? '导入的均衡器预设' : name;
  }

  Future<List<int>?> _readEqFileBytes(
    File file, {
    required int remainingBytes,
  }) async {
    final length = await file.length();
    if (length > _maxEqImportFileBytes || length > remainingBytes) return null;
    return file.readAsBytes();
  }

  Future<bool> _applyWaveletEqFromContent(
    String content, {
    required String presetName,
    bool updateState = true,
  }) async {
    final playbackService = PlayService.instance.playbackService;

    final parsed = parseWaveletEqContent(content);
    final newGains = parsed.gains;
    final preampDb = parsed.preampDb;

    final appliedPreamp = (preampDb ?? playbackService.eqPreampDb)
        .clamp(eqPreampMinDb, eqPreampMaxDb)
        .toDouble();
    final saved = await playbackService.importEqPresetsAndApplyLast([
      EqPreset(
        presetName,
        newGains,
        eqEnabled: playbackService.eqEnabled,
        preampDb: appliedPreamp,
        eqAutoGainEnabled: playbackService.eqAutoGainEnabled,
        eqAutoHeadroomDb: playbackService.eqAutoHeadroomDb,
        audioDspSettings: playbackService.audioEffects,
      ),
    ]);
    if (!saved) return false;

    if (!updateState || !mounted) return true;
    setState(() {
      _gains = List.from(newGains);
      _preampDb = appliedPreamp;
    });
    return true;
  }

  Future<void> _importEqFolder() async {
    if (_isImporting) return;
    setState(() => _isImportingFolder = true);
    try {
      await _runImportEqFolder();
    } catch (error, trace) {
      log.app.error('legacy', '批量导入均衡器预设失败', error: error, stackTrace: trace);
      if (mounted) {
        showTextOnSnackBar('批量导入均衡器预设失败，请查看日志');
      }
    } finally {
      if (mounted) {
        setState(() => _isImportingFolder = false);
      }
    }
  }

  Future<({List<File> files, int skipped})?> _pickEqFolderFiles() async {
    final folder = await FilePicker.platform.getDirectoryPath(
      dialogTitle: '选择包含 Wavelet AutoEq 预设的文件夹',
    );
    if (folder == null || !mounted) return null;
    final dir = Directory(folder);
    final files = <File>[];
    var skipped = 0;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      if (!entity.path.toLowerCase().endsWith('.txt')) continue;
      if (files.length >= _maxEqImportFileCount) {
        skipped++;
        continue;
      }
      files.add(entity);
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    if (files.isEmpty) {
      showTextOnSnackBar('文件夹里没有 .txt 预设');
      return null;
    }
    return (files: files, skipped: skipped);
  }

  Future<({EqPreset preset, int bytes})?> _parseEqFolderFile(
    File file, {
    required PlaybackService playbackService,
    required int remainingBytes,
  }) async {
    try {
      final bytes = await _readEqFileBytes(
        file,
        remainingBytes: remainingBytes,
      );
      if (bytes == null) {
        log.app.warn('legacy', '跳过过大或发生变化的 EQ 文件：${file.path}');
        return null;
      }
      final content = _decodeEqText(bytes);
      if (!mounted) return null;
      final fileName = file.uri.pathSegments.isEmpty
          ? file.path
          : file.uri.pathSegments.last;
      final parsed = parseWaveletEqContent(content);
      final appliedPreamp = (parsed.preampDb ?? playbackService.eqPreampDb)
          .clamp(eqPreampMinDb, eqPreampMaxDb)
          .toDouble();
      return (
        preset: EqPreset(
          _waveletPresetName(fileName),
          parsed.gains,
          eqEnabled: playbackService.eqEnabled,
          preampDb: appliedPreamp,
          eqAutoGainEnabled: playbackService.eqAutoGainEnabled,
          eqAutoHeadroomDb: playbackService.eqAutoHeadroomDb,
          audioDspSettings: playbackService.audioEffects,
        ),
        bytes: bytes.length,
      );
    } catch (error, trace) {
      log.app.warn(
        'legacy',
        '跳过无效的 EQ 文件：${file.path}',
        error: error,
        stackTrace: trace,
      );
      return null;
    }
  }

  Future<({List<EqPreset> imported, int failed})> _parseEqFolderFiles(
    List<File> files,
    int skippedByCount,
  ) async {
    final playbackService = PlayService.instance.playbackService;
    final imported = <EqPreset>[];
    var totalBytes = 0;
    var skipped = skippedByCount;
    for (final file in files) {
      final parsed = await _parseEqFolderFile(
        file,
        playbackService: playbackService,
        remainingBytes: _maxEqImportTotalBytes - totalBytes,
      );
      if (parsed == null) {
        skipped++;
        continue;
      }
      totalBytes += parsed.bytes;
      imported.add(parsed.preset);
    }
    return (imported: imported, failed: skipped);
  }

  Future<void> _runImportEqFolder() async {
    final picked = await _pickEqFolderFiles();
    if (picked == null) return;
    final parsed = await _parseEqFolderFiles(picked.files, picked.skipped);
    if (!mounted) return;
    if (parsed.imported.isEmpty) {
      showTextOnSnackBar('没有成功导入的 EQ 预设', variant: ToastVariant.error);
      return;
    }
    final playbackService = PlayService.instance.playbackService;
    final saved = await playbackService.importEqPresetsAndApplyLast(
      parsed.imported,
    );
    if (!saved) {
      showTextOnSnackBar('批量保存 EQ 预设失败', variant: ToastVariant.error);
      return;
    }
    if (!mounted) return;
    final last = parsed.imported.last;
    setState(() {
      _gains = List.from(last.gains);
      _preampDb = last.preampDb;
    });
    showTextOnSnackBar(
      parsed.failed == 0
          ? '已导入 ${parsed.imported.length} 个 EQ 预设'
          : '已导入 ${parsed.imported.length} 个，跳过 ${parsed.failed} 个无效文件',
    );
  }

  String _decodeEqText(List<int> bytes) {
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      final codeUnits = <int>[];
      for (var i = 2; i + 1 < bytes.length; i += 2) {
        codeUnits.add(bytes[i] | (bytes[i + 1] << 8));
      }
      return String.fromCharCodes(codeUnits);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      final codeUnits = <int>[];
      for (var i = 2; i + 1 < bytes.length; i += 2) {
        codeUnits.add((bytes[i] << 8) | bytes[i + 1]);
      }
      return String.fromCharCodes(codeUnits);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  // ---------------------------------------------------------------------------
  // EQ 调整
  // ---------------------------------------------------------------------------

  void _onBandGainChanged(
    PlaybackService playbackService,
    int band,
    double value,
  ) {
    setState(() => _gains[band] = value);
    playbackService.setEQ(band, value);
  }

  void _onPreampChanged(PlaybackService playbackService, double value) {
    setState(() => _preampDb = value);
    playbackService.setEqPreampDb(value);
  }

  void _onHeadroomChanged(PlaybackService playbackService, double value) {
    setState(() {});
    playbackService.setEqAutoHeadroomDb(value);
  }

  void _onAutoGainChanged(PlaybackService playbackService, bool value) {
    setState(() {});
    playbackService.setEqAutoGainEnabled(value);
    playbackService.savePreference();
  }

  void _onMacroChanged(
    PlaybackService playbackService,
    EqMacroTone tone,
    double value,
  ) {
    final gains = eqMacroApply(_gains, tone, value);
    setState(() {
      _gains = gains;
      _activeMacro = tone;
    });
    for (final band in eqMacroGroups[tone]!.bands) {
      playbackService.setEQ(band, gains[band]);
    }
  }

  void _onMacroChangeEnd(PlaybackService playbackService) {
    playbackService.savePreference();
    if (_activeMacro == null) return;
    setState(() => _activeMacro = null);
  }

  void _resetMacro(PlaybackService playbackService, EqMacroTone tone) {
    _onMacroChanged(playbackService, tone, 0);
    _onMacroChangeEnd(playbackService);
  }

  void _resetEq(PlaybackService playbackService) {
    setState(() {
      _gains = List.filled(eqBandCount, 0.0);
      _preampDb = 0.0;
    });
    playbackService.applyEqGainsSnapshot(
      List.filled(eqBandCount, 0.0),
      preampDb: 0.0,
    );
    playbackService.savePreference();
  }

  void _updateEffects(AudioDspSettings effects, {bool save = false}) {
    _effects = effects.normalized();
    final playbackService = PlayService.instance.playbackService;
    playbackService.setAudioEffects(_effects);
    if (save) playbackService.savePreference();
    setState(() {});
  }

  // ---------------------------------------------------------------------------
  // 设备
  // ---------------------------------------------------------------------------

  void _rememberDevice(PlaybackService playbackService) {
    playbackService.savePreference();
    showTextOnSnackBar('已记住当前设备的 EQ 和音效');
    setState(() {});
  }

  void _applyToAllDevices(PlaybackService playbackService) {
    final count = playbackService.applyCurrentProfileToAllDevices();
    unawaited(AppPreference.instance.save());
    showTextOnSnackBar('已同步到 $count 台已记忆设备');
    setState(() {});
  }

  void _forgetCurrentDevice(PlaybackService playbackService) {
    playbackService.forgetDeviceProfile(playbackService.activeAudioProfileKey);
    unawaited(AppPreference.instance.save());
    showTextOnSnackBar('已忘记这台设备，下次调整时会重新记忆');
    setState(() {});
  }

  void _setDeviceAutoSwitch(
    PlaybackService playbackService,
    String deviceKey,
    bool value,
  ) {
    playbackService.setDeviceAutoSwitch(deviceKey, value);
    unawaited(AppPreference.instance.save());
    showTextOnSnackBar(value ? '这台设备接入时自动切换' : '这台设备接入时不再自动切换');
    setState(() {});
  }

  void _forgetDevice(PlaybackService playbackService, String deviceKey) {
    playbackService.forgetDeviceProfile(deviceKey);
    unawaited(AppPreference.instance.save());
    showTextOnSnackBar('已忘记该设备');
    setState(() {});
  }

  Future<void> _clearDevices(PlaybackService playbackService) async {
    final confirmed = await showDangerConfirmDialog(
      context: context,
      title: '清空所有设备配置？',
      message: '所有已记忆设备的 EQ 与音效都会被删除，当前播放参数保持不变。',
      confirmLabel: '清空',
    );
    if (!confirmed || !mounted) return;
    playbackService.clearDeviceProfiles();
    unawaited(AppPreference.instance.save());
    showTextOnSnackBar('已清空所有设备配置');
    setState(() {});
  }

  /// 当前选择的输出设备 key；跟随系统默认时返回空字符串。
  String _selectedOutputDeviceKey(
    PlaybackService playbackService,
    bool exclusive,
  ) {
    final selected = playbackService.outputDeviceKey;
    if (!exclusive && selected == playbackService.defaultSharedDeviceKey) {
      return '';
    }
    return selected;
  }

  String _outputDeviceSystemName(
    PlaybackService playbackService,
    bool exclusive,
  ) {
    final selected = _selectedOutputDeviceKey(playbackService, exclusive);
    if (selected.isEmpty) return '系统默认设备';
    try {
      final found = playbackService
          .listOutputDevices(exclusive: exclusive)
          .where((device) => device.key == selected)
          .firstOrNull;
      if (found == null) return '设备不可用，将使用系统默认';
      return found.name.isEmpty ? '未命名设备' : found.name;
    } catch (error, trace) {
      log.app.warn('legacy', '读取输出设备失败', error: error, stackTrace: trace);
      return '设备不可用，将使用系统默认';
    }
  }

  /// 顶部显示名：跟随系统默认时不套用别名，避免和「系统默认设备」冲突。
  String _outputDeviceLabel(PlaybackService playbackService, bool exclusive) {
    final systemName = _outputDeviceSystemName(playbackService, exclusive);
    if (exclusive) return systemName;
    if (_selectedOutputDeviceKey(playbackService, exclusive).isEmpty) {
      return systemName;
    }
    final alias = playbackService.deviceAlias(
      playbackService.activeAudioProfileKey,
    );
    return alias.isEmpty ? systemName : alias;
  }

  Future<void> _editDevice(
    PlaybackService playbackService,
    String deviceKey,
  ) async {
    final profile =
        AppPreference.instance.playbackPref.deviceAudioProfiles[deviceKey];
    if (profile == null) return;
    final result = await showDialog<(String, String)>(
      context: context,
      builder: (dialogContext) => _DeviceEditDialog(
        systemName: profile.deviceName,
        alias: profile.alias,
        note: profile.note,
      ),
    );
    if (result == null || !mounted) return;
    final (alias, note) = result;
    final aliasChanged = playbackService.setDeviceAlias(deviceKey, alias);
    final noteChanged = playbackService.setDeviceNote(deviceKey, note);
    if (!aliasChanged && !noteChanged) return;
    unawaited(AppPreference.instance.save());
    showTextOnSnackBar('已更新设备名称与备注');
    setState(() {});
  }

  /// 输出设备选择框里的标题：有自定义名称时用它，系统原名放副标题。
  String _deviceOptionLabel(DeviceAudioProfile? profile, String name) {
    final systemName = name.isEmpty ? '未命名设备' : name;
    final alias = profile?.alias.trim() ?? '';
    return alias.isEmpty ? systemName : alias;
  }

  String? _deviceOptionNote(DeviceAudioProfile? profile, bool exclusive) {
    if (exclusive) return null;
    final parts = <String>[
      if (profile != null && profile.alias.isNotEmpty)
        profile.deviceName.isEmpty ? '未命名设备' : profile.deviceName,
      if (profile != null && profile.note.isNotEmpty) profile.note,
      if (profile != null) '已记忆 EQ',
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  Future<void> _pickOutputDevice(PlaybackService playbackService) async {
    final exclusive = playbackService.wasapiExclusive.value;
    final selected = _selectedOutputDeviceKey(playbackService, exclusive);
    List<AudioOutputDevice> devices;
    try {
      devices = playbackService.listOutputDevices(exclusive: exclusive);
    } catch (error, trace) {
      log.app.warn('legacy', '枚举输出设备失败', error: error, stackTrace: trace);
      devices = const [];
    }
    final profiles = AppPreference.instance.playbackPref.deviceAudioProfiles;
    final pick = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('选择输出设备'),
        children: [
          _OutputDeviceOption(
            label: '系统默认设备',
            selected: selected.isEmpty,
            onTap: () => Navigator.pop(dialogContext, ''),
          ),
          for (final device in devices)
            _OutputDeviceOption(
              label: _deviceOptionLabel(profiles[device.key], device.name),
              note: _deviceOptionNote(profiles[device.key], exclusive),
              selected: selected == device.key,
              onTap: () => Navigator.pop(dialogContext, device.key),
            ),
          if (devices.isEmpty)
            const Padding(
              padding: EdgeInsets.fromLTRB(24, 8, 24, 16),
              child: Text(
                '没有读到可用设备。请确认音频驱动正常；独占模式下列表会改用 WASAPI 设备。',
                style: TextStyle(fontSize: AppType.caption),
              ),
            ),
        ],
      ),
    );
    if (pick == null || !mounted) return;
    await playbackService.setOutputDevice(pick);
    if (!mounted) return;
    setState(() {});
  }

  void _setOutputAutoSwitch(bool value) {
    AppPreference.instance.playbackPref.autoSwitchOutputDevice = value;
    unawaited(AppPreference.instance.save());
    setState(() {});
  }

  // ---------------------------------------------------------------------------
  // 构建
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final playbackService = PlayService.instance.playbackService;
    final scheme = Theme.of(context).colorScheme;
    final exclusive = playbackService.wasapiExclusive.value;
    return Scaffold(
      backgroundColor: scheme.surface,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            _header(scheme),
            if (_isImporting) const LinearProgressIndicator(minHeight: 2),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final width = constraints.maxWidth;
                  final horizontal = width >= 900
                      ? 40.0
                      : width >= 600
                      ? 24.0
                      : 16.0;
                  return Scrollbar(
                    controller: _scrollController,
                    child: SingleChildScrollView(
                      controller: _scrollController,
                      physics: _curvePointerActive
                          ? const NeverScrollableScrollPhysics()
                          : null,
                      padding: EdgeInsets.fromLTRB(
                        horizontal,
                        4,
                        horizontal,
                        32,
                      ),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 1040),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              SoundContextBar(
                                deviceName: _deviceDisplayName(playbackService),
                                exclusive: exclusive,
                                hasProfile: playbackService
                                    .currentDeviceHasAudioProfile,
                                eqEnabled: playbackService.eqEnabled,
                                effectsActive:
                                    playbackService.audioEffects.hasToneShaping,
                                enabled: !_isImporting,
                                onEqEnabledChanged: (value) {
                                  playbackService.setEqEnabled(value);
                                  playbackService.savePreference();
                                  setState(() {});
                                },
                                onOpenEffects: _openEffects,
                              ),
                              if (exclusive) ...[
                                const SizedBox(height: 8),
                                const SoundNoticeBar(
                                  text: '独占模式下 EQ / DSP 暂不生效，参数会保留',
                                ),
                              ],
                              if (_advanced) ...[
                                const SizedBox(height: 4),
                                SoundTabBar(
                                  index: _tab.index,
                                  onChanged: (index) {
                                    setState(
                                      () => _tab = SoundPageTab.values[index],
                                    );
                                  },
                                ),
                              ],
                              const SizedBox(height: Spacing.lg),
                              _body(playbackService, scheme),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _deviceDisplayName(PlaybackService playbackService) {
    final name = playbackService.currentOutputDeviceLabel;
    if (name.isEmpty || name.toLowerCase() == 'default') return '系统默认设备';
    return name;
  }

  Widget _header(ColorScheme scheme) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 430;
        return Container(
          height: 56,
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                width: 1,
                color: scheme.onSurface.withValues(alpha: 0.06),
              ),
            ),
          ),
          child: Row(
            children: [
              const SizedBox(width: 4),
              const NavBackBtn(),
              if (!compact) ...[
                const SizedBox(width: 4),
                Text(
                  '声音',
                  style: TextStyle(
                    color: scheme.onSurface,
                    fontSize: AppType.subtitle,
                    fontWeight: AppType.weightSemibold,
                  ),
                ),
              ],
              const SizedBox(width: 8),
              const Expanded(child: DragToMoveArea(child: SizedBox.expand())),
              SoundModeSwitch(advanced: _advanced, onChanged: _setAdvanced),
              const SizedBox(width: 6),
              const WindowControlls(),
            ],
          ),
        );
      },
    );
  }

  Widget _body(PlaybackService playbackService, ColorScheme scheme) {
    if (!_advanced) {
      return _simpleBody(playbackService, scheme);
    }
    switch (_tab) {
      case SoundPageTab.equalizer:
        return _equalizerBody(playbackService, scheme);
      case SoundPageTab.effects:
        return SoundEffectsPanel(
          effects: _effects,
          busy: _isImporting,
          onChanged: (effects) => _updateEffects(effects),
          onCommit: playbackService.savePreference,
          onReset: () => _updateEffects(const AudioDspSettings(), save: true),
        );
      case SoundPageTab.devices:
        return _devicesBody(playbackService);
    }
  }

  // ---------------------------------------------------------------------------
  // 简单模式
  // ---------------------------------------------------------------------------

  Widget _simpleBody(PlaybackService playbackService, ColorScheme scheme) {
    final choices = _presetChoices(playbackService);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SoundPresetStrip(
          chips: _presetChips(choices, playbackService),
          enabled: !_isImporting,
          onSelected: (index) => _applyChoice(choices[index], playbackService),
          onSave: _savePreset,
          more: _moreMenuButton(playbackService),
        ),
        const SizedBox(height: Spacing.lg),
        _curveCard(
          playbackService,
          interactive: false,
          highlightedBands: _activeMacro == null
              ? const <int>{}
              : eqMacroGroups[_activeMacro!]!.bands.toSet(),
        ),
        const SizedBox(height: Spacing.xl),
        AnimatedOpacity(
          duration: MotionDuration.fast,
          opacity: playbackService.eqEnabled ? 1 : 0.5,
          child: SoundSection(
            title: '快捷调节',
            first: true,
            trailing: const SoundStatText('直接写入曲线'),
            child: Column(
              children: [
                for (var i = 0; i < EqMacroTone.values.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 1,
                      color: scheme.onSurface.withValues(alpha: 0.05),
                    ),
                  MacroToneRow(
                    label: eqMacroGroups[EqMacroTone.values[i]]!.label,
                    value: eqMacroValue(_gains, EqMacroTone.values[i]),
                    enabled: !_isImporting,
                    onChanged: (value) => _onMacroChanged(
                      playbackService,
                      EqMacroTone.values[i],
                      value,
                    ),
                    onChangeEnd: () => _onMacroChangeEnd(playbackService),
                    onReset: () =>
                        _resetMacro(playbackService, EqMacroTone.values[i]),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: Spacing.md),
        Text(
          _effectsHint(playbackService),
          style: TextStyle(
            color: scheme.onSurfaceVariant,
            fontSize: AppType.microlabel,
          ),
        ),
      ],
    );
  }

  String _effectsHint(PlaybackService playbackService) {
    if (playbackService.wasapiExclusive.value) {
      return '独占模式不套用 EQ 与音效，切回共享输出后参数继续生效。';
    }
    if (playbackService.audioEffects.hasToneShaping) {
      return '音效处理已开启，点上方音效图标查看滤波与染色设置。';
    }
    return '需要更细的调整就切到专业模式，看到的是同一份曲线。';
  }

  // ---------------------------------------------------------------------------
  // 专业模式 - 均衡器
  // ---------------------------------------------------------------------------

  Widget _equalizerBody(PlaybackService playbackService, ColorScheme scheme) {
    final choices = _presetChoices(playbackService);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SoundPresetStrip(
          chips: _presetChips(choices, playbackService),
          enabled: !_isImporting,
          onSelected: (index) => _applyChoice(choices[index], playbackService),
          onSave: _savePreset,
          more: _moreMenuButton(playbackService),
        ),
        const SizedBox(height: 12),
        _curveCard(playbackService, interactive: true),
        const SizedBox(height: 8),
        BandStrip(
          gains: _gains,
          selected: _selectedBand,
          onSelected: (band) => setState(() => _selectedBand = band),
        ),
        const SizedBox(height: 8),
        _selectedBandRow(playbackService, scheme),
        const SizedBox(height: 12),
        _gainSection(playbackService, scheme),
      ],
    );
  }

  List<PresetChipData> _presetChips(
    List<_PresetChoice> choices,
    PlaybackService playbackService,
  ) {
    final selected = _selectedPresetIndex(choices, playbackService);
    return [
      for (var i = 0; i < choices.length; i++)
        PresetChipData(name: choices[i].name, selected: i == selected),
    ];
  }

  void _toggleMenu(MenuController controller) {
    if (controller.isOpen) {
      controller.close();
    } else {
      controller.open();
    }
  }

  Widget _moreMenuButton(PlaybackService playbackService) {
    final scheme = Theme.of(context).colorScheme;
    final presets = playbackService.eqPresets;
    return MenuAnchor(
      menuChildren: [
        const _MenuSectionLabel('导入', emphasized: true),
        MenuItemButton(
          onPressed: _isImporting ? null : _importWaveletEq,
          leadingIcon: const Icon(Symbols.file_upload),
          child: const Text('导入 Wavelet AutoEq'),
        ),
        MenuItemButton(
          onPressed: _isImporting ? null : _importEqFolder,
          leadingIcon: const Icon(Symbols.folder_open),
          child: const Text('从文件夹批量导入'),
        ),
        if (presets.isNotEmpty) ...[
          const Divider(),
          const _MenuSectionLabel('删除预设'),
          for (final preset in presets)
            MenuItemButton(
              onPressed: () => _deletePreset(preset),
              leadingIcon: Icon(
                Symbols.delete_outline,
                color: scheme.onSurfaceVariant,
              ),
              child: Text(preset.name),
            ),
        ],
        const Divider(),
        MenuItemButton(
          onPressed: _isImporting ? null : () => _resetEq(playbackService),
          leadingIcon: const Icon(Symbols.restart_alt),
          child: const Text('EQ 归零'),
        ),
      ],
      builder: (context, controller, child) {
        return IconButton(
          onPressed: () => _toggleMenu(controller),
          tooltip: '更多',
          icon: const Icon(Symbols.more_horiz, size: 20),
        );
      },
    );
  }

  Widget _curveCard(
    PlaybackService playbackService, {
    required bool interactive,
    Set<int> highlightedBands = const <int>{},
  }) {
    final width = MediaQuery.sizeOf(context).width;
    final height = width >= 900
        ? (interactive ? 320.0 : 260.0)
        : width >= 560
        ? (interactive ? 260.0 : 220.0)
        : (interactive ? 200.0 : 170.0);
    final scheme = Theme.of(context).colorScheme;
    final eqActive = playbackService.eqEnabled;
    return AnimatedOpacity(
      duration: MotionDuration.fast,
      opacity: eqActive ? 1 : 0.5,
      child: Container(
        height: height,
        padding: const EdgeInsets.fromLTRB(6, 10, 6, 4),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.18),
          borderRadius: AppRadius.mdCircular,
        ),
        child: _curveEditor(
          playbackService,
          interactive: interactive,
          highlightedBands: highlightedBands,
        ),
      ),
    );
  }

  Widget _curveEditor(
    PlaybackService playbackService, {
    required bool interactive,
    required Set<int> highlightedBands,
  }) {
    final editor = EqCurveEditor(
      gains: _gains,
      enabled: interactive ? !_isImporting : true,
      selectedBand: _selectedBand,
      highlightSelection: interactive,
      highlightedBands: highlightedBands,
      showFrequencyLabels: !interactive,
      onSelectedBandChanged: (band) => setState(() => _selectedBand = band),
      onGainChanged: (band, value) =>
          _onBandGainChanged(playbackService, band, value),
      onGainChangeEnd: playbackService.savePreference,
    );
    if (!interactive) return IgnorePointer(child: editor);
    // 拖动曲线时临时关掉页面滚动，否则竖向拖拽会被滚动容器抢走。
    return Listener(
      onPointerDown: (_) => _setCurvePointerActive(true),
      onPointerUp: (_) => _setCurvePointerActive(false),
      onPointerCancel: (_) => _setCurvePointerActive(false),
      child: editor,
    );
  }

  void _setCurvePointerActive(bool active) {
    if (_curvePointerActive == active) return;
    setState(() => _curvePointerActive = active);
  }

  Widget _selectedBandRow(PlaybackService playbackService, ColorScheme scheme) {
    final band = _selectedBand.clamp(0, eqBandCount - 1).toInt();
    final gain = _gains[band];
    return Row(
      children: [
        SizedBox(
          width: 64,
          child: Text(
            formatEqFrequency(eqBandFrequenciesHz[band]),
            style: TextStyle(
              color: scheme.onSurface,
              fontSize: AppType.caption,
              fontWeight: AppType.weightSemibold,
            ),
          ),
        ),
        Expanded(
          child: Slider(
            min: eqGainMinDb,
            max: eqGainMaxDb,
            value: gain.clamp(eqGainMinDb, eqGainMaxDb).toDouble(),
            onChanged: _isImporting
                ? null
                : (value) => _onBandGainChanged(playbackService, band, value),
            onChangeEnd: _isImporting
                ? null
                : (_) => playbackService.savePreference(),
          ),
        ),
        SizedBox(
          width: 64,
          child: Text(
            formatEqGain(gain),
            textAlign: TextAlign.end,
            style: TextStyle(
              color: scheme.onSurface,
              fontSize: AppType.caption,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
        IconButton(
          onPressed: _isImporting || gain.abs() < 0.05
              ? null
              : () => _onBandGainChanged(playbackService, band, 0),
          tooltip: '本段归零',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Symbols.restart_alt, size: 18),
        ),
      ],
    );
  }

  Widget _gainSection(PlaybackService playbackService, ColorScheme scheme) {
    final autoGain = playbackService.eqAutoGainEnabled
        ? '自动前级 ${playbackService.eqAutoGainDb.toStringAsFixed(1)} dB'
        : '自动前级已关闭';
    return Container(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(
            width: 1,
            color: scheme.onSurface.withValues(alpha: 0.06),
          ),
        ),
      ),
      child: Column(
        children: [
          InkWell(
            onTap: () => setState(() => _gainExpanded = !_gainExpanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(
                children: [
                  Text(
                    '增益与保护',
                    style: TextStyle(
                      color: scheme.onSurface,
                      fontSize: AppType.caption,
                      fontWeight: AppType.weightSemibold,
                    ),
                  ),
                  const Spacer(),
                  Flexible(
                    child: Text(
                      '前级 ${_preampDb.toStringAsFixed(1)} dB · $autoGain',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: scheme.onSurfaceVariant,
                        fontSize: AppType.microlabel,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                  Icon(
                    _gainExpanded ? Symbols.expand_less : Symbols.expand_more,
                    size: 20,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          if (_gainExpanded) ...[
            _preampRow(playbackService, scheme),
            _autoGainRow(playbackService, scheme),
            if (playbackService.eqAutoGainEnabled)
              _headroomRow(playbackService, scheme),
            const SizedBox(height: 8),
          ],
        ],
      ),
    );
  }

  Widget _preampRow(PlaybackService playbackService, ColorScheme scheme) {
    return Row(
      children: [
        SizedBox(
          width: 64,
          child: Text(
            '前级',
            style: TextStyle(
              color: scheme.onSurface,
              fontSize: AppType.caption,
            ),
          ),
        ),
        Expanded(
          child: Slider(
            min: eqPreampMinDb,
            max: eqPreampMaxDb,
            value: _preampDb.clamp(eqPreampMinDb, eqPreampMaxDb).toDouble(),
            onChanged: _isImporting
                ? null
                : (value) => _onPreampChanged(playbackService, value),
            onChangeEnd: _isImporting
                ? null
                : (_) => playbackService.savePreference(),
          ),
        ),
        SizedBox(
          width: 64,
          child: Text(
            formatEqGain(_preampDb),
            textAlign: TextAlign.end,
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: AppType.caption,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }

  Widget _autoGainRow(PlaybackService playbackService, ColorScheme scheme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              '自动前级',
              style: TextStyle(
                color: scheme.onSurface,
                fontSize: AppType.caption,
              ),
            ),
            const Spacer(),
            Text(
              '${playbackService.eqAutoGainDb.toStringAsFixed(1)} dB',
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: AppType.microlabel,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            Switch(
              value: playbackService.eqAutoGainEnabled,
              onChanged: _isImporting
                  ? null
                  : (value) => _onAutoGainChanged(playbackService, value),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text(
            '按曲线最大增益自动衰减前级，避免输出削波。',
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: AppType.microlabel,
            ),
          ),
        ),
      ],
    );
  }

  Widget _headroomRow(PlaybackService playbackService, ColorScheme scheme) {
    return Row(
      children: [
        SizedBox(
          width: 64,
          child: Text(
            '保护余量',
            style: TextStyle(
              color: scheme.onSurface,
              fontSize: AppType.caption,
            ),
          ),
        ),
        Expanded(
          child: Slider(
            min: 0.0,
            max: 6.0,
            value: playbackService.eqAutoHeadroomDb.clamp(0.0, 6.0).toDouble(),
            onChanged: _isImporting
                ? null
                : (value) => _onHeadroomChanged(playbackService, value),
            onChangeEnd: _isImporting
                ? null
                : (_) => playbackService.savePreference(),
          ),
        ),
        SizedBox(
          width: 64,
          child: Text(
            formatEqGain(playbackService.eqAutoHeadroomDb),
            textAlign: TextAlign.end,
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: AppType.caption,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // 专业模式 - 设备
  // ---------------------------------------------------------------------------

  Widget _devicesBody(PlaybackService playbackService) {
    final profiles = playbackService.deviceAudioProfiles;
    final activeKey = playbackService.activeAudioProfileKey;
    final currentProfile = playbackService.activeDeviceProfile;
    final exclusive = playbackService.wasapiExclusive.value;
    return SoundDevicesPanel(
      exclusive: exclusive,
      hasProfile: playbackService.currentDeviceHasAudioProfile,
      outputDeviceLabel: _outputDeviceLabel(playbackService, exclusive),
      outputDeviceSystemName: _outputDeviceSystemName(
        playbackService,
        exclusive,
      ),
      outputDeviceNote: exclusive ? '' : playbackService.deviceNote(activeKey),
      autoSwitchOutputDevice:
          AppPreference.instance.playbackPref.autoSwitchOutputDevice,
      activeKey: activeKey,
      profiles: profiles,
      currentAutoSwitch: currentProfile?.autoSwitch ?? true,
      onPickOutputDevice: () => _pickOutputDevice(playbackService),
      onAutoSwitchOutputDeviceChanged: _setOutputAutoSwitch,
      onRemember: () => _rememberDevice(playbackService),
      onApplyAll: () => _applyToAllDevices(playbackService),
      onForgetCurrent: () => _forgetCurrentDevice(playbackService),
      onCurrentAutoSwitchChanged: (value) =>
          _setDeviceAutoSwitch(playbackService, activeKey, value),
      onAutoSwitchChanged: (key, value) =>
          _setDeviceAutoSwitch(playbackService, key, value),
      onEditDevice: (key) => _editDevice(playbackService, key),
      onForget: (key) => _forgetDevice(playbackService, key),
      onClearAll: () => _clearDevices(playbackService),
    );
  }
}

class _DeviceEditDialog extends StatefulWidget {
  const _DeviceEditDialog({
    required this.systemName,
    required this.alias,
    required this.note,
  });

  final String systemName;
  final String alias;
  final String note;

  @override
  State<_DeviceEditDialog> createState() => _DeviceEditDialogState();
}

class _DeviceEditDialogState extends State<_DeviceEditDialog> {
  late final TextEditingController _alias = TextEditingController(
    text: widget.alias,
  );
  late final TextEditingController _note = TextEditingController(
    text: widget.note,
  );

  @override
  void dispose() {
    _alias.dispose();
    _note.dispose();
    super.dispose();
  }

  void _submit() {
    Navigator.pop(context, (_alias.text.trim(), _note.text.trim()));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final systemName = widget.systemName.trim();
    return AlertDialog(
      title: const Text('名称与备注'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            systemName.isEmpty ? '未命名设备' : systemName,
            style: TextStyle(
              color: scheme.onSurfaceVariant,
              fontSize: AppType.caption,
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _alias,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: '显示名称',
              hintText: '留空时使用系统设备名',
            ),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _note,
            decoration: const InputDecoration(
              labelText: '备注',
              hintText: '例如：书房耳机、听人声用',
            ),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}

class _OutputDeviceOption extends StatelessWidget {
  const _OutputDeviceOption({
    required this.label,
    required this.selected,
    required this.onTap,
    this.note,
  });

  final String label;
  final String? note;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      title: Text(label),
      subtitle: note == null
          ? null
          : Text(note!, style: const TextStyle(fontSize: AppType.caption)),
      trailing: selected ? const Icon(Symbols.check) : null,
      onTap: onTap,
    );
  }
}

class _PresetChoice {
  const _PresetChoice.builtIn(BuiltInAudioPreset this.builtIn) : preset = null;

  const _PresetChoice.user(EqPreset this.preset) : builtIn = null;

  final BuiltInAudioPreset? builtIn;
  final EqPreset? preset;

  String get name => builtIn?.name ?? preset!.name;
}

class _MenuSectionLabel extends StatelessWidget {
  const _MenuSectionLabel(this.text, {this.emphasized = false});

  final String text;
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Text(
        text,
        style: TextStyle(
          color: emphasized ? scheme.onSurface : scheme.onSurfaceVariant,
          fontSize: emphasized ? AppType.caption : AppType.microlabel,
          fontWeight: AppType.weightSemibold,
        ),
      ),
    );
  }
}
