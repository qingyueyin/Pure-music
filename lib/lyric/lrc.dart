import 'dart:convert';
import 'dart:math';

import 'package:pure_music/core/utils.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/library/audio_library.dart';
import 'package:pure_music/lyric/lyric.dart';
import 'package:pure_music/lyric/ttml.dart';
import 'package:pure_music/lyric/lyric_format.dart';
import 'package:pure_music/lyric/metadata_detector.dart';
import 'package:pure_music/services/native/media_metadata_service.dart';

/// 智能清理空白行：
/// 1. 移除连续的空白行（只保留第一个）
/// 2. 移除时间间隔小于 800ms 的空白行（太短无意义）
/// 3. 间奏空白行全部保留（5s+ 需要显示 LyricTransitionTile）
void cleanLyricBlankLines(List<LyricLine> lines) {
  if (lines.isEmpty) return;

  final cleaned = <LyricLine>[];

  for (final line in lines) {
    final isBlankLine = _isBlankLine(line);

    if (isBlankLine) {
      if (cleaned.isNotEmpty) {
        final prev = cleaned.last;
        if (_isBlankLine(prev)) continue;
      }
    }

    cleaned.add(line);
  }

  // 使用逐个 add 替代 addAll：addAll 在运行时检查整个 Iterable 的类型，
  // 而 add 只检查单个元素，每个元素原就来自 lines，类型必然匹配
  lines.clear();
  for (final line in cleaned) {
    lines.add(line);
  }
}

bool _isBlankLine(LyricLine line) {
  if (line is LrcLine) return line.isBlank;
  if (line is SyncLyricLine) return line.words.isEmpty;
  return false;
}

class EnhancedLrc extends Lyric {
  EnhancedLrc(super.lines, super.source, [super.rawText]);

  @override
  String toString() {
    return {'type': source, 'lyric': lines}.toString();
  }
}

class EnhancedLrcLine extends SyncLyricLine {
  EnhancedLrcLine(
    super.start,
    super.length,
    super.words, [
    super.translation,
    super.romanLyric,
    super.secondary,
  ]);
}

class _EnhancedLrcRawLine {
  final Duration start;
  final String content;
  _EnhancedLrcRawLine(this.start, this.content);
}

class EnhancedLrcWord extends SyncLyricWord {
  EnhancedLrcWord(super.start, super.length, super.content);
}

class LrcLine extends UnsyncLyricLine {
  bool isBlank;

  LrcLine(
    super.start,
    super.content, {
    required bool requiredIsBlank,
    bool isMetadata = false,
    super.translation,
    super.length,
    String? secondary,
  })  : isBlank = requiredIsBlank {
    this.isMetadata = isMetadata;
    this.secondary = secondary;
  }

  static LrcLine defaultLine = LrcLine(
    Duration.zero,
    '无歌词',
    requiredIsBlank: false,
  );

  @override
  String toString() {
    return {'time': start.toString(), 'content': content}.toString();
  }

  static bool isLyricMetadataLine(String text) {
    return isLyricMetadataText(text);
  }

  static int? _startMs(String tag, int offset) {
    final parts = tag.split(':');
    if (parts.length < 2) return null;
    final minute = int.tryParse(parts[0]);
    final second = double.tryParse(parts[1]);
    if (minute == null || second == null) return null;
    final ms = (minute * 60.0 + second) * 1000;
    if (!ms.isFinite || ms.abs() > _maxDurationMs) return null;
    final start = ms.toInt() - offset;
    return start > _maxDurationMs ? null : max(start, 0);
  }

  /// line: [mm:ss.msmsms]content
  static LrcLine? fromLine(String line, [int? offset]) {
    var left = line.indexOf('[');
    var right = -1;
    int? start;
    while (left >= 0) {
      right = line.indexOf(']', left + 1);
      if (right < 0) return null;
      start = _startMs(line.substring(left + 1, right), offset ?? 0);
      if (start != null) break;
      left = line.indexOf('[', left + 1);
    }
    if (start == null) return null;

    var content = line.substring(right + 1).trim();
    if (content.contains('[')) {
      content = content.replaceAll(RegExp(r'\[\d{2}:\d{2}\.\d{2,}\]'), '');
    }

    final isMetadata = content.isNotEmpty && isLyricMetadataLine(content);

    // 对唱：主文本带歌手前缀（"歌手N："）时拆出来，secondary 只存「歌手：」标签
    String? duetLabel;
    var primaryContent = content;
    final duetMatch = duetLabelRe.firstMatch(primaryContent);
    final duetName = duetMatch?.group(1)?.trim() ?? '';
    if (duetMatch != null && duetName.isNotEmpty) {
      final rest = duetMatch.group(2) ?? '';
      // 歌手独占行（冒号后无正文）保留整行文本
      if (rest.trim().isNotEmpty) {
        duetLabel = '$duetName：';
        primaryContent = rest;
      }
    }

    return LrcLine(
      Duration(milliseconds: start),
      primaryContent,
      requiredIsBlank: primaryContent.isEmpty,
      isMetadata: isMetadata,
      secondary: duetLabel,
    );
  }
}

const _maxDurationMs = 0x7FFFFFFFFFFFFFFF ~/ Duration.microsecondsPerMillisecond;

class Lrc extends Lyric {
  Lrc(super.lines, super.source, [super.rawText]);

  @override
  String toString() {
    return {'type': source, 'lyric': lines}.toString();
  }

  /// 歌词一般是有序的
  /// 按照时间升序排序，保留原文和译文的顺序，需要使用稳定的排序算法
  /// 这里使用插入排序
  void _sort() {
    for (int i = 1; i < lines.length; i++) {
      var temp = lines[i];
      int j;
      for (j = i; j > 0 && lines[j - 1].start > temp.start; j--) {
        lines[j] = lines[j - 1];
      }
      lines[j] = temp;
    }
  }

  /// 智能合并相同时间戳的歌词行
  /// 支持：原文、翻译、注音（罗马音）的自动识别和分组
  ///
  /// 判断优先级：
  /// 1. 有逐词时间戳标签（<mm:ss.xx>）→ 原文
  /// 2. 纯拉丁字母无 CJK → 罗马音
  /// 3. 有 CJK/假名 → 原文或翻译
  /// 4. 都不是罗马音：第一行原文，其余翻译
  Lrc _combineLrcLine(String separator, {required bool keepMetadata}) {
    final grouped = <Duration, List<LyricLine>>{};
    for (final line in lines) {
      grouped.putIfAbsent(line.start, () => []).add(line);
    }

    final combinedLines = <LrcLine>[];

    for (final entry in grouped.entries) {
      final group = entry.value;
      final metadataLines = group
          .whereType<LrcLine>()
          .where((line) => line.isMetadata)
          .toList();
      final validLines = group
          .where((l) => l is LrcLine && !l.isMetadata)
          .toList();
      if (keepMetadata) combinedLines.addAll(metadataLines);
      if (validLines.isEmpty) continue;
      if (validLines.length == 1) {
        combinedLines.add(validLines[0] as LrcLine);
      } else if (validLines.length == 2) {
        final a = validLines[0] as LrcLine;
        final b = validLines[1] as LrcLine;
        combinedLines.add(_combineTwoLines(a, b, separator));
      } else {
        final result = _combineMultipleLines(validLines, separator);
        combinedLines.add(result);
      }
    }

    return Lrc(combinedLines, source);
  }

  /// 判断文本是否包含逐词时间戳标签
  bool _hasWordTimestamps(String text) {
    return RegExp(r'<\d+:\d{2}(?:\.\d+)>').hasMatch(text) ||
        RegExp(
          r'<\d+>[\u4e00-\u9fff\u3040-\u309f\u30a0-\u30ff\u1100-\u11ff\u3130-\u318f\uac00-\ud7af]',
        ).hasMatch(text);
  }

  /// 合并两行歌词（原文 + 翻译 或 罗马音 + 原文）
  LrcLine _combineTwoLines(LrcLine a, LrcLine b, String separator) {
    final aHasTags = _hasWordTimestamps(a.content);
    final bHasTags = _hasWordTimestamps(b.content);

    if (aHasTags && !bHasTags) {
      // a 有逐词标签 → a 是原文，b 是翻译
      a.translation = _extractTranslation(b.content, separator);
      return a;
    } else if (!aHasTags && bHasTags) {
      // b 有逐词标签 → b 是原文，a 是翻译
      b.translation = _extractTranslation(a.content, separator);
      return b;
    } else if (aHasTags && bHasTags) {
      // 两行都有逐词标签 → 数据源按 原文、翻译 顺序排列
      a.translation = _extractTranslation(b.content, separator);
      return a;
    }

    // 韩文对纯拉丁：韩文固定原文（罗马音启发式对韩语拼音不稳）。
    // 韩文对中/日：按行序，避免把中文原文抢走。
    final aHasHangul = _hasHangul(a.content);
    final bHasHangul = _hasHangul(b.content);
    if (aHasHangul != bHasHangul) {
      final original = aHasHangul ? a : b;
      final other = aHasHangul ? b : a;
      final otherText = _stripTags(other.content);
      if (!_hasAsianChars(otherText)) {
        original.romanLyric = otherText;
        return original;
      }
    }

    // 都没有逐词标签，第一行永远是原文
    // 第二行：纯拉丁→罗马音，CJK→翻译
    final aIsRoman = _isRomanization(a.content);
    final bIsRoman = _isRomanization(b.content);

    if (!aIsRoman && bIsRoman) {
      // a 是 CJK 原文，b 是拉丁罗马音
      a.romanLyric = _stripTags(b.content);
      return a;
    } else if (aIsRoman && !bIsRoman) {
      // a 是拉丁原文（如英文歌），b 是 CJK 翻译
      a.translation = _stripTags(b.content);
      return a;
    } else if (aIsRoman && bIsRoman) {
      // 两行都是拉丁（英文+翻译）：第一行原文，第二行翻译
      a.translation = _extractTranslation(b.content, separator);
      return a;
    } else {
      // 两行都是 CJK：第一行原文，第二行翻译
      a.translation = _stripTags(b.content);
      return a;
    }
  }

  /// 合并三行或更多歌词
  LrcLine _combineMultipleLines(List<LyricLine> group, String separator) {
    // 分离：有逐词标签的行、罗马音行、普通行
    final linesWithTags = <LrcLine>[];
    final romans = <LrcLine>[];
    final plainLines = <LrcLine>[];

    for (final line in group) {
      final l = line as LrcLine;
      if (_hasWordTimestamps(l.content)) {
        linesWithTags.add(l);
      } else if (_isRomanization(l.content)) {
        romans.add(l);
      } else {
        plainLines.add(l);
      }
    }

    // 确定原文（primary）：
    // 3+ 行: [0]=原文, [1]纯拉丁→罗马音否则翻译, [2+]=翻译
    // 2 行: [0]=原文(有CJK) or [1]=原文(有CJK), 另一行为翻译/罗马音
    // 1 行: 就是原文
    LrcLine? primary;
    if (linesWithTags.isNotEmpty) {
      primary = linesWithTags.first;
    } else if (group.length >= 3) {
      final first = group[0] as LrcLine;
      if (_hasAsianChars(first.content)) {
        primary = first;
      } else {
        LrcLine? hangulPrimary;
        for (final line in group) {
          final l = line as LrcLine;
          if (_hasHangul(l.content)) {
            hangulPrimary = l;
            break;
          }
        }
        primary = hangulPrimary ?? first;
      }
    } else if (group.length == 2) {
      // 2 行: 有 CJK 的优先做原文
      final a = group[0] as LrcLine;
      final b = group[1] as LrcLine;
      if (_hasAsianChars(a.content) && !_hasAsianChars(b.content)) {
        primary = a;
      } else if (!_hasAsianChars(a.content) && _hasAsianChars(b.content)) {
        primary = b;
      } else {
        primary = a;
      }
    } else {
      primary = group[0] as LrcLine;
    }

    // 合并非原文行
    final allNonPrimary = group.where((l) => l != primary).cast<LrcLine>();
    final romanParts = <String>[];
    final transParts = <String>[];
    final primaryHasAsianChars = _hasAsianChars(primary.content);

    for (final line in allNonPrimary) {
      final text = _stripTags(line.content).trim();
      if (text.isEmpty) continue;
      // 亚洲语言原文的纯拉丁副行按罗马音处理，与其他 LRC 格式保持一致。
      if ((primaryHasAsianChars && !_hasAsianChars(text)) ||
          _isRomanizationStatic(text)) {
        romanParts.add(text);
      } else {
        transParts.add(text);
      }
    }

    // 设置罗马音
    if (romanParts.isNotEmpty) {
      primary.romanLyric = romanParts.join(' ');
    }

    // 设置翻译
    if (transParts.isNotEmpty) {
      primary.translation = transParts.join(separator);
    }

    return primary;
  }

