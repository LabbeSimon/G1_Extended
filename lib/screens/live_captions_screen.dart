import 'dart:async';

import 'package:flutter/material.dart';

import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/translate.dart';
import 'package:g1_extended/models/speech_model.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/captions_lease.dart';
import 'package:g1_extended/services/glasses_microphone.dart';
import 'package:g1_extended/services/live_captions_session.dart';
import 'package:g1_extended/services/translation_service.dart';
import 'package:g1_extended/services/bluetooth_reciever.dart';
import 'package:g1_extended/services/speech_recognition_service.dart';
import 'package:g1_extended/services/vosk_model_manager.dart';
import 'package:g1_extended/utils/lc3.dart';

/// Live captions: what the glasses microphone hears, written on the glasses
/// display as it is spoken, translated if asked. Recognition (Vosk) and
/// translation (ML Kit) run on the device, with models downloaded once.
class LiveCaptionsScreen extends StatefulWidget {
  const LiveCaptionsScreen({super.key});

  @override
  State<LiveCaptionsScreen> createState() => _LiveCaptionsScreenState();
}

class _LiveCaptionsScreenState extends State<LiveCaptionsScreen> {
  /// How often buffered audio is drained and fed to the recogniser.
  static const Duration _drainInterval = Duration(milliseconds: 200);

  final BluetoothManager _bluetooth = BluetoothManager();

  Timer? _drainTimer;
  Timer? _refresh;
  Lc3LiveDecoder? _decoder;
  LiveTranscription? _session;
  StreamSubscription<HeardText>? _textSubscription;
  StreamSubscription<MicrophoneState>? _micSubscription;
  Translate? _display;
  CaptionsSession? _captions;

  bool _isRunning = false;
  String _caption = '';
  String _translated = '';

  /// Whether this screen opened the glasses microphone. Its close is owed
  /// on every way out, and only then: leaving the screen unused must not
  /// close a microphone something else is listening with.
  bool _micOpen = false;

  /// The language of the speech model chosen in Settings → Voice: what is
  /// listened for when nothing is translated.
  SpeechModel _chosen = SpeechModel.english;

  // Live translation of what is being said.
  bool _translate = false;
  String _from = 'en';
  String _to = 'fr';
  bool _modelsReady = false;
  bool _speechReady = false;
  bool _downloading = false;

  /// The languages the glasses can be listened to in: those with a speech
  /// model. The recogniser only returns words of its own language.
  static final Map<String, String> _spokenLanguages = {
    for (final model in SpeechModel.all)
      if (TranslationService.languages.containsKey(model.language))
        model.language: TranslationService.languages[model.language]!,
  };

  /// The firmware's own language ids, for the screen's header.
  static int _firmwareLanguage(String code) => TranslateLanguages.forCode(code);

  @override
  void initState() {
    super.initState();
    _loadTranslationState();
  }

  /// The speech model listened with.
  SpeechModel get _spokenModel => _translate
      ? SpeechModel.all.firstWhere((m) => m.language == _from,
          orElse: () => _chosen)
      : _chosen;

  Future<void> _loadTranslationState() async {
    final chosen = await VoskModelManager.chosen();
    final (from, to) = await TranslationService.singleton.pair();
    final ready = await TranslationService.singleton.modelsReady();
    if (!mounted) return;
    setState(() {
      _chosen = chosen;
      _from = _spokenLanguages.containsKey(from) ? from : chosen.language;
      _to = to;
      _modelsReady = ready;
    });
    final speechReady =
        await VoskModelManager.singleton.isInstalled(_spokenModel);
    if (mounted) setState(() => _speechReady = speechReady);
  }

  Future<void> _setPair(String from, String to) async {
    await TranslationService.singleton.setPair(from, to);
    await _loadTranslationState();
  }

  Future<void> _downloadModels() async {
    setState(() => _downloading = true);
    final speech =
        await VoskModelManager.singleton.ensureDownloadedOf(_spokenModel);
    final ok = await TranslationService.singleton.downloadModels();
    if (!mounted) return;
    setState(() {
      _downloading = false;
      _speechReady = speech;
      _modelsReady = ok;
    });
    if (!speech || !ok) _notify('The model download failed.');
  }

  @override
  void dispose() {
    _teardown();
    super.dispose();
  }

