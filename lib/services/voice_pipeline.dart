import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/services/voice_input_service.dart';
import 'package:g1_extended/services/wake_word_microphone.dart';
import 'package:g1_extended/services/wake_word_service.dart';

/// The interface isolate's share of the hands-free path.
///
/// The wake word itself listens in the background service's isolate
/// ([WakeWordKeeper]), which holds the glasses and outlives the app's
/// screens. What only this isolate can do is start the microphone
/// foreground service that listening needs: Android 14 allows it only
/// while the app is on screen. So it is started here at launch and at
/// every return to the foreground, and then kept, when the wake word is on.
class VoicePipeline with WidgetsBindingObserver {
  VoicePipeline._internal();
  static final VoicePipeline singleton = VoicePipeline._internal();
  factory VoicePipeline() => singleton;

  final WakeWordService _wakeWord = WakeWordService.singleton;
  final VoiceInputService _input = VoiceInputService.singleton;

  bool _started = false;

  Future<void> start() async {
    if (_started) return;
    _started = true;

    await _input.initialize();

    // initialize() does not touch the model, so this is cheap and cannot
    // take the app down with it. Nothing listens in this isolate.
    await _wakeWord.initialize();

    WidgetsBinding.instance.addObserver(this);

    // Stop in the notification turns the wake word off; the background
    // service does the same, this covers the moments it is not running.
    WakeWordMicrophone.singleton.stopped.listen((reason) {
      if (reason == 'user') unawaited(_wakeWord.setMode(WakeWordMode.off));
    });

    // After the first frames: the start is refused until the activity is
    // on screen.
    unawaited(Future.delayed(
      const Duration(seconds: 3),
      ensureMicrophoneService,
    ));
  }

  Future<void> stop() async {
    _started = false;
    WidgetsBinding.instance.removeObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(ensureMicrophoneService());
    }
  }

  /// Starts the microphone service when the wake word is on, stops it when
  /// it is off. Null when off; otherwise what Android answered.
  static Future<MicrophoneStart?> ensureMicrophoneService() async {
    final microphone = WakeWordMicrophone.singleton;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (WakeWordMode.from(prefs) == WakeWordMode.off) {
        if (await microphone.isRunning()) await microphone.stop();
        return null;
      }
      if (!await Permission.microphone.isGranted) {
        return MicrophoneStart.noPermission;
      }
      final result = await microphone.start(
        title: 'Wake word',
        text: 'Starting',
        stopLabel: 'Stop',
      );
      debugPrint('VoicePipeline: microphone service ${result.name}');
      return result;
    } catch (e) {
      debugPrint('VoicePipeline: microphone service unavailable: $e');
      return MicrophoneStart.refused;
    }
  }
}
