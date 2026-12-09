import 'dart:async';

import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/services/glasses_event_log.dart';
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
/// An interface because the one source known today is a poor one: the
/// glasses report no motion, only the head crossing the display angle (see
/// [TiltNodSource]). If a better signal turns up in the firmware — a raw
/// IMU stream, or a gesture command nobody has named yet — it plugs in here
/// with YesNoService.addHeadSource, and the yes/no question gains it
/// without anything else changing.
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
