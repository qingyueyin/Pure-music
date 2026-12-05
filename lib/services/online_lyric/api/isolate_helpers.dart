import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pure_music/services/online_lyric/api/lyric_request_scheduler.dart';

const _kgSearchUrl = 'https://mobilecdn.kugou.com/api/v3/search/song';
const _kgSearchFallbackUrl = 'https://songsearch.kugou.com/song_search_v2';
const _kgSearchSignedUrl = 'https://complexsearch.kugou.com/v2/search/song';
const _kgSalt = 'LnT6xpN3khm36zse0QzvmgTZ3waWdRSA';
const _kgSearchLrcUrl = 'https://lyrics.kugou.com/search';
const _kgDownloadLrcUrl = 'https://lyrics.kugou.com/download';
const _neSearchUrl = 'https://music.163.com/api/cloudsearch/pc';
const _neLrcUrl = 'https://music.163.com/api/song/lyric';
const _qmSearchUrl = 'https://u.y.qq.com/cgi-bin/musicu.fcg';
const _qmMusicuHosts = ['u.y.qq.com', 'shu6.y.qq.com'];
const _qmBrowserHeaders = {
  'User-Agent':
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/138.0.0.0 Safari/537.36',
  'Referer': 'https://y.qq.com/',
};
const _musicApiHeaders = {
  'User-Agent':
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/138.0.0.0 Safari/537.36',
  'Accept': 'application/json,text/plain,*/*',
  'Referer': 'https://music.163.com/',
};
const _kgApiHeaders = {
  'User-Agent':
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/138.0.0.0 Safari/537.36',
  'Accept': 'application/json,text/plain,*/*',
};

final _networkRequestScopeKey = Object();
const int _maxNetworkResponseBytes = 8 * 1024 * 1024;

class _NetworkRequestScope {
  final _clients = <HttpClient>{};
  var _closed = false;

  void add(HttpClient client) {
    if (_closed) {
      client.close(force: true);
      return;
    }
    _clients.add(client);
  }

  void remove(HttpClient client) {
    _clients.remove(client);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    // force close 会让在途请求同步进入 finally 并从 _clients 移除，先摘下来再关闭
    final clients = List<HttpClient>.of(_clients);
    _clients.clear();
    for (final client in clients) {
      client.close(force: true);
    }
  }
}

Future<T> _runCancelable<T>(
  Future<T> Function() operation, {
  required Duration timeout,
  required T timeoutValue,
}) {
  if (timeout <= Duration.zero) return Future<T>.value(timeoutValue);
  final scope = _NetworkRequestScope();
  final cancellation = currentLyricRequestToken;
  if (cancellation?.isCancelled == true) {
    return Future<T>.value(timeoutValue);
  }
  final removeCancellationListener = cancellation?.addCancelListener(
    scope.close,
  );
  return runZoned<Future<T>>(() async {
    try {
      return await operation().timeout(
        timeout,
        onTimeout: () {
          scope.close();
          return timeoutValue;
        },
      );
    } finally {
      // 首个镜像命中后，主动停止仍在跑的并行请求。
      scope.close();
      removeCancellationListener?.call();
    }
  }, zoneValues: {_networkRequestScopeKey: scope});
}

_NetworkRequestScope? get _networkRequestScope =>
    Zone.current[_networkRequestScopeKey] as _NetworkRequestScope?;

Duration _effectiveTimeout(Duration? requested, Duration fallback) {
  if (requested == null) return fallback;
  return requested < fallback ? requested : fallback;
}

// 多门并行，谁先有结果用谁，避免单一域名被风控后整源不可用。
Future<T> _qqFirstNonEmpty<T>({
  required List<Future<T>> tasks,
  required bool Function(T value) hasValue,
  required T empty,
}) {
  if (tasks.isEmpty) return Future<T>.value(empty);
  final completer = Completer<T>();
  var remaining = tasks.length;
  for (final task in tasks) {
    unawaited(
      task
          .then((value) {
            if (completer.isCompleted) return;
            if (hasValue(value)) {
              completer.complete(value);
              return;
            }
            remaining--;
            if (remaining == 0) completer.complete(empty);
          })
          .catchError((Object _) {
            if (completer.isCompleted) return;
            remaining--;
            if (remaining == 0) completer.complete(empty);
          }),
    );
  }
  return completer.future;
}

