import 'package:flutter/foundation.dart';
import 'package:pure_music/lyric/lyric.dart';
import 'package:pure_music/lyric/lyric_format.dart';

class Vtt extends Lyric {
  Vtt(super.lines, [super.source = LyricFormat.local, super.rawText]);

  static Vtt? fromVttText(String vtt, {String? separator}) {
    try {
      var text = vtt;
      if (text.startsWith('\uFEFF')) text = text.substring(1);
      text = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

      final rawLines = text.split('\n');
      final lines = <VttLine>[];
      var i = 0;

      while (i < rawLines.length) {
        final line = rawLines[i].trimRight();
        if (line.trim().isEmpty) {
          i++;
          continue;
        }

        // NOTE / STYLE / REGION 块与注释头：整块跳过
        // 用单词边界判断，避免 "NOTES" / "STYLE-1" 等同名 cue identifier 被误吞
        if (line == 'NOTE' ||
            line.startsWith('NOTE ') ||
            line.startsWith('NOTE\t') ||
            line == 'STYLE' ||
            line.startsWith('STYLE ') ||
            line.startsWith('STYLE\t') ||
            line == 'REGION' ||
            line.startsWith('REGION ') ||
            line.startsWith('REGION\t')) {
          while (i < rawLines.length && rawLines[i].trim().isNotEmpty) {
            i++;
          }
          continue;
        }

        final timing = _cueTimingRe.firstMatch(line.trim());
        if (timing == null) {
          i++;
          continue;
        }

        final start = _parseCueTime(timing, startSide: true);
        if (start == null) {
          i++;
          continue;
        }
        final end = _parseCueTime(timing, startSide: false);

        // 收集 cue 正文（到空行或 EOF）
        i++;
        final cueParts = <String>[];
        while (i < rawLines.length && rawLines[i].trim().isNotEmpty) {
          cueParts.add(rawLines[i]);
          i++;
        }

        final cueText = _stripTagsAndEntities(cueParts.join(' '));
        if (cueText.isEmpty) continue;

        final parts = separator != null ? cueText.split(separator) : [cueText];
        final wordContent = parts.first.trim();
        if (wordContent.isEmpty) continue;
        final translation = parts.length > 1
            ? parts.sublist(1).join(separator!).trim()
            : null;

        // 对唱：行首「歌手：」标签拆进 secondary，正文剥掉标签
        String? secondary;
        var text = wordContent;
        final duet = splitDuetLabel(wordContent);
        if (duet != null && duet.rest.trim().isNotEmpty) {
          secondary = '${duet.singer}：';
          text = duet.rest.trim();
        }

        // 行级：整行一个词
        final words = <SyncLyricWord>[
          SyncLyricWord(start, Duration.zero, text),
        ];
        final length = (end != null && end > start)
            ? end - start
            : Duration.zero;
        lines.add(
          VttLine(
            start,
            length,
            words,
            translation?.isNotEmpty == true ? translation : null,
            null,
            secondary,
          ),
        );
      }

      if (lines.isEmpty) return null;

      lines.sort((a, b) => a.start.compareTo(b.start));

      // 行时长补全：<=0 用下一行起点差 / 5 秒
      for (var j = 0; j < lines.length; j++) {
        final line = lines[j];
        if (line.length <= Duration.zero) {
          final nextStart = j < lines.length - 1 ? lines[j + 1].start : null;
          if (nextStart != null) {
            final len = nextStart - line.start;
            line.length = len.isNegative ? Duration.zero : len;
          } else {
            line.length = const Duration(seconds: 5);
          }
        }
        if (line.words.isNotEmpty) {
          line.words.first.length =
              line.length < const Duration(milliseconds: 50)
              ? const Duration(milliseconds: 50)
              : line.length;
        }
      }

      // 插入前奏 / 间奏空白行
      final result = <VttLine>[];
      final openingDuration = lines.first.start;
      if (openingDuration >= const Duration(seconds: 5)) {
        result.add(VttLine(Duration.zero, openingDuration, const []));
      }
      for (var j = 0; j < lines.length; j++) {
        result.add(lines[j]);
        if (j < lines.length - 1) {
          final nextStart = lines[j + 1].start;
          final gapStart = lines[j].start + lines[j].length;
          final gapDuration = nextStart - gapStart;
          if (gapDuration >= const Duration(seconds: 5)) {
            result.add(VttLine(gapStart, gapDuration, const []));
          }
        }
      }

      // 对唱：按歌手标签分左右声部（v1 左 / v2 右），无标签行继承上一个声部
      assignDuetAgents(result, duetSingerOf);

      return Vtt(result, LyricFormat.local, vtt);
    } catch (e, stack) {
      if (kDebugMode) print('VTT parse failed: $e\n$stack');
      return null;
    }
  }

  // 毫秒必须 3 位，小时段可选且位数不限（VTT 标准允许 MM:SS.mmm 或 hh:mm:ss.mmm），尾部可带 cue settings
  static final RegExp _cueTimingRe = RegExp(
    r'^(?:(\d+):)?(\d{1,2}):(\d{2})\.(\d{3})[ \t]+-->[ \t]+'
    r'(?:(\d+):)?(\d{1,2}):(\d{2})\.(\d{3})(?:[ \t].*)?$',
  );

  static Duration? _parseCueTime(RegExpMatch m, {required bool startSide}) {
    final off = startSide ? 0 : 4;
    final h = int.tryParse(m.group(off + 1) ?? '') ?? 0;
    final mm = int.tryParse(m.group(off + 2) ?? '');
    final s = int.tryParse(m.group(off + 3) ?? '');
    final ms = int.tryParse(m.group(off + 4) ?? '');
    if (mm == null || s == null || ms == null) return null;
    if (s > 59) return null;
    return Duration(hours: h, minutes: mm, seconds: s, milliseconds: ms);
  }

  static String _decodeEntities(String text) {
    // &amp; 最后解码，避免 &amp;lt; 等双重编码被过度展开为 <
    return text
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll(' ', ' ');
  }

  static final RegExp _tagRe = RegExp(r'<[^>]*>');

  static String _stripTagsAndEntities(String text) {
    // 先剥真实标签再解码实体，避免 &lt;i&gt; 等字面文本被当成标签误删
    return _decodeEntities(text.replaceAll(_tagRe, ''));
  }
}

class VttLine extends SyncLyricLine {
  VttLine(
    super.start,
    super.length,
    super.words, [
    super.translation,
    super.romanLyric,
    super.secondary,
  ]);
}
