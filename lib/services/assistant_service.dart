import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/services/aicore.dart';
import 'package:g1_extended/services/assistant_questions.dart';
import 'package:g1_extended/services/home_assistant_service.dart';
import 'package:g1_extended/services/lens_text_width.dart';
import 'package:g1_extended/services/message_replies.dart';
import 'package:g1_extended/services/vosk_model_manager.dart';
import 'package:g1_extended/services/yes_no_service.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// How a request to the assistant ended.
sealed class AssistantResult {
  const AssistantResult();
}

class AssistantAnswer extends AssistantResult {
  final String text;
  const AssistantAnswer(this.text);
}

class AssistantFailure extends AssistantResult {
  final String reason;
  const AssistantFailure(this.reason);
}

/// Where the assistant's questions go.
enum AssistantProvider {
  /// Claude, through the Anthropic API with a key the user pastes in.
  claude,

  /// Gemini Nano on the phone itself, through Android's AICore: no key, no
  /// network, nothing leaves the phone. Claude may stand in when it cannot
  /// answer, if the user allows it.
  onDevice,

  /// The user's own Home Assistant, through its conversation agent: the
  /// built-in one, or any model added to it — Claude, Ollama — which shows
  /// up there as a `conversation.*` entity.
  homeAssistant,
}

/// Sends a question to an assistant and brings back an answer short enough to
/// read on a lens.
///
/// Three providers, all the user's choice and all off until they turn one
/// on: Claude with a key the user pasted, Gemini Nano on the phone through
/// AICore, or their own Home Assistant. A model the user hosts goes through
/// the last — added to Home Assistant, it is one more agent there — so no
/// question need leave their network; with AICore, none leaves the phone.
///
/// This is not the account-bound assistant that was carved out of the fork:
/// there is no sign-in and no bundled credential. Claude here means an API key
/// the user obtained and pasted, nothing more.
class AssistantService {
  AssistantService._internal();
  static final AssistantService singleton = AssistantService._internal();
  factory AssistantService() => singleton;

  static const _enabledKey = 'assistant_enabled';
  static const _providerKey = 'assistant_provider';
  static const _haAgentKey = 'assistant_ha_agent';
  static const _modelKey = 'assistant_model';
  static const _promptKey = 'assistant_prompt';
  static const _apiKeyKey = 'assistant_api_key';
  static const _claudeFallbackKey = 'assistant_aicore_fallback';

  /// Claude's endpoint and the version header it requires. The host is fixed
  /// here, not typed by the user: it is the one address this app adds to the
  /// three it already contacts, and it is documented in AI-POLICY.md.
  static const String anthropicEndpoint =
      'https://api.anthropic.com/v1/messages';
  static const String anthropicVersion = '2023-06-01';

  /// The Claude model used until the user picks another. Haiku because a lens
  /// answer is two short lines that must feel instant and is paid for by the
  /// token; a harder question is a one-word change to a stronger model.
  static const String defaultClaudeModel = 'claude-haiku-4-5';

  /// Room for the answer. [shorten] trims it to one screen anyway; this
  /// only has to be large enough not to cut a sentence off mid-generation.
  static const int maxTokens = 512;

  /// Local models on modest hardware are not fast.
  static const Duration timeout = Duration(seconds: 60);

  /// The part of the system prompt the user may rewrite: tone and
  /// manner. What the lens can hold and which language to answer in are
  /// added by [systemPrompt] whatever this says, so an edited prompt cannot
  /// lose them.
  static const String defaultPrompt =
      'Answer directly, in one or two plain sentences. No preamble, no '
      'markdown, no lists. If you cannot answer briefly, say so.';

  /// Defaults this app shipped before, which the settings screen saved as if
  /// typed. Read back as the current default, so they do not keep an old
  /// instruction alive.
  static const List<String> _formerDefaults = [
    'You are shown on a pair of smart glasses with room for about two short '
        'lines. Answer in one or two sentences, under 200 characters. No '
        'preamble, no markdown, no lists. If you cannot answer briefly, say so.',
  ];

  /// What a language code is called in the prompt.
  static const Map<String, String> _languageNames = {
    'fr': 'French',
    'en': 'English',
  };

  /// The whole system prompt: the user's part, then what the lens imposes.
  ///
  /// The lens shows [lines] lines of [width] pixels, about
  /// [LensLayout.charsAbout] characters of prose each, and nothing scrolls
  /// back, so the length limit is given in characters the model can count,
  /// a little under the screen because words do not fill a line.
  /// [language] is the one dictation is set to: the wearer speaks it, and a
  /// French question answered in English is a failure even when correct.
  @visibleForTesting
  static String systemPrompt({
    required String base,
    required String language,
    int width = LensLayout.textWidth,
    int lines = LensLayout.linesPerScreen,
  }) {
    final name = _languageNames[language] ?? language;
    final chars = LensLayout.charsAbout(width);
    final limit = (chars * lines * 0.8).round();
    return [
      base.trim(),
      'You are shown on smart glasses whose lens holds $lines lines of about '
          '$chars characters. Keep every answer under $limit characters, '
          'plain text only.',
      'The wearer speaks $name: answer in $name unless they ask in another '
          'language.',
    ].where((part) => part.isNotEmpty).join('\n\n');
  }

  final FlutterSecureStorage _secure = const FlutterSecureStorage(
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

  Future<AssistantProvider> provider() async {
    final prefs = await SharedPreferences.getInstance();
    // 'openai' was the self-hosted provider, now reached through Home
    // Assistant; whoever had it set falls back to Claude, off until a key.
    return switch (prefs.getString(_providerKey)) {
      'ha' => AssistantProvider.homeAssistant,
      'aicore' => AssistantProvider.onDevice,
      _ => AssistantProvider.claude,
    };
  }

  Future<void> setProvider(AssistantProvider value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_providerKey, switch (value) {
      AssistantProvider.claude => 'claude',
      AssistantProvider.onDevice => 'aicore',
      AssistantProvider.homeAssistant => 'ha',
    });
  }

