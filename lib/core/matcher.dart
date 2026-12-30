import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:pure_music/library/audio_library.dart';
import 'package:pure_music/services/online_lyric/models/lyric_entry.dart'
    hide LyricFormat;
import 'package:pure_music/lyric/lrc.dart';
import 'package:pure_music/lyric/lyric_format.dart';
import 'package:pure_music/lyric/lyric.dart';
import 'package:pure_music/lyric/lyric_source.dart';
import 'package:pure_music/lyric/krc.dart';
import 'package:pure_music/lyric/qrc.dart';
import 'package:pure_music/lyric/ttml.dart';
import 'package:pure_music/services/online_lyric/api/net_lyric_api.dart'
    as net_api;
import 'package:pure_music/core/log/app_log.dart';
import 'package:pure_music/lyric/lyric_stripper.dart';
import 'package:pure_music/lyric/exclude_data.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/core/lyric_match_scoring.dart';
import 'package:pure_music/services/online_lyric/api/lyric_request_scheduler.dart';

enum ResultSource { qq, kugou, ne, amll }

const int _lyricCacheMaxSize = 64;
const int lyricCacheByteLimit = 16 * 1024 * 1024;
const int _amllSearchLimit = 30;
const int _preferredSourceSearchLimit = 12;
const int _searchQueryLimit = 5;
const int _preferredQueryBatchSize = 2;
const int _preferredCandidateAttemptLimit = 5;
const int _preferredFallbackAttemptReserve = 1;
const Duration _preferredTotalTimeout = Duration(seconds: 15);
const Duration _preferredSearchTimeout = Duration(seconds: 6);
const Duration _preferredLyricTimeout = Duration(seconds: 5);
const Duration _amllPreferredLyricTimeout = Duration(seconds: 8);
const Duration _unifiedSearchTimeLimit = Duration(seconds: 17);
const Duration _onlineSourceFallbackTimeLimit = Duration(seconds: 24);
const Duration _preferredSourceBudget = Duration(seconds: 12);
final Map<String, (Future<Lyric?>, LyricRequestToken?)> _lyricFetchCache = {};
final _lyricResultCache = <String, ({Lyric lyric, int bytes})>{};
int _lyricCacheBytes = 0;

typedef LyricTrackKey = ({
  String path,
  String title,
  String artist,
  String? album,
  int duration,
});

LyricTrackKey lyricTrackKey(Audio audio) => (
  path: audio.path,
  title: audio.title,
  artist: audio.artist,
  album: audio.album,
  duration: audio.duration,
);

// 只保留已通过自动匹配的来源 ID，搜索过期且断网时仍能找到对应的正文。
final _verifiedMatches = <(ResultSource, LyricTrackKey), String>{};

void _rememberMatch(Audio audio, SongSearchResult result, Lyric lyric) {
  final id = _onlineResultKey(result);
  if (!identical(_lyricResultCache[id]?.lyric, lyric)) return;
  final key = (result.source, lyricTrackKey(audio));
  _verifiedMatches.remove(key);
  _verifiedMatches[key] = id;
  if (_verifiedMatches.length > _lyricCacheMaxSize) {
    _verifiedMatches.remove(_verifiedMatches.keys.first);
  }
}

void clearOnlineLyricCache() {
  LyricRequestScheduler.instance.cancelInteractive();
  net_api.clearLyricSearchCache();
  _lyricFetchCache.clear();
  _lyricResultCache.clear();
  _lyricCacheBytes = 0;
  _verifiedMatches.clear();
}

String _cacheKey({
  String? qqSongId,
  String? kugouSongHash,
  int? neSongId,
  String? amllTtmlFile,
}) {
  return qqSongId != null
      ? 'qq:$qqSongId'
      : kugouSongHash != null
      ? 'kg:$kugouSongHash'
      : neSongId != null
      ? 'ne:$neSongId'
      : amllTtmlFile != null
      ? 'amll:$amllTtmlFile'
      : '';
}

// 按 UTF-16 文本和行、逐字对象估算驻留体积，避免为计量再序列化一次。
int estimateLyricBytes(Lyric lyric) {
  int text(String? value) => (value?.length ?? 0) * 2;
  int words(List<SyncLyricWord> items) {
    var bytes = 0;
    for (final word in items) {
      bytes += 96 + text(word.content);
      for (final ruby in word.ruby ?? const <RubyTag>[]) {
        bytes += 48 + text(ruby.text);
      }
    }
    return bytes;
  }

  var bytes = text(lyric.rawText);
  for (final line in lyric.lines) {
    bytes +=
        128 +
        text(line.translation) +
        text(line.romanLyric) +
        text(line.secondary) +
        text(line.agent);
    if (line is UnsyncLyricLine) bytes += text(line.content);
    if (line is SyncLyricLine) {
      bytes +=
          words(line.words) +
          words(line.bgWords) +
          text(line.bgText) +
          text(line.bgTranslation);
      final bg = line.bg;
      if (bg != null) {
        bytes += text(bg.text) + text(bg.translation) + text(bg.romanLyric);
        if (!identical(bg.words, line.bgWords)) bytes += words(bg.words);
      }
    }
    if (bytes > lyricCacheByteLimit) break;
  }
  return bytes;
}

void _removeCachedLyric(String key) {
  final removed = _lyricResultCache.remove(key);
  if (removed == null) return;
  _lyricCacheBytes -= removed.bytes;
  _verifiedMatches.removeWhere((_, id) => id == key);
}

Lyric? _cachedLyric(String key) {
  final entry = _lyricResultCache.remove(key);
  if (entry == null) return null;
  _lyricResultCache[key] = entry;
  return entry.lyric;
}

void cacheLyric({
  String? qqSongId,
  String? kugouSongHash,
  int? neSongId,
  String? amllTtmlFile,
  required Lyric lyric,
}) {
  final key = _cacheKey(
    qqSongId: qqSongId,
    kugouSongHash: kugouSongHash,
    neSongId: neSongId,
    amllTtmlFile: amllTtmlFile,
  );
  if (key.isEmpty || lyric.isEmpty) return;
  final bytes = estimateLyricBytes(lyric) + key.length * 2;
  _removeCachedLyric(key);
  if (bytes > lyricCacheByteLimit) return;
  _lyricResultCache[key] = (lyric: lyric, bytes: bytes);
  _lyricCacheBytes += bytes;
  while (_lyricResultCache.length > _lyricCacheMaxSize ||
      _lyricCacheBytes > lyricCacheByteLimit) {
    _removeCachedLyric(_lyricResultCache.keys.first);
  }
}

Lyric? getCachedLyric({
  String? qqSongId,
  String? kugouSongHash,
  int? neSongId,
  String? amllTtmlFile,
}) {
  final key = _cacheKey(
    qqSongId: qqSongId,
    kugouSongHash: kugouSongHash,
    neSongId: neSongId,
    amllTtmlFile: amllTtmlFile,
  );
  return _cachedLyric(key);
}

Duration _remainingDuration(Duration budget, Stopwatch stopwatch) {
  final remaining = budget - stopwatch.elapsed;
  return remaining.compareTo(Duration.zero) > 0 ? remaining : Duration.zero;
}

Duration _shorterDuration(Duration left, Duration right) {
  return left.compareTo(right) < 0 ? left : right;
}

Duration _candidateLyricTimeoutFor(ResultSource source) {
  return source == ResultSource.amll
      ? _amllPreferredLyricTimeout
      : _preferredLyricTimeout;
}

Future<({Lyric? lyric, int attempts})> _loadFirstValidLyric(
  Audio audio,
  Iterable<SongSearchResult> candidates, {
  required Future<Lyric?> Function(SongSearchResult result, Duration timeout)
  loadLyric,
  required void Function(SongSearchResult result)? onHit,
  required Stopwatch stopwatch,
  required Duration timeLimit,
  int maxCandidates = _preferredCandidateAttemptLimit,
  int batchSize = 2,
  bool sortCandidates = true,
  Duration candidateTimeout = _preferredLyricTimeout,
}) async {
  final ranked = candidates.toList();
  if (sortCandidates) {
    ranked.sort((a, b) => _compareMatchCandidates(audio, a, b));
  }
  final candidateLimit = min(maxCandidates, ranked.length);
  var attempts = 0;

  Future<Lyric?> tryCandidate(
    SongSearchResult candidate,
    Duration timeout,
  ) async {
    try {
      final lyric = await loadLyric(candidate, timeout).timeout(timeout);
      if (lyric == null || lyric.lines.isEmpty) return null;
      candidate.lyricType = lyric.isWordByWord ? '逐字' : '逐行';
      return lyric;
    } catch (error, trace) {
      log.onlineLyric.warn(
        'legacy',
        'Preferred lyric validation failed: ${error.runtimeType}',
        stackTrace: trace,
      );
      return null;
    }
  }

  for (var offset = 0; offset < candidateLimit; offset += batchSize) {
    final end = min(offset + batchSize, candidateLimit);
    final pending = <Future<Lyric?>>[];
    for (var i = offset; i < end; i++) {
      // 首选快速命中就省掉备用请求，慢时仍并行，按排名取第一个成功结果。
      if (pending.isNotEmpty) {
        final first = await pending.first.timeout(
          const Duration(milliseconds: 250),
          onTimeout: () => null,
        );
        if (first != null) break;
      }
      final remaining = _remainingDuration(timeLimit, stopwatch);
      if (remaining == Duration.zero ||
          currentLyricRequestToken?.isCancelled == true) {
        break;
      }
      pending.add(
        tryCandidate(ranked[i], _shorterDuration(remaining, candidateTimeout)),
      );
      attempts++;
    }

    for (final (index, request) in pending.indexed) {
      final lyric = await request;
      if (lyric == null) continue;
      onHit?.call(ranked[offset + index]);
      return (lyric: lyric, attempts: attempts);
    }
  }

  return (lyric: null, attempts: attempts);
}

