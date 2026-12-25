import 'package:flutter/foundation.dart';
import 'package:pure_music/lyric/lyric.dart';
import 'package:xml/xml.dart';

class Ttml extends Lyric {
  Ttml(
    super.lines, [
    super.source = LyricFormat.local,
    super.rawText,
    super.isDuet,
  ]);

  static Ttml? fromTtmlText(
    String ttml, {
    String? separator,
    String? preferredTranslationLanguage,
  }) {
    try {
      final document = XmlDocument.parse(_preformatTtml(ttml));
      final root = document.rootElement;
      final translationLanguage =
          preferredTranslationLanguage ??
          PlatformDispatcher.instance.locale.toLanguageTag();

      final agentAlignment = _parseAgentAlignment(root);
      final translations = _parseTimedTextMap(
        root,
        'translation',
        translationLanguage,
      );
      final transliterations = _parseTransliterations(root);

      final body = root.descendantElements
          .where((element) => element.name.local == 'body')
          .firstOrNull;
      if (body == null) return null;

      final lines = <TtmlLine>[];
      for (final p in body.descendantElements.where(
        (element) => element.name.local == 'p',
      )) {
        final line = _parseParagraph(
          p,
          separator,
          agentAlignment: agentAlignment,
          translations: translations,
          transliterations: transliterations,
          preferredLanguage: translationLanguage,
        );
        if (line != null) lines.add(line);
      }

      if (lines.isEmpty) return null;

      final isDuet =
          lines.any((l) => l.agent == 'v1') &&
          lines.any((l) => l.agent == 'v2');

      lines.sort((a, b) => a.start.compareTo(b.start));

      // 合并 bg 独占行（无主词）到最近的同时间主行中
      final merges = <int, int>{};
      for (int i = 0; i < lines.length; i++) {
        final l = lines[i];
        if (l.words.isEmpty && l.bgText != null) {
          final bgEnd =
              l.bgEnd ??
              (l.bgWords.isNotEmpty
                  ? l.bgWords.last.start + l.bgWords.last.length
                  : l.start + l.length);
          for (int j = i + 1; j < lines.length; j++) {
            final target = lines[j];
            if (target.words.isNotEmpty && target.start <= bgEnd) {
              merges[i] = j;
              break;
            }
          }
        }
      }
      for (final e in merges.entries) {
        final src = lines[e.key];
        final dst = lines[e.value];
        if (dst.bgText == null) {
          dst.bgText = src.bgText;
          dst.bgWords = src.bgWords;
          dst.bgStart = src.bgStart;
          dst.bgEnd = src.bgEnd;
          dst.bgTranslation = src.bgTranslation;
          dst.bg = src.bg;
        } else if (dst.bgWords.isEmpty && src.bgWords.isNotEmpty) {
          dst.bgWords = src.bgWords;
          dst.bgStart ??= src.bgStart;
          dst.bgEnd ??= src.bgEnd;
        }
      }
      lines.removeWhere((l) => l.words.isEmpty && l.bgText != null);

      for (int i = 0; i < lines.length; i++) {
        final line = lines[i];
        final nextStart = i < lines.length - 1 ? lines[i + 1].start : null;

        // TTML 自身有精确 begin/end，保留原始时长
        // 对唱重叠（V1/V2 同时唱）、间奏（行间空白）均由 TTML 定义
        if (line.length <= Duration.zero) {
          if (nextStart != null) {
            final nextBasedLen = nextStart - line.start;
            line.length = nextBasedLen.isNegative
                ? Duration.zero
                : nextBasedLen;
          } else {
            line.length = const Duration(seconds: 5);
          }
        }

        final lineEnd = line.start + line.length;
        final lastMainWordStart = line.words.isEmpty
            ? line.start
            : line.words.last.start;
        final mainFallbackEnd =
            line.bgStart != null &&
                line.bgStart! > lastMainWordStart &&
                line.bgStart! < lineEnd
            ? line.bgStart
            : lineEnd;
        _fillWordDurations(
          line.words,
          line.start,
          line.length,
          nextStart,
          fallbackEnd: mainFallbackEnd,
        );

        if (line.bgWords.isNotEmpty) {
          final bgStart = line.bgStart ?? line.bgWords.first.start;
          final bgEnd =
              line.bgEnd ?? line.bgWords.last.start + line.bgWords.last.length;
          final bgLength = bgEnd > bgStart ? bgEnd - bgStart : line.length;
          _fillWordDurations(
            line.bgWords,
            bgStart,
            bgLength,
            nextStart,
            fallbackEnd: bgEnd,
          );
        }
      }

      // 检测相邻行之间的时间间隙，自动插入间奏行
      final linesWithGaps = <TtmlLine>[];

      // 开头前奏：第一句歌词之前（0 秒起）的空白
      final openingDuration = lines.first.start;
      if (openingDuration >= const Duration(seconds: 5)) {
        linesWithGaps.add(TtmlLine(Duration.zero, openingDuration, const []));
      }

      for (int i = 0; i < lines.length; i++) {
        final line = lines[i];
        linesWithGaps.add(line);

        if (i < lines.length - 1) {
          final nextLine = lines[i + 1];
          final currentEnd = line.start + line.length;
          final gapStart = currentEnd;
          final gapDuration = nextLine.start - gapStart;

          // 如果间隙 >= 3 秒，插入间奏行
          if (gapDuration >= const Duration(seconds: 5)) {
            final transitionLine = TtmlLine(
              gapStart,
              gapDuration,
              const [],
              null,
            );
            linesWithGaps.add(transitionLine);
          }
        }
      }

      _assignTransitionAgentsFromFollowingLine(linesWithGaps);
      return Ttml(linesWithGaps, LyricFormat.local, ttml, isDuet);
    } catch (e, stack) {
      if (kDebugMode) {
        print('TTML parse failed: $e\n$stack');
      }
      return null;
    }
  }

