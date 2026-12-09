import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/glass.dart';

/// One temple's link, from the moment it came up to the moment it dropped.
class LinkDrop {
  const LinkDrop({
    required this.side,
    required this.connectedAt,
    required this.droppedAt,
    this.lastWriteAt,
    this.reasonCode,
    this.reason,
    this.intentional = false,
  });

  final GlassSide side;
  final DateTime connectedAt;
  final DateTime droppedAt;

  /// The last write this app made to the temple on this link, if any.
  final DateTime? lastWriteAt;

  /// The disconnect reason the phone's Bluetooth stack reported, if any.
  /// On Android, 19 (0x13) is "remote user terminated": the glasses hung
  /// up. 8 is a supervision timeout: they went out of range or silent.
  final int? reasonCode;
  final String? reason;

  /// Dropped by this app on purpose, not by the glasses or the radio.
  final bool intentional;

  Duration get lifetime => droppedAt.difference(connectedAt);

  /// How long the temple had gone without a write from this app when the
  /// link dropped.
  Duration get silence => droppedAt.difference(lastWriteAt ?? connectedAt);

  /// The glasses hung up after about thirty seconds without a frame.
  ///
  /// Analysed in the firmware 1.6.6: a temple whose link the phone has
  /// marked "Android" (`2C 01`, which this app sends) disconnects with
  /// reason 0x13 once thirty seconds pass without any frame from the phone;
  /// every frame it accepts starts the clock again. The `25` heartbeat,
  /// every 5 s (15 s from the background service), is well inside that. A
  /// drop that matches says a temple was left without writes for too long.
  bool get looksLikeThirtySecondCut =>
      !intentional &&
      silence >= const Duration(seconds: 29) &&
      silence <= const Duration(seconds: 33) &&
      (reasonCode == null || reasonCode == 0x13);

  Map<String, dynamic> toJson() => {
        'side': side == GlassSide.left ? 'L' : 'R',
        'connectedAt': connectedAt.toIso8601String(),
        'droppedAt': droppedAt.toIso8601String(),
        'lifetimeMs': lifetime.inMilliseconds,
        if (lastWriteAt != null) 'lastWriteAt': lastWriteAt!.toIso8601String(),
        'silenceMs': silence.inMilliseconds,
        if (reasonCode != null) 'reasonCode': reasonCode,
        if (reason != null) 'reason': reason,
        if (intentional) 'intentional': true,
      };