Future<Lyric?> _preferredLoadOnce(
  SongSearchResult candidate,
  Duration timeout, {
  required Set<String> attempted,
  required Future<Lyric?> Function(SongSearchResult result)? loadLyric,
  required Future<Lyric?> Function(SongSearchResult result, Duration timeout)?
  loadLyricWithTimeout,
}) async {
  final key = _onlineResultKey(candidate);
  if (!attempted.add(key)) return null;
  return loadLyricWithTimeout != null
      ? loadLyricWithTimeout(candidate, timeout)
      : loadLyric != null
      ? loadLyric(candidate)
      : _loadOnlineLyricResult(candidate, timeout: timeout);
}

Future<List<SongSearchResult>?> _searchPreferredQuery(
  String query,
  Audio audio,
  ResultSource source,
  Duration searchTimeout, {
  required Future<List<SongSearchResult>> Function(
    String query,
    Audio audio,
    ResultSource source,
  )?
  search,
  required Future<List<SongSearchResult>> Function(
    String query,
    Audio audio,
    ResultSource source,
    Duration timeout,
  )?
  searchWithTimeout,
}) async {
  try {
    if (searchWithTimeout != null) {
      return await searchWithTimeout(query, audio, source, searchTimeout);
    }
    if (search != null) {
      return await search(query, audio, source).timeout(searchTimeout);
    }
    return await _searchPreferredSource(query, audio, source, searchTimeout);
  } catch (error, trace) {
    log.onlineLyric.warn(
      'legacy',
      '[preferred] query failed: ${error.runtimeType}',
      stackTrace: trace,
    );
    return null;
  }
}

void _classifyPreferredResults(
  Audio audio,
  Iterable<SongSearchResult> results, {
  required Set<String> seen,
  required List<SongSearchResult> exactCandidates,
  required List<SongSearchResult> manualFallbacks,
  required List<SongSearchResult> matchFallbacks,
}) {
  final fromFileName = _untaggedFileNameParts(audio) != null;
  for (final result in results) {
    if (!seen.add(_onlineResultKey(result))) continue;
    if (manualFallbacks.length < _preferredCandidateAttemptLimit) {
      manualFallbacks.add(result);
    }
    final quality = _matchTitleQuality(audio, result.title);
    if (quality == 0 || !_isCompatibleAggregateMatch(audio, result)) continue;
    // 文件名仅匹配歌名和时长时，先搜完其他片段，再考虑同名候选。
    if (quality == 2 &&
        (!fromFileName || _matchArtistQuality(audio, result.artists) == 2)) {
      exactCandidates.add(result);
    } else {
      matchFallbacks.add(result);
    }
  }
}

/// 搜索指定源并返回最佳匹配的歌词
Future<Lyric?> _preferredLyricBody(
  Audio audio,
  ResultSource source, {
  required List<String> searchQueries,
  required Future<List<SongSearchResult>> Function(
    String query,
    Audio audio,
    ResultSource source,
  )?
  search,
  required Future<List<SongSearchResult>> Function(
    String query,
    Audio audio,
    ResultSource source,
    Duration timeout,
  )?
  searchWithTimeout,
  required Future<Lyric?> Function(SongSearchResult result)? loadLyric,
  required Future<Lyric?> Function(SongSearchResult result, Duration timeout)?
  loadLyricWithTimeout,
  required Duration timeLimit,
  required bool allowUnmatchedFirstResult,
  required void Function(SongSearchResult result)? onHit,
}) async {
  if (timeLimit.compareTo(Duration.zero) <= 0) return null;
  final stopwatch = Stopwatch()..start();
  final seen = <String>{};
  final attempted = <String>{};
  final manualFallbacks = <SongSearchResult>[];
  final matchFallbacks = <SongSearchResult>[];
  var attemptsRemaining = _preferredCandidateAttemptLimit;
  Future<Lyric?> loadOnce(SongSearchResult candidate, Duration timeout) {
    return _preferredLoadOnce(
      candidate,
      timeout,
      attempted: attempted,
      loadLyric: loadLyric,
      loadLyricWithTimeout: loadLyricWithTimeout,
    );
  }

  final exact = await _preferredExactFromBatches(
    audio: audio,
    source: source,
    searchQueries: searchQueries,
    timeLimit: timeLimit,
    stopwatch: stopwatch,
    seen: seen,
    manualFallbacks: manualFallbacks,
    matchFallbacks: matchFallbacks,
    attemptsRemaining: attemptsRemaining,
    loadOnce: loadOnce,
    onHit: onHit,
    search: search,
    searchWithTimeout: searchWithTimeout,
  );
  if (exact.lyric != null) return exact.lyric;
  return _preferredFallbackLyrics(
    audio: audio,
    source: source,
    timeLimit: timeLimit,
    stopwatch: stopwatch,
    matchFallbacks: matchFallbacks,
    manualFallbacks: manualFallbacks,
    attemptsRemaining: exact.attemptsRemaining,
    allowUnmatchedFirstResult: allowUnmatchedFirstResult,
    loadOnce: loadOnce,
    onHit: onHit,
  );
}

Future<({Lyric? lyric, int attemptsRemaining})> _preferredExactFromBatches({
  required Audio audio,
  required ResultSource source,
  required List<String> searchQueries,
  required Duration timeLimit,
  required Stopwatch stopwatch,
  required Set<String> seen,
  required List<SongSearchResult> manualFallbacks,
  required List<SongSearchResult> matchFallbacks,
  required int attemptsRemaining,
  required Future<Lyric?> Function(SongSearchResult candidate, Duration timeout)
  loadOnce,
  required void Function(SongSearchResult result)? onHit,
  required Future<List<SongSearchResult>> Function(
    String query,
    Audio audio,
    ResultSource source,
  )?
  search,
  required Future<List<SongSearchResult>> Function(
    String query,
    Audio audio,
    ResultSource source,
    Duration timeout,
  )?
  searchWithTimeout,
}) async {
  for (
    var offset = 0;
    offset < searchQueries.length && attemptsRemaining > 0;
    offset += _preferredQueryBatchSize
  ) {
    final remaining = _remainingDuration(timeLimit, stopwatch);
    if (remaining == Duration.zero) break;
    final end = min(offset + _preferredQueryBatchSize, searchQueries.length);
    final queryBatch = searchQueries.sublist(offset, end);
    final searchTimeout = _shorterDuration(remaining, _preferredSearchTimeout);
    final resultGroups = await Future.wait(
      queryBatch.map(
        (query) => _searchPreferredQuery(
          query,
          audio,
          source,
          searchTimeout,
          search: search,
          searchWithTimeout: searchWithTimeout,
        ),
      ),
    );
    if (currentLyricRequestToken?.isCancelled == true) break;
    final matchKey = (source, lyricTrackKey(audio));
    if (resultGroups.every((items) => items == null)) {
      final id = _verifiedMatches[matchKey];
      final lyric = id == null ? null : _cachedLyric(id);
      if (lyric != null) {
        return (lyric: lyric, attemptsRemaining: attemptsRemaining);
      }
      continue;
    }
    _verifiedMatches.remove(matchKey);
    final exactCandidates = <SongSearchResult>[];
    _classifyPreferredResults(
      audio,
      resultGroups.whereType<List<SongSearchResult>>().expand((items) => items),
      seen: seen,
      exactCandidates: exactCandidates,
      manualFallbacks: manualFallbacks,
      matchFallbacks: matchFallbacks,
    );
    final loaded = await _loadFirstValidLyric(
      audio,
      exactCandidates,
      loadLyric: loadOnce,
      onHit: onHit,
      stopwatch: stopwatch,
      timeLimit: timeLimit,
      maxCandidates: matchFallbacks.isEmpty
          ? attemptsRemaining
          : max(0, attemptsRemaining - _preferredFallbackAttemptReserve),
      candidateTimeout: _candidateLyricTimeoutFor(source),
    );
    attemptsRemaining -= loaded.attempts;
    if (loaded.lyric != null) {
      log.onlineLyric.info('legacy', '[preferred] exact match from $source');
      return (lyric: loaded.lyric, attemptsRemaining: attemptsRemaining);
    }
  }
  return (lyric: null, attemptsRemaining: attemptsRemaining);
}

Future<Lyric?> _preferredFallbackLyrics({
  required Audio audio,
  required ResultSource source,
  required Duration timeLimit,
  required Stopwatch stopwatch,
  required List<SongSearchResult> matchFallbacks,
  required List<SongSearchResult> manualFallbacks,
  required int attemptsRemaining,
  required bool allowUnmatchedFirstResult,
  required Future<Lyric?> Function(SongSearchResult candidate, Duration timeout)
  loadOnce,
  required void Function(SongSearchResult result)? onHit,
}) async {
  final loadedFallback = await _loadFirstValidLyric(
    audio,
    matchFallbacks,
    loadLyric: loadOnce,
    onHit: onHit,
    stopwatch: stopwatch,
    timeLimit: timeLimit,
    maxCandidates: attemptsRemaining,
    candidateTimeout: _candidateLyricTimeoutFor(source),
  );
  if (loadedFallback.lyric != null) {
    log.onlineLyric.info('legacy', '[preferred] fallback match from $source');
    return loadedFallback.lyric;
  }
  if (allowUnmatchedFirstResult) {
    final loadedManualFallback = await _loadFirstValidLyric(
      audio,
      manualFallbacks,
      loadLyric: loadOnce,
      onHit: onHit,
      stopwatch: stopwatch,
      timeLimit: timeLimit,
      maxCandidates: manualFallbacks.length,
      batchSize: 1,
      sortCandidates: false,
      candidateTimeout: _candidateLyricTimeoutFor(source),
    );
    if (loadedManualFallback.lyric != null) {
      log.onlineLyric.info(
        'legacy',
        '[preferred] manual first-result fallback from $source',
      );
      return loadedManualFallback.lyric;
    }
  }
  log.onlineLyric.info('legacy', '[preferred] no usable results from $source');
  return null;
}

