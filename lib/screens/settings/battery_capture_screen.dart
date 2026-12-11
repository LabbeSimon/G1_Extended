import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import 'package:g1_extended/services/battery_frame_log.dart';
import 'package:g1_extended/services/diagnostic_report.dart';
import 'package:g1_extended/theme/app_theme.dart';

/// Captures raw battery frames so the undocumented bytes can be identified.
///
/// The document's own byte layout for this frame contradicts its sample
/// data. The way to settle a byte is to record frames in states you control
/// and see which one follows the state: put the glasses in, take them out,
/// plug the case in, unplug it. The case's own level is not among them:
/// analysed in the firmware 1.6.6, it only arrives as `F5 0F`, while the
/// glasses are in the case, and byte 3 of this frame is a value copied from
/// the other temple.
class BatteryCaptureScreen extends StatefulWidget {
  const BatteryCaptureScreen({super.key});

  @override
  State<BatteryCaptureScreen> createState() => _BatteryCaptureScreenState();
}

class _BatteryCaptureScreenState extends State<BatteryCaptureScreen> {
  final BatteryFrameLog _log = BatteryFrameLog.singleton;

  bool _redacted = true;
  StreamSubscription<int>? _counter;

  /// The states worth capturing, in the order that isolates one variable
  /// at a time.
  static const List<String> _states = [
    'worn, case unplugged',
    'in case, case unplugged',
    'in case, case plugged in',
    'out of case, case plugged in',
    'case empty and plugged in',
  ];

  /// Writes the report, shows what it contains, then hands it to the share
  /// sheet. Nothing leaves until the user picks where it goes.
  Future<void> _export() async {
    final report = await DiagnosticReport.singleton.build();
    if (!mounted) return;

    final frames = (report['batteryFrames'] as Map)['frames'] as List;
    final directions =
        ((report['navigation'] as Map?)?['entries'] as List?)?.length ?? 0;

    final proceed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Export diagnostics'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('The file contains:'),
            const SizedBox(height: 12),
            const Text('• app version and package name'),
            const Text('• operating system and its version'),
            const Text('• whether the glasses are connected, and their names'),
            const Text('• battery percentages'),
            Text('• ${frames.length} captured battery frame(s)'),
            Text('• $directions line(s) of the directions log: what the '
                'navigation app posted and what the glasses answered'),
            const SizedBox(height: 8),
            if (_redacted)
              const Text(
                'Left out: the Bluetooth names of your glasses, your exact '
                'OS build, the package name, the texts and roads of the '
                'directions.',
                style: TextStyle(fontSize: 12),
              )
            else
              const Text(
                'Included: the Bluetooth names of your glasses, which carry '
                'their serial number, your exact OS build, and the texts '
                'and roads of the last directions.',
                style: TextStyle(fontSize: 12),
              ),
            const SizedBox(height: 12),
            const Text(
              'No GPS position, no contacts, no audio. It is written to a file '
              'and goes only where you send it.',
              style: TextStyle(fontSize: 12),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Export'),
          ),
        ],
      ),
    );

    if (!(proceed ?? false)) return;

    final file = await DiagnosticReport.singleton.write();
    await Share.shareXFiles(
      [XFile(file.path)],
      subject: 'G1 Extended diagnostics',
    );
  }

  @override
  void initState() {
    super.initState();
    DiagnosticReport.singleton.isRedacted().then((value) {
      if (mounted) setState(() => _redacted = value);
    });
    _counter = _log.frameCount.listen((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _counter?.cancel();
    // Recording keeps the radio busy every couple of seconds; leaving the
    // screen is as clear a sign as any that the user is done.
    _log.setEnabled(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final frames = _log.frames;
    final varying = _log.varyingPositions();
    final states = _log.capturedStates();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Battery frames'),
        actions: [
          IconButton(
            icon: const Icon(Icons.copy),
            tooltip: 'Copy all frames',
            onPressed: frames.isEmpty
                ? null
                : () async {
                    await Clipboard.setData(
                        ClipboardData(text: _log.export()));
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Copied')),
                      );
                    }
                  },
          ),
          IconButton(
            icon: const Icon(Icons.ios_share),
            tooltip: 'Export as JSON',
            onPressed: _export,
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: 'Clear',
            onPressed: () => setState(_log.clear),
          ),
        ],
      ),
      body: ListView(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: FilledButton.icon(
              onPressed: () => setState(
                () => _log.setEnabled(!_log.enabled),
              ),
              icon: Icon(_log.enabled
                  ? Icons.stop_circle_outlined
                  : Icons.fiber_manual_record),
              label: Text(_log.enabled
                  ? 'Stop recording  ·  ${frames.length} frames'
                  : 'Start recording'),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              _log.enabled
                  ? 'Asking the glasses every '
                      '${BatteryFrameLog.pollInterval.inSeconds} s. Hold a '
                      'state for a few seconds, then pick the next one below.'
                  : 'The glasses only answer when asked, so recording polls '
                      'them continuously. Everything stays on the phone.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          SwitchListTile(
            value: _redacted,
            title: const Text('Leave out identifying details'),
            subtitle: const Text(
              'Omits the Bluetooth names of your glasses, which carry their '
              'serial number, and your exact OS build. Neither is needed to '
              'read a protocol frame.',
            ),
            onChanged: (value) async {
              await DiagnosticReport.singleton.setRedacted(value);
              if (mounted) setState(() => _redacted = value);
            },
          ),
          const Divider(),

          const Padding(
            padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Text(
              'Tag what you are doing, then hold that state for a few seconds '
              'so a frame or two lands. Change one thing at a time.',
              style: TextStyle(fontSize: 12),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final state in _states)
                  ChoiceChip(
                    label: Text(state, style: const TextStyle(fontSize: 12)),
                    selected: _log.currentNote == state,
                    onSelected: (selected) => setState(
                      () => _log.currentNote = selected ? state : null,
                    ),
                  ),
              ],
            ),
          ),
          const Divider(height: 32),

          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              states.length < 2
                  ? 'States captured: ${states.length}. Comparing frames only '
                      'means something across different states — capture at '
                      'least two, changing one thing between them.'
                  : 'States captured: ${states.join(', ')}.\n\nBytes below '
                      'are the ones that moved when the state changed. A byte '
                      'that never moves does not follow the state.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          for (final entry in varying.entries)
            if (entry.value.isNotEmpty)
              ListTile(
                dense: true,
                title: Text('${entry.key}: bytes ${entry.value.join(', ')}'),
                subtitle: Text('${entry.value.length} moved between states'),
              ),
          const Divider(height: 32),

          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              frames.isEmpty
                  ? 'No frames yet. Turn recording on and connect the glasses.'
                  : '${frames.length} frame(s), newest first',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          const SizedBox(height: 8),
          for (final frame in frames)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
              child: Text(
                frame.toString(),
                style: const TextStyle(
                  fontFamily: AppTheme.technicalFont,
                  fontSize: 11,
                  color: AppColors.inkMuted,
                ),
              ),
            ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}
