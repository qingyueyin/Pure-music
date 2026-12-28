import 'package:pure_music/core/equalizer_action_state.dart';
import 'package:pure_music/core/audio_dsp_settings.dart';
import 'package:pure_music/core/preference.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/play_service/audio_echo_log_recorder.dart';
import 'package:pure_music/native/bass/bass_player.dart';

final class _EqRuntimeSnapshot {
  const _EqRuntimeSnapshot({
    required this.gains,
    required this.eqEnabled,
    required this.preampDb,
    required this.eqAutoGainEnabled,
    required this.eqAutoHeadroomDb,
    required this.audioDspSettings,
    required this.presets,
  });

  final List<double> gains;
  final bool eqEnabled;
  final double preampDb;
  final bool eqAutoGainEnabled;
  final double eqAutoHeadroomDb;
  final AudioDspSettings audioDspSettings;
  final List<EqPreset> presets;
}

/// EQ 控制服务，从 PlaybackService 提取
/// 管理均衡器增益、预设、自动增益和输出增益应用
class EqualizerService {
  final BassPlayer _player;
  final PlaybackPreference _pref;

  /// 上一次套用配置的设备 key，用于设备拔掉时把参数写回正确的档案。
  String _appliedDeviceKey = '';

  /// 独占模式下只关闭播放器里的 EQ / DSP，保存的配置保持不动。
  bool _exclusiveOverride = false;

  EqualizerService(this._player, this._pref) {
    _player.setEqEnabled(_pref.eqEnabled);
    _player.setEqPreampDb(_pref.eqPreampDb);
    _player.applyEqGains(_pref.eqGains, smooth: false);
    final effects = _pref.audioDspSettings.normalized();
    _pref.audioDspSettings = effects;
    _player.setAudioEffects(effects);
    _applyOutputGain(smooth: true);
  }

  double get eqPreampDb => _pref.eqPreampDb;
  bool get eqAutoGainEnabled => _pref.eqAutoGainEnabled;
  double get eqAutoHeadroomDb => _pref.eqAutoHeadroomDb;
  double get eqAutoGainDb => eqAutoGainEnabled ? _computeEqAutoGainDb() : 0.0;
  List<double> get eqGains => _player.eqGains;
  List<EqPreset> get eqPresets => _pref.eqPresets;
  bool get eqEnabled => _pref.eqEnabled;
  AudioDspSettings get audioEffects => _pref.audioDspSettings;

  /// 当前实际输出设备对应的配置 key。优先用已套用的 key，避免每次读取都重新枚举设备。
  String get activeDeviceKey {
    if (_appliedDeviceKey.isNotEmpty) return _appliedDeviceKey;
    return _resolveSharedDeviceKey();
  }

  String _resolveSharedDeviceKey() {
    final current = _player.currentSharedDeviceKey;
    return current.isNotEmpty
        ? current
        : _player.resolveSharedDeviceKey(_pref.sharedOutputDevice);
  }

  double _computeEqAutoGainDb() {
    return computeEqAutoGainDb(
      eqEnabled: _pref.eqEnabled,
      gains: _player.eqGains,
      preampDb: _pref.eqPreampDb,
      autoHeadroomDb: eqAutoHeadroomDb,
      sampleRate: _player.streamSampleRate,
      useDx8Fallback: !_player.isBassFxLoaded,
    );
  }

  void _applyOutputGain({bool smooth = false}) {
    final eqActive = _pref.eqEnabled && !_exclusiveOverride;
    final preampDb = eqActive ? eqPreampDb : 0.0;
    final autoGainDb = eqActive && eqAutoGainEnabled ? eqAutoGainDb : 0.0;
    final targetVolume = eqOutputVolume(
      volumeDsp: _pref.volumeDsp,
      totalDb: preampDb + autoGainDb,
    );
    if (smooth) {
      _player.fadeToVolumeDsp(targetVolume);
    } else {
      _player.setVolumeDsp(targetVolume);
    }
  }

