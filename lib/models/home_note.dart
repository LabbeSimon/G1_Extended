import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/note_slots.dart';
import 'package:g1_extended/services/home_assistant_service.dart';
import 'package:g1_extended/utils/glasses_text.dart';
import 'package:g1_extended/utils/lens_font.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// One Home Assistant entity on the dashboard note.
class HomeNoteItem {
  const HomeNoteItem({
    required this.entityId,
    this.label = '',
    this.unit,
  });

  final String entityId;

  /// What the lens writes before the value: "asus", "Chambre". Empty puts
  /// the value right after the previous entity's, on the same group:
  /// "asus ✓ 48 °C" is two entities, the second without a label.
  final String label;

  /// Replaces the unit Home Assistant gives; empty shows none. Null keeps
  /// Home Assistant's.
  final String? unit;

  HomeNoteItem copyWith({String? label, String? unit, bool clearUnit = false}) =>
      HomeNoteItem(
        entityId: entityId,
        label: label ?? this.label,
        unit: clearUnit ? null : (unit ?? this.unit),
      );

  Map<String, Object?> toMap() => {
        'entity': entityId,
        'label': label,
        if (unit != null) 'unit': unit,
      };

  static HomeNoteItem? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['entity'];
    if (id is! String || !id.contains('.')) return null;
    final label = raw['label'];
    final unit = raw['unit'];
    return HomeNoteItem(
      entityId: id,
      label: label is String ? label : '',
      unit: unit is String ? unit : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is HomeNoteItem &&
      other.entityId == entityId &&
      other.label == label &&
      other.unit == unit;

  @override
  int get hashCode => Object.hash(entityId, label, unit);
}

/// What the wearer chose to see of their house on the dashboard.
class HomeNoteConfig {
  const HomeNoteConfig({
    this.enabled = false,
    this.items = const [],
    this.title = '',
    this.slot = 0,
    this.intervalMinutes = 5,
    this.live = false,
  });

  /// A note carries four lines; eight short values fill them.
  static const int maxItems = 8;

  /// The refresh intervals offered, in minutes.
  static const List<int> intervals = [1, 2, 5, 10, 15, 30, 60];

  final bool enabled;
  final List<HomeNoteItem> items;

  /// The note's name on the lens; empty for "Home" in the lens language.
  final String title;

  /// The note slot, 1 to 4; 0 for the first one free.
  final int slot;

  final int intervalMinutes;

  /// Follows the entities over Home Assistant's WebSocket API, so a change
  /// reaches the lens as it happens rather than at the next refresh.
  final bool live;

  Duration get interval => Duration(minutes: intervalMinutes);

  /// Older than this, the values are marked with the time they were read.
  /// Twice the interval and a minute, so that one late read does not mark
  /// them; live, five minutes without the socket.
  Duration get staleAfter => live
      ? const Duration(minutes: 5)
      : interval * 2 + const Duration(minutes: 1);

  bool get isActive => enabled && items.isNotEmpty;

  HomeNoteConfig copyWith({
    bool? enabled,
    List<HomeNoteItem>? items,
    String? title,
    int? slot,
    int? intervalMinutes,
    bool? live,
  }) =>
      HomeNoteConfig(
        enabled: enabled ?? this.enabled,
        items: items ?? this.items,
        title: title ?? this.title,
        slot: slot ?? this.slot,
        intervalMinutes: intervalMinutes ?? this.intervalMinutes,
        live: live ?? this.live,
      );

  Map<String, Object?> toJson() => {
        'enabled': enabled,
        'items': [for (final item in items.take(maxItems)) item.toMap()],
        'title': title,
        'slot': slot,
        'interval': intervalMinutes,
        'live': live,
      };

  static HomeNoteConfig fromJson(Object? raw) {
    if (raw is! Map) return const HomeNoteConfig();
    final items = raw['items'];
    final slot = raw['slot'];
    final interval = raw['interval'];
    final title = raw['title'];
    return HomeNoteConfig(
      enabled: raw['enabled'] == true,
      items: items is List
          ? items
              .map(HomeNoteItem.fromMap)
              .whereType<HomeNoteItem>()
              .take(maxItems)
              .toList()
          : const [],
      title: title is String ? title : '',
      slot: slot is int && slot >= 0 && slot <= NoteSlots.count ? slot : 0,
      intervalMinutes: interval is int && interval >= 1 ? interval : 5,
      live: raw['live'] == true,
    );
  }
}

/// The note as laid out: its lines, and how many groups did not fit.
class HomeNoteLayout {
  const HomeNoteLayout(this.lines, this.dropped);

