import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/services/glasses_event_log.dart';
import 'package:g1_extended/services/glasses_settings_service.dart';
import 'package:g1_extended/services/head_up_angle_lease.dart';

/// A movement of the head that means something.
enum HeadGesture {
  /// Yes.
  nod,

  /// No.
  shake,
}

/// Anything that can tell a nod or a shake from the glasses.
///
/// Two exist. [PitchNodSource] polls the head's pitch with `#p` and sees a
/// nod from any position; [TiltNodSource] only sees the head crossing the
/// display angle, and is what remains for glasses that do not answer `#p`.
/// Neither can see a shake: the glasses do not report the head turning
/// about the vertical. A source plugs in with YesNoService.addHeadSource,
/// and the yes/no question gains it without anything else changing.
abstract class HeadGestureSource {
  /// For logs.
  String get name;

  /// What this source can report. The question on the lens only promises
  /// the gestures some registered source can actually see.
  Set<HeadGesture> get gestures;

  /// The gestures, as they happen.
  ///
  /// Listening starts the detection and cancelling stops it, so a source
  /// that has to switch something on in the glasses does so only while a
  /// question is waiting.
  Stream<HeadGesture> watch();
}

/// Turns the glasses' head-up and head-down reports into nods.
///
/// What the glasses send is two events: 0x02 when the head's pitch rises
/// past the head-up angle, 0x03 when it falls back below it, with about a
/// degree of hysteresis between the two (per a reading of firmware 1.6.6:
/// the IMU fuses yaw, pitch and roll, but only these two pitch crossings
/// ever reach the phone). No angle, no rate, no yaw. So the one head gesture
/// that can be seen is a brisk excursion through the threshold and back —
/// usually up then down; down then up for a wearer whose resting head sits
/// above it. A shake turns the head sideways and crosses nothing: it is
/// invisible over BLE as far as anyone knows.
///
/// A pure state machine, fed timestamps, so the timing is testable without
/// glasses.
class NodDetector {
  NodDetector({
    this.minExcursion = defaultMinExcursion,
    this.maxExcursion = defaultMaxExcursion,
  });

  /// Shorter than this, the pair is a head resting on the threshold, not
  /// moving through it: with a single degree of hysteresis, a few degrees
  /// of sway produce crossings tens of milliseconds apart. A deliberate nod
  /// spends 200-400 ms on the far side; 120 ms keeps the quick ones.
  static const Duration defaultMinExcursion = Duration(milliseconds: 120);

  /// Longer than this, the head went somewhere to look at something — the
  /// dashboard, the sky, a shelf, the floor — and a look lasts seconds. A
  /// nod comes back within a second; 1.5 s leaves room for a slow one.
  static const Duration defaultMaxExcursion = Duration(milliseconds: 1500);

  final Duration minExcursion;
  final Duration maxExcursion;

  /// The crossing that began the current excursion, and when.
  StateEvent? _first;
  DateTime? _firstAt;

  /// Feeds one event. Returns a nod when this event completes one.
  ///
  /// Both temples may report the same crossing: a repeat of the event that
  /// began the excursion keeps the first time. A crossing that is never
  /// followed back within [maxExcursion] — lowering a head that was up when
  /// the question came, and keeping it there — answers nothing.
  HeadGesture? onEvent(StateEvent event, DateTime at) {
    if (event != StateEvent.headUp && event != StateEvent.headDown) {
      return null;
    }

    final first = _first;
    final firstAt = _firstAt;
    if (first == null || firstAt == null) {
      _first = event;
      _firstAt = at;
      return null;
    }
    if (event == first) return null;

    // Back across: the excursion is over, nod or not.
    _first = null;
    _firstAt = null;
    final away = at.difference(firstAt);
    if (away >= minExcursion && away <= maxExcursion) return HeadGesture.nod;

    // Too slow is a look that ended; too fast, sway. Either way this
    // crossing may begin the next excursion.
    _first = event;
    _firstAt = at;
    return null;
  }

  void reset() {
    _first = null;
    _firstAt = null;
  }
}

/// A nod seen in the pitch: the head left its rest, went at least
/// [PitchNodDetector.amplitude] away and came back in time.
class PitchNod {
  const PitchNod({
    required this.at,
    required this.direction,
    required this.peak,
    required this.duration,
  });

