import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hive/hive.dart';
import 'package:notification_listener_service/notification_event.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/yes_no.dart';
import 'package:g1_extended/services/assistant_questions.dart';
import 'package:g1_extended/services/lens_text_width.dart';
import 'package:g1_extended/services/voice_commands.dart';
import 'package:g1_extended/services/yes_no_service.dart';
import 'package:g1_extended/utils/glasses_text.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// A conversation that can be answered from the glasses: a notification
/// whose app offers a reply action (SMS, WhatsApp, Signal…).
@immutable
class ReplyableMessage {
  const ReplyableMessage({
    required this.key,
    required this.packageName,
    required this.app,
    required this.conversation,
    required this.text,
    required this.at,
    this.sender,
    this.group = false,
    this.answered = false,
  });

  /// Android's key for the notification (user, package, id and tag): what a
  /// reply is aimed at. Never sent to an assistant.
  final String key;
  final String packageName;

  /// The app's name, as the phone shows it.
  final String app;

  /// The person or the group the reply goes to.
  final String conversation;

  /// Who wrote the latest message, in a group; the person, otherwise.
  final String? sender;

  /// The latest message someone else wrote.
  final String text;

  /// When it arrived.
  final DateTime at;

  /// A group conversation: the reply goes to everyone in it.
  final bool group;

  /// The wearer's own reply is the latest message.
  final bool answered;

  /// Who the confirmation names: the conversation, marked when it is a
  /// group.
  String get recipient => group
      ? LensText.replyGroup.fill({'who': conversation})
      : conversation;

  /// The same, with the app: to tell Marc on WhatsApp from Marc by SMS.
  String get recipientWithApp =>
      LensText.replyRecipientIn.fill({'who': recipient, 'source': app});

  static ReplyableMessage? fromMap(Map<Object?, Object?> map) {
    final key = map['key'];
    final at = map['at'];
    if (key is! String || key.isEmpty || at is! int) return null;
    final package = map['package'] as String? ?? '';
    final app = map['app'] as String? ?? package;
    return ReplyableMessage(
      key: key,
      packageName: package,
      app: app,
      conversation: (map['conversation'] as String?) ?? app,
      sender: map['sender'] as String?,
      text: map['text'] as String? ?? '',
      at: DateTime.fromMillisecondsSinceEpoch(at),
      group: map['group'] == true,
      answered: map['answered'] == true,
    );
  }
}

/// How an attempt to reply ended. Only [sent] means a message left.
enum ReplyOutcome {
  sent,

  /// The wearer said no, to the text or to every recipient offered.
  declined,

  /// The wearer was asked and gave no answer.
  unanswered,

  /// The question could not be shown: silent mode, a newer question.
  notAsked,

  /// The question would not fit on the lens whole.
  tooLong,

  /// The text holds a script the lens cannot draw.
  notDisplayable,

  /// Nothing to send was heard.
  nothingToSay,

  /// No message can be answered.
  nothingToReplyTo,

  /// None of the messages comes from the person named.
  nobodyNamed,

  /// The message can no longer be answered: its action is gone.
  gone,

  /// The app's action does not take a typed reply.
  refused,

  /// Something failed on the way.
  failed,
}

/// What became of one reply, and what the lens says about it.
@immutable
class ReplyAttempt {
  const ReplyAttempt(this.outcome, {this.target, this.text, this.refusal, this.named});

  final ReplyOutcome outcome;

  /// The conversation the reply was for, once there was one.
  final ReplyableMessage? target;

  /// The text confirmed and sent, for [ReplyOutcome.sent].
  final String? text;

  /// Why the question was not shown, for [ReplyOutcome.notAsked].
  final YesNoRefusal? refusal;

  /// The name heard, for [ReplyOutcome.nobodyNamed].
  final String? named;

  bool get sent => outcome == ReplyOutcome.sent;