  static bool _isBlankTransitionLine(TtmlLine line) {
    return line.words.isEmpty &&
        line.bgWords.isEmpty &&
        line.bgText == null &&
        line.bg == null;
  }

  static void _assignTransitionAgentsFromFollowingLine(List<TtmlLine> lines) {
    String? followingAgent;
    for (var i = lines.length - 1; i >= 0; i--) {
      final line = lines[i];
      if (!_isBlankTransitionLine(line)) {
        if (line.agent != null && line.agent!.isNotEmpty) {
          followingAgent = line.agent;
        }
        continue;
      }
      if (followingAgent != null) line.agent = followingAgent;
    }
  }

  static String _preformatTtml(String ttml) {
    return ttml.replaceAll('&nbsp;', '&#160;');
  }

  static String _decodeEntities(String text) {
    return text
        .replaceAll('&apos;', "'")
        .replaceAll('&quot;', '"')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&amp;', '&')
        .replaceAll('&#39;', "'")
        .replaceAll('&#x27;', "'");
  }

  static String _cleanText(String text) {
    var decoded = _decodeEntities(text);
    // 先把普通空白（含 XML 格式化产生的换行）序列替换为一个空格
    decoded = decoded.replaceAll(RegExp(r'[ \t\r\n]+'), ' ');
    // 把 <br/> 占位符换回真正的换行
    decoded = decoded.replaceAll('\u0001', '\n');
    return decoded.trim();
  }

  static String _cleanTimedText(String text) {
    var decoded = _decodeEntities(text);
    final hasLeadingSpace = RegExp(r'^[ \t\r\n]+').hasMatch(decoded);
    final hasTrailingSpace = RegExp(r'[ \t\r\n]+$').hasMatch(decoded);
    decoded = decoded.replaceAll(RegExp(r'[ \t\r\n]+'), ' ');
    decoded = decoded.replaceAll('\u0001', '\n');
    final trimmed = decoded.trim();
    if (trimmed.isEmpty) return '';
    return '${hasLeadingSpace ? ' ' : ''}$trimmed${hasTrailingSpace ? ' ' : ''}';
  }

  static bool _isMusicSymbolOnly(String text) {
    final content = text.trim();
    if (content.isEmpty) return true;
    return content.runes.every((c) {
      final char = String.fromCharCode(c);
      return char == ' ' || char == '\u00A0' || '♪♫♬♩♭♯♮☆★·.。…'.contains(char);
    });
  }

  static String _attr(XmlElement element, String name) {
    final direct = element.getAttribute(name);
    if (direct != null) return direct;
    final localName = name.contains(':') ? name.split(':').last : name;
    for (final attr in element.attributes) {
      if (attr.name.local == localName) return attr.value;
    }
    return '';
  }

  static bool _hasRole(XmlElement element, String role) {
    final r = _attr(element, 'role');
    if (r.isEmpty) return false;
    if (r == role) return true;
    return r.split(RegExp(r'\s+')).any((s) => s == role);
  }

  static Map<String, String> _parseAgentAlignment(XmlElement root) {
    final agents = root.descendantElements
        .where((e) => e.name.local == 'agent')
        .map((e) => _attr(e, 'id').ifBlank(() => _attr(e, 'xml:id')))
        .where((id) => id.isNotEmpty)
        .toList();
    final result = <String, String>{};
    for (int i = 0; i < agents.length; i++) {
      // 按声明顺序交替：第1位左、第2位右、第3位左……
      result[agents[i]] = i.isOdd ? 'v2' : 'v1';
    }
    return result;
  }

