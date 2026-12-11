import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/lens_screen.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/glasses_teleprompter.dart';
import 'package:g1_extended/services/lens_screen_reader.dart';

/// What closing captions left behind takes on the glasses.
abstract class CaptionsCleanup {
  /// The id of the screen on the right temple, or null if it did not say.
  Future<int?> screen();

  /// `18` to the left temple, then the right. True when both were written.
  Future<bool> clearScreen();

  /// Closes the microphone, unless something running now holds it.
  Future<void> closeMicrophone();
}

class _GlassesCaptionsCleanup implements CaptionsCleanup {
  _GlassesCaptionsCleanup() : _link = BluetoothTeleprompterLink();

  final TeleprompterLink _link;
  BluetoothManager get _bluetooth => BluetoothManager.singleton;

  @override
  Future<int?> screen() => readLensScreen(_link);

  @override
  Future<bool> clearScreen() async {
    final left = await _bluetooth.leftGlass
            ?.sendData(ClearScreen.buildCommand()) ??
        false;
    final right = await _bluetooth.rightGlass
            ?.sendData(ClearScreen.buildCommand()) ??
        false;
    return left && right;
  }

  @override
  Future<void> closeMicrophone() async {
    final microphone = _bluetooth.microphone;
    if (!microphone.wanted) await microphone.close();
  }
}

/// Live captions keep the glasses' translation screen and their microphone
/// open, and the glasses do not close either by themselves.
///
/// Analysed in the firmware 1.6.6: the translation screen has no timer and
/// does not watch the link; it stays as long as one of its texts is not
/// empty. Only `18`, a double tap, silent mode, taking the glasses off for
/// 60 s, or ten failed microphone sends end it. If the app dies, or the
/// link drops and the captions screen is gone by the time it is back, the
/// close it owed never goes out.
///
/// So the session is noted on disk before the glasses are touched and
/// struck off once its close was written; [recover], run on every
/// connection, closes what a session that is no longer running left open.
///
/// The app runs two isolates that each hold a link to the glasses: the
/// interface and the background service. Each one recovers on its own
/// connections, and only the interface knows a session is running; so the
/// session also notes, every few seconds, that it is alive, and a note
/// younger than [aliveWindow] is left alone. Without it, the background
/// service reconnecting in the middle of captions closed their microphone
/// and their screen.
abstract final class CaptionsLease {
  static const String pendingKey = 'live_captions_open';
  static const String aliveKey = 'live_captions_alive_at';

  /// How long after its last [touch] a session counts as running.
  static const Duration aliveWindow = Duration(seconds: 20);

  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

  /// A captions session of this run is still open: what it opened is its
  /// own, and nothing is closed behind its back.
  static bool _held = false;

  static Future<void> take() async {
    _held = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(pendingKey, true);
      await prefs.setInt(aliveKey, clock().millisecondsSinceEpoch);
    } catch (e) {
      debugPrint('CaptionsLease: could not note the session: $e');
    }
  }

  /// The session is still running: called every few seconds while it is.
  static Future<void> touch() async {
    if (!_held) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(aliveKey, clock().millisecondsSinceEpoch);
    } catch (e) {
      debugPrint('CaptionsLease: could not note the session alive: $e');
    }
  }

  /// The session ended. [closed]: its close reached the glasses.
  static Future<void> release({required bool closed}) async {
    _held = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(aliveKey);
      if (!closed) return;
      await prefs.remove(pendingKey);
    } catch (e) {
      debugPrint('CaptionsLease: could not strike the session off: $e');
    }
  }

  /// Closes what captions left open, if a session was cut short. Run on
  /// connection.
  static Future<void> recover({CaptionsCleanup? cleanup}) async {
    if (_held) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      try {
        // Written by the other isolate: this one's copy may be stale.
        await prefs.reload();
      } catch (_) {}
      if (prefs.getBool(pendingKey) != true) return;
      final alive = prefs.getInt(aliveKey);
      if (alive != null &&
          clock().difference(DateTime.fromMillisecondsSinceEpoch(alive)) <
              aliveWindow) {
        debugPrint('CaptionsLease: a session is running, left alone');
        return;
      }

      final glasses = cleanup ?? _GlassesCaptionsCleanup();
      debugPrint('CaptionsLease: closing what a cut-short session left');
      await glasses.closeMicrophone();

      // Only the translation screen is the captions' own: anything else
      // the lens shows now was opened since, and is left alone.
      final screen = await glasses.screen();
      var done = screen != null && screen != LensScreen.translation;
      if (!done) done = await glasses.clearScreen();
      if (done && !_held) await prefs.remove(pendingKey);
    } catch (e) {
      debugPrint('CaptionsLease: could not close what was left: $e');
    }
  }
}

