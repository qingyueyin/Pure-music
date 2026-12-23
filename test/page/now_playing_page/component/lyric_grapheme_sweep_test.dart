import 'package:flutter_test/flutter_test.dart';
import 'package:pure_music/page/now_playing_page/component/lyrics_line_painter.dart';

void main() {
  test('grapheme count keeps emoji, combining marks and ligatures whole', () {
    const samples = <String, int>{
      'a👨‍👩‍👧‍👦b': 3,
      'e\u0301': 1,
      '🇨🇳': 1,
      '👍🏽': 1,
      'ﬃ': 1,
      'oﬃce': 4,
      '你好': 2,
    };
    for (final entry in samples.entries) {
      expect(lyricGraphemeCount(entry.key), entry.value, reason: entry.key);
    }
  });

  test('karaoke sweep advances by grapheme clusters', () {
    const wordProgress = 0.5;
    const count = 3;
    final first = lyricCharWaveProgress(
      wordProgress: wordProgress,
      charIndex: 0,
      charCount: count,
    );
    final second = lyricCharWaveProgress(
      wordProgress: wordProgress,
      charIndex: 1,
      charCount: count,
    );
    final third = lyricCharWaveProgress(
      wordProgress: wordProgress,
      charIndex: 2,
      charCount: count,
    );
    expect(first, closeTo(0.6, 1e-9));
    expect(second, closeTo(0.5, 1e-9));
    expect(third, closeTo(0.4, 1e-9));
  });

  test('wrapped word reveal uses cluster index and placed count', () {
    expect(
      lyricWrappedWordReveal(
        wordProgress: 1.0,
        wordCharIndex: 0,
        segmentLength: 2,
        wordPlacedCount: 2,
      ),
      2.0,
    );
    expect(
      lyricWrappedWordReveal(
        wordProgress: 0.5,
        wordCharIndex: 0,
        segmentLength: 2,
        wordPlacedCount: 2,
      ),
      1.0,
    );
  });

  test('ligature counts as a Latin letter in sung units', () {
    expect(lyricSungUnitCount('oﬃce'), 1);
    expect(lyricSungUnitCount('ﬃ'), 1);
    expect(lyricSungUnitCount('你好'), 2);
  });
}
