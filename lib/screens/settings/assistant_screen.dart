import 'package:flutter/material.dart';

import 'package:g1_extended/screens/settings/home_assistant_screen.dart';
import 'package:g1_extended/screens/settings/voice_settings_screen.dart';
import 'package:g1_extended/services/aicore.dart';
import 'package:g1_extended/services/assistant_service.dart';
import 'package:g1_extended/services/dictation_service.dart';
import 'package:g1_extended/services/home_assistant_service.dart';
import 'package:g1_extended/services/vosk_model_manager.dart';
import 'package:g1_extended/theme/app_theme.dart';

/// Chooses who answers the glasses: Claude directly, Gemini Nano on the
/// phone through AICore, or Home Assistant.
class AssistantScreen extends StatefulWidget {
  const AssistantScreen({super.key});

  @override
  State<AssistantScreen> createState() => _AssistantScreenState();
}

class _AssistantScreenState extends State<AssistantScreen> {
  final AssistantService _assistant = AssistantService.singleton;
  final HomeAssistantService _house = HomeAssistantService.singleton;

  final _model = TextEditingController();
  final _apiKey = TextEditingController();
  final _prompt = TextEditingController();

  bool _loading = true;
  bool _enabled = false;
  bool _hadCredentials = false;
  bool _glassesMic = true;
  bool _speechModelReady = true;
  AssistantProvider _provider = AssistantProvider.claude;
  String _haAgent = '';
  bool _houseReady = false;
  List<HaEntity> _agents = const [];
  bool _testing = false;
  String? _testResult;

  AiCoreStatus? _aiStatus;
  bool _downloading = false;
  int _downloaded = 0;
  int _downloadTotal = 0;
  String? _downloadError;
  bool _claudeFallback = false;

  @override
  void initState() {
    super.initState();
    _load();
    _loadSpeech();
    _loadHouse();
    _loadAiCore();
  }

  /// Whether Gemini Nano can answer on this phone.
  Future<void> _loadAiCore() async {
    final status = await AiCore.instance.status();
    if (!mounted) return;
    setState(() => _aiStatus = status);
  }

  /// Has Android fetch the model, showing how far it got.
  Future<void> _downloadModel() async {
    setState(() {
      _downloading = true;
      _downloaded = 0;
      _downloadTotal = 0;
      _downloadError = null;
    });
    try {
      await AiCore.instance.download(onProgress: (downloaded, total) {
        if (!mounted) return;
        setState(() {
          _downloaded = downloaded;
          _downloadTotal = total;
        });
      });
    } on AiCoreException catch (e) {
      if (mounted) setState(() => _downloadError = e.problem.lensText);
    }
    if (!mounted) return;
    setState(() => _downloading = false);
    await _loadAiCore();
  }

  /// Whether a question can be understood at all: the glasses microphone
  /// records it and needs the offline model to turn it into text.
  Future<void> _loadSpeech() async {
    final glassesMic = await DictationService.usesGlassesMicrophone();
    final models = VoskModelManager.singleton;
    await models.loadSelection();
    final ready = !glassesMic || await models.isModelInstalled();
    if (!mounted) return;
    setState(() {
      _glassesMic = glassesMic;
      _speechModelReady = ready;
    });
  }

  /// Whether Home Assistant is connected, and which agents it offers: its
  /// own, plus any model added to it (Claude, Ollama…), each a
  /// `conversation.*` entity.
  Future<void> _loadHouse() async {
    final ready = await _house.isConfigured();
    final agents = ready ? await _house.conversationAgents() : <HaEntity>[];
    if (!mounted) return;
    setState(() {
      _houseReady = ready;
      _agents = agents;
    });
  }

  @override
  void dispose() {
    _model.dispose();
    _apiKey.dispose();
    _prompt.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final enabled = await _assistant.isEnabled();
    final provider = await _assistant.provider();
    _model.text = await _assistant.model();
    _apiKey.text = await _assistant.apiKey() ?? '';
    _prompt.text = await _assistant.prompt();
    final haAgent = await _assistant.haAgent();
    final hadCredentials = await _assistant.hasCredentials();
    final claudeFallback = await _assistant.claudeFallback();
    if (!mounted) return;
    setState(() {
      _enabled = enabled;
      _claudeFallback = claudeFallback;
      _hadCredentials = hadCredentials;
      _provider = provider;
      _haAgent = haAgent;
      _loading = false;
    });
  }

  Future<void> _save() async {
    await _assistant.setProvider(_provider);
    await _assistant.setModel(_model.text);
    await _assistant.setApiKey(_apiKey.text);
    await _assistant.setPrompt(_prompt.text);
    await _assistant.setHaAgent(_haAgent);

    // Pasting a key, or choosing a connected Home Assistant, is asking for
    // the assistant. Making people also find the switch above left every
    // question shown back as plain dictation. Only the first time: someone
    // who turned it off on purpose and then edits the prompt keeps it off.
    if (!_hadCredentials && await _assistant.hasCredentials()) {
      _hadCredentials = true;
      await _assistant.setEnabled(true);
      if (mounted) setState(() => _enabled = true);
    }
  }