  void refreshEQ() {
    _player.refreshEQ();
    _applyOutputGain(smooth: true);
  }

  void setEQ(int band, double gain) {
    log.bass.info('legacy', '[action] setEQ band=$band gain=$gain');
    AudioEchoLogRecorder.instance.mark(
      'setEQ',
      extra: {'band': band, 'gain': gain},
    );
    final next = gain.isFinite
        ? gain.clamp(eqGainMinDb, eqGainMaxDb).toDouble()
        : 0.0;
    if (_exclusiveOverride) {
      // 独占下只更新保存值，不碰播放器，避免触发退出独占。
      final gains = List<double>.from(_player.eqGains);
      if (band >= 0 && band < gains.length) gains[band] = next;
      _pref.eqGains = normalizedEqGains(gains);
      _player.applyAudioProfile(
        gains: _pref.eqGains,
        enabled: false,
        preampDb: 0.0,
        audioEffects: _pref.audioDspSettings.copyWith(
          enabled: false,
          limiterEnabled: false,
        ),
        refresh: false,
      );
    } else {
      _player.setEQ(band, next);
      if (band >= 0 && band < _pref.eqGains.length) {
        _pref.eqGains[band] = next;
      }
    }
    _applyOutputGain(smooth: true);
  }

  void setEqEnabled(bool enabled) {
    if (_pref.eqEnabled == enabled) return;
    _pref.eqEnabled = enabled;
    if (!_exclusiveOverride) _player.setEqEnabled(enabled);
    _applyOutputGain(smooth: true);
  }

  void setAudioEffects(AudioDspSettings settings) {
    final normalized = settings.normalized();
    _pref.audioDspSettings = normalized;
    if (!_exclusiveOverride) _player.setAudioEffects(normalized);
  }

  List<String> disableForExclusiveMode() {
    _exclusiveOverride = true;
    final disabled = <String>[];
    if (!_player.isEqNeutral) {
      _player.setEqEnabled(false);
      disabled.add('EQ');
    }
    if (!_player.isDspNeutral) {
      _player.setAudioEffects(
        _pref.audioDspSettings.copyWith(enabled: false, limiterEnabled: false),
      );
      disabled.add('DSP');
    }
    _applyOutputGain();
    return disabled;
  }

  /// 退出独占后把保存的配置重新套到播放器上。
  bool restoreAfterExclusiveMode() {
    if (!_exclusiveOverride || _player.wasapiExclusive) return false;
    _exclusiveOverride = false;
    final key = _resolveSharedDeviceKey();
    if (key != _appliedDeviceKey) {
      if (_appliedDeviceKey.isNotEmpty) captureActiveDeviceProfile(touch: false);
      if (key.isNotEmpty && _pref.deviceAudioProfiles.containsKey(key)) {
        applyDeviceProfile(key);
        return true;
      }
      _appliedDeviceKey = key;
    }
    _applyPlayerFromPrefs();
    if (key.isNotEmpty) captureActiveDeviceProfile();
    return true;
  }

  /// 独占切换失败回落时，如果播放器已经不在独占状态，恢复配置。
  bool handleExclusiveModeEnded() {
    return restoreAfterExclusiveMode();
  }

  /// 把当前 EQ / DSP 状态写进当前设备的配置。
  void captureActiveDeviceProfile({bool touch = true}) {
    final key = activeDeviceKey;
    if (key.isEmpty) return;
    final existing = _pref.deviceAudioProfiles[key];
    // touch 为 false 只表示把参数写回旧设备，没有档案就不该凭空建档。
    if (!touch && existing == null) return;
    _pref.deviceAudioProfiles[key] = DeviceAudioProfile(
      deviceName:
          _player.sharedDeviceForKey(key)?.name ?? existing?.deviceName ?? '',
      eqGains: List<double>.from(_player.eqGains),
      eqEnabled: _pref.eqEnabled,
      eqPreampDb: _pref.eqPreampDb,
      eqAutoGainEnabled: _pref.eqAutoGainEnabled,
      eqAutoHeadroomDb: _pref.eqAutoHeadroomDb,
      audioDspSettings: _pref.audioDspSettings,
      updatedAtMs: touch
          ? DateTime.now().millisecondsSinceEpoch
          : existing?.updatedAtMs ?? 0,
      autoSwitch: existing?.autoSwitch ?? true,
      alias: existing?.alias ?? '',
      note: existing?.note ?? '',
    );
    _appliedDeviceKey = key;
    _pruneDeviceProfiles();
  }