String _kgNormalizeCover(String url) =>
    url.replaceFirst('{size}', '480').replaceFirst('http:', 'https:');

String _kgCoverUrl(Map<String, dynamic> item, List<dynamic>? groupList) {
  // 1) fallback 接口字段：item['Image']
  final imgRaw = item['Image']?.toString() ?? '';
  if (imgRaw.isNotEmpty) return _kgNormalizeCover(imgRaw);

  // 2) item 顶层 img（部分主接口）
  final topImg = item['img']?.toString() ?? '';
  if (topImg.isNotEmpty) return _kgNormalizeCover(topImg);

  // 3) 主接口 group[0].trans_param.union_cover
  if (groupList != null && groupList.isNotEmpty && groupList.first is Map) {
    final g = groupList.first as Map;
    final trans = g['trans_param'];
    if (trans is Map) {
      final cover = trans['union_cover']?.toString() ?? '';
      if (cover.isNotEmpty) return _kgNormalizeCover(cover);
    }
  }

  return '';
}

Future<String?> _httpPost(
  String urlStr,
  String body,
  Map<String, String> headers,
) async {
  HttpClient? client;
  final scope = _networkRequestScope;
  try {
    final uri = Uri.parse(urlStr);
    client = HttpClient();
    scope?.add(client);
    client.connectionTimeout = const Duration(seconds: 4);
    final request = await client.postUrl(uri);
    for (final entry in headers.entries) {
      request.headers.add(entry.key, entry.value);
    }
    request.write(body);
    final response = await request.close();
    if (response.statusCode != 200) return null;
    return await _readResponseText(response);
  } catch (_) {
    return null;
  } finally {
    if (client != null) scope?.remove(client);
    client?.close(force: true);
  }
}

/// 酷狗搜索签名：按参数名排序后 MD5(`salt + k=v... + salt`)。
Map<String, String> _kgSignParams(Map<String, String> custom) {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final params = <String, String>{
    'userid': '0',
    'appid': '3116',
    'token': '',
    'clienttime': '$now',
    'iscorrection': '1',
    'uuid': '-',
    'mid': '',
    'dfid': '-',
    'clientver': '11070',
    'platform': 'AndroidFilter',
  };
  params.addAll(custom);
  final sorted = params.keys.toList()..sort();
  final sigInput = sorted.map((k) => '$k=${params[k]}').join('');
  params['signature'] = md5
      .convert(utf8.encode('$_kgSalt$sigInput$_kgSalt'))
      .toString();
  return params;
}

/// 用签名接口搜索酷狗，结果质量远高于 mobilecdn。
Future<List<dynamic>> _kgSignedSearch(
  String keyword,
  int page,
  int pageSize,
) async {
  final custom = {
    'keyword': keyword,
    'page': '$page',
    'pagesize': '$pageSize',
    'iscorrection': '1',
  };
  final signed = _kgSignParams(custom);
  final qs = signed.entries
      .map(
        (e) => '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}',
      )
      .join('&');
  final url = '$_kgSearchSignedUrl?$qs';
  final body = await _httpGet(url, {}, {
    'User-Agent': 'Android14-1070-11070-201-0-SearchSong-wifi',
  });
  if (body == null || body.isEmpty) return [];
  try {
    final data = jsonDecode(body) as Map<String, dynamic>;
    if ((data['error_code'] ?? 1) != 0) return [];
    final lists = data['data']?['lists'];
    if (lists is! List) return [];
    return lists
        .whereType<Map<String, dynamic>>()
        .map((item) => _kgNormalizeSignedItem(item))
        .toList();
  } catch (_) {
    return [];
  }
}

