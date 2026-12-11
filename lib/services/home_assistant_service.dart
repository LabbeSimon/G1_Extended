import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/services/vosk_model_manager.dart';

/// One thing Home Assistant knows about.
class HaEntity {
  final String entityId;
  final String state;
  final String friendlyName;
  final String? unit;

  /// What kind of thing it measures or reports, as Home Assistant says:
  /// `temperature`, `connectivity`, `problem`, `timestamp`… Null when the
  /// entity has none.
  final String? deviceClass;

  const HaEntity({
    required this.entityId,
    required this.state,
    required this.friendlyName,
    this.unit,
    this.deviceClass,
  });

  /// The domain part: `light`, `sensor`, `climate`…
  String get domain => entityId.split('.').first;

  /// What the lens should show: the value and its unit, nothing else.
  String get display => unit == null || unit!.isEmpty ? state : '$state$unit';

  static HaEntity? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['entity_id'];
    if (id is! String || !id.contains('.')) return null;

    final attributes = raw['attributes'];
    final name = attributes is Map ? attributes['friendly_name'] : null;
    final unit = attributes is Map ? attributes['unit_of_measurement'] : null;
    final deviceClass = attributes is Map ? attributes['device_class'] : null;

    return HaEntity(
      entityId: id,
      state: raw['state'] as String? ?? 'unknown',
      friendlyName: name is String && name.isNotEmpty ? name : id,
      unit: unit is String ? unit : null,
      deviceClass: deviceClass is String ? deviceClass : null,
    );
  }

  /// The same entity with some of its fields replaced, for the changes the
  /// WebSocket API sends one field at a time.
  HaEntity copyWith({
    String? state,
    String? friendlyName,
    String? unit,
    String? deviceClass,
  }) =>
      HaEntity(
        entityId: entityId,
        state: state ?? this.state,
        friendlyName: friendlyName ?? this.friendlyName,
        unit: unit ?? this.unit,
        deviceClass: deviceClass ?? this.deviceClass,
      );

  /// What is kept between two reads, in the shape [fromMap] reads back.
  Map<String, Object?> toMap() => {
        'entity_id': entityId,
        'state': state,
        'attributes': {
          'friendly_name': friendlyName,
          if (unit != null) 'unit_of_measurement': unit,
          if (deviceClass != null) 'device_class': deviceClass,
        },
      };

  @override
  bool operator ==(Object other) =>
      other is HaEntity &&
      other.entityId == entityId &&
      other.state == state &&
      other.friendlyName == friendlyName &&
      other.unit == unit &&
      other.deviceClass == deviceClass;

  @override
  int get hashCode =>
      Object.hash(entityId, state, friendlyName, unit, deviceClass);
}

/// One entity read, or why it could not be: the dashboard note keeps the
/// last value on a failed read and shows "—" for an entity that is gone,
/// so the two must not look alike.
class HaRead {
  const HaRead.found(HaEntity this.entity) : error = null, missing = false;
  const HaRead.missing() : entity = null, error = null, missing = true;
  const HaRead.failed(String this.error) : entity = null, missing = false;

  final HaEntity? entity;

  /// Home Assistant answered that there is no such entity (404).
  final bool missing;

  /// Why the read failed, said briefly for the diagnostic log: "HTTP 401",
  /// "timeout", "unreachable". Never the address or the token.
  final String? error;
}

/// What came back, said plainly.
sealed class HaResult {
  const HaResult();
}

class HaOk extends HaResult {
  final String text;

  /// The thread Home Assistant opened or continued; passing it back with
  /// the next sentence keeps the agent's context.
  final String? conversationId;

  /// Whether the agent expects a reply — it asked something. Null when
  /// Home Assistant does not say (versions before 2025.4).
  final bool? continueConversation;

  const HaOk(this.text, {this.conversationId, this.continueConversation});
}

class HaFailure extends HaResult {
  final String reason;
  const HaFailure(this.reason);
}

/// Talks to a Home Assistant instance over its REST API.
///
/// Deliberately separate from [AssistantService]. That one speaks the
/// OpenAI chat shape and is about *asking a model something*; this one is
/// about a house — reading what a sensor says and telling a light to turn
/// off. The two can be pointed at the same Home Assistant and do different
/// jobs there, and conflating them would make it impossible to have an
/// assistant configured without also exposing the house, or the reverse.
///
/// Everything here is opt-in and off by default. What it shows on the lens
/// is HomeNoteService's: one dashboard note, refreshed on the wearer's
/// schedule while the glasses are connected.
class HomeAssistantService {
  HomeAssistantService._internal();
  static final HomeAssistantService singleton = HomeAssistantService._internal();
  factory HomeAssistantService() => singleton;

  static const _enabledKey = 'home_assistant_enabled';
  static const _baseUrlKey = 'home_assistant_base_url';
  static const _tokenKey = 'home_assistant_token';

  /// A lens line has no room for a paragraph.
  static const int maxSpokenLength = 220;

  static const Duration timeout = Duration(seconds: 15);

  /// Overridable so tests need no network.
  @visibleForTesting
  static http.Client Function()? clientFactory;

