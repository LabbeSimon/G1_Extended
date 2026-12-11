import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/services/assistant_service.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/even_ai_screen.dart';
import 'package:g1_extended/services/home_assistant_service.dart';
import 'package:g1_extended/services/message_replies.dart';
import 'package:g1_extended/services/notes_library.dart';
import 'package:g1_extended/services/voice_command_runner.dart';
import 'package:g1_extended/services/voice_commands.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// A single piece of dictated text, kept on the device.
class Dictation {
  final String text;
  final DateTime capturedAt;
  final DictationSource source;

  /// The stored audio this text came from, when there is one.
  ///
  /// Text is a lossy summary of what was said — a name misheard, a word
  /// the model did not know. Keeping the link means the recording can
  /// always be played back and settled by ear.
  final String? recordingId;

  const Dictation({
    required this.text,
    required this.capturedAt,
    required this.source,
    this.recordingId,
  });

  bool get hasAudio => recordingId != null;

  Map<String, dynamic> toMap() => {
        'text': text,
        'capturedAt': capturedAt.toIso8601String(),
        'source': source.name,
        if (recordingId != null) 'recordingId': recordingId,
      };

  static Dictation fromMap(Map map) => Dictation(
        text: map['text'] as String? ?? '',
        capturedAt:
            DateTime.tryParse(map['capturedAt'] as String? ?? '') ??
                DateTime.now(),
        source: DictationSource.values.firstWhere(
          (s) => s.name == map['source'],
          orElse: () => DictationSource.glasses,
        ),
        recordingId: map['recordingId'] as String?,
      );
}

enum DictationSource { glasses, phone }

/// Where a question from the left temple's hold goes.
sealed class QuestionRoute {
  const QuestionRoute();
}

/// Something the phone does itself: reply, dial, the forecast, the house.
class QuestionCommand extends QuestionRoute {
  const QuestionCommand(this.command);
  final VoiceCommandMatch command;
}

/// A reply to a message, confirmed on the lens before it leaves: to
/// [target] when the hold came right after it, otherwise to whichever the
/// words name.
class QuestionReply extends QuestionRoute {
  const QuestionReply([this.target]);
  final ReplyableMessage? target;
}

/// The assistant chosen in the settings: Claude, AICore or Home Assistant.
class QuestionForAssistant extends QuestionRoute {
  const QuestionForAssistant();
}

/// Home Assistant's conversation agent, connected with the assistant off.
class QuestionForHouse extends QuestionRoute {
  const QuestionForHouse();
}

/// Nobody to ask: the lens says so and the question is kept.
class QuestionWithNoAssistant extends QuestionRoute {
  const QuestionWithNoAssistant();
}

/// Asks an assistant [question]; [progress] and [isCurrent] as in
/// [AssistantService.ask].
typedef AskAssistant = Future<AssistantResult> Function(
  String question,
  void Function(String lensText) progress,
  bool Function() isCurrent,
);

/// Replies to a message as asked in a transcript; see
/// [AssistantService.replyToMessage].
typedef ReplyToMessage = Future<AssistantResult> Function(
  String transcript,
  ReplyableMessage? target,
  void Function(String lensText) progress,
  bool Function() isCurrent,
);

/// What [DictationService] reaches outside itself for. Replaced in tests,
/// so where a transcript goes can be checked without glasses, a network or
/// a key.
@visibleForTesting
class DictationOutlets {
  const DictationOutlets({
    this.assistantConfigured = _assistantConfigured,
    this.houseConfigured = _houseConfigured,
    this.askAssistant = _askAssistant,
    this.askHouse = _askHouse,
    this.runCommand = _runCommand,
    this.showText = _showText,
    this.closeLens = _closeLens,
    this.replyShortcut = _replyShortcut,
    this.replyToMessage = _replyToMessage,
  });

  final Future<bool> Function() assistantConfigured;
  final Future<bool> Function() houseConfigured;
  final AskAssistant askAssistant;
  final AskAssistant askHouse;
  final Future<String> Function(VoiceCommandMatch command) runCommand;
  final Future<void> Function(String text) showText;
  final Future<void> Function() closeLens;

  /// The message a hold started at that moment answers, if any.
  final Future<ReplyableMessage?> Function(DateTime pressedAt) replyShortcut;
  final ReplyToMessage replyToMessage;

  static Future<ReplyableMessage?> _replyShortcut(DateTime pressedAt) =>
      MessageReplies.singleton.shortcutTarget(pressedAt);