Map<String, dynamic> _kgNormalizeSignedItem(Map<String, dynamic> item) {
  final singers = item['Singers'] is List
      ? item['Singers'] as List
      : <dynamic>[];
  final artist = singers
      .map((s) => s is Map ? (s['name'] ?? s['Name'] ?? '') : '')
      .where((s) => s.toString().isNotEmpty)
      .join('/');
  final imgRaw = item['Image']?.toString() ?? '';
  final picUrl = imgRaw.isNotEmpty
      ? imgRaw.replaceFirst('{size}', '480').replaceFirst('http:', 'https:')
      : '';
  return {
    'hash': item['FileHash']?.toString() ?? '',
    'id': item['ID']?.toString() ?? '',
    'songname': item['SongName']?.toString() ?? 'UNKNOWN',
    'singername': artist.isNotEmpty ? artist : 'UNKNOWN',
    'album_name': item['AlbumName']?.toString() ?? '',
    'duration': int.tryParse(item['Duration']?.toString() ?? '0') ?? 0,
    'picUrl': picUrl,
  };
}

Future<List<dynamic>> _kgSearchInIsolate(Map<String, dynamic> params) async {
  final keyword = params['text'].toString();
  final page = int.tryParse(params['offset'].toString()) ?? 1;
  final pageSize = int.tryParse(params['limit'].toString()) ?? 12;
  final signedResults = await _kgSignedSearch(keyword, page, pageSize);
  if (signedResults.isNotEmpty) return signedResults;
  return _kgSearchFallbackResults(params);
}

Map<String, String> _kgPrimaryQuery(Map<String, dynamic> params) {
  final keyword = params['text'].toString();
  final page = int.tryParse(params['offset'].toString()) ?? 1;
  final pageSize = int.tryParse(params['limit'].toString()) ?? 12;
  return {
    'format': 'json',
    'keyword': keyword,
    'page': '$page',
    'pagesize': '$pageSize',
    if (params['cacheBust'] != null) '_': params['cacheBust'].toString(),
  };
}

Map<String, String> _kgSimpleQuery(Map<String, dynamic> params) {
  return {
    'keyword': params['text'].toString(),
    'page': params['offset'].toString(),
    'pagesize': params['limit'].toString(),
    if (params['cacheBust'] != null) '_': params['cacheBust'].toString(),
  };
}

Future<String?> _kgFallbackBody(Map<String, dynamic> params) {
  return _httpGet(_kgSearchFallbackUrl, _kgSimpleQuery(params), _kgApiHeaders);
}

String _kgField(
  Map<String, dynamic> item,
  bool fallback,
  String fallbackKey,
  String primaryKey, [
  String defaultValue = '',
]) {
  return (fallback ? item[fallbackKey] : item[primaryKey])?.toString() ??
      defaultValue;
}

Map<String, dynamic>? _kgNormalizeFallbackItem(
  Map<String, dynamic> item,
  bool useFallbackShape,
) {
  final groupList = item['group'] is List ? item['group'] as List : null;
  String? albumName;
  if (groupList != null && groupList.isNotEmpty) {
    final firstGroup = groupList.first;
    if (firstGroup is Map) {
      albumName = firstGroup['album_name']?.toString();
    }
  }
  final hash = _kgField(item, useFallbackShape, 'FileHash', 'hash');
  if (hash.isEmpty) return null;
  return {
    'hash': hash,
    'id': _kgField(item, useFallbackShape, 'ID', 'id'),
    'songname': _kgField(
      item,
      useFallbackShape,
      'SongName',
      'songname',
      'UNKNOWN',
    ),
    'singername': _kgField(
      item,
      useFallbackShape,
      'SingerName',
      'singername',
      'UNKNOWN',
    ),
    'album_name':
        albumName ??
        _kgField(item, useFallbackShape, 'AlbumName', 'album_name'),
    'duration':
        int.tryParse(
          _kgField(item, useFallbackShape, 'Duration', 'duration', '0'),
        ) ??
        0,
    'picUrl': _kgCoverUrl(item, groupList),
  };
}

