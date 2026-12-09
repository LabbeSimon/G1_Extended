import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/g1/command_routing.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/services/temple_router.dart';

/// A pair of temples on a bench: records every write, in order, and answers
/// from the right when told to.
class _Bench {
  final List<String> log = [];
  final Set<GlassSide> failing = {};

  /// How long the right temple takes to answer, or null for never.
  Duration? rightAnswersAfter = const Duration(milliseconds: 50);

  late final TempleRouter router = TempleRouter(
    write: (side, frame) async {
      log.add('write ${side.name}');
      return !failing.contains(side);
    },
    awaitRightReply: (frame, timeout) {
      log.add('listen right');
      final after = rightAnswersAfter;
      final answer = Completer<List<int>?>();
      final timer = Timer(timeout, () {
        if (!answer.isCompleted) answer.complete(null);
      });
      if (after != null && after < timeout) {
        Timer(after, () {
          if (answer.isCompleted) return;
          timer.cancel();
          log.add('answer right');
          answer.complete([frame[0], 0xC9]);
        });
      }
      return answer.future;
    },
  );
}

void main() {
  const text = [0x4E, 0x00, 0x01, 0x00, 0x31, 0, 0, 1, 1, 0x61];

  test('content: left, then right, and the right\'s answer is waited for', () {
    fakeAsync((async) {
      final bench = _Bench();
      TempleSendResult? result;
      bench.router.send(text).then((r) => result = r);
      async.elapse(const Duration(milliseconds: 10));
      expect(result, isNull, reason: 'returned before the right answered');
      async.elapse(const Duration(milliseconds: 100));
      expect(bench.log,
          ['write left', 'listen right', 'write right', 'answer right']);
      expect(result!.ok, isTrue);
      expect(result!.route, TempleRoute.display);
    });
  });

  test('content reaching one temple only is out of step', () {
    fakeAsync((async) {
      final bench = _Bench()..failing.add(GlassSide.right);
      TempleSendResult? result;
      bench.router.send(text).then((r) => result = r);
      async.elapse(const Duration(seconds: 2));
      expect(result!.ok, isFalse);
      expect(result!.outOfStep, isTrue);
      expect(result!.left, isTrue);
    });
  });

  test('a right temple that never answers a command stops slowing it down',
      () {
    fakeAsync((async) {
      final bench = _Bench()..rightAnswersAfter = null;
      final took = <Duration>[];
      for (var i = 0; i < 4; i++) {
        final started = async.elapsed;
        var done = false;
        bench.router.send(text).then((_) => done = true);
        while (!done) {
          async.elapse(const Duration(milliseconds: 10));
        }
        took.add(async.elapsed - started);
      }
      expect(took[0], greaterThanOrEqualTo(TempleRouter.defaultReplyTimeout));
      expect(took[1], greaterThanOrEqualTo(TempleRouter.defaultReplyTimeout));
      expect(took[2], lessThan(const Duration(milliseconds: 100)));
      expect(took[3], lessThan(const Duration(milliseconds: 100)));
      expect(bench.router.waitsFor(0x4E), isFalse);

      // It answers again: waited for again.
      bench.rightAnswersAfter = const Duration(milliseconds: 50);
      bench.router.send(text);
      async.elapse(const Duration(milliseconds: 200));
      expect(bench.router.waitsFor(0x4E), isTrue);
    });
  });

  test('a notification goes left then right, and the left decides', () {
    fakeAsync((async) {
      final bench = _Bench()..failing.add(GlassSide.right);
      TempleSendResult? result;
      bench.router.send([0x4B, 1, 1, 0, 0x7B]).then((r) => result = r);
      async.elapse(const Duration(milliseconds: 10));
      expect(bench.log, ['write left', 'write right']);
      expect(result!.ok, isTrue);
      expect(result!.outOfStep, isFalse);
    });
  });

  test('a notification the left did not take has failed', () {
    fakeAsync((async) {
      final bench = _Bench()..failing.add(GlassSide.left);
      TempleSendResult? result;
      bench.router.send([0x4B, 1, 1, 0, 0x7B]).then((r) => result = r);
      async.elapse(const Duration(milliseconds: 10));
      expect(result!.ok, isFalse);
    });
  });

  test('a setting the right relays reaches the right only', () {
    fakeAsync((async) {
      final bench = _Bench();
      TempleSendResult? result;
      bench.router
          .send([0x26, 0x06, 0x00, 0x01, 0x05, 0x02]).then((r) => result = r);
      async.elapse(const Duration(milliseconds: 10));
      expect(bench.log, ['write right']);
      expect(result!.ok, isTrue);
      expect(result!.left, isFalse);
    });
  });

  test('the head-up angle reaches the right only', () {
    fakeAsync((async) {
      final bench = _Bench();
      bench.router.send([0x0B, 30, 0x01]);
      async.elapse(const Duration(milliseconds: 10));
      expect(bench.log, ['write right']);
    });
  });

  test('a local command goes to each temple, nothing waited for', () {
    fakeAsync((async) {
      final bench = _Bench()..failing.add(GlassSide.left);
      TempleSendResult? result;
      bench.router.send([0x03, 0x0A]).then((r) => result = r);
      async.elapse(const Duration(milliseconds: 10));
      expect(bench.log, ['write left', 'write right']);
      expect(result!.ok, isFalse, reason: 'both are required');
      expect(result!.outOfStep, isFalse, reason: 'not content');
    });
  });
}
