import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'package:g1_extended/models/g1/glass.dart';

/// What the directions did, for the diagnostic report: the navigation
/// app's notifications as they arrived and what was made of them, the
/// frames sent for the glasses' navigation screen with their answers, and
/// the screen's state.
///
/// When the glasses stay on their waiting animation, this is what tells a
/// map that never arrived whole from a screen closed on the phone's side or
/// a notification that was never read as a direction.
///
/// Nothing is sent anywhere: the log goes into the report the user writes
/// and shares themselves. Notification texts are cut short, and nothing
/// else from the notification is kept.
///
/// Entries are appended to a file, one JSON object a line: the background
/// service records, the interface writes the report, and either may add a
/// line without overwriting the other's.
class NavigationLog {
  NavigationLog._internal() : persist = true;
  static final NavigationLog singleton = NavigationLog._internal();
  factory NavigationLog() => singleton;

  /// A log of its own that stays in memory.
  @visibleForTesting
  NavigationLog.inMemory() : persist = false;

  /// What the report shows: a trip's start with its retries, and the
  /// minutes after.
  static const int capacity = 300;

  /// Longer notification texts are cut: the manoeuvre and the road are at
  /// the start.
  static const int maxText = 80;

  /// Heartbeats go in one line per this many, not one each: one a second
  /// would push everything else out.
  static const int beatsPerLine = 30;

  final Queue<Map<String, Object?>> _entries = Queue();
  final List<String> _unwritten = [];
  int _beatsSent = 0;
  int _beatsAnswered = 0;

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  /// Whether entries go to the file both isolates share.
  final bool persist;

  /// This isolate's entries, oldest first.
  List<Map<String, Object?>> get entries => List.unmodifiable(_entries);

  /// A notification from a navigation app, and what was done with it:
  /// `guidance`, `not guidance`, `not ongoing`, `off`… — with what was
  /// read from it when it was read: the arrow, the distance, the road.
  ///
  /// Maps rewrites its notification every few metres: one that differs
  /// from the last one listed only by its distance is not listed again.
  void notification({
    required String? package,
    required String? title,
    required String? content,
    required bool ongoing,
    required String verdict,
    int? icon,
    String? distance,
    String? road,
    bool arrived = false,
  }) {
    final fields = {
      'package': package,
      'title': cut(title),
      'content': cut(content),
      'ongoing': ongoing,
      'verdict': verdict,
      if (icon != null) 'icon': icon,
      if (distance != null) 'distance': distance,
      if (road != null) 'road': cut(road),
      if (arrived) 'arrived': true,
    };
    final key = icon == null
        ? jsonEncode(fields)
        : jsonEncode([package, verdict, icon, road, arrived]);
    if (key == _lastNotification) return;
    _lastNotification = key;
    _add('notification', fields);
  }

  String? _lastNotification;

  /// A frame of command 0x0A or a screen query: its kind, the temple, how
  /// many packets it took, and the answer (`ok`, `refused`, `no answer`,
  /// a status byte…).
  void frame(
    String kind, {
    GlassSide? side,
    int? packets,
    String? answer,
    int? attempt,
  }) =>
      _add('frame', {
        'kind': kind,
        if (side != null) 'side': side == GlassSide.left ? 'L' : 'R',
        if (packets != null) 'packets': packets,
        if (answer != null) 'answer': answer,
        if (attempt != null) 'attempt': attempt,
      });

  /// A heartbeat and its answer: counted, and listed when it says
  /// something other than "still there".
  void beat({required bool answered, bool alive = true}) {
    _beatsSent++;
    if (answered) _beatsAnswered++;
    if (!answered || !alive) {
      _beatLine(answered ? 'screen gone' : 'no answer');
    } else if (_beatsSent >= beatsPerLine) {
      _beatLine(null);
    }
  }

  void _beatLine(String? answer) {
    _add('frame', {
      'kind': 'heartbeats',
      'side': 'R',
      'sent': _beatsSent,
      'answered': _beatsAnswered,
      if (answer != null) 'answer': answer,
    });
    _beatsSent = 0;
    _beatsAnswered = 0;
  }

  /// The screen's state, or the directions' choices: `open`, `maps taken`,
  /// `ended`, `text instead`…
  void state(String what, [String? detail]) =>
      _add('state', {'what': what, if (detail != null) 'detail': detail});

  /// [text] trimmed and cut to [maxText] characters.
  static String? cut(String? text) {
    if (text == null) return null;
    final trimmed = text.trim();
    if (trimmed.runes.length <= maxText) return trimmed;
    return '${String.fromCharCodes(trimmed.runes.take(maxText))}…';
  }

  void _add(String type, Map<String, Object?> fields) {
    final entry = {'at': now().toIso8601String(), 'type': type, ...fields};
    _entries.addLast(entry);
    while (_entries.length > capacity) {
      _entries.removeFirst();
    }
    if (!persist) return;
    _unwritten.add(jsonEncode(entry));
    _flushTimer ??= Timer(const Duration(seconds: 1), () {
      _flushTimer = null;
      unawaited(_flush());
    });
  }

  /// What a redacted report leaves out: the texts of the notifications and
  /// the road, which say where the wearer was going.
  static const Set<String> placeFields = {'title', 'content', 'road'};

  /// What goes into the diagnostic report: the last [capacity] entries of
  /// both isolates, from the file, or this isolate's when there is none.
  /// [redacted] leaves out the [placeFields].
  Future<Map<String, Object?>> report({bool redacted = true}) async {
    var entries = _entries.toList();
    if (persist) {
      await _flush();
      try {
        final file = await _file();
        if (await file.exists()) {
          final lines = await file.readAsLines();
          entries = [
            for (final line in lines.skip(
                lines.length > capacity ? lines.length - capacity : 0))
              if (_decode(line) case final entry?) entry,
          ];
        }
      } catch (e) {
        debugPrint('NavigationLog: could not read: $e');
      }
    }
    return {
      'redacted': redacted,
      'entries': [
        for (final entry in entries)
          if (redacted)
            {
              for (final field in entry.entries)
                if (!placeFields.contains(field.key)) field.key: field.value,
            }
          else
            entry,
      ],
    };
  }

  static Map<String, Object?>? _decode(String line) {
    try {
      final decoded = jsonDecode(line);
      return decoded is Map ? Map<String, Object?>.from(decoded) : null;
    } catch (_) {
      return null;
    }
  }

  Timer? _flushTimer;

  Future<void> _flush() async {
    if (_unwritten.isEmpty) return;
    final lines = List.of(_unwritten);
    _unwritten.clear();
    try {
      final file = await _file();
      await file.writeAsString('${lines.join('\n')}\n',
          mode: FileMode.append, flush: true);
      // Kept short: rewritten to its last entries once it holds twice as
      // many as the report shows.
      final all = await file.readAsLines();
      if (all.length > 2 * capacity) {
        await file.writeAsString(
            '${all.skip(all.length - capacity).join('\n')}\n',
            flush: true);
      }
    } catch (e) {
      debugPrint('NavigationLog: could not persist: $e');
    }
  }

  @visibleForTesting
  void clear() {
    _entries.clear();
    _unwritten.clear();
    _lastNotification = null;
    _beatsSent = 0;
    _beatsAnswered = 0;
  }

  Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/nav-log.jsonl');
  }
}