Future<Lyric?> getLyricFromPreferredSource(
  Audio audio,
  ResultSource source, {
  Future<List<SongSearchResult>> Function(
    String query,
    Audio audio,
    ResultSource source,
  )?
  search,
  Future<List<SongSearchResult>> Function(
    String query,
    Audio audio,
    ResultSource source,
    Duration timeout,
  )?
  searchWithTimeout,
  Future<Lyric?> Function(SongSearchResult result)? loadLyric,
  Future<Lyric?> Function(SongSearchResult result, Duration timeout)?
  loadLyricWithTimeout,
  Duration timeLimit = _preferredTotalTimeout,
  bool allowUnmatchedFirstResult = false,
  void Function(SongSearchResult result)? onHit,
}) async {
  final searchQueries = buildOnlineLyricSearchQueries(audio);
  if (searchQueries.isEmpty) {
    log.onlineLyric.warn('legacy', '[preferred] no valid search queries');
    return null;
  }
  log.onlineLyric.info('legacy', '[preferred] searching from $source');
  try {
    return await _preferredLyricBody(
      audio,
      source,
      searchQueries: searchQueries,
      search: search,
      searchWithTimeout: searchWithTimeout,
      loadLyric: loadLyric,
      loadLyricWithTimeout: loadLyricWithTimeout,
      timeLimit: timeLimit,
      allowUnmatchedFirstResult: allowUnmatchedFirstResult,
      onHit: onHit,
    );
  } catch (e) {
    log.onlineLyric.error(
      'legacy',
      '[preferred] $source search failed: ${e.runtimeType}',
    );
    return null;
  }
}

typedef OnlineSourceLyricLoader =
    Future<Lyric?> Function(ResultSource source, Duration timeLimit);

/// 按首选源和固定顺序串行搜索，返回实际命中的来源。

Future<({Lyric lyric, ResultSource source, SongSearchResult? result})?>
_lyricFromSource(
  Audio audio,
  ResultSource source,
  Duration sourceBudget,
  OnlineSourceLyricLoader? loadSource,
) async {
  SongSearchResult? hitResult;
  try {
    final lyric =
        await (loadSource?.call(source, sourceBudget) ??
                getLyricFromPreferredSource(
                  audio,
                  source,
                  timeLimit: sourceBudget,
                  allowUnmatchedFirstResult: false,
                  onHit: (result) => hitResult ??= result,
                ))
            .timeout(sourceBudget);
    if (lyric != null && lyric.lines.isNotEmpty) {
      if (currentLyricRequestToken?.isCancelled == true) return null;
      final hit = hitResult;
      if (hit != null) _rememberMatch(audio, hit, lyric);
      log.onlineLyric.info('legacy', '[fallback] lyric found from $source');
      return (lyric: lyric, source: source, result: hitResult);
    }
  } catch (error, trace) {
    log.onlineLyric.warn(
      'legacy',
      '[fallback] source $source failed: ${error.runtimeType}',
      stackTrace: trace,
    );
  }
  return null;
}

Duration _sourceFallbackBudget({
  required ResultSource source,
  required bool isPreferred,
  required int sourcesRemaining,
  required Duration remaining,
}) {
  if (source == ResultSource.amll) {
    return _shorterDuration(remaining, const Duration(seconds: 8));
  }
  if (isPreferred) {
    return _shorterDuration(remaining, _preferredSourceBudget);
  }
  return Duration(microseconds: remaining.inMicroseconds ~/ sourcesRemaining);
}

Future<({Lyric lyric, ResultSource source, SongSearchResult? result})?>
getLyricWithSourceFallback(
  Audio audio,
  List<ResultSource> sources, {
  OnlineSourceLyricLoader? loadSource,
  Duration timeLimit = _onlineSourceFallbackTimeLimit,
  Duration hedgeDelay = const Duration(milliseconds: 1500),
}) async {
  if (timeLimit.compareTo(Duration.zero) <= 0 || sources.isEmpty) return null;
  final stopwatch = Stopwatch()..start();
  // 前一个源迟迟没结果时，提前并行启动下一个源，避免一个死源拖住整段等待
  const maxConcurrent = 2;

  final completer =
      Completer<({Lyric lyric, ResultSource source, SongSearchResult? result})?>();
  var nextIndex = 0;
  var running = 0;
  Timer? hedgeTimer;
  Timer? limitTimer;

  void finish(({Lyric lyric, ResultSource source, SongSearchResult? result})? result) {
    if (completer.isCompleted) return;
    hedgeTimer?.cancel();
    limitTimer?.cancel();
    completer.complete(result);
  }

  late void Function() scheduleHedge;
  late void Function() startNext;
  late Future<void> Function(int index) runSource;

  startNext = () {
    if (completer.isCompleted || running >= maxConcurrent) return;
    if (nextIndex >= sources.length) return;
    final index = nextIndex++;
    unawaited(runSource(index));
  };

  runSource = (index) async {
    running++;
    ({Lyric lyric, ResultSource source, SongSearchResult? result})? found;
    try {
      final remaining = _remainingDuration(timeLimit, stopwatch);
      if (remaining > Duration.zero) {
        final budget = _sourceFallbackBudget(
          source: sources[index],
          isPreferred: index == 0,
          sourcesRemaining: sources.length - index,
          remaining: remaining,
        );
        if (budget > Duration.zero) {
          found = await _lyricFromSource(
            audio,
            sources[index],
            budget,
            loadSource,
          );
        }
      }
    } catch (_) {
      found = null;
    } finally {
      running--;
      if (currentLyricRequestToken?.isCancelled == true) finish(null);
      if (!completer.isCompleted) {
        log.onlineLyric.info(
          'legacy',
          '[fallback] ${sources[index]} ${found == null ? 'miss' : 'hit'} '
          '${stopwatch.elapsedMilliseconds}ms',
        );
        if (found != null) {
          finish(found);
        } else {
          startNext();
          scheduleHedge();
          if (running == 0 && nextIndex >= sources.length) finish(null);
        }
      }
    }
  };

  scheduleHedge = () {
    hedgeTimer?.cancel();
    if (completer.isCompleted || nextIndex >= sources.length) return;
    hedgeTimer = Timer(hedgeDelay, () {
      startNext();
      scheduleHedge();
    });
  };

  limitTimer = Timer(timeLimit, () => finish(null));

  startNext();
  scheduleHedge();

  final result = await completer.future;
  if (result == null) {
    log.onlineLyric.info('legacy', '[fallback] no usable online lyric');
  }
  return result;
}

Future<List<SongSearchResult>?> _searchPreferredSource(
  String query,
  Audio audio,
  ResultSource source,
  Duration timeout,
) {
  final seconds = max(1, timeout.inSeconds);
  return switch (source) {
    ResultSource.qq => _searchQQWithTimeout(
      query,
      audio,
      seconds,
      _preferredSourceSearchLimit,
      timeout: timeout,
    ),
    ResultSource.kugou => _searchKugouWithTimeout(
      query,
      audio,
      seconds,
      _preferredSourceSearchLimit,
      timeout: timeout,
    ),
    ResultSource.ne => _searchNEWithTimeout(
      query,
      audio,
      seconds,
      _preferredSourceSearchLimit,
      timeout: timeout,
    ),
    ResultSource.amll => _searchAMLLWithTimeout(
      query,
      audio,
      seconds,
      _amllSearchLimit,
    ),
  };
}

Future<Lyric?> getOnlineLyric({
  String? qqSongId,
  String? kugouSongHash,
  int? neSongId,
  String? amllTtmlFile,
  String? title,
  String? album,
  String? artist,
  int? durationSec,
  Duration? timeout,
}) {
  final cached = getCachedLyric(
    qqSongId: qqSongId,
    kugouSongHash: kugouSongHash,
    neSongId: neSongId,
    amllTtmlFile: amllTtmlFile,
  );
  if (cached != null) {
    log.onlineLyric.debug('legacy', '[getOnlineLyric] cache hit');
    return Future.value(cached);
  }

  final key = _cacheKey(
    qqSongId: qqSongId,
    kugouSongHash: kugouSongHash,
    neSongId: neSongId,
    amllTtmlFile: amllTtmlFile,
  );

  if (key.isNotEmpty && _lyricFetchCache.containsKey(key)) {
    final entry = _lyricFetchCache[key]!;
    if (entry.$2?.isCancelled != true) {
      log.onlineLyric.debug('legacy', '[getOnlineLyric] request dedup');
      return entry.$1;
    }
    _lyricFetchCache.remove(key);
  }

  final future = _fetchLyricInternal(
    qqSongId: qqSongId,
    kugouSongHash: kugouSongHash,
    neSongId: neSongId,
    amllTtmlFile: amllTtmlFile,
    title: title,
    album: album,
    artist: artist,
    durationSec: durationSec,
    timeout: timeout,
  );

  if (key.isEmpty) return future;
  final token = currentLyricRequestToken;
  late final Future<Lyric?> request;
  request = future
      .then((lyric) {
        if (identical(_lyricFetchCache[key]?.$1, request) &&
            token?.isCancelled != true &&
            lyric != null) {
          cacheLyric(
            qqSongId: qqSongId,
            kugouSongHash: kugouSongHash,
            neSongId: neSongId,
            amllTtmlFile: amllTtmlFile,
            lyric: lyric,
          );
        }
        return lyric;
      })
      .whenComplete(() {
        if (identical(_lyricFetchCache[key]?.$1, request)) {
          _lyricFetchCache.remove(key);
        }
      });
  _lyricFetchCache[key] = (request, token);
  return request;
}