  /// One line for the lens. Every outcome but [ReplyOutcome.sent] says that
  /// nothing was sent.
  String get lensText => switch (outcome) {
        ReplyOutcome.sent =>
          LensText.replySent.fill({'who': target?.recipient ?? ''}),
        ReplyOutcome.declined => LensText.replyNotSent.text,
        ReplyOutcome.unanswered => LensText.replyNoAnswer.text,
        ReplyOutcome.notAsked => (refusal ?? YesNoRefusal.superseded).lensText,
        ReplyOutcome.tooLong => LensText.replyTooLong.text,
        ReplyOutcome.notDisplayable => LensText.replyNotDisplayable.text,
        ReplyOutcome.nothingToSay => LensText.replyWhat.text,
        ReplyOutcome.nothingToReplyTo => LensText.nothingToReplyTo.text,
        ReplyOutcome.nobodyNamed =>
          LensText.replyNobodyNamed.fill({'who': named ?? ''}),
        ReplyOutcome.gone => LensText.replyGone.text,
        ReplyOutcome.refused => LensText.replyRefused.text,
        ReplyOutcome.failed => LensText.couldNotReply.text,
      };
}

/// What was said in a request to reply: to whom, if a name was given, and
/// the words to send.
@immutable
class ReplyWords {
  const ReplyWords({required this.text, this.name, this.addressed = false});

  /// The words after the request, first letter capitalised; empty when
  /// nothing followed it.
  final String text;

  /// The name heard after "réponds à" / "reply to", as spoken.
  final String? name;

  /// The request started with a verb to reply ("réponds", "dis-lui",
  /// "reply"), rather than being the reply itself.
  final bool addressed;

  static const Set<String> _verbs = {
    'reponds', 'repond', 'repondre', 'repondez', 'reponde', 'dis', 'dites',
    'ecris', 'ecrivez', 'reply', 'answer', 'tell', 'write',
  };
  static const Set<String> _pronouns = {
    'lui', 'leur', 'him', 'her', 'them',
  };
  static const Set<String> _to = {'a', 'au', 'to'};
  static const Set<String> _then = {'que', 'that', 'saying', 'with'};

  /// Reads [transcript]. [names] are the people and groups that can be
  /// answered, so that "réponds à Marc Dupont j'arrive" knows where the
  /// name ends. With [afterVerb], the verb was already taken off.
  static ReplyWords parse(
    String transcript, {
    Iterable<String> names = const [],
    bool afterVerb = false,
  }) {
    // "réponds-lui", "dis-leur": the pronoun is a word of its own.
    final spaced = transcript.trim().replaceAllMapped(
        RegExp(r'-(lui|leur)\b', caseSensitive: false),
        (m) => ' ${m.group(1)}');
    final words = spaced.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    String norm(int i) => VoiceCommands.normalise(words[i]);

    var i = 0;
    var addressed = afterVerb;
    if (!afterVerb && words.isNotEmpty && _verbs.contains(norm(0))) {
      addressed = true;
      i = 1;
    }
    if (!addressed) return ReplyWords(text: _capitalised(spaced));

    var expectName = false;
    if (i < words.length && _pronouns.contains(norm(i))) {
      i++;
    } else if (i < words.length && _to.contains(norm(i))) {
      expectName = true;
      i++;
    }

    String? name;
    if (i < words.length && norm(i) != 'que' && norm(i) != 'that') {
      final known = _knownNameAt(words, i, names);
      if (known > 0) {
        name = words.sublist(i, i + known).join(' ');
        i += known;
      } else if (expectName) {
        // Up to "que" when it comes, else the one word.
        var end = i + 1;
        for (var j = i + 1; j < words.length; j++) {
          if (_then.contains(VoiceCommands.normalise(words[j])) ||
              words[j].toLowerCase().startsWith("qu'") ||
              words[j].toLowerCase().startsWith('qu’')) {
            end = j;
            break;
          }
        }
        name = words.sublist(i, end).join(' ');
        i = end;
      }
    }

    if (i < words.length) {
      final lower = words[i].toLowerCase();
      if (_then.contains(VoiceCommands.normalise(words[i]))) {
        i++;
      } else if (lower.startsWith("qu'") || lower.startsWith('qu’')) {
        // "qu'il pleut": the clause is the message.
        words[i] = words[i].substring(3);
      }
    }
    final rest = i < words.length ? words.sublist(i).join(' ') : '';
    return ReplyWords(
      text: _capitalised(rest.replaceFirst(RegExp(r'^[\s,:;]+'), '')),
      name: name == null || name.isEmpty
          ? null
          : name.replaceAll(RegExp(r'[,:;]+$'), ''),
      addressed: true,
    );
  }

