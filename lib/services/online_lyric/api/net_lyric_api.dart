import 'dart:convert';
import 'dart:isolate';

import 'package:pure_music/core/settings.dart';
import 'package:pure_music/native/rust/api/amll_ttml.dart' as frb_amll;
import 'package:pure_music/native/rust/api/ne.dart' as rust_ne;

import 'package:pure_music/services/online_lyric/models/lyric_entry.dart';
import 'package:pure_music/services/online_lyric/parsers/lrc_tool.dart';
import 'package:pure_music/services/online_lyric/api/krc_decryptor.dart';
import 'package:pure_music/services/online_lyric/api/qrc_decryptor.dart';
import 'package:pure_music/services/online_lyric/api/krc_extract_decode.dart';
import 'package:pure_music/services/online_lyric/api/isolate_helpers.dart'
    as iso;
import 'package:pure_music/services/online_lyric/api/lyric_request_scheduler.dart';

// ──────────────────────────────────────────────
// 搜索结果模型
// ──────────────────────────────────────────────

class QmSearchItem {
  final String id;
  final String mid;
  final String title;
  final String artist;
  final String album;
  final int durationMs;
  final String picUrl;

  const QmSearchItem({
    required this.id,
    required this.mid,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationMs,
    this.picUrl = '',
  });
}

class NeSearchItem {
  final String id;
  final String title;
  final String artist;
  final String album;
  final int durationMs;
  final String picUrl;

  const NeSearchItem({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationMs,
    this.picUrl = '',
  });
}

class KgSearchItem {
  final String hash;
  final String id;
  final String title;
  final String artist;
  final String album;
  final int durationMs;
  final String picUrl;

  const KgSearchItem({
    required this.hash,
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.durationMs,
    this.picUrl = '',
  });
}

// ──────────────────────────────────────────────
// 歌词结果
// ──────────────────────────────────────────────

class NetLyricResult {
  final String? mainLyric;
  final String? transLyric;
  final String? romaLyric;
  final LyricFormat format;

  const NetLyricResult({
    required this.mainLyric,
    required this.transLyric,
    required this.romaLyric,
    required this.format,
  });

  bool get hasContent => mainLyric != null && mainLyric!.isNotEmpty;

  Future<ParsedLyricResult?> toParsedLyric() async {
    if (!hasContent) return null;
    final byteLength =
        mainLyric!.length +
        (transLyric?.length ?? 0) +
        (romaLyric?.length ?? 0);
    if (shouldRunLyricWorkInline(byteLength)) {
      return LrcTool.parse(
        mainLyric!,
        transText: transLyric,
        romanizationText: romaLyric,
      );
    }
    return LyricRequestScheduler.instance
        .runLyricCompute((token) async {
          if (token.isCancelled) return null;
          return Isolate.run(() {
            return LrcTool.parse(
              mainLyric!,
              transText: transLyric,
              romanizationText: romaLyric,
            );
          });
        })
        .timeout(const Duration(seconds: 5), onTimeout: () => null);
  }
}

// LRC metadata patterns to strip (e.g., [ar:Artist], [ti:Title], [by:Editor])
final _lrcMetadataRegex = RegExp(
  r'^\s*\[(ar|ti|al|au|length|by|re|ve|offset|id|uid|arid|ty|lang|tlyric|language):[^\]]*\]\s*$',
  multiLine: true,
  caseSensitive: false,
);
final _searchWhitespaceRegex = RegExp(r'\s+');

int _searchItemBytes(Object? item) {
  final characters = switch (item) {
    QmSearchItem() =>
      item.id.length +
          item.mid.length +
          item.title.length +
          item.artist.length +
          item.album.length +
          item.picUrl.length,
    KgSearchItem() =>
      item.id.length +
          item.hash.length +
          item.title.length +
          item.artist.length +
          item.album.length +
          item.picUrl.length,
    NeSearchItem() =>
      item.id.length +
          item.title.length +
          item.artist.length +
          item.album.length +
          item.picUrl.length,
    AmllSearchItem() =>
      item.id.length +
          item.title.length +
          item.artist.length +
          item.album.length,
    _ => throw StateError('Unknown lyric search item'),
  };
  return 128 + characters * 2;
}