  /// When the head was back.
  final DateTime at;

  /// The sign of the pitch change the nod began with, +1 or -1. Which way
  /// that is for the head — chin down or chin up — is not established.
  final int direction;

  /// How far from rest it went, in hundredths of a degree.
  final int peak;

  /// From leaving rest to being back.
  final Duration duration;

  @override
  String toString() => 'PitchNod(${direction > 0 ? '+' : '-'}'
      '${(peak / 100).toStringAsFixed(1)}° in ${duration.inMilliseconds} ms)';
}

/// Finds nods in a series of pitch readings (hundredths of a degree).
///
/// A nod is a brisk excursion away from where the head rests and back:
///  1. the rest is the median of [restSamples] readings that agree within
///     [restSpread] — measured as the question starts, then kept up to
///     date while the head is still, so a head that slowly settles
///     somewhere else is not taken for one that moved;
///  2. the excursion begins at the first reading [nearRest] or more away
///     from rest, either way: the sign of the pitch is not known, so
///     chin-down-first and chin-up-first nods are the same thing here;
///  3. it is a nod if, having gone at least [amplitude] away, the head is
///     back within [nearRest] of rest — or past it, as a nod that
///     overshoots on the way back does — between [minExcursion] and
///     [maxExcursion] after it left.
///
/// Unlike the head-up threshold ([NodDetector]) nothing depends on where
/// the head is: a nod is seen from any rest, chin down first included.
///
/// A pure state machine, fed timestamps, so it is testable without
/// glasses. The thresholds below are reasoned, not measured on a wearer;
/// they are the ones to adjust from the logged excursions.
class PitchNodDetector {
  PitchNodDetector({
    this.amplitude = defaultAmplitude,
    this.nearRest = defaultNearRest,
    this.restSpread = defaultRestSpread,
    this.minExcursion = defaultMinExcursion,
    this.maxExcursion = defaultMaxExcursion,
    this.log,
  });

  /// 7°. A nod moves the head 10-20°; walking bobs it a few degrees, and a
  /// head held still to read drifts by less than one. 7° sits clear of
  /// both: about twice the bob, and within a small nod.
  static const int defaultAmplitude = 700;

  /// 3°. Inside this the head is at rest; beyond it, it is going
  /// somewhere. Above reading-still drift, so a head at rest does not start
  /// excursions all the time, and well under [defaultAmplitude], so a nod
  /// is under way long before it counts.
  static const int defaultNearRest = 300;

  /// 2° across [restSamples] readings, a few tenths of a second at the
  /// polling rate: a head moving slower than that — under about 10°/s —
  /// is settling, not nodding, and the rest follows it. A nod moves at
  /// 40°/s and more.
  static const int defaultRestSpread = 200;

  /// Readings the rest is taken from: three at about 10 Hz, a third of a
  /// second, and a median of three ignores one stray reading.
  static const int restSamples = 3;

  /// Shorter than this, the "excursion" is one stray reading, or a jolt:
  /// at about 10 Hz a single reading away lasts 100 ms, and even a quick
  /// nod is away for two or more.
  static const Duration defaultMinExcursion = Duration(milliseconds: 150);

  /// Longer than this, the head went to look at something — a look lasts
  /// seconds. A deliberate nod is down and back in 0.3-0.8 s; 1.2 s leaves
  /// room for a slow one.
  static const Duration defaultMaxExcursion = Duration(milliseconds: 1200);

  final int amplitude;
  final int nearRest;
  final int restSpread;
  final Duration minExcursion;
  final Duration maxExcursion;

  /// Where every excursion's verdict goes, for tuning the thresholds on a
  /// real head.
  final void Function(String message)? log;

  int? _rest;
  final List<int> _recent = [];

  /// When the current excursion began, null at rest.
  DateTime? _leftAt;
  int _direction = 0;
  int _peak = 0;

  /// Where the head rests, once known, in hundredths of a degree.
  int? get rest => _rest;

