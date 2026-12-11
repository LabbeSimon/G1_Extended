import 'dart:async';
import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/case_battery.dart';
import 'package:g1_extended/models/g1/commands.dart';
import 'package:g1_extended/models/g1/glasses_state.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/models/g1/touchpad.dart';
import 'package:g1_extended/services/glasses_event_log.dart';
import 'package:g1_extended/services/glasses_teleprompter.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/dictation_service.dart';
import 'package:g1_extended/services/now_playing_service.dart';
import 'package:g1_extended/models/g1/voice_note.dart';
import 'package:g1_extended/services/speech_recognition_service.dart';
import 'package:g1_extended/services/voice_data_collector.dart';
import 'package:g1_extended/services/voice_recordings.dart';
import 'package:g1_extended/services/yes_no_service.dart';
import 'package:g1_extended/utils/lc3.dart';
import 'package:g1_extended/utils/speech_endpoint.dart';
import 'package:flutter/foundation.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'package:g1_extended/services/vosk_model_manager.dart';
import 'package:g1_extended/services/wake_word_service.dart';

export 'package:g1_extended/services/voice_data_collector.dart';

// Command response status codes
const int RESPONSE_SUCCESS = 0xC9;
const int RESPONSE_FAILURE = 0xCA;

/// A completer waiting on a command byte, and optionally on which
/// sub-message of it — see [BluetoothReciever.awaitReply].
class _PendingReply {
  final Completer<List<int>> completer;
  final bool Function(List<int> data)? accept;
  final GlassSide? side;
  _PendingReply(this.completer, this.accept, this.side);
}

class BluetoothReciever {
  static final BluetoothReciever singleton = BluetoothReciever._internal();

  final voiceCollector = VoiceDataCollector();

  /// The voice note being fetched from the glasses' flash, if any.
  VoiceNoteDownload? _noteDownload;
  int? _noteDownloadCrc;
  DateTime? _noteDownloadStarted;

  /// How long a download may stay unfinished before a new list replaces it.
  /// The official app gives a transfer ten seconds.
  static const Duration _noteDownloadStall = Duration(seconds: 10);

  /// Recordings saved during this run, by the crc the glasses list them with.
  /// One still listed after its delete is not fetched a second time — the
  /// official app uses the crc as a recording's identity the same way.
  final Set<int> _savedNoteCrcs = {};

  /// Downloads that arrived damaged, by the crc (or minus the id) of the
  /// recording, with how many times. One gets a second fetch; after that
  /// what arrived is kept, the glasses copy is left alone, and it is not
  /// fetched again during this run.
  final Map<int, int> _damagedNotes = {};

  static int _noteKey(VoiceNote note) => note.crc ?? -note.index;

  /// The LC3 decoder and the speech recogniser every capture goes through,
  /// the left temple's and the right's alike. Replaced in tests.
  @visibleForTesting
  Future<Uint8List> Function(Uint8List encoded) decodeAudio = LC3.decodeLC3;
  @visibleForTesting
  Future<String> Function(Uint8List pcm) transcribeAudio =
      (pcm) => SpeechRecognitionService.singleton.transcribeBytes(pcm);

  /// Starts expecting recording [index] as if the list had just offered
  /// it, for a test with no right temple to send the fetch to.
  @visibleForTesting
  void expectVoiceNoteForTest(int index, {int? crc}) {
    _noteDownload = VoiceNoteDownload(index);
    _noteDownloadCrc = crc;
    _noteDownloadStarted = DateTime.now();
  }

  bool get _noteDownloadInFlight {
    final started = _noteDownloadStarted;
    return _noteDownload != null &&
        started != null &&
        DateTime.now().difference(started) < _noteDownloadStall;
  }

  /// Asks the right temple which recordings its flash holds (0x1E sub 0x01).
  /// The answer carries the same list as a 0x21 announcement and goes through
  /// the same handler, so recordings made while disconnected are fetched too.
  Future<void> requestVoiceNoteList() async {
    if (_isCapturing || _noteDownloadInFlight) return;
    final right = BluetoothManager().rightGlass;
    if (right == null) return;
    await right.sendData(VoiceNote.buildListCommand(_noteSyncId++));
  }

  /// Rolls with each 0x1E exchange. Analysed in firmware 1.6.6, only the
  /// delete (04) answer echoes it; the list (01) and the download chunks
  /// (02) carry a counter of the glasses' own instead.
  int _noteSyncId = 0;

  // Speech to text setup
  final SpeechToText _speechToText = SpeechToText();
  bool _speechEnabled = false;
  bool _isListening = false;
  String _lastWords = '';
  // ---

  factory BluetoothReciever() {
    return singleton;
  }

  BluetoothReciever._internal() {
    _initSpeech(); // Initialize speech recognition
  }