class _SearchCache<T> {
  static const _maxEntries = 64;
  static const _maxBytes = 1024 * 1024;
  static const _ttl = Duration(minutes: 5);
  static const _emptyTtl = Duration(seconds: 30);

  final _entries = <String, ({List<T> items, DateTime expiresAt, int bytes})>{};
  int _bytes = 0;
  final _inFlight =
      <String, ({Future<List<T>?> future, LyricRequestToken? token})>{};
  int _generation = 0;

  void _remove(String key) {
    _bytes -= _entries.remove(key)?.bytes ?? 0;
  }

  void _removeExpired(DateTime now) {
    _entries.removeWhere((key, entry) {
      if (entry.expiresAt.isAfter(now)) return false;
      _bytes -= entry.bytes;
      return true;
    });
  }

  Future<List<T>> getOrLoad(
    String key, {
    required bool forceRefresh,
    bool throwOnFailure = false,
    required Future<List<T>?> Function() load,
  }) async {
    final token = currentLyricRequestToken;
    if (token?.isCancelled == true) return <T>[];
    List<T> unavailable() {
      if (throwOnFailure) throw Exception('Lyric search unavailable');
      return <T>[];
    }

    _removeExpired(DateTime.now());
    if (!forceRefresh) {
      final entry = _entries.remove(key);
      if (entry != null) {
        _entries[key] = entry;
        return entry.items;
      }
    }

    final running = _inFlight[key];
    final owner = running?.token;
    if (running != null && owner?.isCancelled != true) {
      final generation = _generation;
      try {
        final items = await running.future;
        if (token?.isCancelled == true || generation != _generation) {
          return <T>[];
        }
        if (owner?.isCancelled != true) return items ?? unavailable();
      } catch (_) {
        if (owner?.isCancelled != true) rethrow;
      }
      if (generation != _generation) return <T>[];
      return getOrLoad(
        key,
        forceRefresh: forceRefresh,
        throwOnFailure: throwOnFailure,
        load: load,
      );
    }

    final future = Future.sync(load);
    _inFlight[key] = (future: future, token: token);
    try {
      final items = await future;
      if (token?.isCancelled == true ||
          !identical(_inFlight[key]?.future, future)) {
        return <T>[];
      }
      if (items == null) return unavailable();
      final now = DateTime.now();
      _removeExpired(now);
      _remove(key);
      var bytes = key.length * 2;
      for (final item in items) {
        bytes += _searchItemBytes(item);
      }
      if (bytes > _maxBytes) return items;
      _entries[key] = (
        items: items,
        bytes: bytes,
        expiresAt: now.add(items.isEmpty ? _emptyTtl : _ttl),
      );
      _bytes += bytes;
      while (_entries.length > _maxEntries || _bytes > _maxBytes) {
        _remove(_entries.keys.first);
      }
      return items;
    } finally {
      if (identical(_inFlight[key]?.future, future)) _inFlight.remove(key);
    }
  }

  void clear() {
    _generation++;
    _entries.clear();
    _bytes = 0;
    _inFlight.clear();
  }
}

String _searchCacheKey(String keyword, int page, int pageSize) {
  final normalized = keyword.trim().replaceAll(_searchWhitespaceRegex, ' ');
  return '$page|$pageSize|$normalized';
}

final _qqSearchCache = _SearchCache<QmSearchItem>();
final _neSearchCache = _SearchCache<NeSearchItem>();
final _kgSearchCache = _SearchCache<KgSearchItem>();
final _amllSearchCache = _SearchCache<AmllSearchItem>();

void clearLyricSearchCache() {
  _qqSearchCache.clear();
  _neSearchCache.clear();
  _kgSearchCache.clear();
  _amllSearchCache.clear();
}

/// Strip LRC metadata tags (ar/ti/al/by/etc.) while preserving timestamp lines and lyric content.
String _stripLrcMetadata(String text) {
  return text
      .split('\n')
      .where((line) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) return true;
        if (_lrcMetadataRegex.hasMatch(trimmed)) return false;
        return true;
      })
      .join('\n');
}