Future<List<dynamic>> _kgSearchFallbackResults(
  Map<String, dynamic> params,
) async {
  var body = await _httpGet(
    _kgSearchUrl,
    _kgPrimaryQuery(params),
    _kgApiHeaders,
  );
  var useFallbackShape = false;
  if (body == null || body.isEmpty) {
    body = await _kgFallbackBody(params);
    useFallbackShape = true;
  }
  if (body == null || body.isEmpty) return [];
  try {
    var data = jsonDecode(body) as Map<String, dynamic>;
    var dataBody = data['data'];
    var songList = dataBody is Map
        ? (useFallbackShape ? dataBody['lists'] : dataBody['info'])
        : null;
    if ((songList is! List || songList.isEmpty) && !useFallbackShape) {
      final fallbackBody = await _kgFallbackBody(params);
      if (fallbackBody != null && fallbackBody.isNotEmpty) {
        data = jsonDecode(fallbackBody) as Map<String, dynamic>;
        dataBody = data['data'];
        useFallbackShape = true;
        songList = dataBody is Map ? dataBody['lists'] : null;
      }
    }
    if (songList is! List) return [];
    final normalized = <Map<String, dynamic>>[];
    for (final rawItem in songList) {
      if (rawItem is! Map<String, dynamic>) continue;
      final result = _kgNormalizeFallbackItem(rawItem, useFallbackShape);
      if (result != null) normalized.add(result);
    }
    return normalized;
  } catch (_) {
    return [];
  }
}

Future<String?> _httpGet(
  String urlStr,
  Map<String, String> queryParameters,
  Map<String, String>? headers, {
  String? uriSuffix,
}) async {
  HttpClient? client;
  final scope = _networkRequestScope;
  try {
    Uri uri;
    if (uriSuffix != null) {
      uri = Uri.parse('$urlStr$uriSuffix');
    } else {
      uri = Uri.parse(urlStr).replace(queryParameters: queryParameters);
    }
    client = HttpClient();
    scope?.add(client);
    client.connectionTimeout = const Duration(seconds: 4);
    final request = await client.getUrl(uri);
    request.headers.removeAll(HttpHeaders.acceptEncodingHeader);
    if (headers != null) {
      for (final entry in headers.entries) {
        request.headers.add(entry.key, entry.value);
      }
    }
    final response = await request.close();
    if (response.statusCode != 200) return null;
    return await _readResponseText(response);
  } catch (_) {
    return null;
  } finally {
    if (client != null) scope?.remove(client);
    client?.close(force: true);
  }
}

Future<String?> _readResponseText(HttpClientResponse response) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in response) {
    builder.add(chunk);
    if (builder.length > _maxNetworkResponseBytes) return null;
  }
  return utf8.decode(builder.takeBytes());
}

Future<List<dynamic>> kgSearchIsolate({
  required String text,
  required int offset,
  required int limit,
  int? cacheBust,
  Duration? timeout,
}) async {
  return _runCancelable(
    () => _kgSearchInIsolate({
      'text': text,
      'offset': offset,
      'limit': limit,
      'cacheBust': cacheBust,
    }),
    timeout: _effectiveTimeout(timeout, const Duration(seconds: 8)),
    timeoutValue: const [],
  );
}

Future<Map<String, String?>> _kgLyricInIsolate(
  Map<String, dynamic> params,
) async {
  final hash = params['hash'] as String;

  // 搜索歌词候选。
  final body1 = await _httpGet(_kgSearchLrcUrl, {
    'ver': '1',
    'man': 'yes',
    'client': 'pc',
    'hash': hash,
  }, _kgApiHeaders);
  if (body1 == null || body1.isEmpty) return {'encrypted': null};
  dynamic decoded;
  try {
    decoded = jsonDecode(body1);
  } catch (_) {
    return {'encrypted': null};
  }
  if (decoded is! Map) return {'encrypted': null};
  final candidate = decoded['candidates'];
  if (candidate is! List || candidate.isEmpty) return {'encrypted': null};
  for (final rawItem in candidate.take(5)) {
    if (rawItem is! Map) continue;
    final item = rawItem;
    final id = item['id']?.toString() ?? '';
    final accesskey = item['accesskey']?.toString() ?? '';
    if (id.isEmpty || accesskey.isEmpty) continue;

    final body2 = await _httpGet(_kgDownloadLrcUrl, {
      'ver': '1',
      'client': 'pc',
      'id': id,
      'accesskey': accesskey,
      'fmt': 'krc',
      'charset': 'utf8',
    }, _kgApiHeaders);
    if (body2 == null || body2.isEmpty) continue;
    try {
      final content = jsonDecode(body2)?['content']?.toString() ?? '';
      if (content.isNotEmpty) return {'encrypted': content};
    } catch (_) {}
  }
  return {'encrypted': null};
}

