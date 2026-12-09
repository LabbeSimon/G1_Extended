import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:g1_extended/models/g1/command_routing.dart';
import 'package:g1_extended/models/g1/glass.dart';

/// Writes one frame to one temple; true when it went out.
typedef TempleWrite = Future<bool> Function(GlassSide side, List<int> frame);

/// Starts waiting for the right temple's answer to [frame]. Called before
/// the write, so a quick answer is not missed. Null when none came in time.
typedef RightReplyWait = Future<List<int>?> Function(
  List<int> frame,
  Duration timeout,
);

/// What became of one routed frame.
class TempleSendResult {
  const TempleSendResult({
    required this.route,
    required this.left,
    required this.right,
  });

  final TempleRoute route;

  /// Whether each write went out. A temple the route leaves alone is false.
  final bool left;
  final bool right;

  bool sentTo(GlassSide side) => side == GlassSide.left ? left : right;

  /// Every temple the route requires took the frame.
  bool get ok => route.required.every(sentTo);

  /// Content that reached one temple and not the other: the lenses now
  /// disagree, and nothing rewrites a display that looks right from here.
  bool get outOfStep => route == TempleRoute.display && left != right;
}

/// Sends frames where [CommandRouting] says they go.
///
/// Content goes to the left temple, then to the right one, and the right
/// one's answer is waited for before returning: the right temple is the
/// master, it tells the left which packet to show, and the left only
/// obeys for a packet it already holds. Sending the next packet before
/// the right has dealt with this one is how the two eyes drift apart.
///
/// A right temple that never answers some command does not slow every
/// frame down: after [silencesBeforeNotWaiting] unanswered frames of one
/// command its answer is still listened for, but no longer waited on,
/// until it answers again.
class TempleRouter {
  TempleRouter({
    required TempleWrite write,
    required RightReplyWait awaitRightReply,
    this.replyTimeout = defaultReplyTimeout,
  })  : _write = write,
        _awaitRightReply = awaitRightReply;

  final TempleWrite _write;
  final RightReplyWait _awaitRightReply;
  final Duration replyTimeout;

  /// The master may hold its answer until the left temple has acknowledged
  /// its sync, which it waits half a second for.
  static const Duration defaultReplyTimeout = Duration(seconds: 1);

  static const int silencesBeforeNotWaiting = 2;

  final Map<int, int> _rightSilences = {};

  /// Whether the right temple's answers to [command] are still waited for.
  bool waitsFor(int command) =>
      (_rightSilences[command] ?? 0) < silencesBeforeNotWaiting;

  Future<TempleSendResult> send(List<int> frame) async {
    final route = CommandRouting.routeFor(frame);
    var left = false;
    var right = false;
    for (final side in route.sides) {
      if (side == GlassSide.left) {
        left = await _write(side, frame);
        continue;
      }
      if (!route.waitsForRightReply) {
        right = await _write(side, frame);
        continue;
      }
      final command = frame[0];
      final reply = _awaitRightReply(frame, replyTimeout);
      right = await _write(side, frame);
      if (!right) {
        unawaited(reply);
        continue;
      }
      if (waitsFor(command)) {
        _heard(command, await reply);
      } else {
        unawaited(reply.then((answer) => _heard(command, answer)));
      }
    }
    return TempleSendResult(route: route, left: left, right: right);
  }

  void _heard(int command, List<int>? reply) {
    if (reply != null) {
      _rightSilences.remove(command);
      return;
    }
    final silences = (_rightSilences[command] ?? 0) + 1;
    _rightSilences[command] = silences;
    if (silences == silencesBeforeNotWaiting) {
      debugPrint('TempleRouter: the right temple does not answer '
          '0x${command.toRadixString(16)}, no longer waiting for it');
    }
  }
}