Future<List<QmSearchItem>> qqSearchLyric({
  required String keyword,
  int page = 1,
  int pageSize = 8,
  bool forceRefresh = false,
  bool throwOnFailure = false,
  Duration? timeout,
}) {
  return _qqSearchCache.getOrLoad(
    _searchCacheKey(keyword, page, pageSize),
    forceRefresh: forceRefresh,
    throwOnFailure: throwOnFailure,
    load: () async {
      final rawResults = await iso.qqSearchIsolate(
        text: keyword,
        offset: page,
        limit: pageSize,
        timeout: timeout,
      );
      return rawResults?.map((e) {
        final item = e as Map;
        return QmSearchItem(
          id: item['id'] as String,
          mid: item['mid'] as String,
          title: item['title'] as String,
          artist: item['artist'] as String,
          album: item['album'] as String,
          durationMs: (int.tryParse('${item['interval'] ?? ''}') ?? 0) * 1000,
          picUrl: item['picUrl']?.toString() ?? '',
        );
      }).toList();
    },
  );
}

Future<NetLyricResult?> qqGetLyric({
  required int id,
  String? title,
  String? album,
  String? artist,
  int? durationSec,
  Duration? timeout,
}) async {
  final lyricData = await iso.qqLyricIsolate(
    id: id,
    title: title,
    album: album,
    artist: artist,
    durationSec: durationSec,
    timeout: timeout,
  );

  Future<String?> decrypt(String? raw) async {
    if (raw == null || raw.isEmpty) return null;
    if (raw.contains('[00') || raw.startsWith('[')) return raw;
    final decrypted = await qrcDecryptSingle(raw);
    if (decrypted == null) return null;
    return _stripLrcMetadata(decrypted);
  }

  return NetLyricResult(
    mainLyric: await decrypt(lyricData['encryptedLyric']),
    transLyric: await decrypt(lyricData['encryptedTrans']),
    romaLyric: await decrypt(lyricData['roma']),
    format: LyricFormat.qrc,
  );
}

Future<NetLyricResult?> qqGetLyricById({required int id}) async {
  return qqGetLyric(id: id);
}

// ──────────────────────────────────────────────
// 网易云
// ──────────────────────────────────────────────

NeSearchItem? _neSearchItemFromMap(Map<String, dynamic> item) {
  final id = item['id']?.toString() ?? '';
  if (id.isEmpty) return null;
  final durationRaw = item['dt'];
  final durationMs = durationRaw is int
      ? durationRaw
      : int.tryParse(durationRaw?.toString() ?? '0') ?? 0;
  return NeSearchItem(
    id: id,
    title: item['name']?.toString() ?? 'UNKNOWN',
    artist: item['artist']?.toString() ??
        item['artists']?.toString() ??
        'UNKNOWN',
    album: item['album']?.toString() ?? '',
    durationMs: durationMs,
    picUrl: item['picUrl']?.toString() ?? '',
  );
}

NetLyricResult? _neLyricResultFromFields(Map<String, String?> result) {
  final main = result['main'];
  if (main == null || main.isEmpty) return null;
  final format = result['format'] == 'yrc' ? LyricFormat.yrc : LyricFormat.lrc;
  final isLrcFormat = format == LyricFormat.lrc;
  return NetLyricResult(
    mainLyric: isLrcFormat ? _stripLrcMetadata(main) : main,
    transLyric: isLrcFormat && result['trans'] != null
        ? _stripLrcMetadata(result['trans']!)
        : result['trans'],
    romaLyric: isLrcFormat && result['roma'] != null
        ? _stripLrcMetadata(result['roma']!)
        : result['roma'],
    format: format,
  );
}

Future<List<NeSearchItem>?> _neSearchViaPublicApi({
  required String keyword,
  required int page,
  required int pageSize,
  required bool forceRefresh,
  Duration? timeout,
}) async {
  final rawResults = await iso.neSearchIsolate(
    text: keyword,
    offset: (page - 1) * pageSize,
    limit: pageSize,
    cacheBust: forceRefresh ? DateTime.now().microsecondsSinceEpoch : null,
    timeout: timeout,
  );
  return rawResults
      ?.map((e) => _neSearchItemFromMap(e as Map<String, dynamic>))
      .whereType<NeSearchItem>()
      .toList();
}

