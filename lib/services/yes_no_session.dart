import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:g1_extended/models/yes_no.dart';
import 'package:g1_extended/services/head_gestures.dart';

/// Where a channel hands its answer.
abstract class YesNoSink {
  void answer(YesNoAnswer answer, YesNoSource source);

  /// The glasses closed the question (F5 00) before it was answered — the
  /// wearer's double tap or one of the firmware's own reasons.
  void closed();
}

/// One way of answering: the voice, the head, the temples.
abstract class YesNoChannel {
  YesNoSource get source;

  /// Starts listening. False when this channel cannot work right now; the
  /// question carries on with the others.
  Future<bool> start(YesNoSink sink);

  /// Stops listening and lets go of whatever [start] took — microphone,
  /// recogniser, subscriptions. Safe to call more than once, and while
  /// [start] is still running.
  Future<void> stop();
}

/// The glasses, as far as a question needs them.
abstract class YesNoLens {
  /// Both temples connected.
  bool get isConnected;

  /// At least one temple still connected: the question may still be on it.
  bool get anyTempleConnected;

  /// False when the glasses drop.
  Stream<bool> get connection;

  /// [text] holds its own line breaks and fits one screen.
  Future<void> show(String text);

  /// Takes the question off the lens, on every temple still connected.
  Future<void> clear();
}

/// One question, from the moment it is shown to the moment the lens is
/// clean again.
///
/// Knows nothing about Bluetooth or microphones: the channels and the lens
/// are handed in, which is what lets the timing — timeout, priority, the
/// hold on a head answer — be tested without glasses.
class YesNoSession implements YesNoSink {
  YesNoSession({
    required this.lens,
    required this.channels,
    required this.prompt,
    required this.timeout,
    YesNoArbiter? arbiter,
    Stream<Object?>? redraw,
    DateTime Function()? now,
  })  : arbiter = arbiter ?? YesNoArbiter(),
        _redraw = redraw,
        _now = now ?? DateTime.now;

  final YesNoLens lens;
  final List<YesNoChannel> channels;
  final String prompt;
  final Duration timeout;
  final YesNoArbiter arbiter;
  final Stream<Object?>? _redraw;
  final DateTime Function() _now;

  /// Redraws closer together than this are one redraw.
  static const Duration redrawSpacing = Duration(seconds: 1);

  final Completer<YesNoResult?> _done = Completer<YesNoResult?>();
  bool _finishing = false;
  Timer? _timeout;
  Timer? _hold;
  StreamSubscription<bool>? _connection;
  StreamSubscription<Object?>? _redrawSubscription;
  DateTime? _lastRedraw;

  /// The channels' starts, each ending with the channel stopped again if
  /// the question finished while it ran.
  final List<Future<void>> _starts = [];

  bool get isFinished => _finishing;

  /// Completes once the question is over and everything is let go.
  Future<void> get finished => _done.future;

  Future<YesNoResult?> run() async {
    // Cancelled before it ran — a newer question came while this one was
    // still being set up. Showing it now would put it over the newer one,
    // and completing again would throw.
    if (_finishing) return _done.future;
    if (!lens.isConnected) {
      _finishing = true;
      _done.complete(null);
      return null;
    }

    _timeout = Timer(timeout, () => _finish(null));
    _connection = lens.connection.listen((connected) {
      if (!connected) _finish(null);
    });

    try {
      await lens.show(prompt);
    } catch (e) {
      debugPrint('YesNoSession: could not show the question: $e');
      unawaited(_finish(null));
      return _done.future;
    }
    if (_finishing) return _done.future;

    // The glasses may draw their dashboard over the question while the head
    // is up — including during a nod. Putting the page back when the head
    // comes down is what the official app's "head-down direct push" does.
    _redrawSubscription = _redraw?.listen((_) => _redrawPrompt());

    // Started after the question is up: an answer to a question not yet on
    // the lens is an answer to something else.
    for (final channel in channels) {
      _starts.add(_start(channel));
    }
    return _done.future;
  }

