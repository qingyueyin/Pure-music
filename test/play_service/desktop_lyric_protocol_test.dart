// 宿主（本仓库）→ 桌面歌词进程 的行 JSON 协议契约。
//
// 对端是 pure-player-lyric-rust 的 Rust 实现，消费点在 `src/window/legacy.rs` 的
// `handle_line`，字段名由各结构体的 `serde(rename_all = "camelCase")` 决定
// （`src/protocol.rs`、`src/model.rs`、`src/config.rs`、`src/window/legacy.rs`）。
// 这里把「消息类型名 + 字段名 + 单位」逐个钉住：宿主改一个键，Rust 侧只会 serde 失败并打一行
// eprintln，桌面歌词就静静不动了 —— 没有测试根本发现不了。
//
// 顺带覆盖行分帧器：宿主按 '\n' 分帧，进程一次 read 可能拿到半行或几行拼在一起。
import 'dart:convert';

import 'package:desktop_lyric/message.dart';
import 'package:flutter_test/flutter_test.dart';

/// Rust `handle_line` 认的消息类型。加一个分支必须两边同时改。
const _rustHandledTypes = <String>{
  'LyricLineChangedMessage',
  'LyricProgressChangedMessage',
  'NowPlayingChangedMessage',
  'NextSongPreviewMessage',
  'FullLyricChangedMessage',
  'ThemeChangedMessage',
  'DesktopLyricConfigMessage',
  'PlayerStateChangedMessage',
  'UnlockMessage',
};

Map<String, dynamic> _envelope(Message message) =>
    json.decode(message.buildMessageJson()) as Map<String, dynamic>;

