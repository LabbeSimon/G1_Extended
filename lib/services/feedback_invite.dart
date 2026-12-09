import 'package:shared_preferences/shared_preferences.dart';

/// The one-time invitation to give feedback.
///
/// Offered once, after the app has been opened on [minDistinctDays]
/// different days spread over at least [minAge] — someone who has lived
/// with it, not someone still pairing. Whatever the answer, and even with
/// no answer, it is never offered again: it is marked done the moment it
/// is shown. Sending feedback from About marks it done too.
abstract final class FeedbackInvite {
  static const String _firstKey = 'feedback_invite_first_open';
  static const String _lastDayKey = 'feedback_invite_last_day';
  static const String _daysKey = 'feedback_invite_days';
  static const String _doneKey = 'feedback_invite_done';

  static const int minDistinctDays = 5;
  static const Duration minAge = Duration(days: 7);

  /// The rule, without storage, for the tests.
  static bool isDue({
    required DateTime? firstOpen,
    required int distinctDays,
    required DateTime now,
    required bool done,
  }) {
    if (done || firstOpen == null) return false;
    return distinctDays >= minDistinctDays &&
        now.difference(firstOpen) >= minAge;
  }

  /// Counts today as a day of use, then says whether to invite now.
  static Future<bool> recordOpen({DateTime? now}) async {
    final at = now ?? DateTime.now();
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_doneKey) ?? false) return false;

    final firstMs = prefs.getInt(_firstKey);
    if (firstMs == null) {
      await prefs.setInt(_firstKey, at.millisecondsSinceEpoch);
    }

    final today = '${at.year}-${at.month}-${at.day}';
    var days = prefs.getInt(_daysKey) ?? 0;
    if (prefs.getString(_lastDayKey) != today) {
      days++;
      await prefs.setString(_lastDayKey, today);
      await prefs.setInt(_daysKey, days);
    }

    return isDue(
      firstOpen: firstMs == null
          ? at
          : DateTime.fromMillisecondsSinceEpoch(firstMs),
      distinctDays: days,
      now: at,
      done: false,
    );
  }

  /// Never offer it again.
  static Future<void> markDone() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_doneKey, true);
  }

  static Future<bool> isDone() async =>
      (await SharedPreferences.getInstance()).getBool(_doneKey) ?? false;
}
