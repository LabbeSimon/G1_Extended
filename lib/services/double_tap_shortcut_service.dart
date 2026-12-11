import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/double_tap_shortcut.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/services/glasses_teleprompter.dart';

/// Lets the double tap on the idle lens reach the phone, for the music
/// gestures, by setting the glasses' own double-tap shortcut.
///
/// The glasses send `F5 20` only when that shortcut is set to 1, 2, 3 or 5
/// (see [DoubleTapShortcutProtocol]); set by the official app to the
/// dashboard, or never set, the gesture never arrives. This replaces the
/// shortcut, so it is off until chosen, and the value it replaced is read
/// first and written back when it is switched off.
///
/// Both frames go to the right temple alone: analysed in the firmware
/// 1.6.6, only the master applies the setting and passes it to the other
/// temple, and the left one would echo a write it ignores.
class DoubleTapShortcutService {
  DoubleTapShortcutService({TeleprompterLink? link})
      : _link = link ?? BluetoothTeleprompterLink();

  static final DoubleTapShortcutService singleton = DoubleTapShortcutService();

  final TeleprompterLink _link;
  int _seq = 0;

  static const String enabledKey = 'double_tap_for_music';
  static const String previousKey = 'double_tap_previous_shortcut';
  static const Duration timeout = Duration(seconds: 2);

  Future<bool> isEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs.getBool(enabledKey) ?? false;
  }

  /// The shortcut set on the glasses, or null when it cannot be read.
  Future<int?> read() async {
    if (!_link.isConnected) return null;
    final reply = await _link.exchange(
      GlassSide.right,
      DoubleTapShortcutProtocol.get(),
      accept: DoubleTapShortcutProtocol.isGetReply,
      timeout: timeout,
    );
    return reply == null ? null : DoubleTapShortcutProtocol.valueOf(reply);
  }

  /// Sets the shortcut so the double tap reaches the phone. Returns null
  /// when done, or what went wrong, for the wearer.
  Future<String?> enable() async {
    if (!_link.isConnected) return 'Connect the glasses first.';
    final prefs = await SharedPreferences.getInstance();
    // Read before anything is written, and kept from the first time only:
    // a second switch-on would otherwise remember this app's own value.
    if (!prefs.containsKey(previousKey)) {
      final previous = await read();
      if (previous != null) await prefs.setInt(previousKey, previous);
    }
    if (!await _write(DoubleTapShortcutProtocol.toPhone)) {
      return 'The glasses did not take the new shortcut.';
    }
    await prefs.setBool(enabledKey, true);
    return null;
  }

  /// Puts back the shortcut [enable] replaced. Returns null when done, or a
  /// line for the wearer.
  Future<String?> disable() async {
    if (!_link.isConnected) return 'Connect the glasses first.';
    final prefs = await SharedPreferences.getInstance();
    final previous = prefs.getInt(previousKey);
    if (previous != null && !await _write(previous)) {
      return 'The glasses did not take the previous shortcut back.';
    }
    await prefs.setBool(enabledKey, false);
    await prefs.remove(previousKey);
    if (previous == null) {
      return 'The previous shortcut could not be read: set it again in the '
          'Even app if you need it.';
    }
    return null;
  }

  Future<bool> _write(int value) async {
    final frame = DoubleTapShortcutProtocol.set(seq: _next(), value: value);
    final reply = await _exchange(frame);
    final ok = reply != null && DoubleTapShortcutProtocol.setAccepted(reply);
    if (!ok) debugPrint('DoubleTapShortcutService: 26 05 $value refused');
    return ok;
  }

  Future<List<int>?> _exchange(Uint8List frame) => _link.exchange(
        GlassSide.right,
        frame,
        accept: (reply) => DoubleTapShortcutProtocol.isSetReply(reply, frame),
        timeout: timeout,
      );

  int _next() => _seq = (_seq + 1) & 0xFF;
}
