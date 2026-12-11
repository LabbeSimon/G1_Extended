import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/translate.dart';
import 'package:g1_extended/services/glasses_microphone.dart';

/// Writes one frame to the glasses; true when it went out.
typedef CaptionsSend = Future<bool> Function(List<int> frame);

/// Translates a text; null when it cannot.
typedef CaptionsTranslate = Future<String?> Function(String text);

/// Which of the translation screen's two texts a frame fills.
enum CaptionsText {
  /// `0F`, what was said.
  original,

  /// `0D`, its translation.
  translation,
}

/// What reaches the lens, and in which text, during live captions.
///
/// Analysed in the firmware 1.6.6 and verified in emulation (the bench
/// plays speech into the emulated microphone and tilts the emulated head):
/// the translation screen draws one text, not two areas.
///  * From and to the same language, the `0F` text, head level or up, on
///    both lenses. The `0D` text is never drawn: a caption sent there alone
///    leaves the lens on the header and the microphone animation.
///  * From one language to another, the `0D` translation while the head is
///    level, and the `0F` original only while the head is up.
///
/// So a caption goes to `0F` when nothing is translated, and when
/// translating, the original to `0F` and the translation to `0D`; a
/// translation that cannot be had puts the original in `0D` too, so the
/// head-level view is never left empty.
///
/// The glasses show nothing but the header and the animation until a text
/// arrives; when the microphone stays silent, or nothing is recognised, a
/// message in the visible text says so.
class CaptionsSession {
  CaptionsSession({
    required this.display,
    required this.from,
    required this.to,
    required CaptionsSend send,
    CaptionsTranslate? translate,
    this.onTranslation,
    this.silenceLimit = const Duration(seconds: 5),
    this.nothingHeardLimit = const Duration(seconds: 10),
    DateTime Function()? clock,
  })  : _send = send,
        _translate = translate,
        _clock = clock ?? DateTime.now {
    report = CaptionsReport(from: from, to: to, startedAt: _clock());
  }

  /// The frames of this session's screen.
  final Translate display;

  /// Language codes: what is spoken, what is read.
  final String from;
  final String to;

  final CaptionsSend _send;
  final CaptionsTranslate? _translate;
  final DateTime Function() _clock;

  /// Each translation, as it comes, for the phone's screen.
  final void Function(String translation)? onTranslation;

  /// No audio for this long, from the start or since the last packet: the
  /// lens says the microphone is silent.
  final Duration silenceLimit;

  /// Audio but no text for this long from the start: the lens says the
  /// microphone works and nothing was recognised yet.
  final Duration nothingHeardLimit;

  /// What this session did, for the diagnostic report.
  late final CaptionsReport report;

  bool get translating => from != to;

  /// The most of the transcript kept and translated, in characters. The
  /// lens holds about 220.
  static const int transcriptChars = 240;

  String _committed = '';
  String _partial = '';
  DateTime? _lastAudio;
  LensText? _message;
  Timer? _ticker;
  bool _closed = false;

  /// What was heard, finished sentences then the one in progress.
  String get transcript => '$_committed $_partial'.trim();