  /// How many words from [start] make one of [names], whole or its first
  /// word; 0 when none does.
  static int _knownNameAt(List<String> words, int start, Iterable<String> names) {
    var best = 0;
    for (final name in names) {
      final parts = VoiceCommands.normalise(name)
          .split(' ')
          .where((p) => p.isNotEmpty)
          .toList();
      if (parts.isEmpty) continue;
      var matched = 0;
      while (matched < parts.length &&
          start + matched < words.length &&
          VoiceCommands.normalise(words[start + matched]) == parts[matched]) {
        matched++;
      }
      if (matched > best) best = matched;
    }
    return best;
  }

  static String _capitalised(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return trimmed;
    return trimmed[0].toUpperCase() + trimmed.substring(1);
  }
}

/// Replies to a message from the glasses, by voice, and only once the
/// wearer has said yes to the exact text and the recipient.
///
/// The reply goes out through the notification's own reply action — the
/// RemoteInput a watch or a car fills in — through the message_replies
/// plugin (packages/message_replies). Nothing here sends on its own:
/// [confirmAndSend] is the one way to [_send], and it sends only after a
/// "yes" to a question showing, whole, the recipient and the very text that
/// then leaves. "No", no answer, or a question that could not be shown:
/// nothing is sent, and the lens says so.
class MessageReplies {
  MessageReplies._internal();
  static final MessageReplies singleton = MessageReplies._internal();
  factory MessageReplies() => singleton;

  @visibleForTesting
  static const MethodChannel channel =
      MethodChannel('fr.simonlabbe.g1extended/message_replies');

  /// Messages older than this are not offered.
  static const Duration offerWindow = Duration(hours: 1);

  /// How many conversations an assistant is shown, newest first.
  static const int offered = 5;

  /// A hold that starts within this of a message arriving answers it.
  static const Duration shortcutWindow = Duration(seconds: 20);

  /// Recipients put to the wearer, one after the other, when the request
  /// does not say which conversation it is for.
  static const int maxRecipientQuestions = WearerQuestions.maxPerRequest;

  /// What an assistant is shown of each message, in characters.
  static const int textShown = 160;

  /// The clock; replaced in tests.
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  /// How a confirmation is put to the wearer; replaced in tests.
  @visibleForTesting
  WearerQuestion askWearer = (question, {head = true}) =>
      YesNoService.instance.ask(question, head: head);

  /// Whether the wearer excluded [package] from the glasses: its messages
  /// are not offered either.
  @visibleForTesting
  bool Function(String package) isExcluded = _blocklisted;

  static bool _blocklisted(String package) {
    try {
      if (!Hive.isBoxOpen('notificationBlocklist')) return false;
      return Hive.box('notificationBlocklist').get(package, defaultValue: false) ==
          true;
    } catch (_) {
      return false;
    }
  }

  /// Keeps [notification]'s reply action, if it has one, while it can still
  /// be read: the plugin holds it, in the process every engine shares.
  Future<void> remember(ServiceNotificationEvent notification) async {
    if (notification.canReply != true || notification.hasRemoved == true) {
      return;
    }
    try {
      await channel.invokeMethod<void>('capture');
    } on MissingPluginException {
      // Not on Android, or a build without the plugin.
    } catch (e) {
      debugPrint('MessageReplies: could not keep the reply action: $e');
    }
  }

