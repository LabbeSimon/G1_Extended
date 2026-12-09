import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/services/glasses_microphone.dart';

/// The right temple, as the microphone sees it: every frame written, and
/// whether the write went through.
class _RightTemple {
  final List<List<int>> sent = [];
  bool reachable = true;

  Future<bool> send(List<int> command) async {
    if (!reachable) return false;
    sent.add(List.of(command));
    return true;
  }
}

/// The 20-byte reply of firmware 1.6.6: `0E st value 00…`.
List<int> reply(int status, int value) =>
    [0x0E, status, value, ...List.filled(17, 0)];

void main() {
  const open = [0x0E, 0x01];
  const close = [0x0E, 0x00];

  group('Refused open', () {
    test('is tried once more after the delay, then left alone', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = GlassesMicrophone(sendToRight: right.send);

        mic.open();
        async.flushMicrotasks();
        expect(right.sent, [open]);

        mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
        async.elapse(const Duration(milliseconds: 999));
        expect(right.sent, [open], reason: 'not straight away');
        async.elapse(const Duration(milliseconds: 1));
        expect(right.sent, [open, open]);

        // Refused again: no third request, however long we wait.
        mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
        async.elapse(const Duration(seconds: 30));
        expect(right.sent, [open, open]);
      });
    });

    test('a stream of refusals sends no more than two opens', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = GlassesMicrophone(sendToRight: right.send);
        mic.open();
        for (var i = 0; i < 20; i++) {
          mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
          async.elapse(const Duration(milliseconds: 100));
        }
        async.elapse(const Duration(seconds: 5));
        expect(right.sent.where((f) => f[1] == 0x01), hasLength(2));
      });
    });

    test('closed before the second try: no second try', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = GlassesMicrophone(sendToRight: right.send);
        mic.open();
        mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
        async.elapse(const Duration(milliseconds: 300));
        mic.close();
        async.elapse(const Duration(seconds: 5));
        expect(right.sent, [open, close]);
      });
    });

    test('a refusal arriving after the close is ignored', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = GlassesMicrophone(sendToRight: right.send);
        mic.open();
        mic.close();
        mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
        async.elapse(const Duration(seconds: 5));
        expect(right.sent, [open, close]);
      });
    });

    test('a new open gets its own second try', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = GlassesMicrophone(sendToRight: right.send);
        mic.open();
        mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
        async.elapse(const Duration(seconds: 1));
        mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
        mic.close();
        async.elapse(const Duration(seconds: 1));
        right.sent.clear();

        mic.open();
        mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
        async.elapse(const Duration(seconds: 1));
        expect(right.sent, [open, open]);
      });
    });
  });

  test('accepted open and any close reply send nothing more', () {
    fakeAsync((async) {
      final right = _RightTemple();
      final mic = GlassesMicrophone(sendToRight: right.send);
      mic.open();
      mic.handleReply(reply(GlassesMicrophone.accepted, 0x01));
      mic.close();
      mic.handleReply(reply(GlassesMicrophone.accepted, 0x00));
      mic.handleReply(reply(GlassesMicrophone.refused, 0x00));
      async.elapse(const Duration(seconds: 5));
      expect(right.sent, [open, close]);
    });
  });

  test('an unreachable right temple does not throw', () {
    fakeAsync((async) {
      final right = _RightTemple()..reachable = false;
      final mic = GlassesMicrophone(
        sendToRight: (_) => throw StateError('no right temple'),
      );
      Object? error;
      mic.close().catchError((Object e) => error = e);
      mic.open().catchError((Object e) => error = e);
      async.flushMicrotasks();
      expect(error, isNull);

      final quiet = GlassesMicrophone(sendToRight: right.send);
      quiet.close();
      async.flushMicrotasks();
      expect(right.sent, isEmpty);
    });
  });
}