  void _notify(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _start() async {
    if (_isRunning) return;

    if (!_bluetooth.isConnected) {
      _notify('Glasses are not connected');
      return;
    }

    final spoken = _spokenModel;
    final from = spoken.language;
    final to = _translate ? _to : from;
    try {
      _session = await SpeechRecognitionService.singleton
          .startLiveTranscription(language: spoken, refine: true);
    } on SpeechModelMissingException {
      _notify('The ${spoken.languageLabel} speech model is not on the '
          'device: download it below or in Settings > Voice.');
      return;
    }

    // The screen's header names the pair; the same language twice when
    // nothing is translated.
    final display = Translate(
      fromLanguage: _firmwareLanguage(from),
      toLanguage: _firmwareLanguage(to),
    );
    _display = display;
    final captions = CaptionsSession(
      display: display,
      from: from,
      to: to,
      send: _bluetooth.sendCommandToGlasses,
      translate: (text) =>
          TranslationService.singleton.translateBetween(text, from, to),
      onTranslation: (text) {
        if (mounted) setState(() => _translated = text);
      },
    );
    _captions = captions;

    // Noted before the glasses are touched: if the app dies from here on,
    // the next connection closes what this opened.
    await CaptionsLease.take();
    await _bluetooth.sendCommandToGlasses(display.buildSetupCommand());

    // The right temple says whether a feature may start; 2 means another
    // one is open and has to be closed first, as the official app does.
    final answer = BluetoothReciever().awaitReply(
      0x50,
      timeout: const Duration(seconds: 2),
      accept: (reply) => reply.length >= 6 && reply[4] == 0x01,
      side: GlassSide.right,
    );
    await _bluetooth.rightGlass
        ?.sendData(display.buildRightGlassStartCommand());
    if ((await answer)?[5] == 0x02) {
      await _bluetooth.sendCommandToGlasses([0x18]);
      await Future.delayed(const Duration(milliseconds: 100));
    }

    for (final command in display.buildInitalScreenLoad()) {
      await _bluetooth.sendCommandToGlasses(command);
    }
    await Future.delayed(const Duration(milliseconds: 200));

    final receiver = BluetoothReciever();
    receiver.voiceCollector.reset();
    receiver.voiceCollector.isRecording = true;

    _micSubscription = _bluetooth.microphone.states.listen(captions.microphone);
    _micOpen = true;
    captions.start();
    await _bluetooth.setMicrophone(true);
    captions.microphone(_bluetooth.microphone.state);

    _textSubscription = _session!.heard.listen((heard) {
      captions.heard(heard.text,
          isFinal: heard.isFinal, revises: heard.revises);
      if (mounted) setState(() => _caption = captions.transcript);
    });

    // One decoder for the session: the codec carries on from one drain to
    // the next, and a lost packet is concealed rather than skipped.
    final decoder = Lc3LiveDecoder();
    _decoder = decoder;
    _drainTimer = Timer.periodic(_drainInterval, (_) async {
      final packets = await receiver.voiceCollector.takePackets();
      if (packets.isEmpty) return;
      try {
        final pcm = await decoder.decode(packets);
        captions.audio(packets: packets.length, pcmBytes: pcm.length);
        if (pcm.isNotEmpty) await _session?.feed(pcm);
      } catch (e) {
        captions.audio(packets: packets.length, pcmBytes: 0);
        captions.report.decodeFailures++;
        debugPrint('LiveCaptions: drain failed: $e');
      }
    });
    // The report is kept on disk as it goes: a session the app does not
    // survive is the one most worth reading.
    _refresh = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (timer.tick % 5 == 0) {
        unawaited(CaptionsReportStore.save(captions.report));
        unawaited(CaptionsLease.touch());
      }
      if (mounted) setState(() {});
    });

