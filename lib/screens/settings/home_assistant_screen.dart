import 'package:flutter/material.dart';

import 'package:g1_extended/screens/settings/home_note_screen.dart';
import 'package:g1_extended/services/home_assistant_service.dart';

/// Connects the glasses to a Home Assistant instance.
///
/// Two separate things live here, and the screen keeps them apart because
/// people want them separately: speaking to the house, and reading a few of
/// its values on the lens.
class HomeAssistantScreen extends StatefulWidget {
  const HomeAssistantScreen({super.key});

  @override
  State<HomeAssistantScreen> createState() => _HomeAssistantScreenState();
}

class _HomeAssistantScreenState extends State<HomeAssistantScreen> {
  final HomeAssistantService _ha = HomeAssistantService.singleton;

  final _baseUrl = TextEditingController();
  final _token = TextEditingController();

  bool _loading = true;
  bool _enabled = false;
  bool _testing = false;
  String? _testResult;
  bool _testPassed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _baseUrl.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final enabled = await _ha.isEnabled();
    _baseUrl.text = await _ha.baseUrl();
    _token.text = await _ha.token() ?? '';
    if (!mounted) return;
    setState(() {
      _enabled = enabled;
      _loading = false;
    });
  }

  Future<void> _save() async {
    await _ha.setBaseUrl(_baseUrl.text);
    await _ha.setToken(_token.text);
  }

  Future<void> _test() async {
    await _save();
    setState(() {
      _testing = true;
      _testResult = null;
    });

    final result = await _ha.ping();
    if (!mounted) return;

    setState(() {
      _testing = false;
      _testPassed = result is HaOk;
      _testResult = switch (result) {
        HaOk(:final text) => text,
        HaFailure(:final reason) => reason,
      };
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Home Assistant'),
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
          SwitchListTile(
            value: _enabled,
            title: const Text('Connect to Home Assistant'),
            subtitle: const Text(
              'Speak to the house through the temple, and put a few of its '
              'values on the lens. Off by default, and nothing is contacted '
              'until you switch it on.',
            ),
            onChanged: (value) async {
              await _ha.setEnabled(value);
              if (mounted) setState(() => _enabled = value);
            },
          ),
          const Divider(),

          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: TextField(
              controller: _baseUrl,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Address',
                hintText: 'http://192.168.1.20:8123',
                helperText: 'The base address, not a dashboard page. Plain '
                    'http works on your own network; https keeps the token '
                    'off the wire.',
                helperMaxLines: 3,
                border: OutlineInputBorder(),
              ),
            ),
          ),

          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: TextField(
              controller: _token,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(
                labelText: 'Long-lived access token',
                helperText: 'Home Assistant > your profile > Security > '
                    'Long-lived access tokens. Kept in the phone keystore.',
                helperMaxLines: 3,
                border: OutlineInputBorder(),
              ),
            ),
          ),

          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: Row(
              children: [
                FilledButton.tonal(
                  onPressed: _testing ? null : _test,
                  child: Text(_testing ? 'Trying…' : 'Test the connection'),
                ),
                const SizedBox(width: 12),
                if (_testResult != null)
                  Expanded(
                    child: Text(
                      _testResult!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: _testPassed
                            ? theme.colorScheme.primary
                            : theme.colorScheme.error,
                      ),
                    ),
                  ),
              ],
            ),
          ),

          const Divider(height: 32),

          ListTile(
            title: const Text('On the dashboard'),
            subtitle: const Text(
              'A few values of the house in one note, seen by raising your '
              'head: a server, a room\'s temperature, an alarm.',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () async {
              await _save();
              if (!context.mounted) return;
              await Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => const HomeNoteScreen(),
              ));
            },
          ),

          const Divider(height: 32),

          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
            child: Text(
              'Hold a temple and say what you want — "turn off the hall '
              'light", "allume la cuisine". The whole sentence goes to Home '
              'Assistant, which does its own intent matching in your own '
              'language, and its reply appears on the lens.\n\n'
              'When no house is connected, those phrases are treated as '
              'ordinary questions instead.',
              style: theme.textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }
}
