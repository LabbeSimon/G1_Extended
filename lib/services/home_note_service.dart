import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/note_slots.dart';
import 'package:g1_extended/models/home_note.dart';
import 'package:g1_extended/services/dashboard_controller.dart';
import 'package:g1_extended/services/ha_live_states.dart';
import 'package:g1_extended/services/home_assistant_service.dart';

/// Where the Home Assistant note goes, and what it says.
typedef HomeNotePlacement = ({int slot, SlotContent content});

/// A few values of the house, kept up to date in one dashboard note.
///
/// Runs wherever the glasses are held — the background service when it is
/// there, the app otherwise — and only while they are connected: nothing is
/// asked of Home Assistant for a lens nobody is wearing. Every minute it
/// looks whether a read is due (the wearer's interval), reads the chosen
/// entities, and asks for the note to be written only when what it would
/// show has changed. With live updates on, a WebSocket subscription
/// replaces the reads while it holds, and the interval is the fallback.
///
/// The last values are kept in the preferences, so both isolates draw the
/// same note (the home screen's lens mirror included), and so a reconnection
/// shows the last values at once rather than nothing. A failed read keeps
/// them; once they are older than the config's staleAfter, the note's title
/// carries the time they were read.
class HomeNoteService {
  HomeNoteService._internal();
  static final HomeNoteService singleton = HomeNoteService._internal();
  factory HomeNoteService() => singleton;

  static const String configKey = 'home_assistant_note';
  static const String statesKey = 'home_assistant_note_states';
  static const String readAtKey = 'home_assistant_note_read_at';
  static const String logKey = 'home_assistant_note_log';

  /// The entities of the old one-note-per-entity cards, carried over once.
  static const String legacyEntitiesKey = 'home_assistant_lens_entities';

  /// Lines kept in the diagnostic log.
  static const int logLength = 30;

  /// Live changes that only move a number are written at most this often:
  /// a processor load changes every few seconds, and each write is a radio
  /// exchange with both temples. Anything else — a server going down, an
  /// alarm — goes at once.
  static const Duration liveSpacing = Duration(seconds: 30);

  HomeAssistantService get _ha => HomeAssistantService.singleton;

  Future<SharedPreferences> _prefs({bool fresh = true}) async {
    final prefs = await SharedPreferences.getInstance();
    if (fresh) {
      try {
        // Chosen in the app's screens, read in the background service:
        // another isolate, with its own copy of the preferences.
        await prefs.reload();
      } catch (_) {}
    }
    return prefs;
  }

  // ---------------------------------------------------------------- config

  Future<HomeNoteConfig> config() async => _configFrom(await _prefs());

  HomeNoteConfig _configFrom(SharedPreferences prefs) {
    final raw = prefs.getString(configKey);
    if (raw != null) {
      try {
        return HomeNoteConfig.fromJson(jsonDecode(raw));
      } catch (_) {
        return const HomeNoteConfig();
      }
    }

    // The cards this replaces showed one entity per note. Their entities
    // become the first lines of the note, under their own names.
    final legacy = prefs.getStringList(legacyEntitiesKey);
    if (legacy == null || legacy.isEmpty) return const HomeNoteConfig();
    return HomeNoteConfig(
      enabled: true,
      items: [
        for (final id in legacy.take(HomeNoteConfig.maxItems))
          HomeNoteItem(entityId: id, label: id.split('.').last),
      ],
    );
  }

  Future<void> save(HomeNoteConfig config) async {
    final prefs = await _prefs(fresh: false);
    await prefs.setString(configKey, jsonEncode(config.toJson()));
    await prefs.remove(legacyEntitiesKey);
    // The next tick reads at once rather than at the end of an interval
    // that may have just been shortened.
    _lastAttempt = null;
  }

  // ---------------------------------------------------------------- states