Future<List<NeSearchItem>> neSearchLyric({
  required String keyword,
  int page = 1,
  int pageSize = 8,
  bool forceRefresh = false,
  bool throwOnFailure = false,
  Duration? timeout,
}) {
  return _neSearchCache.getOrLoad(
    _searchCacheKey(keyword, page, pageSize),
    forceRefresh: forceRefresh,
    throwOnFailure: throwOnFailure,
    load: () async {
      final searchTimeout = timeout ?? const Duration(seconds: 8);
      if (page <= 1) {
        try {
          final rawResults = await rust_ne
              .neSearch(
                keyword: keyword,
                limit: pageSize,
                offset: (page - 1) * pageSize,
              )
              .timeout(searchTimeout);
          return rawResults
              .map(_neSearchItemFromMap)
              .whereType<NeSearchItem>()
              .toList();
        } catch (_) {}
      }
      return _neSearchViaPublicApi(
        keyword: keyword,
        page: page,
        pageSize: pageSize,
        forceRefresh: forceRefresh,
        timeout: timeout,
      );
    },
  );
}

Future<NetLyricResult?> neGetLyric({required int id, Duration? timeout}) async {
  final lyricTimeout = timeout ?? const Duration(seconds: 8);
  try {
    final raw = await rust_ne.neLyric(songId: id).timeout(lyricTimeout);
    final decoded = jsonDecode(raw);
    if (decoded is Map) {
      final parsed = _neLyricResultFromFields({
        'main': decoded['main']?.toString(),
        'trans': decoded['trans']?.toString(),
        'roma': decoded['roma']?.toString(),
        'format': decoded['format']?.toString(),
      });
      if (parsed != null) return parsed;
    }
  } catch (_) {}
  final result = await iso.neLyricIsolate(id: id, timeout: timeout);
  return _neLyricResultFromFields(result);
}

// ──────────────────────────────────────────────
// 酷狗
// ──────────────────────────────────────────────

Future<List<KgSearchItem>> kgSearchLyric({
  required String keyword,
  int page = 1,
  int pageSize = 8,
  bool forceRefresh = false,
  bool throwOnFailure = false,
  Duration? timeout,
}) {
  return _kgSearchCache.getOrLoad(
    _searchCacheKey(keyword, page, pageSize),
    forceRefresh: forceRefresh,
    throwOnFailure: throwOnFailure,
    load: () async {
      final rawResults = await iso.kgSearchIsolate(
        text: keyword,
        offset: page,
        limit: pageSize,
        cacheBust: forceRefresh ? DateTime.now().microsecondsSinceEpoch : null,
        timeout: timeout,
      );
      return rawResults?.map((e) {
        final item = e as Map;
        return KgSearchItem(
          hash: item['hash'] as String,
          id: item['id'] as String,
          title: item['songname'] as String,
          artist: item['singername'] as String,
          album: item['album_name'] as String,
          durationMs:
              (int.tryParse(item['duration']?.toString() ?? '0') ?? 0) * 1000,
          picUrl: item['picUrl']?.toString() ?? '',
        );
      }).toList();
    },
  );
}

Future<NetLyricResult?> kgGetLyric({
  required String hash,
  Duration? timeout,
}) async {
  final result = await iso.kgLyricIsolate(hash: hash, timeout: timeout);
  final encrypted = result['encrypted'];
  if (encrypted == null || encrypted.isEmpty) return null;

  final decrypted = await krcDecryptSingle(encrypted);
  if (decrypted == null) return null;

  final langData = extractKrcLanguage(decrypted);
  return NetLyricResult(
    mainLyric: decrypted,
    transLyric: langData?.translation,
    romaLyric: langData?.romanization,
    format: LyricFormat.krc,
  );
}

typedef AmllSearchItem = frb_amll.AmllSearchItem;

Future<List<AmllSearchItem>> amllSearchSingle({
  required String keyword,
  int page = 1,
  int pageSize = 15,
  bool forceRefresh = false,
}) {
  return _amllSearchCache.getOrLoad(
    _searchCacheKey(keyword, page, pageSize),
    forceRefresh: forceRefresh,
    load: () async {
      final cacheDir = await getCacheDir();
      if (forceRefresh) await frb_amll.amllClearCache();
      return frb_amll.amllSearchLyrics(
        keyword: keyword,
        page: page,
        pageSize: pageSize,
        cacheDir: cacheDir.path,
      );
    },
  );
}

Future<String?> amllGetTtml(String id) => frb_amll.amllGetTtml(id: id);

void amllClearCache() {
  _amllSearchCache.clear();
  frb_amll.amllClearCache();
}