  /// 套用指定设备的配置；没有档案时沿用当前设置并建档。
  void applyDeviceProfile(String deviceKey, {bool refresh = true}) {
    if (_player.wasapiExclusive) return;
    final profile = _pref.deviceAudioProfiles[deviceKey];
    if (profile == null) {
      _appliedDeviceKey = deviceKey;
      captureActiveDeviceProfile();
      return;
    }
    _pref.eqEnabled = profile.eqEnabled;
    _pref.eqPreampDb = normalizedEqPreampDb(profile.eqPreampDb);
    _pref.eqAutoGainEnabled = profile.eqAutoGainEnabled;
    _pref.eqAutoHeadroomDb = profile.eqAutoHeadroomDb
        .clamp(0.0, 24.0)
        .toDouble();
    _pref.audioDspSettings = profile.audioDspSettings.normalized();
    _pref.eqGains = normalizedEqGains(profile.eqGains);
    _appliedDeviceKey = deviceKey;
    _player.applyAudioProfile(
      gains: _pref.eqGains,
      enabled: _pref.eqEnabled,
      preampDb: _pref.eqPreampDb,
      audioEffects: _pref.audioDspSettings,
      refresh: refresh,
    );
    _applyOutputGain(smooth: true);
    // 记录该设备最近一次作为输出设备使用的时间。
    captureActiveDeviceProfile();
  }

  /// 套用当前实际输出设备的配置。
  void applyActiveDeviceProfile({bool refresh = true}) {
    if (_player.wasapiExclusive || _exclusiveOverride) return;
    final key = _resolveSharedDeviceKey();
    if (key.isEmpty) {
      _appliedDeviceKey = '';
      return;
    }
    applyDeviceProfile(key, refresh: refresh);
  }

  void _applyPlayerFromPrefs() {
    _player.applyAudioProfile(
      gains: _pref.eqGains,
      enabled: _pref.eqEnabled,
      preampDb: _pref.eqPreampDb,
      audioEffects: _pref.audioDspSettings,
    );
    _applyOutputGain(smooth: true);
  }

  void _pruneDeviceProfiles() {
    const maxProfiles = 32;
    final profiles = _pref.deviceAudioProfiles;
    if (profiles.length <= maxProfiles) return;
    final entries = profiles.entries.toList()
      ..sort((a, b) => a.value.updatedAtMs.compareTo(b.value.updatedAtMs));
    for (var i = 0; i < entries.length - maxProfiles; i++) {
      profiles.remove(entries[i].key);
    }
  }

  /// 已记忆的设备，按最近使用时间从新到旧。
  List<MapEntry<String, DeviceAudioProfile>> get deviceAudioProfiles {
    return _pref.deviceAudioProfiles.entries.toList()
      ..sort((a, b) => b.value.updatedAtMs.compareTo(a.value.updatedAtMs));
  }

  DeviceAudioProfile? get activeDeviceProfile =>
      _pref.deviceAudioProfiles[activeDeviceKey];

  bool setDeviceAutoSwitch(String deviceKey, bool value) {
    final profile = _pref.deviceAudioProfiles[deviceKey];
    if (profile == null || profile.autoSwitch == value) return false;
    profile.autoSwitch = value;
    return true;
  }

  /// 自定义设备显示名，空字符串表示恢复系统设备名。
  bool setDeviceAlias(String deviceKey, String alias) {
    final profile = _pref.deviceAudioProfiles[deviceKey];
    final next = alias.trim();
    if (profile == null || profile.alias == next) return false;
    profile.alias = next;
    return true;
  }