  /// Starts the checks for a silent microphone and a silent recogniser.
  /// [tick] off leaves [check] to the caller (tests).
  void start({bool tick = true}) {
    report.startedAt = _clock();
    if (tick) {
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) => check());
    }
  }

  /// The glasses microphone changed state.
  void microphone(MicrophoneState state) {
    report.microphone = state.name;
    if (state == MicrophoneState.live) report.microphoneLive = true;
    if (state == MicrophoneState.refused) _showMessage(LensText.captionsNoAudio);
  }

  /// [packets] microphone packets were drained, decoding to [pcmBytes].
  void audio({required int packets, required int pcmBytes}) {
    if (packets <= 0) return;
    final now = _clock();
    report.firstAudioAt ??= now;
    report.audioPackets += packets;
    report.pcmBytes += pcmBytes;
    _lastAudio = now;
  }

  /// The recogniser heard [text]; [isFinal] closes the sentence.
  ///
  /// [revises]: [text] is a better hearing of a sentence already closed,
  /// Home Assistant's after Vosk's. It takes that sentence's place in the
  /// transcript if it is still there, and is dropped otherwise: a sentence
  /// scrolled off the lens is not brought back.
  Future<void> heard(String text, {bool isFinal = false, String? revises}) async {
    final trimmed = text.trim();
    if (_closed || trimmed.isEmpty) return;
    if (revises != null) {
      final at = _committed.lastIndexOf(revises.trim());
      if (at < 0) return;
      report.revisions++;
      _committed = _tail(_committed.replaceRange(
          at, at + revises.trim().length, trimmed));
      report.transcriptLength = transcript.length;
      _message = null;
      await _show(_tail(transcript));
      return;
    }
    report.texts++;
    if (isFinal) report.sentences++;
    if (trimmed.length > report.longestText) {
      report.longestText = trimmed.length;
    }
    if (isFinal) {
      _committed = _tail('$_committed $trimmed');
      _partial = '';
    } else {
      _partial = trimmed;
    }
    report.transcriptLength = transcript.length;
    _message = null;
    await _show(_tail(transcript));
  }

  /// Puts a lens message up when the microphone or the recogniser has said
  /// nothing for too long. Called every second once started.
  void check() {
    if (_closed) return;
    final now = _clock();
    final lastAudio = _lastAudio;
    final silentSince = lastAudio ?? report.startedAt;
    if (now.difference(silentSince) >= silenceLimit) {
      _showMessage(LensText.captionsNoAudio);
      return;
    }
    if (lastAudio != null &&
        report.texts == 0 &&
        now.difference(report.startedAt) >= nothingHeardLimit) {
      _showMessage(LensText.captionsNothingHeard);
    }
  }

  /// Stops the checks and drops what was not written yet.
  void close() {
    if (_closed) return;
    _closed = true;
    _ticker?.cancel();
    _ticker = null;
    _pending.clear();
    _toTranslate = null;
    report.endedAt = _clock();
  }

  /// Completes once every text asked for has been written.
  Future<void> get idle async {
    while (_pumping != null || _translating != null) {
      await _pumping;
      await _translating;
    }
  }

  void _showMessage(LensText message) {
    if (_message == message || _closed) return;
    _message = message;
    report.lensMessages.add(message.name);
    final laid = Translate.layout(message.text);
    _queue(CaptionsText.original, laid);
    if (translating) _queue(CaptionsText.translation, laid);
  }

  Future<void> _show(String text) async {
    final laid = Translate.layout(text);
    _queue(CaptionsText.original, laid);
    if (translating) _translateLatest(text);
  }

  // Translation: one at a time, the latest text once the one in flight is
  // done. A debounce never fired while someone kept talking.
  String? _toTranslate;
  Future<void>? _translating;

  void _translateLatest(String text) {
    _toTranslate = text;
    _translating ??= _translateLoop().whenComplete(() {
      _translating = null;
      // Asked for between the loop's last look and its end.
      final late = _toTranslate;
      if (late != null && !_closed) _translateLatest(late);
    });
  }

  Future<void> _translateLoop() async {
    while (_toTranslate != null && !_closed) {
      final text = _toTranslate!;
      _toTranslate = null;
      String? translated;
      try {
        translated = await _translate?.call(text);
      } catch (e) {
        debugPrint('CaptionsSession: translation failed: $e');
      }
      if (_closed) return;
      if (translated == null || translated.trim().isEmpty) {
        report.translationFailures++;
        // Head level shows the translation only: the original there is
        // better than an empty lens.
        _queue(CaptionsText.translation, Translate.layout(text));
      } else {
        report.translations++;
        onTranslation?.call(translated);
        _queue(CaptionsText.translation, Translate.layout(translated));
      }
    }
  }

  // Writing: one text at a time, in order, and for each text only the
  // latest version. Every partial result used to be written as it came, a
  // few a second, each waiting for the right temple's answer.
  final Map<CaptionsText, String> _pending = {};
  Future<void>? _pumping;

  void _queue(CaptionsText which, String text) {
    if (_closed) return;
    _pending[which] = text;
    _startPump();
  }

  void _startPump() {
    _pumping ??= _pump().whenComplete(() {
      _pumping = null;
      if (_pending.isNotEmpty && !_closed) _startPump();
    });
  }

  Future<void> _pump() async {
    while (_pending.isNotEmpty && !_closed) {
      final which = _pending.keys.first;
      final text = _pending.remove(which)!;
      final frames = which == CaptionsText.original
          ? display.buildOriginalCommand(text)
          : display.buildTranslatedCommand(text);
      for (final frame in frames) {
        final ok = await _send(frame);
        report.countFrame(frame[0], ok: ok);
        if (!ok) break;
      }
    }
  }

  /// The last [transcriptChars] characters of [text], from a word start.
  static String _tail(String text) {
    final trimmed = text.trim();
    if (trimmed.length <= transcriptChars) return trimmed;
    final cut = trimmed.substring(trimmed.length - transcriptChars);
    final space = cut.indexOf(' ');
    return space < 0 ? cut : cut.substring(space + 1);
  }
}

