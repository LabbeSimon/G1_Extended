import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'package:vosk_flutter/vosk_flutter.dart' as vosk;

import 'package:g1_extended/models/speech_model.dart';
import 'package:g1_extended/services/ha_speech_to_text.dart';
import 'package:g1_extended/services/vosk_model_manager.dart';

/// Speech recognition: on the device by default, or by the user's own Home
/// Assistant when chosen in Settings → Voice.
///
/// Two paths, because the two microphones behave differently:
///
///  * [transcribeBytes] handles a finished PCM buffer — this is what the G1
///    microphone gives us after LC3 decoding. The platform recognisers only
///    accept a live microphone, so this path goes through Vosk, or through
///    Home Assistant's speech-to-text (Whisper) with Vosk as the fallback.
///  * [listenOnPhone] handles the phone microphone in real time and uses the
///    platform recogniser, which is more accurate and needs no model download.
class SpeechRecognitionService {
  SpeechRecognitionService._internal();
  static final SpeechRecognitionService singleton =
      SpeechRecognitionService._internal();
  factory SpeechRecognitionService() => singleton;

  /// The G1 microphone streams 16 kHz mono PCM once LC3 has been decoded.
  static const int glassesSampleRate = 16000;

  final stt.SpeechToText _platformSpeech = stt.SpeechToText();
  bool _platformReady = false;

  /// Transcribes a raw PCM buffer captured from the glasses microphone.
  ///
  /// Expects 16-bit little-endian mono samples at [glassesSampleRate].
  /// Returns an empty string when nothing intelligible was recognised, and
  /// throws [SpeechModelMissingException] if the offline model is not present.
  ///
  /// With Home Assistant chosen, the audio goes to the user's own Home
  /// Assistant first; any failure — no network, a refusal, no answer in
  /// [HaSpeechToText.timeoutFor] — is logged as such and Vosk answers
  /// instead, so a question is never lost to the network.
  Future<String> transcribeBytes(Uint8List pcm) async {
    final watch = Stopwatch()..start();
    final audioMillis = pcm.length * 1000 ~/ (glassesSampleRate * 2);
    String? fallback;
    if (await SpeechEngine.chosen() == SpeechEngine.homeAssistant) {
      try {
        final language = (await VoskModelManager.chosen()).language;
        final text =
            await HaSpeechToText.singleton.transcribe(pcm, language: language);
        debugPrint('SpeechRecognitionService: Home Assistant, '
            '${watch.elapsedMilliseconds} ms for $audioMillis ms -> "$text"');
        unawaited(SpeechRunReport(
          engine: SpeechEngine.homeAssistant,
          at: DateTime.now(),
          millis: watch.elapsedMilliseconds,
          audioMillis: audioMillis,
        ).save());
        return text;
      } on HaSttException catch (e) {
        fallback = e.reason;
        debugPrint('SpeechRecognitionService: Home Assistant speech-to-text '
            'failed ($fallback) after ${watch.elapsedMilliseconds} ms, '
            'falling back to Vosk');
      }
    }
    final text = await _transcribeWithVosk(pcm);
    unawaited(SpeechRunReport(
      engine: SpeechEngine.vosk,
      at: DateTime.now(),
      millis: watch.elapsedMilliseconds,
      audioMillis: audioMillis,
      fallbackReason: fallback,
    ).save());
    return text;
  }

  Future<String> _transcribeWithVosk(Uint8List pcm) async {
    final manager = VoskModelManager.singleton;
    final model = await manager.load(allowDownload: false);

    if (model == null) {
      throw SpeechModelMissingException();
    }

    vosk.Recognizer? recognizer;
    try {
      recognizer = await manager.plugin.createRecognizer(
        model: model,
        sampleRate: glassesSampleRate,
      );

      await recognizer.acceptWaveformBytes(pcm);
      final raw = await recognizer.getFinalResult();

      final text = (jsonDecode(raw) as Map<String, dynamic>)['text'] as String?;
      final result = text?.trim() ?? '';
      debugPrint(
        'SpeechRecognitionService: Vosk, ${pcm.length} bytes -> "$result"',
      );
      return result;
    } catch (e) {
      debugPrint('SpeechRecognitionService: offline transcription failed: $e');
      rethrow;
    } finally {
      await recognizer?.dispose();
    }
  }