  /// Feeds one reading. Returns a nod when this reading completes one.
  PitchNod? onSample(int pitch, DateTime at) {
    final rest = _rest;
    if (rest == null) {
      _settle(pitch);
      return null;
    }

    final leftAt = _leftAt;
    if (leftAt == null) {
      final offset = pitch - rest;
      if (offset.abs() >= nearRest) {
        _leftAt = at;
        _direction = offset.sign;
        _peak = offset.abs();
        _recent.clear();
      } else {
        _settle(pitch);
      }
      return null;
    }

    final away = (pitch - rest) * _direction;
    if (away > _peak) _peak = away;
    final duration = at.difference(leftAt);

    if (away < nearRest) {
      _leftAt = null;
      _settle(pitch);
      final nod = PitchNod(
        at: at,
        direction: _direction,
        peak: _peak,
        duration: duration,
      );
      if (_peak < amplitude) {
        if (_peak >= amplitude ~/ 2) log?.call('too small: $nod');
        return null;
      }
      if (duration < minExcursion) {
        log?.call('too quick: $nod');
        return null;
      }
      if (duration > maxExcursion) {
        log?.call('too slow: $nod');
        return null;
      }
      log?.call('nod: $nod');
      return nod;
    }

    if (duration > maxExcursion) {
      // Gone to look at something and staying there: wherever it settles
      // is the new rest, measured afresh.
      log?.call('left rest for good '
          '(${_direction > 0 ? '+' : '-'}${(_peak / 100).toStringAsFixed(1)}°)');
      _leftAt = null;
      _rest = null;
      _recent.clear();
      _settle(pitch);
    }
    return null;
  }

  void _settle(int pitch) {
    _recent.add(pitch);
    if (_recent.length > restSamples) _recent.removeAt(0);
    if (_recent.length < restSamples) return;
    final sorted = List.of(_recent)..sort();
    if (sorted.last - sorted.first > restSpread) return;
    _rest = sorted[restSamples ~/ 2];
  }

  void reset() {
    _rest = null;
    _recent.clear();
    _leftAt = null;
  }
}

/// The head source every pair of glasses has: [NodDetector] over the
/// events in [GlassesEventLog]. Nods only; see there for why.
///
/// While watched, the head-up angle is lowered (see [HeadUpAngleLease]) so
/// that a natural nod reaches it, and restored when watching stops.
class TiltNodSource implements HeadGestureSource {
  TiltNodSource({
    Stream<GlassesEvent>? events,
    HeadUpAngleLease? Function()? lease,
  })  : _events = events,
        _lease = lease ?? HeadUpAngleLease.new;

  final Stream<GlassesEvent>? _events;
  final HeadUpAngleLease? Function() _lease;

  /// Crossings this soon after the angle moved are the glasses re-reading a
  /// head that did not move: a head at 15° is suddenly above a 12° line and
  /// reported so within a connection interval or two. 300 ms is well clear
  /// of that and far shorter than the time to read the question.
  static const Duration settle = Duration(milliseconds: 300);

  @override
  String get name => 'head-up threshold';

  @override
  Set<HeadGesture> get gestures => const {HeadGesture.nod};

  @override
  Stream<HeadGesture> watch() {
    final detector = NodDetector();
    final lease = _lease();
    DateTime? quietUntil;
    StreamSubscription<GlassesEvent>? subscription;
    late final StreamController<HeadGesture> controller;
    controller = StreamController<HeadGesture>(
      onListen: () {
        subscription =
            (_events ?? GlassesEventLog.instance.arrivals).listen((event) {
          final kind = event.event;
          if (kind == null) return;
          final quiet = quietUntil;
          if (quiet != null && event.at.isBefore(quiet)) return;
          final gesture = detector.onEvent(kind, event.at);
          if (gesture != null) controller.add(gesture);
        });
        // Nods at the old angle count while the new one is being set.
        lease?.lower().then((_) {
          detector.reset();
          quietUntil = DateTime.now().add(settle);
        });
      },
      onCancel: () async {
        await subscription?.cancel();
        await lease?.restore();
      },
    );
    return controller.stream;
  }
}

