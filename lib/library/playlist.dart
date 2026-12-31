import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show PlatformDispatcher;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/painting.dart';
import 'package:pure_music/core/database.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/library/audio_library.dart';
import 'package:pure_music/core/utils.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:path/path.dart' as p;

final List<Playlist> playlists = [];

String _playlistPathKey(String value) {
  var normalized = value.trim().replaceAll('\\', '/');
  while (normalized.endsWith('/') && normalized.length > 1) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized.toLowerCase();
}

List<String> _uniquePlaylistPaths(Iterable<String> paths) {
  final result = <String>[];
  final seen = <String>{};
  for (final path in paths) {
    final key = _playlistPathKey(path);
    if (key.isEmpty || !seen.add(key)) continue;
    result.add(path);
  }
  return result;
}

String importedPlaylistFileNameKey(String value) {
  return p.basename(value.trim()).toLowerCase();
}

const _playlistImportBatchSize = 4096;
const _playlistImportBatchCodeUnits = 256 * 1024;

Iterable<Iterable<String>> _importBatches(List<String> paths) sync* {
  var start = 0;
  var length = 0;
  for (var i = 0; i < paths.length; i++) {
    final next = paths[i].length;
    if (i > start &&
        (i - start == _playlistImportBatchSize ||
            length + next > _playlistImportBatchCodeUnits)) {
      yield paths.getRange(start, i);
      start = i;
      length = 0;
    }
    length += next;
  }
  if (start < paths.length) yield paths.getRange(start, paths.length);
}

class _PlaylistPathMatch {
  String? path;
  bool ambiguous = false;
  Map<String, _PlaylistPathMatch>? parents;

  void consider(String candidate) {
    if (path == null) {
      path = candidate;
    } else if (!ambiguous &&
        _playlistPathKey(path!) != _playlistPathKey(candidate)) {
      ambiguous = true;
    }
  }

  _PlaylistPathMatch bestMatch(String raw) {
    var match = this;
    for (final parent in _importParents(raw)) {
      final next = match.parents?[parent];
      if (next == null || next.path == null) break;
      match = next;
    }
    return match;
  }
}

Iterable<String> _importParents(String path) {
  final parts = _playlistPathKey(path).split('/');
  return parts.reversed.skip(1);
}

Map<String, _PlaylistPathMatch> _matchImportedPaths(
  Set<String> missing,
  Iterable<String> libraryPaths,
) {
  final byName = <String, _PlaylistPathMatch>{};
  for (final raw in missing) {
    final name = importedPlaylistFileNameKey(raw);
    if (name.isEmpty) continue;
    var node = byName.putIfAbsent(name, _PlaylistPathMatch.new);
    for (final parent in _importParents(raw)) {
      final parents = node.parents ??= {};
      node = parents.putIfAbsent(parent, _PlaylistPathMatch.new);
    }
  }
  for (final path in libraryPaths) {
    var node = byName[importedPlaylistFileNameKey(path)];
    if (node == null) continue;
    node.consider(path);
    for (final parent in _importParents(path)) {
      node = node?.parents?[parent];
      if (node == null) break;
      node.consider(path);
    }
  }
  return byName;
}

List<String> resolveImportedPlaylistPaths({
  required List<String> rawPaths,
  required Iterable<String> libraryPaths,
  bool Function(String)? pathExists,
  void Function(int)? onAmbiguous,
}) {
  final resolved = <String>[];
  var ambiguous = 0;
  for (final batch in _importBatches(rawPaths)) {
    final missing = <String>{
      for (final raw in batch)
        if (pathExists == null || !pathExists(raw)) raw,
    };
    if (pathExists == null) {
      for (final path in libraryPaths) {
        missing.remove(path);
        if (missing.isEmpty) break;
      }
    }
    if (missing.isEmpty) {
      resolved.addAll(batch);
      continue;
    }
    final matches = _matchImportedPaths(missing, libraryPaths);
    for (final raw in batch) {
      if (!missing.contains(raw)) {
        resolved.add(raw);
        continue;
      }
      final byName = matches[importedPlaylistFileNameKey(raw)];
      if (byName == null || byName.path == null) continue;
      final match = byName.ambiguous ? byName.bestMatch(raw) : byName;
      if (match.ambiguous) {
        ambiguous++;
      } else {
        resolved.add(match.path!);
      }
    }
  }
  if (ambiguous > 0) onAmbiguous?.call(ambiguous);
  return resolved;
}

