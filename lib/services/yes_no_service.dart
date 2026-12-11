import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vosk_flutter/vosk_flutter.dart' as vosk;

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/glasses_state.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/models/yes_no.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/bluetooth_reciever.dart';
import 'package:g1_extended/services/dictation_service.dart';
import 'package:g1_extended/services/glasses_event_log.dart';
import 'package:g1_extended/services/glasses_microphone.dart';
import 'package:g1_extended/services/head_gestures.dart';
import 'package:g1_extended/services/lens_text_width.dart';
import 'package:g1_extended/services/speech_recognition_service.dart';
import 'package:g1_extended/services/vosk_model_manager.dart';
import 'package:g1_extended/services/wake_word_service.dart';
import 'package:g1_extended/services/yes_no_session.dart';
import 'package:g1_extended/utils/glasses_text.dart';
import 'package:g1_extended/utils/lc3.dart';

export 'package:g1_extended/models/yes_no.dart'
    show YesNoAnswer, YesNoSource, YesNoResult, YesNoRefusal, YesNoNotAsked;

/// Asks the wearer a closed question and waits for a yes or a no, given by
/// voice ("oui" / "non"), by the head (nod / shake) or by the temples.
///
/// This is the contract the assistant relies on. Whoever implements the
/// listening keeps this surface: [ask] shows [question] on the lens, listens
/// on every channel at once, and completes with the first clear answer, or
/// null on timeout, cancel or lost connection.
///
/// The channels, and what each can and cannot do:
///  * voice — a closed oui/ouais/yes, non/nan/no grammar in Vosk, fed from
///    the glasses microphone; Android's recogniser on the phone microphone
///    when the glasses one is not chosen, not streaming, or there is no
///    offline model.
///  * temples — a single tap: right is yes, left is no. The question goes
///    up as a text page (status 0x30 then 0x40), the one kind of screen on
///    which the glasses report a tap (analysed in the firmware 1.6.6). An
///    F5 00 ends the question unanswered: the glasses closed it, by a
///    double tap or for a reason of their own (taken off, overheating…).
///    In silent mode no question is shown at all: the glasses would close
///    it within a second.
///  * head — a nod is a yes. The head's pitch is polled with `#p` for the
///    length of the question ([PitchNodSource]); glasses that do not answer
///    it fall back to the head crossing the display angle
///    ([TiltNodSource]), which only an upward nod reaches. A shake cannot
///    be seen either way: the glasses do not report the head turning.
///    Other sources are plugged in with [addHeadSource].
class YesNoService {
  YesNoService._() {
    _temples.onHoldReleased = () => _voice?.holdReleased();
    // One source, not two: the threshold one lowers the head-up angle as
    // soon as it is watched, which is needless while #p answers.
    addHeadSource(PitchNodSource(fallback: TiltNodSource()));
  }
  static final YesNoService instance = YesNoService._();

  final YesNoTempleRouter _temples = YesNoTempleRouter();
  _VoiceChannel? _voice;
  final List<HeadGestureSource> _headSources = [];

  YesNoSession? _session;

  /// True while a question is waiting for its answer.
  bool get isAsking => _session != null;

  /// The head gesture sources listened to during a question.
  List<HeadGestureSource> get headSources => List.unmodifiable(_headSources);

  /// Adds a way of reading the head — a firmware motion command, should one
  /// be found. Takes effect from the next question.
  void addHeadSource(HeadGestureSource source) {
    if (!_headSources.contains(source)) _headSources.add(source);
  }

  void removeHeadSource(HeadGestureSource source) =>
      _headSources.remove(source);