  /// This has to happen only once per app. Returns true if successful.
  Future<bool> _initSpeech() async {
    try {
      _speechEnabled = await _speechToText.initialize(
        onError: (error) => debugPrint('Speech recognition error: $error'),
        onStatus: _onSpeechStatus,
      );
      debugPrint("Speech recognition initialized: $_speechEnabled");
    } catch (e) {
      debugPrint("Error initializing speech recognition: $e");
      _speechEnabled = false;
    }
    return _speechEnabled;
  }

  /// Each time to start a speech recognition session
  void _startListening() async {
    if (!_speechEnabled) {
      debugPrint('Speech recognition not enabled');
      return;
    }
    if (_isListening) {
      debugPrint('Already listening');
      return;
    }
    debugPrint('Starting speech recognition listener');
    _lastWords = '';
    // The chosen speech language, not the phone's system default: a French
    // user picking French in Voice should dictate in French through either
    // microphone, not only the glasses one.
    final locale = (await VoskModelManager.chosen()).localeId;
    // And what the lens says if nothing is understood, in that language.
    await LensStrings.load();
    await _speechToText.listen(
      onResult: _onSpeechResult,
      listenOptions: SpeechListenOptions(
        listenFor: const Duration(seconds: 60),
        pauseFor: const Duration(seconds: 5),
        localeId: locale,
      ),
    );
    _isListening = true; // Set listening status based on callback?
  }

  /// Stop the recognition session
  void _stopListening() async {
    if (!_isListening) {
      debugPrint('Not currently listening');
      return;
    }
    debugPrint('Stopping speech recognition listener');
    await _speechToText.stop();
    _isListening = false; // Set listening status based on callback?
  }

  /// This is the callback that the SpeechToText plugin calls when
  /// the platform returns recognition results.
  void _onSpeechResult(SpeechRecognitionResult result) async {
    _lastWords = result.recognizedWords;
    debugPrint('Speech Result: $_lastWords, Final: ${result.finalResult}');

    if (result.finalResult) {
      _isListening = false; // Recognition finished
      if (_lastWords.isNotEmpty) {
        debugPrint('Final transcription: $_lastWords');
        await DictationService.singleton.record(
          _lastWords,
          source: DictationSource.phone,
        );
      } else {
        debugPrint('Final transcription is empty.');
        // Said so on the lens, and the screen closes after: left silent, the
        // AI screen the long press opened stayed up and nothing worked.
        await DictationService.singleton
            .showOnLens(LensText.nothingUnderstood.text);
      }
    }
  }

  /// Handle status changes from the speech recognition engine
  void _onSpeechStatus(String status) {
    debugPrint('Speech Recognition Status: $status');
    // Update _isListening based on status if needed, e.g., 'listening', 'notListening', 'done'
    if (status == 'done' || status == 'notListening') {
      _isListening = false;
      unawaited(WakeWordService.singleton.resume());
    } else if (status == 'listening') {
      _isListening = true;
    }
  }

  /// Which microphone the touchpad dictates through. See
  /// [DictationService.usesGlassesMicrophone] for why the glasses are the
  /// default.
  Future<bool> _useGlassesMicrophone() =>
      DictationService.usesGlassesMicrophone();

  /// Requests waiting for a reply, keyed by the command byte they sent.
  ///
  /// The G1 echoes the command id back in the first byte of its response, so
  /// that byte is usually enough to match a reply to the request that asked
  /// for it. A few commands carry several distinct sub-messages under the
  /// same first byte — the calibration flow's 0x10 announces both "the
  /// begin step was accepted" and, separately, "the wearer confirmed" — and
  /// for those [_PendingReply.accept] tells the two apart.
  final Map<int, _PendingReply> _pendingReplies = {};

  /// Registers interest in the next response carrying [command].
  ///
  /// When [accept] is given, a reply that does not satisfy it is left for
  /// ordinary dispatch and waiting continues — otherwise the first packet
  /// with a matching command byte would end the wait, sub-message or not.
  ///
  /// Returns null if nothing arrives within [timeout], rather than hanging:
  /// the glasses silently ignore commands they do not understand.
  /// When [side] is given, the same command answered by the other temple is
  /// not taken for the reply.
  Future<List<int>?> awaitReply(
    int command, {
    Duration timeout = const Duration(seconds: 3),
    bool Function(List<int> data)? accept,
    GlassSide? side,
  }) async {
    // A second request for the same command supersedes the first.
    _pendingReplies.remove(command)?.completer.complete(const []);

    final completer = Completer<List<int>>();
    final pending = _PendingReply(completer, accept, side);
    _pendingReplies[command] = pending;

    try {
      final reply = await completer.future.timeout(timeout);
      return reply.isEmpty ? null : reply;
    } on TimeoutException {
      debugPrint('No reply to command 0x${command.toRadixString(16)}');
      return null;
    } finally {
      // Only this wait's own entry: a newer one for the same command may
      // already have taken the slot.
      if (identical(_pendingReplies[command], pending)) {
        _pendingReplies.remove(command);
      }
    }
  }