void main() {
  test('消息类型名与 Rust 侧分支一一对应', () {
    final messages = <Message>[
      const LyricLineChangedMessage('走马', Duration(milliseconds: 2400)),
      const LyricProgressChangedMessage(1200, 1700000000000, 1.0, true),
      const NowPlayingChangedMessage('Die With A Smile', 'Lady Gaga', 'X'),
      const NextSongPreviewMessage('下一首', '某人'),
      const FullLyricChangedMessage(<FullLyricLine>[]),
      const ThemeChangedMessage(true, 0xFF6750A4, 0xFF1C1B1F, 0xFFE6E1E5),
      const DesktopLyricConfigMessage(lyricFontSize: 42),
      const PlayerStateChangedMessage(false),
      const UnlockMessage(),
    ];
    final emitted = messages
        .map((message) => _envelope(message)['type'] as String)
        .toSet();
    expect(emitted, _rustHandledTypes);
  });

  test('InitArgs 是 echo 参数，字段名对齐 Rust protocol::InitArgs', () {
    final json = const InitArgsMessage(
      true,
      'Die With A Smile',
      'Lady Gaga',
      'Single',
      true,
      0xFF6750A4,
      0xFF1C1B1F,
      0xFFE6E1E5,
    ).toJson();
    expect(json.keys.toSet(), <String>{
      'isPlaying',
      'title',
      'artist',
      'album',
      'darkMode',
      'primary',
      'surfaceContainer',
      'onSurface',
    });
  });

  test('歌词行 length 走微秒，字段名对齐 Rust model::LyricLine', () {
    final envelope = _envelope(
      const LyricLineChangedMessage(
        'Cuz you already know what',
        Duration(milliseconds: 2400),
        '因为你已经知道你对我的情谊',
        <LyricWord>[LyricWord(0, 300, 'Cuz'), LyricWord(300, 500, 'you')],
        1200,
        'And our love is the only war',
        '值得为此奋斗的',
        null,
        '我为爱你而战',
        null,
        true,
        7,
        2300,
        260,
        32,
      ),
    );
    final message = envelope['message'] as Map<String, dynamic>;
    // Rust 侧注释就写着「线协议单位：微秒」，写成毫秒逐字动画会快 1000 倍。
    expect(message['length'], 2400000);
    expect(message.keys, containsAll(<String>[
      'content',
      'translation',
      'romanLyric',
      'length',
      'words',
      'progressMs',
      'nextContent',
      'nextTranslation',
      'nextRomanLyric',
      'nextWords',
      'isWordByWord',
      'lineId',
      'highlightDeadlineMs',
      'highlightCatchUpDurationMs',
      'highlightFinishLeadMs',
    ]));
    final words = (message['words'] as List).cast<Map<String, dynamic>>();
    expect(words.first.keys.toSet(), <String>{
      'startMs',
      'lengthMs',
      'content',
    });

    // 宿主自己也要能读回来（预览态/回放会复用同一批模型）。
    final restored = LyricLineChangedMessage.fromJson(message);
    expect(restored.length, const Duration(milliseconds: 2400));
    expect(restored.words!.length, 2);
    expect(restored.isWordByWord, isTrue);
    expect(restored.highlightCatchUpDurationMs, 260);
  });

  test('进度快照字段名对齐 Rust model::ProgressSnapshot', () {
    final message =
        _envelope(
              const LyricProgressChangedMessage(1200, 1700000000000, 1.0, true),
            )['message']
            as Map<String, dynamic>;
    expect(message.keys.toSet(), <String>{
      'progressMs',
      'sampledAtMs',
      'playbackRate',
      'playing',
    });
    final restored = LyricProgressChangedMessage.fromJson(message);
    expect(restored.progressMs, 1200);
    expect(restored.playbackRate, 1.0);
  });

  test('控制事件用整数码点，Rust 侧按 i32 解析', () {
    for (final event in ControlEvent.values) {
      final message =
          _envelope(ControlEventMessage(event))['message']
              as Map<String, dynamic>;
      expect(message['event'], event.code);
      expect(ControlEventMessage.fromJson(message).event, event);
    }
  });

  test('主题消息字段名对齐 Rust model::Theme', () {
    final message =
        _envelope(
              const ThemeChangedMessage(true, 1, 2, 3),
            )['message']
            as Map<String, dynamic>;
    expect(message, <String, dynamic>{
      'darkMode': true,
      'primary': 1,
      'surfaceContainer': 2,
      'onSurface': 3,
    });
  });

  test('配置消息只发非空字段，且是 camelCase', () {
    final message =
        _envelope(
              const DesktopLyricConfigMessage(
                lyricFontSize: 42,
                showDoubleLine: true,
                playedColor: 0xFF112233,
                strokeColor: 0xD9000000,
              ),
            )['message']
            as Map<String, dynamic>;
    expect(message.keys.toSet(), <String>{
      'lyricFontSize',
      'showDoubleLine',
      'playedColor',
      'strokeColor',
    });
    final restored = DesktopLyricConfigMessage.fromJson(message);
    expect(restored.lyricFontSize, 42);
    expect(restored.showDoubleLine, isTrue);
    expect(restored.playedColor, 0xFF112233);
    expect(restored.strokeColor, 0xD9000000);
  });

  test('分帧器按行切分，跨块拼接、丢掉空行与行尾 CR', () {
    final decoder = MessageFrameDecoder();
    final lines = <String>[];
    decoder.add('{"type":"A"}\n{"type":', lines.add);
    expect(lines, <String>['{"type":"A"}']);
    decoder.add('"B"}\r\n\n  \n', lines.add);
    expect(lines, <String>['{"type":"A"}', '{"type":"B"}']);
  });

  test('分帧器缓冲超限时回调，截断后仍能继续分帧', () {
    var overflows = 0;
    final decoder = MessageFrameDecoder(
      maxBufferLength: 32,
      onOverflow: () => overflows++,
    );
    final lines = <String>[];
    decoder.add('x' * 40, lines.add);
    expect(overflows, 1);
    expect(lines, isEmpty);
    decoder.add('\n{"type":"C"}\n', lines.add);
    expect(lines.last, '{"type":"C"}');
  });
}
