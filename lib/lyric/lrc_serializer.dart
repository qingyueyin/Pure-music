import 'package:pure_music/lyric/lrc.dart';
import 'package:pure_music/lyric/lyric.dart';
import 'package:pure_music/lyric/lyric_tag_word_format.dart';

String serializeLyricToLrc(
  Lyric lyric, {
  required LyricTagWordFormat wordFormat,
  bool includeTranslation = true,
  bool includeRomanization = true,
}) {
  final output = _extractLrcMetadata(lyric.rawText);
  for (final line in lyric.lines) {
    // 对唱歌手标签不在正文里，写回时补到行首
    final label = line.secondary ?? '';
    if (line is LrcLine) {
      if (line.isMetadata || line.content.trim().isEmpty) continue;
      output.add('${_lrcTime(line.start)}$label${line.content}');
      _appendSupplementalLines(
        output,
        line,
        includeTranslation: includeTranslation,
        includeRomanization: includeRomanization,
      );
      continue;
    }
    if (line is SyncLyricLine) {
      final words = line.words
          .where((word) => word.content.isNotEmpty)
          .toList();
      if (words.isEmpty) {
        final content = line.content;
        if (content.isNotEmpty) {
          output.add('${_lrcTime(line.start)}$label$content');
        }
        _appendSupplementalLines(
          output,
          line,
          includeTranslation: includeTranslation,
          includeRomanization: includeRomanization,
        );
        continue;
      }
      final buffer = StringBuffer();
      if (wordFormat == LyricTagWordFormat.standard) {
        output.add('${_lrcTime(line.start)}$label${line.content}');
      } else {
        final enhanced = wordFormat == LyricTagWordFormat.enhanced;
        if (enhanced) {
          buffer.write(_lrcTime(line.start));
          buffer.write(label);
        }
        for (var i = 0; i < words.length; i++) {
          final word = words[i];
          buffer.write(_lrcTime(word.start, enhanced: enhanced));
          if (i == 0 && !enhanced) buffer.write(label);
          buffer.write(word.content);
        }
        output.add(buffer.toString());
      }
      _appendSupplementalLines(
        output,
        line,
        timestamp: wordFormat == LyricTagWordFormat.wordByWord
            ? words.first.start
            : line.start,
        includeTranslation: includeTranslation,
        includeRomanization: includeRomanization,
      );
      continue;
    }
    if (line is UnsyncLyricLine && line.content.trim().isNotEmpty) {
      output.add('${_lrcTime(line.start)}$label${line.content}');
      _appendSupplementalLines(
        output,
        line,
        includeTranslation: includeTranslation,
        includeRomanization: includeRomanization,
      );
    }
  }
  return output.join('\n');
}

void _appendSupplementalLines(
  List<String> output,
  LyricLine line, {
  Duration? timestamp,
  bool includeTranslation = true,
  bool includeRomanization = true,
}) {
  final timeTag = _lrcTime(timestamp ?? line.start);
  if (includeTranslation) {
    final translation = line.translation?.trim();
    if (translation != null && translation.isNotEmpty) {
      output.add('$timeTag$translation');
    }
  }
  if (includeRomanization) {
    final romanization = line.romanLyric?.trim();
    if (romanization != null && romanization.isNotEmpty) {
      output.add('$timeTag$romanization');
    }
  }
}

List<String> _extractLrcMetadata(String? rawText) {
  if (rawText == null || rawText.isEmpty) return [];
  final metadataPattern = RegExp(
    r'^\[(ar|ti|al|by|au|re|ve|length|language):[^\]\r\n]*\]$',
    caseSensitive: false,
  );
  final result = <String>[];
  for (final rawLine in rawText.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (metadataPattern.hasMatch(line) && !result.contains(line)) {
      result.add(line);
    }
  }
  return result;
}

String _lrcTime(Duration duration, {bool enhanced = false}) {
  final totalMs = duration.inMilliseconds < 0 ? 0 : duration.inMilliseconds;
  final minutes = totalMs ~/ 60000;
  final seconds = (totalMs % 60000) ~/ 1000;
  final milliseconds = totalMs % 1000;
  final time =
      '${minutes.toString().padLeft(2, '0')}:'
      '${seconds.toString().padLeft(2, '0')}.'
      '${milliseconds.toString().padLeft(3, '0')}';
  return enhanced ? '<$time>' : '[$time]';
}