  /// Requests whose reply has no command byte to be matched on, waiting for
  /// the next suitable frame from one temple — see [awaitNextFrame].
  final List<_PendingReply> _pendingFrames = [];

  /// Waits for the next frame from [side] that [accept] recognises.
  ///
  /// For the few replies that do not echo their command: `23 74` (the
  /// build string) and `23 70` (the head's pitch) answer with bare ASCII.
  /// The official app takes "the next frame from that temple" as the
  /// answer; [accept] is stricter, so a heartbeat or a battery reply
  /// arriving first is left to ordinary dispatch instead of being mistaken
  /// for it — and waits for different replies on the same temple, each
  /// recognising only its own text, do not take each other's frames.
  Future<List<int>?> awaitNextFrame({
    required GlassSide side,
    required bool Function(List<int> data) accept,
    Duration timeout = const Duration(milliseconds: 1500),
  }) async {
    final pending = _PendingReply(Completer<List<int>>(), accept, side);
    _pendingFrames.add(pending);
    try {
      return await pending.completer.future.timeout(timeout);
    } on TimeoutException {
      debugPrint('No matching frame from the $side temple');
      return null;
    } finally {
      _pendingFrames.remove(pending);
    }
  }

  /// Hands [data] to a waiting request, if one asked for this command and
  /// this packet is the sub-message it is waiting for.
  /// Returns true when the packet was consumed by a pending request.
  bool _deliverToPendingReply(GlassSide side, List<int> data) {
    for (final frame in _pendingFrames) {
      if (frame.completer.isCompleted || frame.side != side) continue;
      if (!frame.accept!(data)) continue;
      frame.completer.complete(List<int>.unmodifiable(data));
      return true;
    }
    final pending = _pendingReplies[data[0]];
    if (pending == null || pending.completer.isCompleted) return false;
    if (pending.side != null && pending.side != side) return false;
    if (pending.accept != null && !pending.accept!(data)) return false;
    pending.completer.complete(List<int>.unmodifiable(data));
    return true;
  }

  Future<void> receiveHandler(GlassSide side, List<int> data) async {
    if (data.isEmpty) return;

    // Settings replies are consumed by whoever asked for them.
    if (_deliverToPendingReply(side, data)) return;

    int command = data[0];

    switch (command) {
      case Commands.HEARTBEAT:
        break;
      case Commands.START_AI:
        // 0xF5 carries both the touchpad events and spontaneous state
        // changes, always as 21 bytes (analysed in the firmware 1.6.6):
        // `F5 <code> <value>` and zeros. handleEvenAICommand only receives
        // the code, so a value has to be read here or it is dropped.
        final event = StateEventFrame.parse(data);
        if (event == null) break;
        // Recorded before anything is done with it, handled or not — and
        // before the case battery is peeled off below, which returns early
        // and would otherwise keep its own events out of the log.
        GlassesEventLog.instance
            .record(side.name, event.code, value: event.value);
        // Silent mode and wear, which say why a later F5 00 closed the lens.
        GlassesState.instance.onEvent(event.code);
        // Most events can close the text screen or put another in its place.
        BluetoothManager.singleton.textScreen.event(event.code);

        final caseBattery = CaseBatteryParser.fromStateChange(data);
        if (caseBattery != null) {
          BluetoothManager.singleton.updateCaseBattery(caseBattery);
          break;
        }

        handleEvenAICommand(side, event.code);
        break;

      case Commands.MIC_RESPONSE: // Mic Response
        handleMicResponse(side, data);
        break;

      case Commands.RECEIVE_MIC_DATA: // Voice Data
        if (data.length >= 2) {
          int seq = data[1];
          List<int> voiceData = data.sublist(2);
          handleVoiceData(side, seq, voiceData);
        }
        break;
      case Commands.GET_BATTERY: // Battery Response
        // Battery responses are handled directly in the Glass class
        // This case is here for completeness and potential future use
        debugPrint(
          '[$side] Battery response received in receiver: ${data.map((e) => '0x${e.toRadixString(16).padLeft(2, '0')}').join(' ')}',
        );
        break;
      case Commands.QUICK_NOTE:
        debugPrint('[$side] 0x21 QUICK_NOTE, ${data.length} bytes');
        handleQuickNoteCommand(side, data);
        break;
      case Commands.QUICK_NOTE_ADD:
        debugPrint('[$side] 0x1E QUICK_NOTE_ADD, ${data.length} bytes');
        unawaited(handleQuickNoteAudioData(side, data));
        break;

      default:
        debugPrint('[$side] Unknown command: 0x${command.toRadixString(16)}');
    }
  }

  /// True while a touchpad-initiated capture is running.
  bool _isCapturing = false;

  /// Whether the running capture listens through the glasses microphone.
  /// Fixed when it starts: the wake word's always does, whatever the hold's
  /// setting, and a setting changed meanwhile must not switch the ending.
  bool _captureOnGlasses = true;

