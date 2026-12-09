import 'dart:async';

import 'package:flutter/foundation.dart';

/// The glasses microphone, opened and closed on the right temple only.
///
/// Analysed in firmware 1.6.6:
///  * `0E 01` opens the microphone, `0E 00` closes it. The right temple
///    carries it; the left accepts an open but has no way to close it, so a
///    `0E 01` sent there would start a capture nothing could stop. Nothing
///    here ever addresses the left temple.
///  * The reply is 20 bytes, `0E st value 00…`: st is C9 (accepted) or CA
///    (refused), value is the byte that was asked for.
///  * A refusal depends on what the glasses are showing, not on chance:
///    asked again straight away, they refuse again. Answering every CA with
///    a new `0E 01`, as the receiver used to, turned one refusal into a
///    stream of requests on the link. A refused open is tried once more,
///    after [retryDelay], and then left alone.
///  * The capture only ends up to about 100 ms after a `0E 00`. A `0E 01`
///    arriving before that is answered C9 and does nothing: the microphone
///    stays closed. An open is therefore held back until [reopenGap] has
///    passed since the last close was written.
class GlassesMicrophone {
  GlassesMicrophone({
    required Future<bool> Function(List<int> command) sendToRight,
    this.retryDelay = const Duration(seconds: 1),
    this.reopenGap = const Duration(milliseconds: 150),
    DateTime Function()? now,
  })  : _send = sendToRight,
        _now = now ?? DateTime.now;

  final Future<bool> Function(List<int> command) _send;
  final DateTime Function() _now;

  /// How long a refused open waits before its single second try.
  final Duration retryDelay;

  /// The least time between a `0E 00` and the next `0E 01`. The firmware
  /// needs about 100 ms; the margin covers the write's own latency.
  final Duration reopenGap;

  /// When the last `0E 00` was written.
  DateTime? _closedAt;

  static const int command = 0x0E;
  static const int accepted = 0xC9;
  static const int refused = 0xCA;
  static const List<int> openCommand = [command, 0x01];
  static const List<int> closeCommand = [command, 0x00];

  /// Whether the last request was an open.
  bool _wanted = false;

  /// Whether the current open has had its second try.
  bool _retried = false;
  Timer? _retry;

  /// Writes go out one after the other, in the order they were asked for.
  Future<void> _queue = Future.value();

  /// True between an [open] and the next [close].
  bool get wanted => _wanted;

  /// Asks the right temple to open the microphone.
  Future<void> open() {
    _wanted = true;
    _retried = false;
    _cancelRetry();
    return _enqueue(_writeOpen);
  }

  /// Asks the right temple to close the microphone. Never throws.
  Future<void> close() {
    _wanted = false;
    _cancelRetry();
    return _enqueue(_writeClose);
  }

  Future<void> _writeOpen() async {
    final closedAt = _closedAt;
    if (closedAt != null) {
      final wait = reopenGap - _now().difference(closedAt);
      if (wait > Duration.zero) await Future<void>.delayed(wait);
    }
    // Closed again while waiting: the open would only be undone.
    if (!_wanted) return;
    await _write(openCommand);
  }

  Future<void> _writeClose() async {
    _closeOwed = !await _write(closeCommand);
    _closedAt = _now();
  }

  /// A close that could not be written. The microphone stays open on the
  /// glasses indefinitely, analysed in firmware 1.6.6: neither a dropped
  /// link nor failed writes end a capture opened by a bare `0E 01`, only a
  /// `0E 00` on the right temple. So it is written when the link is back.
  bool _closeOwed = false;

  /// The link to the glasses dropped: a second try would go nowhere.
  void connectionLost() => _cancelRetry();

  /// The link is back. Whoever still holds the microphone gets it opened
  /// again; otherwise a close that could not be written goes out now.
  Future<void> connectionRestored() {
    if (_wanted) {
      _retried = false;
      return _enqueue(_writeOpen);
    }
    if (_closeOwed) return _enqueue(_writeClose);
    return Future.value();
  }

  /// A `0E` reply from the right temple.
  void handleReply(List<int> reply) {
    if (reply.length < 3) return;
    final status = reply[1];
    final value = reply[2];

    if (value != 0x01) {
      // A close is always answered C9, whether it closed anything or not.
      debugPrint('Microphone: close answered 0x${status.toRadixString(16)}');
      return;
    }
    if (status == accepted) {
      debugPrint('Microphone: open accepted (C9)');
      return;
    }
    if (status != refused) return;

    if (!_wanted) {
      debugPrint('Microphone: open refused, no longer wanted');
      return;
    }
    if (_retried) {
      debugPrint('Microphone: open refused again, giving up');
      return;
    }
    _retried = true;
    debugPrint('Microphone: open refused (CA), one more try in '
        '${retryDelay.inMilliseconds} ms');
    _retry = Timer(retryDelay, () {
      _retry = null;
      if (_wanted) unawaited(_enqueue(_writeOpen));
    });
  }

  void _cancelRetry() {
    _retry?.cancel();
    _retry = null;
  }

  Future<void> _enqueue(Future<void> Function() step) {
    final next = _queue.then((_) => step());
    _queue = next;
    return next;
  }

  Future<bool> _write(List<int> frame) async {
    try {
      final sent = await _send(frame);
      if (!sent) debugPrint('Microphone: right temple not reachable');
      return sent;
    } catch (e) {
      debugPrint('Microphone: could not write to the right temple: $e');
      return false;
    }
  }
}