    setState(() => _isRunning = true);
  }

  Future<void> _stop() async {
    await _teardown();
    if (mounted) setState(() => _isRunning = false);
  }

  Future<void> _teardown() async {
    _drainTimer?.cancel();
    _drainTimer = null;
    _refresh?.cancel();
    _refresh = null;
    _decoder?.close();
    _decoder = null;

    await _textSubscription?.cancel();
    _textSubscription = null;
    await _micSubscription?.cancel();
    _micSubscription = null;

    final captions = _captions;
    _captions = null;
    if (captions != null) {
      captions.close();
      await CaptionsReportStore.save(captions.report);
    }

    await _session?.close();
    _session = null;
    final display = _display;
    _display = null;

    final receiver = BluetoothReciever();
    receiver.voiceCollector.isRecording = false;
    receiver.voiceCollector.reset();

    final micOpen = _micOpen;
    _micOpen = false;
    var closed = display == null;
    try {
      if (display != null && _bluetooth.isConnected) {
        // Stop translating, then leave the screen: without the last frame
        // the glasses stayed on their translation layout after Stop.
        await _bluetooth.sendCommandToGlasses(display.buildStopCommand());
      }
    } finally {
      // Right temple only, and never skipped: a microphone left open stays
      // open on the glasses.
      if (micOpen) await _bluetooth.setMicrophone(false);
    }
    if (display != null && _bluetooth.isConnected) {
      await Future.delayed(const Duration(milliseconds: 500));
      closed = await _bluetooth.rightGlass?.sendData([0x18]) ?? false;
    }
    await CaptionsLease.release(closed: closed);
  }

  Widget _languageDropdown({required bool isFrom}) {
    final value = isFrom ? _from : _to;
    final languages = isFrom ? _spokenLanguages : TranslationService.languages;
    return DropdownButtonFormField<String>(
      initialValue: languages.containsKey(value) ? value : languages.keys.first,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: isFrom ? 'They speak' : 'You read',
        border: const OutlineInputBorder(),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      ),
      items: [
        for (final entry in languages.entries)
          DropdownMenuItem(value: entry.key, child: Text(entry.value)),
      ],
      onChanged: _isRunning
          ? null
          : (code) {
              if (code == null) return;
              _setPair(isFrom ? code : _from, isFrom ? _to : code);
            },
    );
  }

  /// What the session has seen so far, in one line under the button.
  String _status() {
    final report = _captions?.report;
    if (report == null) return '';
    final mic = switch (_bluetooth.microphone.state) {
      MicrophoneState.live => 'microphone on',
      MicrophoneState.opening => 'waiting for the microphone',
      MicrophoneState.refused => 'microphone refused',
      MicrophoneState.closed => 'microphone closed',
    };
    return '$mic · ${report.audioPackets} audio packets · '
        '${report.texts} texts heard';
  }

  @override
  Widget build(BuildContext context) {
    final needsModels = _translate &&
        _from != _to &&
        (!_modelsReady || !_speechReady);
    return Scaffold(
      appBar: AppBar(title: const Text('Live captions')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            FilledButton.icon(
              onPressed: _isRunning ? _stop : _start,
              icon: Icon(_isRunning ? Icons.stop : Icons.mic),
              label: Text(_isRunning ? 'Stop' : 'Start'),
            ),
            if (_isRunning) ...[
              const SizedBox(height: 8),
              Text(_status(), style: Theme.of(context).textTheme.bodySmall),
            ],
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _translate,
              // The pair changes while stopped; mid-session the glasses'
              // layout is already headed with the old one.
              onChanged: _isRunning
                  ? null
                  : (value) {
                      setState(() => _translate = value);
                      _loadTranslationState();
                    },
              title: const Text('Translate what is said'),
              subtitle: Text(_translate
                  ? 'On the device, once its models are downloaded. Head '
                      'level, the lens shows the translation; look up to '
                      'see what was said.'
                  : 'Captions in ${_chosen.languageLabel}, the language '
                      'chosen in Settings > Voice.'),
            ),
            if (_translate) ...[
              Row(
                children: [
                  Expanded(child: _languageDropdown(isFrom: true)),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 8),
                    child: Icon(Icons.arrow_forward, size: 16),
                  ),
                  Expanded(child: _languageDropdown(isFrom: false)),
                ],
              ),
              if (needsModels)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: FilledButton.tonal(
                    onPressed: _downloading ? null : _downloadModels,
                    child: Text(_downloading
                        ? 'Downloading…'
                        : 'Download the speech and translation models '
                            '(~40 MB and ~30 MB a language, once)'),
                  ),
                ),
            ],
            const SizedBox(height: 16),
            Expanded(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _caption.isEmpty ? 'Nothing heard yet.' : _caption,
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                    if (_translate && _translated.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Text(
                        _translated,
                        style: Theme.of(context)
                            .textTheme
                            .bodyLarge
                            ?.copyWith(fontStyle: FontStyle.italic),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