Future<Map<String, String?>> kgLyricIsolate({
  required String hash,
  Duration? timeout,
}) async {
  return _runCancelable(
    () => _kgLyricInIsolate({'hash': hash}),
    timeout: _effectiveTimeout(timeout, const Duration(seconds: 8)),
    timeoutValue: const {'encrypted': null},
  );
}

Future<List<dynamic>> _neSearchInIsolate(Map<String, dynamic> params) async {
  final body = await _httpGet(_neSearchUrl, {
    's': params['text'].toString(),
    'type': '1',
    'offset': params['offset'].toString(),
    'total': 'true',
    'limit': params['limit'].toString(),
    if (params['cacheBust'] != null) '_': params['cacheBust'].toString(),
  }, _musicApiHeaders);
  if (body == null || body.isEmpty) return [];
  try {
    final Map<String, dynamic> data = jsonDecode(body);
    final songs = data['result']?['songs'];
    if (songs is! List) return [];
    final normalized = <Map<String, dynamic>>[];
    for (final rawItem in songs) {
      if (rawItem is! Map) continue;
      final item = rawItem;
      final artistList = item['ar'];
      String? artist;
      if (artistList is List && artistList.isNotEmpty) {
        artist = artistList
            .whereType<Map<String, dynamic>>()
            .map((a) => a['name']?.toString())
            .whereType<String>()
            .where((name) => name.isNotEmpty)
            .join('、');
      }
      final id = item['id']?.toString() ?? '';
      if (id.isEmpty) continue;
      final picUrlRaw = item['al']?['picUrl']?.toString() ?? '';
      final picUrl = picUrlRaw.isNotEmpty
          ? picUrlRaw.replaceFirst('http:', 'https:')
          : '';
      normalized.add({
        'id': item['id']?.toString() ?? '',
        'name': item['name']?.toString() ?? 'UNKNOWN',
        'artist': artist ?? 'UNKNOWN',
        'album': item['al']?['name']?.toString() ?? '',
        'dt': int.tryParse(item['dt']?.toString() ?? '0') ?? 0,
        'picUrl': picUrl,
      });
    }
    return normalized;
  } catch (_) {
    return [];
  }
}

Future<List<dynamic>> neSearchIsolate({
  required String text,
  required int offset,
  required int limit,
  int? cacheBust,
  Duration? timeout,
}) async {
  return _runCancelable(
    () => _neSearchInIsolate({
      'text': text,
      'offset': offset,
      'limit': limit,
      'cacheBust': cacheBust,
    }),
    timeout: _effectiveTimeout(timeout, const Duration(seconds: 8)),
    timeoutValue: const [],
  );
}

Future<Map<String, String?>> _neLyricInIsolate(
  Map<String, dynamic> params,
) async {
  final body = await _httpGet(_neLrcUrl, {
    'id': params['id'].toString(),
    'lv': '-1',
    'yv': '-1',
    'tv': '-1',
    'rv': '-1',
    'os': 'pc',
  }, _musicApiHeaders);
  if (body == null || body.isEmpty) {
    return {'main': null, 'trans': null, 'roma': null, 'format': 'lrc'};
  }
  try {
    final Map<String, dynamic> data = jsonDecode(body);
    final String? lrcLyric = data['lrc']?['lyric'];
    final String? yrcLyric = data['yrc']?['lyric'];
    final String? tLyric = data['tlyric']?['lyric'];
    final String? romaLyric = data['romalrc']?['lyric'];
    final bool hasYrc = yrcLyric != null && yrcLyric.isNotEmpty;
    return {
      'main': hasYrc ? yrcLyric : lrcLyric,
      'trans': tLyric,
      'roma': romaLyric,
      'format': hasYrc ? 'yrc' : 'lrc',
    };
  } catch (_) {
    return {'main': null, 'trans': null, 'roma': null, 'format': 'lrc'};
  }
}