Future<Lyric?> _fetchLyricInternal({
  String? qqSongId,
  String? kugouSongHash,
  int? neSongId,
  String? amllTtmlFile,
  String? title,
  String? album,
  String? artist,
  int? durationSec,
  Duration? timeout,
}) async {
  final futures = <Future<Lyric?>>[];

  if (qqSongId != null) {
    futures.add(
      _getQQSyncLyric(
        qqSongId,
        title: title,
        album: album,
        artist: artist,
        durationSec: durationSec,
        timeout: timeout,
      ),
    );
  }

  if (neSongId != null) {
    futures.add(_getNeSyncLyric(neSongId, timeout: timeout));
  }

  if (kugouSongHash != null) {
    futures.add(_getKugouSyncLyric(kugouSongHash, timeout: timeout));
  }

  if (amllTtmlFile != null) {
    futures.add(_getAmllTtmlLyric(amllTtmlFile, timeout: timeout));
  }

  if (futures.isEmpty) return null;

  // Run all sources in parallel, each with error isolation
  final wrapped = futures.map(
    (f) => f.catchError((Object e) {
      log.onlineLyric.error('legacy', 'Source failed: ${e.runtimeType}');
      return null;
    }),
  );

  final results = await Future.wait(wrapped);

  // First non-empty lyric wins
  for (final lyric in results) {
    if (lyric != null && lyric.lines.isNotEmpty) {
      log.onlineLyric.info(
        'legacy',
        '[getOnlineLyric] winner: lines=${lyric.lines.length} type=${lyric.lines.first.runtimeType}',
      );
      log.onlineLyric.debug(
        'legacy',
        '[getOnlineLyric] success: ${lyric.lines.length} lines',
      );
      return lyric;
    }
  }

  log.onlineLyric.debug(
    'legacy',
    '[getOnlineLyric] all sources returned null or empty',
  );
  return null;
}

void clearLyricCaches() {
  clearOnlineLyricCache();
}

String _stripTrailingFeaturedArtists(String title) {
  return title
      .replaceAll(
        RegExp(
          r'\s*[\(\[（【]\s*(?:feat(?:uring)?|ft)\.?\s+[^)\]）】]*[\)\]）】]\s*$',
          caseSensitive: false,
        ),
        '',
      )
      .replaceAll(
        RegExp(r'\s+(?:feat(?:uring)?|ft)\.?\s*.*$', caseSensitive: false),
        '',
      )
      .trim();
}

bool _containsVersionQualifier(String value) {
  return RegExp(
    r'\b(?:acoustic|live|remix|explicit|deluxe|edit|version|mix|radio|single|demo|bonus|track|album|studio|remaster(?:ed|ing)?|instrumental|karaoke|cover|ver\.?)\b|现场|現場|现场版|現場版|演唱会|演唱會|音乐节|音樂節|混音|重混|伴奏|纯音乐|純音樂|翻唱|ライブ|リミックス|アコースティック|インスト(?:ゥルメンタル)?|弾き語り|라이브|리믹스|버전',
    caseSensitive: false,
  ).hasMatch(value);
}

bool _containsUnsafeVersionQualifier(String value) {
  return RegExp(
    r'\b(?:acoustic|remix|mix|demo|instrumental|karaoke|cover)\b|混音|重混|伴奏|纯音乐|純音樂|翻唱|リミックス|アコースティック|インスト(?:ゥルメンタル)?|弾き語り|리믹스',
    caseSensitive: false,
  ).hasMatch(value);
}

bool _containsCompatibleVersionQualifier(String value) {
  if (_containsUnsafeVersionQualifier(value)) return false;
  return RegExp(
    r'\b(?:live|explicit|deluxe|edit|version|radio|single|bonus|track|album|studio|remaster(?:ed|ing)?|ver\.?)\b|现场|現場|现场版|現場版|演唱会|演唱會|音乐节|音樂節|ライブ|라이브|버전',
    caseSensitive: false,
  ).hasMatch(value);
}

String? _titleLanguageGroup(String value) {
  if (RegExp(r'[\u3040-\u30ff]').hasMatch(value)) return 'ja';
  if (RegExp(r'[\uac00-\ud7af]').hasMatch(value)) return 'ko';

  final hasHan = RegExp(r'[\u3400-\u9fff]').hasMatch(value);
  final hasLatin = RegExp(r'[A-Za-z]').hasMatch(value);
  if (hasHan && !hasLatin) return 'han';
  if (hasLatin && !hasHan) return 'latin';
  return null;
}

String _stripTrailingLocalizedTranslation(String title) {
  final match = RegExp(
    r'^(.*?)\s*[\(\[（【]([^)\]）】]+)[\)\]）】]\s*$',
  ).firstMatch(title);
  if (match == null) return title.trim();

  final base = match.group(1)!.trim();
  final suffix = match.group(2)!.trim();
  if (base.isEmpty || suffix.isEmpty || _containsVersionQualifier(suffix)) {
    return title.trim();
  }

  final baseLanguage = _titleLanguageGroup(base);
  final suffixLanguage = _titleLanguageGroup(suffix);
  if (baseLanguage != null &&
      suffixLanguage != null &&
      baseLanguage != suffixLanguage) {
    return base;
  }
  return title.trim();
}

String _stripNonVersionTitleSuffixes(String title) {
  return _stripTrailingFeaturedArtists(
    _stripTrailingLocalizedTranslation(title),
  );
}

String _stripTrailingCompatibleVersionQualifiers(String title) {
  var result = title.trim();
  while (result.isNotEmpty) {
    final bracketed = RegExp(
      r'^(.*?)\s*[\(\[（【]([^\)\]）】]+)[\)\]）】]\s*$',
    ).firstMatch(result);
    if (bracketed != null &&
        _containsCompatibleVersionQualifier(bracketed.group(2) ?? '')) {
      result = (bracketed.group(1) ?? '').trim();
      continue;
    }

    final separated = RegExp(r'^(.*)\s*[-‐‑‒–—―]\s*(.+)$').firstMatch(result);
    if (separated != null &&
        _containsCompatibleVersionQualifier(separated.group(2) ?? '')) {
      result = (separated.group(1) ?? '').trim();
      continue;
    }

    final trailing = RegExp(
      r'^(.*?)(现场版|現場版|演唱会|演唱會|音乐节|音樂節|ライブ|라이브|버전)$',
      caseSensitive: false,
    ).firstMatch(result);
    if (trailing != null) {
      result = (trailing.group(1) ?? '').trim();
      continue;
    }
    break;
  }
  return result;
}

String _normalizeExactMatchText(String value) {
  return _stripNonVersionTitleSuffixes(value.toLowerCase()).replaceAll(
    RegExp(
      r'''[-‐‑‒–—―\s_/\\|,，、.&＆+＋·・:：;；!！?？'"“”‘’`~～^()（）\[\]【】{}《》〈〉「」『』]+''',
    ),
    '',
  );
}

Set<String> _normalizedArtistParts(String value) {
  final separated = value
      .replaceAll(
        RegExp(r'\s+(?:feat(?:uring)?|ft|with)\.?\s*', caseSensitive: false),
        ';',
      )
      .replaceAll(RegExp(r'\s+[x×]\s+', caseSensitive: false), ';');
  return separated
      .split(RegExp(r'[、,，/&＆;；|()（）\[\]【】]+'))
      .map(_normalizeArtistMatchText)
      .where((part) => part.isNotEmpty && part != 'unknown')
      .toSet();
}

String _normalizeArtistMatchText(String value) {
  final name = value.trim().replaceFirst(
    RegExp(r'^the\s+', caseSensitive: false),
    '',
  );
  final exact = _normalizeExactMatchText(name);
  final normalized = normalizeLyricMatchText(exact);
  return normalized.isEmpty ? exact : normalized;
}

int _titleMatchQuality(String audioTitle, String resultTitle) {
  final normalizedAudio = _normalizeExactMatchText(audioTitle);
  final normalizedResult = _normalizeExactMatchText(resultTitle);
  if (normalizedAudio.isEmpty || normalizedResult.isEmpty) return 0;
  if (normalizedAudio == normalizedResult) return 2;

  final baseAudio = _normalizeExactMatchText(
    _stripTrailingCompatibleVersionQualifiers(audioTitle),
  );
  final baseResult = _normalizeExactMatchText(
    _stripTrailingCompatibleVersionQualifiers(resultTitle),
  );
  return baseAudio.isNotEmpty && baseAudio == baseResult ? 1 : 0;
}

int _artistMatchQuality(String audioArtist, String resultArtists) {
  final audioParts = _normalizedArtistParts(audioArtist);
  final resultParts = _normalizedArtistParts(resultArtists);
  if (audioParts.isEmpty || resultParts.isEmpty) return 1;
  if (resultParts.any(audioParts.contains)) return 2;
  return 0;
}

