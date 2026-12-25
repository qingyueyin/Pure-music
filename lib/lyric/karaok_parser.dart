import 'package:pure_music/lyric/lyric.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/lyric/lrc.dart';
import 'package:pure_music/lyric/lyric_format.dart';

// ──────────────────────────────────────────────
// KaraOK 格式（YRC/QRC/KRC）解析器
// 使用正则逐字解析，比原有 split 方式更健壮
// ──────────────────────────────────────────────

/// KaraOK 行正则：[start_ms,duration_ms]content
final _karaOkLineRe = RegExp(r'\[(\d+),(\d+)](.*?)(\r?\n|$)');

/// YRC 单词正则：(start,dur,?)text
final _yrcWordRe = RegExp(r'\((\d+),(\d+),\d+\)[^(]*?((?:.(?!\(\d+,))*.)');

/// QRC 单词正则：text(start,dur)
final _qrcWordRe = RegExp(r'[^(]*?((?:.(?!\(\d+,))*.)\((\d+),(\d+)\)');

/// KRC 单词正则：`<start,dur,?>text`
final _krcWordRe = RegExp(r'<(\d+),(\d+),\d+>[^<]*?((?:.(?!<\d+,))*.)');

/// 翻译时间戳：同时支持 KRC 和标准 LRC 时间戳。
final _translationTimestampRe = RegExp(
  r'\[(?:(\d+),\d+|(\d{1,3}):(\d{2}(?:\.\d{1,3})?))\]',
);

// ──────────────────────────────────────────────
// 内部模型
// ──────────────────────────────────────────────
class _Word {
  final int startMs;
  int durationMs;
  final String text;
  _Word(this.startMs, this.durationMs, this.text);
}

// ──────────────────────────────────────────────
// 单词解析配置
// ──────────────────────────────────────────────
class _WordConfig {
  final RegExp regex;
  final int startIdx, durIdx, textIdx;
  const _WordConfig(this.regex, this.startIdx, this.durIdx, this.textIdx);
}

_WordConfig? _configFor(String ext) => switch (ext) {
  '.yrc' => _WordConfig(_yrcWordRe, 1, 2, 3),
  '.qrc' => _WordConfig(_qrcWordRe, 2, 3, 1),
  '.krc' => _WordConfig(_krcWordRe, 1, 2, 3),
  _ => null,
};

// 合并小单词
// ──────────────────────────────────────────────
bool _shouldMerge(_Word curr, _Word last) =>
    curr.startMs == last.startMs ||
    ((curr.durationMs <= 60 || last.durationMs <= 60) && last.startMs > 0);

_Word _merge(_Word last, _Word curr) => _Word(
  last.startMs,
  last.durationMs + curr.durationMs,
  last.text + curr.text,
);

// ──────────────────────────────────────────────
// 单行单词解析
// ──────────────────────────────────────────────
List<_Word> _parseWords(
  String content,
  _WordConfig cfg,
  int lineStartMs,
  bool wordsAreAbsolute,
) {
  final words = <_Word>[];
  for (final m in cfg.regex.allMatches(content)) {
    final startMs = int.parse(m.group(cfg.startIdx)!);
    final durMs = int.parse(m.group(cfg.durIdx)!);
    final text = m.group(cfg.textIdx)!.replaceAll('\n', '');

    if (text.isEmpty) continue;

    final absStart = wordsAreAbsolute ? startMs : startMs + lineStartMs;
    final curr = _Word(absStart, durMs, text);

    if (words.isNotEmpty && _shouldMerge(curr, words.last)) {
      final last = words.last;
      if (last.startMs + last.durationMs >= curr.startMs) {
        words[words.length - 1] = _merge(last, curr);
        continue;
      }
    }
    words.add(curr);
  }
  return words;
}

// ──────────────────────────────────────────────
// 构建 Pure Music 的 SyncLyricLine
// 对唱：从歌词行提取歌手名（「歌手N：」前缀）
// ──────────────────────────────────────────────

SyncLyricLine _buildLine(
  Duration lineStart,
  Duration lineLength,
  List<_Word> words,
  String? translation,
  String? singer,
) {
  var syncWords = words
      .map(
        (w) => SyncLyricWord(
          Duration(milliseconds: w.startMs),
          Duration(milliseconds: w.durationMs),
          w.text,
        ),
      )
      .toList();

  String? secondary;
  if (singer != null) {
    final text = syncWords.map((w) => w.content).join();
    final m = duetLabelRe.firstMatch(text);
    final consumed = m == null ? 0 : text.length - (m.group(2)?.length ?? 0);
    final stripped = stripWordPrefix(syncWords, consumed);
    if (stripped.isNotEmpty) {
      secondary = '$singer：';
      syncWords = stripped;
    }
  }

  return SyncLyricLine(lineStart, lineLength, syncWords, translation, null, secondary);
}

// ──────────────────────────────────────────────
// 🎯 主入口：解析 KaraOK 格式文本 → Pure Music Lyric
// ──────────────────────────────────────────────

