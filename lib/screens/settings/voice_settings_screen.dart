import 'dart:async';

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/speech_model.dart';
import 'package:g1_extended/services/dictation_service.dart';
import 'package:g1_extended/services/ha_speech_to_text.dart';
import 'package:g1_extended/services/home_assistant_service.dart';
import 'package:g1_extended/services/voice_pipeline.dart';
import 'package:g1_extended/services/vosk_model_manager.dart';
import 'package:g1_extended/services/wake_word_keeper.dart';
import 'package:g1_extended/services/wake_word_microphone.dart';
import 'package:g1_extended/services/wake_word_vocabulary.dart';
import 'package:g1_extended/services/voice_input_service.dart';
import 'package:g1_extended/services/wake_word_service.dart';

/// Voice settings: wake word, which microphone to dictate through, and the
/// offline speech model everything on this screen depends on.
class VoiceSettingsScreen extends StatefulWidget {
  const VoiceSettingsScreen({super.key});

  @override
  State<VoiceSettingsScreen> createState() => _VoiceSettingsScreenState();
}

class _VoiceSettingsScreenState extends State<VoiceSettingsScreen> {
  final WakeWordService _wakeWord = WakeWordService.singleton;
  final VoiceInputService _voiceInput = VoiceInputService.singleton;
  final VoskModelManager _models = VoskModelManager.singleton;

  bool _loading = true;
  WakeWordMode _wakeWordMode = WakeWordMode.off;
  String? _wakeWordStatus;
  Timer? _statusTimer;
  SpeechEngine _engine = SpeechEngine.vosk;
  bool _houseConfigured = false;
  List<String> _providers = const [];
  String? _provider;
  SpeechRunReport? _lastRun;
  double _sensitivity = 0.5;
  String _wakeWordValue = 'computer';
  bool _useGlassesMic = true;
  bool _modelInstalled = false;
  int _modelBytes = 0;
  double _downloadProgress = 0;
  bool _downloading = false;
  SpeechModel _model = SpeechModel.english;