  static bool _hasHangul(String text) {
    return RegExp(r'[\u1100-\u11ff\u3130-\u318f\uac00-\ud7af]').hasMatch(text);
  }

  /// 判断文本是否为罗马音（注音）
  ///
  /// 判断逻辑：
  /// 1. 纯拉丁字母（无 CJK、无假名）→ 罗马音
  /// 2. 假名 + 少量拉丁字母 → 日文原文（非罗马音）
  /// 3. 假名为主 → 日文原文（非罗马音）
  /// 4. 混合文本：假名占比 > 拉丁字母 → 原文
  bool _isRomanization(String text) {
    return _isRomanizationStatic(text);
  }

  /// 检测文本是否含东方文字（CJK 汉字 / 日文假名 / 韩文 Hangul）
  /// 用于统一判断「这行是不是亚洲语言原文/翻译」
  static bool _hasAsianChars(String text) => RegExp(
    r'[\u4e00-\u9fff\u3040-\u309f\u30a0-\u30ff\u1100-\u11ff\u3130-\u318f\uac00-\ud7af]',
  ).hasMatch(text);

  static bool _hasKana(String text) =>
      RegExp(r'[\u3040-\u309f\u30a0-\u30ff]').hasMatch(text);

  static bool _hasCyrillic(String text) =>
      RegExp(r'[\u0400-\u04ff]').hasMatch(text);

  static bool _looksLikeAnnotation(String text) {
    final stripped = text.replaceAll(RegExp(r'<[^>]*>'), '').trim();
    if (stripped.isEmpty) return false;
    if (RegExp(r'[a-zA-Z]+[1-6]').hasMatch(stripped)) return true;
    final words = stripped
        .split(RegExp(r'\s+'))
        .where((word) => word.isNotEmpty)
        .toList();
    return words.length >= 2 && _isRomanizationStatic(stripped);
  }

  static bool _isAnnotationTrack(String primaryText, String text) {
    if (RegExp(r'[a-zA-Z]+[1-6]').hasMatch(text)) return true;
    if (_hasHangul(primaryText) && !_hasAsianChars(text)) return true;
    if (_hasKana(primaryText) && _looksLikeShortRomanization(text)) {
      return true;
    }
    if (!_hasAsianChars(primaryText) && !_hasCyrillic(primaryText)) {
      return false;
    }
    return _isRomanizationStatic(text);
  }

  static bool _looksLikeShortRomanization(String text) {
    final stripped = text.replaceAll(RegExp(r'<[^>]*>'), '').trim();
    if (stripped.isEmpty || _hasAsianChars(stripped)) return false;

    final words = stripped.split(RegExp(r'\s+'));
    if (words.length < 4) return false;

    return words.every((word) {
      final clean = word.replaceAll(RegExp(r'[^a-zA-Z]'), '');
      return clean == word && clean.isNotEmpty && clean.length <= 3;
    });
  }

  /// 在同一时间戳的歌词行组中，智能选择最佳的主歌词行（原文）。
  ///
  /// 优先级（从高到低）：
  ///   100 = 东方文字 + 逐字时间戳   → 最有可能是原文（日语/中文/韩语）
  ///    80 = 拉丁 + 逐字 + 非罗马音   → 英文原文
  ///    50 = 东方文字，无逐字         → 翻译
  ///    20 = 拉丁 + 逐字 + 罗马音     → 注音
  ///    10 = 拉丁，无逐字             → 低置信度
  ///
  /// 这既解决了「罗马音/日语/中文翻译」三行格式，
  /// 也解决了「英文原文 + 中文翻译」的英文歌场景。
  static int _bestPrimaryIndex(List<SyncLyricLine> group) {
    if (group.length <= 1) return 0;

    int bestIdx = 0;
    int bestPriority = -1;

    for (int i = 0; i < group.length; i++) {
      final text = group[i].words.map((w) => w.content).join();
      final hasAsian = _hasAsianChars(text);
      final hasWordTs = group[i].words.length > 1;

      int priority;
      if (hasAsian && hasWordTs) {
        priority = 100;
      } else if (hasAsian) {
        priority = 50;
      } else if (hasWordTs && !_isRomanizationStatic(text)) {
        priority = 80;
      } else if (hasWordTs) {
        priority = 20;
      } else {
        priority = 10;
      }

      if (priority > bestPriority) {
        bestPriority = priority;
        bestIdx = i;
      }
    }

    return bestIdx;
  }

  /// 静态版本的罗马音判断（用于静态方法）
  ///
  /// 判断逻辑：
  /// 1. 纯拉丁字母（无 CJK、无假名）→ 可能是罗马音
  /// 2. 有假名或汉字 → 不是罗马音
  /// 3. 有英文语法词（介词、冠词等）→ 不是罗马音（是英文歌词）
  /// 4. 有英文标点、缩写 → 不是罗马音
  static bool _isRomanizationStatic(String text) {
    final stripped = text.replaceAll(RegExp(r'<[^>]*>'), '').trim();
    if (stripped.isEmpty) return false;

    final cjkCount = RegExp(r'[\u4e00-\u9fff]').allMatches(stripped).length;
    final hiraganaCount = RegExp(
      r'[\u3040-\u309f]',
    ).allMatches(stripped).length;
    final katakanaCount = RegExp(
      r'[\u30a0-\u30ff]',
    ).allMatches(stripped).length;
    final hangulCount = RegExp(
      r'[\u1100-\u11ff\u3130-\u318f\uac00-\ud7af]',
    ).allMatches(stripped).length;
    final kanaCount = hiraganaCount + katakanaCount;
    final alphaCount = RegExp(r'[a-zA-Z]').allMatches(stripped).length;

    if (alphaCount == 0) return false;

    // 带调号的拼音、粤拼按注音处理。
    if (RegExp(r'[a-zA-Z]+[1-6]').hasMatch(stripped)) return true;

    // 有假名、汉字或韩文 → 不是罗马音
    if (cjkCount > 0 || kanaCount > 0 || hangulCount > 0) return false;

    // 纯英文文本的排除规则

    // 有 & 符号 → 不是罗马音（标题特征）
    if (stripped.contains('&')) return false;

    // 有空格+横线组合 → 不是罗马音（标题连接符）
    if (stripped.contains(' - ') || stripped.contains(' — ')) return false;

    // 有英文标点 → 不是罗马音
    if (RegExp(r'[.,;!?]').hasMatch(stripped)) return false;

    // 有撇号 → 不是罗马音（英文缩写）
    if (stripped.contains("'")) return false;

    // 计算元音比例
    // 罗马音（日/韩/中拼音）元音比例通常 ≥ 0.5（CV 音节结构）
    // 英文歌词元音比例通常 < 0.5（辅音更多）
    // 例: "kimi no namae wa" → 7元音/13字母 = 0.54 → 罗马音 ✓
    // 例: "hello world" → 3元音/11字母 = 0.27 → 英文 ✓
    // 例: "no one knows" → 4元音/11字母 = 0.36 → 英文 ✓
    final vowelCount = RegExp(
      r'[aeiou]',
    ).allMatches(stripped.toLowerCase()).length;
    final consCount = RegExp(
      r'[bcdfghjklmnpqrstvwxyz]',
    ).allMatches(stripped.toLowerCase()).length;
    final totalLetters = vowelCount + consCount;
    if (totalLetters > 0) {
      final vowelRatio = vowelCount / totalLetters;
      if (vowelRatio < 0.5) return false;
    }

    // 分析单词
    final words = stripped
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .toList();
    if (words.isEmpty) return false;

    // 强英文指示词（罗马音不会用的词）
    // 关键：只保留最明确的介词、冠词、代词、缩写，不要太多
    final strongEnglishIndicators = {
      // 冠词
      'the', 'a', 'an',
      // 代词（罗马音不会单独出现这些词）
      'i', 'you', 'he', 'she', 'it', 'we', 'they',
      'me', 'him', 'her', 'us', 'them',
      'my', 'your', 'his', 'its', 'our', 'their',
      'mine', 'yours', 'hers', 'ours', 'theirs',
      'myself', 'yourself', 'himself', 'herself', 'itself',
      'ourselves', 'yourselves', 'themselves',
      'this', 'that', 'these', 'those',
      // 系动词
      'am', 'is', 'are', 'was', 'were', 'be', 'been', 'being',
      // 助动词
      'have', 'has', 'had', 'do', 'does', 'did', 'done',
      'can', 'could', 'will', 'would', 'shall', 'should',
      'may', 'might', 'must', 'need',
      // 介词（罗马音绝对不用）
      // 注意：不包含 'no' — 它是日语罗马音常用助词（の），用于元音比例判别即可
      'of', 'in', 'on', 'at', 'to', 'for', 'with', 'by', 'from', 'into',
      'about', 'above', 'across', 'after', 'against', 'along', 'among',
      'around', 'before', 'behind', 'below', 'beneath', 'beside', 'between',
      'beyond', 'down', 'during', 'except', 'inside', 'near', 'off',
      'out', 'outside', 'over', 'through', 'throughout', 'toward', 'under',
      'underneath', 'until', 'up', 'upon', 'within', 'without',
      // 连词
      'and', 'or', 'but', 'so', 'because', 'while', 'when', 'if',
      'though', 'although', 'since', 'unless',
      // 缩写
      "don't", "doesn't", "didn't", "won't", "can't", "couldn't",
      "shouldn't", "mustn't", "isn't", "aren't", "wasn't", "weren't",
      "i'm", "you're", "he's", "she's", "it's", "we're", "they're",
      "i've", "you've", "we've", "they've",
      "i'll", "you'll", "he'll", "she'll", "we'll", "they'll",
      "let's", "that's", "there's", "here's", "who's", "what's",
      "how's", "where's", "why's",
      "i'd", "you'd", "he'd", "she'd", "we'd", "they'd",
      // 口语化
      'gonna', 'gotta', 'wanna', "ain't", 'gimme', 'lemme',
      'kinda', 'sorta', 'outta', 'lotsa',
      // 常见英语疑问词
      'who', 'what', 'where', 'why', 'how',
      'which', 'whose', 'whom',
      // 常见英语副词
      'not', 'just', 'now', 'then', 'here', 'there',
      'always', 'never', 'sometimes', 'often', 'usually',
      'really', 'quite', 'already', 'still', 'yet',
      'even', 'only', 'also', 'again', 'ever',
    };

    final lowerWords = words.map((w) => w.toLowerCase()).toList();
    int indicatorCount = 0;
    for (final w in lowerWords) {
      final clean = w.replaceAll(RegExp(r"[^a-z']"), '');
      // 单字母（如罗马音里孤立的 i/a）不算强英文指示词，避免与假名音节撞车
      if (clean.length <= 1) continue;
      if (strongEnglishIndicators.contains(clean)) indicatorCount++;
    }

    // 有强英文指示词 → 不是罗马音
    if (indicatorCount >= 1) return false;

    // 多单词时按平均词长判断：
    // 罗马音单词几乎全是 1-3 字母的短音节（CV 结构），
    // 英文歌词平均词长通常 > 3 字母。
    // 例: "ko do u su ru ka ge ni" (8词, 平均 2 字母) → 罗马音 ✓
    // 例: "can you feel my heart" (5词) → 会被 strongEnglishIndicators 拦截
    if (words.length >= 5) {
      final totalLetters = words.fold<int>(
        0,
        (sum, w) => sum + w.replaceAll(RegExp(r'[^a-zA-Z]'), '').length,
      );
      final avgLen = totalLetters / words.length;
      if (avgLen > 3.0) return false;
    }

    // 每个词都 ≥4 字母 → 英文单词，不是逐音节罗马音。
    // 例: "each time"、"come back"；对比 "kimi no"、"sa rang" 含 1-3 字母音节。
    if (words.length >= 2 &&
        words.every(
          (w) => w.replaceAll(RegExp(r'[^a-zA-Z]'), '').length >= 4,
        )) {
      return false;
    }

    // 检测 3+ 连续辅音 → 不可能是罗马音
    // 罗马音几乎没有连续 3 个辅音的情况
    // 英文: "world"(rld), "night"(ght), "strong"(str)
    if (RegExp(
      r'[bcdfghjklmnpqrstvwxyz]{3,}',
    ).hasMatch(stripped.toLowerCase())) {
      return false;
    }

    // 检测英文常见后缀 → 不可能是罗马音
    if (RegExp(
      r'\b[a-z]+(ing|ed|ly|tion|sion|ment|ness|ful|ous|able|ible|ture|ize|ise)\b',
      caseSensitive: false,
    ).hasMatch(stripped)) {
      return false;
    }

    // 检测全大写单词（标题/歌名特征）
    final upperWords = words.where((w) {
      final alpha = w.replaceAll(RegExp(r'[^a-zA-Z]'), '');
      return alpha.length > 1 && alpha == alpha.toUpperCase();
    }).toList();

    if (upperWords.length >= 2) return false;

    // 单词长度分析
    int shortWordCount = 0;
    int longWordCount = 0;

    for (final w in words) {
      final cleanWord = w.replaceAll(RegExp(r'[^a-zA-Z]'), '');
      if (cleanWord.length <= 5) shortWordCount++;
      if (cleanWord.length > 7) longWordCount++;
    }

    // 有长单词 → 不是罗马音（英文歌词）
    // 罗马音中的单词几乎都是短音节（通常 ≤5 个字母）
    if (longWordCount >= 1) return false;

    // 短词占多数 → 可能是罗马音
    return shortWordCount >= longWordCount;
  }

