import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:convert';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:pure_music/core/log/log_record.dart';
import 'package:pure_music/core/perf_probe.dart';
import 'package:pure_music/core/utils.dart';
import 'package:pure_music/lyric/lrc.dart';
import 'package:pure_music/lyric/lyric.dart';
import 'package:pure_music/lyric/ttml.dart';
import 'package:pure_music/lyric/vtt.dart';
import 'package:pure_music/lyric/karaok_parser.dart';
import 'package:pure_music/lyric/lyric_stripper.dart';
import 'package:pure_music/lyric/exclude_data.dart';
import 'package:pure_music/core/settings.dart';
import 'package:pure_music/services/native/media_metadata_service.dart';
import 'package:pure_music/services/online_lyric/api/krc_decryptor.dart';
import 'package:pure_music/services/online_lyric/api/krc_extract_decode.dart';
import 'package:pure_music/services/online_lyric/api/qrc_decryptor.dart';
import 'package:fl_charset/fl_charset.dart';

// ──────────────────────────────────────────────
// 支持的歌词扩展名（按优先级从高到低）
// ──────────────────────────────────────────────
LogRecord lyricLoadRecord({
  required bool found,
  required String source,
  required int lines,
  required int elapsedMs,
}) {
  return LogRecord(
    time: DateTime.now(),
    level: LogLevel.info,
    module: LogModule.lyric,
    event: found ? 'lyric.loaded' : 'lyric.missing',
    message: found ? '歌词已加载' : '没有歌词',
    fields: {'source': source, 'lines': lines, 'elapsedMs': elapsedMs},
  );
}

const supportedLyricFileExtensions = [
  '.yrc',
  '.qrc',
  '.krc',
  '.ttml',
  '.lrc',
  '.vtt',
];

/// 旧编码回退顺序（在 UTF-8 / UTF-16 / GB18030 严格解码之后尝试）
/// 不包含 ascii——utf8 完全覆盖 ascii，且 ascii 检测会误判中文文件。
/// 不包含过多的 latin 变体——它们几乎不会用在 LRC 文件中，徒增误检概率。
final _kLegacyFallbackEncodings = <Encoding>[
  shiftJis,
  eucJp,
  eucKr,
  windows874,
  latin1,
];

typedef _MultiByteToWideCharNative =
    ffi.Int32 Function(
      ffi.Uint32,
      ffi.Uint32,
      ffi.Pointer<ffi.Uint8>,
      ffi.Int32,
      ffi.Pointer<ffi.Uint16>,
      ffi.Int32,
    );
typedef _MultiByteToWideCharDart =
    int Function(
      int,
      int,
      ffi.Pointer<ffi.Uint8>,
      int,
      ffi.Pointer<ffi.Uint16>,
      int,
    );

ffi.DynamicLibrary? _kernel32Lib;
_MultiByteToWideCharDart? _multiByteToWideChar;

String? _tryStrictDecode(Encoding encoding, List<int> bytes) {
  try {
    final text = encoding.decode(bytes);
    return text.contains('\uFFFD') ? null : text;
  } catch (_) {
    return null;
  }
}

String _decodeUtf16Strict(List<int> bytes, {required bool littleEndian}) {
  if (bytes.length.isOdd) {
    throw const FormatException('UTF-16 字节数为奇数');
  }
  final units = List<int>.filled(bytes.length ~/ 2, 0);
  for (var i = 0; i < units.length; i++) {
    final a = bytes[i * 2];
    final b = bytes[i * 2 + 1];
    units[i] = littleEndian ? (b << 8) | a : (a << 8) | b;
  }
  for (var i = 0; i < units.length; i++) {
    final unit = units[i];
    if (unit >= 0xD800 && unit <= 0xDBFF) {
      if (i + 1 >= units.length) {
        throw const FormatException('UTF-16 代理对不完整');
      }
      final next = units[i + 1];
      if (next < 0xDC00 || next > 0xDFFF) {
        throw const FormatException('UTF-16 代理对无效');
      }
      i++;
    } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
      throw const FormatException('UTF-16 代理对无效');
    }
  }
  return String.fromCharCodes(units);
}