  /// Opens a streaming offline recognition session for live captions.
  ///
  /// Feed it PCM chunks as they arrive from the glasses; it emits the text
  /// recognised so far, refining as more audio comes in. Close the session
  /// when done so the native recogniser is released.
  ///
  /// [language] is the model listened with, the chosen one by default:
  /// live captions listen in the language being spoken, which a
  /// translation may make another one.
  ///
  /// [refine]: with Home Assistant chosen in Settings → Voice, each
  /// sentence Vosk closes is sent to it as well, and its text arrives
  /// after Vosk's on [LiveTranscription.heard] as a revision
  /// ([HeardText.revises]). Vosk stays the live voice: Whisper needs the
  /// whole sentence, and about a second, to answer.
  Future<LiveTranscription> startLiveTranscription(
      {SpeechModel? language, bool refine = false}) async {
    final manager = VoskModelManager.singleton;
    final model = language == null
        ? await manager.load(allowDownload: false)
        : await manager.loadOf(language);
    if (model == null) throw SpeechModelMissingException();

    final recognizer = await manager.plugin.createRecognizer(
      model: model,
      sampleRate: glassesSampleRate,
    );
    SentenceRefiner? refiner;
    if (refine && await SpeechEngine.chosen() == SpeechEngine.homeAssistant) {
      final lang = (language ?? await VoskModelManager.chosen()).language;
      refiner = (pcm) =>
          HaSpeechToText.singleton.transcribe(pcm, language: lang);
    }
    return LiveTranscription._(recognizer, refiner: refiner);
  }

  /// Listens on the phone microphone and returns what was said.
  ///
  /// Returns `null` if the platform recogniser is unavailable or heard nothing.
  Future<String?> listenOnPhone({
    Duration timeout = const Duration(seconds: 10),
    String localeId = 'fr_FR',
  }) async {
    if (!await _ensurePlatformReady()) return null;

    final session = _phone.begin(guard: timeout + const Duration(seconds: 5));
    try {
      await _platformSpeech.listen(
        onResult: (result) => session.heard(
          result.recognizedWords,
          isFinal: result.finalResult,
        ),
        listenOptions: stt.SpeechListenOptions(
          listenFor: timeout,
          pauseFor: const Duration(seconds: 3),
          localeId: localeId,
          cancelOnError: true,
        ),
      );
    } catch (e) {
      session.end();
      rethrow;
    }
    return session.result;
  }

  /// Stops an in-flight [listenOnPhone] session, which then completes with
  /// what it heard so far.
  Future<void> stopListening() => _phone.stop();

  late final PhoneListening _phone = PhoneListening(
    stopPlatform: () async {
      if (_platformReady) await _platformSpeech.stop();
    },
  );

  /// Locales the platform recogniser can handle, for the settings screen.
  Future<List<stt.LocaleName>> availableLocales() async {
    if (!await _ensurePlatformReady()) return const [];
    return _platformSpeech.locales();
  }

  Future<bool> _ensurePlatformReady() async {
    if (_platformReady) return true;
    _platformReady = await _platformSpeech.initialize(
      onError: (e) {
        debugPrint('SpeechRecognitionService: platform error $e');
        // error_no_match, error_speech_timeout…: the listen is over, and
        // with cancelOnError no final result will follow.
        _phone.current?.end();
      },
      onStatus: (s) {
        debugPrint('SpeechRecognitionService: platform $s');
        if (s == stt.SpeechToText.doneStatus) _phone.current?.end();
      },
    );
    return _platformReady;
  }
}

/// The listens on the phone microphone, one at a time.
///
/// The platform recogniser is one for the whole app: a new listen replaces
/// the one before. Each listen still had its own fifteen-second guard that
/// stopped the platform, and a guard outliving its listen — a question
/// answered by a tap, then a second question — stopped the next one in the
/// middle and left it deaf. Now each listen ends on its own (a final
/// result, an error, the platform done, its guard, [stop]), and a guard
/// only stops the platform while its listen is still the current one.
@visibleForTesting
class PhoneListening {
  PhoneListening({required Future<void> Function() stopPlatform})
      : _stopPlatform = stopPlatform;

  final Future<void> Function() _stopPlatform;

  PhoneListen? _current;

  /// The listen in progress, if any.
  PhoneListen? get current => _current;

  /// Starts a listen, ending the one before it with what it heard.
  PhoneListen begin({required Duration guard}) {
    _current?.end();
    final listen = PhoneListen._(this);
    _current = listen;
    listen._guard = Timer(guard, () async {
      if (listen.isOver) return;
      if (identical(_current, listen)) await _stopPlatform();
      listen.end();
    });
    return listen;
  }

  /// Stops the listen in progress, if any.
  Future<void> stop() async {
    final listen = _current;
    if (listen == null) return;
    await _stopPlatform();
    listen.end();
  }

  void _over(PhoneListen listen) {
    if (identical(_current, listen)) _current = null;
  }
}

/// One listen on the phone microphone.
@visibleForTesting
class PhoneListen {
  PhoneListen._(this._owner);

  final PhoneListening _owner;
  final Completer<String?> _done = Completer<String?>();
  Timer? _guard;
  var _heard = '';

  /// What was said, or null for nothing.
  Future<String?> get result => _done.future;

  bool get isOver => _done.isCompleted;

