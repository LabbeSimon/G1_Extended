import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:mutex/mutex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/feedback.dart';
import 'package:g1_extended/services/glasses_settings_service.dart';
import 'package:g1_extended/services/proof_of_work.dart';

/// What happened to a message on one attempt.
enum FeedbackSendResult {
  /// The server has it. Gone from the phone.
  sent,

  /// Not sent this time (offline, server busy, rate limit). Still on the
  /// phone, retried later.
  queued,

  /// The server refused the message itself. Still on the phone, marked, so
  /// the user can copy the text or delete it: never dropped silently.
  rejected,
}

/// A message waiting on the phone.
class OutboxEntry {
  const OutboxEntry({
    required this.payload,
    this.attempts = 0,
    this.lastAttempt,
    this.rejected = false,
  });

  final FeedbackPayload payload;
  final int attempts;
  final DateTime? lastAttempt;
  final bool rejected;

  OutboxEntry attempted(FeedbackSendResult result, DateTime at) => OutboxEntry(
        payload: payload,
        attempts: attempts + 1,
        lastAttempt: at,
        rejected: result == FeedbackSendResult.rejected,
      );

  Map<String, dynamic> toJson() => {
        'payload': payload.toJson(),
        'attempts': attempts,
        if (lastAttempt != null)
          'lastAttempt': lastAttempt!.millisecondsSinceEpoch,
        'rejected': rejected,
      };

  static OutboxEntry? tryParse(Object? json) {
    try {
      final map = Map<String, dynamic>.from(json as Map);
      final last = map['lastAttempt'];
      return OutboxEntry(
        payload: FeedbackPayload.fromJson(
            Map<String, dynamic>.from(map['payload'] as Map)),
        attempts: map['attempts'] as int? ?? 0,
        lastAttempt:
            last is int ? DateTime.fromMillisecondsSinceEpoch(last) : null,
        rejected: map['rejected'] == true,
      );
    } catch (e) {
      debugPrint('FeedbackOutbox: unreadable entry skipped: $e');
      return null;
    }
  }
}

class FeedbackOutboxFull implements Exception {
  const FeedbackOutboxFull();
  @override
  String toString() => 'Too many messages are already waiting to be sent.';
}

/// Feedback goes through here: kept on the phone first, then sent.
///
/// A message is written to local storage before any network request, and
/// only removed once the server has acknowledged it. Offline, server down,
/// rate-limited: it waits, and is retried when the app opens (at most once
/// an hour) or when the user presses retry. If the server refuses the
/// message itself, it stays too, marked, for the user to copy or delete.
///
/// Each attempt first fetches a proof-of-work puzzle and spends about a
/// second solving it on a background isolate. The puzzle carries nothing
/// about the phone and its answer is never stored.
class FeedbackOutbox {
  FeedbackOutbox._internal();
  static final FeedbackOutbox singleton = FeedbackOutbox._internal();
  factory FeedbackOutbox() => singleton;

  static const String endpoint = 'https://simonlabbe.fr/g1/feedback';
  static const String challengeEndpoint = '$endpoint/challenge';

  /// Deliberately without the app version: that only goes in the body, and
  /// only when the user ticks the box.
  static const String userAgent = 'G1Extended-feedback';

  static const String _lastFlushKey = 'feedback_outbox_last_flush';

  /// Where the waiting messages are kept: a file of their own, out of
  /// Android's automatic backup (see [OutboxFile]).
  @visibleForTesting
  static OutboxStorage storage = OutboxFile();

  static const int capacity = 20;
  static const Duration retryInterval = Duration(hours: 1);

  /// Past this many failed attempts, stop retrying on our own; the message
  /// stays listed with a manual retry.
  static const int maxAutoAttempts = 24;
  static const Duration timeout = Duration(seconds: 20);

  @visibleForTesting
  static http.Client Function() clientFactory = http.Client.new;

  @visibleForTesting
  static Future<int> Function(String challenge, int difficulty) solver =
      ProofOfWork.solveInBackground;

  final Mutex _lock = Mutex();

  /// How many messages are waiting, for the screens that show it.
  final ValueNotifier<int> waiting = ValueNotifier<int>(0);

  Future<List<OutboxEntry>> entries() async {
    final raw = await storage.read();
    if (raw == null) return [];
    try {
      final list = jsonDecode(raw) as List;
      final parsed = list.map(OutboxEntry.tryParse).whereType<OutboxEntry>();
      return parsed.toList();
    } catch (e) {
      debugPrint('FeedbackOutbox: unreadable outbox: $e');
      return [];
    }
  }

  Future<void> _save(List<OutboxEntry> list) async {
    await storage.write(jsonEncode([for (final e in list) e.toJson()]));
    waiting.value = list.length;
  }

  /// Refreshes [waiting] from storage.
  Future<int> count() async {
    final n = (await entries()).length;
    waiting.value = n;
    return n;
  }

