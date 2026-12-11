import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'package:g1_extended/models/g1/device_information.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/glasses_settings_service.dart';
import 'package:g1_extended/theme/app_theme.dart';

typedef _Pair = ({String? left, String? right});

/// What the glasses are, as the official app's "Device information" page
/// shows it, and the button that forgets them.
///
/// Each value is read the way the official app reads it: the name and the
/// serial number from the temples' advertisement, the firmware versions from
/// the `2C` reply (the master temple's and the slave's, not left and right), the addresses from the Bluetooth link. The warranty
/// period is left out on purpose: the official app asks Even Realities'
/// server for it, by serial number, and this app talks to no server of
/// theirs. A row that could only ever say "unavailable" would be noise.
class DeviceInformationScreen extends StatefulWidget {
  const DeviceInformationScreen({super.key});

  @override
  State<DeviceInformationScreen> createState() =>
      _DeviceInformationScreenState();
}

class _DeviceInformationScreenState extends State<DeviceInformationScreen> {
  final GlassesSettingsService _service = GlassesSettingsService();
  final BluetoothManager _bluetooth = BluetoothManager.singleton;

  _Pair _advertised = (left: null, right: null);
  _Pair _templeSerials = (left: null, right: null);
  String? _firmware;
  ({String? id, String? name}) _left = (id: null, name: null);
  ({String? id, String? name}) _right = (id: null, name: null);
  String? _appVersion;
  bool _reading = false;
  bool _unpairing = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// What is cached first, so the page is never blank, then the glasses'
  /// own answers when they are connected.
  Future<void> _load() async {
    final info = await PackageInfo.fromPlatform();
    final advertised = await _bluetooth.advertisedSerials();
    final templeSerials = await _service.cachedSerials();
    final firmware = await _service.cachedFirmwareVersion();
    final left = await _bluetooth.savedTemple(GlassSide.left);
    final right = await _bluetooth.savedTemple(GlassSide.right);
    if (!mounted) return;
    setState(() {
      _appVersion = info.version;
      _advertised = advertised;
      _templeSerials = templeSerials;
      _firmware = firmware;
      _left = left;
      _right = right;
    });

    if (left.id == null && right.id == null) return;
    setState(() => _reading = true);
    try {
      if (_bluetooth.isConnected) {
        final fresh = await _service.readFirmwareVersion();
        if (mounted) setState(() => _firmware = fresh);
        final serials = await _service.readSerials();
        if (mounted) setState(() => _templeSerials = serials);
      }
      if (advertised.left == null && advertised.right == null) {
        final scanned = await _bluetooth.scanForAdvertisedSerials();
        if (mounted) setState(() => _advertised = scanned);
      }
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  Future<void> _copy(String label, String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('$label copied')));
  }

