import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/lens_screen.dart';
import 'package:g1_extended/models/g1/teleprompter.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/bluetooth_reciever.dart';
import 'package:g1_extended/services/glasses_event_log.dart';
import 'package:g1_extended/services/lens_screen_reader.dart';

/// What a teleprompter session needs from the radio: write to one temple and
/// wait for the answer that [accept] recognises.
abstract interface class TeleprompterLink {
  bool get isConnected;

  /// Returns the answer, or null when the write failed or nothing came back
  /// within [timeout].
  Future<List<int>?> exchange(
    GlassSide side,
    Uint8List frame, {
    required bool Function(List<int> reply) accept,
    required Duration timeout,
  });

  /// Writes [frame] to one temple without waiting for an answer, for the
  /// frames the glasses never answer. False when the write failed.
  Future<bool> write(GlassSide side, Uint8List frame);
}

class BluetoothTeleprompterLink implements TeleprompterLink {
  BluetoothTeleprompterLink({
    BluetoothManager? bluetooth,
    BluetoothReciever? receiver,
  })  : _bluetooth = bluetooth ?? BluetoothManager.singleton,
        _receiver = receiver ?? BluetoothReciever();

  final BluetoothManager _bluetooth;
  final BluetoothReciever _receiver;

  @override
  bool get isConnected => _bluetooth.isConnected;

  @override
  Future<List<int>?> exchange(
    GlassSide side,
    Uint8List frame, {
    required bool Function(List<int> reply) accept,
    required Duration timeout,
  }) async {
    final glass =
        side == GlassSide.left ? _bluetooth.leftGlass : _bluetooth.rightGlass;
    if (glass == null) return null;

    // Listening starts before the write, or a quick answer would be missed.
    final reply = _receiver.awaitReply(
      frame[0],
      timeout: timeout,
      accept: accept,
      side: side,
    );
    if (!await glass.sendData(frame)) return null;
    return reply;
  }

  @override
  Future<bool> write(GlassSide side, Uint8List frame) async {
    final glass =
        side == GlassSide.left ? _bluetooth.leftGlass : _bluetooth.rightGlass;
    return glass != null && await glass.sendData(frame);
  }
}

/// How [GlassesTeleprompter.start] went.
enum TeleprompterStart {
  started,

  /// Another screen holds the lens ([GlassesTeleprompter.blockingScreen]);
  /// nothing was sent. Starting again with `closeCurrent` closes it first.
  busy,

  /// The glasses dropped the start: the left temple took it, the right one
  /// never opened the screen.
  refused,

  /// Not connected, nothing to show, or a frame went unanswered.
  failed,
}

/// Runs the glasses' own teleprompter, which scrolls a script on the lens
/// instead of redrawing it page by page through the text command.
///
/// Mirrors what the official app does: every frame goes to the left temple,
/// then to the right one only if the left took it; a heartbeat goes to the
/// right temple every two seconds; screens that are overtaken before they
/// are sent are dropped rather than queued.
class GlassesTeleprompter {
  GlassesTeleprompter({
    TeleprompterLink? link,
    Stream<GlassesEvent>? taps,
  })  : _link = link ?? BluetoothTeleprompterLink(),
        _taps = taps ??
            GlassesEventLog.instance.changes
                .where((events) => events.isNotEmpty)
                .map((events) => events.first);

  /// The session on the glasses right now, if any. The receiver leaves the
  /// touchpad to it while it runs.
  static GlassesTeleprompter? active;

  static bool get isActive => active != null;

  static const Duration heartbeatInterval = Duration(seconds: 2);

  /// The official app gives up after this many unanswered heartbeats;
  /// here, after this many beats in a row without an answer to `39`.
  static const int heartbeatsLostBeforeGivingUp = 10;

  // The official app waits 3 s for a start packet, 0.5 s (left) and 1 s
  // (right) for a screen, and 2 s for a heartbeat. The left gets a little
  // more here: this app writes with response, which takes longer.
  static const Duration _startTimeout = Duration(seconds: 3);
  static const Duration _leftTimeout = Duration(seconds: 1);
  static const Duration _rightTimeout = Duration(seconds: 1);
  static const Duration _heartbeatTimeout = Duration(seconds: 2);

  /// The official app only reports a pause once this much has run.
  static const Duration _minimumBeforePause = Duration(seconds: 3);

