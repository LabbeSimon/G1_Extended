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