Future<void> readPlaylists() async {
  final stopwatch = Stopwatch()..start();
  try {
    final dir = await getAppDataDir();
    final jsonFile = File(p.join(dir.path, 'playlists.json'));

    final db = await AppDb.instance.db();
    final playlistCount =
        db.select('SELECT COUNT(1) AS c FROM playlists').first['c'] as int;
    if (playlistCount == 0 && jsonFile.existsSync()) {
      final fromJson = _readPlaylistsFromJson(jsonFile);
      _writePlaylistsToDb(db, fromJson);
      playlists
        ..clear()
        ..addAll(fromJson);
      log.library.debug(
        'legacy',
        '[perf] playlists load=${stopwatch.elapsedMilliseconds}ms '
            'count=${playlists.length} migrated=true',
      );
      return;
    }

    final fromDatabase = readPlaylistsFromDatabase(db);
    playlists
      ..clear()
      ..addAll(fromDatabase);
    log.library.debug(
      'legacy',
      '[perf] playlists load=${stopwatch.elapsedMilliseconds}ms '
          'count=${playlists.length} migrated=false',
    );
  } catch (err, trace) {
    log.library.error('legacy', err.toString(), stackTrace: trace);
    rethrow;
  }
}

List<Playlist> readPlaylistsFromDatabase(Database db) {
  final playlistRows = db.select(
    'SELECT id, name, cover_source FROM playlists ORDER BY name',
  );
  if (playlistRows.isEmpty) return <Playlist>[];

  final pathsByPlaylistId = <int, List<String>>{};
  final addedAtByPlaylistId = <int, Map<String, DateTime>>{};
  final itemRows = db.select(
    'SELECT playlist_id, path, added_at FROM playlist_items '
    'ORDER BY playlist_id, sort_order, path',
  );
  for (final item in itemRows) {
    final playlistId = item['playlist_id'] as int;
    final path = item['path'] as String;
    pathsByPlaylistId.putIfAbsent(playlistId, () => <String>[]).add(path);
    final addedAt = DateTime.tryParse(item['added_at'] as String? ?? '');
    if (addedAt != null) {
      addedAtByPlaylistId.putIfAbsent(
        playlistId,
        () => <String, DateTime>{},
      )[_playlistPathKey(path)] = addedAt;
    }
  }

  return playlistRows.map((row) {
    final id = row['id'] as int;
    return Playlist(row['name'] as String, pathsByPlaylistId[id] ?? const [])
      ..id = id
      ..coverSource = row['cover_source'] as String?
      .._addedAt.addAll(addedAtByPlaylistId[id] ?? const {});
  }).toList();
}

Future<bool> savePlaylists() async {
  try {
    final db = await AppDb.instance.db();
    _writePlaylistsToDb(db, playlists);
    return true;
  } catch (err, trace) {
    log.library.error('legacy', err.toString(), stackTrace: trace);
    return false;
  }
}

final class PlaylistAlreadyExistsException implements Exception {
  const PlaylistAlreadyExistsException();
}

bool _isTransientPlaylistWriteError(SqliteException error) {
  return error.resultCode == SqlError.SQLITE_BUSY ||
      error.resultCode == SqlError.SQLITE_LOCKED;
}

Playlist createPlaylistInDatabase(Database db, String name) {
  final playlist = Playlist(name.trim(), const []);
  try {
    final inserted = db.select(
      'INSERT INTO playlists(name, cover_source) VALUES(?, NULL) RETURNING id',
      [playlist.name],
    );
    playlist.id = inserted.single['id'] as int;
    return playlist;
  } on SqliteException catch (err) {
    if (err.resultCode == SqlError.SQLITE_CONSTRAINT) {
      throw const PlaylistAlreadyExistsException();
    }
    rethrow;
  }
}