  /// A voice note was announced during the capture; its list is asked for
  /// again once the capture ends.
  bool _noteListDeferred = false;

  /// Ends a held capture whose release never arrived.
  Timer? _holdWatchdog;

  /// How long the official app lets the touchpad be held for Even AI.
  static const Duration _holdLimit = Duration(seconds: 33);

  /// Start capturing speech after a touchpad press.
  Future<void> _beginDictation(GlassSide side) async {
    if (_isCapturing) {
      debugPrint('[$side] Capture already running');
      return;
    }
    // Another session is already listening through the glasses microphone:
    // live captions, the teleprompter, a yes/no question, voice input. A
    // dictation would reset the buffer under it, renumber the stream so its
    // decoder took everything after for late packets, and close the
    // microphone at the release. The hold is left to the firmware.
    if (voiceCollector.isRecording) {
      debugPrint('[$side] Microphone already in use, hold not acted on');
      return;
    }
    _isCapturing = true;
    // Asking again while the last answer is still up is how questions are
    // chained: its scheduled close must not land in this capture.
    DictationService.singleton.beginSession();

    final bt = BluetoothManager();

    _captureOnGlasses = await _useGlassesMicrophone();
    if (_captureOnGlasses) {
      debugPrint('[$side] Capturing through the glasses microphone');
      voiceCollector.reset();
      voiceCollector.isRecording = true;
    } else {
      debugPrint('[$side] Capturing through the phone microphone');
      if (!_speechEnabled) await _initSpeech();
      if (_speechEnabled) {
        // The wake word listens on the same microphone; resumed when the
        // recogniser is done (_onSpeechStatus).
        await WakeWordService.singleton.pause();
        _startListening();
      } else {
        debugPrint('[$side] Platform recogniser unavailable, capture aborted');
        _isCapturing = false;
        return;
      }
    }

    // A hold that never reports its release would record forever, and the
    // firmware skips the release when the phone has changed its Even AI
    // screen in between. The official app gives a held touchpad 33 s and
    // then drops the session; here the capture ends as if released, and
    // what was said is kept and transcribed rather than thrown away.
    _holdWatchdog?.cancel();
    _holdWatchdog = Timer(_holdLimit, () {
      debugPrint('[$side] No release after ${_holdLimit.inSeconds} s');
      unawaited(_finishDictation(side));
    });

    // Analysed in firmware 1.6.6, a left hold already opens the Even AI
    // screen and the right temple's microphone by itself; this `0E 01` is
    // accepted and changes nothing then. It is sent anyway so the capture
    // has an open of its own, and with it the close it owes: the release
    // does not close the microphone.
    await bt.setMicrophone(true);
  }

  /// Stops the running capture and drops it: the wearer closed the screen
  /// it was shown on. Ends it properly, so the next hold starts a new one.
  Future<void> _cancelDictation(GlassSide side) async {
    if (!_isCapturing) return;
    _isCapturing = false;
    _holdWatchdog?.cancel();
    _holdWatchdog = null;
    debugPrint('[$side] Capture cancelled');
    if (_captureOnGlasses) {
      voiceCollector.isRecording = false;
      voiceCollector.reset();
    } else {
      _stopListening();
    }
    await BluetoothManager().setMicrophone(false);
  }

  /// Stop capturing, transcribe what was said and hand it to the dictation log.
  Future<void> _finishDictation(GlassSide side) async {
    if (!_isCapturing) {
      debugPrint('[$side] No capture in progress');
      return;
    }
    _isCapturing = false;
    _holdWatchdog?.cancel();
    _holdWatchdog = null;

    if (_noteListDeferred) {
      _noteListDeferred = false;
      unawaited(requestVoiceNoteList());
    }

    final bt = BluetoothManager();

    if (!_captureOnGlasses) {
      // The platform recogniser reports its own result through _onSpeechResult.
      _stopListening();
      await bt.setMicrophone(false);
      return;
    }

    voiceCollector.isRecording = false;
    // Read before the close: the microphone counts as open only once audio
    // arrived, whatever the glasses answered to the open.
    final micWasLive = bt.microphone.isLive;
    await bt.setMicrophone(false);

    final encoded = await voiceCollector.getAllDataAndReset();
    if (encoded.isEmpty) {
      debugPrint('[$side] No audio captured (microphone '
          '${micWasLive ? 'was streaming' : 'never sent audio'})');
      await DictationService.singleton.showOnLens(micWasLive
          ? LensText.nothingUnderstood.text
          : LensText.noSoundFromMicrophone.text);
      return;
    }

    // Recorded first, transcribed after, and the raw codec bytes reach disk
    // before any native code runs — the order the official app follows with
    // its record.lc3. The decoder and the recogniser are the parts that
    // fail; what someone said should depend on neither.
    final audio = Uint8List.fromList(encoded);
    final raw = await _keepRaw(
      side: side,
      encoded: audio,
      source: RecordingSource.glassesLive,
    );

    if (raw == null) {
      debugPrint('[$side] Live capture could not be saved');
      await DictationService.singleton
          .showOnLens(LensText.recordingNotSaved.text);
      return;
    }

    // The left temple's hold is a question: it goes to the assistant.
    final kept = await _decodeKept(side: side, raw: raw, encoded: audio);
    await _transcribeKept(
      side: side,
      recording: kept.recording,
      pcm: kept.pcm,
      saveAsNote: false,
    );
  }