  Future<void> _confirmUnpair() async {
    final theme = Theme.of(context);
    final go = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Unpair Even G1?'),
        content: const Text(
          'The glasses are told to forget this phone, the link is dropped, '
          'and G1 Extended forgets them too. To use them again with this '
          'phone, pair them from the Glasses screen with Connect. Another '
          'phone can only pair while the glasses sit in their case with '
          'the lid open.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialog).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: theme.colorScheme.error,
              foregroundColor: theme.colorScheme.onError,
            ),
            onPressed: () => Navigator.of(dialog).pop(true),
            child: const Text('Unpair'),
          ),
        ],
      ),
    );
    if (go != true || !mounted) return;

    setState(() => _unpairing = true);
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    try {
      await _service.unpair();
    } finally {
      if (mounted) setState(() => _unpairing = false);
    }
    messenger.showSnackBar(const SnackBar(content: Text('Even G1 unpaired')));
    if (mounted) navigator.maybePop();
  }

  @override
  Widget build(BuildContext context) {
    final shown = GlassesAdvertisement.shown(
      left: _advertised.left,
      right: _advertised.right,
    );
    final serial = shown.serial;
    final paired = _left.id != null || _right.id != null;

    final rows = <_Row>[
      _Row('Device name', GlassesAdvertisement.displayName(serial)),
      const _Row('Model number', 'Even G1'),
      _Row(
        'Software version',
        _appVersion == null ? null : 'V $_appVersion',
        detail: 'G1 Extended, this app',
      ),
      _Row(
        'Firmware version',
        _firmware,
        missing: 'Read when connected',
      ),
      _Row(
        shown.label,
        serial,
        missing: 'Seen at the next scan',
        technical: true,
      ),
      if (_templeSerials.left != null)
        _Row('Left temple serial', _templeSerials.left, technical: true),
      if (_templeSerials.right != null)
        _Row('Right temple serial', _templeSerials.right, technical: true),
      _Row(
        'Bluetooth MAC · left',
        _left.id,
        detail: _left.name,
        technical: true,
      ),
      _Row(
        'Bluetooth MAC · right',
        _right.id,
        detail: _right.name,
        technical: true,
      ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: const Text('Device information'),
        bottom: _reading
            ? const PreferredSize(
                preferredSize: Size.fromHeight(2),
                child: LinearProgressIndicator(
                  minHeight: 2,
                  backgroundColor: Colors.transparent,
                ),
              )
            : null,
      ),
      body: ListView(
        padding: AppMetrics.pagePadding.copyWith(top: 8, bottom: 24),
        children: [
          if (!paired)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 12),
              child: Text(
                'No glasses paired. Values appear once a pair has been '
                'connected from the Glasses screen.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          Material(
            color: AppColors.tile,
            borderRadius: BorderRadius.circular(AppMetrics.tileRadius),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (var i = 0; i < rows.length; i++) ...[
                  if (i > 0)
                    const Divider(
                      height: 1,
                      indent: 18,
                      endIndent: 18,
                      color: AppColors.tileActive,
                    ),
                  _buildRow(rows[i]),
                ],
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 10, 4, 0),
            child: Text(
              'Tap or hold a value to copy it.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          if (paired) ...[
            const SizedBox(height: 28),
            _buildUnpairButton(),
          ],
        ],
      ),
    );
  }

  Widget _buildRow(_Row row) {
    final theme = Theme.of(context);
    final value = row.value;
    final copy = value == null ? null : () => _copy(row.label, value);

    return InkWell(
      onTap: copy,
      onLongPress: copy,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(row.label, style: theme.textTheme.bodyMedium),
                  if (row.detail != null) ...[
                    const SizedBox(height: 2),
                    Text(row.detail!, style: theme.textTheme.bodySmall),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 16),
            Flexible(
              child: Text(
                value ?? row.missing,
                textAlign: TextAlign.end,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: value == null ? AppColors.inkFaint : AppColors.inkMuted,
                  fontFamily: row.technical && value != null
                      ? AppTheme.technicalFont
                      : null,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildUnpairButton() {
    final error = Theme.of(context).colorScheme.error;
    return SizedBox(
      width: double.infinity,
      child: OutlinedButton(
        onPressed: _unpairing ? null : _confirmUnpair,
        style: OutlinedButton.styleFrom(
          foregroundColor: error,
          side: BorderSide(color: error.withValues(alpha: 0.5)),
          padding: const EdgeInsets.symmetric(vertical: 14),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppMetrics.tileRadius),
          ),
        ),
        child: _unpairing
            ? SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 1.6, color: error),
              )
            : const Text('Unpair Even G1'),
      ),
    );
  }
}

class _Row {
  const _Row(
    this.label,
    this.value, {
    this.detail,
    this.missing = 'Unknown',
    this.technical = false,
  });

  final String label;
  final String? value;

  /// A second, quieter line under the label.
  final String? detail;

  /// Shown, greyed, when there is no value yet. Not copied.
  final String missing;

  /// Identifiers read better in the monospace the app uses for them.
  final bool technical;
}
