import 'package:pure_music/library/audio_library.dart';
import 'package:pure_music/services/native/playback_stats_service.dart';

/// 临时开关：测试期间常开，显示当年报告；上线前改回 false。
const bool _yearReportAlwaysOpen = false;

/// 年度报告归属的年份：12 月为当年，其余月份看上一期报告。
int yearReportYear(DateTime now) =>
    _yearReportAlwaysOpen || now.month == 12 ? now.year : now.year - 1;

/// 报告只在每年 12 月 1 日至次年 1 月 31 日可读。
bool yearReportWindowOpen(DateTime now) =>
    _yearReportAlwaysOpen || now.month == 12 || now.month == 1;

class YearReportTrack {
  const YearReportTrack(this.audio, this.plays);

  final Audio audio;
  final int plays;
}

class YearReportArtist {
  const YearReportArtist(this.name, this.audio, this.plays);

  final String name;
  final Audio? audio;
  final int plays;
}

class YearReportAlbum {
  const YearReportAlbum(this.name, this.artist, this.audio, this.plays);

  final String name;
  final String artist;
  final Audio? audio;
  final int plays;
}

class YearReportMoment {
  const YearReportMoment(this.playedAt, this.audio);

  final DateTime playedAt;
  final Audio audio;
}

class YearReport {
  const YearReport({
    required this.year,
    required this.totalPlays,
    required this.totalSeconds,
    required this.song,
    required this.artist,
    required this.album,
    required this.moment,
    required this.firstPlayedAt,
  });

  final int year;
  final int totalPlays;

  /// 按曲目时长累加的预估收听时长（秒）。
  final int totalSeconds;
  final YearReportTrack? song;
  final YearReportArtist? artist;
  final YearReportAlbum? album;
  final YearReportMoment? moment;
  final DateTime? firstPlayedAt;

  bool get isEmpty => totalPlays == 0;
}