  static Map<String, String> _parseTimedTextMap(
    XmlElement root,
    String tag,
    String preferredLanguage,
  ) {
    final candidates = <String, List<_LocalizedText>>{};
    for (final container in root.descendantElements.where(
      (e) => e.name.local == tag,
    )) {
      for (final textElem in container.childElements.where(
        (e) => e.name.local == 'text',
      )) {
        final key = _attr(textElem, 'for');
        if (key.isEmpty) continue;
        final value = _cleanText(textElem.innerText);
        if (value.isNotEmpty) {
          candidates
              .putIfAbsent(key, () => [])
              .add(_LocalizedText(value, _inheritedLanguage(textElem)));
        }
      }
    }
    return candidates.map(
      (key, values) =>
          MapEntry(key, _selectLocalizedText(values, preferredLanguage)!.text),
    );
  }

  static String _inheritedLanguage(XmlElement element) {
    XmlElement? current = element;
    while (current != null) {
      final language = _attr(current, 'xml:lang').trim();
      if (language.isNotEmpty) return language;
      current = current.parentElement;
    }
    return '';
  }

  static _LocalizedText? _selectLocalizedText(
    Iterable<_LocalizedText> candidates,
    String preferredLanguage,
  ) {
    final values = candidates.toList();
    if (values.isEmpty) return null;

    final preferred = _normalizeLanguageTag(preferredLanguage);
    final exactTags = <String>{preferred};
    final chineseScript = _preferredChineseScript(preferred);
    if (chineseScript != null) exactTags.add(chineseScript);

    for (final tag in exactTags) {
      final match = values.where(
        (value) => _normalizeLanguageTag(value.language) == tag,
      );
      if (match.isNotEmpty) return match.first;
    }

    final languageCode = preferred.split('-').first;
    if (languageCode.isNotEmpty) {
      final match = values.where(
        (value) =>
            _normalizeLanguageTag(value.language).split('-').first ==
            languageCode,
      );
      if (match.isNotEmpty) return match.first;
    }

    final untagged = values.where((value) => value.language.trim().isEmpty);
    return untagged.isNotEmpty ? untagged.first : values.first;
  }

  static String _normalizeLanguageTag(String language) =>
      language.trim().replaceAll('_', '-').toLowerCase();

  static String? _preferredChineseScript(String language) {
    final parts = language.split('-');
    if (parts.firstOrNull != 'zh') return null;
    if (parts.contains('hans') || parts.contains('hant')) {
      return parts.contains('hant') ? 'zh-hant' : 'zh-hans';
    }
    if (parts.any(const {'tw', 'hk', 'mo'}.contains)) return 'zh-hant';
    if (parts.any(const {'cn', 'sg'}.contains)) return 'zh-hans';
    return null;
  }

  static Map<String, _TtmlPronunciation> _parseTransliterations(
    XmlElement root,
  ) {
    final result = <String, _TtmlPronunciation>{};
    for (final container in root.descendantElements.where(
      (e) => e.name.local == 'transliteration',
    )) {
      for (final textElem in container.childElements.where(
        (e) => e.name.local == 'text',
      )) {
        final key = _attr(textElem, 'for');
        if (key.isEmpty) continue;
        final words = <SyncLyricWord>[];
        for (final span in textElem.childElements.where(
          (e) => e.name.local == 'span',
        )) {
          if (_hasRole(span, 'x-bg')) continue;
          final value = _removeBgParentheses(
            _decodeEntities(
              span.innerText,
            ).replaceAll(RegExp(r'[ \t\r\n]+'), ' ').trim(),
          );
          if (value.isEmpty) continue;
          final start = _parseTime(_attr(span, 'begin'));
          final end = _parseTime(_attr(span, 'end'));
          if (start != null) {
            words.add(
              SyncLyricWord(
                start,
                end != null ? end - start : Duration.zero,
                value,
                hasExplicitEnd: end != null,
              ),
            );
          }
        }
        final backgroundText = _removeBgParentheses(
          _collectRoleText(textElem, 'x-bg'),
        );
        final plainText = _removeBgParentheses(
          _collectTextExcludingRole(textElem, 'x-bg'),
        );
        if (plainText.isNotEmpty ||
            words.isNotEmpty ||
            backgroundText.isNotEmpty) {
          result[key] = _TtmlPronunciation(
            text: plainText,
            words: words,
            backgroundText: backgroundText.isNotEmpty ? backgroundText : null,
          );
        }
      }
    }
    return result;
  }