/// What the nods seen in the pitch mean.
///
/// Today every nod is a yes and nothing reads as no: a shake turns the
/// head about the vertical, which the glasses do not report over BLE. If
/// another movement is chosen for no — two nods close together, say — it
/// is a [NodMeaning] that reports [HeadGesture.shake] and lists it in
/// [gestures], handed to [PitchNodSource]; nothing else changes. Which
/// movement that should be is not decided.
abstract class NodMeaning {
  /// What [read] may report. The question on the lens promises these.
  Set<HeadGesture> get gestures;

  /// The answers, from the nods as they come. Free to hold a nod back for
  /// a while to see whether another follows.
  Stream<HeadGesture> read(Stream<PitchNod> nods);
}

/// Every nod is a yes.
class NodIsYes implements NodMeaning {
  const NodIsYes();

  @override
  Set<HeadGesture> get gestures => const {HeadGesture.nod};

  @override
  Stream<HeadGesture> read(Stream<PitchNod> nods) =>
      nods.map((_) => HeadGesture.nod);
}

/// One temple's pitch, in hundredths of a degree, or null when it did not
/// answer.
typedef PitchReader = Future<int?> Function(GlassSide side);

/// Nods from the head's pitch, polled with `#p` while a question waits.
///
/// Asks the right temple first: analysed in the firmware 1.6.6, it is the
/// master, the only one that runs the IMU. The left one is never asked
/// while the right answers. Should the right stay silent for
/// [probeRounds] rounds, both are asked, as before that was known, and
/// those that answer with a pitch are kept; if both do, the one whose pitch
/// moves is kept as soon as the other's has not. Each reading goes through
/// a [PitchNodDetector]; what the nods mean is up to [meaning].
///
/// When no temple answers, or answers stop, [fallback] takes over for the
/// rest of the question — the head-up threshold, which then lowers the
/// head-up angle as it always has. While `#p` answers, the fallback is not
/// watched at all, so the angle is left alone.
///
/// Nothing is written to the glasses but the request itself.
class PitchNodSource implements HeadGestureSource {
  PitchNodSource({
    this.fallback,
    PitchReader? read,
    this.meaning = const NodIsYes(),
    this.pollEvery = defaultPollEvery,
    DateTime Function()? now,
    PitchNodDetector Function()? detector,
  })  : _read = read ?? _readGlasses,
        _now = now ?? DateTime.now,
        _detector = detector ?? _defaultDetector;

  static Future<int?> _readGlasses(GlassSide side) =>
      GlassesSettingsService.singleton.readHeadPitch(side);

  static PitchNodDetector _defaultDetector() => PitchNodDetector(
        log: (message) => debugPrint('PitchNodSource: $message'),
      );

  /// About 10 Hz. The glasses refresh the pitch about 12 times a second
  /// with the head down and 26 with it up; a nod is away from rest for
  /// 300 ms or more, so it is read at least three times. Each request is
  /// two bytes and each reply twenty.
  static const Duration defaultPollEvery = Duration(milliseconds: 100);

  /// Rounds of asking the right temple, then both, before deciding `#p`
  /// gets no answer. One lost frame is not a firmware without `#p`; more
  /// would only delay the fallback.
  static const int probeRounds = 2;

  /// Requests in a row a temple may leave unanswered before it is given
  /// up: half a second or more without a pitch, longer than a nod.
  static const int maxMisses = 5;

  final HeadGestureSource? fallback;
  final NodMeaning meaning;
  final Duration pollEvery;
  final PitchReader _read;
  final DateTime Function() _now;
  final PitchNodDetector Function() _detector;

  @override
  String get name => 'head pitch (#p)';

  /// Drawn on the lens before anyone knows whether `#p` will answer, so
  /// the fallback's gestures are included.
  @override
  Set<HeadGesture> get gestures =>
      {...meaning.gestures, ...?fallback?.gestures};

  @override
  Stream<HeadGesture> watch() {
    _PitchWatch? watch;
    late final StreamController<HeadGesture> controller;
    controller = StreamController<HeadGesture>(
      onListen: () {
        watch = _PitchWatch(this, controller)..start();
      },
      onCancel: () => watch?.stop(),
    );
    return controller.stream;
  }
}

/// One temple being polled during a question.
class _PitchTrack {
  _PitchTrack(this.detector);

  final PitchNodDetector detector;
  int? first;
  bool answered = false;