Future<Map<String, String?>> neLyricIsolate({
  required int id,
  Duration? timeout,
}) async {
  return _runCancelable(
    () => _neLyricInIsolate({'id': id}),
    timeout: _effectiveTimeout(timeout, const Duration(seconds: 8)),
    timeoutValue: const {
      'main': null,
      'trans': null,
      'roma': null,
      'format': 'lrc',
    },
  );
}

Future<List<dynamic>> _qqSearchInIsolate(Map<String, dynamic> params) async {
  return _qqFirstNonEmpty<List<dynamic>>(
    tasks: [
      for (final host in _qmMusicuHosts)
        _qqDesktopSearchRequestBody(
          params,
          host: host,
        ).then(_qqSearchParseBody),
      _qqWebSearchRequestBody(params).then(_qqSearchParseBody),
      _qqSearchRequestBody(params).then(_qqSearchParseBody),
    ],
    hasValue: (value) => value.isNotEmpty,
    empty: const [],
  );
}

Future<String?> _qqDesktopSearchRequestBody(
  Map<String, dynamic> params, {
  required String host,
}) async {
  return _httpPost(
    'https://$host/cgi-bin/musicu.fcg',
    jsonEncode({
      'comm': {'ct': '19', 'cv': '1873', 'uin': '0'},
      'req_0': {
        'method': 'DoSearchForQQMusicDesktop',
        'module': 'music.search.SearchCgiService',
        'param': {
          'grp': 1,
          'num_per_page': params['limit'],
          'page_num': params['offset'],
          'query': params['text'],
          'search_type': 0,
        },
      },
    }),
    {
      ..._qmBrowserHeaders,
      'Origin': 'https://y.qq.com',
      'Cookie': 'tmeLoginType=-1',
      'Content-Type': 'application/json',
    },
  );
}

Future<String?> _qqWebSearchRequestBody(Map<String, dynamic> params) async {
  return _httpGet('https://c.y.qq.com/soso/fcgi-bin/search_for_qq_cp', {
    'w': '${params['text']}',
    'format': 'json',
    'inCharset': 'utf8',
    'outCharset': 'utf8',
    'p': '${params['offset']}',
    'n': '${params['limit']}',
  }, _qmBrowserHeaders);
}

Future<String?> _qqSearchRequestBody(Map<String, dynamic> params) async {
  final now = DateTime.now().millisecondsSinceEpoch;
  final random = (now * 123456789) % 1000000000000000;
  final searchId = (10000000000000000 + random).toString();
  final body = await _httpPost(
    _qmSearchUrl,
    jsonEncode({
      'comm': {
        'ct': '11',
        'cv': '1003006',
        'v': '1003006',
        'os_ver': '15',
        'phonetype': '24122RKC7C',
        'tmeAppID': 'qqmusiclight',
        'nettype': 'NETWORK_WIFI',
      },
      'req_0': {
        'method': 'DoSearchForQQMusicLite',
        'module': 'music.search.SearchCgiService',
        'param': {
          'search_id': searchId,
          'remoteplace': 'search.android.keyboard',
          'query': params['text'],
          'search_type': 0,
          'num_per_page': params['limit'],
          'page_num': params['offset'],
          'highlight': 0,
          'nqc_flag': 0,
          'page_id': 1,
          'grp': 1,
        },
      },
    }),
    {..._qmBrowserHeaders, 'Content-Type': 'text/plain; charset=utf-8'},
  );
  return body;
}