  /// What the provider is called on the app's screens.
  static String providerName(AssistantProvider value) => switch (value) {
        AssistantProvider.claude => 'Claude',
        AssistantProvider.onDevice => 'On-device AI',
        AssistantProvider.homeAssistant => 'Home Assistant',
      };

  /// Whether Claude answers when AICore cannot — the app in the
  /// background, the model missing, AICore busy. Off by default: whoever
  /// chose the on-device model chose to keep their questions on the phone.
  Future<bool> claudeFallback() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_claudeFallbackKey) ?? false;
  }

  Future<void> setClaudeFallback(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_claudeFallbackKey, value);
  }

  /// Whether Claude can stand in for AICore: allowed, and a key pasted.
  Future<bool> canFallBackToClaude() async =>
      await claudeFallback() && await _hasClaudeKey();

  Future<bool> _hasClaudeKey() async {
    final key = await apiKey();
    return key != null && key.isNotEmpty;
  }

  /// Home Assistant's own agent, which only understands its intents.
  static const String builtInAgent = 'conversation.home_assistant';

  /// The Home Assistant agent chosen, as its entity id. Empty means none was
  /// chosen; see [resolvedHaAgent].
  Future<String> haAgent() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_haAgentKey) ?? '';
  }

  Future<void> setHaAgent(String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_haAgentKey, value.trim());
    forgetResolvedAgent();
  }

  String? _resolvedAgent;
  DateTime? _resolvedAt;

  /// The agent a question goes to: the one chosen, or — when none was —
  /// the first model Home Assistant offers (Claude, Ollama…), and only
  /// failing that its own agent (null).
  ///
  /// Home Assistant answers an agent-less request with its built-in agent,
  /// not the one its Assist pipeline prefers. Leaving the choice empty sent
  /// every question there, which knows a few house intents and answers the
  /// rest "Sorry, I couldn't understand that" — even with Claude installed
  /// one entry further down the list. Looked up once every ten minutes: the
  /// list comes from every entity's state.
  Future<String?> resolvedHaAgent() async {
    final chosen = await haAgent();
    if (chosen.isNotEmpty) return chosen;

    final at = _resolvedAt;
    if (at != null && DateTime.now().difference(at) < const Duration(minutes: 10)) {
      return _resolvedAgent;
    }
    final agents = await HomeAssistantService.singleton.conversationAgents();
    _resolvedAgent = agents
        .map((a) => a.entityId)
        .where((id) => id != builtInAgent)
        .firstOrNull;
    _resolvedAt = DateTime.now();
    return _resolvedAgent;
  }

  /// How long a follow-up keeps the thread: asked within this, "and the
  /// Moon?" still knows what it follows.
  static const Duration followUpWindow = Duration(minutes: 5);

  /// How many earlier exchanges go along with a question to Claude: enough
  /// to chain without paying for a long history.
  ///
  /// Counted in exchanges, not messages: one exchange may hold a yes/no
  /// question and its answer, and the API refuses a history that keeps a
  /// tool call without its result, so an exchange is kept or dropped whole.
  static const int claudeExchangesKept = 4;

  String? _houseConversation;
  DateTime? _lastHouseExchange;

  /// Claude's earlier exchanges, each with the time it ended.
  final List<({DateTime at, List<Map<String, dynamic>> messages})>
      _claudeExchanges = [];

  /// The on-device model's earlier exchanges, kept the same way.
  final List<({DateTime at, List<AiCoreMessage> messages})>
      _onDeviceExchanges = [];

  /// The clock; replaced in tests.
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  /// How a question is put to the wearer. The yes/no service by default;
  /// replaced in tests, which have no glasses to ask.
  @visibleForTesting
  WearerQuestion askWearer = (question, {head = true}) =>
      YesNoService.instance.ask(question, head: head);

  /// Forgets what has gone quiet, so an unrelated question later in the
  /// day starts afresh.
  ///
  /// Each Claude exchange goes once it is [followUpWindow] old, whatever
  /// came after it: only the exchanges of the last five minutes are sent,
  /// as PRIVACY.md says. Keeping the whole thread while the latest one was
  /// recent sent a question from twelve minutes earlier along with a
  /// follow-up, and a Home Assistant command in between kept it alive too.
  /// Home Assistant keeps its own thread, on its own clock.
  void _expireThread() {
    final now = this.now();
    _claudeExchanges.removeWhere(
        (exchange) => now.difference(exchange.at) >= followUpWindow);
    _onDeviceExchanges.removeWhere(
        (exchange) => now.difference(exchange.at) >= followUpWindow);
    final house = _lastHouseExchange;
    if (house == null || now.difference(house) >= followUpWindow) {
      _houseConversation = null;
      _lastHouseExchange = null;
    }
  }

  /// The next question opens a new thread.
  void forgetThread() {
    _houseConversation = null;
    _lastHouseExchange = null;
    _claudeExchanges.clear();
    _onDeviceExchanges.clear();
  }

  /// Drops the looked-up agent, so the next question looks again.
  void forgetResolvedAgent() {
    _resolvedAgent = null;
    _resolvedAt = null;
  }

  Future<String> model() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_modelKey) ?? '';
  }

  Future<void> setModel(String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_modelKey, value.trim());
  }

  Future<String> prompt() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(_promptKey);
    if (stored == null || _formerDefaults.contains(stored)) {
      return defaultPrompt;
    }
    return stored;
  }

  /// Keeps [value], unless it is the default: storing the default would
  /// pin it, and a better one in a later version would never reach them.
  Future<void> setPrompt(String value) async {
    final prefs = await SharedPreferences.getInstance();
    final trimmed = value.trim();
    if (trimmed == defaultPrompt || _formerDefaults.contains(trimmed)) {
      await prefs.remove(_promptKey);
    } else {
      await prefs.setString(_promptKey, value);
    }
  }

  /// The system prompt the next question is sent with.
  Future<String> fullPrompt() async => systemPrompt(
        base: await prompt(),
        language: (await VoskModelManager.chosen()).language,
        width: LensTextWidth.current,
      );

  Future<String?> apiKey() async {
    try {
      return await _secure.read(key: _apiKeyKey);
    } catch (e) {
      debugPrint('AssistantService: could not read the key: $e');
      return null;
    }
  }

  Future<void> setApiKey(String? value) async {
    try {
      if (value == null || value.trim().isEmpty) {
        await _secure.delete(key: _apiKeyKey);
      } else {
        await _secure.write(key: _apiKeyKey, value: value.trim());
      }
    } catch (e) {
      debugPrint('AssistantService: could not store the key: $e');
    }
  }

  /// The Claude model to use: whatever the user set, or [defaultClaudeModel].
  Future<String> claudeModel() async {
    final chosen = await model();
    return chosen.isEmpty ? defaultClaudeModel : chosen;
  }

  /// True when there is enough configuration to try.
  Future<bool> isConfigured() async =>
      await isEnabled() && await hasCredentials();

  /// True when the chosen provider has what it needs — a key for Claude, a
  /// phone AICore supports (or Claude to stand in) for the on-device model,
  /// a connected Home Assistant for the last — switched on or not.
  ///
  /// A model not downloaded yet counts: a question then gets the lens to
  /// say so, which is clearer than being shown back as dictation.
  Future<bool> hasCredentials() async {
    switch (await provider()) {
      case AssistantProvider.claude:
        return _hasClaudeKey();
      case AssistantProvider.onDevice:
        if (await AiCore.instance.status() != AiCoreStatus.unavailable) {
          return true;
        }
        return canFallBackToClaude();
      case AssistantProvider.homeAssistant:
        return HomeAssistantService.singleton.isConfigured();
    }
  }

  /// Pulls the reply out of an Anthropic Messages response: the text of the
  /// first text block in `content`.
  @visibleForTesting
  static String? claudeAnswerFrom(Map<String, dynamic> body) {
    final content = body['content'];
    if (content is! List) return null;
    for (final block in content) {
      if (block is Map && block['type'] == 'text' && block['text'] is String) {
        final text = shorten(block['text'] as String);
        if (text.isNotEmpty) return text;
      }
    }
    return null;
  }

  /// Collapses an answer into one screen of the lens.
  ///
  /// One screen, not a character count: a second page turns by itself after
  /// a few seconds and cannot be turned back, so whatever spills onto it is
  /// as good as lost to someone who looked away.
  @visibleForTesting
  static String shorten(String answer, {int? width}) {
    final flat = answer
        .replaceAll(RegExp(r'^\s*[-*]\s*', multiLine: true), '')
        .replaceAll(RegExp(r'[*_`#]'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return LensLayout.fit(flat, width: width ?? LensTextWidth.current);
  }

  /// Asks the configured assistant a question.
  ///
  /// [onProgress] receives a line for the lens whenever the wearer has
  /// answered one of the assistant's own questions and the final answer is
  /// still on its way.
  ///
  /// [isCurrent] says whether the wearer is still waiting on this request.
  /// Once they have asked something else, the assistant's questions for it
  /// are not put to them.
  Future<AssistantResult> ask(
    String question, {
    void Function(String lensText)? onProgress,
    bool Function()? isCurrent,
  }) async {
    final trimmed = question.trim();
    // Set on the app's screens, perhaps in another isolate than this one.
    await LensTextWidth.load();
    await LensStrings.load();
    if (trimmed.isEmpty) return AssistantFailure(LensText.nothingHeard.text);

    return switch (await provider()) {
      AssistantProvider.claude =>
        _askClaude(trimmed, onProgress, isCurrent),
      AssistantProvider.onDevice =>
        _askOnDeviceOrClaude(trimmed, onProgress, isCurrent),
      AssistantProvider.homeAssistant => askHomeAssistant(trimmed,
          onProgress: onProgress, isCurrent: isCurrent),
    };
  }

  /// Replies to a message, as the wearer asked in [transcript]: to
  /// [target] — the message a hold right after it answers — or to one of
  /// the recent ones.
  ///
  /// Claude is shown the messages that can be answered and given a tool to
  /// reply with; the on-device model, a list and a one-line format. Home
  /// Assistant, or no assistant, and the request is read here: "réponds à
  /// Marc que j'arrive" sends "J'arrive". Whichever drafts it, the reply
  /// goes through [MessageReplies]: the recipient and the exact text on the
  /// lens, and nothing sent without a yes.
  ///
  /// Only here do messages reach an assistant, and only the ones offered:
  /// a reply exchange is not kept in the thread, so they do not travel with
  /// a later question either.
  Future<AssistantResult> replyToMessage(
    String transcript, {
    ReplyableMessage? target,
    void Function(String lensText)? onProgress,
    bool Function()? isCurrent,
  }) async {
    await LensTextWidth.load();
    await LensStrings.load();
    final replies = MessageReplies.singleton;
    final offered = target != null ? [target] : await replies.recent();
    if (offered.isEmpty) {
      return AssistantAnswer(LensText.nothingToReplyTo.text);
    }

    if (await isConfigured()) {
      switch (await provider()) {
        case AssistantProvider.claude:
          return _replyWithClaude(transcript, offered, onProgress, isCurrent);
        case AssistantProvider.onDevice:
          final drafted = await _replyOnDevice(transcript, offered, isCurrent);
          if (drafted != null) return drafted;
        case AssistantProvider.homeAssistant:
          break;
      }
    }
    final attempt = await replies.replyLocally(transcript, target: target);
    return AssistantAnswer(attempt.lensText);
  }

  /// Claude drafts the reply and picks the message, through
  /// [ReplyTool]; it may ask the wearer a yes/no question first.
  Future<AssistantResult> _replyWithClaude(
    String transcript,
    List<ReplyableMessage> offered,
    void Function(String lensText)? onProgress,
    bool Function()? isCurrent,
  ) async {
    final key = await apiKey();
    if (key == null || key.isEmpty) {
      return AssistantFailure(LensText.noClaudeKey.text);
    }
    final model = await claudeModel();
    final language = (await VoskModelManager.chosen()).language;
    final width = LensTextWidth.current;
    final system = '${await claudeSystemPrompt()}\n\n'
        '${ReplyTool.promptRules(
      offered,
      languageName: _languageNames[language] ?? language,
      width: width,
      now: now(),
    )}';
    final replyTool = ReplyTool.definition(offered, width: width);

    // Standalone, and not kept: the messages stay out of later questions.
    final exchange = <Map<String, dynamic>>[
      {'role': 'user', 'content': transcript},
    ];
    var asked = 0;
    for (var round = 0; round <= WearerQuestions.maxPerRequest; round++) {
      final reply = await _postClaude(
        key,
        claudeRequest(
          model: model,
          system: system,
          messages: exchange,
          mayAsk: asked < WearerQuestions.maxPerRequest,
          moreTools: [replyTool],
        ),
      );
      if (reply is AssistantFailure) return reply;
      final body = (reply as _ClaudeReply).body;

      final calls = toolCallsIn(body);
      if (body['stop_reason'] == 'tool_use' && calls.isNotEmpty) {
        if (asked >= WearerQuestions.maxPerRequest) break;
        if (isCurrent?.call() == false) {
          return AssistantFailure(YesNoRefusal.superseded.lensText);
        }
        exchange.add({'role': 'assistant', 'content': body['content']});
        final results = <Map<String, dynamic>>[];
        for (final call in calls) {
          if (call['name'] == ReplyTool.toolName) {
            final input = call['input'];
            final chosen = MessageReplies.byId(
                offered, input is Map ? input['id'] : null);
            final text = input is Map ? input['text'] : null;
            if (chosen != null && text is String && text.trim().isNotEmpty) {
              final attempt = await MessageReplies.singleton.confirmChosen(
                chosen,
                text,
                certain: MessageReplies.isCertain(chosen, offered, transcript),
              );
              return AssistantAnswer(attempt.lensText);
            }
            results.add({
              'type': 'tool_result',
              'tool_use_id': call['id'] as String? ?? '',
              'content': 'Unknown id or empty text: nothing was sent. Use one '
                  'of the ids listed.',
              'is_error': true,
            });
          } else {
            results.add(await _runToolCall(call, width, onProgress));
          }
          asked++;
        }
        exchange.add({'role': 'user', 'content': results});
        continue;
      }

      final answer = claudeAnswerFrom(body);
      if (answer == null || answer.isEmpty) {
        return body['stop_reason'] == 'refusal'
            ? AssistantFailure(LensText.claudeDeclined.text)
            : AssistantFailure(LensText.emptyAnswer.text);
      }
      return AssistantAnswer(answer);
    }
    return AssistantFailure(LensText.claudeKeptAsking.text);
  }

  /// The on-device model drafts the reply and picks the message, in a
  /// `REPLY: <number> | <text>` line. Null when it cannot, so the request
  /// is read here instead.
  Future<AssistantResult?> _replyOnDevice(
    String transcript,
    List<ReplyableMessage> offered,
    bool Function()? isCurrent,
  ) async {
    if (await AiCore.instance.status() != AiCoreStatus.available) return null;
    final language = (await VoskModelManager.chosen()).language;
    final String raw;
    try {
      raw = await AiCore.instance.generate(
        system: ReplyTool.onDevicePrompt(
          offered,
          languageName: _languageNames[language] ?? language,
          width: LensTextWidth.current,
          now: now(),
        ),
        messages: [(fromModel: false, text: transcript)],
        temperature: onDeviceTemperature,
        maxOutputTokens: onDeviceMaxTokens,
        timeout: timeout,
      );
    } on AiCoreException catch (e) {
      debugPrint('AssistantService: AICore could not draft the reply: $e');
      return null;
    }
    final parsed = ReplyTool.parseOnDevice(raw);
    if (parsed == null) return null;
    final (number, text) = parsed;
    if (number < 1 || number > offered.length) return null;
    if (isCurrent?.call() == false) {
      return AssistantFailure(YesNoRefusal.superseded.lensText);
    }
    final chosen = offered[number - 1];
    final attempt = await MessageReplies.singleton.confirmChosen(
      chosen,
      text,
      certain: MessageReplies.isCertain(chosen, offered, transcript),
    );
    return AssistantAnswer(attempt.lensText);
  }

  /// Builds the body of one request to Claude.
  ///
  /// The yes/no tool is always declared — the API refuses a history holding
  /// tool calls without it — but once [mayAsk] is false the model is told
  /// not to use it, so it has to answer. One call at a time: the answer to
  /// the first question often makes the second unnecessary.
  @visibleForTesting
  static Map<String, dynamic> claudeRequest({
    required String model,
    required String system,
    required List<Map<String, dynamic>> messages,
    required bool mayAsk,
    List<Map<String, dynamic>> moreTools = const [],
  }) =>
      {
        'model': model,
        'max_tokens': maxTokens,
        'system': system,
        'tools': [WearerQuestions.toolDefinition, ...moreTools],
        'tool_choice': mayAsk
            ? {'type': 'auto', 'disable_parallel_tool_use': true}
            : {'type': 'none'},
        'messages': messages,
      };

  /// The system prompt for Claude: [fullPrompt], and how to ask the wearer.
  Future<String> claudeSystemPrompt() async {
    final language = (await VoskModelManager.chosen()).language;
    final rules = WearerQuestions.promptRules(
      languageName: _languageNames[language] ?? language,
      width: LensTextWidth.current,
    );
    return '${await fullPrompt()}\n\n$rules';
  }

  /// Asks Claude, through the Anthropic Messages API, letting it put
  /// yes/no questions to the wearer before it answers.
  Future<AssistantResult> _askClaude(
    String question,
    void Function(String lensText)? onProgress,
    bool Function()? isCurrent,
  ) async {
    _expireThread();
    final key = await apiKey();
    if (key == null || key.isEmpty) {
      return AssistantFailure(LensText.noClaudeKey.text);
    }

    final model = await claudeModel();
    final system = await claudeSystemPrompt();
    final width = LensTextWidth.current;

    // This exchange, built up as it goes and added to the thread only once
    // it ends in an answer: a half-finished one would leave a tool call
    // without its result in every later request.
    final exchange = <Map<String, dynamic>>[
      {'role': 'user', 'content': question},
    ];
    var asked = 0;

    // Each round either asks the wearer one question or ends; the last one
    // is not allowed to ask, so this always stops.
    for (var round = 0; round <= WearerQuestions.maxPerRequest; round++) {
      final reply = await _postClaude(
        key,
        claudeRequest(
          model: model,
          system: system,
          messages: [
            for (final past in _claudeExchanges) ...past.messages,
            ...exchange,
          ],
          mayAsk: asked < WearerQuestions.maxPerRequest,
        ),
      );
      if (reply is AssistantFailure) return reply;
      final body = (reply as _ClaudeReply).body;

      final calls = toolCallsIn(body);
      if (body['stop_reason'] == 'tool_use' && calls.isNotEmpty) {
        // Told not to ask and asking anyway: the wearer has had enough.
        if (asked >= WearerQuestions.maxPerRequest) break;
        // Nobody is waiting on this request any more: its question is not
        // shown, and it ends here, kept out of the thread.
        if (isCurrent?.call() == false) {
          return AssistantFailure(YesNoRefusal.superseded.lensText);
        }
        exchange.add({'role': 'assistant', 'content': body['content']});
        final results = <Map<String, dynamic>>[];
        for (final call in calls) {
          results.add(await _runToolCall(call, width, onProgress));
          asked++;
        }
        exchange.add({'role': 'user', 'content': results});
        continue;
      }

      final answer = claudeAnswerFrom(body);
      if (answer == null || answer.isEmpty) {
        return body['stop_reason'] == 'refusal'
            ? AssistantFailure(LensText.claudeDeclined.text)
            : AssistantFailure(LensText.emptyAnswer.text);
      }
      // Kept as shown: the thread is what the wearer read, not what the
      // model wrote past the edge of the lens.
      exchange.add({'role': 'assistant', 'content': answer});
      _claudeExchanges.add((at: now(), messages: exchange));
      if (_claudeExchanges.length > claudeExchangesKept) {
        _claudeExchanges.removeRange(
            0, _claudeExchanges.length - claudeExchangesKept);
      }
      return AssistantAnswer(answer);
    }
    return AssistantFailure(LensText.claudeKeptAsking.text);
  }

  /// The tool calls in a Claude response, in order.
  @visibleForTesting
  static List<Map<String, dynamic>> toolCallsIn(Map<String, dynamic> body) {
    final content = body['content'];
    if (content is! List) return const [];
    return [
      for (final block in content)
        if (block is Map<String, dynamic> && block['type'] == 'tool_use') block,
    ];
  }

  /// Carries out one tool call and returns its `tool_result` block.
  ///
  /// A call to anything but the yes/no question is answered with an error
  /// rather than dropped: the API wants a result for every call, and the
  /// model can recover from being told.
  Future<Map<String, dynamic>> _runToolCall(
    Map<String, dynamic> call,
    int width,
    void Function(String lensText)? onProgress,
  ) async {
    final id = call['id'] as String? ?? '';
    final question = WearerQuestions.questionFrom(call['input']);
    if (call['name'] != WearerQuestions.toolName || question == null) {
      return {
        'type': 'tool_result',
        'tool_use_id': id,
        'content': 'Unknown tool or missing question.',
        'is_error': true,
      };
    }

    final shown = WearerQuestions.forLens(question, width: width);
    if (shown == null) {
      return WearerQuestions.notAskedBlock(id, YesNoRefusal.tooLong);
    }
    YesNoResult? result;
    try {
      result = await askWearer(shown);
    } on YesNoNotAsked catch (e) {
      return WearerQuestions.notAskedBlock(id, e.reason);
    } catch (e) {
      // Whatever went wrong on the glasses, the model still gets its
      // result, and "no answer" is what the wearer experienced.
      debugPrint('AssistantService: the yes/no question failed: $e');
    }
    onProgress?.call(WearerQuestions.progressText(shown, result));
    return WearerQuestions.resultBlock(id, result);
  }

  /// Sends one request to Claude: the decoded response, or why there is
  /// none.
  /// Statuses worth one more try: Claude busy or briefly down. A second
  /// attempt a moment later usually goes through, where asking the wearer
  /// to hold the temple and speak again costs far more.
  static const Set<int> _retried = {500, 502, 503, 504, 529};

  /// How long to wait before that second attempt.
  @visibleForTesting
  static Duration retryPause = const Duration(milliseconds: 1500);

  Future<Object> _postClaude(String key, Map<String, dynamic> body) async {
    for (var attempt = 0;; attempt++) {
      try {
        final response = await http
            .post(
              Uri.parse(anthropicEndpoint),
              headers: {
                'content-type': 'application/json',
                'x-api-key': key,
                'anthropic-version': anthropicVersion,
              },
              body: jsonEncode(body),
            )
            .timeout(timeout);

        if (response.statusCode != 200) {
          if (attempt == 0 && _retried.contains(response.statusCode)) {
            await Future.delayed(retryPause);
            continue;
          }
          return claudeFailureFor(
            response.statusCode,
            utf8.decode(response.bodyBytes, allowMalformed: true),
            body['model'] as String? ?? '',
          );
        }

        final decoded = jsonDecode(utf8.decode(response.bodyBytes));
        if (decoded is! Map<String, dynamic>) {
          return AssistantFailure(LensText.unexpectedReply.text);
        }
        return _ClaudeReply(decoded);
      } on TimeoutException {
        return AssistantFailure(LensText.claudeTimedOut.text);
      } catch (e) {
        debugPrint('AssistantService: Claude request failed: $e');
        return AssistantFailure(LensText.claudeUnreachable.text);
      }
    }
  }

  /// What a failed request means, in words the wearer can act on.
  ///
  /// "Claude returned 400" on the lens said nothing; the API's own message
  /// for a bad request — an empty balance, a malformed model name — does,
  /// so it is passed on when there is one.
  @visibleForTesting
  static AssistantFailure claudeFailureFor(
    int status,
    String body,
    String model,
  ) {
    String? message;
    try {
      final decoded = jsonDecode(body);
      final error = decoded is Map ? decoded['error'] : null;
      final text = error is Map ? error['message'] : null;
      if (text is String && text.trim().isNotEmpty) message = text.trim();
    } catch (_) {}

    return AssistantFailure(switch (status) {
      401 => LensText.claudeKeyRefused.text,
      403 => LensText.claudeModelForbidden.fill({'model': model}),
      404 => LensText.claudeNoSuchModel.fill({'model': model}),
      429 => LensText.claudeTooManyQuestions.text,
      500 || 502 || 503 || 504 || 529 => LensText.claudeOverloaded.text,
      _ when message != null => shorten(message),
      _ => LensText.claudeStatus.fill({'status': status}),
    });
  }

  /// The longest answer asked of the on-device model, in characters. A
  /// small model keeps to a limit better when it is plain and low; the
  /// lens limit applies instead when it is the lower one.
  static const int onDeviceAnswerLimit = 160;

  /// Room for that answer, in tokens: enough not to cut a sentence off.
  static const int onDeviceMaxTokens = 128;

  /// Low: short factual answers, and an ASK line in the expected form.
  static const double onDeviceTemperature = 0.2;

  /// What opens the on-device model's line when it wants a yes or a no.
  static const String askMarker = 'ASK:';

  /// The system instruction for the on-device model: the user's part, the
  /// lens and the language, and how to ask — the same rules as Claude's,
  /// cut down for a small model. Google advises under 150 words; this stays
  /// well below.
  ///
  /// Without a tool to call, a question to the wearer is a line of its own,
  /// `ASK: <question>`, which [OnDeviceReply.parse] reads. Once [mayAsk] is
  /// false, the model is told to answer.
  @visibleForTesting
  static String onDeviceSystemPrompt({
    required String base,
    required String language,
    int width = LensLayout.textWidth,
    int lines = LensLayout.linesPerScreen,
    bool mayAsk = true,
  }) {
    final name = _languageNames[language] ?? language;
    final chars = LensLayout.charsAbout(width);
    final limit =
        math.min(onDeviceAnswerLimit, (chars * lines * 0.8).round());
    return [
      base.trim(),
      'Your reply is shown on smart glasses. Answer in $name, in under '
          '$limit characters, plain text.',
      if (mayAsk)
        'If you need a yes or no from the wearer before you can answer, '
            'reply with this line only: $askMarker <one short question in '
            '$name, under ${chars * 2} characters>. Never "A or B?". Ask '
            'only when the answer changes what you say.'
      else
        'Do not ask anything more: answer now.',
    ].where((part) => part.isNotEmpty).join('\n');
  }

  /// Asks the on-device model and, when it cannot answer, Claude if the
  /// user allows it; otherwise says on the lens why nothing answered.
  ///
  /// Claude takes over only before the wearer was asked anything: past
  /// that, starting again elsewhere would put the same question to them
  /// twice.
  Future<AssistantResult> _askOnDeviceOrClaude(
    String question,
    void Function(String lensText)? onProgress,
    bool Function()? isCurrent,
  ) async {
    final outcome = await _askOnDevice(question, onProgress, isCurrent);
    final problem = outcome.problem;
    if (problem == null) return outcome.result!;
    if (problem != AiCoreProblem.cancelled &&
        outcome.asked == 0 &&
        isCurrent?.call() != false &&
        await canFallBackToClaude()) {
      debugPrint('AssistantService: AICore could not answer '
          '(${problem.name}), asking Claude');
      return _askClaude(question, onProgress, isCurrent);
    }
    return AssistantFailure(problem.lensText);
  }

  /// Asks Gemini Nano through AICore, letting it put yes/no questions to
  /// the wearer — at most [WearerQuestions.maxPerRequest], one at a time —
  /// before it answers.
  ///
  /// Ends with a result for the lens, or with why AICore gave none and how
  /// many questions the wearer had been asked by then.
  Future<_OnDeviceOutcome> _askOnDevice(
    String question,
    void Function(String lensText)? onProgress,
    bool Function()? isCurrent,
  ) async {
    _expireThread();
    var asked = 0;

    // Said plainly before anything is tried: "download the model" is
    // something the wearer can do, "could not answer" is not.
    switch (await AiCore.instance.status()) {
      case AiCoreStatus.available:
        break;
      case AiCoreStatus.downloadable:
        return const _OnDeviceOutcome.failed(AiCoreProblem.notDownloaded, 0);
      case AiCoreStatus.downloading:
        return const _OnDeviceOutcome.failed(AiCoreProblem.downloading, 0);
      case AiCoreStatus.unavailable:
        return const _OnDeviceOutcome.failed(AiCoreProblem.unavailable, 0);
    }

    final base = await prompt();
    final language = (await VoskModelManager.chosen()).language;
    final width = LensTextWidth.current;
    final exchange = <AiCoreMessage>[(fromModel: false, text: question)];

    // Each round either asks the wearer one question or ends; the last one
    // is told not to ask, and asking anyway ends it too.
    for (var round = 0; round <= WearerQuestions.maxPerRequest; round++) {
      final mayAsk = asked < WearerQuestions.maxPerRequest;
      final String raw;
      try {
        raw = await AiCore.instance.generate(
          system: onDeviceSystemPrompt(
            base: base,
            language: language,
            width: width,
            mayAsk: mayAsk,
          ),
          messages: [
            for (final past in _onDeviceExchanges) ...past.messages,
            ...exchange,
          ],
          temperature: onDeviceTemperature,
          maxOutputTokens: onDeviceMaxTokens,
          timeout: timeout,
        );
      } on AiCoreException catch (e) {
        debugPrint('AssistantService: AICore failed: $e');
        return _OnDeviceOutcome.failed(e.problem, asked);
      }

      switch (OnDeviceReply.parse(raw)) {
        case OnDeviceQuestion(question: final asking):
          if (!mayAsk) {
            return _OnDeviceOutcome.failed(AiCoreProblem.keptAsking, asked);
          }
          // Nobody is waiting on this request any more: its question is
          // not shown, and it ends here, kept out of the thread.
          if (isCurrent?.call() == false) {
            return _OnDeviceOutcome.done(
                AssistantFailure(YesNoRefusal.superseded.explanation));
          }
          final heard =
              await _putOnDeviceQuestion(asking, width, onProgress);
          asked++;
          exchange
            ..add((fromModel: true, text: '$askMarker $asking'))
            ..add((fromModel: false, text: heard.reply));
          // No answer means nothing is done, whatever the model would make
          // of it: settled here rather than left to a small model.
          if (heard.unanswered) {
            const text = 'No answer, nothing was confirmed.';
            _keepOnDevice(exchange, text);
            return const _OnDeviceOutcome.done(AssistantAnswer(text));
          }
        case OnDeviceAnswer(:final text):
          final answer = shorten(text);
          if (answer.isEmpty) {
            return _OnDeviceOutcome.failed(AiCoreProblem.empty, asked);
          }
          _keepOnDevice(exchange, answer);
          return _OnDeviceOutcome.done(AssistantAnswer(answer));
      }
    }
    return _OnDeviceOutcome.failed(AiCoreProblem.keptAsking, asked);
  }

  /// Ends [exchange] with [answer] as shown, and keeps it for a follow-up.
  void _keepOnDevice(List<AiCoreMessage> exchange, String answer) {
    exchange.add((fromModel: true, text: answer));
    _onDeviceExchanges.add((at: now(), messages: exchange));
    if (_onDeviceExchanges.length > claudeExchangesKept) {
      _onDeviceExchanges.removeRange(
          0, _onDeviceExchanges.length - claudeExchangesKept);
    }
  }

  /// Puts the on-device model's question to the wearer, under the same
  /// rules as Claude's: closed, whole on the lens, never asked in silent
  /// mode. Returns the turn that goes back to the model, and whether the
  /// wearer was asked and gave no answer.
  Future<({String reply, bool unanswered})> _putOnDeviceQuestion(
    String question,
    int width,
    void Function(String lensText)? onProgress,
  ) async {
    const notAsked = 'Not asked, nothing was confirmed';
    if (!WearerQuestions.looksClosed(question)) {
      return (
        reply: '$notAsked: only a question answered by yes or no can be '
            'asked. Answer now.',
        unanswered: false,
      );
    }
    final shown = WearerQuestions.forLens(question, width: width);
    if (shown == null) {
      return (
        reply: '$notAsked: ${YesNoRefusal.tooLong.explanation}',
        unanswered: false,
      );
    }
    YesNoResult? result;
    try {
      result = await askWearer(shown);
    } on YesNoNotAsked catch (e) {
      return (reply: '$notAsked: ${e.reason.explanation}', unanswered: false);
    } catch (e) {
      // Whatever went wrong on the glasses, "no answer" is what the wearer
      // experienced.
      debugPrint('AssistantService: the yes/no question failed: $e');
    }
    onProgress?.call(WearerQuestions.progressText(shown, result));
    return (
      reply: 'The wearer answered: ${WearerQuestions.resultText(result)}',
      unanswered: result == null,
    );
  }

  /// Asks Home Assistant's conversation agent — the one chosen, or the
  /// model it runs — inside the current thread, so questions chain.
  ///
  /// When the agent answers with a closed question — "Shall I turn off all
  /// the lights?" — the wearer is asked it through the yes/no service and
  /// their "oui" or "non" goes back in the same thread, so the action is
  /// confirmed without a second long press. An open question, or one the
  /// wearer leaves unanswered, is shown as it is: the thread stays open
  /// and they can still reply by voice.
  Future<AssistantResult> askHomeAssistant(
    String question, {
    void Function(String lensText)? onProgress,
    bool Function()? isCurrent,
  }) async {
    _expireThread();
    final house = HomeAssistantService.singleton;
    final agent = await resolvedHaAgent();
    final width = LensTextWidth.current;

    var result = await house.converse(
      question,
      agentId: agent,
      conversationId: _houseConversation,
    );

    for (var asked = 0;; asked++) {
      switch (result) {
        case HaFailure(:final reason):
          return AssistantFailure(reason);
        case final HaOk ok:
          _houseConversation = ok.conversationId ?? _houseConversation;
          _lastHouseExchange = now();
          if (asked >= WearerQuestions.maxPerRequest || !wantsYesNo(ok)) {
            return AssistantAnswer(shorten(ok.text));
          }

          final shown =
              WearerQuestions.houseQuestionForLens(ok.text, width: width);
          // A question the wearer never read: the thread is let go, so a
          // "oui" dictated later cannot confirm it either.
          if (shown == null) return _notAsked(YesNoRefusal.tooLong);
          if (isCurrent?.call() == false) {
            return _notAsked(YesNoRefusal.superseded);
          }
          YesNoResult? answer;
          try {
            // Not by the head: its yes is inferred from a movement, and a
            // glance down and back up can make one. Good enough to tell
            // Claude which city was meant, not to open a lock.
            answer = await askWearer(shown, head: false);
          } on YesNoNotAsked catch (e) {
            return _notAsked(e.reason);
          } catch (e) {
            debugPrint('AssistantService: the yes/no question failed: $e');
          }
          onProgress?.call(WearerQuestions.progressText(shown, answer));
          if (answer == null) {
            // Nothing is sent: Home Assistant keeps waiting, and a reply by
            // voice within the follow-up window still lands in the thread.
            return AssistantAnswer(LensText.noAnswerNothingConfirmed.text);
          }

          final language = (await VoskModelManager.chosen()).language;
          result = await house.converse(
            WearerQuestions.replyWord(answer.answer, language),
            agentId: agent,
            conversationId: _houseConversation,
          );
      }
    }
  }

  AssistantAnswer _notAsked(YesNoRefusal reason) {
    _houseConversation = null;
    return AssistantAnswer(reason.lensText);
  }

  /// Whether a Home Assistant answer is a question for the yes/no service.
  ///
  /// Home Assistant flags an answer that expects a reply; an agent that says
  /// it does not is taken at its word. Older versions say nothing, and then
  /// the wording alone decides.
  @visibleForTesting
  static bool wantsYesNo(HaOk answer) =>
      answer.continueConversation != false &&
      WearerQuestions.looksClosed(answer.text);
}

