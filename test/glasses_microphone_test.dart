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
        async.flushMicrotasks();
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
        async.elapse(const Duration(milliseconds: 150));
        mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
        async.elapse(const Duration(seconds: 2));
        expect(right.sent, [open, open]);
      });
    });
  });

  group('Open after a close', () {
    /// A microphone on fake time: the clock follows [async].
    GlassesMicrophone onFakeTime(FakeAsync async, _RightTemple right) {
      final start = DateTime(2026, 12, 9);
      return GlassesMicrophone(
        sendToRight: right.send,
        now: () => start.add(async.elapsed),
      );
    }

    test('waits until the capture has had time to end', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = onFakeTime(async, right);
        mic.open();
        async.elapse(const Duration(seconds: 2));
        mic.close();
        async.flushMicrotasks();
        mic.open();
        async.elapse(const Duration(milliseconds: 100));
        expect(right.sent, [open, close],
            reason: 'within ~100 ms the open would be answered C9 and lost');
        async.elapse(const Duration(milliseconds: 50));
        expect(right.sent, [open, close, open]);
      });
    });

    test('only waits what is left of the gap', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = onFakeTime(async, right);
        mic.close();
        async.elapse(const Duration(milliseconds: 120));
        mic.open();
        async.elapse(const Duration(milliseconds: 29));
        expect(right.sent, [close]);
        async.elapse(const Duration(milliseconds: 1));
        expect(right.sent, [close, open]);
      });
    });

    test('long after a close, opens at once', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = onFakeTime(async, right);
        mic.close();
        async.elapse(const Duration(seconds: 1));
        mic.open();
        async.flushMicrotasks();
        expect(right.sent, [close, open]);
      });
    });

    test('an open overtaken by a close is not sent', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = onFakeTime(async, right);
        mic.close();
        async.flushMicrotasks();
        mic.open();
        async.elapse(const Duration(milliseconds: 50));
        mic.close();
        async.elapse(const Duration(seconds: 1));
        expect(right.sent, [close, close]);
      });
    });

    test('the second try after a refusal keeps the gap too', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = GlassesMicrophone(
          sendToRight: right.send,
          retryDelay: const Duration(milliseconds: 10),
          now: () => DateTime(2026).add(async.elapsed),
        );
        mic.close();
        async.flushMicrotasks();
        mic.open();
        async.elapse(const Duration(milliseconds: 150));
        mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
        async.elapse(const Duration(milliseconds: 10));
        expect(right.sent, [close, open, open]);
      });
    });
  });

  group('Link dropped', () {
    test('a close that could not be written goes out on reconnection', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = GlassesMicrophone(sendToRight: right.send);
        mic.open();
        async.flushMicrotasks();
        mic.connectionLost();
        right.reachable = false;
        mic.close();
        async.flushMicrotasks();
        expect(right.sent, [open]);

        right.reachable = true;
        mic.connectionRestored();
        async.flushMicrotasks();
        expect(right.sent, [open, close]);

        // Owed once: the next reconnection has nothing to close.
        mic.connectionRestored();
        async.flushMicrotasks();
        expect(right.sent, [open, close]);
      });
    });

    test('a microphone still in use is opened again', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = GlassesMicrophone(sendToRight: right.send);
        mic.open();
        async.flushMicrotasks();
        mic.connectionLost();
        mic.connectionRestored();
        async.flushMicrotasks();
        expect(right.sent, [open, open]);
      });
    });

    test('a pending second try is dropped with the link', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = GlassesMicrophone(sendToRight: right.send);
        mic.open();
        async.flushMicrotasks();
        mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
        mic.connectionLost();
        async.elapse(const Duration(seconds: 5));
        expect(right.sent, [open]);
      });
    });

    test('nothing is sent on reconnection after a clean close', () {
      fakeAsync((async) {
        final right = _RightTemple();
        final mic = GlassesMicrophone(sendToRight: right.send);
        mic.open();
        async.flushMicrotasks();
        mic.close();
        async.flushMicrotasks();
        mic.connectionLost();
        mic.connectionRestored();
        async.elapse(const Duration(seconds: 1));
        expect(right.sent, [open, close]);
      });
    });
  });

  group('Open means audio', () {
    test('a C9 is not enough, the first F1 is', () {
      fakeAsync((async) {
        final mic = GlassesMicrophone(sendToRight: _RightTemple().send);
        mic.open();
        async.flushMicrotasks();
        mic.handleReply(reply(GlassesMicrophone.accepted, 0x01));
        expect(mic.state, MicrophoneState.opening);
        expect(mic.isLive, isFalse);
        mic.handleAudio();
        expect(mic.isLive, isTrue);
        mic.close();
        expect(mic.state, MicrophoneState.closed);
      });
    });

    test('audio nobody asked for does not make it live', () {
      final mic = GlassesMicrophone(sendToRight: _RightTemple().send);
      mic.handleAudio();
      expect(mic.state, MicrophoneState.closed);
    });

    test('whenLive answers true at the first packet', () {
      fakeAsync((async) {
        final mic = GlassesMicrophone(sendToRight: _RightTemple().send);
        mic.open();
        bool? live;
        mic
            .whenLive(within: const Duration(seconds: 2))
            .then((value) => live = value);
        async.elapse(const Duration(milliseconds: 300));
        expect(live, isNull);
        mic.handleAudio();
        async.flushMicrotasks();
        expect(live, isTrue);
      });
    });

    test('whenLive answers false on silence after a C9', () {
      fakeAsync((async) {
        final mic = GlassesMicrophone(sendToRight: _RightTemple().send);
        mic.open();
        mic.handleReply(reply(GlassesMicrophone.accepted, 0x01));
        bool? live;
        mic
            .whenLive(within: const Duration(seconds: 2))
            .then((value) => live = value);
        async.elapse(const Duration(seconds: 2));
        expect(live, isFalse);
      });
    });

    test('whenLive answers false as soon as the open is given up', () {
      fakeAsync((async) {
        final mic = GlassesMicrophone(sendToRight: _RightTemple().send);
        mic.open();
        async.flushMicrotasks();
        bool? live;
        mic
            .whenLive(within: const Duration(seconds: 10))
            .then((value) => live = value);
        mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
        async.elapse(const Duration(seconds: 1));
        expect(live, isNull, reason: 'the second try is still to come');
        mic.handleReply(reply(GlassesMicrophone.refused, 0x01));
        async.flushMicrotasks();
        expect(live, isFalse);
        expect(mic.state, MicrophoneState.refused);
      });
    });

    test('an unreachable right temple is a refusal', () {
      fakeAsync((async) {
        final right = _RightTemple()..reachable = false;
        final mic = GlassesMicrophone(sendToRight: right.send);
        mic.open();
        async.flushMicrotasks();
        expect(mic.state, MicrophoneState.refused);
        bool? live;
        mic.whenLive(within: Duration.zero).then((value) => live = value);
        async.flushMicrotasks();
        expect(live, isFalse);
      });
    });

    test('a dropped link stops the audio until it comes back', () {
      fakeAsync((async) {
        final mic = GlassesMicrophone(sendToRight: _RightTemple().send);
        mic.open();
        mic.handleAudio();
        mic.connectionLost();
        expect(mic.isLive, isFalse);
        mic.connectionRestored();
        async.flushMicrotasks();
        mic.handleAudio();
        expect(mic.isLive, isTrue);
      });
    });
  });

  test('accepted open and any close reply send nothing more', () {
    fakeAsync((async) {
      final right = _RightTemple();
      final mic = GlassesMicrophone(sendToRight: right.send);
      mic.open();
      async.flushMicrotasks();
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