  static TtmlLine? _parseParagraph(
    XmlElement p,
    String? separator, {
    required Map<String, String> agentAlignment,
    required Map<String, String> translations,
    required Map<String, _TtmlPronunciation> transliterations,
    required String preferredLanguage,
  }) {
    final begin = _parseTime(_attr(p, 'begin'));
    if (begin == null) return null;
    // 只写 dur 时按 begin + dur 补齐；end 与 dur 同时存在时以 end 为准。
    final explicitEnd = _parseTime(_attr(p, 'end'));
    final dur = _parseTime(_attr(p, 'dur'));
    final end = explicitEnd != null && explicitEnd > begin
        ? explicitEnd
        : (dur != null && dur > Duration.zero ? begin + dur : null);
    final key = _attr(p, 'key').ifBlank(() => _attr(p, 'itunes:key'));
    final agent = _attr(p, 'agent').ifBlank(() => _attr(p, 'ttm:agent'));
    final resolvedAgent = agentAlignment[agent] ?? agent;

    final children = p.children.toList();
    if (children.isEmpty ||
        children.every((c) => c is XmlText && _cleanText(c.value).isEmpty)) {
      final text = _cleanText(p.innerText);
      final duration = end != null ? end - begin : Duration.zero;

      // 长时间空白段落保留为间奏/过渡行
      if (text.isEmpty || _isMusicSymbolOnly(text)) {
        if (duration >= const Duration(seconds: 3)) {
          final line = TtmlLine(begin, duration, const [], null);
          if (resolvedAgent.isNotEmpty) line.agent = resolvedAgent;
          return line;
        }
        return null;
      }

      final parts = separator != null ? text.split(separator) : [text];
      final wordContent = parts.first.trim();
      final translation = parts.length > 1
          ? parts.sublist(1).join(separator ?? '').trim()
          : null;

      final line = TtmlLine(begin, duration, [
        SyncLyricWord(begin, Duration.zero, wordContent),
      ], translation?.isNotEmpty == true ? translation : null);
      if (resolvedAgent.isNotEmpty) line.agent = resolvedAgent;
      return line;
    }

    final mainNodes = <XmlNode>[];
    final translationSpans = <XmlElement>[];
    XmlElement? bgSpan;
    final romanSpans = <XmlElement>[];

    for (final child in children) {
      if (child is XmlElement) {
        if (_hasRole(child, 'x-translation') && !_hasRole(child, 'x-bg')) {
          translationSpans.add(child);
        } else if (_hasRole(child, 'x-bg')) {
          bgSpan = child;
        } else if (_hasRole(child, 'x-roman')) {
          romanSpans.add(child);
        } else {
          mainNodes.add(child);
        }
      } else if (child is XmlText) {
        // 保留 span 之间的空格、标点等文本节点
        mainNodes.add(child);
      }
    }

    final words = <SyncLyricWord>[];
    final text = _collectMainText(mainNodes, words, end, parentBegin: begin);
    _mergeConsecutiveWords(words);

    final inlineTranslation = _selectLocalizedText(
      translationSpans
          .map(
            (span) => _LocalizedText(
              _cleanText(span.innerText),
              _inheritedLanguage(span),
            ),
          )
          .where(
            (value) => value.text.isNotEmpty && !_isMusicSymbolOnly(value.text),
          ),
      preferredLanguage,
    )?.text;
    final String? lineTranslation = translations[key] != null
        ? _cleanText(translations[key]!)
        : null;

    final romanText = romanSpans
        .map((s) => _cleanText(s.innerText))
        .where((t) => t.isNotEmpty && !_isMusicSymbolOnly(t))
        .join(' ');

    final transf = transliterations[key];
    String? pronunciation;
    if (romanText.isNotEmpty) {
      pronunciation = romanText;
    } else if (transf != null &&
        transf.text.replaceAll(RegExp(r'[()（）]'), '').trim().isNotEmpty) {
      pronunciation = _removeBgParentheses(transf.text);
    } else if (transf != null && transf.words.isNotEmpty) {
      pronunciation = transf.words.map((w) => w.content).join();
    }
    if (pronunciation != null && pronunciation.isEmpty) pronunciation = null;

    String? translation = inlineTranslation?.isNotEmpty == true
        ? inlineTranslation
        : lineTranslation;
    if (translation != null && translation.isEmpty) translation = null;

    final duration = end != null ? end - begin : Duration.zero;
    // 纯文本段落没有 span，补一个整行词，否则 content 为空。
    if (words.isEmpty && text.isNotEmpty && !_isMusicSymbolOnly(text)) {
      words.add(SyncLyricWord(begin, duration, text));
    }
    if (text.isEmpty &&
        bgSpan == null &&
        translation == null &&
        pronunciation == null) {
      // 非空子元素但最终无歌词内容（如仅时间标签的段落），保留为间奏行
      if (duration >= const Duration(seconds: 3)) {
        final line = TtmlLine(begin, duration, const [], null);
        if (resolvedAgent.isNotEmpty) line.agent = resolvedAgent;
        return line;
      }
      return null;
    }

    final line = TtmlLine(begin, duration, words, translation);
    line.romanLyric = pronunciation;
    if (resolvedAgent.isNotEmpty) line.agent = resolvedAgent;

    if (bgSpan != null) {
      _parseBackground(
        bgSpan,
        line,
        end,
        translations[key],
        parentBegin: begin,
        preferredLanguage: preferredLanguage,
        fallbackRoman: transf?.backgroundText,
      );
    }

    return line;
  }

