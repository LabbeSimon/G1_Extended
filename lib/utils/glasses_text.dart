import 'package:flutter/foundation.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/utils/emoji.dart';
import 'package:g1_extended/utils/lens_font.dart';

/// A script the glasses either can or cannot draw.
enum ScriptSupport {
  /// Latin, Cyrillic, digits, punctuation, and the CJK the flash font may
  /// carry.
  supported,

  /// Arabic, Hebrew, Devanagari and the rest no font of the glasses has.
  unsupported,
}

/// Makes text fit for the lens, character by character.
///
/// Analysed in firmware 1.6.6: a character the glasses have no glyph for is
/// not drawn as a box but skipped, taking no room at all, so "« oui »" with
/// no-break spaces reads "«oui»" and an emoji vanishes. Each such character
/// is replaced here by a visible equivalent the built-in font does have
/// (see [LensFont]), and everything the glasses draw is left alone —
/// Cyrillic included, which the built-in font carries in full.
///
/// Scripts no font of the glasses carries (Arabic, Hebrew, Indic, Thai…) are
/// replaced by "?" a run at a time; a text mostly made of them is replaced
/// by a sentence saying so, which is more use than a line of question marks.
abstract final class GlassesText {
  /// Ranges no font of the glasses has glyphs for.
  static const List<({int start, int end, String name})> _unsupportedRanges = [
    (start: 0x0590, end: 0x05FF, name: 'Hebrew'),
    (start: 0x0600, end: 0x06FF, name: 'Arabic'),
    (start: 0x0700, end: 0x074F, name: 'Syriac'),
    (start: 0x0750, end: 0x077F, name: 'Arabic'),
    (start: 0x0900, end: 0x097F, name: 'Devanagari'),
    (start: 0x0980, end: 0x09FF, name: 'Bengali'),
    (start: 0x0E00, end: 0x0E7F, name: 'Thai'),
    (start: 0x10A0, end: 0x10FF, name: 'Georgian'),
    (start: 0x0530, end: 0x058F, name: 'Armenian'),
  ];

  /// Characters the glasses skip or draw wrong, and what to send instead.
  static const Map<int, String> _replacements = {
    0x09: ' ', // tab: dropped by the glasses' decoder
    0x0B: ' ',
    0x0C: ' ',
    0xA0: ' ', // no-break space: skipped, the words stick together
    0x2007: ' ',
    0x2009: ' ',
    0x202F: ' ', // narrow no-break space, before « ; : ! ? » in French
    0x2002: ' ',
    0x2003: ' ',
    0x2008: ' ',
    0x200A: ' ',
    0x205F: ' ',
    0x3000: ' ',
    0xA1: '', // ¡
    0xAD: '', // soft hyphen
    0x200B: '', // zero-width space
    0x200C: '',
    0x200D: '', // zero-width joiner, inside composed emoji
    0x2060: '',
    0xFE0E: '', // variation selectors, after emoji
    0xFE0F: '',
    0xFEFF: '',
    0x152: 'OE', // Œ œ: not in the built-in font
    0x153: 'oe',
    0xB9: '1', // ¹ ² ³: not in the built-in font
    0xB2: '2',
    0xB3: '3',
    0xB5: 'u', // µ
    0xAA: 'a', // ª º
    0xBA: 'o',
    0xA4: '', // ¤
    0x2071: 'i', // drawn as a box
    0x2072: '2',
    0x2073: '3',
    0x162: 'Ț', // Ţ ţ with a cedilla: not built in; the comma below is
    0x163: 'ț',
    0x2010: '-', // hyphens outside the built-in font
    0x2011: '-',
    0x2012: '-',
    0x2015: '—',
    0x2212: '-',
    0xFFFD: '?',
  };

  /// Names the scripts in [text] that the glasses cannot draw.
  static List<String> unsupportedScripts(String text) {
    final found = <String>{};
    for (final rune in text.runes) {
      final name = _scriptOf(rune);
      if (name != null) found.add(name);
    }
    return found.toList()..sort();
  }

  static String? _scriptOf(int rune) {
    if (rune == 0x0E3F) return null; // ฿ is built in
    for (final range in _unsupportedRanges) {
      if (rune >= range.start && rune <= range.end) return range.name;
    }
    return null;
  }

  static bool canDisplay(String text) => unsupportedScripts(text).isEmpty;