  @override
  void initState() {
    super.initState();
    _load();
    _models.downloadProgress.listen((value) {
      if (mounted) setState(() => _downloadProgress = value);
    });
    // What the background service last did: listening or why not, and
    // which engine heard the last question.
    unawaited(_refreshStatus());
    _statusTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(_refreshStatus());
    });
  }

  @override
  void dispose() {
    _statusTimer?.cancel();
    super.dispose();
  }

  Future<void> _refreshStatus() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final status = prefs.getString(WakeWordKeeper.statusKey);
    final lastRun = await SpeechRunReport.load();
    if (!mounted) return;
    setState(() {
      _wakeWordStatus = status;
      _lastRun = lastRun;
    });
  }

  Future<void> _load() async {
    await _models.loadSelection();
    await _wakeWord.initialize();
    await _voiceInput.initialize();

    final glassesMic = await DictationService.usesGlassesMicrophone();
    final installed = await _models.isModelInstalled();
    final size = installed ? await _wakeWord.getModelSize() : 0;
    final prefs = await SharedPreferences.getInstance();
    final mode = WakeWordMode.from(prefs);
    final engine = await SpeechEngine.chosen();
    final houseConfigured = await HomeAssistantService.singleton.isConfigured();
    final provider = prefs.getString(HaSpeechToText.providerKey);

    if (!mounted) return;
    setState(() {
      _model = _models.model;
      _wakeWordMode = mode;
      _engine = engine;
      _houseConfigured = houseConfigured;
      _provider = provider;
      _sensitivity = _wakeWord.sensitivity;
      _wakeWordValue = _wakeWord.wakeWord;
      _useGlassesMic = glassesMic;
      _modelInstalled = installed;
      _modelBytes = size;
      _loading = false;
    });
  }

  /// Switches recognition to another language.
  ///
  /// The wake word moves with it when the current one belongs to the language
  /// being left, because it could not be recognised afterwards: Vosk returns
  /// only words its model knows, so leaving "souffleur" set under the English
  /// model would give a wake word that can never fire and no indication why.
  Future<void> _setModel(SpeechModel next) async {
    await _models.setModel(next);

    if (!WakeWordVocabulary.isVerified(_wakeWord.wakeWord, next)) {
      await _wakeWord.setWakeWord(WakeWordVocabulary.defaultFor(next));
    }

    // Turn detection off across the change. It is holding a recogniser built
    // from the previous model, and the model it would need is very likely not
    // downloaded yet.
    if (_wakeWord.isEnabled) await _setWakeWordMode(WakeWordMode.off);

    await _load();
  }

  Future<void> _setEngine(SpeechEngine engine) async {
    await SpeechEngine.choose(engine);
    HaSpeechToText.singleton.forget();
    if (mounted) setState(() => _engine = engine);
    if (engine == SpeechEngine.homeAssistant) await _loadProviders();
  }

  Future<void> _loadProviders() async {
    final list = await HaSpeechToText.singleton.providers();
    if (!mounted) return;
    setState(() => _providers = list);
    if (list.isEmpty) {
      _notify('Home Assistant listed no speech-to-text engine. Check the '
          'address and token in Settings > Home Assistant, and that an '
          'engine such as Whisper is set up there.');
    }
  }

  Future<void> _setProvider(String? entityId) async {
    await HaSpeechToText.chooseProvider(entityId);
    HaSpeechToText.singleton.forget();
    if (mounted) setState(() => _provider = entityId);
  }

  /// Chooses when the wake word listens, and starts or stops the
  /// microphone service accordingly: from here, while the app is on
  /// screen, the only moment Android allows the start.
  Future<void> _setWakeWordMode(WakeWordMode mode) async {
    if (mode != WakeWordMode.off &&
        !await Permission.microphone.request().isGranted) {
      _notify('The wake word needs the microphone permission.');
      return;
    }
    await _wakeWord.setMode(mode);
    if (mounted) setState(() => _wakeWordMode = mode);
    final result = await VoicePipeline.ensureMicrophoneService();
    switch (result) {
      case null:
      case MicrophoneStart.started:
        break;
      case MicrophoneStart.notVisible:
        _notify('Android starts the wake word only while the app is open: '
            'it will start next time it is.');
      case MicrophoneStart.noPermission:
        _notify('The wake word needs the microphone permission.');
      case MicrophoneStart.refused:
        _notify('Android refused to start the wake word.');
    }
    await _refreshStatus();
  }

  void _notify(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _setWakeWord(String word) async {
    await _wakeWord.setWakeWord(word);
    if (mounted) setState(() => _wakeWordValue = word);
  }

  Future<void> _setUseGlassesMic(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(DictationService.glassesMicrophoneKey, value);
    if (mounted) setState(() => _useGlassesMic = value);
  }

  Future<void> _downloadModel() async {
    setState(() => _downloading = true);
    // Download only. The model is handed to the native loader the first time
    // speech actually needs it, not here.
    await _models.ensureDownloaded();
    final installed = await _models.isModelInstalled();
    final size = installed ? await _wakeWord.getModelSize() : 0;
    if (!mounted) return;
    setState(() {
      _downloading = false;
      _modelInstalled = installed;
      _modelBytes = size;
    });
  }

  Future<void> _deleteModel() async {
    await _wakeWord.deleteModel();
    await VoicePipeline.ensureMicrophoneService();
    if (!mounted) return;
    setState(() {
      _modelInstalled = false;
      _modelBytes = 0;
      _wakeWordMode = WakeWordMode.off;
    });
  }

  String get _modelSizeLabel {
    if (_modelBytes <= 0) return 'not installed';
    return '${(_modelBytes / (1024 * 1024)).toStringAsFixed(0)} MB on device';
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text('Voice')),
      body: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          _header('Microphone'),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              'With the glasses microphone, what you say is recorded first, '
              'then turned into text once you let go of the touchpad: on '
              'the phone by the offline model below, or by your own Home '
              'Assistant if chosen under Speech recognition. The recording '
              'is kept on the phone. The phone microphone uses '
              'Android\'s own recogniser instead: live, nothing recorded, '
              'sometimes more accurate, and it may use the network.',
              style: TextStyle(fontSize: 12),
            ),
          ),
          RadioGroup<bool>(
            groupValue: _useGlassesMic,
            onChanged: (value) => _setUseGlassesMic(value ?? true),
            child: const Column(
              children: [
                RadioListTile<bool>(
                  value: true,
                  title: Text('Glasses microphone'),
                  subtitle: Text(
                    'Recorded, then transcribed once you let go. Hands free; '
                    'needs the offline model below.',
                  ),
                ),
                RadioListTile<bool>(
                  value: false,
                  title: Text('Phone microphone'),
                  subtitle: Text(
                    'Android\'s recogniser, live. Nothing recorded, nothing '
                    'to download.',
                  ),
                ),
              ],
            ),
          ),
          const Divider(),

          if (_models.suspectedBadModel) ...[
            ListTile(
              leading: const Icon(Icons.warning_amber_outlined),
              title: const Text('The speech model would not load'),
              subtitle: const Text(
                'It was left in a state that stopped the app from starting, '
                'so it is no longer loaded automatically. Remove it and '
                'download it again.',
              ),
              trailing: TextButton(
                onPressed: () async {
                  await _models.discardSuspectModel();
                  await _load();
                },
                child: const Text('Remove'),
              ),
            ),
            const Divider(),
          ],
          _header('Speech recognition'),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              'What turns the glasses\' audio into text, for questions, '
              'notes and the final text of live captions. Home Assistant '
              'sends the audio to your own Home Assistant, to the '
              'speech-to-text engine set up there (Whisper, for instance), '
              'and nowhere else. If it cannot answer within a few seconds '
              '(no network, an error), the offline model answers instead, '
              'and the log says so. Yes / no questions and the wake word '
              'always use the offline model: faster, and on the phone.',
              style: TextStyle(fontSize: 12),
            ),
          ),
          RadioGroup<SpeechEngine>(
            groupValue: _engine,
            onChanged: (value) => _setEngine(value ?? SpeechEngine.vosk),
            child: Column(
              children: [
                const RadioListTile<SpeechEngine>(
                  value: SpeechEngine.vosk,
                  title: Text('Offline model (Vosk)'),
                  subtitle: Text('On the phone. Nothing leaves it.'),
                ),
                RadioListTile<SpeechEngine>(
                  value: SpeechEngine.homeAssistant,
                  enabled: _houseConfigured,
                  title: const Text('Home Assistant (Whisper)'),
                  subtitle: Text(_houseConfigured
                      ? 'More accurate. The audio goes to your Home '
                          'Assistant; the offline model is the fallback.'
                      : 'Connect Home Assistant first, in Settings > '
                          'Home Assistant.'),
                ),
              ],
            ),
          ),
          if (_engine == SpeechEngine.homeAssistant)
            ListTile(
              title: const Text('Speech-to-text engine'),
              subtitle: Text(_provider ??
                  (_providers.isEmpty
                      ? 'The first one Home Assistant lists'
                      : 'The first one: ${_providers.first}')),
              trailing: PopupMenuButton<String>(
                icon: const Icon(Icons.expand_more),
                tooltip: 'Choose',
                onOpened: () {
                  if (_providers.isEmpty) unawaited(_loadProviders());
                },
                onSelected: (value) =>
                    _setProvider(value.isEmpty ? null : value),
                itemBuilder: (context) => [
                  const PopupMenuItem(value: '', child: Text('First listed')),
                  for (final id in _providers)
                    PopupMenuItem(value: id, child: Text(id)),
                ],
              ),
            ),
          if (_lastRun != null)
            ListTile(
              dense: true,
              title: const Text('Last transcription'),
              subtitle: Text(_describeRun(_lastRun!)),
            ),
          const Divider(),

          _header('Offline speech model'),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              'Recognition is limited to the words the model knows. The '
              'language chosen here therefore decides what dictation '
              'understands, and which wake words are possible at all. The '
              'app\'s own messages on the lens follow it too, in French or '
              'in English.',
              style: TextStyle(fontSize: 12),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Wrap(
              spacing: 8,
              children: [
                for (final option in SpeechModel.all)
                  ChoiceChip(
                    label: Text(option.languageLabel),
                    selected: option.id == _model.id,
                    onSelected: _downloading
                        ? null
                        : (chosen) {
                            if (chosen) _setModel(option);
                          },
                  ),
              ],
            ),
          ),
          ListTile(
            title: Text('Vosk small ${_model.languageLabel}'),
            subtitle: Text(_useGlassesMic
                ? _modelSizeLabel
                : '$_modelSizeLabel · not needed for the phone microphone'),
            trailing: _downloading
                ? SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(
                      value: _downloadProgress > 0 ? _downloadProgress : null,
                      strokeWidth: 2,
                    ),
                  )
                : _modelInstalled
                    ? IconButton(
                        icon: const Icon(Icons.delete_outline),
                        tooltip: 'Delete model',
                        onPressed: _deleteModel,
                      )
                    : IconButton(
                        icon: const Icon(Icons.download_outlined),
                        tooltip: 'Download model',
                        onPressed: _downloadModel,
                      ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              'Downloaded once from alphacephei.com. After that, speech never '
              'leaves the device.',
              style: TextStyle(fontSize: 12),
            ),
          ),
          const Divider(),

          _header('Temple gestures'),
          // There used to be a "left tap recalls a notification" switch
          // here. Analysed in the firmware 1.6.6, a tap on the dashboard, a
          // notification or the idle lens never reaches the phone, so the
          // switch could not work; it only ever fired on a hold's release.
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              'Hold the left temple and ask: the app records while you '
              'hold, transcribes when you let go and sends the question to '
              'the assistant. Hold the right temple to dictate a note: the '
              'glasses record it, and the app fetches it, transcribes it '
              'and files it under Notes and Dictation.\n\n'
              'Single taps only reach the app on its own text pages (an '
              'answer, a question, the music card, the teleprompter). On '
              'the dashboard, a notification or the idle lens the glasses '
              'keep them, so the app cannot give them a meaning there.',
              style: TextStyle(fontSize: 12),
            ),
          ),
          const Divider(),

          _header('Wake word'),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              'Say the wake word, then your question, with the phone in '
              'your pocket and the app closed: the phone microphone listens '
              'for the word only, with the offline model, and the question '
              'is then heard by the glasses, as with a left hold. Android '
              'shows a notification, with Stop, while it may listen, and '
              'listening pauses when the glasses are disconnected. Android '
              'starts it only while the app is open: after the phone '
              'restarts, open the app once. Battery: about 1 to 2 % an hour '
              'while listening (an estimate).',
              style: TextStyle(fontSize: 12),
            ),
          ),
          RadioGroup<WakeWordMode>(
            groupValue: _wakeWordMode,
            onChanged: (value) {
              if (value != null) _setWakeWordMode(value);
            },
            child: Column(
              children: [
                const RadioListTile<WakeWordMode>(
                  value: WakeWordMode.off,
                  title: Text('Off'),
                ),
                RadioListTile<WakeWordMode>(
                  value: WakeWordMode.worn,
                  enabled: _modelInstalled,
                  title: const Text('Only when the glasses are worn'),
                  subtitle: const Text('As the glasses estimate it. Saves '
                      'battery while they lie on a desk.'),
                ),
                RadioListTile<WakeWordMode>(
                  value: WakeWordMode.always,
                  enabled: _modelInstalled,
                  title: const Text('Always'),
                  subtitle: const Text('Whenever the glasses are connected.'),
                ),
              ],
            ),
          ),
          // What the background service genuinely does, not what the
          // preferences wish: a word the armed grammar did not contain was
          // once simply never produced, with nothing saying so.
          ListTile(
            dense: true,
            title: Text(_wakeWordSubtitle()),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Wrap(
              spacing: 8,
              children: [
                for (final word in WakeWordVocabulary.suggestionsFor(_model))
                  ChoiceChip(
                    label: Text(word),
                    selected: word == _wakeWordValue,
                    onSelected: (chosen) {
                      if (chosen) _setWakeWord(word);
                    },
                  ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: Text(
              'Only words the model can return are offered. A word outside '
              'its vocabulary is not recognised poorly — it is never returned '
              'at all, so detection would silently never fire.',
              style: TextStyle(fontSize: 12),
            ),
          ),
          if (_wakeWordMode != WakeWordMode.off) ...[
            ListTile(
              title: const Text('Sensitivity'),
              subtitle: Slider(
                value: _sensitivity,
                onChanged: (value) => setState(() => _sensitivity = value),
                onChangeEnd: _wakeWord.setSensitivity,
              ),
              trailing: Text('${(_sensitivity * 100).round()}%'),
            ),
          ],
        ],
      ),
    );
  }

  String _wakeWordSubtitle() {
    if (!_modelInstalled) return 'Download the offline model first.';
    if (_wakeWordMode == WakeWordMode.off) {
      return 'Say "$_wakeWordValue" to ask a question.';
    }
    return _wakeWordStatus ??
        'Starts once the glasses are connected through the app.';
  }

  String _describeRun(SpeechRunReport run) {
    final seconds = (run.millis / 1000).toStringAsFixed(1);
    final audio = (run.audioMillis / 1000).toStringAsFixed(1);
    final when = TimeOfDay.fromDateTime(run.at).format(context);
    final engine = run.engine == SpeechEngine.homeAssistant
        ? 'Home Assistant'
        : 'Offline model';
    final fallback = run.fallbackReason == null
        ? ''
        : '\nHome Assistant failed (${run.fallbackReason}), so the offline '
            'model answered.';
    return '$engine at $when: $seconds s for $audio s of audio.$fallback';
  }

  Widget _header(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
        child: Text(
          text.toUpperCase(),
          style: const TextStyle(
            fontSize: 12,
            letterSpacing: 1.2,
            fontWeight: FontWeight.w600,
          ),
        ),
      );
}
