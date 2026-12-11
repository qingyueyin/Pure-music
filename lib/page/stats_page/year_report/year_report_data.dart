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

/// 播放最多的一天：日期、次数、当天最常听的一首。
class YearReportDay {
  const YearReportDay({
    required this.day,
    required this.plays,
    required this.trackCount,
    required this.topTrack,
    required this.topTrackPlays,
    required this.lastPlayedAt,
    required this.lastAudio,
  });

  final DateTime day;
  final int plays;
  final int trackCount;
  final YearReportTrack? topTrack;
  final int topTrackPlays;
  final DateTime? lastPlayedAt;
  final Audio? lastAudio;
}

/// 一次具体的播放，用来记录「最晚的一次」。
class YearReportMoment {
  const YearReportMoment(this.playedAt, this.audio);

  final DateTime playedAt;
  final Audio audio;
}

/// 单曲循环：同一天里同一首歌播放次数最多的一次。
class YearReportLoop {
  const YearReportLoop(this.day, this.track);

  final DateTime day;
  final YearReportTrack track;
}

class YearReport {
  const YearReport({
    required this.year,
    required this.totalPlays,
    required this.totalSeconds,
    required this.activeDays,
    required this.trackCount,
    required this.artistCount,
    required this.albumCount,
    required this.maxStreakDays,
    required this.topTracks,
    required this.topArtists,
    required this.topAlbums,
    required this.busiestDay,
    required this.latestNight,
    required this.loop,
    required this.firstPlayedAt,
    required this.firstAudio,
    required this.monthlyPlays,
    required this.hourlyPlays,
  });

  final int year;
  final int totalPlays;

  /// 按曲目时长累加的预估收听时长（秒）。
  final int totalSeconds;

  /// 有播放记录的天数。
  final int activeDays;

  /// 听过的不同歌曲、歌手、专辑数量。
  final int trackCount;
  final int artistCount;
  final int albumCount;

  /// 最长连续收听天数。
  final int maxStreakDays;

  final List<YearReportTrack> topTracks;
  final List<YearReportArtist> topArtists;
  final List<YearReportAlbum> topAlbums;
  final YearReportDay? busiestDay;
  final YearReportMoment? latestNight;
  final YearReportLoop? loop;
  final DateTime? firstPlayedAt;
  final Audio? firstAudio;

  /// 12 个月、24 个小时的播放次数。
  final List<int> monthlyPlays;
  final List<int> hourlyPlays;

  YearReportTrack? get song => topTracks.isEmpty ? null : topTracks.first;
  YearReportArtist? get artist => topArtists.isEmpty ? null : topArtists.first;
  YearReportAlbum? get album => topAlbums.isEmpty ? null : topAlbums.first;

  bool get isEmpty => totalPlays == 0;

  /// 第一次播放发生在当年 1 月之后：报告只覆盖一年中的一段。
  bool get isPartialYear =>
      firstPlayedAt != null &&
      firstPlayedAt!.year == year &&
      firstPlayedAt!.month > 1;

  /// 播放最多的那个小时。
  int get peakHour {
    var best = 0;
    for (var i = 1; i < hourlyPlays.length; i++) {
      if (hourlyPlays[i] > hourlyPlays[best]) best = i;
    }
    return best;
  }

  /// 总时长折合多少天，用于「相当于连续听了 X 天」。
  double get totalDays => totalSeconds / 86400;