  static Future<AssistantResult> _replyToMessage(
          String transcript,
          ReplyableMessage? target,
          void Function(String) progress,
          bool Function() isCurrent) =>
      AssistantService.singleton.replyToMessage(transcript,
          target: target, onProgress: progress, isCurrent: isCurrent);

  static Future<bool> _assistantConfigured() =>
      AssistantService.singleton.isConfigured();

  static Future<bool> _houseConfigured() =>
      HomeAssistantService.singleton.isConfigured();

  static Future<AssistantResult> _askAssistant(String question,
          void Function(String) progress, bool Function() isCurrent) =>
      AssistantService.singleton
          .ask(question, onProgress: progress, isCurrent: isCurrent);

  static Future<AssistantResult> _askHouse(String question,
          void Function(String) progress, bool Function() isCurrent) =>
      AssistantService.singleton.askHomeAssistant(question,
          onProgress: progress, isCurrent: isCurrent);

  static Future<String> _runCommand(VoiceCommandMatch command) =>
      VoiceCommandRunner.singleton.run(command);

  static Future<void> _showText(String text) =>
      BluetoothManager.singleton.sendPriorityText(text);

  static Future<void> _closeLens() async {
    if (!await EvenAiScreen.singleton.close()) {
      // The lens still shows the AI screen or the text: no session to end
      // (a text sent outside one, which status 0 does not close), or one
      // that would not end. `18` closes either.
      await BluetoothManager.singleton
          .sendCommandToGlasses(ClearScreen.buildCommand());
    }
  }
}

/// Receives recognised speech and sends it where the gesture meant it to
/// go: the left temple's hold asks the assistant, the right temple's
/// QuickNote becomes a note. Either way it is kept in a local history the
/// wearer can read back on the phone.
class DictationService {
  DictationService._internal();
  static final DictationService singleton = DictationService._internal();
  factory DictationService() => singleton;

  @visibleForTesting
  DictationOutlets outlets = const DictationOutlets();

  static const String _boxName = 'dictations';

  /// Where the touchpad's choice of microphone is kept.
  static const String glassesMicrophoneKey = 'use_glasses_microphone';