  /// Throws [YesNoNotAsked], before anything is shown, when the question
  /// cannot be put to the wearer as it is — see [YesNoRefusal].
  ///
  /// With [head] false the head is not watched, and the lens does not offer
  /// it: for a confirmation that acts on something, only a word or a tap.
  Future<YesNoResult?> ask(
    String question, {
    Duration timeout = const Duration(seconds: 15),
    bool head = true,
  }) async {
    final width = await LensTextWidth.load();
    // The hints under the question, in the language chosen in the app.
    await LensStrings.load();
    if (!GlassesText.canDisplay(question)) {
      debugPrint('YesNo: question in a script the lens lacks, not asked');
      throw const YesNoNotAsked(YesNoRefusal.notDisplayable);
    }
    final text = question;
    if (!YesNoPrompt.fitsWhole(text, width: width)) {
      debugPrint('YesNo: question too long for the lens, not asked');
      throw const YesNoNotAsked(YesNoRefusal.tooLong);
    }
    if (await silentMode()) {
      debugPrint('YesNo: the glasses are in silent mode, not asked');
      throw const YesNoNotAsked(YesNoRefusal.silentMode);
    }

    // The newest question is the one on the lens; the older one ends
    // unanswered rather than taking the newer one's answer — and is let go
    // entirely first, or its microphone would close under the new one.
    final previous = _session;
    if (previous != null) {
      previous.cancel();
      await previous.finished;
    }

    final bt = BluetoothManager.singleton;
    if (!bt.isConnected) return null;

    final heads = head ? List.of(_headSources) : <HeadGestureSource>[];
    final seen = {for (final head in heads) ...head.gestures};
    final prompt = YesNoPrompt.layout(
      text,
      width: width,
      head: seen.contains(HeadGesture.nod),
      headShake: seen.contains(HeadGesture.shake),
    );

    final voice = _VoiceChannel();
    final session = YesNoSession(
      lens: _GlassesLens(bt),
      channels: [
        TempleChannel(_temples),
        voice,
        HeadChannel(heads),
      ],
      prompt: prompt,
      timeout: timeout,
      redraw: GlassesEventLog.instance.arrivals
          .where((event) => event.event == StateEvent.headDown),
    );
    _session = session;
    _voice = voice;

    // The wake word listens on the phone microphone and, when it fires,
    // starts a recording on the glasses one: either would take the answer
    // from under the question.
    await WakeWordService.singleton.pause();
    try {
      return await session.run();
    } finally {
      if (identical(_session, session)) {
        _session = null;
        _voice = null;
      }
      // Not while a newer question is up: it paused the wake word too.
      if (_session == null) await WakeWordService.singleton.resume();
    }
  }

  /// Whether silent mode is on, as far as the app knows.
  @visibleForTesting
  Future<bool> Function() silentMode = _silentMode;

  /// What the glasses last said (F5 04 / 05, the `2B` read, the app's own
  /// `03`); failing that, the display setting, which sends `03 0C` when it
  /// is off.
  static Future<bool> _silentMode() async {
    final known = GlassesState.instance.silent;
    if (known != null) return known;
    try {
      final prefs = await SharedPreferences.getInstance();
      return !(prefs.getBool('glasses_display_enabled') ?? true);
    } catch (e) {
      debugPrint('YesNo: could not read the display setting: $e');
      return false;
    }
  }

  /// Stops a pending [ask], which then completes with null.
  void cancel() => _session?.cancel();

  /// Called by the receiver for every touchpad event, before acting on it.
  /// True when the event answered (or belonged to) the question, in which
  /// case the receiver must leave it alone.
  ///
  /// A long press during a question would answer it by voice rather than
  /// start a dictation, should one reach the phone; see
  /// [YesNoTempleRouter.onHoldReleased].
  bool handleTempleEvent({required bool right, required int subcommand}) =>
      _temples.handle(right: right, subcommand: subcommand);
}

class _GlassesLens implements YesNoLens {
  _GlassesLens(this._bt);

  final BluetoothManager _bt;

  @override
  bool get isConnected => _bt.isConnected;

  @override
  bool get anyTempleConnected =>
      _bt.leftGlass?.isConnected == true || _bt.rightGlass?.isConnected == true;

  @override
  Stream<bool> get connection => _bt.connectionStatusStream;

  /// Held: the glasses would close a plain text about eight seconds in,
  /// while the question waits up to fifteen for its answer. [clear] ends it.
  @override
  Future<void> show(String text) => _bt.sendPriorityText(text, hold: true);