  Map<String, HaEntity?> _statesFrom(SharedPreferences prefs) {
    final raw = prefs.getString(statesKey);
    if (raw == null) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return {
        for (final entry in decoded.entries)
          if (entry.key is String)
            entry.key as String: HaEntity.fromMap(entry.value),
      };
    } catch (_) {
      return {};
    }
  }

  Future<void> _storeStates(
    SharedPreferences prefs,
    Map<String, HaEntity?> states, {
    DateTime? readAt,
  }) async {
    await prefs.setString(
      statesKey,
      jsonEncode({
        for (final entry in states.entries) entry.key: entry.value?.toMap(),
      }),
    );
    if (readAt != null) {
      await prefs.setString(readAtKey, readAt.toIso8601String());
    }
  }

  DateTime? _readAtFrom(SharedPreferences prefs) {
    final raw = prefs.getString(readAtKey);
    return raw == null ? null : DateTime.tryParse(raw);
  }

  /// The note as it would be written now, or null when there is none: Home
  /// Assistant off, the note off, nothing chosen.
  ///
  /// Slot 0 means the first slot free.
  Future<HomeNotePlacement?> placement({DateTime? now}) async {
    final prefs = await _prefs();
    if (!(prefs.getBool('home_assistant_enabled') ?? false)) return null;
    final config = _configFrom(prefs);
    if (!config.isActive) return null;

    final (mode, _) = await DashboardController().storedLayout();
    final content = HomeNoteFormat.render(
      config,
      _statesFrom(prefs),
      width: HomeNoteFormat.widthFor(mode),
      readAt: _readAtFrom(prefs),
      now: now,
      language: LensStrings.language,
    );
    return content == null ? null : (slot: config.slot, content: content);
  }

  /// The values last read, for the settings screen's preview.
  Future<Map<String, HaEntity?>> lastStates() async =>
      _statesFrom(await _prefs());

  Future<DateTime?> lastReadAt() async => _readAtFrom(await _prefs());

  // ---------------------------------------------------------------- reading

  DateTime? _lastAttempt;
  String? _lastError;

  /// Reads every chosen entity now. Returns whether Home Assistant answered.
  ///
  /// An entity Home Assistant does not know is shown as "—"; one that could
  /// not be read keeps its last value. The read time moves only when every
  /// entity was read, so a value that keeps failing ends up marked old.
  Future<bool> refresh({HomeNoteConfig? config}) async {
    final prefs = await _prefs();
    config ??= _configFrom(prefs);
    _lastAttempt = DateTime.now();
    if (!config.isActive) return false;

    final ids = {for (final item in config.items) item.entityId}.toList();
    final reads = await Future.wait(ids.map(_ha.read));

    final states = _statesFrom(prefs);
    states.removeWhere((id, _) => !ids.contains(id));
    var answered = 0;
    String? error;
    for (var i = 0; i < ids.length; i++) {
      final read = reads[i];
      if (read.error != null) {
        error ??= read.error;
        continue;
      }
      states[ids[i]] = read.entity;
      answered++;
    }

    if (answered == 0) {
      await _failed('read', error ?? 'no answer');
      return false;
    }

    await _storeStates(
      prefs,
      states,
      readAt: answered == ids.length ? DateTime.now() : null,
    );
    if (error != null) {
      await _failed('read', '$error for ${ids.length - answered} of '
          '${ids.length}');
    } else {
      await _recovered('read');
    }
    return true;
  }

  Future<void> _failed(String what, String reason) async {
    final line = '$what: $reason';
    debugPrint('HomeNoteService: $line');
    // Once per kind of failure, not once a minute while the house is away.
    if (_lastError == line) return;
    _lastError = line;
    await log(line);
  }

  Future<void> _recovered(String what) async {
    if (_lastError == null) return;
    _lastError = null;
    await log('$what: ok again');
  }

  /// Adds a line to the log the diagnostic report carries. Errors are said
  /// briefly — "HTTP 401", "timeout" — never with the address or the token.
  Future<void> log(String line) async {
    try {
      final prefs = await _prefs(fresh: false);
      final lines = [
        ...?prefs.getStringList(logKey),
        '${DateTime.now().toIso8601String()} $line',
      ];
      await prefs.setStringList(
        logKey,
        lines.sublist(lines.length > logLength ? lines.length - logLength : 0),
      );
    } catch (e) {
      debugPrint('HomeNoteService: log not kept: $e');
    }
  }

  /// What the diagnostic report says about the note: the settings, the time
  /// of the last good read, and the log. No entity values.
  Future<Map<String, Object?>> report() async {
    final prefs = await _prefs();
    final config = _configFrom(prefs);
    return {
      'enabled': config.enabled,
      'entities': config.items.length,
      'slot': config.slot,
      'intervalMinutes': config.intervalMinutes,
      'live': config.live,
      'readAt': _readAtFrom(prefs)?.toIso8601String(),
      'log': prefs.getStringList(logKey) ?? const [],
    };
  }

  // ---------------------------------------------------------------- running

  Timer? _timer;
  bool Function()? _isConnected;
  Future<void> Function()? _write;
  bool _ticking = false;
  HomeNotePlacement? _lastWritten;
  bool _wroteOnce = false;

  /// Starts the minute tick. [isConnected] says whether this isolate holds
  /// the glasses; [write] rewrites the note slots (which only sends the
  /// slots that changed).
  void start({
    required bool Function() isConnected,
    required Future<void> Function() write,
  }) {
    _isConnected = isConnected;
    _write = write;
    _timer ??= Timer.periodic(const Duration(minutes: 1), (_) => tick());
  }

  /// Looks whether anything is due. Called every minute, and when the
  /// glasses connect.
  Future<void> tick({DateTime? now}) async {
    if (_ticking) return;
    _ticking = true;
    try {
      final at = now ?? DateTime.now();
      final config = await this.config();
      final wanted = config.isActive &&
          await _ha.isEnabled() &&
          (_isConnected?.call() ?? false);
      if (!wanted) {
        _closeLive();
        return;
      }

      if (config.live) {
        await _ensureLive(config, at);
      } else {
        _closeLive();
      }

      if (_live?.isOpen == true) {
        // Nothing to read: the socket says what changes. The values are
        // as fresh as the connection, so the read time follows it.
        final prefs = await _prefs(fresh: false);
        final readAt = _readAtFrom(prefs);
        if (readAt == null || at.difference(readAt).inMinutes >= 1) {
          await prefs.setString(readAtKey, at.toIso8601String());
        }
      } else if (_lastAttempt == null ||
          at.difference(_lastAttempt!) >= config.interval) {
        await refresh(config: config);
      }

      await _writeIfChanged();
    } catch (e) {
      debugPrint('HomeNoteService: tick failed: $e');
    } finally {
      _ticking = false;
    }
  }

  /// Asks for the slots to be written when the note is not what was last
  /// asked for. The slot writer itself skips slots that have not changed;
  /// this spares it building the whole plan every minute for nothing.
  Future<void> _writeIfChanged() async {
    final next = await placement();
    if (_wroteOnce && next == _lastWritten) return;
    _wroteOnce = true;
    _lastWritten = next;
    _lastLiveWrite = DateTime.now();
    await _write?.call();
  }

  /// Forgets what was last written: the next tick writes the note again
  /// (a new link to the glasses).
  void connected() {
    _wroteOnce = false;
    unawaited(Future.delayed(const Duration(seconds: 5), tick));
  }

  // ---------------------------------------------------------------- live

  HaLiveStates? _live;
  List<String> _liveIds = const [];
  DateTime? _liveRetryAt;
  DateTime? _lastLiveWrite;
  Timer? _pendingWrite;

  Future<void> _ensureLive(HomeNoteConfig config, DateTime now) async {
    final ids = {for (final item in config.items) item.entityId}.toList();
    if (_live?.isOpen == true && listEquals(ids, _liveIds)) return;
    _closeLive();
    if (_liveRetryAt != null && now.isBefore(_liveRetryAt!)) return;

    final uri = HaLiveStates.endpoint(await _ha.baseUrl());
    final token = await _ha.token();
    if (uri == null || token == null || token.isEmpty) return;

    final live = HaLiveStates(
      uri: uri,
      token: token,
      entityIds: ids,
      onStates: _onLiveStates,
      onClosed: (reason) {
        // Read on the interval meanwhile; the socket is tried again in two
        // minutes, not in a loop.
        _liveRetryAt = DateTime.now().add(const Duration(minutes: 2));
        unawaited(_failed('live', reason));
      },
    );
    try {
      await live.open();
      _live = live;
      _liveIds = ids;
      _liveRetryAt = null;
      await _recovered('live');
      await log('live: subscribed to ${ids.length} entities');
    } catch (e) {
      _liveRetryAt = now.add(const Duration(minutes: 2));
      debugPrint('HomeNoteService: live updates not opened: $e');
    }
  }

  void _closeLive() {
    _pendingWrite?.cancel();
    _pendingWrite = null;
    final live = _live;
    _live = null;
    _liveIds = const [];
    if (live?.isOpen == true) live!.close();
  }

  Future<void> _onLiveStates(Map<String, HaEntity> live) async {
    try {
      final prefs = await _prefs(fresh: false);
      final before = _statesFrom(prefs);
      final states = {...before};
      for (final id in _liveIds) {
        states[id] = live[id];
      }
      await _storeStates(prefs, states, readAt: DateTime.now());

      final urgent = HomeNoteService.urgentChange(before, states);
      final last = _lastLiveWrite;
      final wait = last == null
          ? Duration.zero
          : liveSpacing - DateTime.now().difference(last);
      if (urgent || wait <= Duration.zero) {
        _pendingWrite?.cancel();
        _pendingWrite = null;
        await _writeIfChanged();
      } else {
        _pendingWrite ??= Timer(wait, () {
          _pendingWrite = null;
          unawaited(_writeIfChanged());
        });
      }
    } catch (e) {
      debugPrint('HomeNoteService: live change not applied: $e');
    }
  }

  /// Whether going from [before] to [after] changes anything but a number:
  /// a state appearing or disappearing, on/off, an alarm. Those are written
  /// at once; numbers wait for [liveSpacing].
  @visibleForTesting
  static bool urgentChange(
    Map<String, HaEntity?> before,
    Map<String, HaEntity?> after,
  ) {
    for (final entry in after.entries) {
      final old = before[entry.key]?.state;
      final now = entry.value?.state;
      if (old == now) continue;
      if (old == null || now == null) return true;
      if (double.tryParse(old) == null || double.tryParse(now) == null) {
        return true;
      }
    }
    return false;
  }

  /// Stops everything, for tests.
  @visibleForTesting
  void reset() {
    _timer?.cancel();
    _timer = null;
    _closeLive();
    _liveRetryAt = null;
    _lastAttempt = null;
    _lastError = null;
    _lastWritten = null;
    _wroteOnce = false;
    _lastLiveWrite = null;
    _isConnected = null;
    _write = null;
  }
}
