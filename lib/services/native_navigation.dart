import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/navigation.dart';
import 'package:g1_extended/models/g1/lens_screen.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/services/glasses_event_log.dart';
import 'package:g1_extended/services/glasses_teleprompter.dart';
import 'package:g1_extended/services/navigation_log.dart';

/// Why the navigation screen went away without being closed from here.
enum NavigationEnd {
  /// The wearer dismissed it: a double tap, or a heartbeat answer saying
  /// the screen is gone. They do not want it back right away.
  wearer,

  /// The link was lost: the glasses disconnected, or stopped answering the
  /// heartbeat for [NativeNavigation.watchdogBeats] seconds. The screen
  /// can be opened again as soon as they are back.
  lost,
}

/// Why [NativeNavigation.show] did not put the directions on the screen.
enum NavigationFailure {
  /// Not connected, or the glasses did not take the screen or the
  /// direction: another screen was up, or a frame went unanswered.
  refused,

  /// The screen opened but its two maps could not be got across whole, so
  /// it stayed on its waiting animation; it has been closed.
  maps,
}

/// Drives the glasses' own navigation screen the way the official app does:
/// open it, send each instruction to the left temple then the right, keep it
/// alive with a heartbeat a second to the right temple, close it at the end.
///
/// The heartbeat is also how the screen is known to be still there. Its
/// answer says whether the glasses show it; its silence for twenty seconds,
/// like a disconnection, means they have lost it. Either way the screen is
/// taken as closed and [ended] says why, so the next instruction opens it
/// again instead of being sent to a screen that is not there.
///
/// An opened screen waits, under "your route is being generated", for its
/// two maps, and shows nothing else until each temple has both whole. Each
/// map is sent until the temple says it took it; when that cannot be
/// done, the screen is closed and [show] says so ([lastFailure]), so that
/// the directions go to text rather than leave the wearer before a
/// waiting animation.
///
/// Every exchange goes through one queue. Replies are matched by command
/// byte, and a second request for 0x0A while one is waiting would cancel the
/// first — a heartbeat landing during an instruction would make that
/// instruction look refused.
class NativeNavigation {
  NativeNavigation({
    TeleprompterLink? link,
    Stream<int>? wearerEvents,
    NavigationLog? log,
  })  : _link = link ?? BluetoothTeleprompterLink(),
        _log = log ?? NavigationLog.singleton,
        _wearerEvents = wearerEvents ??
            GlassesEventLog.instance.changes
                .where((events) => events.isNotEmpty)
                .map((events) => events.first.subcommand);

  static final NativeNavigation singleton = NativeNavigation();

  /// The same left-then-right exchange the teleprompter uses.
  final TeleprompterLink _link;

  /// The glasses' 0xF5 sub-codes, as they arrive.
  final Stream<int> _wearerEvents;

  /// What was sent and answered, for the diagnostic report.
  final NavigationLog _log;

  static const Duration timeout = Duration(seconds: 2);
  static const Duration exitTimeout = Duration(seconds: 3);
  static const Duration beatEvery = Duration(seconds: 1);
  static const Duration retryPause = Duration(milliseconds: 20);

  /// The wait for the answer to a map's first or last packet. The right
  /// temple answers the last one only once its screen has taken the map.
  static const Duration mapTimeout = Duration(seconds: 2);

  /// Sendings of a map to a temple before giving up on it: the first, then
  /// the retries of a map that temple did not take whole.
  static const int mapAttempts = 3;

  /// The longest the glasses are left on their waiting animation. Past
  /// this, a map not yet taken is not sent again: the screen is closed and
  /// the directions go to text.
  static const Duration mapsDeadline = Duration(seconds: 45);

  /// Heartbeats without a live answer before the screen counts as lost:
  /// the official app's twenty-second watchdog, at one beat a second.
  static const int watchdogBeats = 20;

  int _seq = 0;
  /// The counter carried by the heartbeat. The glasses answer with a copy
  /// of it (analysed in firmware 1.6.6), and an answer of 0 is how they say
  /// the screen is gone: starting at 0 ended every trip at its first beat.
  int _beat = 1;
  int _silentBeats = 0;
  bool _open = false;
  bool _busy = false;

  /// Set by the heartbeat timer when a beat fell due while the queue was
  /// busy sending the maps: they send it between two packets.
  bool _beatDue = false;

  /// Set when the maps have taken [mapsDeadline]: no packet more.
  bool _mapsLate = false;

