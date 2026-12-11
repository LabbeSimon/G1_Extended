import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/services/glasses_event_log.dart';
import 'package:g1_extended/services/head_gestures.dart';
import 'package:g1_extended/services/head_up_angle_lease.dart';

void main() {
  final t0 = DateTime(2026, 12, 9, 12);

  /// Feeds [degrees] to [detector], one reading every [stepMs] — about the
  /// polling rate — and returns the nods it reported.
  List<PitchNod> feed(
    PitchNodDetector detector,
    List<num> degrees, {
    int stepMs = 100,
    int startMs = 0,
  }) {
    final nods = <PitchNod>[];
    for (var i = 0; i < degrees.length; i++) {
      final nod = detector.onSample(
        (degrees[i] * 100).round(),
        t0.add(Duration(milliseconds: startMs + i * stepMs)),
      );
      if (nod != null) nods.add(nod);
    }
    return nods;
  }

  /// [series] with every reading's sign flipped: which way the glasses
  /// count "down" is not known, so every shape is tried both ways.
  List<num> flipped(List<num> series) => [for (final d in series) -d];

  group('Nod in the pitch', () {
    test('chin down first and back is a nod, whatever sign "down" has', () {
      const nod = [2, 2, 2, 2, 5, 12, 16, 10, 3, 2, 2];
      for (final series in [nod, flipped(nod)]) {
        final nods = feed(PitchNodDetector(), series);
        expect(nods, hasLength(1), reason: '$series');
        expect(nods.single.duration, const Duration(milliseconds: 400));
        expect(nods.single.peak, 1400);
      }
    });

    test('chin down first, overshooting above rest on the way back', () {
      const nod = [2, 2, 2, -2, -12, -15, -6, 8, 4, 2, 2];
      for (final series in [nod, flipped(nod)]) {
        expect(feed(PitchNodDetector(), series), hasLength(1),
            reason: '$series');
      }
    });

    test('chin up first is a nod too', () {
      const nod = [-4, -4, -4, -9, -16, -18, -11, -2, -8, -5, -4];
      for (final series in [nod, flipped(nod)]) {
        final nods = feed(PitchNodDetector(), series);
        expect(nods, hasLength(1), reason: '$series');
        expect(nods.single.direction, series[3] < series[0] ? -1 : 1);
      }
    });

    test('a nod from a head resting low, far below any head-up angle', () {
      // The case the head-up threshold misses: nothing crosses anything.
      const nod = [-35, -35, -35, -42, -50, -47, -37, -35];
      expect(feed(PitchNodDetector(), nod), hasLength(1));
      expect(feed(PitchNodDetector(), flipped(nod)), hasLength(1));
    });

    test('two readings away is quick enough, one is a jolt', () {
      expect(feed(PitchNodDetector(), [2, 2, 2, 12, 12, 2]), hasLength(1));
      expect(feed(PitchNodDetector(), [2, 2, 2, 12, 2]), isEmpty);
    });

    test('the amplitude is a bound, not a guess', () {
      expect(feed(PitchNodDetector(), [0, 0, 0, 4, 7, 4, 0]), hasLength(1));
      expect(feed(PitchNodDetector(), [0, 0, 0, 4, 6.9, 4, 0]), isEmpty);
    });

    test('a slow movement down and back is not a nod', () {
      // 5°/s down by 15°, a pause, and back: the rest follows the head.
      final series = <num>[
        2, 2, 2,
        for (var i = 1; i <= 30; i++) 2 + i * 0.5,
        for (var i = 0; i < 5; i++) 17,
        for (var i = 1; i <= 30; i++) 17 - i * 0.5,
      ];
      final detector = PitchNodDetector();
      expect(feed(detector, series), isEmpty);
      expect(detector.rest, closeTo(200, 100));
      expect(feed(PitchNodDetector(), flipped(series)), isEmpty);
    });

    test('a look that lasts is not a nod, however brisk both ways', () {
      // Down 12° at once, 1.4 s there, back at once.
      final series = <num>[
        2, 2, 2, 14,
        for (var i = 0; i < 13; i++) 14,
        2, 2,
      ];
      expect(feed(PitchNodDetector(), series), isEmpty);
    });

    test('trembling is not a nod', () {
      final tremor = <num>[
        2, 2, 2,
        for (var i = 0; i < 40; i++) i.isEven ? -0.5 : 4.5,
      ];
      expect(feed(PitchNodDetector(), tremor), isEmpty);

      // Jolts: big, but one reading at a time.
      final jolts = <num>[
        2, 2, 2,
        for (var i = 0; i < 40; i++) i % 4 == 0 ? 14 : 2,
      ];
      expect(feed(PitchNodDetector(), jolts), isEmpty);
    });

    test('a head that stays down answers nothing, then nods from there', () {
      final detector = PitchNodDetector();
      final down = <num>[
        2, 2, 2, 8, 15,
        for (var i = 0; i < 30; i++) 16,
      ];
      expect(feed(detector, down), isEmpty);
      expect(detector.rest, 1600);

      // Coming back up and staying is not a nod either.
      final back = <num>[for (var i = 0; i < 30; i++) 2];
      expect(feed(detector, back, startMs: 3500), isEmpty);
      expect(detector.rest, 200);

      // But a nod from the new rest is.
      final nod = <num>[2, 2, 10, 13, 6, 2, 2];
      expect(feed(detector, nod, startMs: 6500), hasLength(1));
    });

    test('no nod before the rest is known', () {
      final detector = PitchNodDetector();
      expect(feed(detector, [2, 12, 2, 2, 2]), isEmpty);
      expect(detector.rest, 200);
    });

    test('a head that drifts while reading keeps its nods', () {
      // 0.2° a reading: the rest follows, and the nod is measured from
      // where the head is, not from where it was when asked.
      final series = <num>[
        for (var i = 0; i < 30; i++) i * 0.2,
        6, 14, 17, 9, 6.2, 6.4,
      ];
      expect(feed(PitchNodDetector(), series), hasLength(1));
    });

    test('the verdicts are logged, for tuning on a real head', () {
      final lines = <String>[];
      final detector = PitchNodDetector(log: lines.add);
      feed(detector, [2, 2, 2, 8, 2, 2, 2, 12, 15, 2]);
      expect(lines, hasLength(2));
      expect(lines.first, startsWith('too small'));
      expect(lines.last, startsWith('nod'));
    });
  });

  group('Polling the pitch during a question', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    /// A nod a second in: 2° at rest, out to 16° and back in 400 ms.
    int noddingAt(Duration elapsed) {
      final ms = elapsed.inMilliseconds;
      if (ms >= 1000 && ms < 1100) return 500;
      if (ms >= 1100 && ms < 1200) return 1200;
      if (ms >= 1200 && ms < 1300) return 1600;
      if (ms >= 1300 && ms < 1400) return 1000;
      return 200;
    }

    PitchNodSource sourceFor(
      FakeAsync async,
      int? Function(GlassSide side, Duration elapsed) glasses, {
      List<GlassSide>? asked,
      HeadGestureSource? fallback,
      NodMeaning meaning = const NodIsYes(),
    }) =>
        PitchNodSource(
          fallback: fallback,
          meaning: meaning,
          now: () => t0.add(async.elapsed),
          detector: PitchNodDetector.new,
          read: (side) async {
            asked?.add(side);
            return glasses(side, async.elapsed);
          },
        );

    test('finds the temple that answers and sees its nod', () {
      fakeAsync((async) {
        final asked = <GlassSide>[];
        final source = sourceFor(
          async,
          (side, elapsed) => side == GlassSide.right ? noddingAt(elapsed) : null,
          asked: asked,
        );
        final seen = <HeadGesture>[];
        final subscription = source.watch().listen(seen.add);

        async.elapse(const Duration(milliseconds: 950));
        expect(seen, isEmpty);
        // The right answers: the left is never asked.
        expect(asked.where((side) => side == GlassSide.left), isEmpty);

        async.elapse(const Duration(seconds: 1));
        expect(seen, [HeadGesture.nod]);
        expect(asked.where((side) => side == GlassSide.left), isEmpty);
        // About ten requests a second.
        expect(asked.where((side) => side == GlassSide.right).length,
            inInclusiveRange(18, 21));

        subscription.cancel();
        async.flushMicrotasks();
      });
    });

    test('works whichever temple carries the IMU', () {
      fakeAsync((async) {
        final source = sourceFor(
          async,
          (side, elapsed) => side == GlassSide.left ? noddingAt(elapsed) : null,
        );
        final seen = <HeadGesture>[];
        final subscription = source.watch().listen(seen.add);
        async.elapse(const Duration(seconds: 2));
        expect(seen, [HeadGesture.nod]);
        subscription.cancel();
        async.flushMicrotasks();
      });
    });

    test('the right silent at first, both answer: the one that moves is kept',
        () {
      fakeAsync((async) {
        final asked = <GlassSide>[];
        final source = sourceFor(
          async,
          (side, elapsed) {
            if (side == GlassSide.left) return 0; // no IMU running
            // Two requests lost: both temples are asked after that.
            if (elapsed < const Duration(milliseconds: 150)) return null;
            // A head at rest is never quite still.
            return noddingAt(elapsed) + (elapsed.inMilliseconds ~/ 100) % 2;
          },
          asked: asked,
        );
        final seen = <HeadGesture>[];
        final subscription = source.watch().listen(seen.add);
        async.elapse(const Duration(seconds: 2));
        expect(seen, [HeadGesture.nod]);
        expect(asked.where((side) => side == GlassSide.left).length,
            inInclusiveRange(1, 3));
        subscription.cancel();
        async.flushMicrotasks();
      });
    });

    test('no answer to #p: the head-up threshold takes over', () {
      fakeAsync((async) {
        final asked = <GlassSide>[];
        final fallback = _FakeHead();
        final source = sourceFor(
          async,
          (_, __) => null,
          asked: asked,
          fallback: fallback,
        );
        final seen = <HeadGesture>[];
        final subscription = source.watch().listen(seen.add);
        async.elapse(const Duration(milliseconds: 500));
        expect(fallback.watching, 1);
        // Two rounds of asking the right, two of asking both, then no more.
        expect(asked, hasLength(6));
        expect(asked.take(2), everyElement(GlassSide.right));
        async.elapse(const Duration(seconds: 2));
        expect(asked, hasLength(6));

        fallback.nod();
        async.flushMicrotasks();
        expect(seen, [HeadGesture.nod]);

        subscription.cancel();
        async.flushMicrotasks();
        expect(fallback.cancelled, 1);
      });
    });

    test('#p going quiet mid-question hands over to the fallback', () {
      fakeAsync((async) {
        final fallback = _FakeHead();
        final source = sourceFor(
          async,
          (side, elapsed) => side == GlassSide.right &&
                  elapsed < const Duration(milliseconds: 500)
              ? 200
              : null,
          fallback: fallback,
        );
        final subscription = source.watch().listen((_) {});
        async.elapse(const Duration(milliseconds: 850));
        expect(fallback.watching, 0);
        async.elapse(const Duration(milliseconds: 300));
        expect(fallback.watching, 1);
        subscription.cancel();
        async.flushMicrotasks();
      });
    });

    test('while #p answers the head-up angle is left alone', () {
      fakeAsync((async) {
        final glasses = _FakeAngle(30);
        final events = StreamController<GlassesEvent>.broadcast();
        final source = sourceFor(
          async,
          (side, elapsed) => side == GlassSide.right ? noddingAt(elapsed) : null,
          fallback: TiltNodSource(
            events: events.stream,
            lease: () => HeadUpAngleLease(control: glasses),
          ),
        );
        final subscription = source.watch().listen((_) {});
        async.elapse(const Duration(seconds: 3));
        expect(glasses.writes, isEmpty);
        subscription.cancel();
        async.flushMicrotasks();
        events.close();
      });
    });

    // On real time: cancelling a stream completes in the root zone, where
    // fake time never lets the restore run.
    test('without #p the angle is lowered as before, and put back', () async {
      final glasses = _FakeAngle(30);
      final events = StreamController<GlassesEvent>.broadcast();
      final source = PitchNodSource(
        read: (_) async => null,
        pollEvery: const Duration(milliseconds: 5),
        fallback: TiltNodSource(
          events: events.stream,
          lease: () => HeadUpAngleLease(control: glasses),
        ),
      );
      final subscription = source.watch().listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(glasses.degrees, HeadUpAngleLease.defaultQuestionAngle);
      await subscription.cancel();
      expect(glasses.degrees, 30);
      await events.close();
    });

    test('the polling stops with the question', () {
      fakeAsync((async) {
        final asked = <GlassSide>[];
        final fallback = _FakeHead();
        final source = sourceFor(
          async,
          (side, elapsed) => side == GlassSide.right ? 200 : null,
          asked: asked,
          fallback: fallback,
        );
        final subscription = source.watch().listen((_) {});
        async.elapse(const Duration(seconds: 1));
        expect(asked, isNotEmpty);

        subscription.cancel();
        async.flushMicrotasks();
        final sent = asked.length;
        async.elapse(const Duration(seconds: 5));
        expect(asked, hasLength(sent));
        expect(fallback.watching, 0);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('a question ending while a request is out sends no more', () {
      fakeAsync((async) {
        var asked = 0;
        final source = PitchNodSource(
          now: () => t0.add(async.elapsed),
          read: (side) async {
            asked++;
            // A reply that takes its time.
            await Future<void>.delayed(const Duration(milliseconds: 250));
            return side == GlassSide.right ? 200 : null;
          },
        );
        final subscription = source.watch().listen((_) {});
        async.elapse(const Duration(milliseconds: 1100));
        subscription.cancel();
        async.flushMicrotasks();
        final sent = asked;
        async.elapse(const Duration(seconds: 3));
        expect(asked, sent);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('what a nod means is a choice: a "no" gesture can be plugged in', () {
      fakeAsync((async) {
        final source = sourceFor(
          async,
          (side, elapsed) => side == GlassSide.right ? noddingAt(elapsed) : null,
          meaning: const _EveryNodIsNo(),
        );
        expect(source.gestures, {HeadGesture.shake});
        final seen = <HeadGesture>[];
        final subscription = source.watch().listen(seen.add);
        async.elapse(const Duration(seconds: 2));
        expect(seen, [HeadGesture.shake]);
        subscription.cancel();
        async.flushMicrotasks();
      });
    });

    test('promises a nod, with or without a fallback', () {
      expect(PitchNodSource(read: (_) async => null).gestures,
          {HeadGesture.nod});
      expect(
        PitchNodSource(read: (_) async => null, fallback: _FakeHead())
            .gestures,
        {HeadGesture.nod},
      );
    });
  });
}

class _FakeHead implements HeadGestureSource {
  int watching = 0;
  int cancelled = 0;
  StreamController<HeadGesture>? _controller;

  void nod() => _controller?.add(HeadGesture.nod);

  @override
  String get name => 'fake fallback';

  @override
  Set<HeadGesture> get gestures => const {HeadGesture.nod};

  @override
  Stream<HeadGesture> watch() {
    final controller = StreamController<HeadGesture>(
      onListen: () => watching++,
      onCancel: () => cancelled++,
    );
    _controller = controller;
    return controller.stream;
  }
}

/// Stands in for a future reading of "no": here every nod is one.
class _EveryNodIsNo implements NodMeaning {
  const _EveryNodIsNo();

  @override
  Set<HeadGesture> get gestures => const {HeadGesture.shake};

  @override
  Stream<HeadGesture> read(Stream<PitchNod> nods) =>
      nods.map((_) => HeadGesture.shake);
}

class _FakeAngle implements HeadUpAngleControl {
  _FakeAngle(this.degrees);

  int? degrees;
  final writes = <int>[];

  @override
  Future<HeadUpAngle?> read() async =>
      degrees == null ? null : HeadUpAngle(degrees!, level: 1);

  @override
  Future<bool> write(HeadUpAngle value) async {
    writes.add(value.degrees);
    degrees = value.degrees;
    return true;
  }
}