/// 无标签文件用文件名拆出的片段做匹配依据；标签可用时返回 null 走标签匹配
///
/// 未写标签时 Rust 端把文件名（含扩展名）当标题、歌手填 UNKNOWN，
/// 所以标题等于文件名或等于去扩展名的文件名也算无标签。
List<String>? _untaggedFileNameParts(Audio audio) {
  final fileName = audio.path.split(RegExp(r'[/\\]')).last;
  final stem = fileName.replaceAll(RegExp(r'\.[^.]+$'), '');
  final rawTitle = audio.title.trim();
  final looksUntagged =
      rawTitle.isEmpty ||
      rawTitle.toUpperCase() == 'UNKNOWN' ||
      rawTitle == fileName ||
      rawTitle == stem;
  if (!looksUntagged) return null;
  final parts = stem
      .split(RegExp(r'\s*[-–—－_|｜]\s*'))
      .map(_cleanForSearch)
      .where((part) => part.isNotEmpty && !RegExp(r'^[0-9 ]+$').hasMatch(part))
      .toList(growable: false);
  return parts.isEmpty ? null : parts;
}

List<String> _matchTitleParts(Audio audio) {
  return _untaggedFileNameParts(audio) ?? [audio.title];
}

List<String> _matchArtistParts(Audio audio) {
  final parts = _untaggedFileNameParts(audio);
  if (parts == null) return [audio.artist];
  final tagged = audio.artist.trim();
  if (tagged.isEmpty || tagged.toUpperCase() == 'UNKNOWN') return parts;
  return [...parts, tagged];
}

int _matchTitleQuality(Audio audio, String resultTitle) {
  return _matchTitleParts(
    audio,
  ).map((part) => _titleMatchQuality(part, resultTitle)).reduce(max);
}

int _matchArtistQuality(Audio audio, String resultArtists) {
  return _matchArtistParts(
    audio,
  ).map((part) => _artistMatchQuality(part, resultArtists)).reduce(max);
}

bool _isVersionDurationCompatible(Audio audio, SongSearchResult result) {
  final resultDuration = result.duration;
  if (audio.duration <= 0 || resultDuration == null || resultDuration <= 0) {
    return true;
  }
  final difference = (resultDuration - audio.duration).abs();
  final allowedDifference = max(12, (audio.duration * 0.1).round());
  return difference <= allowedDifference;
}

bool _isCompatibleAggregateMatch(Audio audio, SongSearchResult result) {
  final untaggedParts = _untaggedFileNameParts(audio);
  // 有歌手标签时优先用标签，避免同名、时长相近的其他歌手被自动选中。
  if (_artistMatchQuality(audio.artist, result.artists) == 0) return false;
  if (untaggedParts != null) {
    final titleQuality = _matchTitleQuality(audio, result.title);
    if (titleQuality == 0) return false;
    final artistQuality = _matchArtistQuality(audio, result.artists);
    if (titleQuality == 2 && artistQuality == 2) return true;
    if (artistQuality != 2) {
      if (untaggedParts.length > 1 && artistQuality == 0) return false;
      return titleQuality == 2 && _durationMatchQuality(audio, result) >= 3;
    }
    return _isVersionDurationCompatible(audio, result);
  }

  final titleQuality = _titleMatchQuality(audio.title, result.title);
  if (_normalizeExactMatchText(audio.title).isEmpty || titleQuality == 0) {
    return false;
  }

  if (titleQuality == 1 && !_isVersionDurationCompatible(audio, result)) {
    return false;
  }
  final match = _scoreMatch(audio, result);
  if (match.isReliable) return true;

  // 歌手缺失时仍允许精确标题和高度一致的时长兜底。
  return titleQuality == 2 && _durationMatchQuality(audio, result) >= 3;
}

String _onlineResultKey(SongSearchResult result) {
  final sourceKey = _cacheKey(
    qqSongId: result.qqSongId,
    kugouSongHash: result.kugouSongHash,
    neSongId: result.neSongId,
    amllTtmlFile: result.amllTtmlFile,
  );
  return sourceKey.isNotEmpty
      ? sourceKey
      : '${result.source}:${result.title}:${result.artists}:${result.album}';
}

int _compareMatchCandidates(
  Audio audio,
  SongSearchResult a,
  SongSearchResult b,
) {
  final titleQualityComparison = _matchTitleQuality(
    audio,
    b.title,
  ).compareTo(_matchTitleQuality(audio, a.title));
  if (titleQualityComparison != 0) return titleQualityComparison;

  final artistQualityComparison = _matchArtistQuality(
    audio,
    b.artists,
  ).compareTo(_matchArtistQuality(audio, a.artists));
  if (artistQualityComparison != 0) return artistQualityComparison;

  final durationQualityComparison = _durationMatchQuality(
    audio,
    b,
  ).compareTo(_durationMatchQuality(audio, a));
  if (durationQualityComparison != 0) return durationQualityComparison;
  return b.score.compareTo(a.score);
}

int _durationMatchQuality(Audio audio, SongSearchResult result) {
  final resultDuration = result.duration;
  if (audio.duration <= 0 || resultDuration == null || resultDuration <= 0) {
    return 0;
  }
  final difference = (resultDuration - audio.duration).abs();
  if (difference <= 3) return 3;
  if (difference <= 10) return 2;
  if (difference <= 30) return 1;
  return 0;
}

double _computeScore(
  Audio audio,
  String title,
  String artists,
  String album, {
  int? duration,
}) {
  if (title.trim().isEmpty) return -1.0;
  if (_untaggedFileNameParts(audio) != null) {
    // 无标签：文件名片段轮流当歌名和歌手算一遍，取最高分
    final titleParts = _matchTitleParts(audio);
    final artistParts = _matchArtistParts(audio);
    var best = -1.0;
    for (final titlePart in titleParts) {
      for (final artistPart in artistParts) {
        final score = scoreLyricMatch(
          title: titlePart,
          artist: artistPart == titlePart ? '' : artistPart,
          album: audio.album,
          candidateTitle: title,
          candidateArtist: artists,
          candidateAlbum: album,
          audioDurationSeconds: audio.duration,
          candidateDurationSeconds: duration,
        ).score;
        if (score > best) best = score;
      }
    }
    return best;
  }
  return scoreLyricMatch(
    title: audio.title,
    artist: audio.artist,
    album: audio.album,
    candidateTitle: title,
    candidateArtist: artists,
    candidateAlbum: album,
    audioDurationSeconds: audio.duration,
    candidateDurationSeconds: duration,
  ).score;
}

LyricMatchScore _scoreMatch(Audio audio, SongSearchResult result) {
  return scoreLyricMatch(
    title: audio.title,
    artist: audio.artist,
    album: audio.album,
    candidateTitle: result.title,
    candidateArtist: result.artists,
    candidateAlbum: result.album,
    audioDurationSeconds: audio.duration,
    candidateDurationSeconds: result.duration,
  );
}

class SongSearchResult {
  ResultSource source;
  String title;
  String artists;
  String album;
  double score;
  int? duration;
  String? lyricType;

  String? qqSongId;
  String? kugouSongHash;
  int? neSongId;
  String? amllTtmlFile;

  SongSearchResult(
    this.source,
    this.title,
    this.artists,
    this.album,
    this.score, {
    this.qqSongId,
    this.kugouSongHash,
    this.neSongId,
    this.amllTtmlFile,
    this.duration,
    this.lyricType,
  });

  LyricSource toLyricSource() {
    final sourceType = switch (source) {
      ResultSource.qq => LyricSourceType.qq,
      ResultSource.kugou => LyricSourceType.kugou,
      ResultSource.ne => LyricSourceType.ne,
      ResultSource.amll => LyricSourceType.amll,
    };
    return LyricSource(
      sourceType,
      qqSongId: qqSongId,
      kugouSongHash: kugouSongHash,
      neSongId: neSongId,
      amllTtmlFile: amllTtmlFile,
    );
  }

  @override
  String toString() {
    return json.encode({
      'source': source.toString(),
      'title': title,
      'artists': artists,
      'album': album,
      'score': score,
    });
  }

  static SongSearchResult? fromQQSearchItem(
    net_api.QmSearchItem item,
    Audio audio,
  ) {
    return SongSearchResult(
      ResultSource.qq,
      item.title,
      item.artist,
      item.album,
      _computeScore(
        audio,
        item.title,
        item.artist,
        item.album,
        duration: item.durationMs ~/ 1000,
      ),
      qqSongId: item.id,
      duration: item.durationMs ~/ 1000,
    );
  }

  static SongSearchResult? fromKugouSearchItem(
    net_api.KgSearchItem item,
    Audio audio,
  ) {
    return SongSearchResult(
      ResultSource.kugou,
      item.title,
      item.artist,
      item.album,
      _computeScore(
        audio,
        item.title,
        item.artist,
        item.album,
        duration: item.durationMs ~/ 1000,
      ),
      kugouSongHash: item.hash,
      duration: item.durationMs ~/ 1000,
    );
  }

  static SongSearchResult? fromNeSearchItem(
    net_api.NeSearchItem item,
    Audio audio,
  ) {
    return SongSearchResult(
      ResultSource.ne,
      item.title,
      item.artist,
      item.album,
      _computeScore(
        audio,
        item.title,
        item.artist,
        item.album,
        duration: item.durationMs ~/ 1000,
      ),
      neSongId: int.tryParse(item.id),
      duration: item.durationMs ~/ 1000,
    );
  }

  static SongSearchResult? fromAmllSearchItem(
    net_api.AmllSearchItem item,
    Audio audio,
  ) {
    final apiScore = (item.score / 1000).clamp(0.0, 1.0).toDouble();
    final computeScore = _computeScore(
      audio,
      item.title,
      item.artist,
      item.album,
    );
    final blended = apiScore * 60 + computeScore * 0.4;
    return SongSearchResult(
      ResultSource.amll,
      item.title,
      item.artist,
      item.album,
      blended,
      amllTtmlFile: item.id,
    );
  }
}