/// 无 BOM 的 UTF-16：ASCII 字符（时间轴、换行等）会在奇数/偶数位留下 NUL。
bool? _sniffUtf16LittleEndian(List<int> bytes) {
  if (bytes.length < 4 || bytes.length.isOdd) return null;
  var evenNul = 0;
  var oddNul = 0;
  for (var i = 0; i < bytes.length; i++) {
    if (bytes[i] != 0) continue;
    if (i.isEven) {
      evenNul++;
    } else {
      oddNul++;
    }
  }
  final half = bytes.length ~/ 2;
  if (oddNul >= 2 && oddNul * 4 >= half && evenNul == 0) return true;
  if (evenNul >= 2 && evenNul * 4 >= half && oddNul == 0) return false;
  return null;
}

/// GB18030 严格解码。Windows 走系统代码页 54936（支持四字节字符）；
/// 其他平台退化为 fl_charset 的 GBK（仅两字节子集）。
String? _decodeGb18030Strict(List<int> bytes) {
  if (Platform.isWindows) {
    try {
      _kernel32Lib ??= ffi.DynamicLibrary.open('kernel32.dll');
      _multiByteToWideChar ??= _kernel32Lib!.lookupFunction<
        _MultiByteToWideCharNative,
        _MultiByteToWideCharDart
      >('MultiByteToWideChar');
      const codePage = 54936;
      const flags = 0x00000008; // MB_ERR_INVALID_CHARS
      final input = calloc<ffi.Uint8>(bytes.length);
      try {
        input.asTypedList(bytes.length).setAll(0, bytes);
        final required = _multiByteToWideChar!(
          codePage,
          flags,
          input,
          bytes.length,
          ffi.nullptr,
          0,
        );
        if (required <= 0) return null;
        final output = calloc<ffi.Uint16>(required);
        try {
          final written = _multiByteToWideChar!(
            codePage,
            flags,
            input,
            bytes.length,
            output,
            required,
          );
          if (written <= 0) return null;
          return String.fromCharCodes(output.asTypedList(written));
        } finally {
          calloc.free(output);
        }
      } finally {
        calloc.free(input);
      }
    } catch (_) {
      _multiByteToWideChar = null;
    }
  }
  try {
    final text = gbk.decode(bytes);
    return text.contains('\uFFFD') ? null : text;
  } catch (_) {
    return null;
  }
}

/// 歌词文本严格解码：BOM → UTF-8 → 无 BOM UTF-16 → GB18030 → 旧编码。
String _decodeLyricBytes(List<int> bytes) {
  if (bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF) {
    return utf8.decode(bytes.sublist(3));
  }
  if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
    return _decodeUtf16Strict(bytes.sublist(2), littleEndian: true);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
    return _decodeUtf16Strict(bytes.sublist(2), littleEndian: false);
  }
  try {
    return utf8.decode(bytes);
  } on FormatException {
    // 不是合法 UTF-8，继续尝试其他编码
  }

  final utf16LittleEndian = _sniffUtf16LittleEndian(bytes);
  if (utf16LittleEndian != null) {
    try {
      final text = _decodeUtf16Strict(
        bytes,
        littleEndian: utf16LittleEndian,
      );
      if (!text.contains('\u0000')) return text;
    } on FormatException {
      // 字节序猜测不成立，继续其他编码
    }
  }

  final gb18030Text = _decodeGb18030Strict(bytes);
  if (gb18030Text != null) return gb18030Text;

  for (final encoding in _kLegacyFallbackEncodings) {
    final text = _tryStrictDecode(encoding, bytes);
    if (text != null) return text;
  }

  // 终极 fallback：容忍乱码
  return utf8.decode(bytes, allowMalformed: true);
}

// ──────────────────────────────────────────────
// 内部数据：外挂文件读取结果
// ──────────────────────────────────────────────
class _ExternalLyricResult {
  final String content;
  final String ext;
  final String? transContent;
  final String? path;
  const _ExternalLyricResult({
    required this.content,
    required this.ext,
    this.transContent,
    this.path,
  });
}

class _LyricLoadPerf {
  _LyricLoadPerf(this.audioId);

  final String audioId;
  int readMicros = 0;
  int decodeMicros = 0;
  int identifyMicros = 0;
  int parseMicros = 0;
  int stripMicros = 0;
  int bytes = 0;
  String format = 'none';
  String source = 'none';

