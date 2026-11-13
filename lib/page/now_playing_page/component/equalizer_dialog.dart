import 'package:pure_music/component/danger_confirm_dialog.dart';
import 'package:pure_music/core/equalizer_action_state.dart';
import 'package:pure_music/core/equalizer_preset_parser.dart';
import 'package:pure_music/core/audio_dsp_settings.dart';
import 'package:pure_music/core/design_tokens.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/page/now_playing_page/component/eq_curve_editor.dart';
import 'package:pure_music/play_service/play_service.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/core/hotkeys.dart';
import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:math' as math;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

const _maxEqImportFileBytes = 8 * 1024 * 1024;
const _maxEqImportTotalBytes = 64 * 1024 * 1024;
const _maxEqImportFileCount = 2048;

enum _DeviceMenuAction { remember, autoSwitch, applyAll, forget }

String _formatFrequency(double hz) {
  if (hz < 1000) return '${hz.round()} Hz';
  final value = hz / 1000;
  final text = value == value.roundToDouble()
      ? value.toStringAsFixed(0)
      : value.toStringAsFixed(1);
  return '$text kHz';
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

class _EqValuePill extends StatelessWidget {
  const _EqValuePill({required this.value});

  final double value;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Container(
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: scheme.primaryContainer,
        borderRadius: AppRadius.mdCircular,
      ),
      child: Text(
        '${value.toStringAsFixed(1)} dB',
        style: TextStyle(
          color: scheme.onPrimaryContainer,
          fontSize: AppType.caption,
          fontWeight: AppType.weightSemibold,
        ),
      ),
    );
  }
}

class EqualizerDialog extends StatefulWidget {
  const EqualizerDialog({super.key});

  @override
  State<EqualizerDialog> createState() => _EqualizerDialogState();
}

