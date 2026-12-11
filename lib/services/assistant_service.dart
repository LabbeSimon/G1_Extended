import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/text.dart';
import 'package:g1_extended/services/assistant_questions.dart';
import 'package:g1_extended/services/home_assistant_service.dart';
import 'package:g1_extended/services/lens_text_width.dart';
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

  /// The user's own Home Assistant, through its conversation agent: the
  /// built-in one, or any model added to it — Claude, Ollama — which shows
  /// up there as a `conversation.*` entity.
  homeAssistant,
}

/// Sends a question to an assistant and brings back an answer short enough to
/// read on a lens.
///
/// Two providers, both the user's choice and both off until they turn one on:
/// Claude with a key the user pasted, or their own Home Assistant. A model
/// the user hosts goes through the second — added to Home Assistant, it is
/// one more agent there — so no question need leave their network.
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

  /// One screen of the lens at the widest setting: five lines of forty.
  /// [shorten] fits the lines actually in force, which is never more.
  static const int maxAnswerLength =
      LensLayout.linesPerScreen * TextMessage.charsPerLine;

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
  /// The lens shows [lines] lines of about [width] characters and nothing
  /// scrolls back, so the length limit is given in characters the model can
  /// count, a little under the screen because words do not fill a line.
  /// [language] is the one dictation is set to: the wearer speaks it, and a
  /// French question answered in English is a failure even when correct.
  @visibleForTesting
  static String systemPrompt({
    required String base,
    required String language,
    int width = TextMessage.charsPerLine,
    int lines = LensLayout.linesPerScreen,
  }) {
    final name = _languageNames[language] ?? language;
    final limit = (width * lines * 0.8).round();
    return [
      base.trim(),
      'You are shown on smart glasses whose lens holds $lines lines of about '
          '$width characters. Keep every answer under $limit characters, '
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
    return prefs.getString(_providerKey) == 'ha'
        ? AssistantProvider.homeAssistant
        : AssistantProvider.claude;
  }

  Future<void> setProvider(AssistantProvider value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _providerKey,
      value == AssistantProvider.homeAssistant ? 'ha' : 'claude',
    );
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
  /// connected Home Assistant for the other — switched on or not.
  Future<bool> hasCredentials() async {
    switch (await provider()) {
      case AssistantProvider.claude:
        final key = await apiKey();
        return key != null && key.isNotEmpty;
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
    if (trimmed.isEmpty) return const AssistantFailure('Nothing was heard');
    // Set on the app's screens, perhaps in another isolate than this one.
    await LensTextWidth.load();

    return switch (await provider()) {
      AssistantProvider.claude =>
        _askClaude(trimmed, onProgress, isCurrent),
      AssistantProvider.homeAssistant => askHomeAssistant(trimmed,
          onProgress: onProgress, isCurrent: isCurrent),
    };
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
  }) =>
      {
        'model': model,
        'max_tokens': maxTokens,
        'system': system,
        'tools': [WearerQuestions.toolDefinition],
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
      return const AssistantFailure('No Claude API key set');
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
          return AssistantFailure(YesNoRefusal.superseded.explanation);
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
            ? const AssistantFailure('Claude declined to answer')
            : const AssistantFailure('Empty answer');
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
    return const AssistantFailure('Claude kept asking');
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
          return const AssistantFailure('Unexpected reply');
        }
        return _ClaudeReply(decoded);
      } on TimeoutException {
        return const AssistantFailure('Claude did not answer in time');
      } catch (e) {
        debugPrint('AssistantService: Claude request failed: $e');
        return const AssistantFailure('Could not reach Claude');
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
      401 => 'Claude refused the API key',
      403 => 'This API key may not use $model',
      404 => 'Claude has no model called $model',
      429 => 'Too many questions to Claude, wait a moment',
      500 || 502 || 503 || 504 || 529 => 'Claude is overloaded, ask again',
      _ when message != null => shorten(message),
      _ => 'Claude returned $status',
    });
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
            return const AssistantAnswer('No answer, nothing was confirmed.');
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
    return AssistantAnswer(reason.explanation);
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
