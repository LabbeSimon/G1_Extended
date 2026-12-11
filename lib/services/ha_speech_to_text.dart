import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/services/home_assistant_service.dart';

/// Which recogniser turns the glasses' audio into text.
enum SpeechEngine {
  /// The offline Vosk model on the phone. Nothing leaves the phone.
  vosk,

  /// The speech-to-text engine of the user's own Home Assistant (Whisper,
  /// through Wyoming, for instance). Vosk takes over whenever it cannot
  /// answer.
  homeAssistant;

  static const String _key = 'speech_engine';

  /// Read fresh from disk: chosen in the interface isolate, used in the one
  /// holding the glasses.
  static Future<SpeechEngine> chosen() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return values.firstWhere(
      (e) => e.name == prefs.getString(_key),
      orElse: () => vosk,
    );
  }

  static Future<void> choose(SpeechEngine engine) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, engine.name);
  }
}

/// Why Home Assistant gave no text. The caller falls back to Vosk.
class HaSttException implements Exception {
  const HaSttException(this.reason);
  final String reason;

  @override
  String toString() => reason;
}

/// What the last transcription went through, for the Voice screen.
///
/// Written by whichever isolate transcribed (usually the background
/// service's), read by the interface: a fallback to Vosk is otherwise
/// invisible, and "why did it understand « calcul »" deserves an answer.
class SpeechRunReport {
  const SpeechRunReport({
    required this.engine,
    required this.at,
    required this.millis,
    required this.audioMillis,
    this.fallbackReason,
  });

  static const String key = 'speech_last_run';

  final SpeechEngine engine;
  final DateTime at;
  final int millis;
  final int audioMillis;

  /// Set when Home Assistant was chosen but Vosk answered.
  final String? fallbackReason;

  Map<String, Object?> toJson() => {
        'engine': engine.name,
        'at': at.toIso8601String(),
        'ms': millis,
        'audioMs': audioMillis,
        if (fallbackReason != null) 'fallback': fallbackReason,
      };

  static SpeechRunReport? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final at = DateTime.tryParse('${raw['at']}');
    if (at == null) return null;
    return SpeechRunReport(
      engine: SpeechEngine.values.firstWhere(
        (e) => e.name == raw['engine'],
        orElse: () => SpeechEngine.vosk,
      ),
      at: at,
      millis: (raw['ms'] as num?)?.toInt() ?? 0,
      audioMillis: (raw['audioMs'] as num?)?.toInt() ?? 0,
      fallbackReason: raw['fallback'] as String?,
    );
  }

  Future<void> save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, jsonEncode(toJson()));
    } catch (e) {
      debugPrint('SpeechRunReport: not saved: $e');
    }
  }

  static Future<SpeechRunReport?> load() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final raw = prefs.getString(key);
    if (raw == null) return null;
    try {
      return fromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }
}

/// The address, the token and the chosen engine of the user's Home
/// Assistant, as [HaSpeechToText] needs them.
class HaSttConfig {
  const HaSttConfig({
    required this.baseUrl,
    required this.token,
    this.provider,
  });

  final String baseUrl;
  final String token;

  /// The `stt.…` entity chosen in Settings → Voice; null for the first
  /// one Home Assistant lists.
  final String? provider;
}

/// Home Assistant's speech-to-text REST API: `/api/stt/<provider>`.
///
/// Checked against Home Assistant 2026.7 with faster-whisper over Wyoming:
///  * `GET /api/stt/stt.faster_whisper` answers what the engine takes:
///    `{"languages": ["fr", …], "formats": ["wav"], "codecs": ["pcm"],
///    "sample_rates": [16000], "bit_rates": [16], "channels": [1]}`;
///  * `POST` with `X-Speech-Content: format=wav; codec=pcm;
///    sample_rate=16000; bit_rate=16; channel=1; language=fr` and the bare
///    PCM samples as the body answers `{"text": "…", "result": "success"}`.
///    The body is raw PCM, as Home Assistant's own voice pipeline hands it
///    to the engines; `format=wav` names the sample layout, not a file
///    header. A language the engine does not list (`fr-FR` where it says
///    `fr`) is refused with 415, so the language is matched against the
///    list first.
///
/// The glasses give 16 kHz, 16-bit mono PCM, exactly what Assist
/// satellites send, so no engine should refuse it.
class HaSpeechToText {
  HaSpeechToText({
    Future<HaSttConfig?> Function()? config,
    http.Client Function()? client,
  })  : _config = config ?? _savedConfig,
        _client = client ?? http.Client.new;

  static final HaSpeechToText singleton = HaSpeechToText();

  static const String providerKey = 'ha_stt_provider';

  final Future<HaSttConfig?> Function() _config;
  final http.Client Function() _client;

  /// What each engine said it accepts, by address and provider. Asked once
  /// per run of the app.
  final Map<String, _SttMetadata> _metadata = {};

  /// The provider found when none was chosen, by address.
  final Map<String, String> _defaultProviders = {};