  static LinkDrop? fromJson(Map<String, dynamic> json) {
    try {
      return LinkDrop(
        side: json['side'] == 'L' ? GlassSide.left : GlassSide.right,
        connectedAt: DateTime.parse(json['connectedAt'] as String),
        droppedAt: DateTime.parse(json['droppedAt'] as String),
        lastWriteAt: json['lastWriteAt'] == null
            ? null
            : DateTime.parse(json['lastWriteAt'] as String),
        reasonCode: json['reasonCode'] as int?,
        reason: json['reason'] as String?,
        intentional: json['intentional'] == true,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  String toString() {
    final label = side == GlassSide.left ? 'L' : 'R';
    final code = reasonCode;
    final why = intentional
        ? 'by the app'
        : code == null
            ? reason ?? 'no reason given'
            : '0x${code.toRadixString(16)} ${reason ?? ''}'.trim();
    String s(Duration d) => (d.inMilliseconds / 1000).toStringAsFixed(1);
    return '$label lived ${s(lifetime)} s, ${s(silence)} s after the last '
        'write, $why';
  }
}

/// Every temple's link drops, with how long each link lived and how long
/// the temple had gone without a write.
///
/// Kept to tell, on real glasses, the glasses hanging up from the radio
/// giving out, and to catch the thirty-second cut the firmware 1.6.6 has
/// for links left silent (see [LinkDrop.looksLikeThirtySecondCut]). Shown
/// in the diagnostic report, stored on the phone, never sent anywhere.
class LinkLog {
  LinkLog._internal();
  static final LinkLog singleton = LinkLog._internal();
  factory LinkLog() => singleton;

  static const int capacity = 100;
  static const String _key = 'link_drops';

  final Map<GlassSide, DateTime> _upSince = {};
  final Map<GlassSide, DateTime> _lastWrite = {};
  final Queue<LinkDrop> _drops = Queue<LinkDrop>();

  /// Off in tests, where there is no storage to write to.
  @visibleForTesting
  bool persist = true;

  /// Oldest first.
  List<LinkDrop> get drops => List.unmodifiable(_drops);

  /// When [side]'s current link came up, or null while it is down.
  DateTime? upSince(GlassSide side) => _upSince[side];

  /// A temple's link came up. A second report for a link already up is
  /// ignored: the connection stream repeats itself.
  void connected(GlassSide side, {DateTime? at}) {
    _upSince.putIfAbsent(side, () => at ?? DateTime.now());
  }

  /// A write to [side] went out.
  void wrote(GlassSide side, {DateTime? at}) {
    if (!_upSince.containsKey(side)) return;
    _lastWrite[side] = at ?? DateTime.now();
  }

  /// A temple's link went down. Ignored when it was not up: the connection
  /// stream reports "disconnected" the moment it is listened to.
  LinkDrop? dropped(
    GlassSide side, {
    DateTime? at,
    int? reasonCode,
    String? reason,
    bool intentional = false,
  }) {
    final since = _upSince.remove(side);
    final lastWrite = _lastWrite.remove(side);
    if (since == null) return null;
    final drop = LinkDrop(
      side: side,
      connectedAt: since,
      droppedAt: at ?? DateTime.now(),
      lastWriteAt: lastWrite,
      reasonCode: reasonCode,
      reason: reason,
      intentional: intentional,
    );
    _drops.addLast(drop);
    while (_drops.length > capacity) {
      _drops.removeFirst();
    }
    debugPrint('LinkLog: $drop'
        '${drop.looksLikeThirtySecondCut ? ' — the thirty-second cut?' : ''}');
    if (persist) unawaited(_store(drop));
    return drop;
  }

  /// Drops the glasses or the radio caused, the app's own left out.
  Iterable<LinkDrop> get unintended => _drops.where((d) => !d.intentional);

  int get thirtySecondCuts =>
      _drops.where((d) => d.looksLikeThirtySecondCut).length;

  Map<String, dynamic> summary() => {
        'drops': unintended.length,
        'thirtySecondCuts': thirtySecondCuts,
        'byApp': _drops.length - unintended.length,
        'log': [for (final drop in _drops) drop.toJson()],
      };

  /// Replaces what is held with what is stored: every drop recorded by
  /// earlier runs and by the other isolate, this one's included.
  Future<void> load() async {
    try {
      final stored = await _stored(reload: true);
      _drops
        ..clear()
        ..addAll(stored);
    } catch (e) {
      debugPrint('LinkLog: could not read the stored drops: $e');
    }
  }

  /// Appends one drop to the stored log, so a drop seen by the background
  /// service shows in the report the interface builds.
  Future<void> _store(LinkDrop drop) async {
    try {
      final stored = await _stored(reload: true)
        ..add(drop);
      final kept = stored.skip(stored.length - capacity < 0
          ? 0
          : stored.length - capacity);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(
        _key,
        [for (final d in kept) jsonEncode(d.toJson())],
      );
    } catch (e) {
      debugPrint('LinkLog: could not store the drop: $e');
    }
  }

  Future<List<LinkDrop>> _stored({required bool reload}) async {
    final prefs = await SharedPreferences.getInstance();
    if (reload) await prefs.reload();
    return [
      for (final line in prefs.getStringList(_key) ?? const <String>[])
        LinkDrop.fromJson(jsonDecode(line) as Map<String, dynamic>),
    ].nonNulls.toList();
  }

  @visibleForTesting
  void reset() {
    _upSince.clear();
    _lastWrite.clear();
    _drops.clear();
  }
}