  /// The sentence shown instead of a text in [scripts], named as
  /// [unsupportedScripts] names them, in the lens language.
  static String cannotShow(List<String> scripts) {
    final names = [for (final name in scripts) _scriptNames[name]?.text ?? name];
    return LensText.cannotShowScript
        .fill({'scripts': names.join(' ${LensText.or.text} ')});
  }

  /// The names of [_unsupportedRanges], translated for the lens.
  static const Map<String, LensText> _scriptNames = {
    'Hebrew': LensText.scriptHebrew,
    'Arabic': LensText.scriptArabic,
    'Syriac': LensText.scriptSyriac,
    'Devanagari': LensText.scriptDevanagari,
    'Bengali': LensText.scriptBengali,
    'Thai': LensText.scriptThai,
    'Georgian': LensText.scriptGeorgian,
    'Armenian': LensText.scriptArmenian,
  };

  /// [text] as the lens can show it: every character the glasses would skip
  /// or cannot draw replaced, the rest untouched. Idempotent.
  static String prepare(String text) {
    var letters = 0;
    var foreign = 0;
    for (final rune in text.runes) {
      if (rune <= 0x20) continue;
      letters++;
      if (_scriptOf(rune) != null) foreign++;
    }
    if (foreign > 0 && foreign * 2 > letters) {
      final names = unsupportedScripts(text);
      debugPrint('GlassesText: cannot show ${names.join(', ')}');
      return cannotShow(names);
    }

    final out = StringBuffer();
    var inForeignRun = false;
    for (final rune in Emoji.emojiToAscii(text).runes) {
      if (_scriptOf(rune) != null) {
        if (!inForeignRun) out.write('?');
        inForeignRun = true;
        continue;
      }
      inForeignRun = false;
      final replacement = _replacements[rune];
      if (replacement != null) {
        out.write(replacement);
      } else if (rune > 0xFFFF) {
        // Emoji and the rest past U+FFFF: never drawn. Dropped here rather
        // than on the glasses, so the line is measured as it will look.
        continue;
      } else if (rune < 0x20 && rune != 0x0A && rune != 0x0D) {
        continue;
      } else {
        out.writeCharCode(rune);
      }
    }
    return out.toString();
  }

  /// [text] for a short label the glasses may draw in their small label
  /// font rather than the main one.
  ///
  /// Analysed in firmware 1.6.6: that font holds little more than ASCII, and
  /// asking it for a character it lacks past U+02A4 (€, a narrow no-break
  /// space…) stops the firmware; below that the result is undefined. Which
  /// fields the app sends end up in it is not established, so the short
  /// fields that could — navigation distances, times and speed — keep only
  /// what that font is known to hold.
  static String label(String text) {
    final out = StringBuffer();
    for (final rune in prepare(text).runes) {
      final folded = _fold[rune];
      if (folded != null) {
        out.write(folded);
      } else if (_inLabelFont(rune)) {
        out.writeCharCode(rune);
      }
    }
    return out.toString();
  }

  /// ASCII the label font has: everything printable but
  /// `! $ % & ; = ? @ ^ \` | ~`, plus … and the dashes.
  static bool _inLabelFont(int c) {
    if (c == 0x2026 || c == 0x2013 || c == 0x2014) return true;
    if (c < 0x20 || c > 0x7E) return false;
    return !'!\$%&;=?@^`|~'.codeUnits.contains(c);
  }

  /// Accented letters and signs folded to what the label font has.
  static const Map<int, String> _fold = {
    0xE0: 'a', 0xE1: 'a', 0xE2: 'a', 0xE4: 'a', 0xE7: 'c', //
    0xE8: 'e', 0xE9: 'e', 0xEA: 'e', 0xEB: 'e', 0xEE: 'i', 0xEF: 'i',
    0xF4: 'o', 0xF6: 'o', 0xF9: 'u', 0xFA: 'u', 0xFB: 'u', 0xFC: 'u',
    0xC0: 'A', 0xC2: 'A', 0xC7: 'C', 0xC8: 'E', 0xC9: 'E', 0xCA: 'E',
    0xCE: 'I', 0xD4: 'O', 0xD9: 'U', 0xDB: 'U', 0xDC: 'U', 0xDF: 'ss',
    0xB0: 'o', // °
    0xB7: '.', // ·
    0x25: 'pct', 0x20AC: 'EUR', 0x2022: '.', 0x2192: '>', 0x2190: '<',
    0x3F: '', 0x21: '', 0x3B: ',', 0x7C: '/',
  };
}