  /// Ends the question with no answer.
  void cancel() => unawaited(_finish(null));

  @override
  void answer(YesNoAnswer answer, YesNoSource source) {
    if (_finishing) return;
    final decided = arbiter.offer(YesNoResult(answer, source), _now());
    if (decided != null) {
      unawaited(_finish(decided));
      return;
    }
    final deadline = arbiter.deadline;
    if (deadline == null) return;
    _hold?.cancel();
    _hold = Timer(deadline.difference(_now()), () {
      final settled = arbiter.poll(_now());
      if (settled != null) unawaited(_finish(settled));
    });
  }

  @override
  void closed() {
    debugPrint('YesNoSession: the glasses closed the question (F5 00)');
    unawaited(_finish(null));
  }

  Future<void> _start(YesNoChannel channel) async {
    bool started;
    try {
      started = await channel.start(this);
    } catch (e) {
      debugPrint('YesNoSession: ${channel.source.name} failed to start: $e');
      started = false;
    }
    if (!started) {
      debugPrint('YesNoSession: ${channel.source.name} unavailable');
    }
    // Finished while this channel was still starting: _finish has already
    // stopped it once, but the start that was in flight may have opened
    // something after that.
    if (_finishing) await _stopQuietly(channel);
  }

  Future<void> _redrawPrompt() async {
    if (_finishing) return;
    final now = _now();
    final last = _lastRedraw;
    if (last != null && now.difference(last) < redrawSpacing) return;
    _lastRedraw = now;
    final redraw = lens.show(prompt).catchError((Object e) {
      debugPrint('YesNoSession: could not redraw the question: $e');
    });
    _redrawing = redraw;
    await redraw;
    if (identical(_redrawing, redraw)) _redrawing = null;
  }

  /// A redraw still being sent. Its packets go out over half a second or
  /// more; clearing the lens in the middle let the last one put the
  /// question back after it was gone.
  Future<void>? _redrawing;

  Future<void> _finish(YesNoResult? result) async {
    if (_finishing) return;
    _finishing = true;

    _timeout?.cancel();
    _hold?.cancel();
    // Not awaited: neither has cleanup to wait for, and a broadcast
    // subscription's cancel hands back a future of the root zone.
    unawaited(_connection?.cancel());
    unawaited(_redrawSubscription?.cancel());

    // Microphone and subscriptions first, then the lens: the answer is only
    // handed back once nothing is left listening, so whatever the caller
    // shows next does not land on a question still being cleared.
    await Future.wait(channels.map(_stopQuietly));
    // A start still running — a model loading, the microphone opening —
    // carries on after that stop, opens what it opens, and is only then
    // stopped by [_start]. Handing the answer back before that let the
    // next question begin under it: its late stop then closed the new
    // question's microphone and emptied its audio.
    await Future.wait(_starts);

    // One temple dropping ends the question, but the other may still show
    // it: it is cleared wherever it can be.
    await _redrawing;
    if (lens.anyTempleConnected) {
      try {
        await lens.clear();
      } catch (e) {
        debugPrint('YesNoSession: could not clear the lens: $e');
      }
    }

    debugPrint('YesNoSession: ${result ?? 'no answer'}');
    _done.complete(result);
  }

  static Future<void> _stopQuietly(YesNoChannel channel) async {
    try {
      await channel.stop();
    } catch (e) {
      debugPrint('YesNoSession: ${channel.source.name} failed to stop: $e');
    }
  }
}

