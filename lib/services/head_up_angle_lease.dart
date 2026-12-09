import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/glasses_settings_service.dart';

/// Reads and writes the head-up angle on the glasses.
abstract class HeadUpAngleControl {
  /// Degrees, or null when the glasses did not say.
  Future<int?> read();

  /// True when both temples took it.
  Future<bool> write(int degrees);
}

class _GlassesHeadUpAngle implements HeadUpAngleControl {
  const _GlassesHeadUpAngle();

  @override
  Future<int?> read() async =>
      (await GlassesSettingsService.singleton.readHeadUpAngle())?.degrees;

  /// Straight to the glasses, not through GlassesSettingsService: that one
  /// remembers what it sets as the wearer's choice, and the lowered angle is
  /// not a choice anybody made.
  @override
  Future<bool> write(int degrees) {
    final bt = BluetoothManager.singleton;
    if (!bt.isConnected) return Future.value(false);
    return bt.sendCommandToGlasses(HeadUpAngle(degrees).buildSetCommand());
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
  int? _original;

  Future<void> lower() => _lowering ??= _lower();

  Future<void> _lower() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      // One left behind holds the real setting: the glasses would now
      // report the lowered angle as if it were the wearer's.
      final original = prefs.getInt(pendingKey) ?? await _control.read();
      if (original == null) {
        // Not knowing what to restore, the angle is left as it is.
        debugPrint('HeadUpAngleLease: angle unknown, not lowering it');
        return;
      }
      if (original <= questionAngle) return;

      await prefs.setInt(pendingKey, original);
      _original = original;
      await _control.write(questionAngle);
      debugPrint('HeadUpAngleLease: $original° -> $questionAngle°');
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
      final original = prefs.getInt(pendingKey);
      if (original == null) return;
      debugPrint('HeadUpAngleLease: restoring $original° left lowered');
      await _put(original, control ?? const _GlassesHeadUpAngle());
    } catch (e) {
      debugPrint('HeadUpAngleLease: could not recover the angle: $e');
    }
  }

  /// The note on disk goes only once the glasses have the angle back.
  static Future<void> _put(int degrees, HeadUpAngleControl control) async {
    if (await control.write(degrees)) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(pendingKey);
    }
  }
}