Future<List<SongSearchResult>> validateOnlineLyricResults(
  Iterable<SongSearchResult> candidates, {
  Future<Lyric?> Function(SongSearchResult result)? loadLyric,
  int maxConcurrency = 6,
  Duration? loadTimeout,
}) async {
  final items = candidates.toList(growable: false);
  if (items.isEmpty) return const [];

  final loader = loadLyric ?? _loadOnlineLyricResult;
  final validated = List<SongSearchResult?>.filled(items.length, null);
  var nextIndex = 0;

  Future<void> worker() async {
    while (nextIndex < items.length) {
      final index = nextIndex++;
      final item = items[index];
      try {
        final loadFuture = loader(item);
        final lyric = loadTimeout == null
            ? await loadFuture
            : await loadFuture.timeout(loadTimeout);
        if (lyric == null || lyric.lines.isEmpty) continue;
        item.lyricType = lyric.isWordByWord ? '逐字' : '逐行';
        validated[index] = item;
      } catch (error, trace) {
        log.onlineLyric.warn(
          'legacy',
          'Lyric result validation failed: ${error.runtimeType}',
          stackTrace: trace,
        );
      }
    }
  }

  final workerCount = min(max(1, maxConcurrency), items.length);
  await Future.wait(List.generate(workerCount, (_) => worker()));
  return validated.whereType<SongSearchResult>().toList(growable: false);
}

Future<List<SongSearchResult>> selectBestValidOnlineLyricResults(
  Audio audio,
  Iterable<SongSearchResult> candidates, {
  Future<Lyric?> Function(SongSearchResult result)? loadLyric,
  int maxConcurrency = 6,
  int maxCandidatesPerSource = 4,
  Duration candidateTimeout = const Duration(seconds: 4),
  Set<ResultSource> manualFirstSources = const {},
}) async {
  final queues = <ResultSource, List<SongSearchResult>>{};
  final seen = <String>{};
  for (final candidate in candidates) {
    if (!seen.add(_onlineResultKey(candidate))) continue;
    if (!manualFirstSources.contains(candidate.source) &&
        !_isCompatibleAggregateMatch(audio, candidate)) {
      continue;
    }
    queues.putIfAbsent(candidate.source, () => []).add(candidate);
  }
  for (final entry in queues.entries) {
    if (manualFirstSources.contains(entry.key)) {
      entry.value.sort((a, b) => b.score.compareTo(a.score));
    } else {
      entry.value.sort((a, b) => _compareMatchCandidates(audio, a, b));
    }
  }

  final attemptsBySource = <ResultSource, int>{};
  final bestBySource = <ResultSource, SongSearchResult>{};
  while (true) {
    final round = <SongSearchResult>[];
    for (final source in ResultSource.values) {
      if (bestBySource.containsKey(source)) continue;
      final queue = queues[source];
      final attempts = attemptsBySource[source] ?? 0;
      if (queue == null ||
          queue.isEmpty ||
          attempts >= maxCandidatesPerSource) {
        continue;
      }
      round.add(queue.removeAt(0));
      attemptsBySource[source] = attempts + 1;
    }
    if (round.isEmpty) break;

    final validated = await validateOnlineLyricResults(
      round,
      loadLyric: loadLyric,
      maxConcurrency: maxConcurrency,
      loadTimeout: candidateTimeout,
    );
    for (final item in validated) {
      bestBySource[item.source] = item;
    }
  }

  final selected = bestBySource.values.toList()
    ..sort((a, b) => _compareMatchCandidates(audio, a, b));
  return selected;
}

Future<Lyric?> _loadOnlineLyricResult(
  SongSearchResult result, {
  Duration? timeout,
}) {
  return getOnlineLyric(
    qqSongId: result.qqSongId,
    kugouSongHash: result.kugouSongHash,
    neSongId: result.neSongId,
    amllTtmlFile: result.amllTtmlFile,
    title: result.title,
    album: result.album,
    artist: result.artists,
    durationSec: result.duration,
    timeout: timeout,
  );
}

/// 清理搜索关键词，移除分隔符和噪音
String _cleanForSearch(String text) {
  return text
      .replaceAll(RegExp(r'\s*[-–—－/、,，&＆+×|｜]\s*'), ' ') // 分隔符 → 空格
      .replaceAll(
        RegExp(r'[【】\[\]（）()《》<>「」『』"\x27~\u00B7\u30FB]'),
        ' ',
      ) // 标点符号 → 空格
      .replaceAll(RegExp(r'\s+'), ' ') // 多个空格 → 单个
      .trim();
}

