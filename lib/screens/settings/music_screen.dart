import 'package:flutter/material.dart';

import 'package:g1_extended/models/media_session.dart';
import 'package:g1_extended/models/g1/touchpad.dart';
import 'package:g1_extended/models/temple_gestures.dart';
import 'package:g1_extended/services/double_tap_shortcut_service.dart';
import 'package:g1_extended/services/now_playing_service.dart';

/// What is playing on the lens, and which gestures drive the player.
///
/// Every gesture here is off until chosen. Both are gestures the firmware
/// hands to the phone (analysed in the firmware 1.6.6), not yet tried on a
/// pair of glasses, and the one time this app answered a gesture the
/// firmware also answers, the firmware won. Taps invite tapping fast, and
/// fast taps add up to counts the glasses act on alone, so the screen says
/// so ([TouchpadTaps]).
class MusicSettingsScreen extends StatefulWidget {
  const MusicSettingsScreen({super.key});

  @override
  State<MusicSettingsScreen> createState() => _MusicSettingsScreenState();
}

class _MusicSettingsScreenState extends State<MusicSettingsScreen> {
  final NowPlayingService _nowPlaying = NowPlayingService.singleton;

  bool _loading = true;
  bool _enabled = true;
  bool _keep = true;
  bool _cardTaps = false;
  ({String text, bool fromSession, DateTime at})? _lastCard;
  bool _doubleTapForMusic = false;
  bool _settingDoubleTap = false;
  GestureAction _shortcut = GestureAction.firmware;