  void handleEvenAICommand(GlassSide side, int subcmd) async {
    // A yes/no question on the lens takes the single taps as its answer,
    // and keeps holds from starting a dictation over its microphone. First,
    // because a tap there is an answer, not a page turn.
    if (YesNoService.instance.handleTempleEvent(
      right: side == GlassSide.right,
      subcommand: subcmd,
    )) {
      return;
    }

    // A running teleprompter takes the taps itself, as page turns.
    if (GlassesTeleprompter.isActive && (subcmd == 0 || subcmd == 1)) return;

    // The player's gestures: the double-tap shortcut, and taps while the
    // now-playing card is up. Whatever it does not claim carries on below,
    // and a tap off the card is never claimed.
    if (await NowPlayingService.singleton.handleGesture(side, subcmd)) return;

    switch (subcmd) {
      case 0:
      case 1:
        // A tap, or the glasses closing what was on the lens — a double
        // tap, or, analysed in the firmware 1.6.6, the glasses taken off or
        // put away, silent mode (once a second while it lasts, including the
        // one the app sets itself when the display is off), an out-of-range
        // temperature, the end of their Even AI screen. Only the touchpad
        // capture is ever ended here; any other microphone belongs to the
        // function that opened it. See TouchpadCapture.
        final cause = GlassesState.instance.closeCause();
        if (subcmd == 0) {
          debugPrint('[$side] Screen closed (${cause.name})');
        } else {
          debugPrint(
            '[$side] Page ${side == GlassSide.left ? 'up' : 'down'} control',
          );
        }
        switch (TouchpadCapture.step(
          event: subcmd,
          capturing: _isCapturing,
          cause: cause,
        )) {
          case CaptureStep.finish:
            await _finishDictation(side);
          case CaptureStep.cancel:
            await _cancelDictation(side);
          case CaptureStep.keep:
            break;
        }
        break;
      case 23:
      case 24:
        // A hold (0x17) and its release (0x18), never a tap. They come from
        // the temple that runs Even AI, the left one: a question for the
        // assistant. A hold on the right is the firmware's quick note, a
        // dictated note, fetched through 0x21 below. See TouchpadHold.
        switch (TouchpadHold.step(event: subcmd, capturing: _isCapturing)) {
          case HoldStep.begin:
            await _beginDictation(side);
          case HoldStep.finish:
            await _finishDictation(side);
          case HoldStep.none:
            debugPrint('[$side] Hold released with no capture running');
        }
        break;

      default:
        // Named where the community has a name for it, reported as unnamed
        // where nobody does — rather than "unknown" for both.
        debugPrint('[$side] ${StateEvent.describe(subcmd)}, not acted on');
    }
  }

  /// A `0E` reply. Only the right temple is ever asked, so only its replies
  /// mean anything; a refusal gets one spaced second try there, not the
  /// immediate resend that used to loop for as long as the glasses refused.
  void handleMicResponse(GlassSide side, List<int> data) {
    if (side != GlassSide.right) {
      debugPrint('[$side] Microphone reply from the left temple, ignored');
      return;
    }
    BluetoothManager().microphone.handleReply(data);
  }

  // Make this function async
  Future<void> handleVoiceData(
    GlassSide side,
    int seq,
    List<int> voiceData,
  ) async {
    debugPrint(
      '[$side] Received voice data chunk: seq=$seq, length=${voiceData.length}',
    );

    // The first packet, not the C9, is what shows the microphone is open.
    if (side == GlassSide.right) BluetoothManager().microphone.handleAudio();

    // Buffered for whoever opened the stream: glasses-microphone dictation,
    // the teleprompter's voice mode, live captions. Checking the dictation
    // microphone setting here as well used to starve the last two whenever
    // dictation was set to the phone — which never sets isRecording, so it
    // is unaffected either way.
    if (voiceCollector.isRecording) {
      voiceCollector.addChunk(seq, voiceData);
    } else {
      debugPrint('[$side] Not recording, discarding voice data');
    }

    // This check seems redundant now as stop command (24) handles mic disabling
    // final bt = BluetoothManager();
    // if (!voiceCollector.isRecording && ! _isListening) { // Check both states
    //   bt.setMicrophone(false);
    // }
  }