  final List<String> lines;

  /// Groups left out for want of a fifth line: the settings screen says so.
  final int dropped;
}

/// Turns Home Assistant states into the lines of a dashboard note.
///
/// Everything is measured with the glasses' own glyph widths ([LensFont]):
/// the firmware breaks a line at the character when it runs past the edge,
/// and a note's text has four lines, the rest being dropped without a sign.
/// So a group of values ("asus ✓ 48 °C") is never split across two lines,
/// groups are joined by " · " while they fit, and what does not fit on the
/// fourth line is left out rather than cut.
///
/// Glyphs used, all in the glasses' built-in font (firmware 1.6.6): ✓
/// (U+2713), × (U+00D7), ° (U+00B0), · (U+00B7), — (U+2014).
abstract final class HomeNoteFormat {
  /// Lines of text in a dashboard note: the title has its own line above.
  static const int maxLines = 4;

  /// Shown for a value Home Assistant does not have.
  static const String missing = '—';
  static const String yes = '✓';
  static const String no = '×';
  static const String alert = '!';
  static const String separator = ' · ';

  /// The width of a note's text, in pixels, for the dashboard layout.
  ///
  /// Measured in emulation of the firmware 1.6.6: about 382 pixels in the
  /// dual layout, 302 in the full one, where a line one character too wide
  /// was broken in the middle of a number. A little under each, so that a
  /// line measured to the pixel is never broken again. The minimal layout
  /// shows no notes; it gets the narrower width.
  static int widthFor(DashboardMode mode) =>
      mode == DashboardMode.dual ? 376 : 296;

  /// The narrowest title box of a note in the firmware 1.6.6.
  static const int titleWidth = 218;

  /// Binary sensors whose "on" is bad news: shown as "!" rather than ✓.
  static const Set<String> _alarming = {
    'problem',
    'safety',
    'smoke',
    'gas',
    'carbon_monoxide',
    'moisture',
    'tamper',
    'heat',
    'cold',
    'battery',
  };

  static const Set<String> _onOff = {
    'switch',
    'light',
    'fan',
    'input_boolean',
    'automation',
    'siren',
  };

  /// [entity]'s state as the lens shows it, with [item]'s unit.
  static String value(
    HaEntity? entity,
    HomeNoteItem item, {
    LensLanguage language = LensLanguage.english,
    DateTime? now,
  }) {
    if (entity == null) return missing;
    final state = entity.state.trim();
    if (state.isEmpty ||
        state == 'unavailable' ||
        state == 'unknown' ||
        state == 'none') {
      return missing;
    }

    final domain = entity.domain;
    if (domain == 'binary_sensor') {
      final bad = _alarming.contains(entity.deviceClass);
      if (state == 'on') return bad ? alert : yes;
      if (state == 'off') return bad ? yes : no;
    }
    if (_onOff.contains(domain)) {
      if (state == 'on') return yes;
      if (state == 'off') return no;
    }
    if (domain == 'person' || domain == 'device_tracker') {
      if (state == 'home') return yes;
      if (state == 'not_home') return no;
    }
    if (domain == 'alarm_control_panel') {
      final text = LensStrings.textIn;
      if (state == 'disarmed') return text(language, LensText.alarmDisarmed);
      if (state == 'triggered') return text(language, LensText.alarmTriggered);
      if (state.startsWith('armed')) return text(language, LensText.alarmArmed);
      return '…';
    }
    if (entity.deviceClass == 'timestamp') {
      final at = DateTime.tryParse(state);
      if (at != null) return _when(at.toLocal(), now ?? DateTime.now(), language);
    }

    final number = double.tryParse(state);
    if (number != null && number.isFinite) {
      final unit = item.unit ?? entity.unit ?? '';
      return withUnit(_number(number, language), unit, language);
    }

    final text = GlassesText.prepare(state.replaceAll('_', ' '));
    return text.length <= 20 ? text : '${text.substring(0, 19)}…';
  }