  Future<void> _test() async {
    await _save();
    setState(() {
      _testing = true;
      _testResult = null;
    });

    // A thread of its own: the test sentence must not become the context
    // of the wearer's next real question.
    _assistant.forgetThread();
    final result = await _assistant.ask('Reply with the single word: ready.');
    _assistant.forgetThread();
    if (!mounted) return;

    setState(() {
      _testing = false;
      _testResult = switch (result) {
        AssistantAnswer(:final text) => text,
        AssistantFailure(:final reason) => reason,
      };
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final speech = _glassesMic
        ? 'Only the text of your question is sent, never the audio: it is '
            'recorded, then turned into text on the phone by the offline model.'
        : 'Only the text of your question is sent, never the audio. With the '
            'phone microphone, Android\'s own recogniser turns it into text, '
            'and it may use the network.';
    final onDeviceSpeech = _glassesMic
        ? 'Your question is recorded, then turned into text on the phone by '
            'the offline model.'
        : 'With the phone microphone, Android\'s own recogniser turns your '
            'question into text, and it may use the network.';
    final whenRefused = _claudeFallback
        ? 'Claude then answers instead, and the question goes to Anthropic '
            'with your key.'
        : 'Turn on the Claude option above to have Claude answer then.';

    return Scaffold(
      appBar: AppBar(
        title: const Text('Assistant'),
        actions: [
          IconButton(
            icon: const Icon(Icons.check),
            tooltip: 'Save',
            onPressed: () async {
              await _save();
              if (context.mounted) Navigator.of(context).pop();
            },
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Text(
              'Hold the left temple, ask, then let go: the answer appears on '
              'the lens. With no assistant set up, the question is kept '
              'under Dictation. The right temple dictates a note instead, '
              'which never goes to the assistant.',
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          if (!_speechModelReady)
            ListTile(
              leading: const Icon(Icons.download_outlined),
              title: const Text('Download the speech model first'),
              subtitle: Text(
                'Your question is recorded, then turned into text on the '
                'phone by an offline model '
                '(${VoskModelManager.singleton.model.languageLabel}). A '
                'one-time download, in Voice.',
              ),
              onTap: () async {
                await Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const VoiceSettingsScreen()),
                );
                _loadSpeech();
              },
            ),
          SwitchListTile(
            value: _enabled,
            title: const Text('Ask an assistant'),
            subtitle: const Text(
              'Speech is recognised on the phone, the text goes to the '
              'assistant chosen below, and the answer appears on the lens.',
            ),
            onChanged: (value) async {
              await _assistant.setEnabled(value);
              if (mounted) setState(() => _enabled = value);
            },
          ),
          const Divider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: SegmentedButton<AssistantProvider>(
              segments: const [
                ButtonSegment(
                  value: AssistantProvider.claude,
                  label: Text('Claude'),
                ),
                ButtonSegment(
                  value: AssistantProvider.onDevice,
                  label: Text('On device'),
                ),
                ButtonSegment(
                  value: AssistantProvider.homeAssistant,
                  label: Text('Home Assistant'),
                ),
              ],
              selected: {_provider},
              onSelectionChanged: (s) => setState(() => _provider = s.first),
            ),
          ),
          ...switch (_provider) {
            AssistantProvider.claude => _claudeFields(),
            AssistantProvider.onDevice => _onDeviceFields(),
            AssistantProvider.homeAssistant => _houseFields(),
          },
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: OutlinedButton.icon(
              onPressed: _testing ? null : _test,
              icon: _testing
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.play_arrow),
              label: const Text('Test it'),
            ),
          ),
          if (_testResult != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Text(
                _testResult!,
                style: const TextStyle(
                  fontFamily: AppTheme.technicalFont,
                  fontSize: 12,
                ),
              ),
            ),
          const Divider(height: 40),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            child: Text(
              switch (_provider) {
                AssistantProvider.claude =>
                  'Claude runs on Anthropic\'s servers. Your question and '
                      'the system prompt are sent to api.anthropic.com with '
                      'the key you paste; nothing is sent until you add one, '
                      'and there is no account or sign-in — only your key.\n\n'
                      '$speech Choose On device to keep everything on the '
                      'phone, or Home Assistant for a machine you own.',
                AssistantProvider.onDevice =>
                  'Gemini Nano runs on this phone, inside Android\'s AICore: '
                      'your question and its answer never leave it. No key, '
                      'no account, and it works offline once the model is '
                      'downloaded — by Android, from Google.\n\n'
                      'Android lets it answer only while this app is on '
                      'screen; with the phone in a pocket it may refuse. '
                      '$whenRefused\n\n$onDeviceSpeech',
                AssistantProvider.homeAssistant =>
                  'Your question goes to your own Home Assistant, to the '
                      'agent chosen above, and to nothing else. What that '
                      'agent does with it — answer on its own, or ask a model '
                      'you added to Home Assistant — is set up over there.\n\n'
                      '$speech',
              },
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _claudeFields() => [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
          child: TextField(
            controller: _model,
            decoration: const InputDecoration(
              labelText: 'Model',
              hintText: AssistantService.defaultClaudeModel,
              helperText: 'Empty uses ${AssistantService.defaultClaudeModel} '
                  '— fast and cheap. Try claude-opus-5 for harder questions.',
              helperMaxLines: 2,
              border: OutlineInputBorder(),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
          child: TextField(
            controller: _apiKey,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: 'Claude API key',
              helperText: 'From console.anthropic.com. Stored in the Android '
                  'keystore, sent only to api.anthropic.com.',
              helperMaxLines: 2,
              border: OutlineInputBorder(),
            ),
          ),
        ),
        _promptField(),
      ];

  /// Tone and manner, shared by Claude and the on-device model.
  Widget _promptField() => Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
        child: TextField(
          controller: _prompt,
          maxLines: 4,
          decoration: const InputDecoration(
            labelText: 'System prompt',
            helperText: 'Tone and manner. The size of the lens and your '
                'dictation language are always added to it.',
            helperMaxLines: 3,
            border: OutlineInputBorder(),
          ),
        ),
      );

  List<Widget> _onDeviceFields() {
    final status = _aiStatus;
    final (icon, title, subtitle) = switch (status) {
      null => (Icons.hourglass_empty, 'Checking AICore…', ''),
      AiCoreStatus.available => (
          Icons.check_circle_outline,
          'Gemini Nano is ready',
          'Answers on the phone, offline, with no key.',
        ),
      AiCoreStatus.downloadable => (
          Icons.download_outlined,
          'Gemini Nano is not downloaded yet',
          'A one-time download, done by Android. Keep the app open while '
              'it runs.',
        ),
      AiCoreStatus.downloading => (
          Icons.downloading,
          'Gemini Nano is downloading',
          'Android is fetching the model. Check again in a moment.',
        ),
      AiCoreStatus.unavailable => (
          Icons.block,
          'Not available on this phone',
          'AICore runs Gemini Nano on recent phones only (Pixel 9 and '
              'later, Galaxy S25 and later…), with Android and AICore up '
              'to date and the bootloader locked.',
        ),
    };
    final total = _downloadTotal;
    String megabytes(int bytes) => '${(bytes / 1e6).round()}';

    return [
      ListTile(
        contentPadding: const EdgeInsets.fromLTRB(16, 12, 8, 0),
        leading: Icon(icon),
        title: Text(title),
        subtitle: subtitle.isEmpty ? null : Text(subtitle),
        trailing: IconButton(
          icon: const Icon(Icons.refresh),
          tooltip: 'Check again',
          onPressed: _downloading ? null : _loadAiCore,
        ),
      ),
      if (status == AiCoreStatus.downloadable || _downloading)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: _downloading
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LinearProgressIndicator(
                      value: total > 0
                          ? (_downloaded / total).clamp(0.0, 1.0)
                          : null,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      total > 0
                          ? '${megabytes(_downloaded)} of '
                              '${megabytes(total)} MB'
                          : 'Starting the download…',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ],
                )
              : FilledButton.icon(
                  onPressed: _downloadModel,
                  icon: const Icon(Icons.download),
                  label: const Text('Download model'),
                ),
        ),
      if (_downloadError != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Text(_downloadError!, style: const TextStyle(fontSize: 12)),
        ),
      SwitchListTile(
        value: _claudeFallback,
        title: const Text('Use Claude when AICore can\'t answer'),
        subtitle: Text(_apiKey.text.trim().isEmpty
            ? 'Paste a Claude key under Claude first. Off, the lens says why '
                'AICore did not answer.'
            : 'App in the background, model missing, AICore busy: the '
                'question then goes to Claude, with your key.'),
        onChanged: (value) async {
          await _assistant.setClaudeFallback(value);
          if (mounted) setState(() => _claudeFallback = value);
        },
      ),
      _promptField(),
    ];
  }

  List<Widget> _houseFields() {
    if (!_houseReady) {
      return [
        ListTile(
          leading: const Icon(Icons.home_outlined),
          title: const Text('Connect Home Assistant first'),
          subtitle: const Text(
            'Its address and a long-lived token, in the Home Assistant '
            'settings. Every agent it offers then shows up here.',
          ),
          onTap: () async {
            await Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const HomeAssistantScreen()),
            );
            _loadHouse();
          },
        ),
      ];
    }

    // The saved agent may be gone from Home Assistant since; the default
    // stands in rather than a dropdown with nothing selected.
    final known = _agents.any((a) => a.entityId == _haAgent);
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
        child: DropdownButtonFormField<String>(
          initialValue: known ? _haAgent : '',
          isExpanded: true,
          decoration: const InputDecoration(
            labelText: 'Agent',
            helperText: 'Automatic picks a model Home Assistant runs — '
                'Claude, Ollama — and its own agent only when there is none. '
                'Add a model to Home Assistant and it appears here.',
            helperMaxLines: 2,
            border: OutlineInputBorder(),
          ),
          items: [
            const DropdownMenuItem(
              value: '',
              child: Text('Automatic'),
            ),
            for (final agent in _agents)
              DropdownMenuItem(
                value: agent.entityId,
                child: Text(agent.friendlyName, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (value) => setState(() => _haAgent = value ?? ''),
        ),
      ),
    ];
  }
}