  /// Why the last [show] returned false.
  NavigationFailure? _lastFailure;
  Timer? _heartbeat;
  StreamSubscription<int>? _wearer;
  Future<void> _queue = Future.value();
  final StreamController<NavigationEnd> _ended =
      StreamController<NavigationEnd>.broadcast();

  /// True while the navigation screen is open on the glasses.
  bool get isOpen => _open;

  /// The screen went away on the glasses' side.
  Stream<NavigationEnd> get ended => _ended.stream;

  /// Why the last [show] that returned false did: null after one that
  /// went through.
  NavigationFailure? get lastFailure => _lastFailure;

  /// Shows [route], opening the screen first if needed. False when the
  /// glasses would not take it, so the caller can fall back to plain text.
  Future<bool> show(
    NavigationRoute route, {
    String speed = '',
  }) =>
      _serial(() async {
        _lastFailure = null;
        if (!_link.isConnected) return _failed(NavigationFailure.refused);
        if (!_open) {
          // retryCount 3, as the official navigateStart.
          if (!await _both(NavigationProtocol.start(seq: _next()), 4, timeout,
              'start')) {
            return _failed(NavigationFailure.refused);
          }
          _open = true;
          _silentBeats = 0;
          _beatDue = false;
          _heartbeat?.cancel();
          _heartbeat = Timer.periodic(beatEvery, (_) => _tick());
          _wearer ??= _wearerEvents.listen(_onWearerEvent);
          _log.state('open');
          if (!await _screenIsUp()) return _failed(NavigationFailure.refused);
          if (!await _sendBlankMaps()) {
            if (_open) {
              // Still on the waiting animation, as far as anyone can
              // tell: closed here, and the caller falls back to text.
              await _closeNow();
              return _failed(NavigationFailure.maps);
            }
            return _failed(NavigationFailure.refused);
          }
        }
        final frame = NavigationProtocol.route(
          seq: _next(),
          icon: route.icon,
          remainingTime: route.remainingTime,
          remainingDistance: route.remainingDistance,
          roadName: route.road,
          nextDirectionDistance: route.distance,
          speed: speed,
        );
        return await _both(frame, 4, timeout, 'route') ||
            _failed(NavigationFailure.refused);
      });

  bool _failed(NavigationFailure why) {
    _lastFailure = why;
    return false;
  }

  /// Tells the glasses the destination is reached.
  Future<void> arrive(String text) => _serial(() async {
        if (!_open || !_link.isConnected) return;
        // retryCount 5, as the official navigateArrive.
        await _both(NavigationProtocol.arrive(seq: _next(), text: text), 6,
            timeout, 'arrive');
      });

  /// Closes the navigation screen, after whatever is already queued: an
  /// opening still under way is closed too, and its heartbeat with it.
  Future<void> close() => _serial(_closeNow);

  Future<void> _closeNow() async {
    _stopWatching();
    if (!_open) return;
    _open = false;
    _log.state('closed');
    if (!_link.isConnected) return;
    // retryCount 5, 3 s, as the official navigateExit.
    await _both(NavigationProtocol.exit(seq: _next()), 6, exitTimeout, 'exit');
  }

  /// Sends both maps, blank, until each temple has taken each of them
  /// whole: without them the glasses stay on their waiting animation (see
  /// [NavigationProtocol.blankMaps]). False when they could not be got
  /// across, or the screen went away meanwhile.
  ///
  /// Taken is what the temple says, and nothing else: it answers the last
  /// packet of a map with status 0 once it holds every packet, in order,
  /// and with 1 when one went missing or came out of order. After such a
  /// gap it answers every packet with 1 and the map stays incomplete until
  /// it starts again from its first packet (analysed in the firmware 1.6.6,
  /// seen in its emulation). A map a temple did not take is sent to it
  /// again, whole, up to [mapAttempts] times. Nothing more is sent after
  /// [mapsDeadline]: by then the screen is closed and text takes over.
  ///
  /// Only the first and the last packet of a map are answered (see
  /// [NavigationProtocol.mapFrameAnswered]); the others are written without
  /// waiting. Some 115 packets to each temple, at the pace of writes that
  /// are acknowledged, so the heartbeat goes on between two packets, and
  /// its answers count: taken for silence, they used to close the screen
  /// on this side twenty seconds into the maps on a slow link.
  Future<bool> _sendBlankMaps() async {
    _mapsLate = false;
    final deadline = Timer(mapsDeadline, () => _mapsLate = true);
    const maps = [NavigationProtocol.smallMapSub, NavigationProtocol.wideMapSub];
    final missing = {
      for (final side in GlassSide.values) side: {...maps},
    };
    try {
      for (var attempt = 1; attempt <= mapAttempts && !_mapsLate; attempt++) {
        for (final sub in maps) {
          final sides = [
            for (final side in [GlassSide.left, GlassSide.right])
              if (missing[side]!.contains(sub)) side,
          ];
          if (sides.isEmpty || _mapsLate) continue;
          final taken = await _sendMap(sub, sides, attempt);
          if (taken == null) return false;
          for (final side in taken) {
            missing[side]!.remove(sub);
          }
        }
        if (missing.values.every((left) => left.isEmpty)) {
          _log.state('maps taken', 'attempt $attempt');
          return true;
        }
        // Sending them again is pointless if something else took the lens.
        if (!await _screenIsUp()) return false;
      }
      final notTaken = [
        for (final side in [GlassSide.left, GlassSide.right])
          for (final sub in missing[side]!)
            '${side == GlassSide.left ? 'L' : 'R'} ${_mapName(sub)}',
      ];
      debugPrint('NativeNavigation: maps not taken: ${notTaken.join(', ')}');
      _log.state(_mapsLate ? 'maps too slow' : 'maps not taken',
          notTaken.join(', '));
      return false;
    } finally {
      deadline.cancel();
    }
  }