  static const Map<GestureAction, (String, String)> _shortcutChoices = {
    GestureAction.firmware: (
      'Nothing',
      'The double tap stays with the glasses, as before.',
    ),
    GestureAction.mediaPlayPause: (
      'Play or pause',
      'And the card shows the new state.',
    ),
    GestureAction.mediaShow: (
      'Show what is playing',
      'The card, without touching the player.',
    ),
    GestureAction.mediaNext: ('Next track', 'Skips, then shows the card.'),
    GestureAction.mediaPrevious: (
      'Previous track',
      'Or the start of this one, as players do a few seconds in.',
    ),
  };

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final enabled = await _nowPlaying.isEnabled();
    final keep = await _nowPlaying.isKeepEnabled();
    final lastCard = await NowPlayingService.lastCard();
    final cardTaps = await _nowPlaying.isCardTapsEnabled();
    final doubleTap = await DoubleTapShortcutService.singleton.isEnabled();
    final shortcut = await TempleGestureConfig.singleton
        .actionFor(TempleGesture.doubleTapShortcut);
    if (!mounted) return;
    setState(() {
      _enabled = enabled;
      _keep = keep;
      _lastCard = lastCard;
      _cardTaps = cardTaps;
      _doubleTapForMusic = doubleTap;
      _shortcut = shortcut;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final allowed =
        TempleGestureRules.allowed[TempleGesture.doubleTapShortcut]!;

    return Scaffold(
      appBar: AppBar(title: const Text('Music')),
      body: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          SwitchListTile(
            value: _enabled,
            title: const Text('Show what is playing'),
            subtitle: const Text(
              'Title, artist, where in the track, playing or paused. '
              'Spotify and any player that shows controls in its '
              'notification.',
            ),
            onChanged: (value) async {
              await _nowPlaying.setEnabled(value);
              if (mounted) setState(() => _enabled = value);
            },
          ),
          RadioGroup<bool>(
            groupValue: _keep,
            onChanged: (keep) async {
              if (keep == null) return;
              await _nowPlaying.setKeepEnabled(keep);
              if (mounted) setState(() => _keep = keep);
            },
            child: Column(
              children: [
                RadioListTile<bool>(
                  value: true,
                  enabled: _enabled,
                  title: const Text('Keep on the lens while playing'),
                  subtitle: Text(
                    'Redrawn at each track and pause, the progress every '
                    '${NowPlayingService.refreshEvery.inSeconds} s. Down '
                    'after ${NowPlayingService.pausedFor.inSeconds} s of '
                    'pause or on a double tap. It steps aside for '
                    'directions, the assistant and notifications, and '
                    'comes back after them.',
                  ),
                ),
                RadioListTile<bool>(
                  value: false,
                  enabled: _enabled,
                  title: Text(
                      'Show for ${NowPlayingService.showFor.inSeconds} s'),
                  subtitle: const Text('At each new track only.'),
                ),
              ],
            ),
          ),
          if (_lastCard case final card?) _lastCardTile(card),
          const Divider(),
          _heading('From the temples'),
          SwitchListTile(
            value: _cardTaps,
            title: const Text('Taps on the card change track'),
            subtitle: const Text(
              'While the card is on the lens: left temple, previous track; '
              'right temple, next. Anywhere else a tap keeps its usual '
              'meaning.\n${TouchpadTaps.rapidTapWarning}',
            ),
            onChanged: (value) async {
              await _nowPlaying.setCardTapsEnabled(value);
              if (mounted) setState(() => _cardTaps = value);
            },
          ),
          SwitchListTile(
            value: _doubleTapForMusic,
            title: const Text('Use the double tap for music'),
            subtitle: const Text(
              'Sets the glasses\' double-tap shortcut so that a double tap '
              'on the empty lens reaches the phone, for the action below. '
              'It replaces the shortcut set in the official Even app, the '
              'dashboard for example; turning this off puts it back. The '
              'touchpad then rests for two seconds after each one.',
            ),
            onChanged: _settingDoubleTap ? null : _setDoubleTapForMusic,
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text('Double-tap shortcut'),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Text(
              TempleGestureRules
                  .firmwareMeaning[TempleGesture.doubleTapShortcut]!,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          RadioGroup<GestureAction>(
            groupValue: _shortcut,
            onChanged: (action) async {
              if (action == null) return;
              await TempleGestureConfig.singleton
                  .setAction(TempleGesture.doubleTapShortcut, action);
              if (mounted) setState(() => _shortcut = action);
            },
            child: Column(
              children: [
                for (final action in allowed)
                  RadioListTile<GestureAction>(
                    value: action,
                    title: Text(_shortcutChoices[action]?.$1 ?? action.wire),
                    subtitle: _shortcutChoices[action] == null
                        ? null
                        : Text(_shortcutChoices[action]!.$2),
                  ),
              ],
            ),
          ),
          const Divider(),
          _heading('Try it'),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              'Drives the player from here and shows the card on the glasses, '
              'the same way the temples do.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Wrap(
              spacing: 8,
              children: [
                _tryButton(Icons.music_note, 'Show', MediaCommand.show),
                _tryButton(
                    Icons.skip_previous, 'Previous', MediaCommand.previous),
                _tryButton(
                    Icons.play_arrow, 'Play / pause', MediaCommand.playPause),
                _tryButton(Icons.skip_next, 'Next', MediaCommand.next),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 16, 16, 16),
            child: Text(
              'The player is read and driven through Android\'s media '
              'sessions, the same ones the lock screen uses: no Spotify '
              'account, no key, and it works for any player. Reading them '
              'needs the notification access the app already asks for; '
              'without it, commands are sent as media keys and the card '
              'shows what the notification says.',
              style: TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _setDoubleTapForMusic(bool value) async {
    setState(() => _settingDoubleTap = true);
    final service = DoubleTapShortcutService.singleton;
    final message = value ? await service.enable() : await service.disable();
    final enabled = await service.isEnabled();
    if (!mounted) return;
    setState(() {
      _settingDoubleTap = false;
      _doubleTapForMusic = enabled;
    });
    if (message != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  /// What the last card said, as sent: when the lens shows less, the
  /// difference is on the glasses' side.
  Widget _lastCardTile(({String text, bool fromSession, DateTime at}) card) {
    final time = TimeOfDay.fromDateTime(card.at).format(context);
    final source = card.fromSession
        ? "from the player's media session"
        : 'from its notification alone: the media session could not be read';
    return ListTile(
      title: const Text('Last card sent'),
      subtitle: Text('${card.text}\n\n$time, $source'),
      isThreeLine: true,
    );
  }

  Widget _heading(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Text(
          text.toUpperCase(),
          style: const TextStyle(
            fontSize: 12,
            letterSpacing: 1.2,
            fontWeight: FontWeight.w600,
          ),
        ),
      );

  Widget _tryButton(IconData icon, String label, MediaCommand command) =>
      TextButton.icon(
        icon: Icon(icon, size: 20),
        label: Text(label),
        onPressed: () => _nowPlaying.perform(command),
      );
}