  /// 从内容中提取翻译部分（如果包含 separator）
  String? _extractTranslation(String content, String separator) {
    final parts = content.split(separator);
    if (parts.length > 1) {
      return parts.sublist(1).join(separator).trim();
    }
    return null;
  }

  /// 移除时间标签
  String _stripTags(String text) {
    return text.replaceAll(RegExp(r'<[^>]*>'), '').trim();
  }

  /// 如果separator为null，不合并歌词；否则，合并相同时间戳的歌词
  static Lrc? fromLrcText(
    String lrc,
    LyricFormat source, {
    String? separator,
    bool? keepMetadata,
  }) {
    final shouldKeepMetadata =
        keepMetadata ?? AppSettings.instance.keepLyricMetadata;
    var lrcLines = lrc.split('\n');

    int? offsetInMilliseconds;
    final offsetPattern = RegExp(r'\[\s*offset\s*:\s*([+-]?\d+)\s*\]');
    for (var line in lrcLines) {
      final matched = offsetPattern.firstMatch(line);
      if (matched == null) continue;
      offsetInMilliseconds = int.tryParse(matched.group(1) ?? '');
      break;
    }

    final metadataTagPattern = RegExp(r'^\[[a-zA-Z]+:');

    var lines = <LrcLine>[];
    for (int i = 0; i < lrcLines.length; i++) {
      var line = lrcLines[i].trim();
      if (line.isEmpty || line == '//') continue;

      // 过滤 LRC 标准 metadata 标签：[ti:xxx]、[ar:xxx]、[al:xxx]、[by:xxx]、[au:xxx]、[length:xxx] 等
      if (metadataTagPattern.hasMatch(line)) continue;

      // 过滤 XML/HTML 标签行
      if (line.startsWith('<') && line.contains('>')) continue;

      var lyricLine = LrcLine.fromLine(line, offsetInMilliseconds);
      if (lyricLine == null) {
        continue;
      }

      if (lyricLine.isMetadata && !shouldKeepMetadata) {
        continue;
      }

      lines.add(lyricLine);
    }

    if (lines.isEmpty) {
      return null;
    }

    for (var i = 0; i < lines.length; i++) {
      final currentLine = lines[i];
      final nextLine = i < lines.length - 1 ? lines[i + 1] : null;

      if (nextLine != null) {
        final timeGap = nextLine.start - currentLine.start;
        currentLine.length = timeGap;
      } else {
        currentLine.length = const Duration(milliseconds: 3500);
        for (int j = 0; j < i; j++) {
          if (lines[j].content == currentLine.content) {
            currentLine.length = lines[j].length;
            break;
          }
        }
      }
    }

    // 对唱：按歌手标签分左右声部（v1 左 / v2 右），无标签行继承上一个声部
    assignDuetAgents(lines, duetSingerOf);

    // 插入间奏空白行（开头前奏 + 中间间奏）
    final linesWithInterludes = <LrcLine>[];
    const gapThreshold = Duration(milliseconds: 5000);

    // 1. 开头前奏：从 0 到第一句真实歌词。
    // 元数据行已被过滤，它们所占的时间应该合并进前奏间奏里显示，
    // 而不是从元数据结束位置才开始插空白（否则空白太短会被 UI 忽略）。
    if (lines.isNotEmpty) {
      final firstRealStart = lines.first.start;
      const introStart = Duration.zero;

      // 如果第一句歌词不在 0 时刻，插入前奏空白行
      if (firstRealStart > introStart) {
        linesWithInterludes.add(
          LrcLine(introStart, '', requiredIsBlank: true)
            ..length = firstRealStart - introStart,
        );
      }
    }

    // 2. 中间间奏：遍历所有行，检测间隙并插入空白行
    for (int i = 0; i < lines.length; i++) {
      final line = lines[i];
      linesWithInterludes.add(line);

      if (i >= lines.length - 1) continue;
      final nextStart = lines[i + 1].start;
      final gapStart = line.start + line.length;
      final gapLen = nextStart - gapStart;

      // 间隙 ≥5s 时插入空白行
      if (gapLen >= gapThreshold) {
        linesWithInterludes.add(
          LrcLine(gapStart, '', requiredIsBlank: true)..length = gapLen,
        );
      }
    }

    lines = linesWithInterludes;

    final result = Lrc(lines, source);
    result._sort();

    if (separator == null) {
      result._removeBlankLines();
      return result;
    }

    final combined = result._combineLrcLine(
      separator,
      keepMetadata: shouldKeepMetadata,
    );
    combined._removeBlankLines();
    return combined;
  }

  static Lyric? fromLrcTextAuto(
    String lrc,
    LyricFormat source, {
    String? separator,
    bool? keepMetadata,
  }) {
    final shouldKeepMetadata =
        keepMetadata ?? AppSettings.instance.keepLyricMetadata;
    // 内嵌标签 [awlrc:] 自带翻译、罗马音和逐字时间，优先使用。
    if (_hasLxEmbeddedLyric(lrc)) {
      final lx = _parseLxEmbedded(
        lrc,
        source,
        separator: separator,
        keepMetadata: shouldKeepMetadata,
      );
      if (lx != null && lx.lines.isNotEmpty) {
        _reportParsed(lx, 'lx');
        return lx;
      }
    }
    if (_isTtml(lrc)) {
      log.lyric.debug('lyric.line', '[lrc] fromLrcTextAuto: TTML detected');
      final parsed = Ttml.fromTtmlText(lrc, separator: separator);
      _reportParsed(parsed, 'ttml');
      return parsed;
    }

    // 智能检测 LRC 子格式（逐字 / 增强 / 普通）
    final lrcFormat = detectLrcFormat(lrc);
    log.lyric.debug(
      'lyric.line',
      '[lrc] fromLrcTextAuto: format=${lrcFormat.name} sep=${separator ?? 'null'}',
    );
    if (lrcFormat == LrcFormatType.wordByWord) {
      final rawLines = parseWordByWordLrc(lrc);
      if (rawLines.isNotEmpty) {
        // Group SyncLyricLine by start time and combine same-timestamp lines
        // (original + translation + roman at same timestamp = separate lines from parser)
        final grouped = <Duration, List<SyncLyricLine>>{};
        for (final line in rawLines) {
          grouped.putIfAbsent(line.start, () => []).add(line);
        }

        // 抽样学习「位置→角色」映射（原文/翻译/注音）
        // 同一首歌里分组结构稳定：从能确定角色的组（原文带逐字时间戳）取样，
        // 学出每个位置上是什么角色，再套用到无法确定角色的歧义组。
        const kOriginal = 0;
        const kTranslation = 1;
        const kRomanization = 2;
        final sampleRoles = <int, List<Map<int, int>>>{};
        for (final group in grouped.values) {
          if (group.length == 1) continue;
          final primaryIdx = _bestPrimaryIndex(group);
          // 只有原文是多词（带逐字时间戳）的组才算可靠样本
          if (group[primaryIdx].words.length <= 1) continue;
          final posRole = <int, int>{};
          for (int i = 0; i < group.length; i++) {
            if (i == primaryIdx) {
              posRole[i] = kOriginal;
              continue;
            }
            final text = group[i].words.map((w) => w.content).join().trim();
            posRole[i] = (!_hasAsianChars(text) || _isRomanizationStatic(text))
                ? kRomanization
                : kTranslation;
          }
          sampleRoles.putIfAbsent(group.length, () => []).add(posRole);
        }
        // 聚合多数，得到每个行数下的「位置→角色」映射
        final roleMap = <int, Map<int, int>>{};
        sampleRoles.forEach((size, list) {
          final posCounts = <int, Map<int, int>>{};
          for (final pr in list) {
            pr.forEach((pos, role) {
              posCounts
                  .putIfAbsent(pos, () => {})
                  .update(role, (v) => v + 1, ifAbsent: () => 1);
            });
          }
          final map = <int, int>{};
          posCounts.forEach((pos, counts) {
            int bestRole = kOriginal;
            int best = 0;
            counts.forEach((role, c) {
              if (c > best) {
                best = c;
                bestRole = role;
              }
            });
            map[pos] = bestRole;
          });
          roleMap[size] = map;
        });

        final combined = <SyncLyricLine>[];
        for (final entry in grouped.entries) {
          final group = entry.value;
          if (group.length == 1) {
            combined.add(group[0]);
            continue;
          }
          final primaryIdx = _bestPrimaryIndex(group);
          // 歧义组：整组都没有带逐字时间戳的原文（如单词原文 "Monday"），
          // 且已学到该行数的位置角色映射时，用抽样结果代替逐组判断。
          final hasConfidentOriginal = group.any((l) => l.words.length > 1);
          final useLearned =
              !hasConfidentOriginal && roleMap.containsKey(group.length);
          int primary = primaryIdx;
          if (useLearned) {
            final learned = roleMap[group.length]!;
            final found = learned.entries
                .firstWhere(
                  (e) => e.value == kOriginal,
                  orElse: () => const MapEntry(-1, -1),
                )
                .key;
            if (found != -1) primary = found;
          }
          final pri = group[primary];
          final romanParts = <String>[];
          final transParts = <String>[];
          for (int i = 0; i < group.length; i++) {
            if (i == primary) continue;
            final text = group[i].words.map((w) => w.content).join().trim();
            if (text.isEmpty) continue;
            // 使用抽样角色时按学到的位置判断翻译/注音；
            // 否则按内容判断：不含东方文字 → 罗马音/拼音，
            // 不用走 _isRomanizationStatic 的英文词检测（防止 "I love you"
            // 等英文借词被误判成翻译）。
            final isRoman = useLearned
                ? roleMap[group.length]![i] == kRomanization
                : (!_hasAsianChars(text) || _isRomanizationStatic(text));
            if (isRoman) {
              romanParts.add(text);
            } else {
              transParts.add(text);
            }
          }
          if (romanParts.isNotEmpty) {
            pri.romanLyric = romanParts.join(' ');
          }
          if (transParts.isNotEmpty) {
            pri.translation = transParts.join(separator ?? '\u2503');
          }
          combined.add(pri);
        }
        // 为逐字行补开头前奏和中间间奏空白行
        final withInterludes = _insertInterludesForWordByWord(combined);
        final result = Lyric(withInterludes, source);
        log.lyric.debug(
          'lyric.line',
          '[lrc] fromLrcTextAuto: wordByWord combined -> ${combined.length} lines, after interludes -> ${withInterludes.length} lines',
        );
        for (
          int i = 0;
          i < (withInterludes.length > 3 ? 3 : withInterludes.length);
          i++
        ) {
          log.lyric.debug(
            'lyric.line',
            '[lrc]   line[$i] start=${withInterludes[i].start.inMilliseconds}ms trans=${withInterludes[i].translation ?? 'null'} roman=${withInterludes[i].romanLyric ?? 'null'}',
          );
        }
        _reportParsed(result, 'wordByWord');
        return result;
      }
    }

    final hasWordTags = RegExp(r'<(\d+:\d+\.\d+|\d+)>').hasMatch(lrc);
    log.lyric.debug(
      'lyric.line',
      '[lrc] fromLrcTextAuto: hasWordTags=$hasWordTags',
    );
    if (!hasWordTags) {
      if (_isWordTimedParenFormat(lrc)) {
        log.lyric.debug(
          'lyric.line',
          '[lrc] fromLrcTextAuto: word-timed paren format',
        );
        final parsed = _parseWordTimedParenLrc(
          lrc,
          source,
          separator: separator,
          keepMetadata: shouldKeepMetadata,
        );
        _reportParsed(parsed, 'lyricify');
        return parsed;
      }
      log.lyric.debug(
        'lyric.line',
        '[lrc] fromLrcTextAuto: standard LRC -> fromLrcText',
      );
      final result = fromLrcText(
        lrc,
        source,
        separator: separator,
        keepMetadata: shouldKeepMetadata,
      );
      if (result != null) {
        log.lyric.debug(
          'lyric.line',
          '[lrc] fromLrcText result: ${result.lines.length} lines',
        );
        for (
          int i = 0;
          i < (result.lines.length > 3 ? 3 : result.lines.length);
          i++
        ) {
          final l = result.lines[i];
          log.lyric.debug(
            'lyric.line',
            '[lrc]   line[$i] start=${l.start.inMilliseconds}ms content="${l is LrcLine ? l.content : (l is SyncLyricLine ? l.words.map((w) => w.content).join() : (l is UnsyncLyricLine ? l.content : ''))}" trans=${l.translation ?? 'null'} roman=${l.romanLyric ?? 'null'}',
          );
        }
      }
      _reportParsed(result, 'lrc');
      return result;
    }
    log.lyric.debug(
      'lyric.line',
      '[lrc] fromLrcTextAuto: enhanced LRC -> _parseEnhancedLrcText',
    );
    final result = _parseEnhancedLrcText(
      lrc,
      source,
      separator: separator,
      keepMetadata: shouldKeepMetadata,
    );
    if (result != null) {
      log.lyric.debug(
        'lyric.line',
        '[lrc] enhanced result: ${result.lines.length} lines',
      );
      for (
        int i = 0;
        i < (result.lines.length > 3 ? 3 : result.lines.length);
        i++
      ) {
        final l = result.lines[i];
        log.lyric.debug(
          'lyric.line',
          '[lrc]   line[$i] start=${l.start.inMilliseconds}ms words=${l is SyncLyricLine ? l.words.length : 'N/A'} trans=${l.translation ?? 'null'} roman=${l.romanLyric ?? 'null'}',
        );
      }
    }
    _reportParsed(result, 'enhanced');
    return result;
  }