  static Future<HaSttConfig?> _savedConfig() async {
    final house = HomeAssistantService.singleton;
    if (!await house.isConfigured()) return null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final provider = prefs.getString(providerKey);
    return HaSttConfig(
      baseUrl: await house.baseUrl(),
      token: await house.token() ?? '',
      provider: provider == null || provider.isEmpty ? null : provider,
    );
  }

  static Future<void> chooseProvider(String? entityId) async {
    final prefs = await SharedPreferences.getInstance();
    if (entityId == null || entityId.isEmpty) {
      await prefs.remove(providerKey);
    } else {
      await prefs.setString(providerKey, entityId);
    }
  }

  /// How long Home Assistant is given before Vosk takes over: enough for a
  /// round trip and a Whisper pass on the server, never so long that the
  /// wearer waits more than a few seconds for the fallback. Measured on
  /// Simon's instance (faster-whisper over Wyoming, on the LAN): about one
  /// second for a 2.5 s question.
  static Duration timeoutFor(int pcmBytes) {
    final audio = pcmBytes / (_sampleRate * 2);
    final seconds = (4 + audio * 0.5).clamp(4, 15);
    return Duration(milliseconds: (seconds * 1000).round());
  }

  static const int _sampleRate = 16000;

  /// Turns 16 kHz mono PCM16 into text. Throws [HaSttException] for any
  /// reason Home Assistant could not answer: not set up, unreachable,
  /// refused, too slow, an engine that does not take this language.
  /// An empty string means it heard nothing.
  Future<String> transcribe(Uint8List pcm, {required String language}) async {
    final config = await _config();
    if (config == null || config.token.isEmpty) {
      throw const HaSttException('Home Assistant is not set up');
    }
    final client = _client();
    try {
      final provider = config.provider ??
          await _findProvider(client, config) ??
          (throw const HaSttException(
              'Home Assistant has no speech-to-text engine'));
      final metadata = await _metadataFor(client, config, provider);
      final lang = metadata.match(language) ??
          (throw HaSttException('$provider does not take "$language"'));

      final url = endpoint(config.baseUrl, '/api/stt/$provider');
      if (url == null) throw const HaSttException('Unusable address');
      final response = await client
          .post(
            url,
            headers: {
              'Authorization': 'Bearer ${config.token}',
              'X-Speech-Content': speechContent(lang),
              'Content-Type': 'application/octet-stream',
            },
            body: withLineBreaks(pcm),
          )
          .timeout(timeoutFor(pcm.length));
      return parseResult(response.statusCode, response.body);
    } on HaSttException {
      rethrow;
    } on TimeoutException {
      throw const HaSttException('no answer in time');
    } catch (e) {
      throw HaSttException('unreachable ($e)');
    } finally {
      client.close();
    }
  }

  /// The speech-to-text entities Home Assistant offers, for the picker.
  Future<List<String>> providers() async {
    final config = await _config();
    if (config == null) return const [];
    final client = _client();
    try {
      return await _listProviders(client, config);
    } catch (e) {
      debugPrint('HaSpeechToText: could not list engines: $e');
      return const [];
    } finally {
      client.close();
    }
  }

  /// The `X-Speech-Content` header for the glasses' audio.
  @visibleForTesting
  static String speechContent(String language) =>
      'format=wav; codec=pcm; sample_rate=$_sampleRate; bit_rate=16; '
      'channel=1; language=$language';

  /// Reads the answer to the POST.
  @visibleForTesting
  static String parseResult(int status, String body) {
    switch (status) {
      case 200:
        break;
      case 401:
        throw const HaSttException('token refused (401)');
      case 404:
        throw const HaSttException('no such speech-to-text engine (404)');
      case 415:
        throw const HaSttException('audio format or language refused (415)');
      default:
        throw HaSttException('Home Assistant answered $status');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } catch (_) {
      throw const HaSttException('unreadable answer');
    }
    if (decoded is! Map || decoded['result'] != 'success') {
      throw HaSttException('the engine failed (${_short(body)})');
    }
    final text = decoded['text'];
    return text is String ? text.trim() : '';
  }

  /// Home Assistant until the fix of home-assistant/core#180708 (September
  /// 2026; Simon's 2026.7 has it) reads the body line by line, and a run of
  /// more than 512 KiB without a 0x0A byte — about 16 s of digital silence
  /// — fails with a 500. Speech has the byte
  /// everywhere; silence a gap concealed by the decoder may not. One sample
  /// per second without it is set to 10, about -70 dB: inaudible, and the
  /// body can never trip that limit.
  @visibleForTesting
  static Uint8List withLineBreaks(Uint8List pcm) {
    const window = _sampleRate * 2; // one second
    Uint8List? copy;
    for (var start = 0; start < pcm.length; start += window) {
      final end = (start + window).clamp(0, pcm.length);
      var found = false;
      for (var i = start; i < end; i++) {
        if (pcm[i] == 0x0A) {
          found = true;
          break;
        }
      }
      if (found || end - start < 2) continue;
      copy ??= Uint8List.fromList(pcm);
      // A whole little-endian sample (windows start on even bytes): low
      // byte 0x0A, high byte 0.
      copy[start] = 0x0A;
      copy[start + 1] = 0x00;
    }
    return copy ?? pcm;
  }