  static String _collectMainText(
    List<XmlNode> nodes,
    List<SyncLyricWord> words,
    Duration? fallbackEnd, {
    Duration parentBegin = Duration.zero,
    bool Function(XmlElement)? skipElement,
  }) {
    final buffer = StringBuffer();
    for (int i = 0; i < nodes.length; i++) {
      final separator = _wordSeparatorAfter(nodes, i);
      _collectMainTextFromNode(
        nodes[i],
        words,
        buffer,
        fallbackEnd,
        parentBegin,
        separator,
        skipElement,
      );
    }
    return _cleanText(buffer.toString());
  }

  /// 判断当前节点后是否需要加一个词间隔空格。
  /// 仅当相邻的下一个节点是空白文本节点，且该空白节点之后还有非空内容时才返回空格。
  static String _wordSeparatorAfter(List<XmlNode> nodes, int index) {
    if (index + 1 >= nodes.length) return '';
    final next = nodes[index + 1];
    if (next is! XmlText) return '';
    if (!RegExp(r'^[ \t\r\n]+$').hasMatch(next.value)) return '';

    for (int i = index + 2; i < nodes.length; i++) {
      final node = nodes[i];
      if (node is XmlElement) {
        if (node.name.local == 'br') return '';
        return ' ';
      }
      if (node is XmlText && !RegExp(r'^[ \t\r\n]*$').hasMatch(node.value)) {
        return ' ';
      }
    }
    return '';
  }

  static void _collectMainTextFromNode(
    XmlNode node,
    List<SyncLyricWord> words,
    StringBuffer buffer,
    Duration? fallbackEnd,
    Duration parentBegin,
    String trailingSpace,
    bool Function(XmlElement)? skipElement, {
    StringBuffer? pending,
  }) {
    if (node is XmlText) {
      final text = _decodeEntities(node.value);
      buffer.write(text);
      pending?.write(text);
      return;
    }

    if (node is! XmlElement) return;
    final element = node;
    if (skipElement?.call(element) == true) return;

    // <br/> 用占位符标记，最后 _cleanText 会换回真正的换行
    if (element.name.local == 'br') {
      if (words.isNotEmpty) {
        final last = words.last;
        words[words.length - 1] = SyncLyricWord(
          last.start,
          last.length,
          '${last.content}\n',
          hasExplicitEnd: last.hasExplicitEnd,
        );
      }
      buffer.write('\u0001');
      return;
    }

    // 先检查当前元素自己是否有 begin 属性（例如顶层 <span>）
    final rawBegin = _attr(element, 'begin');
    final parsedBegin = _parseTime(rawBegin);
    if (parsedBegin != null) {
      final actualBegin = _isOffsetTime(rawBegin)
          ? parentBegin + parsedBegin
          : parsedBegin;
      final parsedEnd = _parseTime(_attr(element, 'end'));
      final actualEnd = parsedEnd != null && _isOffsetTime(_attr(element, 'end'))
          ? parentBegin + parsedEnd
          : parsedEnd;

      final children = element.children.toList();
      if (children.any(
        (child) =>
            child is XmlElement &&
            (_parseTime(_attr(child, 'begin')) != null ||
                _hasTimedDescendant(child)),
      )) {
        _collectNestedTimedText(
          children,
          words,
          buffer,
          actualBegin,
          actualEnd ?? fallbackEnd,
          skipElement,
          pending ?? StringBuffer(),
        );
        return;
      }

      final inner = StringBuffer();
      _collectRawText(element, inner);
      final text = _cleanTimedText(inner.toString());
      final wordText = text + trailingSpace;
      if (wordText.isNotEmpty) {
        final hasValidExplicitEnd =
            actualEnd != null && actualEnd >= actualBegin;
        words.add(
          SyncLyricWord(
            actualBegin,
            hasValidExplicitEnd ? actualEnd - actualBegin : Duration.zero,
            wordText,
            hasExplicitEnd: hasValidExplicitEnd,
          ),
        );
      }
      buffer.write(wordText);
      return; // 已处理，不再遍历子元素
    }

    // 如果当前元素没有 begin，则遍历其子元素
    final children = element.children.toList();
    for (int i = 0; i < children.length; i++) {
      final childTrailing = _wordSeparatorAfter(children, i);
      _collectMainTextFromNode(
        children[i],
        words,
        buffer,
        fallbackEnd,
        parentBegin,
        childTrailing,
        skipElement,
        pending: pending,
      );
    }
  }