  /// "19,5" in French, "19.5" in English; one decimal at most, none from a
  /// hundred up, and never a trailing ",0".
  static String _number(double value, LensLanguage language) {
    final decimals = value.abs() >= 100 ? 0 : 1;
    var text = value.toStringAsFixed(decimals);
    if (text.contains('.')) {
      text = text.replaceFirst(RegExp(r'\.?0+$'), '');
    }
    if (text == '-0') text = '0';
    return language == LensLanguage.french ? text.replaceAll('.', ',') : text;
  }

  /// "42 °C", "42°", "36 %" (French) or "36%" (English).
  static String withUnit(String number, String unit, LensLanguage language) {
    final u = unit.trim();
    if (u.isEmpty) return number;
    if (u == '°') return '$number°';
    if (u == '%' && language == LensLanguage.english) return '$number%';
    return '$number ${GlassesText.prepare(u)}';
  }

  /// A time: "07:00" today, "mar. 07:00" this week, "24/12" further.
  static String _when(DateTime at, DateTime now, LensLanguage language) {
    String two(int n) => n.toString().padLeft(2, '0');
    final time = '${two(at.hour)}:${two(at.minute)}';
    final day = DateTime(at.year, at.month, at.day);
    final today = DateTime(now.year, now.month, now.day);
    final days = day.difference(today).inDays;
    if (days == 0) return time;
    if (days > 0 && days < 7) {
      final names = LensStrings.textIn(language, LensText.weekdays).split(' ');
      return '${names[at.weekday - 1]} $time';
    }
    return '${two(at.day)}/${two(at.month)}';
  }

  /// The groups of values: each labelled entity starts one, each entity
  /// without a label joins the one before.
  static List<String> groups(
    List<HomeNoteItem> items,
    Map<String, HaEntity?> states, {
    LensLanguage language = LensLanguage.english,
    DateTime? now,
  }) {
    final out = <String>[];
    for (final item in items) {
      final shown = value(states[item.entityId], item,
          language: language, now: now);
      final label = GlassesText.prepare(item.label.trim());
      if (label.isEmpty && out.isNotEmpty) {
        out[out.length - 1] = '${out.last} $shown';
      } else {
        out.add(label.isEmpty ? shown : '$label $shown');
      }
    }
    return out;
  }

  /// Packs [groups] into lines no wider than [width] pixels.
  static HomeNoteLayout layout(
    List<String> groups, {
    required int width,
    int lines = maxLines,
  }) {
    final out = <String>[];
    var dropped = 0;
    for (var group in groups) {
      if (!LensFont.fits(group, width)) {
        group = LensLayout.fit(group, width: width, maxLines: 1);
      }
      if (out.isNotEmpty && LensFont.fits('${out.last}$separator$group', width)) {
        out[out.length - 1] = '${out.last}$separator$group';
      } else if (out.length < lines) {
        out.add(group);
      } else {
        dropped++;
      }
    }
    return HomeNoteLayout(out, dropped);
  }

  /// The note itself, or null when there is nothing to show.
  ///
  /// [readAt] is when the values were last read successfully. Once that is
  /// older than [HomeNoteConfig.staleAfter], the title says so with the
  /// time of that read, "Maison · 14:05", so that an old temperature is
  /// never taken for a current one. That time does not move while Home
  /// Assistant stays out of reach, so the note is not rewritten for it.
  static SlotContent? render(
    HomeNoteConfig config,
    Map<String, HaEntity?> states, {
    required int width,
    DateTime? readAt,
    DateTime? now,
    LensLanguage language = LensLanguage.english,
  }) {
    if (!config.isActive) return null;
    final at = now ?? DateTime.now();

    final shown = layout(
      groups(config.items, states, language: language, now: at),
      width: width,
    );
    if (shown.lines.isEmpty) return null;

    var title = config.title.trim().isEmpty
        ? LensStrings.textIn(language, LensText.homeNote)
        : GlassesText.prepare(config.title.trim());
    if (readAt == null || at.difference(readAt) > config.staleAfter) {
      String two(int n) => n.toString().padLeft(2, '0');
      final stamp = readAt == null
          ? missing
          : '${two(readAt.hour)}:${two(readAt.minute)}';
      title = '$title$separator$stamp';
    }

    return SlotContent(
      name: LensLayout.fit(title, width: titleWidth, maxLines: 1),
      text: shown.lines.join('\n'),
    );
  }
}