  void report({required bool found, required int totalMicros}) {
    PerfProbe.event('lyric.load.stages', {
      'audioId': audioId,
      'source': source,
      'format': format,
      'bytes': bytes,
      'readMs': readMicros / 1000,
      'identifyMs': identifyMicros / 1000,
      'decodeMs': decodeMicros / 1000,
      'parseMs': parseMicros / 1000,
      'stripMs': stripMicros / 1000,
      'totalMs': totalMicros / 1000,
      'found': found,
      'isolate': false,
    });
  }
}

// ──────────────────────────────────────────────
// QRC XML 包裹提取（LyricContent 属性）
// ──────────────────────────────────────────────
String? _extractQrcContent(String raw) {
  // 不硬编码元素名，匹配任一元素上的 LyricContent 属性
  final match = RegExp(
    r'LyricContent\s*=\s*"([\s\S]*?)"\s*/?\s*>',
    dotAll: true,
  ).firstMatch(raw);
  if (match == null) return null;
  // 对 HTML 实体解码（引号、尖括号等）
  return _decodeXmlEntities(match.group(1)!);
}

String _decodeXmlEntities(String text) {
  return text
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&')
      .replaceAll('&#39;', "'")
      .replaceAll('&#10;', '\n')
      .replaceAll('&#13;', '\r');
}

// ──────────────────────────────────────────────
// 路径生成
// ──────────────────────────────────────────────
List<String> _candidatePaths(String filePath, List<String> exts) {
  final dir = p.dirname(filePath);
  final base = p.basenameWithoutExtension(filePath);
  return exts.map((e) => p.join(dir, '$base$e')).toList();
}

// ──────────────────────────────────────────────
// 搜索目录下包含歌曲名的歌词文件（模糊匹配，按 exts 优先级）
// ──────────────────────────────────────────────
Future<_ExternalLyricResult?> _findLyricInDirectory(
  Directory dir,
  String songName,
  List<String> exts, {
  _LyricLoadPerf? perf,
}) async {
  if (!await dir.exists()) return null;

  try {
    final songNameLower = songName.toLowerCase();
    _ExternalLyricResult? best;
    int bestPriority = 999;

    await for (final entity in dir.list()) {
      if (entity is File) {
        final ext = p.extension(entity.path).toLowerCase();
        final priority = exts.indexOf(ext);
        if (priority == -1) continue;

        final base = p.basenameWithoutExtension(entity.path).toLowerCase();
        if (!base.contains(songNameLower)) continue;

        // 已找到更高优先级的，跳过
        if (priority >= bestPriority) continue;

        final content = await _safeReadFile(entity.path, perf: perf);
        if (content != null && content.trim().isNotEmpty) {
          log.lyric.debug(
            'lyric.candidate',
            'lyric_loader: fuzzy match OK: $ext',
          );
          best = _ExternalLyricResult(
            content: content,
            ext: ext,
            path: entity.path,
          );
          bestPriority = priority;
        }
      }
    }
    return best;
  } catch (e) {
    log.lyric.error(
      'legacy',
      'lyric_loader: directory scan failed: ${e.runtimeType}',
    );
    return null;
  }
}