class _EqualizerDialogState extends State<EqualizerDialog> {
  late List<double> _gains;
  late double _preampDb;
  late AudioDspSettings _effects;
  late final ValueNotifier<int> _deviceRevision;
  late final ValueNotifier<bool> _exclusiveMode;
  bool _isImportingWaveletEq = false;
  bool _isImportingFolder = false;
  int _tabIndex = 0;
  int _selectedBand = 5;
  bool _gainExpanded = false;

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
  }

  @override
  void dispose() {
    _deviceRevision.removeListener(_reloadFromService);
    _exclusiveMode.removeListener(_onExclusiveModeChanged);
    super.dispose();
  }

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

  void _updateEffects(AudioDspSettings effects, {bool save = false}) {
    _effects = effects.normalized();
    final playbackService = PlayService.instance.playbackService;
    playbackService.setAudioEffects(_effects);
    if (save) playbackService.savePreference();
    setState(() {});
  }

  Widget _effectSlider({
    required String label,
    required double value,
    required double min,
    required double max,
    required String Function(double) format,
    required ValueChanged<double> onChanged,
    bool enabled = true,
  }) {
    return Row(
      children: [
        SizedBox(width: 48, child: Text(label)),
        Expanded(
          child: Slider(
            value: value.clamp(min, max).toDouble(),
            min: min,
            max: max,
            onChanged: enabled ? onChanged : null,
            onChangeEnd: enabled
                ? (_) => PlayService.instance.playbackService.savePreference()
                : null,
          ),
        ),
        SizedBox(
          width: 48,
          child: Text(
            format(value),
            textAlign: TextAlign.end,
            style: const TextStyle(fontSize: AppType.microlabel),
          ),
        ),
      ],
    );
  }

  Future<void> _importWaveletEq() async {
    if (_isImportingWaveletEq || _isImportingFolder) return;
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
    return name.isEmpty ? '导入预设' : name;
  }

  Future<List<int>?> _readEqFileBytes(
    File file, {
    required int remainingBytes,
  }) async {
    if (remainingBytes <= 0) return null;
    final stat = await file.stat();
    if (stat.size > _maxEqImportFileBytes || stat.size > remainingBytes) {
      return null;
    }
    final bytes = await file.readAsBytes();
    if (bytes.length > _maxEqImportFileBytes || bytes.length > remainingBytes) {
      return null;
    }
    return bytes;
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
    if (_isImportingFolder || _isImportingWaveletEq) return;
    setState(() => _isImportingFolder = true);
    try {
      await _runImportEqFolder();
    } catch (error, trace) {
      log.app.error('legacy', '批量导入均衡器预设失败', error: error, stackTrace: trace);
      if (mounted) {
        showTextOnSnackBar('批量导入均衡器预设失败，请查看日志');
      }
    } finally {
      if (mounted) setState(() => _isImportingFolder = false);
    }
  }

  Future<({List<File> files, int skipped})?> _pickEqFolderFiles() async {
    final selected = (await FilePicker.platform.getDirectoryPath(
      dialogTitle: '选择 EQ 文件夹（批量导入 .txt）',
    ))?.trim();
    if (!mounted || selected == null || selected.isEmpty) return null;
    final dir = Directory(selected);
    if (!await dir.exists()) {
      showTextOnSnackBar('未找到文件夹');
      return null;
    }
    final discoveredFiles = <File>[];
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is File && entry.path.toLowerCase().endsWith('.txt')) {
        discoveredFiles.add(entry);
      }
    }
    discoveredFiles.sort(
      (a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()),
    );
    final skippedByCount = math.max(
      0,
      discoveredFiles.length - _maxEqImportFileCount,
    );
    final files = discoveredFiles
        .take(_maxEqImportFileCount)
        .toList(growable: false);
    if (files.isEmpty) {
      showTextOnSnackBar('该文件夹没有可导入的预设');
      return null;
    }
    return (files: files, skipped: skippedByCount);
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
    var failed = skippedByCount;
    for (final file in files) {
      final parsed = await _parseEqFolderFile(
        file,
        playbackService: playbackService,
        remainingBytes: _maxEqImportTotalBytes - totalBytes,
      );
      if (!mounted) return (imported: imported, failed: failed);
      if (parsed == null) {
        failed++;
        continue;
      }
      totalBytes += parsed.bytes;
      imported.add(parsed.preset);
    }
    return (imported: imported, failed: failed);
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
    showTextOnSnackBar('已保存预设', variant: ToastVariant.success);
    setState(() {});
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
    setState(() {}); // Refresh UI
  }

  bool get _isFlatEq {
    if (_preampDb.abs() > 0.001) return false;
    return _gains.every((gain) => gain.abs() <= 0.001);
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

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final playbackService = PlayService.instance.playbackService;
    final viewSize = MediaQuery.sizeOf(context);
    final contentWidth = (viewSize.width - 96).clamp(320.0, 760.0).toDouble();
    final maxContentHeight = (viewSize.height - 240)
        .clamp(380.0, 680.0)
        .toDouble();
    final isEffectsTab = _tabIndex == 1;
    final isImporting = _isImportingWaveletEq || _isImportingFolder;
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: _dialogTitle(scheme, playbackService, isImporting),
      // 音效页按内容高度收尾，EQ 页固定为最大高度让曲线吃掉剩余空间。
      content: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxContentHeight),
        child: SizedBox(
          width: contentWidth,
          child: Column(
            mainAxisSize: isEffectsTab ? MainAxisSize.min : MainAxisSize.max,
            children: [
              _deviceRow(scheme, playbackService),
              const SizedBox(height: 8),
              _tabBar(),
              if (playbackService.wasapiExclusive.value) ...[
                const SizedBox(height: 8),
                _exclusiveNotice(scheme),
              ],
              const SizedBox(height: 8),
              if (isEffectsTab)
                Flexible(
                  child: _tabBody(scheme, playbackService, isImporting),
                )
              else
                Expanded(
                  child: _tabBody(scheme, playbackService, isImporting),
                ),
            ],
          ),
        ),
      ),
      actions: _dialogActions(playbackService, isImporting),
    );
  }

  Widget _exclusiveNotice(ColorScheme scheme) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: AppRadius.mdCircular,
      ),
      child: Text(
        '独占模式下 EQ / DSP 暂不生效，参数会保留',
        style: TextStyle(
          color: scheme.onSecondaryContainer,
          fontSize: AppType.caption,
        ),
      ),
    );
  }

  Widget _tabBody(
    ColorScheme scheme,
    PlaybackService playbackService,
    bool isImporting,
  ) {
    if (_tabIndex == 0) {
      return _buildEqPanel(scheme, playbackService, isImporting);
    }
    return _buildEffectsPanel(disabled: isImporting);
  }

  Widget _dialogTitle(
    ColorScheme scheme,
    PlaybackService playbackService,
    bool isImporting,
  ) {
    return Row(
      children: [
        const Icon(Symbols.graphic_eq),
        const SizedBox(width: 12),
        const Text('均衡器'),
        const Spacer(),
        _presetMenu(playbackService, isImporting),
        IconButton(
          onPressed: isImporting ? null : _importWaveletEq,
          tooltip: '\u5bfc\u5165 Wavelet AutoEq',
          icon: _isImportingWaveletEq
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Symbols.file_upload),
        ),
        IconButton(
          onPressed: isImporting ? null : _importEqFolder,
          tooltip: '从文件夹批量导入',
          icon: _isImportingFolder
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Symbols.folder_open),
        ),
        if (!playbackService.isBassFxLoaded)
          Tooltip(
            message: 'BASS_FX not loaded',
            child: Icon(Symbols.error, color: scheme.error),
          ),
      ],
    );
  }

  void _toggleMenu(MenuController controller) {
    if (controller.isOpen) {
      controller.close();
    } else {
      controller.open();
    }
  }

  Widget _presetMenu(PlaybackService playbackService, bool isImporting) {
    return MenuAnchor(
      builder: (context, controller, child) {
        return IconButton(
          onPressed: isImporting ? null : () => _toggleMenu(controller),
          tooltip: 'EQ 预设',
          icon: const Icon(Symbols.queue_music),
        );
      },
      menuChildren: _presetMenuChildren(playbackService, isImporting),
    );
  }

  List<Widget> _presetMenuChildren(
    PlaybackService playbackService,
    bool isImporting,
  ) {
    final presets = playbackService.eqPresets;
    return [
      const _MenuSectionLabel('EQ 预设', emphasized: true),
      const Divider(),
      const _MenuSectionLabel('我的预设'),
      if (presets.isEmpty)
        const MenuItemButton(onPressed: null, child: Text('暂无自定义预设'))
      else
        ...presets.map((preset) => _presetMenuItem(preset, isImporting)),
      const Divider(),
      const _MenuSectionLabel('内置预设'),
      for (final preset in builtInAudioPresets)
        MenuItemButton(
          onPressed: isImporting
              ? null
              : () => _applyBuiltInPreset(playbackService, preset),
          leadingIcon: const Icon(Symbols.tune),
          child: Text(preset.name),
        ),
      const Divider(),
      MenuItemButton(
        onPressed: isImporting ? null : _savePreset,
        leadingIcon: const Icon(Symbols.save),
        child: const Text('保存当前为预设...'),
      ),
    ];
  }

  Widget _presetMenuItem(EqPreset preset, bool isImporting) {
    final selected = _matchesCurrentGains(preset);
    return MenuItemButton(
      onPressed: isImporting || selected ? null : () => _applyPreset(preset),
      leadingIcon: selected ? const Icon(Symbols.check) : null,
      trailingIcon: IconButton(
        onPressed: isImporting ? null : () => _deletePreset(preset),
        icon: const Icon(Symbols.close, size: 16),
        tooltip: '删除',
      ),
      child: Text(preset.name),
    );
  }

  Future<void> _applyBuiltInPreset(
    PlaybackService playbackService,
    dynamic preset,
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

  Widget _tabBar() {
    return SegmentedButton<int>(
      segments: const [
        ButtonSegment<int>(
          value: 0,
          icon: Icon(Symbols.equalizer, size: 18),
          label: Text('均衡器'),
        ),
        ButtonSegment<int>(
          value: 1,
          icon: Icon(Symbols.tune, size: 18),
          label: Text('音效'),
        ),
      ],
      selected: {_tabIndex},
      showSelectedIcon: false,
      onSelectionChanged: (selection) {
        setState(() => _tabIndex = selection.first);
      },
      style: const ButtonStyle(visualDensity: VisualDensity.compact),
    );
  }

  void _resetCurrentTab(PlaybackService playbackService) {
    if (_tabIndex == 0) {
      setState(() {
        _gains = List.filled(eqBandCount, 0.0);
        _preampDb = 0.0;
      });
      playbackService.applyEqGainsSnapshot(
        List.filled(eqBandCount, 0.0),
        preampDb: 0.0,
      );
      playbackService.savePreference();
      return;
    }
    _updateEffects(const AudioDspSettings(), save: true);
  }

  List<Widget> _dialogActions(
    PlaybackService playbackService,
    bool isImporting,
  ) {
    return [
      TextButton.icon(
        onPressed:
            isImporting || (_tabIndex == 0 ? _isFlatEq : _isDefaultEffects)
            ? null
            : () => _resetCurrentTab(playbackService),
        icon: const Icon(Symbols.restart_alt),
        label: Text(_tabIndex == 0 ? 'EQ 归零' : '重置音效'),
      ),
      TextButton(
        onPressed: isImporting ? null : () => Navigator.of(context).pop(),
        child: const Text('关闭'),
      ),
    ];
  }

  bool get _isDefaultEffects {
    return !_effects.enabled &&
        (_effects.highPassHz - dspHighPassMinHz).abs() < 1e-6 &&
        (_effects.lowPassHz - dspLowPassMaxHz).abs() < 1e-6 &&
        _effects.drive.abs() < 1e-6 &&
        _effects.reverb.abs() < 1e-6 &&
        _effects.punch.abs() < 1e-6 &&
        !_effects.limiterEnabled &&
        (_effects.limiterCeilingDb + 1.0).abs() < 1e-6;
  }

  Widget _buildEqPanel(
    ColorScheme scheme,
    PlaybackService playbackService,
    bool isImporting,
  ) {
    final editable = !isImporting;
    final eqActive = playbackService.eqEnabled;
    final dimmedControls = Opacity(
      opacity: eqActive ? 1 : 0.45,
      child: Column(
        children: [
          _selectedBandRow(scheme, playbackService, isImporting),
          _gainSummaryRow(scheme, playbackService),
          if (_gainExpanded) ...[
            _preampRow(scheme, playbackService, isImporting),
            _autoGainRow(scheme, playbackService, isImporting),
            if (playbackService.eqAutoGainEnabled)
              _headroomRow(playbackService, isImporting),
          ],
        ],
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final curve = Opacity(
          opacity: eqActive ? 1 : 0.45,
          child: EqCurveEditor(
            gains: _gains,
            enabled: editable,
            selectedBand: _selectedBand,
            onSelectedBandChanged: (band) =>
                setState(() => _selectedBand = band),
            onGainChanged: (band, value) =>
                _onBandGainChanged(playbackService, band, value),
            onGainChangeEnd: playbackService.savePreference,
          ),
        );
        Widget buildColumn(Widget curveChild) {
          return Column(
            children: [
              _eqEnableRow(scheme, playbackService, isImporting),
              const SizedBox(height: 4),
              curveChild,
              const SizedBox(height: 4),
              dimmedControls,
            ],
          );
        }

        final minHeight =
            300.0 +
            (_gainExpanded
                ? 96.0 +
                      (playbackService.eqAutoGainEnabled ? 48.0 : 0.0)
                : 0.0);
        if (constraints.maxHeight >= minHeight) {
          return buildColumn(Expanded(child: curve));
        }
        return SingleChildScrollView(
          child: buildColumn(SizedBox(height: 140, child: curve)),
        );
      },
    );
  }

  Widget _gainSummaryRow(ColorScheme scheme, PlaybackService playbackService) {
    final autoGain = playbackService.eqAutoGainEnabled
        ? '防削波 ${playbackService.eqAutoGainDb.toStringAsFixed(1)} dB'
        : '防削波关';
    return Row(
      children: [
        Text(
          '前级 ${_preampDb.toStringAsFixed(1)} dB',
          style: TextStyle(
            color: scheme.onSurfaceVariant,
            fontSize: AppType.microlabel,
          ),
        ),
        const SizedBox(width: 12),
        Text(
          autoGain,
          style: TextStyle(
            color: scheme.onSurfaceVariant,
            fontSize: AppType.microlabel,
          ),
        ),
        const Spacer(),
        TextButton.icon(
          onPressed: () => setState(() => _gainExpanded = !_gainExpanded),
          icon: Icon(
            _gainExpanded ? Symbols.expand_less : Symbols.expand_more,
            size: 18,
          ),
          label: Text(_gainExpanded ? '收起' : '增益与保护'),
        ),
      ],
    );
  }

  void _onBandGainChanged(
    PlaybackService playbackService,
    int band,
    double value,
  ) {
    setState(() => _gains[band] = value);
    playbackService.setEQ(band, value);
  }

  Widget _selectedBandRow(
    ColorScheme scheme,
    PlaybackService playbackService,
    bool isImporting,
  ) {
    final band = _selectedBand.clamp(0, eqBandCount - 1).toInt();
    final gain = _gains[band];
    return Row(
      children: [
        SizedBox(
          width: 64,
          child: Text(
            _formatFrequency(eqBandFrequenciesHz[band]),
            style: TextStyle(
              color: scheme.onSurface,
              fontSize: AppType.caption,
              fontWeight: AppType.weightSemibold,
            ),
          ),
        ),
        _EqValuePill(value: gain),
        Expanded(
          child: Slider(
            min: eqGainMinDb,
            max: eqGainMaxDb,
            value: gain.clamp(eqGainMinDb, eqGainMaxDb).toDouble(),
            onChanged: isImporting
                ? null
                : (value) => _onBandGainChanged(playbackService, band, value),
            onChangeEnd: isImporting
                ? null
                : (_) => playbackService.savePreference(),
          ),
        ),
        TextButton(
          onPressed: isImporting || gain.abs() < 0.001
              ? null
              : () {
                  _onBandGainChanged(playbackService, band, 0);
                  playbackService.savePreference();
                },
          child: const Text('归零'),
        ),
      ],
    );
  }

  Widget _deviceRow(ColorScheme scheme, PlaybackService playbackService) {
    final exclusive = playbackService.wasapiExclusive.value;
    final name = playbackService.currentOutputDeviceName;
    final displayName = name.isEmpty || name.toLowerCase() == 'default'
        ? '系统默认设备'
        : name;
    final hasProfile =
        !exclusive && playbackService.currentDeviceHasAudioProfile;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.4),
        borderRadius: AppRadius.mdCircular,
      ),
      child: Row(
        children: [
          Icon(
            exclusive ? Symbols.headset : Symbols.speaker,
            size: 16,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '输出：$displayName',
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: scheme.onSurface,
                fontSize: AppType.caption,
              ),
            ),
          ),
          if (exclusive)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Text(
                '独占',
                style: TextStyle(
                  color: scheme.onSurfaceVariant,
                  fontSize: AppType.microlabel,
                ),
              ),
            )
          else ...[
            Text(
              hasProfile ? '已记忆' : '未记忆',
              style: TextStyle(
                color: hasProfile ? scheme.primary : scheme.onSurfaceVariant,
                fontSize: AppType.microlabel,
              ),
            ),
            PopupMenuButton<_DeviceMenuAction>(
              tooltip: '设备配置',
              icon: const Icon(Symbols.more_vert, size: 18),
              padding: EdgeInsets.zero,
              onSelected: (action) => _onDeviceMenu(action, playbackService),
              itemBuilder: (context) => _deviceMenuItems(playbackService),
            ),
          ],
        ],
      ),
    );
  }

  List<PopupMenuEntry<_DeviceMenuAction>> _deviceMenuItems(
    PlaybackService playbackService,
  ) {
    final profile = playbackService.activeDeviceProfile;
    final globalAutoSwitch =
        AppPreference.instance.playbackPref.autoSwitchOutputDevice;
    return [
      const PopupMenuItem(
        value: _DeviceMenuAction.remember,
        child: Text('记住当前设置'),
      ),
      if (profile == null)
        const PopupMenuItem<_DeviceMenuAction>(
          enabled: false,
          child: Text('调整 EQ 后会自动记忆'),
        )
      else ...[
        const PopupMenuDivider(),
        PopupMenuItem(
          value: _DeviceMenuAction.autoSwitch,
          enabled: globalAutoSwitch,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                globalAutoSwitch ? '接入时自动切换' : '接入时自动切换（总开关已关）',
              ),
              if (profile.autoSwitch) ...[
                const SizedBox(width: 12),
                const Icon(Symbols.check, size: 18),
              ],
            ],
          ),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: _DeviceMenuAction.applyAll,
          enabled: playbackService.deviceAudioProfiles.length > 1,
          child: const Text('同步到所有已记忆设备'),
        ),
        const PopupMenuItem(
          value: _DeviceMenuAction.forget,
          child: Text('忘记此设备'),
        ),
      ],
    ];
  }

  void _onDeviceMenu(
    _DeviceMenuAction action,
    PlaybackService playbackService,
  ) {
    final key = playbackService.activeAudioProfileKey;
    switch (action) {
      case _DeviceMenuAction.remember:
        playbackService.savePreference();
        showTextOnSnackBar('已记住当前设备的 EQ 和音效');
      case _DeviceMenuAction.autoSwitch:
        final profile = playbackService.activeDeviceProfile;
        if (profile == null) return;
        final next = !profile.autoSwitch;
        playbackService.setDeviceAutoSwitch(key, next);
        unawaited(AppPreference.instance.save());
        showTextOnSnackBar(next ? '这台设备接入时自动切换' : '这台设备接入时不再自动切换');
      case _DeviceMenuAction.applyAll:
        final count = playbackService.applyCurrentProfileToAllDevices();
        unawaited(AppPreference.instance.save());
        showTextOnSnackBar('已同步到 $count 台已记忆设备');
      case _DeviceMenuAction.forget:
        playbackService.forgetDeviceProfile(key);
        unawaited(AppPreference.instance.save());
        showTextOnSnackBar('已忘记这台设备，下次调整时会重新记忆');
    }
    setState(() {});
  }

  Widget _eqEnableRow(
    ColorScheme scheme,
    PlaybackService playbackService,
    bool isImporting,
  ) {
    return Row(
      children: [
        Text(
          '启用均衡器',
          style: TextStyle(
            color: scheme.onSurface,
            fontWeight: AppType.weightSemibold,
          ),
        ),
        const Spacer(),
        if (!playbackService.eqEnabled)
          Flexible(
            child: Text(
              '未启用，调整不会生效',
              textAlign: TextAlign.right,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: AppType.microlabel,
              ),
            ),
          ),
        const SizedBox(width: 8),
        Switch(
          value: playbackService.eqEnabled,
          onChanged: isImporting
              ? null
              : (value) {
                  playbackService.setEqEnabled(value);
                  playbackService.savePreference();
                  setState(() {});
                },
        ),
      ],
    );
  }

  Widget _preampRow(
    ColorScheme scheme,
    PlaybackService playbackService,
    bool isImporting,
  ) {
    return Row(
      children: [
        Text(
          '前级增益',
          style: TextStyle(
            color: scheme.onSurface,
            fontWeight: AppType.weightSemibold,
          ),
        ),
        const SizedBox(width: 8),
        _EqValuePill(value: _preampDb),
        const SizedBox(width: 12),
        Expanded(
          child: Slider(
            min: -24.0,
            max: 24.0,
            value: _preampDb.clamp(-24.0, 24.0).toDouble(),
            onChanged: isImporting
                ? null
                : (value) => _onPreampChanged(playbackService, value),
            onChangeEnd: isImporting
                ? null
                : (_) => playbackService.savePreference(),
          ),
        ),
      ],
    );
  }

  void _onPreampChanged(PlaybackService playbackService, double value) {
    setState(() => _preampDb = value);
    playbackService.setEqPreampDb(value);
  }

  Widget _autoGainRow(
    ColorScheme scheme,
    PlaybackService playbackService,
    bool isImporting,
  ) {
    return Row(
      children: [
        const Text('自动防削波'),
        const Spacer(),
        Text(
          '${playbackService.eqAutoGainDb.toStringAsFixed(1)} dB',
          style: TextStyle(
            color: scheme.onSurfaceVariant,
            fontSize: AppType.microlabel,
          ),
        ),
        Switch(
          value: playbackService.eqAutoGainEnabled,
          onChanged: isImporting
              ? null
              : (value) {
                  playbackService.setEqAutoGainEnabled(value);
                  playbackService.savePreference();
                  setState(() {});
                },
        ),
      ],
    );
  }

  void _onHeadroomChanged(PlaybackService playbackService, double value) {
    playbackService.setEqAutoHeadroomDb(value);
    setState(() {});
  }

  Widget _headroomRow(PlaybackService playbackService, bool isImporting) {
    return Row(
      children: [
        const Text('保护余量'),
        const SizedBox(width: 8),
        _EqValuePill(value: playbackService.eqAutoHeadroomDb),
        const SizedBox(width: 12),
        Expanded(
          child: Slider(
            min: 0.0,
            max: 6.0,
            value: playbackService.eqAutoHeadroomDb.clamp(0.0, 6.0).toDouble(),
            onChanged: isImporting
                ? null
                : (value) => _onHeadroomChanged(playbackService, value),
            onChangeEnd: isImporting
                ? null
                : (_) => playbackService.savePreference(),
          ),
        ),
      ],
    );
  }

  Widget _buildEffectsPanel({required bool disabled}) {
    final active = _effects.enabled;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _effectsEnableRow(disabled),
          Opacity(
            opacity: active ? 1 : 0.45,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _limiterRow(disabled),
                if (_effects.limiterEnabled)
                  _effectSlider(
                    label: '上限',
                    value: _effects.limiterCeilingDb,
                    min: -12,
                    max: -0.1,
                    format: (value) => '${value.toStringAsFixed(1)}dB',
                    onChanged: (value) => _updateEffects(
                      _effects.copyWith(limiterCeilingDb: value),
                    ),
                    enabled: !disabled,
                  ),
                ..._toneSliders(disabled),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '处理顺序：EQ → 滤波 → 染色 → 压缩 → 输出 → 峰值保护',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              fontSize: AppType.microlabel,
            ),
          ),
        ],
      ),
    );
  }

  Widget _effectsEnableRow(bool disabled) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        const Text('启用音效处理'),
        const Spacer(),
        if (!_effects.enabled)
          Flexible(
            child: Text(
              '未启用，调整不会生效',
              textAlign: TextAlign.right,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: scheme.onSurfaceVariant,
                fontSize: AppType.microlabel,
              ),
            ),
          ),
        const SizedBox(width: 8),
        Switch(
          value: _effects.enabled,
          onChanged: disabled
              ? null
              : (value) {
                  _updateEffects(_effects.copyWith(enabled: value), save: true);
                },
        ),
      ],
    );
  }

  void _onLimiterChanged(bool value) {
    _updateEffects(_effects.copyWith(limiterEnabled: value), save: true);
  }

  Widget _limiterRow(bool disabled) {
    return Row(
      children: [
        const Text('峰值保护'),
        const Spacer(),
        Switch(
          value: _effects.limiterEnabled,
          onChanged: disabled ? null : _onLimiterChanged,
        ),
      ],
    );
  }

  List<Widget> _toneSliders(bool disabled) {
    return [
      _effectSlider(
        label: '高通',
        value: _effects.highPassHz,
        min: dspHighPassMinHz,
        max: math.min(
          dspHighPassMaxHz,
          _effects.lowPassHz - dspMinimumPassBandGapHz,
        ),
        format: _formatFrequency,
        onChanged: (value) =>
            _updateEffects(_effects.copyWith(highPassHz: value)),
        enabled: !disabled,
      ),
      _effectSlider(
        label: '低通',
        value: _effects.lowPassHz,
        min: math.max(
          dspLowPassMinHz,
          _effects.highPassHz + dspMinimumPassBandGapHz,
        ),
        max: dspLowPassMaxHz,
        format: _formatFrequency,
        onChanged: (value) =>
            _updateEffects(_effects.copyWith(lowPassHz: value)),
        enabled: !disabled,
      ),
      _percentToneSlider(
        label: '驱动',
        value: _effects.drive,
        disabled: disabled,
        update: (value) => _effects.copyWith(drive: value),
      ),
      _percentToneSlider(
        label: '混响',
        value: _effects.reverb,
        disabled: disabled,
        update: (value) => _effects.copyWith(reverb: value),
      ),
      _percentToneSlider(
        label: '压缩',
        value: _effects.punch,
        disabled: disabled,
        update: (value) => _effects.copyWith(punch: value),
      ),
    ];
  }

  Widget _percentToneSlider({
    required String label,
    required double value,
    required bool disabled,
    required AudioDspSettings Function(double value) update,
  }) {
    return _effectSlider(
      label: label,
      value: value,
      min: 0,
      max: 1,
      format: (v) => '${(v * 100).round()}%',
      onChanged: (v) => _updateEffects(update(v)),
      enabled: !disabled,
    );
  }
}