  /// True once its pitch has changed: a temple whose IMU is not running
  /// may answer, but always with the same value.
  bool moving = false;
  int misses = 0;
}

/// The polling for one question, from [start] to [stop].
class _PitchWatch {
  _PitchWatch(this.source, this.out);

  final PitchNodSource source;
  final StreamController<HeadGesture> out;
  final StreamController<PitchNod> _nods = StreamController<PitchNod>();
  StreamSubscription<HeadGesture>? _answers;
  StreamSubscription<HeadGesture>? _fallback;
  bool _stopped = false;

  void start() {
    _answers = source.meaning
        .read(_nods.stream)
        .listen(out.add, onError: out.addError);
    unawaited(_poll());
  }

  Future<void> _poll() async {
    // The right temple alone first; both only if it stays silent.
    final tracks = {GlassSide.right: _PitchTrack(source._detector())};
    var rightFirst = true;
    var probing = true;
    var round = 0;

    while (!_stopped) {
      final started = source._now();
      final sides = tracks.keys.toList();
      final readings = await Future.wait(sides.map(source._read));
      if (_stopped) return;
      final at = source._now();
      round++;

      for (var i = 0; i < sides.length; i++) {
        final track = tracks[sides[i]]!;
        final pitch = readings[i];
        if (pitch == null) {
          track.misses++;
          continue;
        }
        track.answered = true;
        track.misses = 0;
        final first = track.first ??= pitch;
        if (pitch != first) track.moving = true;
        final nod = track.detector.onSample(pitch, at);
        if (nod != null) _nods.add(nod);
      }

      if (probing) {
        final allAnswered = tracks.values.every((track) => track.answered);
        if (!allAnswered && round < PitchNodSource.probeRounds) {
          await _pace(started);
          continue;
        }
        if (rightFirst && !allAnswered) {
          // Not the firmware the right temple was found to be the master
          // in: ask both, and keep whichever answers and moves.
          debugPrint('PitchNodSource: the right temple does not answer #p, '
              'asking both');
          rightFirst = false;
          round = 0;
          tracks
            ..clear()
            ..addAll({
              for (final side in GlassSide.values)
                side: _PitchTrack(source._detector()),
            });
          await _pace(started);
          continue;
        }
        probing = false;
        tracks.removeWhere((_, track) => !track.answered);
        if (tracks.isEmpty) {
          _fallBack('no temple answers #p');
          return;
        }
        debugPrint('PitchNodSource: #p answered by '
            '${tracks.keys.map((side) => side.name).join(' and ')}');
      } else {
        tracks.removeWhere((side, track) {
          final lost = track.misses >= PitchNodSource.maxMisses;
          if (lost) {
            debugPrint('PitchNodSource: ${side.name} stopped answering');
          }
          return lost;
        });
        if (tracks.isEmpty) {
          _fallBack('#p stopped answering');
          return;
        }
      }

      // Both answer and only one moves: the other is not running an IMU.
      final moving = [
        for (final entry in tracks.entries)
          if (entry.value.moving) entry.key,
      ];
      if (tracks.length > 1 && moving.length == 1) {
        tracks.removeWhere((side, _) => side != moving.single);
        debugPrint('PitchNodSource: the pitch comes from the '
            '${moving.single.name} temple');
      }

      await _pace(started);
    }
  }

  /// Waits out the rest of the polling period begun at [started].
  Future<void> _pace(DateTime started) async {
    final wait = source.pollEvery - source._now().difference(started);
    if (wait > Duration.zero) await Future<void>.delayed(wait);
  }

  void _fallBack(String why) {
    final fallback = source.fallback;
    debugPrint('PitchNodSource: $why'
        '${fallback == null ? '' : ', falling back to ${fallback.name}'}');
    if (fallback == null || _stopped) return;
    _fallback = fallback.watch().listen(out.add, onError: out.addError);
  }

  Future<void> stop() async {
    _stopped = true;
    // Both let go at once: the fallback's own cleanup (putting the head-up
    // angle back) does not wait behind the other cancel.
    final cancels = [_answers?.cancel(), _fallback?.cancel()];
    unawaited(_nods.close());
    await Future.wait(cancels.nonNulls);
  }
}