  /// Whether the touchpad dictates through the glasses microphone.
  ///
  /// The default, because that path records first and transcribes once the
  /// touchpad is released, on the phone, with the offline model: what was
  /// said exists before anything can go wrong with the text, as with Even AI
  /// in the official app. The phone microphone is the other choice —
  /// Android's own recogniser, live, with nothing recorded.
  static Future<bool> usesGlassesMicrophone() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(glassesMicrophoneKey) ?? true;
  }
  static const int _maxEntries = 200;

  final StreamController<Dictation> _controller =
      StreamController<Dictation>.broadcast();

  /// Bumped on every lens message, so a scheduled clear only fires if nothing
  /// newer has been shown since.
  int _displayToken = 0;

  /// Emits every new dictation as it is captured.
  Stream<Dictation> get stream => _controller.stream;

  /// Handles a finished transcript.
  ///
  /// The hold that captured it decides where it goes: the left temple's
  /// (the live capture, and the wake word) asks the assistant; the right
  /// temple's, the firmware's QuickNote fetched afterwards, is a note
  /// ([saveAsNote]) and never reaches an assistant.
  Future<void> record(
    String text, {
    DictationSource source = DictationSource.glasses,
    bool saveAsNote = false,
    String? recordingId,
    bool interactive = true,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      debugPrint('DictationService: empty transcript, ignoring');
      return;
    }
    // What the app itself writes on the lens follows the language chosen
    // in the app's screens, read fresh in this isolate.
    await LensStrings.load();

    // A quick note recorded on the glasses becomes a note, and a note is
    // content, not conversation: no command parsing, no assistant. Someone
    // dictating "call the plumber tomorrow" into their shopping list wants
    // those words kept, not a phone call placed.
    if (saveAsNote) {
      await _saveAsNote(trimmed, source, recordingId, interactive);
      return;
    }

    switch (await routeQuestion(trimmed, interactive: interactive)) {
      case QuestionCommand(:final command):
        await _runCommand(command);
      case QuestionReply(:final target):
        await _askAndShow(
          trimmed,
          source,
          recordingId,
          (question, progress, isCurrent) =>
              outlets.replyToMessage(question, target, progress, isCurrent),
        );
      case QuestionForAssistant():
        await _askAndShow(
            trimmed, source, recordingId, outlets.askAssistant);
      case QuestionForHouse():
        await _askAndShow(trimmed, source, recordingId, outlets.askHouse);
      case QuestionWithNoAssistant():
        // Nobody to ask. The lens says so rather than showing the words
        // back, which looked like the hold had done its job; the question
        // is kept, so nothing said is lost.
        await _show(LensText.noAssistant.text, clearAfter: interactive);
        await _remember(Dictation(
          text: trimmed,
          capturedAt: DateTime.now(),
          source: source,
          recordingId: recordingId,
        ));
    }
  }

  /// Where a question goes. The left temple's hold always asks.
  ///
  /// Only what the phone does itself, and a model could not, is done here
  /// without one: reply to a message, dial, the forecast it already has,
  /// clearing the lens, the house when it is connected. A phrase that
  /// starts like a note ("note que…", "remember…") is a question like any
  /// other: notes are the right temple's.
  ///
  /// A reply to a message is its own route, whatever assistant is chosen:
  /// asked for in words ("réponds à Marc que…"), or by a hold that starts
  /// within [MessageReplies.shortcutWindow] of a message arriving, which
  /// answers that message — unless the words are another of the phone's
  /// commands (the forecast, a call).
  @visibleForTesting
  Future<QuestionRoute> routeQuestion(
    String text, {
    bool interactive = true,
  }) async {
    final command = VoiceCommands.parse(text);
    final pressedAt = _pressedAt;
    _pressedAt = null;
    if (interactive &&
        pressedAt != null &&
        (command == null ||
            command.kind == VoiceCommandKind.reply ||
            command.kind == VoiceCommandKind.note)) {
      final target = await outlets.replyShortcut(pressedAt);
      if (target != null) return QuestionReply(target);
    }
    if (command?.kind == VoiceCommandKind.reply) return const QuestionReply();

    if (command != null &&
        command.kind != VoiceCommandKind.note &&
        await _isActionable(command)) {
      return QuestionCommand(command);
    }

    // Claude, AICore or Home Assistant, as chosen in the settings.
    if (await outlets.assistantConfigured()) {
      return const QuestionForAssistant();
    }

    // Home Assistant's conversation agent is a general assistant, not a
    // switch panel: with an LLM behind it, it answers a question as readily
    // as it turns off a lamp. Connected with the assistant off, it is the
    // one asked rather than nobody.
    if (await outlets.houseConfigured()) return const QuestionForHouse();

    return const QuestionWithNoAssistant();
  }

  Future<void> _saveAsNote(
    String text,
    DictationSource source, [
    String? recordingId,
    bool interactive = true,
  ]) async {
    await NotesLibrary.singleton.create(
      title: 'Note',
      body: text,
      // A slot if one is going spare; never at the cost of evicting
      // something already pinned.
      pinIfPossible: true,
    );

    // A note fetched in the background was not asked for at this moment:
    // closing the lens after it could end whatever the wearer is doing.
    // Its text page closes by itself (status 0x40).
    await _show(noteConfirmation(text), clearAfter: interactive);

    await _remember(Dictation(
      text: text,
      capturedAt: DateTime.now(),
      source: source,
      recordingId: recordingId,
    ));
  }

  /// "Note saved", then the start of the note: two lines of it at most.
  @visibleForTesting
  static String noteConfirmation(String text) {
    final start = LensLayout.fit(text,
        width: LensZone.screen.width, maxLines: LensZone.screen.lines);
    return '${LensText.noteSaved.text}\n$start';
  }

  /// Whether a recognised command can actually be carried out.
  ///
  /// "Turn off the hall light" looks like a house command whether or not a
  /// house is connected. When one is not, the phrase is better treated as
  /// an ordinary question — the assistant may well know what to say about
  /// it — than answered with a setup instruction nobody asked for.
  Future<bool> _isActionable(VoiceCommandMatch command) async {
    if (command.kind != VoiceCommandKind.house) return true;
    return outlets.houseConfigured();
  }

  Future<void> _runCommand(VoiceCommandMatch command) async {
    final outcome = await outlets.runCommand(command);
    if (outcome.isEmpty) return;

    await _show(outcome);

    await _remember(Dictation(
      text: outcome,
      capturedAt: DateTime.now(),
      source: DictationSource.glasses,
    ));
  }

  /// The clock; replaced in tests.
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  /// When the capture being answered started: a hold right after a message
  /// arrives answers it. Taken by the first transcript after it.
  DateTime? _pressedAt;

  /// Bumped by every capture the wearer starts. An answer that arrives for
  /// an older one is kept in the history but not shown: it would land in
  /// the middle of the newer question, and its close would cut that short.
  int _session = 0;

  /// A capture is starting. Whatever close was scheduled for the previous
  /// answer must not land in the middle of this one — asking again while an
  /// answer is still up is the normal way to chain questions.
  void beginSession() {
    _session++;
    _displayToken++;
    _pressedAt = now();
    // The messages that may end this capture ("Nothing understood") are
    // written in the language chosen meanwhile in the app's screens.
    unawaited(LensStrings.load());
  }

  /// The capture ended with nothing to show: nothing heard, nothing
  /// understood, a failure already logged. The AI screen the long press
  /// opened is still up and would stay there; close it shortly.
  void endSession() =>
      _scheduleClose(++_displayToken, const Duration(seconds: 2));

  /// A message for the lens, during a capture, that closes once read.
  Future<void> showOnLens(String text) => _show(text);

  /// Shows [text] on the lens and, unless told otherwise, closes it once
  /// there has been time to read it.
  ///
  /// The glasses hold whatever was last sent until something ends it: left
  /// alone, an answer or a confirmation stays on the lens for good. Clearing
  /// the text was not enough either — the AI screen the long press opened
  /// stayed up, empty, with its scroll bar. The official app ends the session
  /// with status 0 (its exitAI) a few seconds after the answer; this does the
  /// same, timed to how much there is to read.
  Future<void> _show(String text, {bool clearAfter = true}) async {
    final token = ++_displayToken;
    try {
      await outlets.showText(text);
    } catch (e) {
      debugPrint('DictationService: could not display on glasses: $e');
      return;
    }
    if (!clearAfter) return;
    _scheduleClose(
        token, Duration(seconds: (text.length / 8).clamp(8, 20).round()));
  }

  void _scheduleClose(int token, Duration after) {
    final close = outlets.closeLens;
    Future.delayed(after, () async {
      // A newer message, or a new question, took the lens meanwhile.
      if (token != _displayToken) return;
      try {
        await close();
      } catch (e) {
        debugPrint('DictationService: could not close the lens: $e');
      }
    });
  }

  /// Shows the question on the lens, asks [ask], shows the reply.
  ///
  /// The question goes up first: a local model can take several seconds,
  /// and a display that stays blank looks like the touchpad did not
  /// register the press.
  ///
  /// Shared by both assistants: which one is asked changes where the
  /// sentence goes, not what the wearer sees happen. The failure text is
  /// displayed like an answer on purpose — "The token was refused" on the
  /// lens is how someone finds out their setup is wrong, where a silent
  /// return leaves them tapping the temple again.
  ///
  /// The assistant may stop to ask the wearer a yes/no question; once they
  /// have answered, [ask] reports a line saying what was heard, which
  /// stays up — not closed — while the assistant carries on.
  Future<void> _askAndShow(
    String question,
    DictationSource source,
    String? recordingId,
    AskAssistant ask,
  ) async {
    final session = _session;

    // The question stays up while the answer is fetched; the answer replaces
    // it and is what gets closed.
    await _show('$question\n…', clearAfter: false);

    void progress(String lensText) {
      if (session == _session) unawaited(_show(lensText, clearAfter: false));
    }

    final result = await ask(question, progress, () => session == _session);
    final text = switch (result) {
      AssistantAnswer(:final text) => text,
      AssistantFailure(:final reason) => reason,
    };
    if (session == _session) await _show(text);

    await _remember(Dictation(
      text: '$question\n$text',
      capturedAt: DateTime.now(),
      source: source,
      recordingId: recordingId,
    ));
  }

  /// Most recent dictations first.
  Future<List<Dictation>> history() async {
    final box = await _openBox();
    return box.values
        .whereType<Map>()
        .map(Dictation.fromMap)
        .toList()
      ..sort((a, b) => b.capturedAt.compareTo(a.capturedAt));
  }

  Future<void> clearHistory() async {
    final box = await _openBox();
    await box.clear();
  }

  /// Keeps [entry] and tells whoever watches the history.
  Future<void> _remember(Dictation entry) async {
    await _persist(entry);
    if (!_controller.isClosed) _controller.add(entry);
  }

  Future<void> _persist(Dictation entry) async {
    final box = await _openBox();
    await box.add(entry.toMap());

    // Keep the box bounded so a chatty user never fills the device.
    while (box.length > _maxEntries) {
      await box.deleteAt(0);
    }
  }

  Future<Box> _openBox() async =>
      Hive.isBoxOpen(_boxName) ? Hive.box(_boxName) : await Hive.openBox(_boxName);
}
