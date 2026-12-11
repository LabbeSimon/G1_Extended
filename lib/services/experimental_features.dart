import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Features that work in tests and on the emulated firmware but not yet on
/// real glasses: navigation, the music card and live captions. They stay
/// out of a stable release until they do, and anyone who wants them now
/// turns them on in About.
abstract final class ExperimentalFeatures {
  static const String key = 'experimental_features';

  /// Read fresh from disk: the switch is set in the interface isolate, and
  /// the background one that holds the glasses must see it too.
  static Future<bool> isEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    try {
      await prefs.reload();
    } catch (e) {
      debugPrint('ExperimentalFeatures: could not reload the settings: $e');
    }
    return prefs.getBool(key) ?? false;
  }

  static Future<void> setEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(key, enabled);
  }
}