Future<Playlist> createPlaylist(String name) async {
  for (var attempt = 0; attempt < 2; attempt++) {
    final db = await AppDb.instance.db();
    try {
      return createPlaylistInDatabase(db, name);
    } on SqliteException catch (err) {
      if (attempt == 0 && _isTransientPlaylistWriteError(err)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        continue;
      }
      rethrow;
    }
  }
  throw StateError('Playlist creation retry exhausted');
}

List<Playlist> _readPlaylistsFromJson(File jsonFile) {
  final playlists = <Playlist>[];
  final playlistsStr = jsonFile.readAsStringSync();
  final decoded = json.decode(playlistsStr);
  if (decoded is! List) return playlists;
  for (final item in decoded) {
    if (item is Map<String, dynamic>) {
      playlists.add(Playlist.fromMap(item));
    }
  }
  return playlists;
}

void _writePlaylistsToDb(Database db, List<Playlist> playlists) {
  db.execute('BEGIN');
  try {
    final existing = db.select('SELECT id, name FROM playlists');
    final existingByName = <String, int>{};
    final existingIds = <int>{};
    for (final row in existing) {
      final id = row['id'] as int;
      existingByName[row['name'] as String] = id;
      existingIds.add(id);
    }
    final keptIds = <int>{};
    for (final pl in playlists) {
      keptIds.add(_upsertPlaylistRow(db, pl, existingByName));
    }
    for (final id in existingIds.difference(keptIds)) {
      db.execute('DELETE FROM playlist_items WHERE playlist_id = ?', [id]);
      db.execute('DELETE FROM playlists WHERE id = ?', [id]);
    }
    db.execute('COMMIT');
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  }
}

int _upsertPlaylistRow(
  Database db,
  Playlist pl,
  Map<String, int> existingByName,
) {
  final existingId = existingByName[pl.name];
  final int playlistId;
  if (existingId != null) {
    playlistId = existingId;
    db.execute('UPDATE playlists SET cover_source = ? WHERE id = ?', [
      pl.coverSource,
      playlistId,
    ]);
    db.execute('DELETE FROM playlist_items WHERE playlist_id = ?', [
      playlistId,
    ]);
  } else {
    db.execute('INSERT INTO playlists(name, cover_source) VALUES(?, ?)', [
      pl.name,
      pl.coverSource,
    ]);
    playlistId = db.lastInsertRowId;
  }
  pl.id = playlistId;
  for (int i = 0; i < pl.paths.length; i++) {
    final path = pl.paths[i];
    final addedAt = pl._addedAt[_playlistPathKey(path)];
    db.execute(
      'INSERT INTO playlist_items(playlist_id, path, sort_order, added_at) VALUES(?, ?, ?, ?)',
      [playlistId, path, i, addedAt?.toIso8601String()],
    );
  }
  return playlistId;
}

Future<Playlist?> importPlaylistFromFile({
  void Function(int)? onAmbiguous,
}) async {
  final result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: ['m3u', 'm3u8', 'pls', 'txt'],
    allowMultiple: false,
  );
  if (result == null || result.files.isEmpty) return null;
  final file = File(result.files.single.path!);
  final content = await file.readAsString();
  final ext = p.extension(file.path).toLowerCase();

  List<String> rawPaths;
  if (ext == '.pls') {
    rawPaths = _parsePls(content);
  } else {
    rawPaths = _parsePathList(content);
  }

  final resolved = resolveImportedPlaylistPaths(
    rawPaths: rawPaths,
    libraryPaths: AudioLibrary.instance.audioCollection.map((a) => a.path),
    pathExists: (raw) => File(raw).existsSync(),
    onAmbiguous: onAmbiguous,
  );
  if (resolved.isEmpty) return null;
  final basename = p.basenameWithoutExtension(file.path);
  return Playlist(basename, resolved);
}

