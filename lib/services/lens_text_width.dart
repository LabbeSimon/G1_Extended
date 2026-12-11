import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/utils/lens_layout.dart';

/// How wide a line of text is allowed to be, in pixels, kept where it can
/// be changed without a rebuild.
///
/// The box is known: 472 pixels for the text command and the AI screen,
/// analysed in firmware 1.6.6 (see [LensLayout]). What is not known is how
/// much of the 640-pixel panel the optics let the wearer see, so a
/// narrower column stays one tap away in Settings → Debug. It used to be a
/// count of characters (twenty, twenty-five or forty), which no single
/// number could get right on a proportional font.
///
/// The cached value exists because text is sent from paths that cannot
/// await: it is read once and kept, so a change applies to the next message
/// rather than to the one in flight.
abstract final class LensTextWidth {
  static const String _key = 'lens_text_width_px';

  /// The widths worth trying, in the order the Debug screen offers them.
  static const List<int> candidates = [
    LensLayout.textWidth - 64,
    LensLayout.textWidth - 32,
    LensLayout.textWidth,
  ];

  static int _cached = LensLayout.textWidth;

  /// What the sender should use right now, in pixels.
  static int get current => _cached;

  /// Reads the stored width into the cache: at startup in each isolate,
  /// and again before a question or an answer is laid out.
  ///
  /// Re-read from storage, not from this isolate's copy: the width is set
  /// in the app's screens, and the background service that holds the
  /// glasses — where a dictation is answered — is another isolate. It never
  /// loaded the width at all, and laid every question out for forty
  /// columns whatever was chosen.
  static Future<int> load() async {
    final prefs = await SharedPreferences.getInstance();
    try {
      await prefs.reload();
    } catch (_) {
      // The copy already in memory is still the best guess.
    }
    final stored = prefs.getInt(_key);
    _cached = _sane(stored) ? stored! : LensLayout.textWidth;
    return _cached;
  }

  static Future<void> set(int width) async {
    if (!_sane(width)) {
      throw ArgumentError.value(width, 'width', 'not a plausible line width');
    }
    _cached = width;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_key, width);
  }

  /// Back to whatever the code ships with.
  static Future<void> reset() async {
    _cached = LensLayout.textWidth;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
  }

  /// A width outside this range is a bug or a corrupted preference, not a
  /// choice: under 200 pixels a sentence becomes a book, and no box on the
  /// lens is wider than the 576 of plain text.
  static bool _sane(int? width) =>
      width != null && width >= 200 && width <= LensLayout.plainTextWidth;
}