  /// 嵌套 span 各自带时间时，按子元素切词，纯文本按父元素时间兜底
  static void _collectNestedTimedText(
    List<XmlNode> children,
    List<SyncLyricWord> words,
    StringBuffer buffer,
    Duration parentBegin,
    Duration? fallbackEnd,
    bool Function(XmlElement)? skipElement,
    StringBuffer pending,
  ) {
    final parentEnd = fallbackEnd;
    var cursor = parentBegin;
    for (int i = 0; i < children.length; i++) {
      final child = children[i];
      final childBegin = child is XmlElement
          ? _parseTime(_attr(child, 'begin'))
          : null;
      final childTrailing = _wordSeparatorAfter(children, i);
      if (childBegin == null) {
        _collectMainTextFromNode(
          child,
          words,
          buffer,
          parentEnd,
          parentBegin,
          childTrailing,
          skipElement,
          pending: pending,
        );
        continue;
      }
      final actualChildBegin = _isOffsetTime(_attr(child as XmlElement, 'begin'))
          ? parentBegin + childBegin
          : childBegin;
      _flushPendingWord(words, pending, cursor, actualChildBegin);
      if (actualChildBegin > cursor) cursor = actualChildBegin;
      final before = words.length;
      _collectMainTextFromNode(
        child,
        words,
        buffer,
        parentEnd,
        parentBegin,
        childTrailing,
        skipElement,
        pending: pending,
      );
      if (words.length > before) {
        final last = words.last;
        final lastEnd = last.start + last.length;
        if (last.hasExplicitEnd && lastEnd > cursor) cursor = lastEnd;
      }
    }
    _flushPendingWord(words, pending, cursor, parentEnd);
  }

  /// 把嵌套结构里累积的纯文本补成一个词，区间由父元素时间和相邻子元素时间决定
  static void _flushPendingWord(
    List<SyncLyricWord> words,
    StringBuffer pending,
    Duration start,
    Duration? end,
  ) {
    final text = _cleanTimedText(pending.toString());
    pending.clear();
    if (text.isEmpty) return;
    final hasEnd = end != null && end >= start;
    words.add(
      SyncLyricWord(
        start,
        hasEnd ? end - start : Duration.zero,
        text,
        hasExplicitEnd: hasEnd,
      ),
    );
  }

  /// 元素下是否有自带 begin 的后代
  static bool _hasTimedDescendant(XmlElement element) {
    for (final child in element.children) {
      if (child is! XmlElement) continue;
      if (_parseTime(_attr(child, 'begin')) != null) return true;
      if (_hasTimedDescendant(child)) return true;
    }
    return false;
  }

  static void _collectRawText(XmlElement element, StringBuffer buffer) {
    for (final child in element.children) {
      if (child is XmlText) {
        buffer.write(_decodeEntities(child.value));
      } else if (child is XmlElement) {
        _collectRawText(child, buffer);
      }
    }
  }

  static String _collectRoleText(XmlElement root, String role) {
    final parts = <String>[];

    void visit(XmlElement element) {
      for (final child in element.childElements) {
        if (_hasRole(child, role)) {
          final text = _cleanText(child.innerText);
          if (text.isNotEmpty) parts.add(text);
        } else {
          visit(child);
        }
      }
    }

    visit(root);
    return parts.join(' ');
  }

  static String _collectTextExcludingRole(XmlElement root, String role) {
    final buffer = StringBuffer();

    void visit(XmlElement element) {
      for (final child in element.children) {
        if (child is XmlText) {
          buffer.write(_decodeEntities(child.value));
        } else if (child is XmlElement && !_hasRole(child, role)) {
          visit(child);
        }
      }
    }

    visit(root);
    return _cleanText(buffer.toString());
  }