  /// The conversations that can be answered, newest first: at most
  /// [offered], none older than [offerWindow], none from an excluded app.
  Future<List<ReplyableMessage>> recent() async {
    List<Object?>? raw;
    try {
      raw = await channel.invokeMethod<List<Object?>>('list');
    } on MissingPluginException {
      return const [];
    } catch (e) {
      debugPrint('MessageReplies: could not list the messages: $e');
      return const [];
    }
    final at = now();
    final found = [
      for (final entry in raw ?? const [])
        if (entry is Map)
          if (ReplyableMessage.fromMap(entry) case final message?)
            if (at.difference(message.at) <= offerWindow &&
                !isExcluded(message.packageName))
              message,
    ]..sort((a, b) => b.at.compareTo(a.at));
    return found.take(offered).toList();
  }

  /// The message a hold started at [pressedAt] answers: the newest one, if
  /// it arrived within [shortcutWindow] before and is not answered yet.
  Future<ReplyableMessage?> shortcutTarget(DateTime pressedAt) async {
    final newest = (await recent()).firstOrNull;
    if (newest == null || newest.answered) return null;
    final since = pressedAt.difference(newest.at);
    // A little slack the other way: the two clocks are the phone's, but
    // the post time and the hold are stamped in different processes.
    if (since < const Duration(seconds: -2) || since > shortcutWindow) {
      return null;
    }
    return newest;
  }

  /// [draft] as it would be sent and shown: spaces collapsed, and what the
  /// lens cannot draw as it is turned into what it draws (an emoji into its
  /// text, œ into oe), so the text confirmed is the text sent. Null when it
  /// is empty.
  @visibleForTesting
  static String? sendable(String draft) {
    var text = draft.replaceAll(RegExp(r'\s+'), ' ').trim();
    // Quotes a model wraps its draft in are not part of the message.
    final quoted = RegExp(r'^["«“](.*)["»”]$').firstMatch(text);
    if (quoted != null) text = quoted.group(1)!.trim();
    text = GlassesText.prepare(text).replaceAll(RegExp(r'\s+'), ' ').trim();
    return text.isEmpty ? null : text;
  }

  /// The question that confirms sending [text] to [target].
  static String confirmation(ReplyableMessage target, String text) =>
      LensText.replyConfirm.fill({'who': target.recipient, 'message': text});

  /// Whether the request [transcript] leaves no doubt that [target], picked
  /// among [offered], is the one meant: it was the only one offered, or the
  /// request names it and no other.
  static bool isCertain(
    ReplyableMessage target,
    List<ReplyableMessage> offered,
    String transcript,
  ) {
    if (offered.length == 1 && offered.single.key == target.key) return true;
    final named = offered.where((m) => mentions(transcript, m)).toList();
    return named.length == 1 && named.single.key == target.key;
  }

  /// Whether [transcript] names [message]'s conversation: one of its words
  /// of three letters or more, accents and case aside.
  @visibleForTesting
  static bool mentions(String transcript, ReplyableMessage message) {
    final heard = VoiceCommands.normalise(transcript).split(' ').toSet();
    return VoiceCommands.normalise(message.conversation)
        .split(' ')
        .where((w) => w.length >= 3)
        .any(heard.contains);
  }

  /// Whether [message] is the conversation [name] means: every word of the
  /// name in its conversation's or its sender's name.
  @visibleForTesting
  static bool isNamed(ReplyableMessage message, String name) {
    final wanted = VoiceCommands.normalise(name)
        .split(' ')
        .where((w) => w.isNotEmpty)
        .toList();
    if (wanted.isEmpty) return false;
    final known = VoiceCommands.normalise(
            '${message.conversation} ${message.sender ?? ''}')
        .split(' ')
        .toSet();
    return wanted.every(known.contains);
  }