  /// Exit to the dashboard (0x18). The official app's own fallback when an
  /// AI session will not close, and the one that works whether the question
  /// went up inside an Even AI session or on an idle lens.
  @override
  Future<void> clear() async {
    if (_bt.isConnected) {
      await _bt.sendCommandToGlasses(ClearScreen.buildCommand());
      return;
    }
    // One temple gone: the other still shows the question.
    for (final side in GlassSide.values) {
      final glass = side == GlassSide.left ? _bt.leftGlass : _bt.rightGlass;
      if (glass?.isConnected == true) {
        await _bt.sendTo(side, ClearScreen.buildCommand());
      }
    }
  }
}

/// The voice, through whichever microphone works.
///
/// The glasses first, when the wearer chose them for dictation and an
/// offline model is installed: the answer is spoken where the question is
/// read, and Vosk with a closed grammar needs no network. If the glasses
/// send no audio, the phone takes over.
class _VoiceChannel implements YesNoChannel {
  bool _active = false;
  YesNoSink? _sink;
  _GlassesVoice? _glasses;
  _PhoneVoice? _phone;

  @override
  YesNoSource get source => YesNoSource.voice;

  @override
  Future<bool> start(YesNoSink sink) async {
    _active = true;
    _sink = sink;

    final glassesUsable = await _glassesUsable();
    // Stopped meanwhile: nothing is opened for a question already over.
    if (!_active) return false;
    if (glassesUsable) {
      final glasses = _GlassesVoice(sink, onSilent: _fallBackToPhone);
      _glasses = glasses;
      if (await glasses.start()) return true;
      _glasses = null;
      await glasses.stop();
    }
    return _startPhone();
  }

  Future<bool> _glassesUsable() async {
    if (!await DictationService.usesGlassesMicrophone()) return false;
    final models = VoskModelManager.singleton;
    if (models.suspectedBadModel) return false;
    if (!await models.isModelInstalled()) return false;
    // Someone else is already streaming the glasses microphone — live
    // captions, the teleprompter, a dictation. Sharing its buffer would
    // steal their audio, and they would steal ours.
    return !BluetoothReciever.singleton.voiceCollector.isRecording;
  }

  Future<void> _fallBackToPhone() async {
    final glasses = _glasses;
    _glasses = null;
    await glasses?.stop();
    if (_active) {
      debugPrint('YesNo: no audio from the glasses, listening on the phone');
      await _startPhone();
    }
  }

  Future<bool> _startPhone() async {
    final sink = _sink;
    if (!_active || sink == null) return false;
    final phone = _PhoneVoice(sink);
    _phone = phone;
    return phone.start();
  }

  /// A hold on the temples ended: what was said during it is complete.
  void holdReleased() => _glasses?.flush();

  @override
  Future<void> stop() async {
    _active = false;
    final glasses = _glasses;
    final phone = _phone;
    _glasses = null;
    _phone = null;
    await glasses?.stop();
    await phone?.stop();
  }
}

/// Glasses microphone into a Vosk recogniser that only knows yes and no.
class _GlassesVoice {
  _GlassesVoice(this._sink, {required this.onSilent});

  final YesNoSink _sink;
  final Future<void> Function() onSilent;

  /// How often the buffered audio is handed to the recogniser — the same
  /// pace as live captions, which run the same pipeline.
  static const Duration _drainInterval = Duration(milliseconds: 300);

  /// How long the glasses may stay silent after the microphone is opened.
  ///
  /// Analysed in firmware 1.6.6: a bare `0E 01` does stream, from the right
  /// temple, when the glasses are awake with nothing on the lens; with the
  /// dashboard or another screen up it can be refused with CA, and then the
  /// phone takes over at once. An accepting C9 still promises nothing — only `F1` packets do,
  /// the first at least 100 ms after it, one every 100 ms after that. The
  /// official app gives its translate screen 5 s, but that includes setting
  /// the screen up; two seconds of a dead microphone is as long as a wearer
  /// should talk to nothing before the phone listens.
  static const Duration _firstAudioWithin = Duration(seconds: 2);