/// 按年份聚合播放流水；未在曲库中找到的曲目跳过。
YearReport buildYearReport({
  required int year,
  required List<PlayHistoryRecord> history,
  required Audio? Function(String path) audioOf,
}) {
  final startAt = DateTime(year, 1, 1).millisecondsSinceEpoch ~/ 1000;
  final endAt = DateTime(year + 1, 1, 1).millisecondsSinceEpoch ~/ 1000;
  final trackPlays = <String, int>{};
  final trackTitles = <String, String>{};
  final artistPlays = <String, int>{};
  final artistAudios = <String, Audio>{};
  final albumPlays = <String, int>{};
  final albumNames = <String, String>{};
  final albumArtists = <String, String>{};
  final albumAudios = <String, Audio>{};
  final dayPlays = <String, int>{};
  final dayTrackPlays = <String, Map<String, int>>{};
  final dayTrackLastAt = <String, Map<String, int>>{};
  var totalPlays = 0;
  var totalSeconds = 0;
  var firstPlayedAt = 0;

  for (final record in history) {
    final audio = audioOf(record.path);
    if (audio == null) continue;
    for (final value in record.playedAt) {
      final playedAt = value.toInt();
      if (playedAt < startAt || playedAt >= endAt) continue;
      totalPlays++;
      totalSeconds += audio.duration;
      if (firstPlayedAt == 0 || playedAt < firstPlayedAt) {
        firstPlayedAt = playedAt;
      }
      trackPlays.update(record.path, (count) => count + 1, ifAbsent: () => 1);
      trackTitles.putIfAbsent(record.path, () => audio.title);
      final artists = audio.splitedArtists.isEmpty
          ? <String>[audio.artist]
          : audio.splitedArtists;
      for (final raw in artists) {
        final name = raw.trim();
        if (name.isEmpty) continue;
        artistPlays.update(name, (count) => count + 1, ifAbsent: () => 1);
        artistAudios.putIfAbsent(name, () => audio);
      }
      final albumName = audio.album.trim();
      if (albumName.isNotEmpty) {
        final albumArtist = (audio.albumArtist ?? '').trim().isEmpty
            ? audio.artist.trim()
            : audio.albumArtist!.trim();
        final key = '$albumName\u0000$albumArtist';
        albumPlays.update(key, (count) => count + 1, ifAbsent: () => 1);
        albumNames[key] = albumName;
        albumArtists[key] = albumArtist;
        albumAudios.putIfAbsent(key, () => audio);
      }
      final time = DateTime.fromMillisecondsSinceEpoch(playedAt * 1000);
      final day =
          '${time.year}-'
          '${time.month.toString().padLeft(2, '0')}-'
          '${time.day.toString().padLeft(2, '0')}';
      dayPlays.update(day, (count) => count + 1, ifAbsent: () => 1);
      dayTrackPlays
          .putIfAbsent(day, () => <String, int>{})
          .update(record.path, (count) => count + 1, ifAbsent: () => 1);
      dayTrackLastAt
          .putIfAbsent(day, () => <String, int>{})
          .update(
            record.path,
            (last) => playedAt > last ? playedAt : last,
            ifAbsent: () => playedAt,
          );
    }
  }

  final topTrackPath = _topKey(trackPlays, (path) => trackTitles[path] ?? '');
  final topArtist = _topKey(artistPlays, (name) => name);
  final topAlbum = _topKey(albumPlays, (key) => albumNames[key] ?? key);
  final topAudio = topTrackPath == null ? null : audioOf(topTrackPath);
  final moment = _buildMoment(
    dayPlays: dayPlays,
    dayTrackPlays: dayTrackPlays,
    dayTrackLastAt: dayTrackLastAt,
    trackTitles: trackTitles,
    audioOf: audioOf,
  );
  final topTrackPlays = topTrackPath == null
      ? 0
      : trackPlays[topTrackPath] ?? 0;
  final topArtistPlays = topArtist == null ? 0 : artistPlays[topArtist] ?? 0;
  final topAlbumPlays = topAlbum == null ? 0 : albumPlays[topAlbum] ?? 0;
  return YearReport(
    year: year,
    totalPlays: totalPlays,
    totalSeconds: totalSeconds,
    song: topAudio == null ? null : YearReportTrack(topAudio, topTrackPlays),
    artist: topArtist == null
        ? null
        : YearReportArtist(topArtist, artistAudios[topArtist], topArtistPlays),
    album: topAlbum == null
        ? null
        : YearReportAlbum(
            albumNames[topAlbum] ?? '',
            albumArtists[topAlbum] ?? '',
            albumAudios[topAlbum],
            topAlbumPlays,
          ),
    moment: moment,
    firstPlayedAt: firstPlayedAt == 0
        ? null
        : DateTime.fromMillisecondsSinceEpoch(firstPlayedAt * 1000),
  );
}

/// 特别一次：全年播放最多的一天，取那天循环最多的那首歌，用它的最后一次播放时刻。
YearReportMoment? _buildMoment({
  required Map<String, int> dayPlays,
  required Map<String, Map<String, int>> dayTrackPlays,
  required Map<String, Map<String, int>> dayTrackLastAt,
  required Map<String, String> trackTitles,
  required Audio? Function(String path) audioOf,
}) {
  if (dayPlays.isEmpty) return null;
  final day = _topKey(dayPlays, (key) => key);
  if (day == null) return null;
  final path = _topKey(
    dayTrackPlays[day] ?? const <String, int>{},
    (key) => trackTitles[key] ?? key,
  );
  if (path == null) return null;
  final audio = audioOf(path);
  final lastAt = dayTrackLastAt[day]?[path];
  if (audio == null || lastAt == null) return null;
  return YearReportMoment(
    DateTime.fromMillisecondsSinceEpoch(lastAt * 1000),
    audio,
  );
}

/// 取播放次数最多的 key；并列时按展示名排序，保证结果稳定。
String? _topKey(Map<String, int> counts, String Function(String key) label) {
  String? best;
  for (final entry in counts.entries) {
    if (best == null) {
      best = entry.key;
      continue;
    }
    final difference = entry.value.compareTo(counts[best]!);
    if (difference > 0 ||
        (difference == 0 && label(entry.key).compareTo(label(best)) < 0)) {
      best = entry.key;
    }
  }
  return best;
}