  /// Replies without a model: "réponds à Marc que j'arrive" sends
  /// "J'arrive" to Marc, once confirmed. With [target] — the message a hold
  /// right after it answers — the request is for that one, and words that
  /// are not a request to reply are the reply itself.
  Future<ReplyAttempt> replyLocally(
    String transcript, {
    ReplyableMessage? target,
    bool afterVerb = false,
  }) async {
    final candidates = target != null ? [target] : await recent();
    if (candidates.isEmpty) {
      return const ReplyAttempt(ReplyOutcome.nothingToReplyTo);
    }
    final words = ReplyWords.parse(
      transcript,
      afterVerb: afterVerb,
      names: [
        for (final c in candidates) ...[
          c.conversation,
          if (c.sender != null) c.sender!,
        ],
      ],
    );
    if (words.text.isEmpty) return const ReplyAttempt(ReplyOutcome.nothingToSay);
    if (target != null) return confirmAndSend(target, words.text);

    var pool = candidates;
    final name = words.name;
    if (name != null) {
      pool = candidates.where((c) => isNamed(c, name)).toList();
      if (pool.isEmpty) {
        return ReplyAttempt(ReplyOutcome.nobodyNamed, named: name);
      }
    }
    return confirmAmong(pool, words.text);
  }

  /// Sends [text] to one of [pool], newest first: straight to the
  /// confirmation when there is one, otherwise after asking the wearer which
  /// — "Reply to Marc (WhatsApp)?" — one at a time, a no moving on to the
  /// next, at most [maxRecipientQuestions].
  Future<ReplyAttempt> confirmAmong(
    List<ReplyableMessage> pool,
    String text,
  ) async {
    if (pool.isEmpty) return const ReplyAttempt(ReplyOutcome.nothingToReplyTo);
    if (pool.length == 1) return confirmAndSend(pool.single, text);
    // Checked before the wearer is asked anything about recipients.
    final early = _unconfirmable(text);
    if (early != null) return early;

    for (final candidate in pool.take(maxRecipientQuestions)) {
      final doubt = await confirmRecipient(candidate);
      if (doubt == null) return confirmAndSend(candidate, text);
      if (doubt.outcome != ReplyOutcome.declined) return doubt;
    }
    return const ReplyAttempt(ReplyOutcome.declined);
  }

  /// Sends [text] to [target], chosen by an assistant: after a question on
  /// the recipient unless [certain].
  Future<ReplyAttempt> confirmChosen(
    ReplyableMessage target,
    String text, {
    required bool certain,
  }) async {
    if (!certain) {
      final early = _unconfirmable(text);
      if (early != null) return early;
      final doubt = await confirmRecipient(target);
      if (doubt != null) return doubt;
    }
    return confirmAndSend(target, text);
  }

  /// Asks whether [target] is the one meant. Null on a yes; otherwise how
  /// it ended, nothing sent.
  Future<ReplyAttempt?> confirmRecipient(ReplyableMessage target) async {
    final question =
        LensText.replyToWho.fill({'who': target.recipientWithApp});
    final answer = await _ask(question, target);
    return answer.$2;
  }

  /// Shows "To Marc: "…" Send?" and sends [draft] to [target] on a yes,
  /// and on nothing else.
  ///
  /// The text sent is the one in the question, character for character:
  /// [sendable] makes it once, the question shows it, and the same string
  /// goes to the plugin. A question that does not fit the lens whole is
  /// not asked, and nothing is sent.
  Future<ReplyAttempt> confirmAndSend(
    ReplyableMessage target,
    String draft,
  ) async {
    final early = _unconfirmable(draft, target: target);
    if (early != null) return early;
    final text = sendable(draft)!;

    final (yes, refused) = await _ask(confirmation(target, text), target);
    if (!yes) return refused!;
    return _send(target, text);
  }