// ──────────────────────────────────────────────
// 安全读文件（编码检测 + 解密）
// ──────────────────────────────────────────────
Future<String?> _safeReadFile(String filePath, {_LyricLoadPerf? perf}) async {
  try {
    final file = File(filePath);
    final identifyWatch = Stopwatch()..start();
    final exists = await file.exists();
    identifyWatch.stop();
    perf?.identifyMicros += identifyWatch.elapsedMicroseconds;
    if (!exists) return null;

    final readWatch = Stopwatch()..start();
    final bytes = await file.readAsBytes();
    readWatch.stop();
    if (perf != null) {
      perf.readMicros += readWatch.elapsedMicroseconds;
      perf.bytes += bytes.length;
    }
    final ext = p.extension(filePath).toLowerCase();
    final decodeWatch = Stopwatch()..start();
    try {
      // ── QRC：可能加密，先尝试解密 ──
      if (ext == '.qrc') {
        // 尝试解码为文本判断是否已经是 XML 明文
        final asText = utf8.decode(bytes, allowMalformed: true);
        if (!asText.trimLeft().startsWith('<?xml') &&
            !asText.trimLeft().startsWith('<Qrc')) {
          final decrypted = await qrcDecrypt(
            encryptedQrc: bytes,
            isLocal: true,
          );
          if (decrypted != null) {
            return _extractQrcContent(decrypted) ?? decrypted;
          }
        }
        return _extractQrcContent(asText) ?? asText;
      }

      // ── KRC：可能加密（Base64），需要检测 ──
      if (ext == '.krc') {
        final asText = utf8.decode(bytes, allowMalformed: true);
        if (!asText.trimLeft().startsWith('[ti:') &&
            !asText.trimLeft().contains(']\u003C0') &&
            !asText.trimLeft().startsWith('[')) {
          final decrypted = await krcDecryptSingle(asText);
          if (decrypted != null) return decrypted;
        }
        return asText;
      }

      // ── LRC / YRC：逐档严格解码，前几档覆盖常见编码 ──
      return _decodeLyricBytes(bytes);
    } finally {
      decodeWatch.stop();
      perf?.decodeMicros += decodeWatch.elapsedMicroseconds;
    }
  } catch (e) {
    log.lyric.error(
      'legacy',
      'lyric_loader: file read failed: ${e.runtimeType}',
    );
    return null;
  }
}

// ──────────────────────────────────────────────
// 读取外挂歌词文件（按优先级搜索）
// ──────────────────────────────────────────────
Future<_ExternalLyricResult?> _loadExternalLyric(
  String audioPath, {
  _LyricLoadPerf? perf,
}) async {
  final paths = _candidatePaths(audioPath, supportedLyricFileExtensions);
  final songName = p.basenameWithoutExtension(audioPath);

  log.lyric.debug(
    'lyric.candidate',
    'lyric_loader: checking ${paths.length} candidate paths',
  );
  for (final path in paths) {
    final content = await _safeReadFile(path, perf: perf);
    log.lyric.debug(
      'lyric.candidate',
      'lyric_loader: candidate ${content != null ? 'found(len=${content.length})' : 'not found'}',
    );
    if (content == null || content.trim().isEmpty) continue;

    final ext = p.extension(path).toLowerCase();

    String? transContent;

    // YRC / QRC / KRC / TTML：尝试配对读取同目录 .lrc 作为翻译
    if (ext == '.yrc' || ext == '.qrc' || ext == '.krc' || ext == '.ttml') {
      final vtsPaths = _candidatePaths(audioPath, ['.lrc']);
      for (final vp in vtsPaths) {
        final tc = await _safeReadFile(vp, perf: perf);
        if (tc != null && tc.trim().isNotEmpty) {
          transContent = tc;
          break;
        }
      }
      transContent ??= (await _findLyricInDirectory(
        Directory(p.dirname(audioPath)),
        songName,
        ['.lrc'],
        perf: perf,
      ))?.content;
    }

    return _ExternalLyricResult(
      content: content,
      ext: ext,
      transContent: transContent,
      path: path,
    );
  }

  log.lyric.debug(
    'lyric.candidate',
    'lyric_loader: exact match failed, trying fuzzy match...（all exts）',
  );
  // ── 精确同名文件未找到，尝试同目录模糊匹配（所有支持格式，按优先级）──
  final dir = Directory(p.dirname(audioPath));
  final fuzzy = await _findLyricInDirectory(
    dir,
    songName,
    supportedLyricFileExtensions,
    perf: perf,
  );
  if (fuzzy != null) return fuzzy;

  // ── 同目录模糊匹配失败，尝试父目录模糊匹配 ──
  final parent = dir.parent;
  if (parent.path != dir.path) {
    final parentFuzzy = await _findLyricInDirectory(
      parent,
      songName,
      supportedLyricFileExtensions,
      perf: perf,
    );
    if (parentFuzzy != null) return parentFuzzy;
  }

  return null;
}