  http.Client get _client => (clientFactory ?? http.Client.new)();

  static const _secure = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  Future<bool> isEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_enabledKey) ?? false;
  }

  Future<void> setEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, enabled);
  }

  Future<String> baseUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_baseUrlKey) ?? '';
  }

  Future<void> setBaseUrl(String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_baseUrlKey, value.trim());
  }

  /// The long-lived access token, in the keystore rather than beside the
  /// brightness setting: it opens the whole house.
  Future<String?> token() async {
    try {
      return await _secure.read(key: _tokenKey);
    } catch (e) {
      debugPrint('HomeAssistantService: could not read the token: $e');
      return null;
    }
  }

  Future<void> setToken(String? value) async {
    try {
      if (value == null || value.trim().isEmpty) {
        await _secure.delete(key: _tokenKey);
      } else {
        await _secure.write(key: _tokenKey, value: value.trim());
      }
    } catch (e) {
      debugPrint('HomeAssistantService: could not store the token: $e');
    }
  }

  Future<bool> isConfigured() async {
    if (!await isEnabled()) return false;
    if (endpointFor(await baseUrl(), '/api/') == null) return false;
    final key = await token();
    return key != null && key.isNotEmpty;
  }

  /// Builds an absolute URL for a Home Assistant path.
  ///
  /// Tolerant about what someone types: a bare host, a trailing slash, or
  /// a full URL all resolve to the same place. Returns null when there is
  /// nothing usable, so callers can refuse rather than guess.
  static Uri? endpointFor(String base, String path) {
    var text = base.trim();
    if (text.isEmpty) return null;

    if (!text.contains('://')) text = 'http://$text';
    while (text.endsWith('/')) {
      text = text.substring(0, text.length - 1);
    }

    // Someone who pasted the address bar of their dashboard.
    for (final suffix in const ['/lovelace', '/config', '/api']) {
      if (text.endsWith(suffix)) {
        text = text.substring(0, text.length - suffix.length);
      }
    }

    final uri = Uri.tryParse('$text$path');
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    return uri;
  }

  Future<Map<String, String>> _headers() async => {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer ${await token() ?? ''}',
      };

  /// Checks the address and the token together, because a person getting
  /// this working needs to know which of the two is wrong.
  Future<HaResult> ping() async {
    final url = endpointFor(await baseUrl(), '/api/');
    if (url == null) return const HaFailure('That address is not usable.');

    final key = await token();
    if (key == null || key.isEmpty) {
      return const HaFailure('No access token yet.');
    }

    final client = _client;
    try {
      final response =
          await client.get(url, headers: await _headers()).timeout(timeout);

      return switch (response.statusCode) {
        200 => const HaOk('Home Assistant answered.'),
        401 => const HaFailure('The token was refused. Make a new long-lived '
            'access token in your Home Assistant profile.'),
        404 => const HaFailure('Reached the server, but not the API. Check '
            'the address ends at the base of Home Assistant.'),
        _ => HaFailure('Home Assistant answered ${response.statusCode}.'),
      };
    } on TimeoutException {
      return const HaFailure('No answer within 15 seconds.');
    } catch (e) {
      debugPrint('HomeAssistantService: ping failed: $e');
      return const HaFailure('Could not reach that address.');
    } finally {
      client.close();
    }
  }

  /// Puts a sentence to Home Assistant's own conversation agent.
  ///
  /// This is the path that makes the glasses speak to the house: whatever
  /// agent is configured over there — the built-in one, or a model — is
  /// what answers, so the phone needs no intent parsing of its own.
  ///
  /// [agentId] picks one of Home Assistant's conversation agents — its own,
  /// or a model added to it — by entity id; without one, Home Assistant's
  /// default answers.
  ///
  /// A failure is said on the lens, so it is written in the lens language
  /// ([LensText]); [ping]'s stay in English, for the settings screen.
  Future<HaResult> converse(
    String sentence, {
    String? agentId,
    String? conversationId,
  }) async {
    final trimmed = sentence.trim();
    if (trimmed.isEmpty) return HaFailure(LensText.houseNothingToSay.text);

    final url = endpointFor(await baseUrl(), '/api/conversation/process');
    if (url == null) return HaFailure(LensText.houseAddressUnusable.text);

    final client = _client;
    try {
      final response = await client
          .post(
            url,
            headers: await _headers(),
            // The language it was dictated in, not English: Home
            // Assistant's own agent matches a sentence against that
            // language's intents, and French read as English is simply not
            // understood.
            body: jsonEncode({
              'text': trimmed,
              'language': await _language(),
              if (agentId != null && agentId.isNotEmpty) 'agent_id': agentId,
              if (conversationId != null) 'conversation_id': conversationId,
            }),
          )
          .timeout(timeout);

      if (response.statusCode == 401) {
        return HaFailure(LensText.houseTokenRefused.text);
      }
      if (response.statusCode != 200) {
        return HaFailure(
            LensText.houseStatus.fill({'status': response.statusCode}));
      }

      final spoken = speechFrom(response.body);
      if (spoken == null || spoken.isEmpty) {
        return HaFailure(LensText.houseSaidNothing.text);
      }
      return HaOk(
        spoken,
        conversationId: conversationIdFrom(response.body),
        continueConversation: continueConversationFrom(response.body),
      );
    } on TimeoutException {
      return HaFailure(LensText.houseTimedOut.text);
    } catch (e) {
      debugPrint('HomeAssistantService: converse failed: $e');
      return HaFailure(LensText.houseUnreachable.text);
    } finally {
      client.close();
    }
  }

  /// The language dictation is set to, as Home Assistant wants it: `fr`,
  /// `en`.
  Future<String> _language() async =>
      (await VoskModelManager.chosen()).language;

  /// The conversation agents Home Assistant offers — its own, and any model
  /// added to it — for the assistant screen's picker.
  Future<List<HaEntity>> conversationAgents() async =>
      (await states()).where((e) => e.domain == 'conversation').toList();

  /// The thread id of a conversation response, null when there is none.
  @visibleForTesting
  static String? conversationIdFrom(String body) {
    try {
      final decoded = jsonDecode(body);
      final id = decoded is Map ? decoded['conversation_id'] : null;
      return id is String && id.isNotEmpty ? id : null;
    } catch (_) {
      return null;
    }
  }

  /// Whether the agent is waiting for a reply, null when the response does
  /// not say.
  @visibleForTesting
  static bool? continueConversationFrom(String body) {
    try {
      final decoded = jsonDecode(body);
      final flag = decoded is Map ? decoded['continue_conversation'] : null;
      return flag is bool ? flag : null;
    } catch (_) {
      return null;
    }
  }

  /// Digs the spoken reply out of a conversation response.
  ///
  /// The shape is nested deeply enough that reading it inline at the call
  /// site would hide a mistake; every level is checked rather than cast.
  ///
  /// Whole, not shortened: a confirmation comes last ("…5 lights on. Turn
  /// them all off?"), and cut here it reached the assistant without the
  /// question it was asking. Whoever shows the text fits it to the lens.
  @visibleForTesting
  static String? speechFrom(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is! Map) return null;

      final response = decoded['response'];
      if (response is! Map) return null;

      final speech = response['speech'];
      if (speech is! Map) return null;

      final plain = speech['plain'];
      if (plain is! Map) return null;

      final text = plain['speech'];
      if (text is! String) return null;

      return text.replaceAll(RegExp(r'\s+'), ' ').trim();
    } catch (e) {
      debugPrint('HomeAssistantService: unreadable answer: $e');
      return null;
    }
  }

  /// Trims an answer to something a lens line can hold.
  ///
  /// Cut on a sentence boundary when there is one near the end, so the
  /// wearer reads a finished thought rather than half a clause.
  static String shorten(String text) {
    final collapsed = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (collapsed.length <= maxSpokenLength) return collapsed;

    final clipped = collapsed.substring(0, maxSpokenLength);
    final stop = clipped.lastIndexOf(RegExp(r'[.!?]'));
    if (stop > maxSpokenLength ~/ 2) return clipped.substring(0, stop + 1);
    return '${clipped.trimRight()}…';
  }

  /// Everything Home Assistant will tell us about, for the picker.
  Future<List<HaEntity>> states() async {
    final url = endpointFor(await baseUrl(), '/api/states');
    if (url == null) return const [];

    final client = _client;
    try {
      final response =
          await client.get(url, headers: await _headers()).timeout(timeout);
      if (response.statusCode != 200) {
        debugPrint('HomeAssistantService: states gave ${response.statusCode}');
        return const [];
      }

      final decoded = jsonDecode(response.body);
      if (decoded is! List) return const [];

      final entities = <HaEntity>[];
      for (final raw in decoded) {
        final entity = HaEntity.fromMap(raw);
        if (entity != null) entities.add(entity);
      }

      entities.sort((a, b) => a.friendlyName
          .toLowerCase()
          .compareTo(b.friendlyName.toLowerCase()));
      return entities;
    } on TimeoutException {
      debugPrint('HomeAssistantService: states timed out');
      return const [];
    } catch (e) {
      debugPrint('HomeAssistantService: states failed: $e');
      return const [];
    } finally {
      client.close();
    }
  }

  /// Reads one entity, saying why when it cannot.
  Future<HaRead> read(String entityId) async {
    final url = endpointFor(await baseUrl(), '/api/states/$entityId');
    if (url == null) return const HaRead.failed('no address');

    final client = _client;
    try {
      final response =
          await client.get(url, headers: await _headers()).timeout(timeout);
      if (response.statusCode == 404) return const HaRead.missing();
      if (response.statusCode != 200) {
        return HaRead.failed('HTTP ${response.statusCode}');
      }
      final entity = HaEntity.fromMap(jsonDecode(response.body));
      return entity == null
          ? const HaRead.failed('unreadable answer')
          : HaRead.found(entity);
    } on TimeoutException {
      return const HaRead.failed('timeout');
    } on FormatException {
      return const HaRead.failed('unreadable answer');
    } catch (e) {
      debugPrint('HomeAssistantService: could not read $entityId: $e');
      return const HaRead.failed('unreachable');
    } finally {
      client.close();
    }
  }
}
