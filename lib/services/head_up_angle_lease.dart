import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/glasses_settings_service.dart';

/// Reads and writes the head-up angle on the glasses.
abstract class HeadUpAngleControl {
  /// Angle and level, or null when the glasses did not say.
  Future<HeadUpAngle?> read();

  /// True when both temples took it.
  Future<bool> write(HeadUpAngle angle);
}

class _GlassesHeadUpAngle implements HeadUpAngleControl {
  const _GlassesHeadUpAngle();

  @override
  Future<HeadUpAngle?> read() =>
      GlassesSettingsService.singleton.readHeadUpAngle();

  /// Straight to the glasses, not through GlassesSettingsService: that one
  /// remembers what it sets as the wearer's choice, and the lowered angle is
  /// not a choice anybody made.
  @override
  Future<bool> write(HeadUpAngle angle) {
    final bt = BluetoothManager.singleton;
    if (!bt.isConnected) return Future.value(false);
    return bt.sendCommandToGlasses(angle.buildSetCommand());
  }
}

/// Lowers the head-up angle for the length of a question, and puts it back.
///
/// The glasses report the head only as crossing the head-up angle (with
/// about a degree of hysteresis, per a reading of firmware 1.6.6). At the
/// usual 30° an answering nod has to be a deliberate look at the ceiling;
/// at [questionAngle] an ordinary upward nod crosses it.
///
/// The original goes to disk before the glasses are touched. If the app
/// dies or the link drops mid-question, the glasses keep the lowered angle
/// — their dashboard would then wake at every glance — and [recover], run
/// on the next connection, is what puts the wearer's setting back.
///
/// Both bytes of it: the angle and the level that shifts it, which `0B`
/// carries together and the glasses save in flash (analysed in the
/// firmware 1.6.6). Restoring the angle with a level of 1, as it once did,
/// moved a wearer's threshold for good by 3.5° or 7°. When the glasses do
/// not report the level, the angle is left alone.
class HeadUpAngleLease {
  HeadUpAngleLease({
    HeadUpAngleControl? control,
    this.questionAngle = defaultQuestionAngle,
  }) : _control = control ?? const _GlassesHeadUpAngle();

  /// Where an unrestored original waits.
  static const String pendingKey = 'yes_no_headup_restore';

  /// Low enough that a nod of 15-20° crosses it, high enough that a head
  /// held level while reading — a few degrees either way — stays clear of
  /// it, hysteresis included.
  static const int defaultQuestionAngle = 12;

  final HeadUpAngleControl _control;
  final int questionAngle;

  Future<void>? _lowering;
  HeadUpAngle? _original;

  /// The note on disk: `{"degrees": 30, "level": 2}`. A bare number, left
  /// by an older version, was written with level 1 then.
  static HeadUpAngle? _pending(SharedPreferences prefs) {
    final value = prefs.get(pendingKey);
    if (value is int) return HeadUpAngle(value, level: HeadUpAngle.defaultLevel);
    if (value is! String) return null;
    try {
      final decoded = jsonDecode(value);
      if (decoded is! Map) return null;
      final degrees = decoded['degrees'];
      final level = decoded['level'];
      if (degrees is! int || level is! int) return null;
      return HeadUpAngle(degrees, level: level);
    } catch (_) {
      return null;
    }
  }

  static Future<void> _note(SharedPreferences prefs, HeadUpAngle angle) =>
      prefs.setString(
          pendingKey, jsonEncode({'degrees': angle.degrees, 'level': angle.level}));

  Future<void> lower() => _lowering ??= _lower();

  Future<void> _lower() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      // One left behind holds the real setting: the glasses would now
      // report the lowered angle as if it were the wearer's.
      final original = _pending(prefs) ?? await _control.read();
      if (original == null || original.level == null) {
        // Not knowing what to restore, the angle is left as it is.
        debugPrint('HeadUpAngleLease: angle unknown, not lowering it');
        return;
      }
      if (original.degrees <= questionAngle) return;

      await _note(prefs, original);
      _original = original;
      // Level 1, no shift: the lowered angle is the one chosen here.
      await _control.write(
          HeadUpAngle(questionAngle, level: HeadUpAngle.defaultLevel));
      debugPrint('HeadUpAngleLease: ${original.degrees}° '
          '(level ${original.level}) -> $questionAngle°');
    } catch (e) {
      debugPrint('HeadUpAngleLease: could not lower the angle: $e');
    }
  }

  /// Puts back what [lower] changed, once it has finished changing it.
  Future<void> restore() async {
    final lowering = _lowering;
    if (lowering == null) return;
    await lowering;
    _lowering = null;

    final original = _original;
    _original = null;
    if (original == null) return;
    await _put(original, _control);
  }

  /// Restores an angle a question left lowered. Run on connection.
  static Future<void> recover({HeadUpAngleControl? control}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final original = _pending(prefs);
      if (original == null) return;
      debugPrint('HeadUpAngleLease: restoring ${original.degrees}° '
          '(level ${original.level}) left lowered');
      await _put(original, control ?? const _GlassesHeadUpAngle());
    } catch (e) {
      debugPrint('HeadUpAngleLease: could not recover the angle: $e');
    }
  }

  /// The note on disk goes only once the glasses have the angle back.
  static Future<void> _put(
      HeadUpAngle original, HeadUpAngleControl control) async {
    if (await control.write(original)) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(pendingKey);
    }
  }
}