  // ── 内嵌 awlrc 歌词标签 ──
  // 标签格式：[awlrc:lrc:<base64>,tlrc:<base64>,rlrc:<base64>,awlrc:<base64>]
  // lrc 普通歌词、tlrc 翻译、rlrc 罗马音、awlrc 逐字歌词，内容均为 base64 编码。
  // awlrc 逐字格式：[mm:ss.mmm]<行内偏移,时长>文字（偏移相对该行起始时间）。
  static final _lxTagRe = RegExp(r'\[awlrc:([^\]\r\n]*)\]');
  static final _lxSubLineRe = RegExp(r'^\[(\d{1,3}):(\d{2})\.(\d{1,3})\](.*)$');
  static final _lxWordRe = RegExp(r'<(\d+),(\d+)>([^<]*)');
  static final _lxTimeTagRe = RegExp(r'\[\d{1,3}:\d{2}\.\d{1,3}\]');
  static final _lxOffsetRe = RegExp(r'\[\s*offset\s*:\s*([+-]?\d+)\s*\]');

  static bool _hasLxEmbeddedLyric(String text) => _lxTagRe.hasMatch(text);

  static int _lxTimeToMs(String minute, String second, String fraction) {
    final mm = int.tryParse(minute) ?? 0;
    final ss = int.tryParse(second) ?? 0;
    final frac = fraction.padRight(3, '0').substring(0, 3);
    return mm * 60000 + ss * 1000 + (int.tryParse(frac) ?? 0);
  }

  static Map<String, String> _decodeLxParts(String value) {
    final parts = <String, String>{};
    for (final segment in value.split(',')) {
      final index = segment.indexOf(':');
      if (index <= 0) continue;
      final key = segment.substring(0, index).trim().toLowerCase();
      final encoded = segment.substring(index + 1).trim();
      if (encoded.isEmpty) continue;
      try {
        parts[key] = utf8.decode(
          base64.decode(base64.normalize(encoded)),
          allowMalformed: true,
        );
      } catch (_) {}
    }
    return parts;
  }

  static Lyric? _parseLxEmbedded(
    String text,
    LyricFormat source, {
    String? separator,
    required bool keepMetadata,
  }) {
    final tagMatch = _lxTagRe.firstMatch(text);
    if (tagMatch == null) return null;
    final rebuilt = _lxRebuildText(_decodeLxParts(tagMatch.group(1)!));
    if (rebuilt == null) return null;
    // 递归交给现有解析管线处理分组、翻译/罗马音合并与间奏插入。
    return fromLrcTextAuto(
      rebuilt,
      source,
      separator: separator,
      keepMetadata: keepMetadata,
    );
  }

  /// awlrc 逐字行的 `<行内偏移,时长>` 换算为绝对时间 `<mm:ss.mmm>`；
  /// tlrc/rlrc 与主歌词共用同一时间戳（LX 约定不一致即无效），由现有解析按时间戳分组合并。
  static String? _lxRebuildText(Map<String, String> parts) {
    final wordText = parts['awlrc'];
    final mainText = parts['lrc'];
    final hasWordText = wordText != null && wordText.trim().isNotEmpty;
    final main = hasWordText ? wordText : mainText;
    if (main == null || main.trim().isEmpty) return null;

    final buffer = StringBuffer();
    // 负载自带的 [offset:] 对整份歌词全局生效，交给现有解析处理。
    for (final payload in parts.values) {
      final offsetMatch = _lxOffsetRe.firstMatch(payload);
      if (offsetMatch == null) continue;
      buffer.writeln(offsetMatch.group(0)!);
      break;
    }

    var emitted = 0;
    for (final raw in main.split(RegExp(r'\r?\n'))) {
      final match = _lxSubLineRe.firstMatch(raw.trim());
      if (match == null) continue;
      final startMs = _lxTimeToMs(
        match.group(1)!,
        match.group(2)!,
        match.group(3)!,
      );
      final body = match.group(4)!.replaceAll(_lxTimeTagRe, '').trim();
      if (body.isEmpty) continue;
      if (hasWordText && _lxWordRe.hasMatch(body)) {
        var lastEndMs = startMs;
        final converted = body.replaceAllMapped(_lxWordRe, (m) {
          final relativeMs = int.tryParse(m.group(1)!) ?? 0;
          final durationMs = int.tryParse(m.group(2)!) ?? 0;
          final absStart = max(startMs + relativeMs, 0);
          lastEndMs = max(absStart + durationMs, lastEndMs);
          return '<${_lxFormatTime(absStart)}>${m.group(3) ?? ''}';
        });
        // 空时间标签作为行结束点，让现有增强 LRC 解析保留最后一个字的时长。
        buffer.writeln(
          '[${_lxFormatTime(startMs)}]$converted<${_lxFormatTime(lastEndMs)}>',
        );
      } else {
        buffer.writeln('[${_lxFormatTime(startMs)}]$body');
      }
      emitted++;
    }
    if (emitted == 0) return null;

    for (final key in const ['tlrc', 'rlrc']) {
      final subtitleText = parts[key];
      if (subtitleText == null || subtitleText.trim().isEmpty) continue;
      for (final raw in subtitleText.split(RegExp(r'\r?\n'))) {
        final match = _lxSubLineRe.firstMatch(raw.trim());
        if (match == null) continue;
        final text = match.group(4)!.replaceAll(_lxTimeTagRe, '').trim();
        if (text.isEmpty || text == '//') continue;
        buffer.writeln(
          '[${_lxFormatTime(_lxTimeToMs(match.group(1)!, match.group(2)!, match.group(3)!))}]'
          '$text',
        );
      }
    }
    return buffer.toString();
  }

  static String _lxFormatTime(int ms) {
    final minutes = (ms ~/ 60000).toString().padLeft(2, '0');
    final seconds = ((ms % 60000) ~/ 1000).toString().padLeft(2, '0');
    final millis = (ms % 1000).toString().padLeft(3, '0');
    return '$minutes:$seconds.$millis';
  }

  /// 为 wordByWord 格式插入开头前奏和中间间奏空白行
  /// 间奏空白行的插入规则与另外两种逐字解析相同
  static List<SyncLyricLine> _insertInterludesForWordByWord(
    List<SyncLyricLine> lines,
  ) {
    if (lines.isEmpty) return lines;

    final result = <SyncLyricLine>[];
    const gapThreshold = Duration(milliseconds: 5000);

    // 开头前奏：第一行前超过 5 秒则插入空白行
    final firstLine = lines.first;
    if (firstLine.start >= gapThreshold) {
      result.add(SyncLyricLine(Duration.zero, firstLine.start, []));
    }

    // 中间间奏：基于最后一个字的实际结束时间计算间隙
    for (int i = 0; i < lines.length; i++) {
      final line = lines[i];
      result.add(line);

      if (i >= lines.length - 1) continue;
      final nextStart = lines[i + 1].start;
      final gapStart = line.words.isNotEmpty
          ? line.words.last.start + line.words.last.length
          : line.start + const Duration(milliseconds: 3500);
      final gapLen = nextStart - gapStart;

      if (gapLen >= gapThreshold) {
        result.add(SyncLyricLine(gapStart, gapLen, []));
      }
    }

    return result;
  }

  static bool _isWordTimedParenFormat(String text) {
    // 普通歌词没有括号时间戳，避免从每个非空字符重复扫描到行尾。
    if (!RegExp(r'\(\d+,\d+\)').hasMatch(text)) return false;
    return RegExp(r'\S.*?\(\d+,\d+\)').hasMatch(text);
  }

  /// 解析带属性行的增强 LRC
  /// Format: word(startMs,durationMs)word2(start,duration) ...
  /// Attribute lines remain regular lyric rows; background vocals belong to TTML.
  /// 读取 `[length:mm:ss.xx]` 歌曲总时长，用于末行结束时间。
  static int? _parseSongLengthMs(List<String> lrcLines) {
    final pattern = RegExp(
      r'\[\s*length\s*:\s*([^\]]+)\]',
      caseSensitive: false,
    );
    for (final line in lrcLines) {
      final matched = pattern.firstMatch(line);
      if (matched == null) continue;
      final value = matched.group(1)?.trim() ?? '';
      final parts = value.split(':');
      if (parts.length < 2 || parts.length > 3) continue;
      final minutes = int.tryParse(parts[0].trim());
      if (minutes == null) continue;
      if (parts.length == 3) {
        final seconds = int.tryParse(parts[1].trim());
        final fraction = double.tryParse('0.${parts[2].trim()}');
        if (seconds == null || fraction == null) continue;
        final ms = (minutes * 60 + seconds + fraction) * 1000;
        if (!ms.isFinite) continue;
        return ms.round();
      }
      final seconds = double.tryParse(parts[1].trim());
      if (seconds == null) continue;
      final ms = (minutes * 60 + seconds) * 1000;
      if (ms.isFinite) return ms.round();
    }
    return null;
  }