  /// Sends map [sub], blank, to [sides], each packet to each of them in
  /// turn. The temples that took it whole, or null when the screen went
  /// away or the glasses did meanwhile.
  Future<Set<GlassSide>?> _sendMap(
      int sub, List<GlassSide> sides, int attempt) async {
    final bytes = sub == NavigationProtocol.smallMapSub
        ? NavigationProtocol.smallMapBytes
        : NavigationProtocol.wideMapBytes;
    final frames = NavigationProtocol.mapFrames(sub, Uint8List(bytes), _next);
    final taken = <GlassSide>{};
    // Why a temple's copy is already lost: nothing more is sent to it.
    final lost = <GlassSide, String>{};
    for (var i = 0; i < frames.length && !_mapsLate; i++) {
      if (!_open || !_link.isConnected) return null;
      final frame = frames[i];
      final last = i == frames.length - 1;
      for (final side in sides) {
        if (lost.containsKey(side)) continue;
        if (!NavigationProtocol.mapFrameAnswered(frame)) {
          if (!await _link.write(side, frame)) {
            lost[side] = 'packet ${i + 1} not written';
          }
          continue;
        }
        final reply = await _link.exchange(
          side,
          frame,
          accept: (reply) => NavigationProtocol.matches(reply, frame),
          timeout: mapTimeout,
        );
        if (reply == null) {
          if (last) lost[side] = 'no answer to the last packet';
        } else if (!NavigationProtocol.mapTaken(reply, frame)) {
          lost[side] = 'status ${reply.last} on packet ${i + 1}';
        } else if (last) {
          taken.add(side);
        }
      }
      if (_beatDue && !await _beatNow()) return null;
    }
    for (final side in sides) {
      _log.frame(
        _mapName(sub),
        side: side,
        packets: frames.length,
        answer: taken.contains(side) ? 'taken' : lost[side] ?? 'not taken',
        attempt: attempt,
      );
    }
    return taken;
  }

  static String _mapName(int sub) =>
      sub == NavigationProtocol.smallMapSub ? 'small map' : 'wide map';

  /// Whether the glasses really show the navigation screen.
  ///
  /// A start made while another screen is up (a text, a teleprompter, a
  /// translation) is acknowledged and dropped (analysed in firmware 1.6.6;
  /// see [LensScreen]): without asking, this side would believe the screen
  /// open and keep feeding one that is not there. Glasses that do not
  /// answer the question are taken at their word.
  Future<bool> _screenIsUp() async {
    final shown = await _shownScreen();
    if (shown == null || shown == LensScreen.navigation) return true;
    _end(NavigationEnd.lost, 'screen 0x${shown.toRadixString(16)} is up');
    return false;
  }

  /// The screen the right temple shows, or null when it does not say.
  Future<int?> _shownScreen() async {
    final reply = await _link.exchange(
      GlassSide.right,
      LensScreen.query(_next()),
      accept: LensScreen.answers,
      timeout: timeout,
    );
    final shown = LensScreen.parse(reply);
    _log.frame('screen query',
        side: GlassSide.right,
        answer: shown == null
            ? 'no answer'
            : 'screen 0x${shown.toRadixString(16).padLeft(2, '0')}');
    return shown;
  }