  final BluetoothReciever _receiver = BluetoothReciever.singleton;
  final BluetoothManager _bt = BluetoothManager.singleton;

  vosk.Recognizer? _recognizer;

  /// One decoder for the whole question, so the codec carries on from one
  /// drain to the next. Opened with the microphone, closed after the last
  /// drain.
  Lc3LiveDecoder? _decoder;
  Timer? _drainTimer;
  Timer? _silenceTimer;
  StreamSubscription<MicrophoneState>? _micStates;
  Future<void>? _draining;
  bool _heard = false;
  bool _stopped = false;
  bool _micOpen = false;

  /// When the last packet arrived. The open microphone streams even
  /// silence, so a stream that stops after it was heard is a microphone
  /// closed under the question — an Even AI screen ending, a quick note
  /// taking it — and the phone takes over then too, not only at the start.
  DateTime? _lastAudio;
  bool _handedOver = false;

  /// Hands over to the phone, once.
  void _giveUp(String why) {
    if (_heard || _stopped) return;
    debugPrint('YesNo: $why');
    unawaited(onSilent());
  }

  Future<bool> start() async {
    final models = VoskModelManager.singleton;
    final model = await models.load(allowDownload: false);
    if (model == null || _stopped) return false;

    final recognizer = await models.plugin.createRecognizer(
      model: model,
      sampleRate: SpeechRecognitionService.glassesSampleRate,
      grammar: YesNoWords.grammar,
    );
    // Word confidences, so a sigh classified as "non" can be told apart.
    await recognizer.setWords(words: true);
    _recognizer = recognizer;
    if (_stopped) {
      await _release();
      return false;
    }

    final collector = _receiver.voiceCollector;
    collector.reset();
    collector.isRecording = true;
    _decoder = Lc3LiveDecoder();
    await _bt.setMicrophone(true);
    _micOpen = true;
    if (_stopped) {
      // Stopped while the microphone was opening: stop() ran before there
      // was anything to close.
      collector.isRecording = false;
      collector.reset();
      _micOpen = false;
      await _bt.setMicrophone(false);
      await _release();
      return false;
    }

    _drainTimer = Timer.periodic(_drainInterval, (_) {
      _draining ??= _drain().whenComplete(() => _draining = null);
    });
    _silenceTimer = Timer(_firstAudioWithin, () {
      _giveUp('no audio from the glasses microphone');
    });
    // A refusal is final for as long as the lens shows what it shows: no
    // point waiting out the silence.
    final microphone = _bt.microphone;
    _micStates = microphone.states.listen((state) {
      if (state == MicrophoneState.refused) {
        _giveUp('the glasses refused their microphone');
      }
    });
    if (microphone.state == MicrophoneState.refused) {
      _giveUp('the glasses refused their microphone');
    }
    debugPrint('YesNo: listening on the glasses microphone');
    return true;
  }

  Future<void> _drain({bool finalise = false}) async {
    final recognizer = _recognizer;
    if (_stopped || recognizer == null) return;
    final decoder = _decoder;
    if (decoder == null) return;
    final packets = await _receiver.voiceCollector.takePackets();
    if (_stopped) return;
    final now = DateTime.now();
    if (packets.isNotEmpty) {
      _lastAudio = now;
    } else {
      final last = _lastAudio;
      if (_heard &&
          !_handedOver &&
          last != null &&
          now.difference(last) > _firstAudioWithin) {
        _handedOver = true;
        debugPrint('YesNo: the glasses microphone went quiet');
        unawaited(onSilent());
        return;
      }
    }

    try {
      var ended = false;
      if (packets.isNotEmpty) {
        final pcm = await decoder.decode(packets);
        if (_stopped) return;
        // Heard means audio the recogniser can use. Packets that cannot be
        // decoded — the background engine had no decoder at all until LC3
        // went through FFI — used to count, so the phone never took over
        // and the question listened to nothing until it timed out.
        if (pcm.isNotEmpty) {
          _heard = true;
          ended = await recognizer.acceptWaveformBytes(pcm);
        }
      }
      // Final results only: a partial "non" can still become "non… oui".
      if (!ended && !finalise) return;
      final result = ended
          ? await recognizer.getResult()
          : await recognizer.getFinalResult();
      debugPrint('YesNo: heard $result');
      final answer = YesNoWords.parseVosk(result);
      if (answer != null && !_stopped) {
        _sink.answer(answer, YesNoSource.voice);
      }
    } catch (e) {
      debugPrint('YesNo: audio chunk dropped: $e');
    }
  }

