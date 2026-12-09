import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/services/head_gestures.dart';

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
}