/// The temples, during a question.
///
/// Lives as long as the service rather than the question because of one
/// detail: a hold swallowed during the question may be released after it
/// has ended, and that release must be swallowed too — reaching the
/// receiver alone, a left release reads as a tap and may recall a
/// notification nobody asked for.
class YesNoTempleRouter {
  YesNoTempleRouter({DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DateTime Function() _now;

  YesNoSink? _sink;

  /// The temples whose hold began during a question, and when; true is the
  /// right one.
  ///
  /// Forgotten when that temple starts a new hold outside a question, and
  /// after [holdLimit]: a release can be lost — the question cleared during
  /// the hold, and off the Even AI screen the firmware sends no F5 18 —
  /// and kept forever, it swallowed the release of the next dictation,
  /// which then ran until its own watchdog.
  final Map<bool, DateTime> _swallowedHolds = {};

  /// Analysed in the firmware 1.6.6, a hold reports its release after 32 s
  /// at the latest.
  static const Duration holdLimit = Duration(seconds: 35);

  bool _swallowed(bool right) {
    final since = _swallowedHolds.remove(right);
    return since != null && _now().difference(since) <= holdLimit;
  }

  bool get isListening => _sink != null;

  /// Told when a hold swallowed during a question is released while the
  /// question is still up.
  ///
  /// Kept for a hold that does reach the phone, but analysed in the
  /// firmware 1.6.6 none should while the question is on the lens: it is a
  /// text page, and there the firmware refuses the hold that sends F5 17.
  /// The voice channel listens without it. Were a hold to arrive anyway,
  /// starting a dictation — what a hold means the rest of the time — would
  /// send the spoken "oui" to the assistant as a new question while the old
  /// one waited. So the hold is kept from the receiver, the voice channel
  /// keeps listening, and the release is its cue that the utterance is
  /// complete.
  void Function()? onHoldReleased;

  /// Whether the event was taken. Called by the receiver for every touchpad
  /// event, before it acts on any of them.
  bool handle({required bool right, required int subcommand}) {
    if (subcommand == YesNoTemple.holdEnd && _swallowed(right)) {
      if (_sink != null) onHoldReleased?.call();
      return true;
    }

    final sink = _sink;
    if (sink == null) {
      // A new hold, with no question up: whatever release was owed from an
      // earlier one is not coming.
      if (subcommand == YesNoTemple.holdStart) _swallowedHolds.remove(right);
      return false;
    }

    switch (YesNoTemple.interpret(right: right, subcommand: subcommand)) {
      case TempleOutcome.yes:
        sink.answer(YesNoAnswer.yes, YesNoSource.temple);
        return true;
      case TempleOutcome.no:
        sink.answer(YesNoAnswer.no, YesNoSource.temple);
        return true;
      case TempleOutcome.closed:
        sink.closed();
        return true;
      case TempleOutcome.swallow:
        if (subcommand == YesNoTemple.holdStart) {
          _swallowedHolds[right] = _now();
          return true;
        }
        // The release of a hold that began before the question: the
        // dictation it started is the receiver's to finish.
        return false;
      case TempleOutcome.pass:
        return false;
    }
  }
}

class TempleChannel implements YesNoChannel {
  TempleChannel(this.router);

  final YesNoTempleRouter router;

  @override
  YesNoSource get source => YesNoSource.temple;

  YesNoSink? _mine;

  @override
  Future<bool> start(YesNoSink sink) async {
    _mine = sink;
    router._sink = sink;
    return true;
  }

  /// Only its own: a newer question may already have taken the temples.
  @override
  Future<void> stop() async {
    if (identical(router._sink, _mine)) router._sink = null;
    _mine = null;
  }
}

/// Every registered [HeadGestureSource] at once: a nod is a yes, a shake a
/// no.
class HeadChannel implements YesNoChannel {
  HeadChannel(this.sources);

  final List<HeadGestureSource> sources;
  final List<StreamSubscription<HeadGesture>> _subscriptions = [];

  @override
  YesNoSource get source => YesNoSource.head;

  @override
  Future<bool> start(YesNoSink sink) async {
    for (final head in sources) {
      _subscriptions.add(head.watch().listen(
        (gesture) => sink.answer(
          gesture == HeadGesture.nod ? YesNoAnswer.yes : YesNoAnswer.no,
          YesNoSource.head,
        ),
        onError: (Object e) =>
            debugPrint('HeadChannel: ${head.name} failed: $e'),
      ));
    }
    return sources.isNotEmpty;
  }

  @override
  Future<void> stop() async {
    final subscriptions = List.of(_subscriptions);
    _subscriptions.clear();
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
  }
}