// ──────────────────────────────────────────────
// 将外挂文件解析为 Pure Music 的 Lyric 类型
// ──────────────────────────────────────────────
Lyric? _parseExternalToPureLyric(
  _ExternalLyricResult result, {
  String? separator = '┃',
}) {
  final transContent = result.ext == '.krc'
      ? result.transContent ?? extractKrcLanguage(result.content)?.translation
      : result.transContent;

  switch (result.ext) {
    case '.yrc':
    case '.qrc':
    case '.krc':
      // YRC/QRC/KRC 使用 KaraOK 解析器（正则健壮、时间戳正确）
      return parseKaraokToPureLyric(result.ext, result.content, transContent);
    case '.lrc':
      return Lrc.fromLrcTextAuto(
        result.content,
        LyricFormat.local,
        separator: separator,
      );
    case '.ttml':
      return Ttml.fromTtmlText(result.content, separator: separator);
    case '.vtt':
      return Vtt.fromVttText(result.content, separator: separator);
    default:
      return null;
  }
}

// ──────────────────────────────────────────────
// 将 Rust 内嵌歌词解析为 Pure Music 的 Lyric 类型
// ──────────────────────────────────────────────
@visibleForTesting
bool isVttLyricText(String text) {
  final withoutBom = text.startsWith('\uFEFF') ? text.substring(1) : text;
  return withoutBom.trimLeft().startsWith('WEBVTT');
}

Lyric? _parseEmbeddedToPureLyric(
  String embeddedLyric, {
  String? separator = '┃',
}) {
  // 先检测格式
  if (isVttLyricText(embeddedLyric)) {
    return Vtt.fromVttText(embeddedLyric, separator: separator);
  }
  if (embeddedLyric.trimLeft().startsWith('<?xml') ||
      embeddedLyric.trimLeft().startsWith('<tt') ||
      embeddedLyric.contains('<body>')) {
    // TTML 格式
    return Ttml.fromTtmlText(embeddedLyric, separator: separator);
  }

  // 按 LRC 及其变体解析
  return Lrc.fromLrcTextAuto(
    embeddedLyric,
    LyricFormat.local,
    separator: separator,
  );
}

// ──────────────────────────────────────────────
// 🎯 对外统一入口：加载歌词（外挂优先 → 内嵌回退）
// ──────────────────────────────────────────────