  static Lyric? _parseWordTimedParenLrc(
    String lrc,
    LyricFormat source, {
    String? separator,
    required bool keepMetadata,
  }) {
    final lrcLines = lrc.split('\n');

    int? offsetInMilliseconds;
    final offsetPattern = RegExp(r'\[\s*offset\s*:\s*([+-]?\d+)\s*\]');
    for (final line in lrcLines) {
      final matched = offsetPattern.firstMatch(line);
      if (matched == null) continue;
      offsetInMilliseconds = int.tryParse(matched.group(1) ?? '');
      break;
    }
    final offsetMs = offsetInMilliseconds ?? 0;
    final lengthMs = _parseSongLengthMs(lrcLines);

    final timeTagRe = RegExp(r'\[(\d{1,3}):(\d{2}(?:\.\d*)?)\]');
    final syllablePattern = RegExp(r'([^\(]*?)\((\d+),(\d+)\)');
    final attributePattern = RegExp(r'^\[(\d+)\]');

    // 预计算整首歌的近似总时长，用于把元数据过滤限制在首尾附近。
    int maxTimeMs = 0;
    for (final raw in lrcLines) {
      final line = raw.trimRight();
      if (line.trim().isEmpty) continue;
      for (final m in timeTagRe.allMatches(line)) {
        final mm = int.tryParse(m.group(1) ?? '');
        final ss = double.tryParse(m.group(2) ?? '');
        if (mm != null && ss != null) {
          final ms = ((mm * 60 + ss) * 1000).round() - offsetMs;
          if (ms > maxTimeMs) maxTimeMs = ms;
        }
      }
    }
    final totalMs = maxTimeMs + 5000;
    const edgeThresholdMs = 30000;
    final useEdgeFilter = totalMs > edgeThresholdMs * 2;

    final rawLines = <_EnhancedLrcRawLine>[];
    final metadataLines = <_EnhancedLrcRawLine>[];
    final filteredMetadataMs = <int>{};
    // 记录最大的元数据时间戳，用于计算间奏开始时间
    int? maxMetadataTimeMs;

    for (final raw in lrcLines) {
      final line = raw.trimRight();
      if (line.trim().isEmpty) continue;

      final timeMatches = timeTagRe.allMatches(line).toList(growable: false);
      if (timeMatches.isEmpty) continue;

      final contentRaw = line.replaceAll(timeTagRe, '').trim();

      // 过滤元数据行，只在歌曲首尾附近生效，防止中间歌词被误伤
      if (LrcLine.isLyricMetadataLine(contentRaw)) {
        if (keepMetadata) {
          for (final m in timeMatches) {
            final mm = int.tryParse(m.group(1) ?? '');
            final ss = double.tryParse(m.group(2) ?? '');
            if (mm != null && ss != null) {
              metadataLines.add(
                _EnhancedLrcRawLine(
                  Duration(
                    milliseconds: max(
                      ((mm * 60 + ss) * 1000).round() - offsetMs,
                      0,
                    ),
                  ),
                  contentRaw,
                ),
              );
            }
          }
          continue;
        }
        for (final m in timeMatches) {
          final mm = int.tryParse(m.group(1) ?? '');
          final ss = double.tryParse(m.group(2) ?? '');
          if (mm != null && ss != null) {
            final ms = max(((mm * 60 + ss) * 1000).round() - offsetMs, 0);
            // 只在首尾阈值内过滤；中间的歌词即使命中元数据特征也保留
            if (!useEdgeFilter ||
                ms <= edgeThresholdMs ||
                ms >= totalMs - edgeThresholdMs) {
              filteredMetadataMs.add(ms);
              // 更新最大元数据时间戳
              if (maxMetadataTimeMs == null || ms > maxMetadataTimeMs) {
                maxMetadataTimeMs = ms;
              }
            }
          }
        }
        continue;
      }

      // 多时间戳行：逐词时间按相对或绝对规则平移到每个时间戳
      final firstTimeMatch = timeMatches.first;
      final firstMinute = int.tryParse(firstTimeMatch.group(1) ?? '');
      final firstSec = double.tryParse(firstTimeMatch.group(2) ?? '');
      final firstTimeRawMs = (firstMinute != null && firstSec != null)
          ? ((firstMinute * 60 + firstSec) * 1000).round()
          : null;
      final firstSyllable = syllablePattern.firstMatch(contentRaw);
      final firstWordRawMs = firstSyllable == null
          ? null
          : int.tryParse(firstSyllable.group(2) ?? '');
      final isRelative = firstTimeRawMs != null &&
          firstWordRawMs != null &&
          firstWordRawMs < firstTimeRawMs;

      for (final m in timeMatches) {
        final minute = int.tryParse(m.group(1) ?? '');
        final sec = double.tryParse(m.group(2) ?? '');
        if (minute == null || sec == null) continue;
        final rawLineMs = ((minute * 60 + sec) * 1000).round();
        final lineStartMs = max(rawLineMs - offsetMs, 0);

        if (filteredMetadataMs.contains(lineStartMs)) continue;

        var content = contentRaw;
        if (firstTimeRawMs != null && firstWordRawMs != null) {
          final shiftMs = isRelative
              ? rawLineMs
              : max(rawLineMs - firstTimeRawMs, 0);
          if (shiftMs != 0) {
            content = content.replaceAllMapped(syllablePattern, (match) {
              final start = int.tryParse(match.group(2) ?? '');
              final dur = match.group(3) ?? '';
              if (start == null) return match.group(0)!;
              return '${match.group(1)}(${start + shiftMs},$dur)';
            });
          }
        }

        rawLines.add(
          _EnhancedLrcRawLine(Duration(milliseconds: lineStartMs), content),
        );
      }
    }

    if (rawLines.isEmpty && metadataLines.isEmpty) return null;

    // Group by timestamp with tolerance
    final groupKeys = <List<String>>[];
    final groupStartTimes = <Duration>[];

    for (final rl in rawLines) {
      final rlMs = rl.start.inMilliseconds;
      int? foundIndex;
      for (int i = 0; i < groupStartTimes.length; i++) {
        if ((rlMs - groupStartTimes[i].inMilliseconds).abs() <= 150) {
          foundIndex = i;
          break;
        }
      }
      if (foundIndex != null) {
        groupKeys[foundIndex].add(rl.content);
      } else {
        groupKeys.add([rl.content]);
        groupStartTimes.add(rl.start);
      }
    }

    final parsedLines = <EnhancedLrcLine>[];

    for (int g = 0; g < groupKeys.length; g++) {
      final start = groupStartTimes[g];
      final contents = groupKeys[g];

      final mainLines = <String>[];
      final additionalLines = <String>[];

      for (final c in contents) {
        final attrMatch = attributePattern.firstMatch(c);
        if (attrMatch != null) {
          final attrNum = int.tryParse(attrMatch.group(1) ?? '');
          if (attrNum != null && attrNum > 5) {
            additionalLines.add(c);
          } else {
            mainLines.add(c);
          }
        } else {
          mainLines.add(c);
        }
      }

      // First main line is the primary text
      if (mainLines.isEmpty) continue;
      // 对唱：主文本带歌手前缀（"歌手N："）时拆出歌手名；剥 <mm:ss.xxx> 时间标签再匹配
      String? duetLabel;
      var primaryContent = mainLines.first.replaceAll(RegExp(r'<\d{1,2}:\d{2}(?:\.\d{1,3})?>'), '');
      final duetMatch = duetLabelRe.firstMatch(primaryContent);
      final duetName = duetMatch?.group(1)?.trim() ?? '';
      if (duetMatch != null && duetName.isNotEmpty) {
        final rest = duetMatch.group(2) ?? '';
        if (rest.trim().isNotEmpty) {
          duetLabel = '$duetName：';
          primaryContent = rest;
        }
      }
      final primaryWords = <EnhancedLrcWord>[];

      // Parse syllable timestamps from primary
      for (final match in syllablePattern.allMatches(primaryContent)) {
        final text = match.group(1) ?? '';
        final startMsStr = match.group(2);
        final durMsStr = match.group(3);
        if (startMsStr == null || durMsStr == null || text.isEmpty) continue;

        final startMs = int.tryParse(startMsStr);
        final durMs = int.tryParse(durMsStr);
        if (startMs == null || durMs == null) continue;

        final wordStart = Duration(milliseconds: startMs - offsetMs);
        final wordLength = Duration(milliseconds: durMs);

        primaryWords.add(EnhancedLrcWord(wordStart, wordLength, text));
      }

      // Remaining main lines are translations
      final translations = <String>[];
      for (int i = 1; i < mainLines.length; i++) {
        final stripped = mainLines[i].replaceAll(attributePattern, '').trim();
        // Also strip syllable patterns for translations
        final cleanTranslation = stripped
            .replaceAll(RegExp(r'\(\d+,\d+\)'), '')
            .replaceAll(RegExp(r'<[^>]*>'), '')
            .trim();
        if (cleanTranslation.isNotEmpty) {
          translations.add(cleanTranslation);
        }
      }

      for (final additionalLine in additionalLines) {
        final stripped = additionalLine.replaceAll(attributePattern, '').trim();
        final clean = stripped
            .replaceAll(RegExp(r'\(\d+,\d+\)'), '')
            .replaceAll(RegExp(r'<[^>]*>'), '')
            .trim();
        if (clean.isNotEmpty) translations.add(clean);
      }

      if (primaryWords.isEmpty && primaryContent.trim().isEmpty) continue;

      // If no syllable timestamps found, create a single word
      if (primaryWords.isEmpty) {
        final cleaned = primaryContent
            .replaceAll(syllablePattern, '')
            .replaceAll(RegExp(r'<[^>]*>'), '')
            .replaceAll(attributePattern, '')
            .trim();
        if (cleaned.isNotEmpty) {
          primaryWords.add(EnhancedLrcWord(start, Duration.zero, cleaned));
        }
      }

      if (primaryWords.isEmpty) continue;

      // 元数据残留保护：primary 匹配元数据特征 → 整组跳过
      // 只在首尾附近生效，避免中间普通歌词被误伤
      final startMs = start.inMilliseconds;
      final nearEdge =
          !useEdgeFilter ||
          startMs <= edgeThresholdMs ||
          startMs >= totalMs - edgeThresholdMs;
      if (!keepMetadata &&
          nearEdge &&
          LrcLine.isLyricMetadataLine(
            primaryContent.replaceAll(RegExp(r'<[^>]*>'), '').trim(),
          )) {
        continue;
      }

      final line = EnhancedLrcLine(
        start,
        Duration.zero,
        primaryWords,
        translations.isEmpty ? null : translations.join(separator ?? '┃'),
        null,
        duetLabel,
      );

      parsedLines.add(line);
    }

    final metadataLineSet = <LyricLine>{};
    for (final metadata in metadataLines) {
      final content = metadata.content
          .replaceAll(RegExp(r'<[^>]*>'), '')
          .trim();
      if (content.isEmpty) continue;
      final metadataLine = EnhancedLrcLine(
        metadata.start,
        const Duration(milliseconds: 500),
        [
          EnhancedLrcWord(
            metadata.start,
            const Duration(milliseconds: 500),
            content,
          ),
        ],
      );
      parsedLines.add(metadataLine);
      metadataLineSet.add(metadataLine);
    }

    if (parsedLines.isEmpty) return null;

    parsedLines.sort((a, b) => a.start.compareTo(b.start));

    // Calculate line durations
    for (int i = 0; i < parsedLines.length; i++) {
      final line = parsedLines[i];
      final nextStart = i < parsedLines.length - 1
          ? parsedLines[i + 1].start
          : null;
      final Duration lineEnd;
      if (nextStart != null) {
        lineEnd = nextStart;
      } else if (lengthMs != null && lengthMs > line.start.inMilliseconds) {
        lineEnd = Duration(milliseconds: lengthMs);
      } else {
        lineEnd = line.start + const Duration(seconds: 5);
      }
      final lineLen = lineEnd - line.start;
      line.length = lineLen.isNegative ? Duration.zero : lineLen;

      // Fill word durations
      final words = line.words.cast<EnhancedLrcWord>();
      for (int j = 0; j < words.length; j++) {
        final curr = words[j];
        if (curr.length.inMilliseconds <= 0) {
          final nextWordStart = j < words.length - 1
              ? words[j + 1].start
              : null;

          // 末词落在行尾（有 [length:] 时取总时长），否则沿用短估计值
          Duration end;
          if (nextWordStart != null) {
            end = nextWordStart;
          } else if (words.length == 1 && lineEnd > curr.start) {
            // 整行只有一个词（没有逐字时长）：整行占满到行尾。
            // 若按 500ms 猜末词结束，间奏会从行首几百毫秒处提前插入占位。
            end = lineEnd;
          } else if (nextStart == null && lineEnd > curr.start) {
            end = lineEnd;
          } else {
            end = curr.start + const Duration(milliseconds: 500);
          }
          if (end > lineEnd && lineEnd > curr.start) end = lineEnd;

          final d = end - curr.start;
          curr.length = d.isNegative
              ? Duration.zero
              : (d < const Duration(milliseconds: 50)
                    ? const Duration(milliseconds: 50)
                    : d);
        } else if (curr.start + curr.length > lineEnd &&
            lineEnd > curr.start) {
          // 显式时长不越过行尾（下一行起点 / 歌曲总时长）
          curr.length = lineEnd - curr.start;
        }
      }
    }

    // Insert interlude gaps
    final finalLines = <LyricLine>[];
    const gapThreshold = Duration(milliseconds: 5000);
    for (int i = 0; i < parsedLines.length; i++) {
      final line = parsedLines[i];
      finalLines.add(line);

      if (i >= parsedLines.length - 1) continue;
      // 元数据行只有占位时长，其后的间隙属于前奏，不当作间奏显示。
      if (metadataLineSet.contains(line)) continue;
      final nextStart = parsedLines[i + 1].start;
      // 间奏起点 = 本行最后一个字的实际结束时间（而非占满到下一行的 length），
      // 否则 gapStart 恒等于 nextStart、gapLen 恒为 0，中间间奏永远插不进来。
      // 对齐在线源 lrc_tool 的 _actualLineEndMs 算法。
      final gapStart = line.words.isNotEmpty
          ? line.words.last.start + line.words.last.length
          : line.start + const Duration(milliseconds: 3500);
      final gapLen = nextStart - gapStart;
      if (gapLen >= gapThreshold) {
        finalLines.add(EnhancedLrcLine(gapStart, gapLen, []));
      }
    }

    // 插入前奏空白行：从 0 到第一句歌词。
    // 元数据行已被过滤，它们所占的时间应该合并进前奏间奏里显示。
    if (finalLines.isNotEmpty) {
      final firstLine = finalLines.first;
      final firstLineStart = firstLine.start;
      const introStart = Duration.zero;

      log.lyric.debug(
        'lyric.line',
        '[lrc] _parseWordTimedParenLrc: maxMetadataTimeMs=$maxMetadataTimeMs, firstLineStart=${firstLineStart.inMilliseconds}ms, introStart=${introStart.inMilliseconds}ms',
      );

      // 如果第一句歌词不在 0 时刻，且第一行不是已经从 0 开始的空白行，插入前奏空白行
      final firstLineIsIntroBlank =
          firstLine is SyncLyricLine &&
          firstLine.words.isEmpty &&
          firstLineStart == introStart;

      if (firstLineStart > introStart && !firstLineIsIntroBlank) {
        log.lyric.debug(
          'lyric.line',
          '[lrc] _parseWordTimedParenLrc: inserting intro blank line from ${introStart.inMilliseconds}ms to ${firstLineStart.inMilliseconds}ms',
        );
        finalLines.insert(
          0,
          EnhancedLrcLine(introStart, firstLineStart - introStart, []),
        );
      }
    }

    // 对唱：按歌手标签分左右声部（v1 左 / v2 右）
    assignDuetAgents(finalLines, duetSingerOf);

    cleanLyricBlankLines(finalLines);
    return EnhancedLrc(finalLines.cast<EnhancedLrcLine>(), source);
  }