  static void _parseBackground(
    XmlElement bgSpan,
    TtmlLine line,
    Duration? fallbackEnd,
    String? fallbackTranslation, {
    required Duration parentBegin,
    required String preferredLanguage,
    String? fallbackRoman,
  }) {
    final bgWords = <SyncLyricWord>[];
    final bgBegin =
        _parseElementTime(bgSpan, 'begin', parentBegin: parentBegin) ??
        parentBegin;

    // 排除翻译子节点，让 inner span 各自成为独立词
    final bgChildren = bgSpan.children.where((child) {
      if (child is XmlElement &&
          (_hasRole(child, 'x-translation') || _hasRole(child, 'x-roman'))) {
        return false;
      }
      return true;
    }).toList();
    final bgText = _collectMainText(
      bgChildren,
      bgWords,
      fallbackEnd,
      parentBegin: bgBegin,
      skipElement: (element) =>
          _hasRole(element, 'x-translation') || _hasRole(element, 'x-roman'),
    );
    _mergeConsecutiveWords(bgWords);

    var bgRoman = _collectRoleText(bgSpan, 'x-roman');
    if (bgRoman.isEmpty) bgRoman = fallbackRoman ?? '';

    final translationChildren = bgSpan.childElements
        .where((e) => _hasRole(e, 'x-translation'))
        .toList();
    var bgTranslation =
        _selectLocalizedText(
          translationChildren
              .map(
                (element) => _LocalizedText(
                  _cleanText(element.innerText),
                  _inheritedLanguage(element),
                ),
              )
              .where((value) => value.text.isNotEmpty),
          preferredLanguage,
        )?.text ??
        '';
    if (bgTranslation.isEmpty) bgTranslation = fallbackTranslation ?? '';
    if (bgTranslation.isEmpty) bgTranslation = '';

    final cleanedBgText = _removeBgParentheses(bgText);
    final cleanedBgWords = bgWords
        .map(
          (w) => SyncLyricWord(
            w.start,
            w.length,
            w.content.replaceAll(RegExp(r'[()（）]'), ''),
            hasExplicitEnd: w.hasExplicitEnd,
          ),
        )
        .where((w) => w.content.isNotEmpty)
        .toList();

    var finalBgText = cleanedBgText;
    if (bgTranslation.isNotEmpty && finalBgText.contains(bgTranslation)) {
      finalBgText = finalBgText.replaceAll(bgTranslation, '').trim();
      for (final w in cleanedBgWords) {
        w.content = w.content.replaceAll(bgTranslation, '').trim();
      }
    }

    final parsedBgStart =
        _parseElementTime(bgSpan, 'begin', parentBegin: parentBegin) ?? bgBegin;
    final rawBgEnd = _parseElementTime(bgSpan, 'end', parentBegin: parentBegin);
    final parsedBgEnd = rawBgEnd != null && rawBgEnd >= parsedBgStart
        ? rawBgEnd
        : fallbackEnd;
    if (cleanedBgWords.isEmpty &&
        finalBgText.isNotEmpty &&
        parsedBgEnd != null &&
        parsedBgEnd > parsedBgStart) {
      cleanedBgWords.add(
        SyncLyricWord(
          parsedBgStart,
          parsedBgEnd - parsedBgStart,
          finalBgText,
          hasExplicitEnd: rawBgEnd != null && rawBgEnd >= parsedBgStart,
        ),
      );
    }

    line.bgStart = parsedBgStart;
    line.bgEnd = parsedBgEnd;
    line.bgText = finalBgText.isNotEmpty ? finalBgText : null;
    line.bgWords = cleanedBgWords;
    line.bgTranslation = bgTranslation.isNotEmpty ? bgTranslation : null;
    if (finalBgText.isNotEmpty) {
      line.bg = BackgroundVocal(
        text: finalBgText,
        words: cleanedBgWords,
        start: line.bgStart ?? Duration.zero,
        end: line.bgEnd ?? Duration.zero,
        translation: bgTranslation.isNotEmpty ? bgTranslation : null,
        romanLyric: bgRoman.isNotEmpty ? bgRoman : null,
      );
    }
  }

  static void _mergeConsecutiveWords(List<SyncLyricWord> words) {
    if (words.length <= 1) return;
    int wi = 0;
    while (wi < words.length - 1) {
      final cur = words[wi];
      final next = words[wi + 1];
      final curEnd = cur.content.endsWith(' ') || cur.content.endsWith('\n');
      final nextStart =
          next.content.startsWith(' ') || next.content.startsWith('\n');
      if (!curEnd && !nextStart) {
        // 只合并拉丁词碎片，CJK/假名保留源时间轴
        if (!_canMergeAsLatinWord(cur.content, next.content)) {
          wi++;
          continue;
        }
        // 用 span 原始 begin/end 判断时间连续性，超过 100ms 间隔不合并
        final gap = next.start - (cur.start + cur.length);
        if (gap > const Duration(milliseconds: 100)) {
          wi++;
          continue;
        }
        final mergedEnd = next.start + next.length;
        final mergedLen = mergedEnd - cur.start;
        words[wi] = SyncLyricWord(
          cur.start,
          mergedLen.isNegative ? Duration.zero : mergedLen,
          '${cur.content}${next.content}',
          hasExplicitEnd: next.hasExplicitEnd,
        )..isMerged = true;
        words.removeAt(wi + 1);
      } else {
        wi++;
      }
    }
  }

  static bool _canMergeAsLatinWord(String current, String next) {
    final currentText = current.trim();
    final nextText = next.trim();
    if (currentText.isEmpty || nextText.isEmpty) return false;
    if (_containsCjkKanaOrHangul(currentText) ||
        _containsCjkKanaOrHangul(nextText)) {
      return false;
    }
    return _containsLatinLetter(currentText) && _containsLatinLetter(nextText);
  }

  static bool _containsLatinLetter(String text) {
    return text.runes.any(
      (c) =>
          (c >= 0x41 && c <= 0x5A) ||
          (c >= 0x61 && c <= 0x7A) ||
          (c >= 0x00C0 && c <= 0x024F),
    );
  }

  static bool _containsCjkKanaOrHangul(String text) {
    return text.runes.any(
      (c) =>
          (c >= 0x3040 && c <= 0x30FF) ||
          (c >= 0x3400 && c <= 0x9FFF) ||
          (c >= 0xAC00 && c <= 0xD7AF),
    );
  }