/// 加载音频文件的歌词，同时返回实际来源标记。
///
/// 策略：
/// 1. 在音频文件同目录搜索外挂歌词文件（.yrc > .qrc > .krc > .ttml > .lrc > .vtt）
/// 2. 自动检测文件编码，解密加密的 KRC/QRC
/// 3. 外挂 YRC/QRC 自动配对同目录 .lrc 作为翻译
/// 4. 若无外挂文件，回退到 Rust FFI 读取音频标签内嵌歌词
/// 5. 内嵌歌词自动检测 TTML / 增强 LRC / 逐字 LRC / 普通 LRC
///
/// 返回 `({Lyric lyric, bool isExternal})?`：
/// - `isExternal == true`：歌词来自外置文件
/// - `isExternal == false`：歌词来自音频内嵌标签
Future<({Lyric lyric, bool isExternal})?> loadLyricFromAudio(
  String audioPath, {
  String? separator = '┃',
}) async {
  final watch = Stopwatch()..start();
  final perf = _LyricLoadPerf(
    audioPath.hashCode.toUnsigned(32).toRadixString(16),
  );
  log.lyric.debug('lyric.candidate', 'lyric_loader: loading');

  // ── 第 1 步：外挂歌词文件 ──
  final external = await _loadExternalLyric(audioPath, perf: perf);

  // 如果有外部歌词，检查内嵌歌词是否有逐字标签（如用户手动写入的场景）
  if (external != null) {
    var embeddedCandidates = const <String>[];
    try {
      final readWatch = Stopwatch()..start();
      embeddedCandidates = await MediaMetadataService.instance
          .readEmbeddedLyricCandidates(audioPath);
      readWatch.stop();
      perf.readMicros += readWatch.elapsedMicroseconds;
      perf.bytes += embeddedCandidates.fold<int>(
        0,
        (sum, text) => sum + text.length,
      );
    } catch (_) {}
    final wordTagCandidates = embeddedCandidates
        .where(
          (text) =>
              RegExp(r'<(\d+:\d+\.\d+|\d+)>').hasMatch(text) ||
              text.contains('[awlrc:'),
        )
        .toList(growable: false);

    if (wordTagCandidates.isNotEmpty) {
      log.lyric.debug(
        'lyric.candidate',
        'lyric_loader: embedded has word tags, preferring over external',
      );
      // 内嵌标签可能损坏（如 LX 标签负载不可用）：逐个候选尝试，
      // 确认解析出可用的逐字行后才优先使用，否则回退到外挂歌词。
      for (final embeddedRaw in wordTagCandidates) {
        Lyric? embedded;
        final parseWatch = Stopwatch()..start();
        try {
          embedded = _parseEmbeddedToPureLyric(
            embeddedRaw,
            separator: separator,
          );
        } catch (_) {}
        parseWatch.stop();
        perf.parseMicros += parseWatch.elapsedMicroseconds;
        final stripWatch = Stopwatch()..start();
        final embeddedStripped = embedded == null
            ? null
            : _stripMetadata(embedded);
        stripWatch.stop();
        perf.stripMicros += stripWatch.elapsedMicroseconds;
        if (embeddedStripped != null &&
            embeddedStripped.lines.isNotEmpty &&
            embeddedStripped.isWordByWord) {
          log.lyric.debug(
            'lyric.candidate',
            'lyric_loader: loaded embedded lyric, lines=${embeddedStripped.lines.length}',
          );
          _reportLyricLoad(
            found: true,
            source: 'embedded',
            lines: embeddedStripped.lines.length,
            elapsedMs: watch.elapsedMilliseconds,
          );
          perf
            ..source = 'embedded'
            ..format = _lyricTextFormat(embeddedRaw);
          perf.report(found: true, totalMicros: watch.elapsedMicroseconds);
          return (lyric: embeddedStripped, isExternal: false);
        }
      }
      log.lyric.debug(
        'lyric.candidate',
        'lyric_loader: embedded word-tag lyric unusable, falling back to external',
      );
    } else {
      log.lyric.debug(
        'lyric.candidate',
        'lyric_loader: found external ${external.ext}, content len=${external.content.length}',
      );
    }

    final parseWatch = Stopwatch()..start();
    final lyric = _parseExternalToPureLyric(external, separator: separator);
    parseWatch.stop();
    perf.parseMicros += parseWatch.elapsedMicroseconds;
    if (lyric != null && lyric.lines.isNotEmpty) {
      log.lyric.debug(
        'lyric.candidate',
        'lyric_loader: loaded external ${external.ext}',
      );
      final stripWatch = Stopwatch()..start();
      final stripped = _stripMetadata(lyric);
      stripWatch.stop();
      perf.stripMicros += stripWatch.elapsedMicroseconds;
      log.lyric.debug(
        'lyric.candidate',
        'lyric_loader: external return lines=${stripped?.lines.length ?? "null"}',
      );
      if (stripped != null) {
        _reportLyricLoad(
          found: true,
          source: 'external',
          lines: stripped.lines.length,
          elapsedMs: watch.elapsedMilliseconds,
        );
        perf
          ..source = 'external'
          ..format = external.ext.substring(1);
        perf.report(found: true, totalMicros: watch.elapsedMicroseconds);
        return (lyric: stripped, isExternal: true);
      }
    } else {
      log.lyric.debug(
        'lyric.candidate',
        'lyric_loader: external ${external.ext} parse FAILED',
      );
    }
  } else {
    log.lyric.debug('lyric.candidate', 'lyric_loader: no external lyric found');
  }

  // ── 第 2 步：内嵌歌词 ──
  try {
    final readWatch = Stopwatch()..start();
    final embeddedCandidates = await MediaMetadataService.instance
        .readEmbeddedLyricCandidates(audioPath);
    readWatch.stop();
    perf.readMicros += readWatch.elapsedMicroseconds;
    perf.bytes += embeddedCandidates.fold<int>(
      0,
      (sum, text) => sum + text.length,
    );
    if (embeddedCandidates.isNotEmpty) {
      log.lyric.debug(
        'lyric.candidate',
        'lyric_loader: embedded lyric found, candidates=${embeddedCandidates.length}',
      );
      for (final embedded in embeddedCandidates) {
        Lyric? lyric;
        final parseWatch = Stopwatch()..start();
        try {
          lyric = _parseEmbeddedToPureLyric(embedded, separator: separator);
        } catch (_) {}
        parseWatch.stop();
        perf.parseMicros += parseWatch.elapsedMicroseconds;
        if (lyric != null && lyric.lines.isNotEmpty) {
          log.lyric.debug(
            'lyric.candidate',
            'lyric_loader: loaded embedded lyric, lines=${lyric.lines.length}',
          );
          final stripWatch = Stopwatch()..start();
          final stripped = _stripMetadata(lyric);
          stripWatch.stop();
          perf.stripMicros += stripWatch.elapsedMicroseconds;
          log.lyric.debug(
            'lyric.candidate',
            'lyric_loader: embedded return lines=${stripped?.lines.length ?? "null"}',
          );
          if (stripped != null) {
            _reportLyricLoad(
              found: true,
              source: 'embedded',
              lines: stripped.lines.length,
              elapsedMs: watch.elapsedMilliseconds,
            );
            perf
              ..source = 'embedded'
              ..format = _lyricTextFormat(embedded);
            perf.report(found: true, totalMicros: watch.elapsedMicroseconds);
            return (lyric: stripped, isExternal: false);
          }
        }
        log.lyric.debug(
          'lyric.candidate',
          'lyric_loader: embedded lyric candidate unusable',
        );
      }
    } else {
      log.lyric.debug(
        'lyric.candidate',
        'lyric_loader: no embedded lyric found',
      );
    }
  } catch (e) {
    log.lyric.error(
      'legacy',
      'lyric_loader: embedded lyric failed: ${e.runtimeType}',
    );
  }

  log.lyric.debug('lyric.candidate', 'lyric_loader: returning null');
  _reportLyricLoad(
    found: false,
    source: 'none',
    lines: 0,
    elapsedMs: watch.elapsedMilliseconds,
  );
  perf.report(found: false, totalMicros: watch.elapsedMicroseconds);
  return null;
}