String _cleanArtistsForSearch(Audio audio) {
  final artistParts = audio.splitedArtists
      .map((artist) => artist.trim())
      .where((artist) => artist.isNotEmpty)
      .toList(growable: false);
  final joinedArtists = artistParts.isEmpty
      ? audio.artist.trim()
      : artistParts.join(' ');
  return _cleanForSearch(joinedArtists)
      .replaceAll(
        RegExp(r'\s+(?:feat(?:uring)?|ft|with|vs)\.?\s+', caseSensitive: false),
        ' ',
      )
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

/// 构建多个搜索查询
/// 例如："呼吸决定 - Fine乐团" → ["呼吸决定 Fine乐团", "呼吸决定", "Fine乐团 呼吸决定"]
List<String> buildOnlineLyricSearchQueries(Audio audio) {
  final queries = <String>[];

  final rawTitle = audio.title.trim();

  final untaggedParts = _untaggedFileNameParts(audio);
  if (untaggedParts != null) {
    // 优先组合搜索，但不挤掉原本能单独查询的文件名片段。
    if (untaggedParts.length > 1 &&
        untaggedParts.toSet().length < _searchQueryLimit) {
      queries.add(untaggedParts.join(' '));
    }
    queries.addAll(untaggedParts);
    // 标题恰好等于文件名时歌手仍可能是有效标签，带上它提高命中率
    final taggedArtist = _cleanArtistsForSearch(audio);
    if (taggedArtist.isNotEmpty && taggedArtist != 'UNKNOWN') {
      for (final part in untaggedParts) {
        if (part == taggedArtist) continue;
        queries.add('$part $taggedArtist');
      }
    }
    return queries.toSet().take(_searchQueryLimit).toList();
  }

  final cleanTitles = <String>{
    _cleanForSearch(rawTitle),
    _cleanForSearch(_stripTrailingCompatibleVersionQualifiers(rawTitle)),
  }..removeWhere((title) => title.isEmpty);
  final cleanArtist = _cleanArtistsForSearch(audio);
  final hasArtist = cleanArtist.isNotEmpty && cleanArtist != 'UNKNOWN';

  if (hasArtist) {
    for (final cleanTitle in cleanTitles) {
      queries.add('$cleanTitle $cleanArtist');
    }
  }
  for (final cleanTitle in cleanTitles) {
    queries.add(cleanTitle);
  }
  if (hasArtist) {
    for (final cleanTitle in cleanTitles) {
      queries.add('$cleanArtist $cleanTitle');
    }
  }

  return queries.toSet().take(_searchQueryLimit).toList();
}

ResultSource? _uniSourceForLyricSource(LyricSourceType type) {
  switch (type) {
    case LyricSourceType.qq:
      return ResultSource.qq;
    case LyricSourceType.kugou:
      return ResultSource.kugou;
    case LyricSourceType.ne:
      return ResultSource.ne;
    case LyricSourceType.amll:
      return ResultSource.amll;
    case LyricSourceType.local:
      return null;
  }
}

/// 只查传入的歌词源；某个源先返回就先通过 [onProgress] 给出一版结果，
/// 轮次结束后再用校验过的结果收口。关闭弹窗时用 [isCancelled] 停止回调。
Future<List<SongSearchResult>> uniSearch(
  Audio audio, {
  Set<LyricSourceType>? lyricSources,
  void Function(List<SongSearchResult>)? onProgress,
  bool Function()? isCancelled,
}) async {
  final allowed = <ResultSource>[];
  if (lyricSources == null) {
    allowed.addAll(ResultSource.values);
  } else {
    for (final type in lyricSources) {
      final source = _uniSourceForLyricSource(type);
      if (source != null && !allowed.contains(source)) allowed.add(source);
    }
  }
  if (allowed.isEmpty) return [];

  final searchQueries = buildOnlineLyricSearchQueries(audio);
  if (searchQueries.isEmpty) {
    log.onlineLyric.warn('legacy', 'uniSearch: no valid search queries');
    return [];
  }

  final bestBySource = <ResultSource, SongSearchResult>{};
  final provisionalBySource = <ResultSource, SongSearchResult>{};
  List<SongSearchResult> snapshot() {
    final merged = <ResultSource, SongSearchResult>{
      ...provisionalBySource,
      ...bestBySource,
    };
    return merged.values.toList()..sort((a, b) => b.score.compareTo(a.score));
  }

  void emit() {
    if (isCancelled?.call() == true) return;
    onProgress?.call(snapshot());
  }

  final stopwatch = Stopwatch()..start();
  var activeRound = -1;
  for (int i = 0; i < searchQueries.length; i++) {
    if (isCancelled?.call() == true) break;
    if (_remainingDuration(_unifiedSearchTimeLimit, stopwatch) ==
        Duration.zero) {
      break;
    }
    activeRound = i;
    provisionalBySource.clear();
    await _uniSearchQueryRound(
      searchQueries[i],
      audio,
      i,
      bestBySource,
      stopwatch,
      [
        for (final source in allowed)
          if (!bestBySource.containsKey(source)) source,
      ],
      onSourceArrived: (source, list) {
        if (activeRound != i) return;
        if (bestBySource.containsKey(source)) return;
        SongSearchResult? best;
        for (final item in list) {
          if (best == null || item.score > best.score) best = item;
        }
        if (best == null) return;
        provisionalBySource[source] = best;
        emit();
      },
    );
    activeRound = -1;
    provisionalBySource.clear();
    if (isCancelled?.call() == true) break;
    emit();
    if (bestBySource.length == allowed.length) {
      log.onlineLyric.debug(
        'legacy',
        '=== uniSearch resolved every source on query #${i + 1} ===',
      );
      break;
    }
  }

  final result = bestBySource.values.toList()
    ..sort((a, b) => b.score.compareTo(a.score));
  log.onlineLyric.debug(
    'legacy',
    '=== uniSearch done: ${result.length} results, best=${result.isNotEmpty ? result.first.score : 0} ===',
  );
  return result.take(allowed.length).toList();
}

Future<void> _uniSearchQueryRound(
  String searchQuery,
  Audio audio,
  int queryIndex,
  Map<ResultSource, SongSearchResult> bestBySource,
  Stopwatch stopwatch,
  List<ResultSource> sources, {
  void Function(ResultSource, List<SongSearchResult>)? onSourceArrived,
}) async {
  var remaining = _remainingDuration(_unifiedSearchTimeLimit, stopwatch);
  if (remaining == Duration.zero) return;
  log.onlineLyric.debug('legacy', '=== uniSearch query #${queryIndex + 1} ===');
  final results = await _uniSearchSourceResults(
    searchQuery,
    audio,
    min(5, max(1, remaining.inSeconds)),
    remaining,
    queryIndex,
    sources,
    onSourceArrived: onSourceArrived,
  );
  remaining = _remainingDuration(_unifiedSearchTimeLimit, stopwatch);
  if (remaining == Duration.zero) return;
  final selectedResults = await _uniSearchPickResults(
    audio,
    results,
    bestBySource,
    remaining,
  );
  for (final item in selectedResults) {
    bestBySource[item.source] = item;
  }
}

Future<List<List<SongSearchResult>>> _uniSearchSourceResults(
  String searchQuery,
  Audio audio,
  int searchSeconds,
  Duration remaining,
  int queryIndex,
  List<ResultSource> sources, {
  void Function(ResultSource, List<SongSearchResult>)? onSourceArrived,
}) {
  const int perSourceSearchLimit = 6;
  final futures = <ResultSource, Future<List<SongSearchResult>?>>{
    if (sources.contains(ResultSource.kugou))
      ResultSource.kugou: _searchKugouWithTimeout(
        searchQuery,
        audio,
        searchSeconds,
        perSourceSearchLimit,
      ),
    if (sources.contains(ResultSource.qq))
      ResultSource.qq: _searchQQWithTimeout(
        searchQuery,
        audio,
        searchSeconds,
        perSourceSearchLimit,
      ),
    if (sources.contains(ResultSource.ne))
      ResultSource.ne: _searchNEWithTimeout(
        searchQuery,
        audio,
        searchSeconds,
        perSourceSearchLimit,
      ),
    if (sources.contains(ResultSource.amll))
      ResultSource.amll: _searchAMLLWithTimeout(
        searchQuery,
        audio,
        searchSeconds,
        _amllSearchLimit,
      ),
  };
  for (final entry in futures.entries) {
    entry.value.then((list) {
      if (list != null && list.isNotEmpty) {
        onSourceArrived?.call(entry.key, list);
      }
    }, onError: (Object _) {});
  }
  final empty = List<List<SongSearchResult>>.generate(
    futures.length,
    (_) => <SongSearchResult>[],
  );
  return Future.wait(
    futures.values.map((future) async => await future ?? <SongSearchResult>[]),
  ).timeout(
    _shorterDuration(remaining, const Duration(seconds: 6)),
    onTimeout: () {
      log.onlineLyric.warn(
        'legacy',
        'uniSearch query #${queryIndex + 1} timed out',
      );
      return empty;
    },
  );
}

Future<List<SongSearchResult>> _uniSearchPickResults(
  Audio audio,
  List<List<SongSearchResult>> results,
  Map<ResultSource, SongSearchResult> bestBySource,
  Duration remaining,
) {
  final unresolvedCandidates = results
      .expand((sourceResults) => sourceResults)
      .where((item) => !bestBySource.containsKey(item.source));
  final maxCandidatesPerSource = remaining >= const Duration(seconds: 7)
      ? 2
      : 1;
  final perCandidateMicros = min(
    const Duration(seconds: 3).inMicroseconds,
    remaining.inMicroseconds ~/ maxCandidatesPerSource,
  );
  return selectBestValidOnlineLyricResults(
    audio,
    unresolvedCandidates,
    maxConcurrency: 4,
    maxCandidatesPerSource: maxCandidatesPerSource,
    candidateTimeout: Duration(microseconds: perCandidateMicros),
    manualFirstSources: const {
      ResultSource.qq,
      ResultSource.kugou,
      ResultSource.ne,
    },
  );
}

Future<List<SongSearchResult>?> _searchKugouWithTimeout(
  String query,
  Audio audio,
  int seconds,
  int limit, {
  Duration? timeout,
}) async {
  try {
    log.onlineLyric.debug('legacy', '[KG] searching');
    final kugouResults = await net_api
        .kgSearchLyric(
          keyword: query,
          pageSize: limit,
          timeout: timeout,
          throwOnFailure: true,
        )
        .timeout(
          Duration(seconds: seconds),
          onTimeout: () => throw TimeoutException('KG search timeout'),
        );
    log.onlineLyric.debug(
      'legacy',
      '[KG] got ${kugouResults.length} raw results',
    );
    final List<SongSearchResult> results = [];
    for (final item in kugouResults.take(limit)) {
      final searchResult = SongSearchResult.fromKugouSearchItem(item, audio);
      if (searchResult != null && searchResult.score >= 0) {
        results.add(searchResult);
      }
    }
    log.onlineLyric.debug('legacy', '[KG] accepted ${results.length}');
    return results;
  } catch (err) {
    log.onlineLyric.warn('legacy', '[KG] search failed: ${err.runtimeType}');
    return null;
  }
}

Future<List<SongSearchResult>?> _searchQQWithTimeout(
  String query,
  Audio audio,
  int seconds,
  int limit, {
  Duration? timeout,
}) async {
  try {
    log.onlineLyric.debug('legacy', '[QQ] searching');
    final qqResults = await net_api
        .qqSearchLyric(
          keyword: query,
          pageSize: limit,
          timeout: timeout,
          throwOnFailure: true,
        )
        .timeout(
          Duration(seconds: seconds),
          onTimeout: () => throw TimeoutException('QQ search timeout'),
        );
    log.onlineLyric.debug('legacy', '[QQ] got ${qqResults.length} raw results');
    final List<SongSearchResult> results = [];
    for (final item in qqResults.take(limit)) {
      final searchResult = SongSearchResult.fromQQSearchItem(item, audio);
      if (searchResult != null && searchResult.score >= 0) {
        results.add(searchResult);
      }
    }
    log.onlineLyric.debug('legacy', '[QQ] accepted ${results.length}');
    return results;
  } catch (err) {
    log.onlineLyric.warn('legacy', '[QQ] search failed: ${err.runtimeType}');
    return null;
  }
}

Future<List<SongSearchResult>?> _searchNEWithTimeout(
  String query,
  Audio audio,
  int seconds,
  int limit, {
  Duration? timeout,
}) async {
  try {
    log.onlineLyric.debug('legacy', '[NE] searching');
    final neResults = await net_api
        .neSearchLyric(
          keyword: query,
          pageSize: limit,
          timeout: timeout,
          throwOnFailure: true,
        )
        .timeout(
          Duration(seconds: seconds),
          onTimeout: () => throw TimeoutException('NE search timeout'),
        );
    log.onlineLyric.debug('legacy', '[NE] got ${neResults.length} raw results');
    final List<SongSearchResult> results = [];
    for (final item in neResults) {
      final searchResult = SongSearchResult.fromNeSearchItem(item, audio);
      if (searchResult != null && searchResult.score >= 0) {
        results.add(searchResult);
      }
    }
    log.onlineLyric.debug('legacy', '[NE] accepted ${results.length}');
    return results;
  } catch (err) {
    log.onlineLyric.warn('legacy', '[NE] search failed: ${err.runtimeType}');
    return null;
  }
}

Future<List<SongSearchResult>?> _searchAMLLWithTimeout(
  String query,
  Audio audio,
  int seconds,
  int limit,
) async {
  try {
    log.onlineLyric.debug('legacy', '[AMLL] searching');
    final amllResults = await net_api
        .amllSearchSingle(keyword: query, pageSize: limit)
        .timeout(
          Duration(seconds: seconds),
          onTimeout: () => throw TimeoutException('AMLL search timeout'),
        );
    log.onlineLyric.debug(
      'legacy',
      '[AMLL] got ${amllResults.length} raw results',
    );
    final List<SongSearchResult> results = [];
    for (final item in amllResults) {
      final searchResult = SongSearchResult.fromAmllSearchItem(item, audio);
      if (searchResult != null && searchResult.score >= 0) {
        results.add(searchResult);
      }
    }
    log.onlineLyric.debug('legacy', '[AMLL] accepted ${results.length}');
    return results;
  } catch (err) {
    log.onlineLyric.warn('legacy', '[AMLL] search failed: ${err.runtimeType}');
    return null;
  }
}

Future<Lyric?> _getQQSyncLyric(
  String qqSongId, {
  String? title,
  String? album,
  String? artist,
  int? durationSec,
  Duration? timeout,
}) async {
  try {
    final songId = int.tryParse(qqSongId);
    if (songId == null || songId == 0) return null;

    final lyricResult = await net_api
        .qqGetLyric(
          id: songId,
          title: title,
          album: album,
          artist: artist,
          durationSec: durationSec,
          timeout: timeout,
        )
        .timeout(
          _shorterDuration(
            timeout ?? const Duration(seconds: 10),
            const Duration(seconds: 10),
          ),
        );
    if (lyricResult == null || !lyricResult.hasContent) return null;

    final parsed = await lyricResult.toParsedLyric();
    if (parsed != null && parsed.isNotEmpty) {
      return parsedToLyric(parsed, rawText: lyricResult.mainLyric);
    }
    log.onlineLyric.debug(
      'legacy',
      '[QQ lyric] toParsedLyric returned null or empty',
    );
  } catch (err, trace) {
    log.onlineLyric.error(
      'legacy',
      'Failed to get QQ lyric: $err',
      stackTrace: trace,
    );
  }
  return null;
}

Future<Lyric?> _getKugouSyncLyric(
  String kugouSongHash, {
  Duration? timeout,
}) async {
  try {
    final lyricResult = await net_api
        .kgGetLyric(hash: kugouSongHash, timeout: timeout)
        .timeout(
          _shorterDuration(
            timeout ?? const Duration(seconds: 10),
            const Duration(seconds: 10),
          ),
        );
    if (lyricResult == null || !lyricResult.hasContent) return null;

    final parsed = await lyricResult.toParsedLyric();
    if (parsed != null && parsed.isNotEmpty) {
      final syncLines = <SyncLyricLine>[];
      for (final entry in parsed.lines) {
        // 过滤元数据行
        final lineContent = entry.content;
        if (lineContent.isNotEmpty &&
            LrcLine.isLyricMetadataLine(lineContent)) {
          continue;
        }

        if (entry.words != null && entry.words!.isNotEmpty) {
          final words = entry.words!.map((w) {
            return SyncLyricWord(w.start, w.length, w.content);
          }).toList();
          final length = entry.nextTime - entry.start;
          syncLines.add(
            SyncLyricLine(entry.start, length, words, entry.translation, null, entry.secondary)
              ..romanLyric = entry.romanization,
          );
        } else {
          final length = entry.nextTime - entry.start;
          if (entry.content.isEmpty) {
            syncLines.add(SyncLyricLine(entry.start, length, [], null, null, entry.secondary));
          } else {
            syncLines.add(
              SyncLyricLine(entry.start, length, [
                SyncLyricWord(entry.start, length, entry.content),
              ], entry.translation, entry.romanization, entry.secondary),
            );
          }
        }
      }
      // 对唱：按歌手标签分左右声部（v1 左 / v2 右），无标签行继承上一个声部
      assignDuetAgents(syncLines, duetSingerOf);
      final result = Krc(syncLines, LyricFormat.local, lyricResult.mainLyric);
      return _postStripMetadata(result);
    }
    log.onlineLyric.debug(
      'legacy',
      '[KG lyric] toParsedLyric returned null or empty',
    );
  } catch (err, trace) {
    log.onlineLyric.error(
      'legacy',
      'Failed to get Kugou lyric: $err',
      stackTrace: trace,
    );
  }
  return null;
}

Future<Lyric?> _getNeSyncLyric(int neSongId, {Duration? timeout}) async {
  try {
    final lyricResult = await net_api
        .neGetLyric(id: neSongId, timeout: timeout)
        .timeout(
          _shorterDuration(
            timeout ?? const Duration(seconds: 10),
            const Duration(seconds: 10),
          ),
        );
    if (lyricResult == null || !lyricResult.hasContent) return null;

    final parsed = await lyricResult.toParsedLyric();
    if (parsed != null && parsed.isNotEmpty) {
      return parsedToLyric(parsed, rawText: lyricResult.mainLyric);
    }
    log.onlineLyric.debug(
      'legacy',
      '[NE lyric] toParsedLyric returned null or empty',
    );
  } catch (err, trace) {
    log.onlineLyric.error(
      'legacy',
      'Failed to get NetEase lyric: $err',
      stackTrace: trace,
    );
  }
  return null;
}

Future<Lyric?> _getAmllTtmlLyric(
  String amllTtmlFile, {
  Duration? timeout,
}) async {
  try {
    final request = net_api.amllGetTtml(amllTtmlFile);
    final raw = timeout == null
        ? await request
        : await request.timeout(
            _shorterDuration(timeout, const Duration(seconds: 30)),
          );
    if (raw == null || raw.isEmpty) return null;

    final ttml = Ttml.fromTtmlText(raw);
    if (ttml == null || ttml.lines.isEmpty) return null;

    log.onlineLyric.info(
      'legacy',
      '[AMLL lyric] parsed ${ttml.lines.length} lines',
    );
    return ttml;
  } catch (err, trace) {
    log.onlineLyric.error(
      'legacy',
      'Failed to get AMLL lyric: $err',
      stackTrace: trace,
    );
  }
  return null;
}

Future<Lyric?> getAmllLyric(String id) async {
  final cached = getCachedLyric(amllTtmlFile: id);
  if (cached != null) return cached;
  return getOnlineLyric(amllTtmlFile: id);
}

/// 在线歌词解析结果转 Lyric：补对唱歌手标签（secondary）与左右声部（agent）。
Lyric? parsedToLyric(ParsedLyricResult parsed, {String? rawText}) {
  log.onlineLyric.info(
    'legacy',
    '[parsedToLyric] hasWordByWord=${parsed.hasWordByWord} format=${parsed.format.name} lines=${parsed.lines.length}',
  );
  if (parsed.hasWordByWord) {
    final syncLines = <SyncLyricLine>[];
    for (final entry in parsed.lines) {
      // 过滤同步歌词中的元数据行
      final lineContent = entry.content;
      if (lineContent.isNotEmpty && LrcLine.isLyricMetadataLine(lineContent)) {
        continue;
      }

      if (entry.words != null && entry.words!.isNotEmpty) {
        final words = entry.words!.map((w) {
          return SyncLyricWord(w.start, w.length, w.content);
        }).toList();
        final length = entry.nextTime - entry.start;
        syncLines.add(
          SyncLyricLine(
            entry.start,
            length,
            words,
            entry.translation,
            entry.romanization,
            entry.secondary,
          ),
        );
      } else {
        final length = entry.nextTime - entry.start;
        if (entry.content.isEmpty) {
          // 间奏空白行：保持 words 为空，让 UI 识别为 LyricTransitionTile
          syncLines.add(SyncLyricLine(entry.start, length, []));
        } else {
          syncLines.add(
            SyncLyricLine(
              entry.start,
              length,
              [SyncLyricWord(entry.start, length, entry.content)],
              entry.translation,
              entry.romanization,
              entry.secondary,
            ),
          );
        }
      }
    }
    // 对唱：按歌手标签分左右声部（v1 左 / v2 右），无标签行继承上一个声部
    assignDuetAgents(syncLines, duetSingerOf);
    final result = Qrc(syncLines, LyricFormat.local, rawText);
    return _postStripMetadata(result);
  }

  final unsyncLines = <LrcLine>[];
  for (int i = 0; i < parsed.lines.length; i++) {
    final entry = parsed.lines[i];
    // 过滤非同步歌词中的元数据行
    if (entry.content.isNotEmpty &&
        LrcLine.isLyricMetadataLine(entry.content)) {
      continue;
    }

    final line = LrcLine(
      entry.start,
      entry.content,
      requiredIsBlank: entry.content.isEmpty,
      translation: entry.translation,
      secondary: entry.secondary,
    )..romanLyric = entry.romanization;
    // 设置歌词行时长：前奏/间奏空白行需要正确的 length 才能被 UI 显示
    if (entry.content.isEmpty) {
      line.length = entry.nextTime - entry.start;
    } else if (i < parsed.lines.length - 1) {
      line.length = parsed.lines[i + 1].start - entry.start;
    } else {
      line.length = entry.nextTime - entry.start;
    }
    unsyncLines.add(line);
  }
  // 对唱：按歌手标签分左右声部（v1 左 / v2 右），无标签行继承上一个声部
  assignDuetAgents(unsyncLines, duetSingerOf);
  final result = Lrc(unsyncLines, LyricFormat.web, rawText);
  return _postStripMetadata(result);
}

/// 在线歌词的后处理：用 stripLyricMetadata 做全方位元数据剥离
/// 对齐本地歌词的 loadLyricFromAudio → _stripMetadata 行为
Lyric? _postStripMetadata(Lyric lyric) {
  if (lyric.lines.isEmpty) return lyric;
  if (AppSettings.instance.keepLyricMetadata) return lyric;
  final regList = defaultExcludeRegexes
      .map((p) => RegExp(p, caseSensitive: false))
      .toList();
  final softRegList = defaultExcludeSoftRegexes
      .map((p) => RegExp(p, caseSensitive: false))
      .toList();
  final options = StripOptions(
    keywords: defaultExcludeKeywords,
    regexes: regList,
    softRegexes: softRegList,
  );
  final filtered = stripLyricMetadata(lyric.lines, options);
  if (!identical(lyric.lines, filtered)) {
    lyric.lines
      ..clear()
      ..addAll(filtered);
  }
  return lyric;
}