  bool setDeviceNote(String deviceKey, String note) {
    final profile = _pref.deviceAudioProfiles[deviceKey];
    final next = note.trim();
    if (profile == null || profile.note == next) return false;
    profile.note = next;
    return true;
  }

  String deviceAlias(String deviceKey) =>
      _pref.deviceAudioProfiles[deviceKey]?.alias ?? '';

  String deviceNote(String deviceKey) =>
      _pref.deviceAudioProfiles[deviceKey]?.note ?? '';

  bool forgetDeviceProfile(String deviceKey) =>
      _pref.deviceAudioProfiles.remove(deviceKey) != null;

  int clearDeviceProfiles() {
    final count = _pref.deviceAudioProfiles.length;
    _pref.deviceAudioProfiles.clear();
    return count;
  }

  /// 把当前 EQ / DSP 复制到所有已记忆设备，保留设备名和自动切换开关。
  int applyCurrentProfileToAllDevices() {
    final profiles = _pref.deviceAudioProfiles.values;
    for (final profile in profiles) {
      profile.eqGains = List<double>.from(_pref.eqGains);
      profile.eqEnabled = _pref.eqEnabled;
      profile.eqPreampDb = _pref.eqPreampDb;
      profile.eqAutoGainEnabled = _pref.eqAutoGainEnabled;
      profile.eqAutoHeadroomDb = _pref.eqAutoHeadroomDb;
      profile.audioDspSettings = _pref.audioDspSettings;
    }
    return _pref.deviceAudioProfiles.length;
  }

  void setEqPreampDb(double value) {
    final next = value.isFinite ? value.clamp(-24.0, 24.0).toDouble() : 0.0;
    if (_pref.eqPreampDb == next) return;
    _pref.eqPreampDb = next;
    if (!_exclusiveOverride) _player.setEqPreampDb(next);
    _applyOutputGain(smooth: true);
  }

  void setEqAutoGainEnabled(bool enabled) {
    if (_pref.eqAutoGainEnabled == enabled) return;
    _pref.eqAutoGainEnabled = enabled;
    _applyOutputGain(smooth: true);
  }

  void setEqAutoHeadroomDb(double value) {
    final next = value.isFinite ? value.clamp(0.0, 24.0).toDouble() : 0.0;
    if (_pref.eqAutoHeadroomDb == next) return;
    _pref.eqAutoHeadroomDb = next;
    _applyOutputGain(smooth: true);
  }

  Future<bool> saveEqPreset(String name) {
    return saveEqPresetBatch([
      EqPreset(
        name,
        List<double>.from(_player.eqGains),
        eqEnabled: _pref.eqEnabled,
        preampDb: _pref.eqPreampDb,
        eqAutoGainEnabled: _pref.eqAutoGainEnabled,
        eqAutoHeadroomDb: _pref.eqAutoHeadroomDb,
        audioDspSettings: _pref.audioDspSettings,
      ),
    ]);
  }

  Future<bool> saveEqPresetBatch(Iterable<EqPreset> presets) async {
    final snapshots = _normalizePresetSnapshots(presets);
    if (snapshots.isEmpty) return false;

    final oldPresets = List<EqPreset>.from(_pref.eqPresets);
    _replacePresets(snapshots);
    final saved = await AppPreference.instance.save();
    if (!saved) _pref.eqPresets = oldPresets;
    return saved;
  }

  Future<bool> importEqPresetsAndApplyLast(Iterable<EqPreset> presets) async {
    final snapshots = _normalizePresetSnapshots(presets);
    if (snapshots.isEmpty) return false;

    return _applyAndSave(() {
      _replacePresets(snapshots);
      final last = snapshots.last;
      _applySnapshot(
        gains: last.gains,
        eqEnabled: last.hasAudioState ? last.eqEnabled : null,
        preampDb: last.hasAudioState ? last.preampDb : null,
        eqAutoGainEnabled: last.hasAudioState ? last.eqAutoGainEnabled : null,
        eqAutoHeadroomDb: last.hasAudioState ? last.eqAutoHeadroomDb : null,
        audioDspSettings: last.hasAudioState ? last.audioDspSettings : null,
      );
    });
  }