Future<bool> exportPlaylistToFile(Playlist playlist) async {
  final result = await FilePicker.platform.saveFile(
    dialogTitle: '导出歌单 - ${playlist.name}',
    fileName: '${playlist.name}.m3u8',
    type: FileType.custom,
    allowedExtensions: ['m3u8', 'm3u', 'txt'],
  );
  if (result == null) return false;
  final ext = p.extension(result).toLowerCase();
  final isTxt = ext == '.txt';
  final sb = StringBuffer();
  if (!isTxt) sb.writeln('#EXTM3U');
  for (final path in playlist.paths) {
    sb.writeln(path);
  }
  await writeTextFileAtomically(result, sb.toString());
  return true;
}

List<String> _parsePathList(String content) {
  final paths = <String>[];
  for (final line in content.split('\n')) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
    paths.add(trimmed);
  }
  return paths;
}

List<String> _parsePls(String content) {
  final paths = <String>[];
  final fileRegex = RegExp(r'^File(\d+)=(.*)', caseSensitive: false);
  for (final line in content.split('\n')) {
    final match = fileRegex.firstMatch(line.trim());
    if (match != null) {
      paths.add(match.group(2)!.trim());
    }
  }
  return paths;
}

class Playlist {
  int? id;
  String name;
  List<String> paths;
  String? coverSource;

  /// 列表上已经显示出来的封面，详情页落地时先用它，避免空一帧。
  ImageProvider? previewCover;

  String get heroTag => 'playlist:${id ?? name}';
  Set<String>? _pathKeys;
  final Map<String, DateTime> _addedAt = {};
  List<Audio>? _audiosCache;
  int _audiosCacheVersion = -1;
  WeakReference<List<AudioFolder>>? _audiosCacheFolders;

  Playlist(this.name, List<String> paths)
    : paths = _uniquePlaylistPaths(paths) {
    var ms = DateTime.now().millisecondsSinceEpoch;
    for (final path in this.paths) {
      _addedAt.putIfAbsent(
        _playlistPathKey(path),
        () => DateTime.fromMillisecondsSinceEpoch(ms++),
      );
    }
  }

  DateTime addedAt(String path) {
    final key = _playlistPathKey(path);
    return _addedAt[key] ?? DateTime.fromMillisecondsSinceEpoch(0);
  }

  Set<String> get _pathKeySet {
    return _pathKeys ??= paths
        .map(_playlistPathKey)
        .where((key) => key.isNotEmpty)
        .toSet();
  }

  List<Audio>? get _cachedAudios {
    // 目录替换可能早于版本通知，弱引用避免旧歌单留住整份曲库。
    if (_audiosCacheVersion != AudioLibrary.libraryVersion.value ||
        !identical(_audiosCacheFolders?.target, AudioLibrary.instance.folders)) {
      _audiosCache = null;
    }
    return _audiosCache;
  }

  Future<Uint8List?> resolveCoverBytes() async {
    if (coverSource == null || coverSource!.isEmpty) return null;
    if (coverSource!.startsWith('file:')) {
      final file = File(coverSource!.substring(5));
      if (file.existsSync()) return file.readAsBytes();
      return null;
    }
    Audio? target;
    if (coverSource!.startsWith('audio:')) {
      target = AudioLibrary.instance.audioByPath(coverSource!.substring(6));
    } else if (coverSource!.startsWith('album:')) {
      final album =
          AudioLibrary.instance.albumCollection[coverSource!.substring(6)];
      if (album != null && album.works.isNotEmpty) target = album.works.first;
    } else if (coverSource!.startsWith('artist:')) {
      final artist =
          AudioLibrary.instance.artistCollection[coverSource!.substring(7)];
      if (artist != null && artist.works.isNotEmpty) {
        target = artist.works.first;
      }
    }
    if (target != null) return target.loadSmallCoverBytes();
    return null;
  }