/// 解析 YRC/QRC/KRC 格式歌词文本，返回 Pure Music 的 Lyric 对象。
///
/// [ext] 扩展名（.yrc / .qrc / .krc）
/// [content] 已解密/解码的歌词文本
/// [transContent] 可选的翻译文本（QRC/YRC 配对的 .lrc）
Lyric? parseKaraokToPureLyric(
  String ext,
  String content, [
  String? transContent,
  bool? keepMetadata,
]) {
  final shouldKeepMetadata =
      keepMetadata ?? AppSettings.instance.keepLyricMetadata;
  final cfg = _configFor(ext);
  if (cfg == null) return null;

  final wordsAreAbsolute = ext != '.krc'; // YRC/QRC 绝对时间，KRC 相对时间

  final List<_LineData> lines = [];

  for (final m in _karaOkLineRe.allMatches(content)) {
    final startMs = int.parse(m.group(1)!);
    final durMs = int.parse(m.group(2)!);
    final lineContent = m.group(3)!;

    final words = _parseWords(lineContent, cfg, startMs, wordsAreAbsolute);
    // 过滤元数据行（作詞：xxx、作曲/編曲：xxx 等）
    final lineText = words.map((w) => w.text).join();
    if (lineText.isNotEmpty &&
        !shouldKeepMetadata &&
        LrcLine.isLyricMetadataLine(lineText)) {
      continue;
    }

    lines.add(
      _LineData(
        start: Duration(milliseconds: startMs),
        length: Duration(milliseconds: durMs),
        words: words,
        singer: duetSingerName(lineText),
      ),
    );
  }

  if (lines.isEmpty) return null;

  // 合并翻译
  final transLines = <_LineData>[];
  if (transContent != null && transContent.isNotEmpty) {
    for (final rawLine in transContent.split(RegExp(r'\r?\n'))) {
      final timestamps = _translationTimestampRe
          .allMatches(rawLine)
          .toList(growable: false);
      final textStart = timestamps.isEmpty ? 0 : timestamps.last.end;
      for (var i = 0; i < timestamps.length; i++) {
        final timestamp = timestamps[i];
        final startMs = timestamp.group(1) != null
            ? int.parse(timestamp.group(1)!)
            : (((int.parse(timestamp.group(2)!) * 60) +
                          double.parse(timestamp.group(3)!)) *
                      1000)
                  .round();
        transLines.add(
          _LineData(
            start: Duration(milliseconds: startMs),
            length: Duration.zero,
            words: [],
            rawText: rawLine.substring(textStart).trim(),
          ),
        );
      }
    }
  }

  // 构建最终的 SyncLyricLine 列表（两指针法匹配翻译）
  final resultLines = <SyncLyricLine>[];
  final metadataResultLines = <SyncLyricLine>{};
  final agentBySinger = <String, String>{};
  String? currentAgent;
  const toleranceMs = 300;
  int transIdx = 0;

  for (int i = 0; i < lines.length; i++) {
    final l = lines[i];

    String? translation;

    while (transIdx < transLines.length) {
      final t = transLines[transIdx];
      final diff = l.start.inMilliseconds - t.start.inMilliseconds;

      if (diff.abs() <= toleranceMs) {
        translation = t.rawText?.trim();
        if (translation == '//') translation = null;
        transIdx++;
        break;
      } else if (diff < 0) {
        break;
      } else {
        transIdx++;
      }
    }

    final line = _buildLine(l.start, l.length, l.words, translation, l.singer);
    if (l.singer != null) {
      currentAgent = agentBySinger.putIfAbsent(
        l.singer!,
        () => agentBySinger.length.isEven ? 'v1' : 'v2',
      );
    }
    if (currentAgent != null && line.words.isNotEmpty) {
      line.agent = currentAgent;
    }
    resultLines.add(line);
    if (LrcLine.isLyricMetadataLine(l.words.map((word) => word.text).join())) {
      metadataResultLines.add(line);
    }
  }

  // 添加前奏空白行
  if (resultLines.isNotEmpty &&
      resultLines.first.start > const Duration(seconds: 5)) {
    resultLines.insert(
      0,
      SyncLyricLine(Duration.zero, resultLines.first.start, []),
    );
  }

  // 添加间奏空白行
  for (int i = resultLines.length - 1; i >= 1; i--) {
    final curr = resultLines[i - 1];
    final next = resultLines[i];
    // 元数据行后的空档属于前奏，不应显示成额外的间奏行。
    if (metadataResultLines.contains(curr)) continue;
    final gap = next.start - (curr.start + curr.length);
    if (gap > const Duration(seconds: 5)) {
      resultLines.insert(i, SyncLyricLine(curr.start + curr.length, gap, []));
    }
  }

  // UI 只检查 is SyncLyricLine，统一用 Lyric 包装即可
  return Lyric(resultLines.cast<LyricLine>(), LyricFormat.local);
}

class _LineData {
  final Duration start;
  final Duration length;
  final List<_Word> words;
  final String? rawText;
  final String? singer; // 对唱：歌手名
  _LineData({
    required this.start,
    required this.length,
    required this.words,
    this.rawText,
    this.singer,
  });
}
