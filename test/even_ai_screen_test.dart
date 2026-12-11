import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/g1/even_ai.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/lens_screen.dart';
import 'package:g1_extended/services/even_ai_screen.dart';
import 'package:g1_extended/services/glasses_teleprompter.dart';

/// Glasses as the firmware 1.6.6 was analysed to behave: `54 01` is
/// answered C9 on both temples whatever happens, only the right one ends
/// the session, `55` says whether one is open, `39` what the lens shows.
class _Glasses implements TeleprompterLink {
  bool session = true;
  int? screen = LensScreen.evenAi;

  /// Whether status 0 on the right temple ends the session.
  bool rightEnds = true;

  /// Answer to `54 01` from the left temple.
  List<int>? Function(Uint8List frame) left = _ok;

  final List<(GlassSide, Uint8List)> sent = [];

  static List<int>? _ok(Uint8List frame) =>
      [0x54, 0x07, 0x00, frame[3], 0x01, 0xC9, frame[5]];

  @override
  bool isConnected = true;

  @override
  Future<bool> write(GlassSide side, Uint8List frame) async {
    sent.add((side, frame));
    return isConnected;
  }

  @override
  Future<List<int>?> exchange(
    GlassSide side,
    Uint8List frame, {
    required bool Function(List<int> reply) accept,
    required Duration timeout,
  }) async {
    sent.add((side, frame));
    final right = side == GlassSide.right;
    final List<int>? reply = switch (frame[0]) {
      EvenAiProtocol.command when !right => left(frame),
      EvenAiProtocol.command => () {
          if (frame[5] == 0x00 && session && rightEnds) {
            session = false;
            screen = LensScreen.idle;
          }
          return _ok(frame);
        }(),
      EvenAiProtocol.heartbeatCommand =>
        [0x55, 0x07, 0x00, frame[3], 0x05, session ? 0xC9 : 0xCA, frame[5]],
      LensScreen.command => screen == null
          ? null
          : [0x39, 0x05, 0x00, frame[3], 0x01, screen!],
      _ => null,
    };
    return reply != null && accept(reply) ? reply : null;
  }

  List<String> get trace => [
        for (final (side, frame) in sent)
          '${side.name[0]}${frame[0].toRadixString(16)}',
      ];
}

void main() {
  test('the official exitAI frame: status 0', () {
    expect(EvenAiProtocol.exit(seq: 3), [0x54, 0x06, 0x00, 0x03, 0x01, 0x00]);
    expect(EvenAiProtocol.exit(seq: 300)[3], 300 % 255);
  });

  test('the AI heartbeat says whether a session is open', () {
    expect(EvenAiProtocol.heartbeat(seq: 4), [0x55, 0x06, 0x00, 4, 0x05, 4]);
    expect(EvenAiProtocol.sessionOpen([0x55, 7, 0, 4, 5, 0xC9, 4]), isTrue);
    expect(EvenAiProtocol.sessionOpen([0x55, 7, 0, 4, 5, 0xCA, 4]), isFalse);
    expect(EvenAiProtocol.sessionOpen(null), isNull);
  });

  test('an open session is ended left then right, and seen to end', () async {
    final glasses = _Glasses();
    expect(await EvenAiScreen(link: glasses).close(), isTrue);
    expect(glasses.trace, ['r55', 'l54', 'r54', 'r55']);
  });

  test('without a session, a text still on the lens is not taken for closed',
      () async {
    final glasses = _Glasses()
      ..session = false
      ..screen = LensScreen.text;
    expect(await EvenAiScreen(link: glasses).close(), isFalse,
        reason: 'status 0 does not close a 4E text: the caller sends 18');
    expect(glasses.trace, ['r55', 'r39']);
  });

  test('without a session, another screen on the lens is left alone',
      () async {
    final glasses = _Glasses()
      ..session = false
      ..screen = LensScreen.teleprompter;
    expect(await EvenAiScreen(link: glasses).close(), isTrue);
    expect(glasses.trace, ['r55', 'r39']);
  });

  test('a C9 to status 0 is not enough: a session still open is a failure',
      () async {
    final glasses = _Glasses()..rightEnds = false;
    expect(await EvenAiScreen(link: glasses).close(), isFalse);
    expect(glasses.trace, ['r55', 'l54', 'r54', 'r55', 'r39']);
  });

  test('a left refusal never reaches the right, three times over', () async {
    final glasses = _Glasses()
      ..left = ((frame) => [0x54, 0x07, 0x00, frame[3], 0x01, 0xCA, 0x00]);
    expect(await EvenAiScreen(link: glasses).close(), isFalse);
    expect(glasses.trace, ['r55', 'l54', 'l54', 'l54', 'r39']);
  });

  test('nothing is sent with the glasses away', () async {
    final glasses = _Glasses()..isConnected = false;
    expect(await EvenAiScreen(link: glasses).close(), isFalse);
    expect(glasses.sent, isEmpty);
  });
}