  /// Stores a message on the phone. Throws [FeedbackOutboxFull] when
  /// [capacity] messages are already waiting.
  Future<void> enqueue(FeedbackPayload payload) => _lock.protect(() async {
        final list = await entries();
        if (list.any((e) => e.payload.id == payload.id)) return;
        if (list.length >= capacity) throw const FeedbackOutboxFull();
        await _save([...list, OutboxEntry(payload: payload)]);
      });

  Future<void> remove(String id) => _lock.protect(() async {
        final list = await entries();
        await _save(list.where((e) => e.payload.id != id).toList());
      });

  /// Stores the message, then tries to send it straight away.
  ///
  /// [onQueued] runs as soon as the message is stored, before any network:
  /// from then on it is safe, and the form that wrote it can forget it even
  /// if the send takes a while or the form is closed in the meantime.
  Future<FeedbackSendResult> submit(
    FeedbackPayload payload, {
    FutureOr<void> Function()? onQueued,
  }) async {
    await enqueue(payload);
    try {
      await onQueued?.call();
    } catch (e) {
      debugPrint('FeedbackOutbox: onQueued failed: $e');
    }
    return _lock.protect(() => _attempt(payload.id));
  }

  /// Tries every waiting message, [rejected] ones included only when
  /// [includeRejected] is set (a manual retry). Stops at the first one that
  /// cannot go out: if the network is down, it is down for all of them.
  ///
  /// With [auto], the quiet retry, a message that has already failed
  /// [maxAutoAttempts] times is skipped: it waits for a manual retry, even
  /// when another message is due.
  Future<({int sent, int left})> flush({
    bool includeRejected = false,
    bool auto = false,
  }) =>
      _lock.protect(() async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt(
            _lastFlushKey, DateTime.now().millisecondsSinceEpoch);

        var sent = 0;
        for (final entry in await entries()) {
          if (entry.rejected && !includeRejected) continue;
          if (auto && entry.attempts >= maxAutoAttempts) continue;
          final result = await _attempt(entry.payload.id);
          if (result == FeedbackSendResult.sent) sent++;
          if (result == FeedbackSendResult.queued) break;
        }
        return (sent: sent, left: (await entries()).length);
      });

  /// The quiet retry, when the app opens: only if something is waiting,
  /// only once per [retryInterval], and never for a message the server
  /// refused or that has already failed [maxAutoAttempts] times.
  Future<void> flushIfDue({DateTime? now}) async {
    final list = await entries();
    waiting.value = list.length;
    if (!list.any((e) => !e.rejected && e.attempts < maxAutoAttempts)) return;

    final prefs = await SharedPreferences.getInstance();
    final last = prefs.getInt(_lastFlushKey);
    final at = now ?? DateTime.now();
    if (last != null &&
        at.difference(DateTime.fromMillisecondsSinceEpoch(last)) <
            retryInterval) {
      return;
    }
    await flush(auto: true);
  }

  /// One attempt for the entry [id]; updates or removes it. Lock held.
  Future<FeedbackSendResult> _attempt(String id) async {
    final list = await entries();
    final index = list.indexWhere((e) => e.payload.id == id);
    if (index < 0) return FeedbackSendResult.sent;

    final result = await _send(list[index].payload);

    final fresh = await entries();
    final at = fresh.indexWhere((e) => e.payload.id == id);
    if (at >= 0) {
      if (result == FeedbackSendResult.sent) {
        fresh.removeAt(at);
      } else {
        fresh[at] = fresh[at].attempted(result, DateTime.now());
      }
      await _save(fresh);
    }
    return result;
  }

  Future<FeedbackSendResult> _send(FeedbackPayload payload) async {
    final client = clientFactory();
    try {
      // A 403 means the puzzle went stale or was spent: one fresh try.
      for (var round = 0; round < 2; round++) {
        final challenge = await _challenge(client);
        if (challenge == null) return FeedbackSendResult.queued;

        final nonce = await solver(challenge.challenge, challenge.difficulty);
        final response = await client
            .post(
              Uri.parse(endpoint),
              headers: const {
                'Content-Type': 'application/json; charset=utf-8',
                'User-Agent': userAgent,
              },
              body: payload.encodeWithProof(
                  challenge: challenge.challenge, nonce: nonce),
            )
            .timeout(timeout);

        if (response.statusCode == 403 && round == 0) continue;
        return classify(response.statusCode);
      }
      return FeedbackSendResult.queued;
    } on TimeoutException {
      return FeedbackSendResult.queued;
    } on SocketException {
      return FeedbackSendResult.queued;
    } on http.ClientException {
      return FeedbackSendResult.queued;
    } catch (e) {
      debugPrint('FeedbackOutbox: send failed: $e');
      return FeedbackSendResult.queued;
    } finally {
      client.close();
    }
  }

  Future<PowChallenge?> _challenge(http.Client client) async {
    final response = await client.get(
      Uri.parse(challengeEndpoint),
      headers: const {'User-Agent': userAgent},
    ).timeout(timeout);
    if (response.statusCode != 200) return null;
    final challenge = PowChallenge.tryParse(jsonDecode(response.body));
    if (challenge == null ||
        challenge.difficulty < 0 ||
        challenge.difficulty > ProofOfWork.maxDifficulty) {
      return null;
    }
    return challenge;
  }

  /// Which outcome an HTTP status means. Only the statuses that say "this
  /// message is wrong" are final; everything else is worth another try.
  static FeedbackSendResult classify(int status) {
    if (status >= 200 && status < 300) return FeedbackSendResult.sent;
    const refused = {400, 413, 415, 422};
    if (refused.contains(status)) return FeedbackSendResult.rejected;
    return FeedbackSendResult.queued;
  }
}