  /// A 0x21 from the firmware: its flash holds recorded voice notes.
  ///
  /// The firmware records a quicknote on its own when the right touchbar is
  /// held: the right temple's dictation. Each one is fetched, kept,
  /// transcribed and filed as a note and in the dictation history, never
  /// sent to the assistant — the announcement is a list, not a touchpad
  /// event, so acting on it cannot double-toggle the left temple's capture.
  void handleQuickNoteCommand(GlassSide side, List<int> data) {
    // A recording in flash and the live `F1` stream exclude each other
    // (analysed in firmware 1.6.6), so this is never the speech a running
    // dictation is streaming. The fetch only waits so that its transfer
    // does not share the link with the capture; the list is asked for
    // again when the capture ends.
    if (_isCapturing) {
      debugPrint('[$side] Voice note announced during capture, deferred');
      _noteListDeferred = true;
      return;
    }

    // One transfer at a time: a list arriving mid-download would restart it
    // and throw away the chunks already in.
    if (_noteDownloadInFlight) {
      debugPrint('[$side] Voice note list during a download, deferred');
      return;
    }

    try {
      final notif = VoiceNoteNotification(Uint8List.fromList(data));
      debugPrint('[$side] Voice notes on glasses: ${notif.entries.length}');
      if (notif.entries.isEmpty) return;

      final right = BluetoothManager().rightGlass;
      if (right == null) {
        debugPrint('[$side] Right temple missing, cannot fetch voice notes');
        return;
      }

      VoiceNote? next;
      for (final entry in notif.entries) {
        if (entry.crc != null && _savedNoteCrcs.contains(entry.crc)) {
          // Already on the phone; its delete did not take. Ask again.
          if (entry.isDeletable) {
            right.sendData(entry.buildDeleteCommand(_noteSyncId++));
          }
        } else if ((_damagedNotes[_noteKey(entry)] ?? 0) >= 2) {
          // Kept as it arrived, twice damaged: not fetched again this run.
        } else {
          next ??= entry;
        }
      }
      if (next == null) return;

      _noteDownload = VoiceNoteDownload(next.index);
      _noteDownloadCrc = next.crc;
      _noteDownloadStarted = DateTime.now();
      debugPrint(
          '[$side] Fetching voice note #${next.index} from glasses flash');
      right.sendData(next.buildFetchCommand(_noteSyncId++));
    } catch (e) {
      debugPrint('[$side] Could not parse the voice note list: $e');
    }
  }

  /// One 0x1E audio chunk of the voice note being fetched.
  ///
  /// Layout read in the official Even app 1.6.5 (see docs/PROTOCOL_NOTES.md):
  /// `1E len len ? 02 total(LE16) index(LE16) id payload`. The transfer is
  /// done once as many packets as `total` have been counted, not when a
  /// particular index shows up — the firmware does not flag the last one.
  Future<void> handleQuickNoteAudioData(GlassSide side, List<int> data) async {
    if (data.length > 4 && data[4] == NoteSubCommands.REQUEST_AUDIO_INFO) {
      handleQuickNoteCommand(side, data); // The answer to a list request.
      return;
    }
    if (data.length > 4 && data[4] != NoteSubCommands.REQUEST_AUDIO_DATA) {
      debugPrint(
          '[$side] 0x1E subcmd 0x${data[4].toRadixString(16)}, not audio, ignored');
      return; // A text-note acknowledgement, not audio.
    }

    final download = _noteDownload;
    if (download == null) {
      debugPrint('[$side] Voice note audio with nothing being fetched');
      return;
    }
    if (!download.add(data)) {
      debugPrint('[$side] Voice note packet not for this download, ignored');
      return;
    }
    debugPrint(
        '[$side] Voice note chunk ${download.received}/${download.total}, '
        '${data.length - 10} audio bytes');

    if (!download.isComplete) return;

    debugPrint('[$side] Voice note complete: ${download.total} packets');
    final index = download.id;
    final crc = _noteDownloadCrc;
    final encoded = download.audio;
    _noteDownload = null;
    _noteDownloadCrc = null;
    _noteDownloadStarted = null;

    final bt = BluetoothManager();

    // Chunks are not acknowledged: counted complete, a transfer can still
    // miss one, with a repeat counted in its place. The list's crc covers
    // exactly what is downloaded (analysed in firmware 1.6.6), so a damaged
    // transfer is fetched once more before anything is saved or deleted.
    var keepGlassesCopy = false;
    if (!download.isIntact(crc)) {
      final note = VoiceNote(index: index, crc: crc);
      final damaged = (_damagedNotes[_noteKey(note)] ?? 0) + 1;
      _damagedNotes[_noteKey(note)] = damaged;
      final why = download.isWhole
          ? 'crc ${download.crc.toRadixString(16)}, '
              'listed ${crc?.toRadixString(16)}'
          : 'chunks missing';
      debugPrint('[$side] Voice note #$index damaged ($why), try $damaged');
      if (damaged < 2) {
        final right = bt.rightGlass;
        if (right != null) {
          _noteDownload = VoiceNoteDownload(index);
          _noteDownloadCrc = crc;
          _noteDownloadStarted = DateTime.now();
          await right.sendData(note.buildFetchCommand(_noteSyncId++));
        }
        return;
      }
      // Damaged twice: what arrived is kept, and so is the original.
      keepGlassesCopy = true;
    }

    if (encoded.isEmpty) {
      debugPrint('[$side] Voice note carried no audio; glasses copy kept');
      return;
    }

    // The audio goes to disk before anything else happens to it, raw, as it
    // arrived. What follows — freeing the flash slot, decoding,
    // transcribing — are all things that used to be able to destroy a
    // recording, and none runs until the phone holds its own copy.
    final raw = await _keepRaw(
      side: side,
      encoded: encoded,
      source: RecordingSource.glassesNote,
    );

    if (raw == null) {
      // Nothing reached disk, so the glasses hold the only copy and it
      // stays there. Deleting it now is precisely how a recording is lost
      // for good; a full flash is the lesser problem and it is recoverable.
      debugPrint(
          '[$side] Voice note could not be saved; leaving it on the glasses');
      try {
        await LensStrings.load();
        await bt.sendPriorityText(LensText.recordingStillOnGlasses.text);
      } catch (_) {}
      return;
    }

    // Only now. The phone has it, so the slot can be freed — before the
    // decoder runs, so that a decoder taking the app down cannot leave the
    // same recording on the glasses to be fetched, and fail, at every
    // connection. The id to delete is the one the list gave, which is what
    // the download echoed back. A damaged copy does not free the slot.
    final note = VoiceNote(index: index);
    if (keepGlassesCopy) {
      debugPrint('[$side] Voice note #$index kept as it arrived; '
          'the glasses copy stays');
    } else if (note.isDeletable) {
      if (crc != null) _savedNoteCrcs.add(crc);
      await bt.rightGlass?.sendData(note.buildDeleteCommand(_noteSyncId++));
    }

    // The right temple's hold is a dictated note: never a question.
    final kept = await _decodeKept(side: side, raw: raw, encoded: encoded);
    await _transcribeKept(
      side: side,
      recording: kept.recording,
      pcm: kept.pcm,
      saveAsNote: true,
      // Fetched in the background: nothing on the lens may close whatever
      // the wearer is doing at the time.
      interactive: false,
    );

    // Recordings are fetched one at a time; ask whether more are waiting.
    await requestVoiceNoteList();
  }

