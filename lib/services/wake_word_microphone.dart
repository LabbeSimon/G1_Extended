import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// What [WakeWordMicrophone.start] got from Android.
enum MicrophoneStart {
  started,

  /// The app was not on screen. Android 14 allows a microphone foreground
  /// service to start only from a visible app (or a few system cases the
  /// app does not have): it starts the next time the app is opened.
  notVisible,

  /// RECORD_AUDIO is not granted.
  noPermission,

  /// Android refused anyway, or the platform has no such service.
  refused,
}

/// The microphone foreground service that lets the wake word listen with
/// the app closed (packages/wake_word_microphone).
///
/// It records nothing; it gives the process the right to. Started from the
/// interface while the app is on screen, read and stopped from any isolate.
class WakeWordMicrophone {
  WakeWordMicrophone._() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'stopped') {
        _stopped.add('${call.arguments}');
      }
    });
  }

  static final WakeWordMicrophone singleton = WakeWordMicrophone._();

  static const MethodChannel _channel =
      MethodChannel('fr.simonlabbe.g1extended/wake_word_microphone');

  final StreamController<String> _stopped = StreamController.broadcast();

  /// The service ended: "user" from the notification's Stop, "refused",
  /// "ended" otherwise.
  Stream<String> get stopped => _stopped.stream;

  Future<MicrophoneStart> start({
    required String title,
    required String text,
    required String stopLabel,
  }) async {
    try {
      final answer = await _channel.invokeMethod<String>('start', {
        'title': title,
        'text': text,
        'stop': stopLabel,
      });
      return MicrophoneStart.values.firstWhere(
        (v) => v.name == answer,
        orElse: () => MicrophoneStart.refused,
      );
    } catch (e) {
      debugPrint('WakeWordMicrophone: start failed: $e');
      return MicrophoneStart.refused;
    }
  }

  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (e) {
      debugPrint('WakeWordMicrophone: stop failed: $e');
    }
  }

  /// Changes what the notification says; nothing when it is not shown.
  Future<void> update({String? title, String? text}) async {
    try {
      await _channel.invokeMethod<void>('update', {
        'title': title,
        'text': text,
      });
    } catch (e) {
      debugPrint('WakeWordMicrophone: update failed: $e');
    }
  }

  Future<bool> isRunning() async {
    try {
      return await _channel.invokeMethod<bool>('isRunning') ?? false;
    } catch (_) {
      return false;
    }
  }
}