  /// Why [draft] cannot be confirmed — empty, in a script the lens lacks,
  /// too long beside [target]'s name — or null when it can.
  ReplyAttempt? _unconfirmable(String draft, {ReplyableMessage? target}) {
    final flat = draft.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (flat.isEmpty) {
      return ReplyAttempt(ReplyOutcome.nothingToSay, target: target);
    }
    if (!GlassesText.canDisplay(flat)) {
      return ReplyAttempt(ReplyOutcome.notDisplayable, target: target);
    }
    final text = sendable(flat);
    if (text == null) {
      return ReplyAttempt(ReplyOutcome.nothingToSay, target: target);
    }
    final width = LensTextWidth.current;
    final question = target == null
        ? LensText.replyConfirm.fill({'who': '', 'message': text})
        : confirmation(target, text);
    if (!YesNoPrompt.fitsWhole(question, width: width)) {
      return ReplyAttempt(ReplyOutcome.tooLong, target: target);
    }
    return null;
  }

  /// Puts [question] to the wearer, by voice or a temple only: a nod is
  /// inferred from a movement, good enough to pick a city, not to send a
  /// message. True on a yes; otherwise how it ended.
  Future<(bool, ReplyAttempt?)> _ask(
    String question,
    ReplyableMessage target,
  ) async {
    if (!YesNoPrompt.fitsWhole(question, width: LensTextWidth.current)) {
      return (false, ReplyAttempt(ReplyOutcome.tooLong, target: target));
    }
    YesNoResult? result;
    try {
      result = await askWearer(question, head: false);
    } on YesNoNotAsked catch (e) {
      return (
        false,
        ReplyAttempt(ReplyOutcome.notAsked, target: target, refusal: e.reason),
      );
    } catch (e) {
      debugPrint('MessageReplies: the confirmation failed: $e');
      result = null;
    }
    return switch (result?.answer) {
      YesNoAnswer.yes => (true, null),
      YesNoAnswer.no => (
          false,
          ReplyAttempt(ReplyOutcome.declined, target: target),
        ),
      null => (false, ReplyAttempt(ReplyOutcome.unanswered, target: target)),
    };
  }

  /// Hands [text] to the plugin for [target]. Reached only from
  /// [confirmAndSend], after a yes.
  Future<ReplyAttempt> _send(ReplyableMessage target, String text) async {
    try {
      final status = await channel
          .invokeMethod<String>('send', {'key': target.key, 'text': text});
      final outcome = switch (status) {
        'sent' => ReplyOutcome.sent,
        'gone' || 'cancelled' => ReplyOutcome.gone,
        'no_free_text' => ReplyOutcome.refused,
        _ => ReplyOutcome.failed,
      };
      return ReplyAttempt(outcome, target: target, text: text);
    } catch (e) {
      debugPrint('MessageReplies: the reply failed: $e');
      return ReplyAttempt(ReplyOutcome.failed, target: target, text: text);
    }
  }

  /// The messages as an assistant is shown them, one line each, with the
  /// ids it answers with: who, which app, how long ago, the text cut short.
  /// No phone number, no notification key, nothing else.
  static String describe(
    List<ReplyableMessage> offered, {
    required DateTime now,
    String Function(int index) id = idFor,
  }) {
    final lines = <String>[];
    for (var i = 0; i < offered.length; i++) {
      final m = offered[i];
      final minutes = now.difference(m.at).inMinutes;
      final when = minutes < 1 ? 'just now' : '$minutes min ago';
      final who = m.group
          ? '${m.conversation} (group, ${m.app})'
              '${m.sender != null ? ', from ${m.sender}' : ''}'
          : '${m.conversation} (${m.app})';
      final text = m.text.replaceAll(RegExp(r'\s+'), ' ').trim();
      final short = text.length > textShown
          ? '${text.substring(0, textShown)}…'
          : text;
      lines.add('${id(i)} — $who, $when'
          '${m.answered ? ', already answered' : ''}: "$short"');
    }
    return lines.join('\n');
  }

  /// The id an assistant uses for the [index]th message offered.
  static String idFor(int index) => 'm${index + 1}';