List<dynamic> _qqSearchParseBody(String? body) {
  if (body == null || body.isEmpty) return [];
  try {
    final Map<String, dynamic> data = jsonDecode(body);
    final songList = _qqSearchRawSongs(data);
    if (songList == null) return [];
    return songList.whereType<Map<String, dynamic>>().map((item) {
      final singerList = item['singer'] as List?;
      String? singer;
      if (singerList != null && singerList.isNotEmpty) {
        singer = singerList
            .map((s) => s['name']?.toString())
            .where((n) => n != null)
            .join('、');
      }
      final album = item['album'];
      final albumMid =
          item['albummid']?.toString() ??
          (album is Map ? album['mid']?.toString() ?? '' : '');
      final albumName =
          item['albumname']?.toString() ??
          (album is Map ? album['name']?.toString() ?? '' : '');
      final picUrl = albumMid.isNotEmpty
          ? 'https://y.gtimg.cn/music/photo_new/T002R800x800M000$albumMid.jpg'
          : '';
      final title = item['title']?.toString() ?? item['songname']?.toString();
      final name = item['name']?.toString();
      return {
        'id': (item['id'] ?? item['songid'])?.toString() ?? '',
        'mid': (item['mid'] ?? item['songmid'])?.toString() ?? '',
        'title': (title != null && title.isNotEmpty)
            ? title
            : (name != null && name.isNotEmpty ? name : 'UNKNOWN'),
        'artist': singer ?? 'UNKNOWN',
        'album': albumName,
        'interval': int.tryParse(item['interval']?.toString() ?? '0') ?? 0,
        'picUrl': picUrl,
      };
    }).toList();
  } catch (_) {
    return [];
  }
}

List<dynamic>? _qqSearchRawSongs(Map<String, dynamic> data) {
  for (final key in const ['req_0', 'req_1', 'music.search.SearchCgiService']) {
    final body = data[key]?['data']?['body'];
    if (body is! Map) continue;
    final itemSong = body['item_song'];
    if (itemSong is List && itemSong.isNotEmpty) return itemSong;
    final song = body['song'];
    if (song is Map) {
      final list = song['list'];
      if (list is List && list.isNotEmpty) return list;
    }
  }
  final webList = data['data']?['song']?['list'];
  if (webList is List && webList.isNotEmpty) return webList;
  return null;
}

Future<List<dynamic>> qqSearchIsolate({
  required String text,
  required int offset,
  required int limit,
  Duration? timeout,
}) async {
  return _runCancelable(
    () => _qqSearchInIsolate({'text': text, 'offset': offset, 'limit': limit}),
    timeout: _effectiveTimeout(timeout, const Duration(seconds: 8)),
    timeoutValue: const [],
  );
}

Future<Map<String, String?>> _qqLyricInIsolate(
  Map<String, dynamic> params,
) async {
  final int id = params['id'] as int;
  final String? title = params['title'] as String?;
  final String? album = params['album'] as String?;
  final String? artist = params['artist'] as String?;
  final int durationSec = params['durationSec'] as int? ?? 0;
  if (title != null && title.isNotEmpty) {
    final fromPlayLyric = await _qqLyricFromPlayLyric(
      id: id,
      title: title,
      album: album,
      artist: artist,
      durationSec: durationSec,
    );
    if (fromPlayLyric != null) return fromPlayLyric;
  }
  return _qqLyricFromDownloadFallback(id);
}