/// What one live-captions session did, as the diagnostic report shows it.
/// Counts and lengths only: never what was said.
class CaptionsReport {
  CaptionsReport({
    required this.from,
    required this.to,
    required this.startedAt,
  });

  final String from;
  final String to;
  DateTime startedAt;
  DateTime? endedAt;

  /// The last state of the glasses microphone, and whether a packet ever
  /// came (the only proof it opened).
  String microphone = MicrophoneState.closed.name;
  bool microphoneLive = false;

  DateTime? firstAudioAt;
  int audioPackets = 0;
  int pcmBytes = 0;

  /// Drains whose audio could not be decoded.
  int decodeFailures = 0;

  /// Texts from the recogniser, sentences it closed, the longest text and
  /// the transcript's length now, in characters.
  int texts = 0;
  int sentences = 0;
  int longestText = 0;
  int transcriptLength = 0;

  int translations = 0;
  int translationFailures = 0;

  /// Sentences Home Assistant heard better than Vosk and replaced.
  int revisions = 0;

  /// Frames written, by command (`0F`, `0D`), and those that failed.
  final Map<String, int> framesSent = {};
  int framesFailed = 0;

  /// The lens messages shown, in order.
  final List<String> lensMessages = [];

  void countFrame(int command, {required bool ok}) {
    if (!ok) {
      framesFailed++;
      return;
    }
    final key = command.toRadixString(16).padLeft(2, '0').toUpperCase();
    framesSent[key] = (framesSent[key] ?? 0) + 1;
  }

  Map<String, Object?> toJson() => {
        'from': from,
        'to': to,
        'startedAt': startedAt.toIso8601String(),
        'endedAt': endedAt?.toIso8601String(),
        'microphone': microphone,
        'microphoneLive': microphoneLive,
        'firstAudioAfterMs': firstAudioAt?.difference(startedAt).inMilliseconds,
        'audioPackets': audioPackets,
        'pcmBytes': pcmBytes,
        'decodeFailures': decodeFailures,
        'texts': texts,
        'sentences': sentences,
        'longestTextChars': longestText,
        'transcriptChars': transcriptLength,
        'revisions': revisions,
        'translations': translations,
        'translationFailures': translationFailures,
        'framesSent': framesSent,
        'framesFailed': framesFailed,
        'lensMessages': lensMessages,
      };
}

/// The last session's report, kept on disk so that a report exported after
/// the app was closed still has it.
abstract final class CaptionsReportStore {
  static const String key = 'live_captions_last_session';

  static Future<void> save(CaptionsReport report) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, jsonEncode(report.toJson()));
    } catch (e) {
      debugPrint('CaptionsReportStore: not saved: $e');
    }
  }

  static Future<Map<String, Object?>?> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(key);
      if (raw == null) return null;
      return (jsonDecode(raw) as Map).cast<String, Object?>();
    } catch (e) {
      debugPrint('CaptionsReportStore: not read: $e');
      return null;
    }
  }
}