  void _tick() {
    if (!_open) return;
    // The official app resets its navigation when the glasses disconnect:
    // whatever they showed is gone once they are back.
    if (!_link.isConnected) {
      _end(NavigationEnd.lost, 'glasses disconnected');
      return;
    }
    if (++_silentBeats > watchdogBeats) {
      _end(NavigationEnd.lost, 'no heartbeat answer for 20 s');
      return;
    }
    // A beat that would queue behind a slow exchange is not worth keeping;
    // the maps send theirs between two packets.
    if (_busy) {
      _beatDue = true;
      return;
    }
    unawaited(_serial(() async {
      if (!_open || !_link.isConnected) return;
      await _beatNow();
    }));
  }

  /// One heartbeat to the right temple. False when its answer says the
  /// screen is gone, which ends it here too.
  Future<bool> _beatNow() async {
    _beatDue = false;
    final reply = await _link.exchange(
      GlassSide.right,
      NavigationProtocol.heartbeat(seq: _next(), beat: _beat),
      accept: NavigationProtocol.isHeartbeatReply,
      timeout: timeout,
    );
    if (!_open) return false;
    if (reply == null) {
      _log.beat(answered: false);
      return true;
    }
    if (NavigationProtocol.heartbeatSaysAlive(reply)) {
      _silentBeats = 0;
      _beat = nextBeat(_beat);
      _log.beat(answered: true);
      return true;
    }
    _log.beat(answered: true, alive: false);
    _end(NavigationEnd.wearer, 'heartbeat says the screen is gone');
    return false;
  }

  /// A double tap leaves any screen on the glasses; the official app ends
  /// its navigation on it. It also does on silent mode, but this app sets
  /// silent mode itself at every sync when the display is switched off, so
  /// that one is left to the heartbeat: if the screen is really gone, its
  /// next answer says so.
  void _onWearerEvent(int subcommand) {
    if (!_open) return;
    if (subcommand == StateEvent.touchbarDoubleTap.id) {
      _end(NavigationEnd.wearer, 'double tap');
    }
  }

  void _end(NavigationEnd why, String detail) {
    if (!_open) return;
    debugPrint('NativeNavigation: screen ended (${why.name}): $detail');
    _log.state('ended (${why.name})', detail);
    _open = false;
    _stopWatching();
    _ended.add(why);
  }

  void _stopWatching() {
    _heartbeat?.cancel();
    _heartbeat = null;
    _silentBeats = 0;
    _beatDue = false;
    unawaited(_wearer?.cancel());
    _wearer = null;
  }

  int _next() => _seq = (_seq + 1) % 255;

  /// 1 to 255 and round again, never 0.
  @visibleForTesting
  static int nextBeat(int beat) => beat % 255 + 1;

  /// Set by a start: the next route goes into the log.
  bool _routeUnlogged = false;

  /// L then R; the whole exchange again on failure, [attempts] times.
  /// [kind] names the frame in the log.
  Future<bool> _both(
      Uint8List frame, int attempts, Duration wait, String kind) async {
    for (var attempt = 1; attempt <= attempts; attempt++) {
      if (!_link.isConnected) break;
      final left = await _side(GlassSide.left, frame, wait);
      final right =
          left == null ? await _side(GlassSide.right, frame, wait) : null;
      if (left == null && right == null) {
        // A route goes out every few seconds: only the first after an
        // opening, or one that needed a retry, is worth a line.
        if (kind != 'route' || attempt > 1 || _routeUnlogged) {
          _log.frame(kind, answer: 'ok', attempt: attempt);
        }
        if (kind == 'route') _routeUnlogged = false;
        if (kind == 'start') _routeUnlogged = true;
        return true;
      }
      _log.frame(kind,
          side: left != null ? GlassSide.left : GlassSide.right,
          answer: left ?? right,
          attempt: attempt);
      await Future.delayed(retryPause);
    }
    debugPrint('NativeNavigation: 0x0A sub ${frame[4]} refused');
    return false;
  }

  /// Null when [side] took [frame]; otherwise what it said.
  Future<String?> _side(GlassSide side, Uint8List frame, Duration wait) async {
    final reply = await _link.exchange(
      side,
      frame,
      accept: (reply) => NavigationProtocol.matches(reply, frame),
      timeout: wait,
    );
    if (reply == null) return 'no answer';
    if (NavigationProtocol.succeeded(reply, frame)) return null;
    return 'status 0x${reply[5].toRadixString(16).padLeft(2, '0')}';
  }

  Future<T> _serial<T>(Future<T> Function() job) {
    final result = _queue.then((_) async {
      _busy = true;
      try {
        return await job();
      } finally {
        _busy = false;
      }
    });
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }
}