  static bool _isTtml(String text) {
    final trimmed = text.trim();
    return trimmed.startsWith('<?xml') ||
        trimmed.startsWith('<tt') ||
        trimmed.contains('<tt ') ||
        trimmed.contains('<body>') ||
        (trimmed.contains('<p ') && trimmed.contains('begin='));
  }

  static Lyric? _parseEnhancedLrcText(
    String lrc,
    LyricFormat source, {
    String? separator,
    required bool keepMetadata,
  }) {
    final lrcLines = lrc.split('\n');

    int? offsetInMilliseconds;
    final offsetPattern = RegExp(r'\[\s*offset\s*:\s*([+-]?\d+)\s*\]');
    for (final line in lrcLines) {
      final matched = offsetPattern.firstMatch(line);
      if (matched == null) continue;
      offsetInMilliseconds = int.tryParse(matched.group(1) ?? '');
      break;
    }
    final offsetMs = offsetInMilliseconds ?? 0;
    final lengthMs = _parseSongLengthMs(lrcLines);

    final timeTagRe = RegExp(r'\[(\d{1,3}):(\d{2}(?:\.\d*)?)\]');
    final wordTagRe = RegExp(r'<(\d+:\d+\.\d+|\d+)>([^<]*)');

    int? parseRawTimeTag(String timeStr) {
      final int? rawMs;
      if (timeStr.contains(':')) {
        final p = timeStr.split(':');
        if (p.length != 2) return null;
        final wm = int.tryParse(p[0]);
        final ws = double.tryParse(p[1]);
        if (wm == null || ws == null) return null;
        final ms = (wm * 60.0 + ws) * 1000;
        if (!ms.isFinite) return null;
        rawMs = ms.round();
      } else {
        rawMs = int.tryParse(timeStr);
      }
      return rawMs != null && rawMs <= _maxDurationMs ? rawMs : null;
    }

    int? parseTimeTagToMs(String timeStr) {
      final rawMs = parseRawTimeTag(timeStr);
      if (rawMs == null) return null;
      final ms = rawMs - offsetMs;
      return ms > _maxDurationMs ? null : max(ms, 0);
    }

    // 预计算整首歌的近似总时长，用于把元数据过滤限制在首尾附近。
    // 普通歌词中的“作词/作曲”等元数据极少出现在歌曲中间。
    int maxTimeMs = 0;
    for (final raw in lrcLines) {
      final line = raw.trimRight();
      if (line.trim().isEmpty) continue;
      for (final m in timeTagRe.allMatches(line)) {
        final mm = int.tryParse(m.group(1) ?? '');
        final ss = double.tryParse(m.group(2) ?? '');
        if (mm != null && ss != null) {
          final ms = ((mm * 60 + ss) * 1000).round() - offsetMs;
          if (ms > maxTimeMs) maxTimeMs = ms;
        }
      }
    }
    final totalMs = maxTimeMs + 5000;
    const edgeThresholdMs = 30000;
    final useEdgeFilter = totalMs > edgeThresholdMs * 2;

    final rawLines = <_EnhancedLrcRawLine>[];
    final metadataLines = <_EnhancedLrcRawLine>[];
    // 记录被过滤元数据行的时间戳，后续同步过滤同时间戳的罗马音等残留行
    final filteredMetadataMs = <int>{};
    // 记录最大的元数据时间戳，用于计算间奏开始时间
    int? maxMetadataTimeMs;

    for (final raw in lrcLines) {
      final line = raw.trimRight();
      if (line.trim().isEmpty) continue;

      final timeMatches = timeTagRe.allMatches(line).toList(growable: false);
      if (timeMatches.isEmpty) continue;

      final contentRaw = line.replaceAll(timeTagRe, '').trim();

      // 从逐字时间戳中提取文本内容（不能直接用 replaceAll 删除标签，
      // 因为 wordTagRe 的匹配包含文本，删除标签的同时也会删除文本内容，
      // 导致「全部是逐字标签」的行得到空字符串，元数据检测失效）
      final wordContent = wordTagRe
          .allMatches(contentRaw)
          .map((m) => m.group(2) ?? '')
          .join();
      final metadataCheckText = wordContent.isNotEmpty
          ? wordContent.trim()
          : contentRaw;

      // 过滤元数据行（"Adam Levine："、"词：xxx"、"Lyrics by："等），
      // 避免它们抢真实歌词的主位。只在歌曲首尾附近生效，防止中间歌词被误伤。
      if (LrcLine.isLyricMetadataLine(metadataCheckText)) {
        if (keepMetadata) {
          for (final m in timeMatches) {
            final mm = int.tryParse(m.group(1) ?? '');
            final ss = double.tryParse(m.group(2) ?? '');
            if (mm != null && ss != null) {
              metadataLines.add(
                _EnhancedLrcRawLine(
                  Duration(
                    milliseconds: max(
                      ((mm * 60 + ss) * 1000).round() - offsetMs,
                      0,
                    ),
                  ),
                  contentRaw,
                ),
              );
            }
          }
          continue;
        }
        // 记录该行所有时间戳，以便后续过滤同组的罗马音等残留行
        for (final m in timeMatches) {
          final mm = int.tryParse(m.group(1) ?? '');
          final ss = double.tryParse(m.group(2) ?? '');
          if (mm != null && ss != null) {
            final ms = max(((mm * 60 + ss) * 1000).round() - offsetMs, 0);
            // 只在首尾阈值内过滤；中间的歌词即使命中元数据特征也保留
            if (!useEdgeFilter ||
                ms <= edgeThresholdMs ||
                ms >= totalMs - edgeThresholdMs) {
              filteredMetadataMs.add(ms);
              // 更新最大元数据时间戳
              if (maxMetadataTimeMs == null || ms > maxMetadataTimeMs) {
                maxMetadataTimeMs = ms;
              }
            }
          }
        }
        continue;
      }

      // 多时间戳行：逐词时间按相对或绝对规则平移到每个时间戳
      final firstTimeMatch = timeMatches.first;
      final firstMinute = int.tryParse(firstTimeMatch.group(1) ?? '');
      final firstSec = double.tryParse(firstTimeMatch.group(2) ?? '');
      final firstTimeRawMs = (firstMinute != null && firstSec != null)
          ? ((firstMinute * 60 + firstSec) * 1000).round()
          : null;
      final firstWordMatch = wordTagRe.firstMatch(contentRaw);
      final firstWordRawMs = firstWordMatch == null
          ? null
          : parseRawTimeTag(firstWordMatch.group(1) ?? '');
      final isRelative = firstTimeRawMs != null &&
          firstWordRawMs != null &&
          firstWordRawMs < firstTimeRawMs;

      for (final m in timeMatches) {
        final minute = int.tryParse(m.group(1) ?? '');
        final sec = double.tryParse(m.group(2) ?? '');
        if (minute == null || sec == null) continue;
        final rawLineMs = ((minute * 60 + sec) * 1000).round();
        final lineStartMs = max(rawLineMs - offsetMs, 0);

        // 检查该时间戳是否已被元数据过滤
        if (filteredMetadataMs.contains(lineStartMs)) continue;

        var content = contentRaw;
        if (firstTimeRawMs != null && firstWordRawMs != null) {
          final shiftMs = isRelative
              ? rawLineMs
              : max(rawLineMs - firstTimeRawMs, 0);
          if (shiftMs != 0) {
            content = content.replaceAllMapped(wordTagRe, (match) {
              final rawMs = parseRawTimeTag(match.group(1) ?? '');
              if (rawMs == null) return match.group(0)!;
              return '<${rawMs + shiftMs}>${match.group(2) ?? ''}';
            });
          }
        }

        rawLines.add(
          _EnhancedLrcRawLine(Duration(milliseconds: lineStartMs), content),
        );
      }
    }

    if (rawLines.isEmpty && metadataLines.isEmpty) return null;

    String lyricText(String raw) {
      final part = separator == null ? raw : raw.split(separator).first;
      return part.replaceAll(RegExp(r'<[^>]*>'), '').trim();
    }

    bool hasTimedContent(String raw) {
      final matches = wordTagRe.allMatches(raw).toList(growable: false);
      if (matches.isEmpty) return false;
      if (matches.any((match) => (match.group(2) ?? '').trim().isNotEmpty)) {
        return true;
      }

      // 行首文本加行尾时间标签也是有效的逐字时间轴。
      return raw.substring(0, matches.first.start).trim().isNotEmpty;
    }

    ({int start, int end})? timedContentRange(String raw) {
      final matches = wordTagRe.allMatches(raw).toList(growable: false);
      final contentMatches = matches
          .where((match) => (match.group(2) ?? '').trim().isNotEmpty)
          .toList(growable: false);
      if (contentMatches.isEmpty) return null;
      final rangeStart = parseTimeTagToMs(contentMatches.first.group(1)!);
      if (rangeStart == null) return null;
      var rangeEnd = rangeStart + 500;
      for (final match in matches.reversed) {
        final time = parseTimeTagToMs(match.group(1)!);
        if (time != null && time > rangeStart) {
          rangeEnd = time;
          break;
        }
      }
      return (start: rangeStart, end: rangeEnd);
    }

    ({int start, int end})? bestTimedRange(List<String> contents) {
      String? best;
      var bestTagCount = -1;
      for (final content in contents) {
        if (!hasTimedContent(content)) continue;
        final tagCount = wordTagRe.allMatches(content).length;
        if (tagCount > bestTagCount) {
          best = content;
          bestTagCount = tagCount;
        }
      }
      return best == null ? null : timedContentRange(best);
    }

    bool hasAlignedTimedRange(List<String> a, List<String> b) {
      final aRange = bestTimedRange(a);
      final bRange = bestTimedRange(b);
      if (aRange == null || bRange == null) return false;
      final overlap =
          min(aRange.end, bRange.end) - max(aRange.start, bRange.start);
      if (overlap <= 0) return false;
      final aDuration = max(aRange.end - aRange.start, 1);
      final bDuration = max(bRange.end - bRange.start, 1);
      final shorterDuration = min(aDuration, bDuration);
      final longerDuration = max(aDuration, bDuration);
      final endDifference = (aRange.end - bRange.end).abs();
      return overlap * 2 >= shorterDuration &&
          endDifference <= max(500, (longerDuration * 0.25).round());
    }

    final exactGroups = <Duration, List<String>>{};
    for (final line in rawLines) {
      exactGroups.putIfAbsent(line.start, () => []).add(line.content);
    }

    // 时间范围重合的逐字副行仍可归组；首尾相接的相邻原文保持独立。
    final groupedMap = <Duration, List<String>>{};
    for (final entry in exactGroups.entries) {
      if (entry.value.any(hasTimedContent)) {
        Duration? alignedStart;
        // 伴生行时间戳容差 ≤150ms（与原文配对时允许前后偏差）
        var nearestDifferenceMs = 151;
        for (final groupedEntry in groupedMap.entries) {
          final differenceMs =
              (entry.key.inMilliseconds - groupedEntry.key.inMilliseconds)
                  .abs();
          if (differenceMs <= 150 &&
              differenceMs < nearestDifferenceMs &&
              hasAlignedTimedRange(groupedEntry.value, entry.value)) {
            alignedStart = groupedEntry.key;
            nearestDifferenceMs = differenceMs;
          }
        }
        if (alignedStart == null) {
          groupedMap[entry.key] = List<String>.from(entry.value);
        } else {
          groupedMap[alignedStart]!.addAll(entry.value);
        }
      }
    }
    for (final entry in exactGroups.entries) {
      if (entry.value.any(hasTimedContent)) continue;
      Duration? nearestStart;
      var nearestDifferenceMs = 151;
      for (final start in groupedMap.keys) {
        final differenceMs = (entry.key.inMilliseconds - start.inMilliseconds)
            .abs();
        if (differenceMs <= 150 && differenceMs < nearestDifferenceMs) {
          nearestStart = start;
          nearestDifferenceMs = differenceMs;
        }
      }
      if (nearestStart == null) {
        groupedMap[entry.key] = List<String>.from(entry.value);
      } else {
        groupedMap[nearestStart]!.addAll(entry.value);
      }
    }

    const kOriginal = 0;
    const kTranslation = 1;
    const kRomanization = 2;

    int samplePrimaryIndex(List<String> contents) {
      final timedIndices = <int>[];
      for (int i = 0; i < contents.length; i++) {
        if (hasTimedContent(contents[i])) timedIndices.add(i);
      }
      if (timedIndices.length == 1) return timedIndices.single;

      // 同组通常按主歌词、翻译、注音的顺序保存；首行明显是注音时，
      // 优先选择同组中的非注音行。
      if (_looksLikeAnnotation(lyricText(contents.first))) {
        for (int i = 1; i < contents.length; i++) {
          if (!_looksLikeAnnotation(lyricText(contents[i]))) return i;
        }
      }

      // 日文假名和西里尔文字比纯汉字更能说明原文所在的轴。
      final kanaIndices = <int>[];
      final cyrillicIndices = <int>[];
      for (int i = 0; i < contents.length; i++) {
        final text = lyricText(contents[i]);
        if (_hasKana(text)) kanaIndices.add(i);
        if (_hasCyrillic(text)) cyrillicIndices.add(i);
      }
      if (kanaIndices.length == 1) return kanaIndices.single;
      if (cyrillicIndices.length == 1) return cyrillicIndices.single;

      final hangulIndices = timedIndices
          .where((index) => _hasHangul(lyricText(contents[index])))
          .toList();
      if (hangulIndices.length == 1) return hangulIndices.single;

      final asianIndices = timedIndices
          .where((index) => _hasAsianChars(lyricText(contents[index])))
          .toList();
      final nonAsianIndices = timedIndices
          .where((index) => !_hasAsianChars(lyricText(contents[index])))
          .toList();
      if (asianIndices.isNotEmpty && nonAsianIndices.isNotEmpty) {
        if (nonAsianIndices.length == 1) {
          final nonAsianText = lyricText(contents[nonAsianIndices.single]);
          return _isRomanizationStatic(nonAsianText)
              ? asianIndices.first
              : nonAsianIndices.single;
        }
        if (nonAsianIndices.every(
          (index) => _isRomanizationStatic(lyricText(contents[index])),
        )) {
          return asianIndices.first;
        }
      }

      // 同组都是拉丁文本时，逐词标签更多的通常是完整原文。
      var bestIndex = timedIndices.first;
      var bestScore = -1;
      for (final index in timedIndices) {
        final tagCount = wordTagRe.allMatches(contents[index]).length;
        final textLength = lyricText(contents[index]).runes.length;
        final score = tagCount * 1000 + textLength;
        if (score > bestScore) {
          bestIndex = index;
          bestScore = score;
        }
      }
      return bestIndex;
    }

    // 从整首歌的 2/3 行组中均匀抽取代表行，避免单个分组决定整首歌的角色。
    final sampleGroups = <int, List<List<String>>>{};
    for (final entry in groupedMap.entries) {
      final size = entry.value.length;
      if (size == 2 || size == 3) {
        sampleGroups.putIfAbsent(size, () => []).add(entry.value);
      }
    }

    final roleVotes = <int, Map<int, Map<int, int>>>{};
    void addRoleVote(int size, int position, int role, int weight) {
      roleVotes
          .putIfAbsent(size, () => {})
          .putIfAbsent(position, () => {})
          .update(role, (value) => value + weight, ifAbsent: () => weight);
    }

    for (final entry in sampleGroups.entries) {
      final groups = entry.value;
      final sampleCount = min(groups.length, 12);
      final sampledIndices = <int>[];
      for (int i = 0; i < sampleCount; i++) {
        final index = sampleCount == 1
            ? 0
            : ((i * (groups.length - 1)) / (sampleCount - 1)).round();
        if (!sampledIndices.contains(index)) sampledIndices.add(index);
      }

      for (final index in sampledIndices) {
        final contents = groups[index];
        final timedCount = contents.where(hasTimedContent).length;
        if (timedCount == 0) continue;

        final primaryIndex = samplePrimaryIndex(contents);
        // 唯一带逐字时间轴的行是强证据；多行都带时间轴时只作为弱证据，
        // 让多个时间轴行共同决定位置映射。
        final weight = timedCount == 1 ? 3 : 1;
        for (int i = 0; i < contents.length; i++) {
          final role = i == primaryIndex
              ? kOriginal
              : (hasTimedContent(contents[i]) &&
                    !_hasAsianChars(lyricText(contents[i])) &&
                    lyricText(contents[i]).runes.length <= 4 &&
                    _isRomanizationStatic(lyricText(contents[i])))
              ? kRomanization
              : (_isAnnotationTrack(
                      lyricText(contents[primaryIndex]),
                      lyricText(contents[i]),
                    )
                    ? kRomanization
                    : kTranslation);
          addRoleVote(entry.key, i, role, weight);
        }
      }
    }

    final roleMap = <int, Map<int, int>>{};
    for (final entry in roleVotes.entries) {
      final votes = entry.value;
      final originalPositions = votes.entries
          .where((item) => (item.value[kOriginal] ?? 0) > 0)
          .toList();
      originalPositions.sort(
        (a, b) => (b.value[kOriginal] ?? 0).compareTo(a.value[kOriginal] ?? 0),
      );
      final bestOriginal = originalPositions.isEmpty
          ? null
          : originalPositions.first;
      final secondOriginalVotes = originalPositions.length > 1
          ? (originalPositions[1].value[kOriginal] ?? 0)
          : 0;
      if (bestOriginal == null ||
          (bestOriginal.value[kOriginal] ?? 0) <= secondOriginalVotes) {
        continue;
      }

      final map = <int, int>{bestOriginal.key: kOriginal};
      votes.forEach((position, counts) {
        if (position == bestOriginal.key) return;
        final translationVotes = counts[kTranslation] ?? 0;
        final romanizationVotes = counts[kRomanization] ?? 0;
        if (translationVotes > romanizationVotes && translationVotes > 0) {
          map[position] = kTranslation;
        } else if (romanizationVotes > translationVotes &&
            romanizationVotes > 0) {
          map[position] = kRomanization;
        }
      });
      roleMap[entry.key] = map;
    }

    final parsedLines = <EnhancedLrcLine>[];
    final duetSingerByLine = <EnhancedLrcLine, String>{};
    final explicitLineEndMsByStart = <Duration, int>{};
    Duration? firstLyricLineStart;
    Duration? firstLyricWordStart;

    for (final entry in groupedMap.entries) {
      final start = entry.key;
      final contents = entry.value;

      // Identify primary (one with most word tags, ignoring inline translations)
      // Also separate romanization lines from translation lines
      // 对唱：提取歌手标签（"歌手N："），主文本去掉前缀
      String? duetLabel;
      String? duetSinger;
      String primaryText = contents.first;
      final translations = <String>[];
      String? romanText;

      int extractTagCount(String raw) {
        final part = separator == null ? raw : raw.split(separator).first;
        return wordTagRe.allMatches(part).length;
      }

      // 判断哪行有逐词标签（有标签的 = 原文）
      // 关键区分：<时间>后面有文字 = 逐词标签；文字后面<时间> = 行尾时间戳
      // 例：<00:00.691>あ ← 逐词标签；那孩子真好啊<00:04.135> ← 行尾时间戳
      bool hasWordTimeTags(String raw) {
        final tagMatches = wordTagRe.allMatches(raw).toList();
        for (final m in tagMatches) {
          final endPos = m.end;
          // 检查标签后面是否还有非空白文字
          if (endPos < raw.length) {
            final after = raw.substring(endPos);
            if (RegExp(r'\S').hasMatch(after)) {
              return true;
            }
          }
        }
        if (tagMatches.isEmpty) return false;

        // 行首文本后只有行尾时间标签时，也属于带逐字时间的原文行。
        final prefix = raw.substring(0, tagMatches.first.start);
        return prefix.trim().isNotEmpty;
      }

      final learnedRoles = roleMap[contents.length];
      int? learnedPrimaryIndex;
      if (learnedRoles != null) {
        for (final role in learnedRoles.entries) {
          if (role.value == kOriginal &&
              role.key >= 0 &&
              role.key < contents.length) {
            learnedPrimaryIndex = role.key;
            break;
          }
        }
      }

      final contentsWithTags = <String>[];
      final contentsWithoutTags = <String>[];
      for (final c in contents) {
        if (hasWordTimeTags(c)) {
          contentsWithTags.add(c);
        } else {
          contentsWithoutTags.add(c);
        }
      }

      // 判断罗马音（仅对没有逐词标签的行使用）
      // 无东方文字 → 直接判为罗马音，不经过 _isRomanizationStatic 的
      // 英文词检测（防止 "ko do u su ru ka ge ni" 等多音节 romaji 被
      // words.length >= 5 规则误杀）。
      final romanContents = <String>[];
      final otherContents = <String>[];
      for (final c in contentsWithoutTags) {
        if (!_hasAsianChars(c) || _isRomanizationStatic(c)) {
          romanContents.add(c);
        } else {
          otherContents.add(c);
        }
      }

      // 原文 = 有逐词标签的行（最可靠）；如果没有，从 otherContents 里选标签最多的
      String primaryRaw;
      int? primaryIndex; // null = primary 不在 otherContents 中

      if (learnedPrimaryIndex != null) {
        primaryRaw = contents[learnedPrimaryIndex];
        primaryIndex = null;
        romanContents.clear();
        otherContents.clear();
        for (int i = 0; i < contents.length; i++) {
          if (i == learnedPrimaryIndex) continue;
          final text = lyricText(contents[i]);
          if (text.isEmpty) continue;
          final learnedRole = learnedRoles?[i];
          if (learnedRole == kRomanization ||
              (learnedRole == null &&
                  _isAnnotationTrack(
                    lyricText(contents[learnedPrimaryIndex]),
                    text,
                  ))) {
            romanContents.add(contents[i]);
          } else {
            otherContents.add(contents[i]);
          }
        }
      } else if (contentsWithTags.isNotEmpty) {
        // 选逐词标签最多的行作为原文。
        // 解决元数据行（如 "Adam Levine："）被 50ms 容差和实际歌词分到同一组时抢主位的问题。
        // 实际歌词的逐词标签数远多于元数据行。
        int bestTagIdx = 0;
        int maxTagCount = -1;
        for (int i = 0; i < contentsWithTags.length; i++) {
          final tc = extractTagCount(contentsWithTags[i]);
          if (tc > maxTagCount) {
            maxTagCount = tc;
            bestTagIdx = i;
          }
        }
        primaryRaw = contentsWithTags[bestTagIdx];
        primaryIndex = null;

        // 剩余有标签的行：拉丁→罗马音，CJK→翻译
        for (int i = 0; i < contentsWithTags.length; i++) {
          if (i == bestTagIdx) continue;
          final r = contentsWithTags[i];
          if (!_hasAsianChars(r) || _isRomanizationStatic(r)) {
            romanContents.add(r);
          } else {
            otherContents.add(r);
          }
        }
      } else if (otherContents.isNotEmpty) {
        int maxTags = -1;
        int pi = 0;
        for (int i = 0; i < otherContents.length; i++) {
          final tagCount = extractTagCount(otherContents[i]);
          if (tagCount > maxTags) {
            maxTags = tagCount;
            pi = i;
          }
        }
        primaryRaw = otherContents[pi];
        primaryIndex = pi;
      } else {
        // 全是罗马音（极端情况）
        primaryRaw = contents[0];
        primaryIndex = null;
      }
      final primaryParts = separator == null
          ? <String>[primaryRaw]
          : primaryRaw.split(separator);
      // 对唱：主文本带歌手前缀（"歌手1：xxx"）时拆出歌手名，正文去掉前缀
      final duetSplit = splitDuetLabel(primaryParts.first);
      if (duetSplit != null) {
        duetSinger = duetSplit.singer;
        if (duetSplit.rest.trim().isEmpty) {
          // 歌手独占行：整行就是歌手名，保留原样显示
          primaryText = primaryParts.first;
        } else {
          duetLabel = '${duetSplit.singer}：';
          primaryText = duetSplit.rest;
        }
      } else {
        primaryText = primaryParts.first;
      }
      if (primaryParts.length > 1) {
        translations.add(primaryParts.sublist(1).join(separator ?? '').trim());
      }

      // Process other non-primary lines
      for (int i = 0; i < otherContents.length; i++) {
        if (i == primaryIndex) continue;
        final parts = separator == null
            ? <String>[otherContents[i]]
            : otherContents[i].split(separator);
        final inlinePrimary = parts.first;
        final inlineTrans = parts.length > 1
            ? parts.sublist(1).join(separator ?? '┃')
            : null;
        if (inlineTrans != null && inlineTrans.trim().isNotEmpty) {
          translations.add(inlineTrans.trim());
        } else {
          final cleaned = inlinePrimary
              .replaceAll(RegExp(r'<[^>]*>'), '')
              .trim();
          if (cleaned.isNotEmpty) translations.add(cleaned);
        }
      }

      // Extract romanization from identified roman lines
      // Only extract if different from primary (skip pure English lines that get misclassified)
      String? primaryCleaned = primaryText
          .replaceAll(RegExp(r'<[^>]*>'), '')
          .trim();

      for (final r in romanContents) {
        final parts = separator == null ? <String>[r] : r.split(separator);
        final cleaned = parts.first.replaceAll(RegExp(r'<[^>]*>'), '').trim();

        // Skip if identical to primary - this happens when entire line is pure English
        // and gets misclassified as Romanization
        if (cleaned.isEmpty) continue;
        if (cleaned == primaryCleaned) continue;
        if (cleaned.toLowerCase() == primaryCleaned.toLowerCase()) continue;

        if (romanText == null || romanText.isEmpty) {
          romanText = cleaned;
        } else {
          romanText = '$romanText $cleaned';
        }
      }

      final translationText = translations.isEmpty
          ? null
          : translations
                .where((e) => e.trim().isNotEmpty)
                .join(separator ?? '┃');

      final words = <EnhancedLrcWord>[];
      bool hasWordTimestamps = false;
      int? explicitLineEndMs;

      final firstWordTag = wordTagRe.firstMatch(primaryText);
      if (firstWordTag != null) {
        final prefix = primaryText.substring(0, firstWordTag.start);
        if (prefix.trim().isNotEmpty) {
          words.add(EnhancedLrcWord(start, Duration.zero, prefix));
        }
      }

      for (final w in wordTagRe.allMatches(primaryText)) {
        final timeStr = w.group(1);
        final text = w.group(2) ?? ''; // preserve spaces
        if (timeStr == null) continue;

        final wordStartMs = parseTimeTagToMs(timeStr);
        if (wordStartMs == null) {
          if (text.isEmpty) continue;
          if (words.isEmpty) {
            words.add(EnhancedLrcWord(start, Duration.zero, text));
          } else {
            words.last.content += text;
          }
          continue;
        }
        if (text.isEmpty) {
          explicitLineEndMs = wordStartMs;
          continue;
        }

        words.add(
          EnhancedLrcWord(
            Duration(milliseconds: wordStartMs),
            Duration.zero,
            text,
          ),
        );
        hasWordTimestamps = true;
      }

      // 行首纯空格时间锚点不参与歌词显示和跟随。
      while (words.isNotEmpty && words.first.content.trim().isEmpty) {
        words.removeAt(0);
      }
      hasWordTimestamps = words.isNotEmpty;

      if (!hasWordTimestamps && primaryText.isNotEmpty) {
        final cleanedText = primaryText
            .replaceAll(RegExp(r'<[^>]*>'), '')
            .trim();
        if (cleanedText.isNotEmpty) {
          words.add(EnhancedLrcWord(start, Duration.zero, cleanedText));
        }
      }

      // 元数据残留保护：primary 匹配元数据特征 → 整组跳过
      // 使用 allMatches 提取文本内容，避免 wordTagRe 的 replaceAll 吞掉文本
      // 只在首尾附近生效，避免中间普通歌词被误伤
      final startMs = start.inMilliseconds;
      final nearEdge =
          !useEdgeFilter ||
          startMs <= edgeThresholdMs ||
          startMs >= totalMs - edgeThresholdMs;
      final primaryWordContent = wordTagRe
          .allMatches(primaryText)
          .map((m) => m.group(2) ?? '')
          .join();
      final primaryCheckText = primaryWordContent.isNotEmpty
          ? primaryWordContent.trim()
          : primaryText;
      if (words.isEmpty ||
          (!keepMetadata &&
              nearEdge &&
              LrcLine.isLyricMetadataLine(primaryCheckText))) {
        continue;
      }

      final parsedLine = EnhancedLrcLine(
        start,
        Duration.zero,
        words,
        translationText?.isEmpty == true ? null : translationText,
        romanText?.isEmpty == true ? null : romanText,
        duetLabel,
      );
      parsedLines.add(parsedLine);
      if (duetSinger != null) duetSingerByLine[parsedLine] = duetSinger;

      Duration? meaningfulWordStart;
      for (final word in words) {
        if (word.content.trim().isEmpty) continue;
        if (meaningfulWordStart == null || word.start < meaningfulWordStart) {
          meaningfulWordStart = word.start;
        }
      }
      if (firstLyricLineStart == null || start < firstLyricLineStart) {
        firstLyricLineStart = start;
        firstLyricWordStart = meaningfulWordStart;
      } else if (start == firstLyricLineStart &&
          meaningfulWordStart != null &&
          (firstLyricWordStart == null ||
              meaningfulWordStart < firstLyricWordStart)) {
        firstLyricWordStart = meaningfulWordStart;
      }
      if (explicitLineEndMs != null) {
        explicitLineEndMsByStart[start] = explicitLineEndMs;
      }
    }

    final metadataLineSet = <LyricLine>{};
    for (final metadata in metadataLines) {
      final content = metadata.content
          .replaceAll(RegExp(r'<[^>]*>'), '')
          .trim();
      if (content.isEmpty) continue;
      final metadataLine = EnhancedLrcLine(
        metadata.start,
        const Duration(milliseconds: 500),
        [
          EnhancedLrcWord(
            metadata.start,
            const Duration(milliseconds: 500),
            content,
          ),
        ],
      );
      parsedLines.add(metadataLine);
      metadataLineSet.add(metadataLine);
    }

    if (parsedLines.isEmpty) return null;

    parsedLines.sort((a, b) => a.start.compareTo(b.start));

    for (int i = 0; i < parsedLines.length; i++) {
      final line = parsedLines[i];
      final nextStart = i < parsedLines.length - 1
          ? parsedLines[i + 1].start
          : null;
      final explicitLineEndMs = explicitLineEndMsByStart[line.start];
      final explicitLineEnd = explicitLineEndMs == null
          ? null
          : Duration(milliseconds: explicitLineEndMs);
      final hasExplicitLineEnd =
          explicitLineEnd != null && explicitLineEnd > line.start;
      final Duration lineEnd;
      if (nextStart != null) {
        lineEnd = hasExplicitLineEnd && explicitLineEnd < nextStart
            ? explicitLineEnd
            : nextStart;
      } else if (hasExplicitLineEnd) {
        lineEnd = explicitLineEnd;
      } else if (lengthMs != null && lengthMs > line.start.inMilliseconds) {
        lineEnd = Duration(milliseconds: lengthMs);
      } else {
        lineEnd = line.start + const Duration(seconds: 5);
      }
      final lineLen = lineEnd - line.start;
      line.length = lineLen.isNegative ? Duration.zero : lineLen;

      if (line.words.isEmpty) continue;
      final words = line.words.cast<EnhancedLrcWord>();
      for (int j = 0; j < words.length; j++) {
        final curr = words[j];
        final nextWordStart = j < words.length - 1 ? words[j + 1].start : null;

        Duration end;
        if (nextWordStart != null) {
          end = nextWordStart;
        } else if (hasExplicitLineEnd) {
          // 行尾空 <time> 指定本行结束，已按下一行起点夹住
          end = lineEnd;
        } else if (words.length == 1 && lineEnd > curr.start) {
          // 整行只有一个词（没有逐字时长）：整行占满到行尾。
          // 若按 500ms 猜末词结束，间奏会从行首几百毫秒处提前插入占位。
          end = lineEnd;
        } else if (nextStart == null && lineEnd > curr.start) {
          // 末行无显式行尾：取 [length:] 或默认行尾
          end = lineEnd;
        } else {
          end = curr.start + const Duration(milliseconds: 500);
        }
        if (end > lineEnd && lineEnd > curr.start) end = lineEnd;

        final d = end - curr.start;
        curr.length = d.isNegative
            ? Duration.zero
            : (d < const Duration(milliseconds: 50)
                  ? const Duration(milliseconds: 50)
                  : d);
      }
    }

    final finalLines = <LyricLine>[];
    const gapThreshold = Duration(milliseconds: 5000);
    for (int i = 0; i < parsedLines.length; i++) {
      final line = parsedLines[i];
      finalLines.add(line);

      if (i >= parsedLines.length - 1) continue;
      final nextStart = parsedLines[i + 1].start;
      // 元数据行只有占位时长，其后的间隙属于前奏，不当作间奏显示。
      if (metadataLineSet.contains(line)) continue;
      // 间奏起点 = 本行最后一个字的实际结束时间（而非占满到下一行的 length），
      // 否则 gapStart 恒等于 nextStart、gapLen 恒为 0，中间间奏永远插不进来。
      // 对齐在线源 lrc_tool 的 _actualLineEndMs 算法。
      final gapStart = line.words.isNotEmpty
          ? line.words.last.start + line.words.last.length
          : line.start + const Duration(milliseconds: 3500);
      final gapLen = nextStart - gapStart;
      if (gapLen >= gapThreshold) {
        finalLines.add(EnhancedLrcLine(gapStart, gapLen, []));
      }
    }

    // 插入前奏空白行：从 0 到第一句歌词。
    // 元数据行已被过滤，它们所占的时间应该合并进前奏间奏里显示。
    if (finalLines.isNotEmpty) {
      final firstLine = finalLines.first;
      var firstLineStart = firstLyricLineStart ?? firstLine.start;
      const introStart = Duration.zero;

      if (firstLineStart == introStart &&
          firstLyricWordStart != null &&
          firstLyricWordStart > introStart) {
        firstLineStart = firstLyricWordStart;
      }

      log.lyric.debug(
        'lyric.line',
        '[lrc] _parseEnhancedLrcText: maxMetadataTimeMs=$maxMetadataTimeMs, firstLineStart=${firstLineStart.inMilliseconds}ms, introStart=${introStart.inMilliseconds}ms',
      );

      // 如果第一句歌词不在 0 时刻，且第一行不是已经从 0 开始的空白行，插入前奏空白行
      final firstLineIsIntroBlank =
          firstLine is SyncLyricLine &&
          firstLine.words.isEmpty &&
          firstLineStart == introStart;
      final hasLeadingMetadata =
          keepMetadata &&
          metadataLines.isNotEmpty &&
          firstLine.start == introStart;

      if (firstLineStart > introStart &&
          !firstLineIsIntroBlank &&
          !hasLeadingMetadata) {
        log.lyric.debug(
          'lyric.line',
          '[lrc] _parseEnhancedLrcText: inserting intro blank line from ${introStart.inMilliseconds}ms to ${firstLineStart.inMilliseconds}ms',
        );
        finalLines.insert(
          0,
          EnhancedLrcLine(introStart, firstLineStart - introStart, []),
        );
      }
    }

    // 对唱：按歌手标签分左右声部（v1 左 / v2 右），渲染层按 agent 对齐
    if (duetSingerByLine.isNotEmpty) {
      assignDuetAgents(
        finalLines,
        (line) => duetSingerByLine[line] ?? duetSingerOf(line),
      );
    }

    cleanLyricBlankLines(finalLines);
    return EnhancedLrc(finalLines.cast<EnhancedLrcLine>(), source);
  }