  /// The message an assistant's [id] stands for, or null.
  static ReplyableMessage? byId(List<ReplyableMessage> offered, Object? id) {
    if (id is! String) return null;
    final match = RegExp(r'^m(\d+)$').firstMatch(id.trim());
    if (match == null) return null;
    final index = int.parse(match.group(1)!) - 1;
    return index >= 0 && index < offered.length ? offered[index] : null;
  }

  /// The longest reply asked of an assistant, in characters: what leaves
  /// room on the lens for the recipient and "Send?".
  static int maxReplyChars(int width) =>
      LensLayout.charsAbout(width) * (YesNoPrompt.maxQuestionLines - 2);
}

/// The tool Claude replies with, and its rules.
abstract final class ReplyTool {
  static const String toolName = 'reply_to_message';

  /// The tool for the messages [offered]: an id among theirs, and the text.
  static Map<String, dynamic> definition(
    List<ReplyableMessage> offered, {
    required int width,
  }) =>
      {
        'name': toolName,
        'description': 'Replies to one of the messages listed in the system '
            'prompt, through the app that received it. The glasses first show '
            'the wearer the recipient and the exact text, and it is sent only '
            'if they answer yes. Returns "sent" or "not sent: <why>".',
        'input_schema': {
          'type': 'object',
          'properties': {
            'id': {
              'type': 'string',
              'enum': [
                for (var i = 0; i < offered.length; i++)
                  MessageReplies.idFor(i),
              ],
              'description': 'The id of the message to reply to.',
            },
            'text': {
              'type': 'string',
              'description': 'The reply exactly as it will be sent: written '
                  'as the wearer would write it, in the first person, plain '
                  'text, no emoji, under ${MessageReplies.maxReplyChars(width)} '
                  'characters.',
            },
          },
          'required': ['id', 'text'],
          'additionalProperties': false,
        },
      };

  /// What Claude is told when it may reply: the messages, and how.
  static String promptRules(
    List<ReplyableMessage> offered, {
    required String languageName,
    required int width,
    required DateTime now,
  }) =>
      'Messages the wearer can reply to, newest first:\n'
      '${MessageReplies.describe(offered, now: now)}\n'
      'When the wearer asks you to reply to one of them, call $toolName with '
      'its id and the text to send, written as they would write it to that '
      'person, in $languageName unless the message is in another language, '
      'under ${MessageReplies.maxReplyChars(width)} characters, plain text. '
      'Do not answer the message yourself and do not comment on it. If you '
      'cannot tell which one is meant, pick the likeliest: the wearer is '
      'asked to confirm the recipient. If what they ask is not a reply, '
      'answer it and do not call $toolName.';

  /// What the on-device model is told: the messages, and the one line it
  /// answers with.
  static String onDevicePrompt(
    List<ReplyableMessage> offered, {
    required String languageName,
    required int width,
    required DateTime now,
  }) {
    final numbered = MessageReplies.describe(offered,
        now: now, id: (index) => '${index + 1}');
    return 'The wearer wants to reply to one of these messages:\n'
        '$numbered\n'
        'Write the reply exactly as it should be sent, in the first person, '
        'in $languageName, under ${MessageReplies.maxReplyChars(width)} '
        'characters, plain text. Answer with this line only: '
        '$onDeviceMarker <number> | <reply>';
  }

  static const String onDeviceMarker = 'REPLY:';

  /// The message number and the text in the on-device model's
  /// `REPLY: 2 | text` line, or null when it wrote something else.
  static (int, String)? parseOnDevice(String raw) {
    final match = RegExp(r'REPLY\s*[:：]\s*(\d+)\s*[|:–-]\s*(.+)$',
            multiLine: true)
        .firstMatch(raw);
    if (match == null) return null;
    final text = match.group(2)!.replaceAll(RegExp(r'[*_`]'), '').trim();
    if (text.isEmpty) return null;
    return (int.parse(match.group(1)!), text);
  }
}