  /// Builds an absolute URL from what was typed in the Home Assistant
  /// screen; the same tolerance as [HomeAssistantService]'s own.
  @visibleForTesting
  static Uri? endpoint(String base, String path) {
    var text = base.trim();
    if (text.isEmpty) return null;
    if (!text.contains('://')) text = 'http://$text';
    while (text.endsWith('/')) {
      text = text.substring(0, text.length - 1);
    }
    for (final suffix in const ['/lovelace', '/config', '/api']) {
      if (text.endsWith(suffix)) {
        text = text.substring(0, text.length - suffix.length);
      }
    }
    final uri = Uri.tryParse('$text$path');
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    return uri;
  }

  Map<String, String> _headers(HaSttConfig config) => {
        'Authorization': 'Bearer ${config.token}',
      };

  Future<String?> _findProvider(http.Client client, HaSttConfig config) async {
    final known = _defaultProviders[config.baseUrl];
    if (known != null) return known;
    final list = await _listProviders(client, config);
    if (list.isEmpty) return null;
    return _defaultProviders[config.baseUrl] = list.first;
  }

  Future<List<String>> _listProviders(
      http.Client client, HaSttConfig config) async {
    final url = endpoint(config.baseUrl, '/api/states');
    if (url == null) throw const HaSttException('Unusable address');
    final response = await client
        .get(url, headers: _headers(config))
        .timeout(const Duration(seconds: 5));
    if (response.statusCode == 401) {
      throw const HaSttException('token refused (401)');
    }
    if (response.statusCode != 200) {
      throw HaSttException('Home Assistant answered ${response.statusCode}');
    }
    return sttEntities(response.body);
  }

  /// The `stt.…` entity ids in a `/api/states` answer.
  @visibleForTesting
  static List<String> sttEntities(String body) {
    final decoded = jsonDecode(body);
    if (decoded is! List) return const [];
    return [
      for (final entry in decoded)
        if (entry is Map &&
            entry['entity_id'] is String &&
            (entry['entity_id'] as String).startsWith('stt.'))
          entry['entity_id'] as String,
    ];
  }

  Future<_SttMetadata> _metadataFor(
      http.Client client, HaSttConfig config, String provider) async {
    final cacheKey = '${config.baseUrl}|$provider';
    final known = _metadata[cacheKey];
    if (known != null) return known;
    final url = endpoint(config.baseUrl, '/api/stt/$provider');
    if (url == null) throw const HaSttException('Unusable address');
    final response = await client
        .get(url, headers: _headers(config))
        .timeout(const Duration(seconds: 5));
    if (response.statusCode == 401) {
      throw const HaSttException('token refused (401)');
    }
    if (response.statusCode == 404) {
      throw HaSttException('$provider not found (404)');
    }
    if (response.statusCode != 200) {
      throw HaSttException('Home Assistant answered ${response.statusCode}');
    }
    final metadata = _SttMetadata.parse(response.body);
    if (!metadata.takesGlassesAudio) {
      throw HaSttException('$provider does not take 16 kHz PCM');
    }
    return _metadata[cacheKey] = metadata;
  }

  /// Forgets what the engines said they accept, after a settings change.
  void forget() {
    _metadata.clear();
    _defaultProviders.clear();
  }

  static String _short(String text) =>
      text.length <= 80 ? text : '${text.substring(0, 80)}…';
}

/// What a Home Assistant speech-to-text engine says it accepts.
class _SttMetadata {
  const _SttMetadata(this.languages, this.takesGlassesAudio);

  final List<String> languages;
  final bool takesGlassesAudio;

  static _SttMetadata parse(String body) {
    final decoded = jsonDecode(body);
    if (decoded is! Map) return const _SttMetadata([], false);
    List<String> list(String key) => [
          for (final v in (decoded[key] as List?) ?? const []) '$v',
        ];
    bool has(String key, String value) {
      final values = list(key).map((v) => v.toLowerCase()).toList();
      // An engine that says nothing about a property is not taken to refuse.
      return values.isEmpty || values.contains(value);
    }

    return _SttMetadata(
      list('languages'),
      has('formats', 'wav') &&
          has('codecs', 'pcm') &&
          has('sample_rates', '16000') &&
          has('bit_rates', '16') &&
          has('channels', '1'),
    );
  }

  String? match(String language) => matchLanguage(languages, language);
}

/// The engine's spelling of [wanted]: `fr` as `fr`, or as `fr-FR` when the
/// engine only lists regional ones, or the reverse. Null when it has none.
@visibleForTesting
String? matchLanguage(List<String> offered, String wanted) {
  final want = wanted.toLowerCase().replaceAll('_', '-');
  final base = want.split('-').first;
  for (final lang in offered) {
    if (lang.toLowerCase().replaceAll('_', '-') == want) return lang;
  }
  for (final lang in offered) {
    if (lang.toLowerCase() == base) return lang;
  }
  for (final lang in offered) {
    if (lang.toLowerCase().replaceAll('_', '-').split('-').first == base) {
      return lang;
    }
  }
  return null;
}