  List<EqPreset> _normalizePresetSnapshots(Iterable<EqPreset> presets) {
    final snapshots = <EqPreset>[];
    for (final preset in presets) {
      final name = normalizedEqPresetName(preset.name);
      if (name.isEmpty) continue;
      snapshots.add(
        EqPreset(
          name,
          normalizedEqGains(preset.gains),
          bandModelVersion: currentEqBandModelVersion,
          hasAudioState: preset.hasAudioState,
          eqEnabled: preset.eqEnabled,
          preampDb: normalizedEqPreampDb(preset.preampDb),
          eqAutoGainEnabled: preset.eqAutoGainEnabled,
          eqAutoHeadroomDb: preset.eqAutoHeadroomDb.clamp(0.0, 24.0).toDouble(),
          audioDspSettings: preset.audioDspSettings.normalized(),
        ),
      );
    }
    return snapshots;
  }

  void _replacePresets(Iterable<EqPreset> snapshots) {
    for (final snapshot in snapshots) {
      final key = eqPresetNameKey(snapshot.name);
      final existingIndex = _pref.eqPresets.indexWhere(
        (e) => eqPresetNameKey(e.name) == key,
      );
      if (existingIndex >= 0) {
        final existing = _pref.eqPresets[existingIndex];
        _pref.eqPresets[existingIndex] = _copyEqPreset(
          snapshot,
          name: normalizedEqPresetName(existing.name),
        );
      } else {
        _pref.eqPresets.add(_copyEqPreset(snapshot));
      }
    }
  }

  EqPreset _copyEqPreset(EqPreset preset, {String? name}) {
    return EqPreset(
      name ?? preset.name,
      List<double>.from(preset.gains),
      bandModelVersion: currentEqBandModelVersion,
      hasAudioState: preset.hasAudioState,
      eqEnabled: preset.eqEnabled,
      preampDb: preset.preampDb,
      eqAutoGainEnabled: preset.eqAutoGainEnabled,
      eqAutoHeadroomDb: preset.eqAutoHeadroomDb,
      audioDspSettings: preset.audioDspSettings,
    );
  }

  Future<bool> removeEqPreset(String name) async {
    final oldPresets = List<EqPreset>.from(_pref.eqPresets);
    _pref.eqPresets.removeWhere(
      (e) => shouldRemoveEqPresetName(storedName: e.name, targetName: name),
    );
    final saved = await AppPreference.instance.save();
    if (!saved) _pref.eqPresets = oldPresets;
    return saved;
  }

  Future<bool> applyEqPreset(EqPreset preset) async {
    return _applyAndSave(() {
      _applySnapshot(
        gains: preset.gains,
        eqEnabled: preset.hasAudioState ? preset.eqEnabled : null,
        preampDb: preset.hasAudioState ? preset.preampDb : null,
        eqAutoGainEnabled: preset.hasAudioState
            ? preset.eqAutoGainEnabled
            : null,
        eqAutoHeadroomDb: preset.hasAudioState ? preset.eqAutoHeadroomDb : null,
        audioDspSettings: preset.hasAudioState ? preset.audioDspSettings : null,
      );
    });
  }

  void applyEqGainsSnapshot(List<double> gains, {double? preampDb}) {
    _applySnapshot(gains: gains, preampDb: preampDb);
  }

  Future<bool> applyBuiltInAudioPreset(BuiltInAudioPreset preset) async {
    return _applyAndSave(() {
      _applySnapshot(
        gains: preset.gains,
        eqEnabled: true,
        preampDb: preset.preampDb,
        eqAutoGainEnabled: true,
        eqAutoHeadroomDb: _pref.eqAutoHeadroomDb,
      );
    });
  }