/// A decoded Claude response, told apart from a failure by its type.
class _ClaudeReply {
  final Map<String, dynamic> body;
  const _ClaudeReply(this.body);
}

/// How a request to the on-device model ended: a result for the lens, or
/// the reason AICore gave none — and, either way, how many questions the
/// wearer had been asked.
class _OnDeviceOutcome {
  final AssistantResult? result;
  final AiCoreProblem? problem;
  final int asked;

  const _OnDeviceOutcome.done(AssistantResult this.result)
      : problem = null,
        asked = 0;
  const _OnDeviceOutcome.failed(AiCoreProblem this.problem, this.asked)
      : result = null;
}

/// What the on-device model replied: a question for the wearer, or its
/// answer.
sealed class OnDeviceReply {
  const OnDeviceReply();

  /// The `ASK:` line, wherever it is, makes the reply a question: the
  /// model was told to write nothing else, and a small one sometimes leads
  /// up to it anyway. Markdown and quotes around the question are dropped,
  /// a missing question mark added. An `ASK:` with nothing after it is
  /// removed and the rest read as the answer, as is an "Answer:" label
  /// copied from the format.
  static OnDeviceReply parse(String raw) {
    var rest = raw;
    final match = _ask.firstMatch(raw);
    if (match != null) {
      var question = match
          .group(1)!
          .replaceAll(RegExp(r'[*_`"«»“”]'), '')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (question.isNotEmpty) {
        if (!question.endsWith('?')) question = '$question?';
        return OnDeviceQuestion(question);
      }
      rest = raw.replaceRange(match.start, match.end, '');
    }
    return OnDeviceAnswer(rest.trim().replaceFirst(_answerLabel, '').trim());
  }

  /// `ASK:` in capitals, at the start of a line or after a space or some
  /// markdown, and the rest of that line — never the next one.
  static final RegExp _ask =
      RegExp(r'(?:^|[\s*_>`#-])ASK[ \t]*[:：][ \t]*(.*)$', multiLine: true);

  static final RegExp _answerLabel = RegExp(
      r'^[*_]*(?:answer|réponse|reponse)[*_ \t]*[:：][*_ \t]*',
      caseSensitive: false);
}

class OnDeviceQuestion extends OnDeviceReply {
  final String question;
  const OnDeviceQuestion(this.question);
}

class OnDeviceAnswer extends OnDeviceReply {
  final String text;
  const OnDeviceAnswer(this.text);
}
