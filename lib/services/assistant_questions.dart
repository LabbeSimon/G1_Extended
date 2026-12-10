import 'package:g1_extended/services/yes_no_service.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// Puts a closed question to the wearer; null when no answer came.
typedef WearerQuestion = Future<YesNoResult?> Function(String question);

/// The one thing the assistant may do besides answering: ask the wearer a
/// question they can settle with a yes or a no.
///
/// The glasses have no keyboard and a two-way choice is all a nod, a shake
/// or a tap can carry, so every question has to be closed. Most of this is
/// therefore about getting the model to ask well — short, one thing at a
/// time, never "A or B?" — and about saying plainly when nobody answered.
abstract final class WearerQuestions {
  /// The tool's name, as Claude calls it.
  static const String toolName = 'ask_yes_no';

  /// Questions one request may ask before the model must answer. Each costs
  /// the wearer a look and up to fifteen seconds; past three, the model is
  /// interrogating rather than checking.
  static const int maxPerRequest = 3;

  /// What the tool returns when nobody answered: timed out, cancelled, the
  /// glasses gone.
  static const String noAnswer = 'no answer';

  /// Lines a question may take on the lens. One short of a screen, so the
  /// question and whatever prompt for the answer sit together.
  static const int questionLines = LensLayout.linesPerScreen - 1;

  /// The tool definition sent with each request.
  static const Map<String, dynamic> toolDefinition = {
    'name': toolName,
    'description': 'Shows one closed question on the wearer\'s smart glasses '
        'and waits about fifteen seconds for them to answer yes or no, by '
        'voice, head or temple tap. Use it only when you need a confirmation '
        'or a choice before you can answer. Returns "yes", "no" or '
        '"$noAnswer".',
    'input_schema': {
      'type': 'object',
      'properties': {
        'question': {
          'type': 'string',
          'description': 'One short question, answerable by yes or no, in '
              'the wearer\'s language. Never "A or B?".',
        },
      },
      'required': ['question'],
      'additionalProperties': false,
    },
  };

  /// How to ask, added to the system prompt whenever the tool is offered.
  ///
  /// The length is given in characters because the model can count those;
  /// two lens lines leave room to read the question at a glance.
  static String promptRules({
    required String languageName,
    int width = 40,
  }) =>
      'When you need the wearer to confirm something, or to choose, before '
      'you can answer, call $toolName. They can only answer yes or no, so '
      'the question must be closed:\n'
      '- one question, under ${width * 2} characters, in $languageName, '
      'plain text;\n'
      '- never "A or B?": to choose between options, ask about the likeliest '
      'one ("The one in Paris?"), then the next if they say no;\n'
      '- unambiguous: yes and no must each mean one thing, so no negative '
      'questions ("Don\'t you want…?").\n'
      'Ask only when the answer changes what you say or do, never to chat. '
      'At most $maxPerRequest questions per request. If the tool returns '
      '"$noAnswer", do nothing that needed the confirmation and say so in a '
      'few words.';

  /// The question in a tool call, or null when it carries none.
  static String? questionFrom(Object? input) {
    final question = input is Map ? input['question'] : null;
    if (question is! String || question.trim().isEmpty) return null;
    return question.trim();
  }

  /// [question] made to fit the lens, in case the model ran long.
  static String forLens(String question, {required int width}) =>
      LensLayout.fit(question, width: width, maxLines: questionLines);

  /// What the tool tells Claude.
  static String resultText(YesNoResult? result) => switch (result?.answer) {
        YesNoAnswer.yes => 'yes',
        YesNoAnswer.no => 'no',
        null => noAnswer,
      };

  /// The `tool_result` block answering the call [toolUseId].
  static Map<String, dynamic> resultBlock(
    String toolUseId,
    YesNoResult? result,
  ) =>
      {
        'type': 'tool_result',
        'tool_use_id': toolUseId,
        'content': resultText(result),
      };

  /// What the lens shows once the wearer has answered, while the model
  /// carries on: the question and what was understood, so a misheard "no"
  /// is caught before the answer arrives.
  static String progressText(String question, YesNoResult? result) {
    final heard = switch (result?.answer) {
      YesNoAnswer.yes => 'Yes',
      YesNoAnswer.no => 'No',
      null => 'No answer',
    };
    return '$question\n$heard…';
  }

  /// The word a conversation agent expects back, in [language].
  static String replyWord(YesNoAnswer answer, String language) =>
      switch ((language, answer)) {
        ('fr', YesNoAnswer.yes) => 'oui',
        ('fr', YesNoAnswer.no) => 'non',
        (_, YesNoAnswer.yes) => 'yes',
        (_, YesNoAnswer.no) => 'no',
      };

  /// Words that open a question needing more than a yes or a no.
  static const Set<String> _openers = {
    // French
    'quel', 'quelle', 'quels', 'quelles', 'lequel', 'laquelle', 'lesquels',
    'lesquelles', 'combien', 'où', 'quand', 'comment', 'pourquoi', 'qui',
    'que', "qu'", 'quoi',
    // English
    'what', 'which', 'where', 'when', 'how', 'why', 'who', 'whom', 'whose',
  };

  /// Words that may come before an opener: "à quelle heure", "in which".
  static const Set<String> _prepositions = {
    'à', 'a', 'de', 'du', 'pour', 'en', 'dans', 'par', 'avec', 'sur',
    'at', 'in', 'for', 'to', 'from', 'with', 'on', 'by',
  };

  /// Whether [text] ends on a question the wearer can settle with yes or
  /// no.
  ///
  /// A conversation agent that wants a confirmation says so in words —
  /// "Shall I turn off all the lights?" — and nothing in the response marks
  /// the question as closed. Asked through the yes/no channel, an open one
  /// ("Which room?") could only be answered wrongly, so only the last
  /// clause is looked at, and anything offering alternatives or opening
  /// with a question word is left for the wearer to answer by voice.
  static bool looksClosed(String text) {
    final trimmed = text.trim();
    if (!trimmed.endsWith('?')) return false;

    final sentences = trimmed
        .substring(0, trimmed.length - 1)
        .split(RegExp(r'[.!?…]\s'));
    final sentence = sentences.last.toLowerCase().trim();
    if (sentence.isEmpty) return false;
    if (RegExp(r'\s(ou|or)\s').hasMatch(' $sentence ')) return false;

    final clause = sentence.split(RegExp(r'[,;:—–]')).last.trim();
    final words = clause
        .replaceAll("’", "'")
        .split(RegExp(r"\s+|(?<=')"))
        .where((w) => w.isNotEmpty)
        .toList();
    if (words.isEmpty) return false;

    var first = words.first;
    if (_prepositions.contains(first) && words.length > 1) first = words[1];
    // "Qu'est-ce que…" splits into "qu'" and "est-ce": open. "Est-ce
    // qu'il…" starts with "est-ce": closed.
    return !_openers.contains(first);
  }
}