  _EqRuntimeSnapshot _captureRuntimeSnapshot() {
    return _EqRuntimeSnapshot(
      gains: List<double>.from(_player.eqGains),
      eqEnabled: _pref.eqEnabled,
      preampDb: _pref.eqPreampDb,
      eqAutoGainEnabled: _pref.eqAutoGainEnabled,
      eqAutoHeadroomDb: _pref.eqAutoHeadroomDb,
      audioDspSettings: _pref.audioDspSettings,
      presets: List<EqPreset>.from(_pref.eqPresets),
    );
  }

  void _restoreRuntimeSnapshot(_EqRuntimeSnapshot snapshot) {
    _pref.eqPresets = List<EqPreset>.from(snapshot.presets);
    _applySnapshot(
      gains: snapshot.gains,
      eqEnabled: snapshot.eqEnabled,
      preampDb: snapshot.preampDb,
      eqAutoGainEnabled: snapshot.eqAutoGainEnabled,
      eqAutoHeadroomDb: snapshot.eqAutoHeadroomDb,
      audioDspSettings: snapshot.audioDspSettings,
    );
    captureActiveDeviceProfile(touch: false);
  }

  Future<bool> _applyAndSave(void Function() apply) async {
    final previous = _captureRuntimeSnapshot();
    try {
      apply();
      captureActiveDeviceProfile();
      final saved = await AppPreference.instance.save();
      if (!saved) _restoreRuntimeSnapshot(previous);
      return saved;
    } catch (error, trace) {
      log.bass.error('legacy', '应用 EQ 预设失败', error: error, stackTrace: trace);
      try {
        _restoreRuntimeSnapshot(previous);
      } catch (restoreError, restoreTrace) {
        log.bass.error(
          'legacy',
          '回滚 EQ 预设失败',
          error: restoreError,
          stackTrace: restoreTrace,
        );
      }
      return false;
    }
  }

  void _applySnapshot({
    required Iterable<double> gains,
    bool? eqEnabled,
    double? preampDb,
    bool? eqAutoGainEnabled,
    double? eqAutoHeadroomDb,
    AudioDspSettings? audioDspSettings,
  }) {
    final nextGains = normalizedEqGains(gains);
    final nextPreampDb = preampDb == null
        ? _pref.eqPreampDb
        : preampDb.clamp(eqPreampMinDb, eqPreampMaxDb).toDouble();
    final currentVolume = _player.volumeDsp;
    if (currentVolume > 0.0 && currentVolume.isFinite) {
      _player.setVolumeDsp(
        (currentVolume * 0.25).clamp(0.0, eqOutputVolumeMax).toDouble(),
      );
    }

    if (eqEnabled != null) _pref.eqEnabled = eqEnabled;
    if (preampDb != null) {
      _pref.eqPreampDb = nextPreampDb;
    }
    if (eqAutoGainEnabled != null) {
      _pref.eqAutoGainEnabled = eqAutoGainEnabled;
    }
    if (eqAutoHeadroomDb != null) {
      _pref.eqAutoHeadroomDb = eqAutoHeadroomDb.clamp(0.0, 24.0).toDouble();
    }
    if (audioDspSettings != null) {
      _pref.audioDspSettings = audioDspSettings.normalized();
    }

    _pref.eqGains = nextGains;
    if (_exclusiveOverride) {
      _player.applyAudioProfile(
        gains: nextGains,
        enabled: false,
        preampDb: 0.0,
        audioEffects: _pref.audioDspSettings.copyWith(
          enabled: false,
          limiterEnabled: false,
        ),
        refresh: false,
      );
    } else {
      _player.setEqEnabled(_pref.eqEnabled);
      _player.setEqPreampDb(_pref.eqPreampDb);
      _player.setAudioEffects(_pref.audioDspSettings);
      _player.applyEqGains(nextGains, smooth: false);
    }
    _applyOutputGain(smooth: true);
  }

  /// 重新应用输出增益（当 volumeDsp 变化时调用）
  void reapplyOutputGain() {
    _applyOutputGain();
  }
}