  static void _reportParsed(Lyric? parsed, String formatName) {
    if (parsed == null) return;
    log.lyric.info(
      'lyric.parsed',
      '歌词解析完成',
      fields: {'lines': parsed.lines.length, 'format': formatName},
    );
  }

  /// 智能清理空白行：
  /// 1. 移除连续的空白行（只保留第一个）
  /// 2. 移除时间间隔小于 800ms 的空白行（太短无意义）
  /// 3. 保留时长合理的间奏空白行（800ms ~ 10s）
  void _removeBlankLines() {
    cleanLyricBlankLines(lines);
  }

  /// 从 Rust FFI 加载内嵌歌词（ID3v2/VorbisComment/MP4）。
  /// 返回原始文本后由 [fromLrcTextAuto] 自动检测格式（普通/增强/逐字/TTML）。
  static Future<Lyric?> fromAudioPath(
    Audio belongTo, {
    String? separator = '┃',
  }) async {
    final candidates = await MediaMetadataService.instance
        .readEmbeddedLyricCandidates(belongTo.path);
    final firstRaw = candidates.isEmpty ? null : candidates.first;
    log.lyric.debug(
      'lyric.candidate',
      'lrc: fromAudioPath candidates=${candidates.length} raw=${firstRaw?.substring(0, firstRaw.length > 80 ? 80 : firstRaw.length)}',
    );
    if (candidates.isEmpty) {
      log.lyric.debug(
        'lyric.candidate',
        'lrc: fromAudioPath -> null (no lyric)',
      );
      return null;
    }
    for (final raw in candidates) {
      if (raw.isEmpty) continue;
      Lyric? parsed;
      try {
        parsed = Lrc.fromLrcTextAuto(
          raw,
          LyricFormat.local,
          separator: separator,
        );
      } catch (_) {
        parsed = null;
      }
      if (parsed != null && parsed.lines.isNotEmpty) {
        log.lyric.debug(
          'lyric.candidate',
          'lrc: fromAudioPath parsed=${parsed.lines.length} lines',
        );
        return parsed;
      }
    }
    log.lyric.debug(
      'lyric.candidate',
      'lrc: fromAudioPath -> null (all candidates unusable)',
    );
    return null;
  }
}