String _lyricTextFormat(String content) {
  if (isVttLyricText(content)) return 'vtt';
  final trimmed = content.trimLeft();
  if (trimmed.startsWith('<?xml') ||
      trimmed.startsWith('<tt') ||
      content.contains('<body>')) {
    return 'ttml';
  }
  if (content.contains('[awlrc:')) return 'enhanced_lrc';
  if (RegExp(r'<\d+:\d+\.\d+>').hasMatch(content)) return 'enhanced_lrc';
  return 'lrc';
}

void _reportLyricLoad({
  required bool found,
  required String source,
  required int lines,
  required int elapsedMs,
}) {
  log.write(
    lyricLoadRecord(
      found: found,
      source: source,
      lines: lines,
      elapsedMs: elapsedMs,
    ),
  );
}

/// 当前这首歌会用到的外置歌词文件。没有则返回空。
Future<String?> externalLyricPathForAudio(String audioPath) async {
  return (await _loadExternalLyric(audioPath))?.path;
}

/// 按外置歌词的同样规则解析一段文本。
Lyric? parseExternalLyricText(String content, String extension) {
  final ext = extension.toLowerCase();
  final normalized = ext.startsWith('.') ? ext : '.$ext';
  final lyric = _parseExternalToPureLyric(
    _ExternalLyricResult(content: content, ext: normalized),
  );
  if (lyric == null || lyric.lines.isEmpty) return null;
  return _stripMetadata(lyric);
}

/// 按内嵌标签的同样规则解析一段文本。
Lyric? parseEmbeddedLyricText(String content) {
  final lyric = _parseEmbeddedToPureLyric(content);
  if (lyric == null || lyric.lines.isEmpty) return null;
  return _stripMetadata(lyric);
}

/// 读外置歌词原文，编码处理和播放时一致。
Future<String?> readLyricFileText(String path) => _safeReadFile(path);

/// 只加载指定的歌词文件，不搜索其他文件或回退到音频内嵌歌词。
Future<Lyric?> loadLyricFromFile(
  String lyricPath, {
  String? separator = '┃',
}) async {
  final ext = p.extension(lyricPath).toLowerCase();
  if (!supportedLyricFileExtensions.contains(ext)) return null;

  final content = await _safeReadFile(lyricPath);
  if (content == null || content.trim().isEmpty) return null;

  final lyric = _parseExternalToPureLyric(
    _ExternalLyricResult(content: content, ext: ext),
    separator: separator,
  );
  if (lyric == null || lyric.lines.isEmpty) return null;
  return _stripMetadata(lyric);
}

Lyric? _stripMetadata(Lyric lyric) {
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
