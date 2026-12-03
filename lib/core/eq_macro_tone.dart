import 'package:pure_music/core/equalizer_action_state.dart';

/// 简单模式下的三个分组旋钮。它们不是独立的第二套数据，
/// 只是当前曲线按频段分组的加权摘要。
enum EqMacroTone { bass, vocal, treble }

const double eqMacroMinDb = -12.0;
const double eqMacroMaxDb = 12.0;
const double eqMacroStepDb = 0.5;

class EqMacroGroup {
  const EqMacroGroup({
    required this.label,
    required this.bands,
    required this.weights,
  });

  final String label;
  final List<int> bands;
  final List<double> weights;
}

const Map<EqMacroTone, EqMacroGroup> eqMacroGroups = {
  EqMacroTone.bass: EqMacroGroup(
    label: '低音',
    bands: [0, 1, 2, 3],
    weights: [1.0, 1.0, 0.7, 0.35],
  ),
  EqMacroTone.vocal: EqMacroGroup(
    label: '人声',
    bands: [4, 5, 6, 7],
    weights: [0.5, 1.0, 1.0, 0.6],
  ),
  EqMacroTone.treble: EqMacroGroup(
    label: '高音',
    bands: [8, 9],
    weights: [1.0, 0.8],
  ),
};

double eqMacroStep(double value) {
  final stepped = (value / eqMacroStepDb).round() * eqMacroStepDb;
  return stepped.clamp(eqMacroMinDb, eqMacroMaxDb).toDouble();
}

/// 当前曲线在该分组上的加权平均值，按 0.5 dB 取整。
double eqMacroValue(List<double> gains, EqMacroTone tone) {
  final group = eqMacroGroups[tone]!;
  var weighted = 0.0;
  var total = 0.0;
  for (var i = 0; i < group.bands.length; i++) {
    final band = group.bands[i];
    if (band >= gains.length) continue;
    weighted += gains[band] * group.weights[i];
    total += group.weights[i];
  }
  if (total == 0.0) return 0.0;
  return eqMacroStep(weighted / total);
}

/// 把旋钮值写回该组每个频段：频段增益 = 旋钮值 × 权重。
List<double> eqMacroApply(
  List<double> gains,
  EqMacroTone tone,
  double value,
) {
  final result = List<double>.from(gains);
  final group = eqMacroGroups[tone]!;
  final stepped = eqMacroStep(value);
  for (var i = 0; i < group.bands.length; i++) {
    final band = group.bands[i];
    if (band >= result.length) continue;
    result[band] = ((stepped * group.weights[i]).clamp(
              eqGainMinDb,
              eqGainMaxDb,
            ) *
            10)
        .round() /
        10;
  }
  return result;
}
