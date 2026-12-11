import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/glasses_state.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/bluetooth_reciever.dart';
import 'package:g1_extended/services/captions_lease.dart';
import 'package:g1_extended/services/wake_word_microphone.dart';
import 'package:g1_extended/services/wake_word_service.dart';

/// Why the wake word is not listening right now; null when it is.
enum WakeWordPause {
  off('Off'),
  noMicrophoneService('Waiting for the app to be opened'),
  noPermission('Microphone permission not granted'),
  glassesDisconnected('Paused: glasses not connected'),
  notWorn('Paused: glasses not worn'),
  captions('Paused during live captions'),
  noModel('Paused: offline speech model unavailable');

  const WakeWordPause(this.label);

  /// For the notification and the Voice screen, in the app's language.
  final String label;
}

/// Whether the wake word should listen, from what is known right now.
///
/// Pure, so the rules can be read in one place and tested: off when
/// chosen off; not without the microphone service Android requires to
/// record from the background; never with the glasses away, since the
/// question goes through their microphone; and in [WakeWordMode.worn],
/// not while the glasses say they are off the head. A wear state not
/// reported yet (just after a connection) does not count as off the head.
@visibleForTesting
WakeWordPause? wakeWordPause({
  required WakeWordMode mode,
  required bool microphoneService,
  required bool permission,
  required bool connected,
  required WearState? wear,
  bool captions = false,
}) {
  if (mode == WakeWordMode.off) return WakeWordPause.off;
  if (!permission) return WakeWordPause.noPermission;
  if (!microphoneService) return WakeWordPause.noMicrophoneService;
  if (!connected) return WakeWordPause.glassesDisconnected;
  if (mode == WakeWordMode.worn && wear != null && wear != WearState.worn) {
    return WakeWordPause.notWorn;
  }
  // Captions hold the glasses microphone, and someone talking for minutes
  // is no time to listen for a word.
  if (captions) return WakeWordPause.captions;
  return null;
}

/// Runs the wake word in the background service's isolate, the one holding
/// the glasses, so that it works with the app closed.
///
/// Every few seconds, and when the microphone service ends, it decides
/// from [wakeWordPause] whether the phone microphone should be open, opens
/// or releases it, and says so in the notification and in the preferences
/// (for the Voice screen). On the wake word it pauses itself, hands over to
/// the left hold's question ([BluetoothReciever.askAfterWakeWord]) and
/// listens again once the answer is handled.
///
/// Costs, measured or estimated: Vosk with a one-word grammar used about
/// 2 % of one desktop core (real-time factor 0.019, vosk-model-small-fr,
/// measured on asus); on a phone core, several times that. The open
/// microphone keeps the phone from deep sleep, which costs more than the
/// recognition: about 1 to 2 % of battery an hour on a recent phone, an
/// estimate, not a measurement on the S25. Hence the worn mode, and the
/// stop when the glasses go.
class WakeWordKeeper {
  WakeWordKeeper._();
  static final WakeWordKeeper singleton = WakeWordKeeper._();

  /// Where the current state is written for the Voice screen.
  static const String statusKey = 'wake_word_status';

  static const Duration _tick = Duration(seconds: 3);

  final WakeWordService _wake = WakeWordService.singleton;
  final WakeWordMicrophone _microphone = WakeWordMicrophone.singleton;

  Timer? _timer;
  StreamSubscription<String>? _stops;
  Future<void> _evaluating = Future.value();
  bool _asking = false;
  bool _started = false;
  String? _lastStatus;

  Future<void> start() async {
    if (_started) return;
    _started = true;
    try {
      await _wake.initialize();
    } catch (e) {
      debugPrint('WakeWordKeeper: wake word unavailable: $e');
      return;
    }
    _wake.setOnWakeWordDetected((confidence, source) {
      unawaited(_onWakeWord(confidence));
    });
    _stops = _microphone.stopped.listen((reason) async {
      debugPrint('WakeWordKeeper: microphone service ended ($reason)');
      // Stop in the notification turns the wake word off, not merely until
      // the app is next opened: it stays off until switched on again.
      if (reason == 'user') await _wake.setMode(WakeWordMode.off);
      evaluate();
    });
    _timer = Timer.periodic(_tick, (_) => evaluate());
    evaluate();
  }

  Future<void> stop() async {
    _started = false;
    _timer?.cancel();
    _timer = null;
    await _stops?.cancel();
    _stops = null;
    await _wake.stopListening();
  }

  /// Decides again, one decision at a time.
  void evaluate() {
    _evaluating = _evaluating.then((_) => _evaluate()).catchError((Object e) {
      debugPrint('WakeWordKeeper: $e');
    });
  }

  Future<void> _evaluate() async {
    if (!_started || _asking) return;
    final mode = await _wake.refreshSettings();
    final bt = BluetoothManager.singleton;
    var pause = wakeWordPause(
      mode: mode,
      microphoneService: mode != WakeWordMode.off &&
          await _microphone.isRunning(),
      permission: mode == WakeWordMode.off ||
          await Permission.microphone.isGranted,
      connected: bt.isConnected,
      wear: GlassesState.instance.wear,
      captions: await _captionsRunning(),
    );

    if (pause == null && !_wake.isArmed) {
      if (await _wake.prepare()) {
        if (!await _wake.startListening()) pause = WakeWordPause.noModel;
      } else {
        pause = WakeWordPause.noModel;
      }
    } else if (pause != null && _wake.isArmed) {
      await _wake.stopListening();
      debugPrint('WakeWordKeeper: stopped listening (${pause.name})');
    }

    await _report(pause, mode);
  }

  /// Whether the interface runs live captions: it notes it is alive every
  /// few seconds (see [CaptionsLease]).
  Future<bool> _captionsRunning() async {
    final prefs = await SharedPreferences.getInstance();
    final alive = prefs.getInt(CaptionsLease.aliveKey);
    if (alive == null) return false;
    return DateTime.now()
            .difference(DateTime.fromMillisecondsSinceEpoch(alive)) <
        CaptionsLease.aliveWindow;
  }

  Future<void> _report(WakeWordPause? pause, WakeWordMode mode) async {
    final status = pause?.label ?? 'Listening for "${_wake.wakeWord}"';
    if (status == _lastStatus) return;
    _lastStatus = status;
    debugPrint('WakeWordKeeper: $status');
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(statusKey, status);
    } catch (_) {}
    if (mode != WakeWordMode.off) {
      await _microphone.update(
        title: 'Wake word',
        text: pause == null
            ? '$status, for a question through the glasses'
            : status,
      );
    }
  }

  Future<void> _onWakeWord(double confidence) async {
    if (_asking) return;
    _asking = true;
    debugPrint('WakeWordKeeper: wake word heard ($confidence)');
    try {
      // The phone microphone is not needed for the question, which the
      // glasses hear: paused, and the question taken as a left hold.
      await _wake.pause();
      await _microphone.update(text: 'Taking your question');
      _lastStatus = null;
      await BluetoothReciever.singleton.askAfterWakeWord();
    } catch (e) {
      debugPrint('WakeWordKeeper: question failed: $e');
    } finally {
      _asking = false;
      await _wake.resume();
      evaluate();
    }
  }
}
