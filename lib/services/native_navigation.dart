import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/navigation.dart';
import 'package:g1_extended/models/g1/lens_screen.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/services/glasses_event_log.dart';
import 'package:g1_extended/services/glasses_teleprompter.dart';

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
/// Every exchange goes through one queue. Replies are matched by command
/// byte, and a second request for 0x0A while one is waiting would cancel the
/// first — a heartbeat landing during an instruction would make that
/// instruction look refused.
class NativeNavigation {
  NativeNavigation({TeleprompterLink? link, Stream<int>? wearerEvents})
      : _link = link ?? BluetoothTeleprompterLink(),
        _wearerEvents = wearerEvents ??
            GlassesEventLog.instance.changes
                .where((events) => events.isNotEmpty)
                .map((events) => events.first.subcommand);

  static final NativeNavigation singleton = NativeNavigation();

  /// The same left-then-right exchange the teleprompter uses.
  final TeleprompterLink _link;

  /// The glasses' 0xF5 sub-codes, as they arrive.
  final Stream<int> _wearerEvents;

  static const Duration timeout = Duration(seconds: 2);
  static const Duration exitTimeout = Duration(seconds: 3);
  static const Duration beatEvery = Duration(seconds: 1);
  static const Duration retryPause = Duration(milliseconds: 20);
  static const Duration mapTimeout = Duration(milliseconds: 600);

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
  Timer? _heartbeat;
  StreamSubscription<int>? _wearer;
  Future<void> _queue = Future.value();
  final StreamController<NavigationEnd> _ended =
      StreamController<NavigationEnd>.broadcast();

  /// True while the navigation screen is open on the glasses.
  bool get isOpen => _open;

  /// The screen went away on the glasses' side.
  Stream<NavigationEnd> get ended => _ended.stream;

  /// Shows [route], opening the screen first if needed. False when the
  /// glasses would not take it, so the caller can fall back to plain text.
  Future<bool> show(
    NavigationRoute route, {
    String speed = '',
  }) =>
      _serial(() async {
        if (!_link.isConnected) return false;
        if (!_open) {
          // retryCount 3, as the official navigateStart.
          if (!await _both(NavigationProtocol.start(seq: _next()), 4, timeout)) {
            return false;
          }
          _open = true;
          _silentBeats = 0;
          _heartbeat?.cancel();
          _heartbeat = Timer.periodic(beatEvery, (_) => _tick());
          _wearer ??= _wearerEvents.listen(_onWearerEvent);
          if (!await _screenIsUp()) return false;
          await _sendBlankMaps();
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
        return _both(frame, 4, timeout);
      });

  /// Tells the glasses the destination is reached.
  Future<void> arrive(String text) => _serial(() async {
        if (!_open || !_link.isConnected) return;
        // retryCount 5, as the official navigateArrive.
        await _both(NavigationProtocol.arrive(seq: _next(), text: text), 6,
            timeout);
      });

  /// Closes the navigation screen, after whatever is already queued: an
  /// opening still under way is closed too, and its heartbeat with it.
  Future<void> close() => _serial(() async {
        _stopWatching();
        if (!_open) return;
        _open = false;
        if (!_link.isConnected) return;
        // retryCount 5, 3 s, as the official navigateExit.
        await _both(NavigationProtocol.exit(seq: _next()), 6, exitTimeout);
      });

  /// Sends both maps, blank: without them the glasses stay on their
  /// waiting animation (see [NavigationProtocol.blankMaps]). Some 115
  /// frames to each temple, so the heartbeat is kept up in between: the
  /// glasses give up on a screen that has had none for ten seconds.
  ///
  /// Only the first and the last frame of each map are answered (see
  /// [NavigationProtocol.mapFrameAnswered]); the others are written without
  /// waiting. Waiting [mapTimeout] on each of them put up to two minutes
  /// between the start and the first direction.
  Future<void> _sendBlankMaps() async {
    final frames = NavigationProtocol.blankMaps(_next);
    final beat = Stopwatch()..start();
    var refused = 0;
    for (final frame in frames) {
      if (!_open || !_link.isConnected) return;
      final answered = NavigationProtocol.mapFrameAnswered(frame);
      for (final side in [GlassSide.left, GlassSide.right]) {
        if (!answered) {
          if (!await _link.write(side, frame)) refused++;
          continue;
        }
        final reply = await _link.exchange(
          side,
          frame,
          accept: (reply) => NavigationProtocol.matches(reply, frame),
          timeout: mapTimeout,
        );
        if (reply == null || !NavigationProtocol.mapTaken(reply, frame)) {
          refused++;
        }
      }
      if (beat.elapsed >= beatEvery) {
        beat.reset();
        await _link.exchange(
          GlassSide.right,
          NavigationProtocol.heartbeat(seq: _next(), beat: _beat),
          accept: NavigationProtocol.isHeartbeatReply,
          timeout: timeout,
        );
        _beat = nextBeat(_beat);
      }
    }
    if (refused > 0) {
      debugPrint('NativeNavigation: $refused map frames unanswered or refused');
    }
  }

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
    _end(NavigationEnd.lost,
        'start dropped, screen 0x${shown.toRadixString(16)} is up');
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
    return LensScreen.parse(reply);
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
    // A beat that would queue behind a slow exchange is not worth keeping.
    if (_busy) return;
    unawaited(_serial(() async {
      if (!_open || !_link.isConnected) return;
      final frame = NavigationProtocol.heartbeat(seq: _next(), beat: _beat);
      final reply = await _link.exchange(
        GlassSide.right,
        frame,
        accept: NavigationProtocol.isHeartbeatReply,
        timeout: timeout,
      );
      if (reply == null || !_open) return;
      if (NavigationProtocol.heartbeatSaysAlive(reply)) {
        _silentBeats = 0;
        _beat = nextBeat(_beat);
      } else {
        _end(NavigationEnd.wearer, 'heartbeat says the screen is gone');
      }
    }));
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
    _open = false;
    _stopWatching();
    _ended.add(why);
  }

  void _stopWatching() {
    _heartbeat?.cancel();
    _heartbeat = null;
    _silentBeats = 0;
    unawaited(_wearer?.cancel());
    _wearer = null;
  }

  int _next() => _seq = (_seq + 1) % 255;

  /// 1 to 255 and round again, never 0.
  @visibleForTesting
  static int nextBeat(int beat) => beat % 255 + 1;

  /// L then R; the whole exchange again on failure, [attempts] times.
  Future<bool> _both(Uint8List frame, int attempts, Duration wait) async {
    for (var attempt = 0; attempt < attempts; attempt++) {
      if (!_link.isConnected) break;
      if (await _side(GlassSide.left, frame, wait) &&
          await _side(GlassSide.right, frame, wait)) {
        return true;
      }
      await Future.delayed(retryPause);
    }
    debugPrint('NativeNavigation: 0x0A sub ${frame[4]} refused');
    return false;
  }

  Future<bool> _side(GlassSide side, Uint8List frame, Duration wait) async {
    final reply = await _link.exchange(
      side,
      frame,
      accept: (reply) => NavigationProtocol.matches(reply, frame),
      timeout: wait,
    );
    return reply != null && NavigationProtocol.succeeded(reply, frame);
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