  /// The wake word was heard on the phone: the question a left hold asks,
  /// through the glasses microphone, ended by a pause instead of a release.
  ///
  /// The lens says it is listening (a held text page, on which the glasses
  /// do open their microphone), the question is recorded until the wearer
  /// stops talking ([SpeechEndpoint]), and from there it is the hold's
  /// path: kept, decoded, transcribed, asked. A double tap ends it as it
  /// ends a hold. Returns once the answer is handled, false without doing
  /// anything when the glasses or their microphone are taken.
  Future<bool> askAfterWakeWord() async {
    final bt = BluetoothManager();
    if (_isCapturing ||
        voiceCollector.isRecording ||
        YesNoService.instance.isAsking ||
        !bt.isConnected) {
      debugPrint('[wake] Glasses busy or away, wake word not acted on');
      return false;
    }
    _isCapturing = true;
    _captureOnGlasses = true;
    DictationService.singleton.beginSession();
    await LensStrings.load();

    voiceCollector.reset();
    voiceCollector.isRecording = true;
    try {
      // Sent whole before the microphone opens, with no reading pause: the
      // two would otherwise share the link.
      await bt.sendPriorityText(LensText.wakeWordListening.text,
          hold: true, delay: Duration.zero);
    } catch (e) {
      debugPrint('[wake] Could not show the listening page: $e');
    }
    if (!_isCapturing) return true;
    await bt.setMicrophone(true);
    debugPrint('[wake] Listening for the question on the glasses');

    final endpoint = SpeechEndpoint();
    final decoder = Lc3LiveDecoder();
    // Wall-clock limits as well as the endpoint's, which only counts audio
    // that arrived: a microphone that never streams, or stops, must not
    // keep the capture open.
    final clock = Stopwatch()..start();
    final hardLimit = endpoint.maxLength + const Duration(seconds: 3);
    int? last;
    var outcome = EndpointState.listening;
    try {
      while (_isCapturing && outcome == EndpointState.listening) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (!_isCapturing) break;
        if (clock.elapsed >= hardLimit) break;
        final packets = await voiceCollector.packetsAfter(last);
        if (packets.isEmpty) {
          // Nothing in three seconds: the hold's ending says the glasses
          // sent no sound.
          if (last == null && clock.elapsed >= const Duration(seconds: 3)) {
            break;
          }
          continue;
        }
        last = packets.last.index;
        final pcm = await decoder.decode(packets);
        if (pcm.isNotEmpty) outcome = endpoint.add(pcm);
      }
    } catch (e) {
      debugPrint('[wake] Endpoint watch failed: $e');
    } finally {
      decoder.close();
    }