/// Where the outbox keeps its messages, as one JSON document.
abstract class OutboxStorage {
  /// The document, or null when nothing was ever stored.
  Future<String?> read();

  Future<void> write(String content);
}

/// The outbox as a file of its own, `files/feedback/outbox.json`, which
/// Android's automatic backup leaves out (backup_rules.xml and
/// data_extraction_rules.xml); the preferences still travel.
///
/// As a preference, it went into every daily backup with the settings: a
/// message sent since, restored on a new phone more than 30 days later,
/// once the server had forgotten its id, went out a second time.
class OutboxFile implements OutboxStorage {
  OutboxFile({Future<Directory> Function()? directory})
      : _directory = directory ?? _defaultDirectory;

  final Future<Directory> Function() _directory;

  static Future<Directory> _defaultDirectory() async =>
      Directory('${(await getApplicationSupportDirectory()).path}/feedback');

  /// Where earlier versions kept the outbox.
  static const String legacyKey = 'feedback_outbox_v1';

  Future<void>? _moved;

  Future<File> _file() async {
    final file = File('${(await _directory()).path}/outbox.json');
    // Once, and every concurrent reader waits for the same move.
    await (_moved ??= _moveFromPreferences(file));
    return file;
  }

  /// Moves an outbox an earlier version kept as a preference into the file.
  static Future<void> _moveFromPreferences(File file) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final legacy = prefs.getString(legacyKey);
      if (legacy == null) return;
      if (!await file.exists()) await _writeFile(file, legacy);
      await prefs.remove(legacyKey);
    } catch (e) {
      debugPrint('FeedbackOutbox: could not move the old outbox: $e');
    }
  }

  @override
  Future<String?> read() async {
    final file = await _file();
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  @override
  Future<void> write(String content) async => _writeFile(await _file(), content);

  /// Written aside, then renamed: a reader never sees half a file.
  static Future<void> _writeFile(File file, String content) async {
    await file.parent.create(recursive: true);
    final aside = File('${file.path}.tmp');
    await aside.writeAsString(content, flush: true);
    await aside.rename(file.path);
  }
}

/// What the user had typed, kept when they leave the form without sending.
class FeedbackDraft {
  const FeedbackDraft({
    this.id,
    this.type = FeedbackType.feature,
    this.message = '',
    this.rating,
    this.email = '',
  });

  /// The id the message will be sent under, chosen once per draft and
  /// kept with it. Sending the same draft again, after leaving the form
  /// mid-send and coming back, then reaches the outbox and the server under
  /// the same id, and both store it once.
  final String? id;
  final FeedbackType type;
  final String message;
  final int? rating;
  final String email;

  static const String _key = 'feedback_draft_v1';

  bool get isEmpty => message.trim().isEmpty && email.trim().isEmpty;

  static Future<FeedbackDraft> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return const FeedbackDraft();
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return FeedbackDraft(
        id: map['id'] as String?,
        type: FeedbackType.fromWire(map['type'] as String?),
        message: map['message'] as String? ?? '',
        rating: map['rating'] as int?,
        email: map['email'] as String? ?? '',
      );
    } catch (_) {
      return const FeedbackDraft();
    }
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    if (isEmpty) {
      await prefs.remove(_key);
      return;
    }
    await prefs.setString(
      _key,
      jsonEncode({
        if (id != null) 'id': id,
        'type': type.wire,
        'message': message,
        if (rating != null) 'rating': rating,
        'email': email,
      }),
    );
  }

  static Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
  }
}

/// The three technical lines the user may attach. Read when the form opens
/// so the preview shows the real values; sent only if the box is ticked.
Future<FeedbackTechInfo> collectFeedbackTechInfo() async {
  String? app;
  String? android;
  String? firmware;

  try {
    final info = await PackageInfo.fromPlatform();
    app = '${info.version} (${info.buildNumber})';
  } catch (e) {
    debugPrint('Feedback: no package info: $e');
  }

  try {
    if (Platform.isAndroid) {
      final device = await DeviceInfoPlugin().androidInfo;
      android =
          'Android ${device.version.release} (SDK ${device.version.sdkInt})';
    }
  } catch (e) {
    debugPrint('Feedback: no Android version: $e');
  }

  try {
    firmware = await GlassesSettingsService.singleton.cachedFirmwareVersion();
  } catch (e) {
    debugPrint('Feedback: no firmware version: $e');
  }

  return FeedbackTechInfo(app: app, android: android, firmware: firmware);
}
