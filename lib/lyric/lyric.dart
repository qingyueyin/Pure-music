enum LyricFormat { local, web, netease, baidu, qqmusic, manual, lrc }

class Lyric {
  final List<LyricLine> lines;
  final LyricFormat source;
  final String? rawText;
  final bool isDuet; // TTML 对唱标记：同时存在 v1 和 v2

  const Lyric(
    this.lines, [
    this.source = LyricFormat.local,
    this.rawText,
    this.isDuet = false,
  ]);

  static const Lyric empty = Lyric([]);

  bool get isEmpty => lines.isEmpty;
  bool get isNotEmpty => lines.isNotEmpty;

  bool get isWordByWord => lines.isNotEmpty && lines.first is SyncLyricLine;

  int get uniqueAgentCount {
    final agents = <String>{};
    for (final line in lines) {
      if (line.agent?.isNotEmpty == true) {
        agents.add(line.agent!);
      }
    }
    return agents.length;
  }
}

class LyricLine {
  final Duration start;
  Duration length;
  String? translation;
  String? romanLyric;
  String? secondary; // 对唱：歌手标签（如 "歌手1："）
  String? agent; // 对唱声部：v1 左 / v2 右
  bool isMetadata = false;

  LyricLine(this.start, this.length, [this.translation, this.secondary]) : romanLyric = null;
}

class BackgroundVocal {
  final String text;
  final List<SyncLyricWord> words;
  final Duration start;
  final Duration end;
  String? translation;
  String? romanLyric;

  BackgroundVocal({
    required this.text,
    required this.words,
    required this.start,
    required this.end,
    this.translation,
    this.romanLyric,
  });
}

class SyncLyricLine extends LyricLine {
  final List<SyncLyricWord> words;
  String? bgText;
  List<SyncLyricWord> bgWords = [];
  String? bgTranslation;
  Duration? bgStart;
  Duration? bgEnd;
  BackgroundVocal? bg;

  SyncLyricLine(
    super.start,
    super.length,
    this.words, [
    super.translation,
    String? romanLyric,
    super.secondary,
  ]) {
    this.romanLyric = romanLyric;
  }

  String get content => words.map((w) => w.content).join();
}

class RubyTag {
  final String text;
  final Duration start;
  final Duration length;

  RubyTag(this.text, this.start, this.length);
}

class SyncLyricWord {
  final Duration start;
  Duration length;
  String content;
  bool hasExplicitEnd;
  bool obscene;
  bool isMerged;
  int? emptyBeat; // amll:empty-beat 空拍标记
  List<RubyTag>? ruby; // tts:ruby 注音

  SyncLyricWord(
    this.start,
    this.length,
    this.content, {
    this.hasExplicitEnd = false,
  }) : obscene = false,
       isMerged = false,
       emptyBeat = null,
       ruby = null;
}

class LyricLineUpdate {
  final int primaryIndex;
  final List<int> activeIndices;
  final List<int> mainActiveIndices;
  final List<int> backgroundActiveIndices;
  final List<int> layoutIndices;
  final int? positionMs;
  final Lyric? sourceLyric;
  final int? generation;
  final bool usesAuthoredTiming;

  const LyricLineUpdate({
    required this.primaryIndex,
    List<int>? activeIndices,
    List<int>? mainActiveIndices,
    this.backgroundActiveIndices = const [],
    List<int>? layoutIndices,
    this.positionMs,
    this.sourceLyric,
    this.generation,
    this.usesAuthoredTiming = false,
  }) : activeIndices = activeIndices ?? mainActiveIndices ?? const [],
       mainActiveIndices = mainActiveIndices ?? activeIndices ?? const [],
       layoutIndices =
           layoutIndices ?? activeIndices ?? mainActiveIndices ?? const [];

  bool isActive(int lineIndex) => activeIndices.contains(lineIndex);
  bool isMainActive(int lineIndex) => mainActiveIndices.contains(lineIndex);
  bool isBackgroundActive(int lineIndex) =>
      backgroundActiveIndices.contains(lineIndex);
}

class UnsyncLyricLine extends LyricLine {
  String content;

  UnsyncLyricLine(
    Duration start,
    this.content, {
    Duration length = Duration.zero,
    String? translation,
    String? secondary,
  }) : super(start, length, translation, secondary);
}