    if (!_isCapturing) return true; // Ended meanwhile, by a double tap.
    debugPrint('[wake] Question over: ${outcome.name}, '
        '${endpoint.elapsedMs} ms of audio');
    if (outcome == EndpointState.nothingSaid) {
      await _cancelDictation(GlassSide.left);
      await DictationService.singleton
          .showOnLens(LensText.wakeWordNothingHeard.text);
      return true;
    }
    await _finishDictation(GlassSide.left);
    return true;
  }

  /// Writes captured audio to disk exactly as it arrived, before anything
  /// decodes it. Null only if nothing could be written: the caller is about
  /// to decide whether to delete the other copy.
  Future<Recording?> _keepRaw({
    required GlassSide side,
    required Uint8List encoded,
    required RecordingSource source,
  }) async {
    try {
      return await VoiceRecordings.singleton
          .saveRawLc3(encoded, source: source);
    } catch (e) {
      debugPrint('[$side] Could not write the recording to disk: $e');
      return null;
    }
  }

  /// Decodes a recording already on disk, and lets a playable WAV take the
  /// raw file's place.
  ///
  /// A failed decode loses nothing: the raw codec bytes stay, marked, so a
  /// working decoder can be pointed at them later.
  Future<({Recording recording, Uint8List pcm})> _decodeKept({
    required GlassSide side,
    required Recording raw,
    required Uint8List encoded,
  }) async {
    final store = VoiceRecordings.singleton;

    Uint8List pcm = Uint8List(0);
    try {
      pcm = await decodeAudio(encoded);
    } catch (e) {
      debugPrint('[$side] LC3 decoding failed: $e');
    }

    if (pcm.isEmpty) {
      debugPrint('[$side] LC3 gave no samples; keeping the raw codec bytes');
      await store.attachTranscriptError(
        raw.id,
        'Audio could not be decoded; kept as raw LC3.',
      );
      return (recording: raw, pcm: pcm);
    }

    try {
      final playable = await store.savePcm(
        pcm,
        source: raw.source,
        capturedAt: raw.capturedAt,
      );
      await store.remove(raw.id);
      return (recording: playable, pcm: pcm);
    } catch (e) {
      // The raw file is still there and the decoded audio is in hand: the
      // transcript need not wait for a second write to succeed.
      debugPrint('[$side] Could not store the decoded audio: $e');
      return (recording: raw, pcm: pcm);
    }
  }

  /// Runs speech recognition over audio that is already saved.
  ///
  /// Every failure here is annotated onto the stored recording rather than
  /// thrown away, because by this point the recording exists and none of
  /// these outcomes are a reason to pretend it does not.
  Future<void> _transcribeKept({
    required GlassSide side,
    required Recording recording,
    required Uint8List pcm,
    required bool saveAsNote,
    bool interactive = true,
  }) async {
    final store = VoiceRecordings.singleton;
    // A note fetched in the background had no capture to read it at.
    await LensStrings.load();

    // During a capture the wearer is waiting, on a screen the long press
    // opened: every ending says something and then closes, or the glasses
    // stay stuck there. A note fetched in the background stays quiet.
    Future<void> tell(String message) async {
      if (interactive) await DictationService.singleton.showOnLens(message);
    }

    if (pcm.isEmpty) {
      // Raw LC3 was kept; there is nothing a recogniser could read.
      await tell(LensText.recordingNotDecoded.text);
      return;
    }

    try {
      final transcript = await transcribeAudio(pcm);
      debugPrint('[$side] Transcribed: "$transcript"');

      if (transcript.trim().isEmpty) {
        await store.attachTranscriptError(
          recording.id,
          'Nothing intelligible was recognised. The audio is kept.',
        );
        await tell(LensText.nothingUnderstood.text);
        return;
      }

      await store.attachTranscript(recording.id, transcript);
      await DictationService.singleton.record(
        transcript,
        saveAsNote: saveAsNote,
        recordingId: recording.id,
        interactive: interactive,
      );
    } on SpeechModelMissingException {
      await store.attachTranscriptError(
        recording.id,
        'No speech model installed. The audio is kept; install a model in '
        'Settings > Voice and it can be transcribed later.',
      );
      final message = LensText.noSpeechModel.text;
      if (interactive) {
        await tell(message);
      } else {
        try {
          await BluetoothManager().sendPriorityText(message);
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('[$side] Transcription failed: $e');
      await store.attachTranscriptError(
        recording.id,
        'Transcription failed. The audio is kept.',
      );
      await tell(LensText.transcriptionFailed.text);
    }
  }

  /// Dispose of all resources to prevent memory leaks
  void dispose() {
    _stopListening();
    // Note: speech_to_text doesn't require explicit disposal
  }
}