  /// A result from the recogniser; a final one ends the listen.
  void heard(String words, {required bool isFinal}) {
    if (isOver) return;
    _heard = words;
    if (isFinal) end();
  }

  /// Ends the listen with what it heard so far.
  void end() {
    if (isOver) return;
    _guard?.cancel();
    _owner._over(this);
    _done.complete(_heard.isEmpty ? null : _heard);
  }
}

/// Thrown when offline transcription is requested but the Vosk model has not
/// been downloaded yet. The caller should point the user at the voice settings.
class SpeechModelMissingException implements Exception {
  @override
  String toString() =>
      'The offline speech model is not installed. '
      'Download it from Settings > Voice.';
}

/// A running offline recognition session.
///
/// Vosk returns a final result when it detects a pause and a partial result
/// while speech is still flowing. Both are surfaced on [text] so the caller
/// can display a caption that updates as the sentence is spoken.
class LiveTranscription {
  LiveTranscription._(this._recognizer, {SentenceRefiner? refiner})
      : _refiner = refiner;

  final vosk.Recognizer _recognizer;

  /// A second, slower recogniser for each finished sentence; null for Vosk
  /// alone.
  final SentenceRefiner? _refiner;

  /// The audio of the sentence under way, for [_refiner].
  final BytesBuilder _sentence = BytesBuilder(copy: false);

  /// Revisions go out in the order of their sentences.
  Future<void> _refining = Future.value();

  /// Once a revision failed: Vosk alone for the rest of the session, rather
  /// than waiting on an unreachable server at every sentence.
  bool _refinerFailed = false;

  /// Longest sentence sent for revision; Vosk closes one at every pause, so
  /// a longer one is someone talking without a breath, and stays Vosk's.
  static const int _maxSentenceBytes =
      SpeechRecognitionService.glassesSampleRate * 2 * 20;
  final StreamController<String> _controller =
      StreamController<String>.broadcast();
  final StreamController<HeardText> _heard =
      StreamController<HeardText>.broadcast();

  /// Text recognised so far, updated as audio is fed in.
  Stream<String> get text => _controller.stream;

  /// The same, saying which texts close a sentence: after one, the next
  /// text starts the following sentence rather than revising this one.
  Stream<HeardText> get heard => _heard.stream;

  bool _closed = false;

  /// Feeds one chunk of 16 kHz mono PCM16 audio.
  Future<void> feed(Uint8List pcm) async {
    if (_closed || pcm.isEmpty) return;

    try {
      if (_refiner != null && !_refinerFailed) _sentence.add(pcm);
      final endOfSentence = await _recognizer.acceptWaveformBytes(pcm);
      final raw = endOfSentence
          ? await _recognizer.getResult()
          : await _recognizer.getPartialResult();

      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final value =
          (endOfSentence ? decoded['text'] : decoded['partial']) as String?;
      final trimmed = value?.trim() ?? '';

      if (trimmed.isNotEmpty && !_controller.isClosed) {
        _controller.add(trimmed);
        _heard.add(HeardText(trimmed, isFinal: endOfSentence));
      }
      if (endOfSentence) {
        final audio = _sentence.takeBytes();
        if (trimmed.isNotEmpty) _refine(trimmed, audio);
      }
    } catch (e) {
      debugPrint('LiveTranscription: chunk dropped: $e');
    }
  }

  /// Sends a sentence Vosk closed to [_refiner], and its text out as a
  /// revision of Vosk's, unless it says the same or nothing.
  void _refine(String heard, Uint8List audio) {
    final refiner = _refiner;
    if (refiner == null || _refinerFailed) return;
    if (audio.isEmpty || audio.length > _maxSentenceBytes) return;
    _refining = _refining.then((_) async {
      if (_closed || _refinerFailed) return;
      try {
        final better = (await refiner(audio)).trim();
        if (_closed || _heard.isClosed) return;
        if (better.isEmpty || better == heard) return;
        _heard.add(HeardText(better, isFinal: true, revises: heard));
      } catch (e) {
        _refinerFailed = true;
        debugPrint('LiveTranscription: Home Assistant speech-to-text failed '
            '($e), Vosk alone for the rest of the session');
      }
    });
  }

  /// Ends the session and releases the native recogniser.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _sentence.clear();
    await _recognizer.dispose();
    await _controller.close();
    await _heard.close();
  }
}

/// One text from a [LiveTranscription].
class HeardText {
  const HeardText(this.text, {required this.isFinal, this.revises});

  final String text;

  /// The end of a sentence: Vosk heard a pause and will not revise it.
  final bool isFinal;

  /// Set on a sentence Home Assistant heard better: the text Vosk gave for
  /// it, which this one replaces.
  final String? revises;
}

/// Transcribes a finished sentence, 16 kHz mono PCM16, a second time.
typedef SentenceRefiner = Future<String> Function(Uint8List pcm);