  final TeleprompterLink _link;
  final Stream<GlassesEvent> _taps;

  List<String> _lines = const [];
  TeleprompterMode _mode = TeleprompterMode.manual;
  int _seq = 0;
  int _dashboardSeq = 0;
  int _top = 0;
  bool _running = false;
  bool _scrollAnimates = true;

  Timer? _heartbeat;
  bool _heartbeatInFlight = false;
  int _heartbeatsLost = 0;
  StreamSubscription<GlassesEvent>? _tapSubscription;

  final Stopwatch _clock = Stopwatch();

  bool _sending = false;
  int? _pendingTop;

  /// Called once when the session ends without being asked to: the glasses
  /// were double-tapped out of it, or stopped answering.
  void Function(String reason)? onEnded;

  /// The first line on the lens.
  final ValueNotifier<int> top = ValueNotifier<int>(0);

  bool get isRunning => _running;
  int get lineCount => _lines.length;

  /// The screen that kept the last [start] from opening, if it said.
  int? blockingScreen;

  /// Puts the first screen up.
  ///
  /// Analysed in the firmware 1.6.6, `09 01` only opens the teleprompter on
  /// a lens at rest, or over the dashboard once `56 … 08 00` has been sent.
  /// Over anything else (a notification, a text, navigation…) it is dropped
  /// in silence: the left temple still answers 00, the right one keeps its
  /// answer until some screen opens, and the start state stays behind on
  /// the glasses, where `18` does not reach it. So the lens is asked first
  /// (`39`), and a start the right temple never answers is undone with
  /// `09 05` sent to it.
  ///
  /// With [closeCurrent], whatever holds the lens is closed with `18` first.
  Future<TeleprompterStart> start(
    List<String> lines, {
    TeleprompterMode mode = TeleprompterMode.manual,
    int countdownSeconds = 0,
    bool closeCurrent = false,
  }) async {
    if (_running || lines.isEmpty || !_link.isConnected) {
      return TeleprompterStart.failed;
    }
    await active?.stop();
    blockingScreen = null;

    if (!await _makeRoom(closeCurrent)) return TeleprompterStart.busy;

    _lines = List.unmodifiable(lines);
    _mode = mode;
    _top = 0;
    top.value = 0;
    _scrollAnimates = true;

    final packets = TeleprompterProtocol.screenPackets(_lines, 0);
    final progress = _progress(0);
    for (var i = 0; i < packets.length; i++) {
      final frame = TeleprompterProtocol.start(
        seq: _seq++,
        packetCount: packets.length,
        packetIndex: i + 1,
        mode: mode,
        progress: progress,
        text: packets[i],
        countdownSeconds: countdownSeconds,
      );
      bool answers(List<int> reply) =>
          TeleprompterProtocol.answers(reply, TeleprompterProtocol.subStart);

      final left = await _link.exchange(GlassSide.left, frame,
          accept: answers, timeout: _startTimeout);
      if (left == null || !TeleprompterProtocol.accepted(left)) {
        debugPrint('GlassesTeleprompter: start packet ${i + 1} refused');
        return TeleprompterStart.failed;
      }
      final right = await _link.exchange(GlassSide.right, frame,
          accept: answers, timeout: _startTimeout);
      if (right != null && TeleprompterProtocol.accepted(right)) continue;

      // Only the last packet waits for the screen on the right temple;
      // the others are answered at once.
      if (right != null || i < packets.length - 1) {
        debugPrint('GlassesTeleprompter: start packet ${i + 1} refused');
        return TeleprompterStart.failed;
      }
      final screen = await readLensScreen(_link);
      if (screen == LensScreen.teleprompter) {
        // Its answer was lost, not the screen.
        break;
      }
      debugPrint('GlassesTeleprompter: start dropped, lens on $screen');
      await _link.exchange(GlassSide.right, TeleprompterProtocol.stop(_seq++),
          accept: (reply) =>
              TeleprompterProtocol.answers(reply, TeleprompterProtocol.subStop),
          timeout: _rightTimeout);
      blockingScreen =
          screen == null || LensScreen.isFree(screen) ? null : screen;
      return TeleprompterStart.refused;
    }

    // The official app restarts the sequence once the glasses took the whole
    // first screen: every frame that follows counts again from zero.
    _seq = 0;
    _running = true;
    active = this;
    _clock
      ..reset()
      ..start();
    _heartbeatsLost = 0;
    _heartbeat = Timer.periodic(heartbeatInterval, (_) => _beat());
    _tapSubscription = _taps.listen(_onTap);
    return TeleprompterStart.started;
  }