  /// Hands the recogniser what is buffered and asks for its verdict now.
  ///
  /// Vosk finalises an utterance on trailing silence, and after a hold
  /// there may be none. Then the microphone is asked for again, for a
  /// wearer who answers once more: analysed in firmware 1.6.6, the release
  /// itself does not close it, but the Even AI screen a left hold opens
  /// closes it when that screen goes, on an exit or after its own 20 s
  /// without traffic.
  Future<void> flush() async {
    if (_stopped || _recognizer == null) return;
    await _draining;
    final drained = _drain(finalise: true);
    _draining = drained;
    await drained;
    _draining = null;
    if (!_stopped && _bt.rightGlass?.isConnected == true) {
      try {
        await _bt.setMicrophone(true);
      } catch (e) {
        debugPrint('YesNo: could not reopen the glasses microphone: $e');
      }
    }
  }

  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    _drainTimer?.cancel();
    _silenceTimer?.cancel();
    unawaited(_micStates?.cancel());
    _micStates = null;

    final collector = _receiver.voiceCollector;
    collector.isRecording = false;
    collector.reset();

    // Not only while connected: the question also ends when the link drops,
    // and a close that cannot be written then is sent on reconnection.
    if (_micOpen) await _bt.setMicrophone(false);
    _micOpen = false;

    // The recogniser is native: not freed under a chunk still being fed.
    await _draining;
    _decoder?.close();
    _decoder = null;
    await _release();
  }

  Future<void> _release() async {
    final recognizer = _recognizer;
    _recognizer = null;
    try {
      await recognizer?.dispose();
    } catch (e) {
      debugPrint('YesNo: could not release the recogniser: $e');
    }
  }
}

/// Android's recogniser on the phone microphone, one utterance at a time
/// until a clear answer or the end of the question.
class _PhoneVoice {
  _PhoneVoice(this._sink);

  final YesNoSink _sink;
  bool _active = false;

  /// An utterance that ends faster than this ended because the recogniser
  /// refused (no permission, busy, none installed), not because someone
  /// spoke; listening again would only spin.
  static const Duration _refusal = Duration(milliseconds: 500);

  Future<bool> start() async {
    _active = true;
    final locale = (await VoskModelManager.chosen()).localeId;
    unawaited(_listen(locale));
    debugPrint('YesNo: listening on the phone microphone ($locale)');
    return true;
  }

  Future<void> _listen(String locale) async {
    final speech = SpeechRecognitionService.singleton;
    while (_active) {
      final started = DateTime.now();
      String? text;
      try {
        text = await speech.listenOnPhone(
          timeout: const Duration(seconds: 10),
          localeId: locale,
        );
      } catch (e) {
        debugPrint('YesNo: phone recogniser failed: $e');
        return;
      }
      if (!_active) return;

      final answer = text == null ? null : YesNoWords.parse(text);
      if (answer != null) {
        _sink.answer(answer, YesNoSource.voice);
        return;
      }
      if (DateTime.now().difference(started) < _refusal) {
        debugPrint('YesNo: phone recogniser unavailable');
        return;
      }
    }
  }

  Future<void> stop() async {
    if (!_active) return;
    _active = false;
    try {
      await SpeechRecognitionService.singleton.stopListening();
    } catch (e) {
      debugPrint('YesNo: could not stop the phone recogniser: $e');
    }
  }
}