  double get averagePlaysPerActiveDay =>
      activeDays == 0 ? 0 : totalPlays / activeDays;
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
  final trackAudios = <String, Audio>{};
  final artistPlays = <String, int>{};
  final artistAudios = <String, Audio>{};
  final albumPlays = <String, int>{};
  final albumNames = <String, String>{};
  final albumArtists = <String, String>{};
  final albumAudios = <String, Audio>{};
  final dayPlays = <String, int>{};
  final dayTrackPlays = <String, Map<String, int>>{};
  final dayLastAt = <String, int>{};
  final dayLastTrack = <String, String>{};
  final monthlyPlays = List<int>.filled(12, 0);
  final hourlyPlays = List<int>.filled(24, 0);
  var totalPlays = 0;
  var totalSeconds = 0;
  var firstPlayedAt = 0;
  Audio? firstAudio;
  var latestNightScore = -1;
  var latestNightAt = 0;
  Audio? latestNightAudio;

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
        firstAudio = audio;
      }
      final time = DateTime.fromMillisecondsSinceEpoch(playedAt * 1000);
      monthlyPlays[time.month - 1]++;
      hourlyPlays[time.hour]++;

      final score = _nightScore(time);
      if (score > latestNightScore ||
          (score == latestNightScore &&
              score >= 0 &&
              playedAt > latestNightAt)) {
        latestNightScore = score;
        latestNightAt = playedAt;
        latestNightAudio = audio;
      }

      trackPlays.update(record.path, (count) => count + 1, ifAbsent: () => 1);
      trackAudios.putIfAbsent(record.path, () => audio);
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
      final albumArtist = (audio.albumArtist?.trim().isNotEmpty ?? false)
          ? audio.albumArtist!.trim()
          : audio.artist.trim();
      final key = '$albumName\u0000$albumArtist';
      albumPlays.update(key, (count) => count + 1, ifAbsent: () => 1);
      albumNames[key] = albumName;
      albumArtists[key] = albumArtist;
      albumAudios.putIfAbsent(key, () => audio);

      final day =
          '${time.year}-'
          '${time.month.toString().padLeft(2, '0')}-'
          '${time.day.toString().padLeft(2, '0')}';
      dayPlays.update(day, (count) => count + 1, ifAbsent: () => 1);
      dayTrackPlays
          .putIfAbsent(day, () => <String, int>{})
          .update(record.path, (count) => count + 1, ifAbsent: () => 1);
      dayLastAt.update(
        day,
        (last) => playedAt > last ? playedAt : last,
        ifAbsent: () => playedAt,
      );
      if (playedAt >= (dayLastAt[day] ?? 0)) {
        dayLastTrack[day] = record.path;
      }
    }
  }

  final topTracks = _topTracks(trackPlays, trackAudios);
  final topArtists = _topArtists(artistPlays, artistAudios);
  final topAlbums = _topAlbums(
    albumPlays,
    albumNames,
    albumArtists,
    albumAudios,
  );

  final dayKeys = dayPlays.keys.toList()..sort();
  var maxStreak = 0;
  var streak = 0;
  DateTime? previousDay;
  for (final key in dayKeys) {
    final day = DateTime.parse(key);
    if (previousDay != null && day.difference(previousDay).inDays == 1) {
      streak++;
    } else {
      streak = 1;
    }
    if (streak > maxStreak) maxStreak = streak;
    previousDay = day;
  }

  YearReportDay? busiestDay;
  if (dayPlays.isNotEmpty) {
    var bestDay = dayPlays.keys.first;
    for (final key in dayPlays.keys) {
      if (dayPlays[key]! > dayPlays[bestDay]!) bestDay = key;
    }
    final dayTracks = dayTrackPlays[bestDay] ?? const <String, int>{};
    var bestTrack = '';
    var bestTrackPlays = 0;
    for (final entry in dayTracks.entries) {
      if (entry.value > bestTrackPlays) {
        bestTrack = entry.key;
        bestTrackPlays = entry.value;
      }
    }
    final lastAt = dayLastAt[bestDay];
    final lastPath = dayLastTrack[bestDay];
    busiestDay = YearReportDay(
      day: DateTime.parse(bestDay),
      plays: dayPlays[bestDay]!,
      trackCount: dayTracks.length,
      topTrack: bestTrack.isEmpty
          ? null
          : YearReportTrack(trackAudios[bestTrack]!, bestTrackPlays),
      topTrackPlays: bestTrackPlays,
      lastPlayedAt: lastAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(lastAt * 1000),
      lastAudio: lastPath == null ? null : trackAudios[lastPath],
    );
  }

  YearReportLoop? loop;
  for (final dayEntry in dayTrackPlays.entries) {
    for (final trackEntry in dayEntry.value.entries) {
      final plays = trackEntry.value;
      if (loop == null || plays > loop.track.plays) {
        loop = YearReportLoop(
          DateTime.parse(dayEntry.key),
          YearReportTrack(trackAudios[trackEntry.key]!, plays),
        );
      }
    }
  }

  return YearReport(
    year: year,
    totalPlays: totalPlays,
    totalSeconds: totalSeconds,
    activeDays: dayKeys.length,
    trackCount: trackPlays.length,
    artistCount: artistPlays.length,
    albumCount: albumPlays.length,
    maxStreakDays: maxStreak,
    topTracks: topTracks,
    topArtists: topArtists,
    topAlbums: topAlbums,
    busiestDay: busiestDay,
    latestNight: latestNightAudio == null
        ? null
        : YearReportMoment(
            DateTime.fromMillisecondsSinceEpoch(latestNightAt * 1000),
            latestNightAudio,
          ),
    loop: loop,
    firstPlayedAt: firstPlayedAt == 0
        ? null
        : DateTime.fromMillisecondsSinceEpoch(firstPlayedAt * 1000),
    firstAudio: firstAudio,
    monthlyPlays: monthlyPlays,
    hourlyPlays: hourlyPlays,
  );
}

List<YearReportTrack> _topTracks(
  Map<String, int> plays,
  Map<String, Audio> audios,
) {
  final entries = plays.entries.toList()
    ..sort((a, b) {
      final byPlays = b.value.compareTo(a.value);
      if (byPlays != 0) return byPlays;
      return (audios[a.key]?.title ?? '').compareTo(audios[b.key]?.title ?? '');
    });
  return [
    for (final entry in entries.take(3))
      YearReportTrack(audios[entry.key]!, entry.value),
  ];
}

List<YearReportArtist> _topArtists(
  Map<String, int> plays,
  Map<String, Audio> audios,
) {
  final entries = plays.entries.toList()
    ..sort((a, b) {
      final byPlays = b.value.compareTo(a.value);
      if (byPlays != 0) return byPlays;
      return a.key.compareTo(b.key);
    });
  return [
    for (final entry in entries.take(3))
      YearReportArtist(entry.key, audios[entry.key], entry.value),
  ];
}

List<YearReportAlbum> _topAlbums(
  Map<String, int> plays,
  Map<String, String> names,
  Map<String, String> artists,
  Map<String, Audio> audios,
) {
  final entries = plays.entries.toList()
    ..sort((a, b) {
      final byPlays = b.value.compareTo(a.value);
      if (byPlays != 0) return byPlays;
      return (names[a.key] ?? '').compareTo(names[b.key] ?? '');
    });
  return [
    for (final entry in entries.take(3))
      YearReportAlbum(
        names[entry.key] ?? '',
        artists[entry.key] ?? '',
        audios[entry.key],
        entry.value,
      ),
  ];
}

/// 晚上 18 点后开始算「夜里」；过了午夜算更晚。
int _nightScore(DateTime time) {
  if (time.hour < 6) return 24 * 60 + time.hour * 60 + time.minute;
  if (time.hour >= 18) return time.hour * 60 + time.minute - 18 * 60;
  return -1;
}