  static void _fillWordDurations(
    List<SyncLyricWord> words,
    Duration lineStart,
    Duration lineLength,
    Duration? nextLineStart, {
    Duration? fallbackEnd,
  }) {
    if (words.isEmpty) return;
    final inferredLineEnd = fallbackEnd ?? (lineStart + lineLength);
    for (int j = 0; j < words.length; j++) {
      final curr = words[j];
      if (curr.hasExplicitEnd) continue;
      final nextWordStart = j < words.length - 1 ? words[j + 1].start : null;
      final end = nextWordStart ?? inferredLineEnd;
      final d = end - curr.start;
      curr.length = d.isNegative
          ? Duration.zero
          : (d < const Duration(milliseconds: 50)
                ? const Duration(milliseconds: 50)
                : d);
    }
  }

  static Duration? _parseTime(String time) {
    time = time.trim();
    if (time.isEmpty) return null;

    // 时:分:秒 或 分:秒（绝对时间）
    if (time.contains(':')) {
      final parts = time.split(':');
      if (parts.length == 3) {
        final hours = double.tryParse(parts[0]) ?? 0;
        final minutes = double.tryParse(parts[1]) ?? 0;
        final seconds = _parseSeconds(parts[2]);
        return Duration(
          milliseconds: ((hours * 3600 + minutes * 60 + seconds) * 1000)
              .round(),
        );
      } else if (parts.length == 2) {
        final minutes = double.tryParse(parts[0]) ?? 0;
        final seconds = _parseSeconds(parts[1]);
        return Duration(
          milliseconds: ((minutes * 60 + seconds) * 1000).round(),
        );
      }
    }

    // 毫秒：500ms
    final msMatch = RegExp(r'^(\d+(?:\.\d+)?)ms$').firstMatch(time);
    if (msMatch != null) {
      final ms = double.tryParse(msMatch.group(1)!) ?? 0;
      return Duration(milliseconds: ms.round());
    }

    // 秒：1.5s
    final sMatch = RegExp(r'^(\d+(?:\.\d+)?)s$').firstMatch(time);
    if (sMatch != null) {
      final seconds = double.tryParse(sMatch.group(1)!) ?? 0;
      return Duration(milliseconds: (seconds * 1000).round());
    }

    // 小时：1.5h
    final hMatch = RegExp(r'^(\d+(?:\.\d+)?)h$').firstMatch(time);
    if (hMatch != null) {
      final hours = double.tryParse(hMatch.group(1)!) ?? 0;
      return Duration(milliseconds: (hours * 3600 * 1000).round());
    }

    // 分钟：1.5m
    final mMatch = RegExp(r'^(\d+(?:\.\d+)?)m$').firstMatch(time);
    if (mMatch != null) {
      final minutes = double.tryParse(mMatch.group(1)!) ?? 0;
      return Duration(milliseconds: (minutes * 60 * 1000).round());
    }

    // 帧：f1200（默认 30fps）
    final fMatch = RegExp(r'^(\d+)f$').firstMatch(time);
    if (fMatch != null) {
      final frames = int.tryParse(fMatch.group(1)!) ?? 0;
      const fps = 30;
      return Duration(milliseconds: (frames / fps * 1000).round());
    }

    // 纯数字秒
    final seconds = double.tryParse(time);
    if (seconds != null) {
      return Duration(milliseconds: (seconds * 1000).round());
    }

    return null;
  }

  /// 判断 TTML 时间是否为 offset 形式（需要叠加父元素开始时间）
  static bool _isOffsetTime(String time) {
    return RegExp(r'^\d+(?:\.\d+)?(?:ms|h|m|s|f)$').hasMatch(time.trim());
  }

  static Duration? _parseElementTime(
    XmlElement element,
    String name, {
    Duration parentBegin = Duration.zero,
  }) {
    final raw = _attr(element, name);
    final parsed = _parseTime(raw);
    if (parsed == null) return null;
    return _isOffsetTime(raw) ? parentBegin + parsed : parsed;
  }

  static double _parseSeconds(String s) {
    s = s.trim();
    if (s.contains('.')) {
      return double.tryParse(s) ?? 0.0;
    }
    return double.tryParse(s) ?? 0.0;
  }

  static String _removeBgParentheses(String text) {
    return text.replaceAll(RegExp(r'[()（）]'), '').trim();
  }
}

class TtmlLine extends SyncLyricLine {
  TtmlLine(super.start, super.length, super.words, [super.translation]);
}

class TtmlWord extends SyncLyricWord {
  TtmlWord(super.start, super.length, super.content);
}

class _TtmlPronunciation {
  final String text;
  final List<SyncLyricWord> words;
  final String? backgroundText;

  const _TtmlPronunciation({
    required this.text,
    required this.words,
    this.backgroundText,
  });
}

class _LocalizedText {
  const _LocalizedText(this.text, this.language);

  final String text;
  final String language;
}

extension on String {
  String ifBlank(String Function() orElse) {
    return isNotEmpty ? this : orElse();
  }
}