Future<Map<String, String?>?> _qqLyricFromPlayLyric({
  required int id,
  required String title,
  String? album,
  String? artist,
  required int durationSec,
}) async {
  final titleB64 = base64Encode(utf8.encode(title));
  final albumB64 = base64Encode(utf8.encode(album ?? ''));
  final singerB64 = base64Encode(utf8.encode(artist ?? ''));
  final payload = jsonEncode({
    'comm': {
      'ct': '11',
      'cv': '1003006',
      'v': '1003006',
      'os_ver': '15',
      'phonetype': '24122RKC7C',
      'tmeAppID': 'qqmusiclight',
      'nettype': 'NETWORK_WIFI',
    },
    'req_0': {
      'method': 'GetPlayLyricInfo',
      'module': 'music.musichallSong.PlayLyricInfo',
      'param': {
        'songID': id,
        'songName': titleB64,
        'albumName': albumB64,
        'singerName': singerB64,
        'crypt': 1,
        'qrc': 1,
        'trans': 1,
        'roma': 1,
        'cv': 2111,
        'ct': 19,
        'lrc_t': 0,
        'qrc_t': 0,
        'roma_t': 0,
        'trans_t': 0,
        'type': 0,
        'interval': durationSec,
      },
    },
  });
  final headers = {
    ..._qmBrowserHeaders,
    'Origin': 'https://y.qq.com',
    'Cookie': 'tmeLoginType=-1',
    'Content-Type': 'application/json',
  };
  return _qqFirstNonEmpty<Map<String, String?>?>(
    tasks: [
      for (final host in _qmMusicuHosts)
        _httpPost(
          'https://$host/cgi-bin/musicu.fcg',
          payload,
          headers,
        ).then(_qqParsePlayLyricBody),
    ],
    hasValue: (value) => value != null,
    empty: null,
  );
}

Map<String, String?>? _qqParsePlayLyricBody(String? body) {
  if (body == null || body.isEmpty) return null;
  try {
    final Map<String, dynamic> data = jsonDecode(body);
    for (final key in const ['req_0', 'req_1', 'request']) {
      final lyricData = data[key]?['data'];
      if (lyricData is! Map) continue;
      final encLyric = lyricData['lyric']?.toString() ?? '';
      if (encLyric.isEmpty) continue;
      final encTrans = lyricData['trans']?.toString() ?? '';
      final encRoma = lyricData['roma']?.toString() ?? '';
      return {
        'encryptedLyric': encLyric,
        'encryptedTrans': encTrans.isNotEmpty ? encTrans : null,
        'roma': encRoma.isNotEmpty ? encRoma : null,
      };
    }
  } catch (_) {}
  return null;
}

Future<Map<String, String?>> _qqLyricFromDownloadFallback(int id) async {
  final fbBody = await _httpGet(
    'https://c.y.qq.com/qqmusic/fcgi-bin/lyric_download.fcg',
    {
      'version': '15',
      'miniversion': '82',
      'lrctype': '4',
      'musicid': id.toString(),
    },
    _qmBrowserHeaders,
  );
  if (fbBody == null || fbBody.isEmpty) {
    return {'encryptedLyric': null, 'encryptedTrans': null, 'roma': null};
  }
  try {
    final cleaned = fbBody
        .replaceAll('<!--', '')
        .replaceAll('-->', '')
        .replaceAll('miniversion="1"', 'miniversion');
    String? extract(String tag) {
      final r = RegExp(
        '<$tag[^>]*>\\s*<!\\[CDATA\\[([\\s\\S]*?)\\]\\]>\\s*<\\/$tag>',
        caseSensitive: false,
      );
      return r.firstMatch(cleaned)?.group(1);
    }

    final encLyric = extract('content');
    if (encLyric == null || encLyric.isEmpty) {
      return {'encryptedLyric': null, 'encryptedTrans': null, 'roma': null};
    }
    return {
      'encryptedLyric': encLyric,
      'encryptedTrans': extract('contentts'),
      'roma': extract('contentroma'),
    };
  } catch (_) {
    return {'encryptedLyric': null, 'encryptedTrans': null, 'roma': null};
  }
}

Future<Map<String, String?>> qqLyricIsolate({
  required int id,
  String? title,
  String? album,
  String? artist,
  int? durationSec,
  Duration? timeout,
}) async {
  return _runCancelable(
    () => _qqLyricInIsolate({
      'id': id,
      'title': title,
      'album': album,
      'artist': artist,
      'durationSec': durationSec ?? 0,
    }),
    timeout: _effectiveTimeout(timeout, const Duration(seconds: 12)),
    timeoutValue: const {
      'encryptedLyric': null,
      'encryptedTrans': null,
      'roma': null,
    },
  );
}

/// 仅使用歌曲 ID 的降级查询。
Future<Map<String, String?>> qqFallbackLyricIsolate({required int id}) async {
  return qqLyricIsolate(id: id);
}