  /// Clears the lens for the start, or says what holds it. True when the
  /// start may go: a lens at rest, one the glasses could not say anything
  /// about (the start's own answer tells), or the dashboard, which the
  /// official app leaves with `56 … 08 00`.
  Future<bool> _makeRoom(bool closeCurrent) async {
    var screen = await readLensScreen(_link);
    if (screen == null || LensScreen.isFree(screen)) return true;

    if (screen == LensScreen.dashboard) {
      final frame = LensScreen.leaveDashboard(_dashboardSeq++);
      for (final side in GlassSide.values) {
        final reply = await _link.exchange(side, frame,
            accept: LensScreen.leftDashboard, timeout: _rightTimeout);
        if (reply == null) break;
      }
      // Taken or not, the start's own answer says whether it opened.
      return true;
    }

    if (screen == LensScreen.teleprompter) {
      // Left by a run that never stopped it; only the right temple acts on
      // `09 05`.
      await _link.exchange(GlassSide.right, TeleprompterProtocol.stop(_seq++),
          accept: (reply) =>
              TeleprompterProtocol.answers(reply, TeleprompterProtocol.subStop),
          timeout: _rightTimeout);
      screen = await awaitFreeLens(_link);
    } else if (closeCurrent) {
      for (final side in GlassSide.values) {
        await _link.exchange(side, ClearScreen.buildCommand(),
            accept: (reply) => reply.isNotEmpty,
            timeout: const Duration(milliseconds: 500));
      }
      screen = await awaitFreeLens(_link);
    }

    if (screen == null || LensScreen.isFree(screen)) return true;
    blockingScreen = screen;
    return false;
  }

  /// Shows the screen whose first line is [line]. Requests made while a
  /// screen is being sent replace each other; only the last one is sent.
  Future<void> show(int line) async {
    if (!_running || _lines.isEmpty) return;
    final target = line.clamp(0, _lines.length - 1);
    if (target == _top && _pendingTop == null) return;

    _pendingTop = target;
    if (_sending) return;

    _sending = true;
    try {
      while (_running && _pendingTop != null) {
        final next = _pendingTop!;
        _pendingTop = null;
        if (next == _top) continue;
        if (await _sendScreen(next, scrolled: next == _top + 1)) {
          _top = next;
          top.value = next;
        } else {
          // The right temple answers a screen only while the teleprompter
          // runs: one left unanswered may mean it is gone.
          await _checkAlive();
        }
      }
    } finally {
      _sending = false;
    }
  }

  Future<void> nextLine() => show(_top + 1);

  Future<void> nextPage() => show(_top + TeleprompterProtocol.visibleLines);

  Future<void> previousPage() => show(_top - TeleprompterProtocol.visibleLines);

  /// Tells the glasses the timed scroll stopped or resumed.
  Future<bool> pause(bool paused) async {
    if (!_running || _clock.elapsed < _minimumBeforePause) return false;
    if (paused) {
      _clock.stop();
    } else {
      _clock.start();
    }
    final frame = TeleprompterProtocol.pause(
      seq: _seq++,
      paused: paused,
      elapsedSeconds: _clock.elapsed.inSeconds,
    );
    return _sendToBoth(frame, TeleprompterProtocol.answersPause);
  }

  /// Takes the teleprompter off the lens.
  Future<void> stop() async {
    if (!_running) return;
    _end();
    await _sendToBoth(
      TeleprompterProtocol.stop(_seq++),
      (reply) =>
          TeleprompterProtocol.answers(reply, TeleprompterProtocol.subStop),
    );
  }

  void _end() {
    _running = false;
    _heartbeat?.cancel();
    _heartbeat = null;
    _tapSubscription?.cancel();
    _tapSubscription = null;
    _clock.stop();
    _pendingTop = null;
    if (identical(active, this)) active = null;
  }