  Future<ImageProvider?> resolveCoverProvider({int size = 200}) async {
    if (coverSource == null || coverSource!.isEmpty) return null;
    if (coverSource!.startsWith('file:')) {
      final file = File(coverSource!.substring(5));
      if (!file.existsSync()) return null;
      final ratio = PlatformDispatcher.instance.views.first.devicePixelRatio;
      return ResizeImage(
        FileImage(file),
        width: (size * ratio).round(),
        height: (size * ratio).round(),
      );
    }
    if (coverSource!.startsWith('audio:')) {
      final audio = AudioLibrary.instance.audioByPath(
        coverSource!.substring(6),
      );
      if (audio == null) return null;
      return size <= 48 ? audio.cover : audio.mediumCover;
    }
    if (coverSource!.startsWith('album:')) {
      final album =
          AudioLibrary.instance.albumCollection[coverSource!.substring(6)];
      if (album != null) return album.thumbnailCover(size: size);
      return null;
    }
    if (coverSource!.startsWith('artist:')) {
      final artist =
          AudioLibrary.instance.artistCollection[coverSource!.substring(7)];
      if (artist != null) return artist.thumbnailPicture(size: size);
      return null;
    }
    return null;
  }

  List<Audio> get audios {
    final cached = _cachedAudios;
    if (cached != null) return List<Audio>.from(cached);
    final library = AudioLibrary.instance;
    final resolved = <Audio>[];
    for (final path in paths) {
      final audio = library.audioByPath(path);
      if (audio != null) resolved.add(audio);
    }
    // 曲库暂时对不上时不要把空列表缓存住，否则歌单会一直显示 0 首。
    if (paths.isNotEmpty && resolved.isEmpty) return resolved;
    _audiosCache = resolved;
    _audiosCacheVersion = AudioLibrary.libraryVersion.value;
    _audiosCacheFolders = WeakReference(library.folders);
    return List<Audio>.from(resolved);
  }

  Audio? get firstAudio {
    final cached = _cachedAudios;
    if (cached != null && cached.isNotEmpty) return cached.first;
    final library = AudioLibrary.instance;
    // 空缓存不能当成最终结果，否则曲库稍后对上了仍会一直拿不到第一首。
    for (final path in paths) {
      final audio = library.audioByPath(path);
      if (audio != null) return audio;
    }
    return null;
  }

  bool containsPath(String path) {
    final key = _playlistPathKey(path);
    if (key.isEmpty) return false;
    return _pathKeySet.contains(key);
  }

  void addPath(String path) {
    final key = _playlistPathKey(path);
    if (key.isEmpty) return;
    if (_pathKeySet.add(key)) {
      paths.add(path);
      _addedAt[key] = DateTime.now();
      _audiosCache = null;
    }
  }

  void removeByPath(String path) {
    final key = _playlistPathKey(path);
    if (key.isEmpty) return;
    if (!_pathKeySet.contains(key)) return;
    paths.removeWhere((item) => _playlistPathKey(item) == key);
    _pathKeys?.remove(key);
    _addedAt.remove(key);
    _audiosCache = null;
  }

  void replacePaths(Iterable<String> paths) {
    this.paths = _uniquePlaylistPaths(paths);
    final keys = this.paths.map(_playlistPathKey).toSet();
    _pathKeys = keys;
    _addedAt.removeWhere((key, _) => !keys.contains(key));
    var ms = DateTime.now().millisecondsSinceEpoch;
    for (final key in keys) {
      _addedAt.putIfAbsent(key, () => DateTime.fromMillisecondsSinceEpoch(ms++));
    }
    _audiosCache = null;
  }

  Map<String, dynamic> toMap() => {'name': name, 'audios': paths};

  factory Playlist.fromMap(Map<String, dynamic> map) {
    final paths = <String>[];
    final rawAudios = map['audios'];
    if (rawAudios is! List) {
      return Playlist(map['name'] ?? '', paths);
    }
    for (final item in rawAudios) {
      if (item is String) {
        paths.add(item);
        continue;
      }
      if (item is! Map) continue;
      final path = item['path'];
      if (path is String) paths.add(path);
    }
    return Playlist(map['name'] ?? '', paths);
  }
}