  Future<bool> _sendScreen(int line, {required bool scrolled}) async {
    final animate = scrolled && _scrollAnimates;
    final packets = TeleprompterProtocol.screenPackets(_lines, line);
    final progress = _progress(line);

    for (var i = 0; i < packets.length; i++) {
      Uint8List frame(bool animated) => TeleprompterProtocol.screen(
            seq: _seq++,
            packetCount: packets.length,
            packetIndex: i + 1,
            progress: progress,
            text: packets[i],
            scrolled: animated,
          );

      var ok = await _toBoth(frame(animate), TeleprompterProtocol.subScreen);
      if (!ok && animate) {
        // Firmware older than 1.2.10 has no scroll animation: stop asking.
        _scrollAnimates = false;
        ok = await _toBoth(frame(false), TeleprompterProtocol.subScreen);
      }
      if (!ok) return false;
    }
    return true;
  }

  int _progress(int line) => TeleprompterProtocol.progress(
        line,
        _lines.length,
        voiceFollow: _mode == TeleprompterMode.voiceFollow,
      );

  /// Left first, then right only if the left took it.
  Future<bool> _toBoth(
    Uint8List frame,
    int sub, {
    Duration leftTimeout = _leftTimeout,
    Duration rightTimeout = _rightTimeout,
  }) async {
    bool answers(List<int> reply) => TeleprompterProtocol.answers(reply, sub);

    final left = await _link.exchange(GlassSide.left, frame,
        accept: answers, timeout: leftTimeout);
    if (left == null || !TeleprompterProtocol.accepted(left)) return false;

    final right = await _link.exchange(GlassSide.right, frame,
        accept: answers, timeout: rightTimeout);
    return right != null && TeleprompterProtocol.accepted(right);
  }

  Future<bool> _sendToBoth(
    Uint8List frame,
    bool Function(List<int> reply) accept,
  ) async {
    final left = await _link.exchange(GlassSide.left, frame,
        accept: accept, timeout: _leftTimeout);
    if (left == null) return false;
    final right = await _link.exchange(GlassSide.right, frame,
        accept: accept, timeout: _rightTimeout);
    return right != null;
  }

  /// `25` keeps the glasses' own stop counter from running out; it proves
  /// nothing else. Analysed in the firmware 1.6.6, both temples answer it
  /// whatever the lens shows, teleprompter or not. Whether the teleprompter
  /// is still up is asked of the right temple (`39`) right after.
  Future<void> _beat() async {
    if (!_running || _heartbeatInFlight) return;
    _heartbeatInFlight = true;
    try {
      await _link.exchange(
        GlassSide.right,
        TeleprompterProtocol.heartbeat(_seq++),
        accept: TeleprompterProtocol.answersHeartbeat,
        timeout: _heartbeatTimeout,
      );
      await _checkAlive();
    } finally {
      _heartbeatInFlight = false;
    }
  }

  bool _checking = false;

  /// Ends the session when the lens no longer shows the teleprompter.
  ///
  /// Analysed in the firmware 1.6.6, the glasses close or cover it without
  /// a word to the phone: their stop counter (about 20 s without `25` or a
  /// screen), a notification, a text (`4E`), Even AI. Only two things show
  /// it is still there: the right temple answering a screen (it answers
  /// only while the teleprompter runs), and `39`.
  Future<void> _checkAlive() async {
    if (!_running || _checking) return;
    _checking = true;
    try {
      final screen = await readLensScreen(_link);
      if (!_running) return;
      if (screen == LensScreen.teleprompter) {
        _heartbeatsLost = 0;
        return;
      }
      if (screen == null) {
        if (++_heartbeatsLost >= heartbeatsLostBeforeGivingUp) {
          _end();
          onEnded?.call('The glasses stopped answering');
        }
        return;
      }
      _end();
      onEnded?.call(LensScreen.isFree(screen)
          ? 'The glasses closed their teleprompter'
          : '${_capitalised(LensScreen.describe(screen))} took the lens. '
              'Double-tap the temple to clear it.');
    } finally {
      _checking = false;
    }
  }

  static String _capitalised(String text) =>
      text.isEmpty ? text : text[0].toUpperCase() + text.substring(1);

  void _onTap(GlassesEvent event) {
    if (!_running) return;
    switch (event.subcommand) {
      case 0x00:
        // A double tap leaves the teleprompter on the glasses themselves.
        _end();
        onEnded?.call('Closed on the glasses');
      case 0x01:
        if (event.side == GlassSide.left.name) {
          previousPage();
        } else {
          nextPage();
        }
    }
  }
}
