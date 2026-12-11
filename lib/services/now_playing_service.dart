import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:notification_listener_service/notification_event.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/services/experimental_features.dart';
import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/models/media_gestures.dart';
import 'package:g1_extended/models/media_session.dart';
import 'package:g1_extended/models/now_playing_card.dart';
import 'package:g1_extended/models/temple_gestures.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/even_ai_screen.dart';
import 'package:g1_extended/services/lens_text_width.dart';
import 'package:g1_extended/services/media_sessions.dart';
import 'package:g1_extended/services/native_navigation.dart';
import 'package:g1_extended/services/navigation_service.dart';

/// What is playing, on the lens, when it changes — and only then.
///
/// A player's notification is not an alert, and treating it as one is why
/// music was unpleasant on the glasses before this existed: Spotify rewrites
/// its ongoing notification continuously as the position advances, and every
/// one of those rewrites reached the ordinary notification path, so a single
/// song could flash the lens repeatedly while saying nothing new.
///
/// The rule here is the one navigation already follows: the wearer is told
/// when the *content* changes, never when the same content is merely
/// restated. Title and artist together are the identity of a track; a
/// position that moved is not a new track.
///
/// What goes on the lens is a card ([NowPlayingCard]) drawn on the phone's
/// own text screen, the one dictation and the assistant use: title, artist,
/// where in the track, playing or paused. Not the dashboard: its news pane
/// has never been seen working on real glasses, and the note slots carry the
/// notifications. The text screen is proven, takes a card at once, and — the
/// deciding part — while it is up the glasses report taps instead of acting
/// on them, which is what lets the card be driven from the temples (see
/// [MediaGestureRules]). The player's state comes from its media session
/// ([MediaSessions]); the notification remains the trigger, and the fallback
/// when the session cannot be read.
class NowPlayingService {
  NowPlayingService._internal()
      : _lens = const _GlassesLens(),
        _session = _playerSession,
        _now = DateTime.now;

  /// A service drawing on a stand-in lens, with no media session to read,
  /// for tests.
  @visibleForTesting
  NowPlayingService.test(
    NowPlayingLens lens, {
    DateTime Function()? now,
    Future<MediaSessionInfo?> Function(String prefer)? session,
  })  : _lens = lens,
        _session = session ?? ((_) async => null),
        _now = now ?? DateTime.now;

  static final NowPlayingService singleton = NowPlayingService._internal();
  factory NowPlayingService() => singleton;

  final NowPlayingLens _lens;

  /// The player's media session, [prefer]'s if it has one.
  final Future<MediaSessionInfo?> Function(String prefer) _session;

  final DateTime Function() _now;

  static Future<MediaSessionInfo?> _playerSession(String prefer) =>
      MediaSessions.singleton.current(prefer: prefer);

  /// Players whose ongoing notification describes a track.
  ///
  /// A list rather than a heuristic, deliberately: "has a media session" is
  /// not visible from a notification, and guessing from the shape of the
  /// text would swallow ordinary alerts from apps that happen to look
  /// similar. Anything absent here keeps its normal behaviour, which is the
  /// safe direction to be wrong in.
  static const Map<String, String> supportedApps = {
    'com.spotify.music': 'Spotify',
    'com.google.android.apps.youtube.music': 'YouTube Music',
    'com.google.android.youtube': 'YouTube',
    'deezer.android.app': 'Deezer',
    'com.apple.android.music': 'Apple Music',
    'com.soundcloud.android': 'SoundCloud',
    'tv.plex.labs.plexamp': 'Plexamp',
    'com.maxmpz.audioplayer': 'Poweramp',
    'org.videolan.vlc': 'VLC',
    'com.bambuna.podcastaddict': 'Podcast Addict',
    'au.com.shiftyjelly.pocketcasts': 'Pocket Casts',
    'com.ghostbusters.antennapod': 'AntennaPod',
    'de.danoeh.antennapod': 'AntennaPod',
    'code.name.monkey.retromusic': 'Retro Music',
    'com.aimp.player': 'AIMP',
  };

  static const String _enabledKey = 'now_playing_enabled';
  static const String _cardTapsKey = 'now_playing_card_taps';

  /// Even a genuine track change is not worth interrupting the lens for more
  /// often than this — skipping through a playlist would otherwise redraw
  /// once per skip, faster than anything can be read.
  static const Duration _minimumInterval = Duration(seconds: 3);

  /// A track announcement is news, not a status board: it says its piece and
  /// gets out of the way rather than sitting on the lens for the length of
  /// the song. Long enough to read four lines and reach for a temple.
  static const Duration _showFor = Duration(seconds: 8);

  /// How long a player takes to publish the next track after a skip. Read
  /// sooner, the card shows the track that was just left.
  static const Duration _skipSettle = Duration(milliseconds: 700);

  /// A second shortcut this close to the first is not a new double tap:
  /// only the touched temple sends F5 20, and the touchpad then ignores
  /// touches for two seconds (analysed in the firmware 1.6.6). Kept as a
  /// guard against a frame delivered twice — answered twice, a play/pause
  /// would undo itself.
  static const Duration _shortcutEcho = Duration(milliseconds: 700);

  String? _lastTrack;
  DateTime? _lastSent;

  /// The latest track skipped to within [_minimumInterval] of the last
  /// card, announced when the interval is over.
  (String, ServiceNotificationEvent)? _pending;
  Timer? _pendingTimer;
  Timer? _expiry;

  /// [BluetoothManager.priorityTextVersion] when the card was drawn; null
  /// when the card is not up.
  int? _cardVersion;

  /// The same, for whatever this service last drew, card or message: the
  /// only text its closing may take down.
  int? _drawnVersion;
  DateTime? _lastShortcut;

  /// The player last shown, so a command goes back to it when several have a
  /// session and none is playing.
  String? _lastPackage;

  /// True while a track is on the lens.
  bool get isShowing => _lastTrack != null;

  /// What is playing, or null when nothing is.
  String? get current => _lastTrack;

  /// Read fresh from disk, like [isCardTapsEnabled]: the switch is set in
  /// the interface isolate, and the one holding the glasses would otherwise
  /// keep the value it started with.
  Future<bool> isEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    try {
      await prefs.reload();
    } catch (e) {
      debugPrint('NowPlayingService: could not reload the settings: $e');
    }
    return (prefs.getBool(_enabledKey) ?? true) &&
        (prefs.getBool(ExperimentalFeatures.key) ?? false);
  }

  Future<void> setEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, enabled);
    if (!enabled) await _clear();
  }

  /// Whether taps on the card skip tracks. Off until chosen. The card is
  /// sent with status 0x30 then 0x40, and on such a page the glasses report
  /// a tap rather than act on it (analysed in the firmware 1.6.6, see
  /// [MediaGestureRules]); not yet tried on a pair of glasses.
  ///
  /// Read fresh from disk: set in the interface isolate, used in whichever
  /// one holds the glasses.
  Future<bool> isCardTapsEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs.getBool(_cardTapsKey) ?? false;
  }

  Future<void> setCardTapsEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_cardTapsKey, enabled);
  }

  /// True while the card is the thing on the lens: drawn, not timed out,
  /// and nothing has taken the text screen since.
  bool get cardOnLens =>
      _cardVersion != null && _cardVersion == _lens.textVersion;

  /// A trip is about to put directions on the lens. Directions win it, so
  /// what this service drew comes down now, before the navigation screen
  /// is asked for — analysed in the firmware 1.6.6, the glasses ignore
  /// that request while a text is up — and its timed close is called off:
  /// fired later, it would close the navigation screen instead.
  Future<void> yieldToDirections() async {
    _expiry?.cancel();
    _expiry = null;
    final drawn = _drawnVersion;
    _drawnVersion = null;
    _cardVersion = null;
    if (drawn == null || drawn != _lens.textVersion) return;
    await _closeLens();
  }

  /// True when this notification describes a track rather than an alert.
  bool isNowPlaying(ServiceNotificationEvent notification) {
    final package = notification.packageName ?? '';
    if (!supportedApps.containsKey(package)) return false;
    // A Spotify notification that is not ongoing is a recommendation or a
    // "your playlist is ready", not a transport control.
    return notification.onGoing == true;
  }

  /// Many players let their notification be swiped away once paused, and
  /// it stops being ongoing: still the player's, as long as the player has
  /// a media session. A recommendation from an app with none is an alert.
  Future<bool> _pausedPlayer(ServiceNotificationEvent notification) async {
    final package = notification.packageName ?? '';
    if (!supportedApps.containsKey(package)) return false;
    final session = await _session(package);
    return session != null && session.package == package;
  }

  /// Handles a player notification. Returns true when it consumed it, so the
  /// caller does not also send it down the ordinary notification path.
  Future<bool> handle(ServiceNotificationEvent notification) async {
    if (!isNowPlaying(notification) && !await _pausedPlayer(notification)) {
      return false;
    }

    // Consumed either way once it is recognised as a player: an ordinary
    // banner for every position update is precisely what this exists to
    // prevent, and that must hold whether or not the feature is switched on.
    if (!await isEnabled()) return true;

    if (notification.hasRemoved == true) {
      // The player went away with its card still up: the timed close is
      // about to be called off, so the card comes down now, if it is still
      // what this service left on the lens.
      final drawn = _drawnVersion;
      final onLens = drawn != null &&
          drawn == _lens.textVersion &&
          !_lens.directionsUnderWay;
      await _clear();
      if (onLens) await _closeLens();
      return true;
    }

    // Directions win the lens. Someone following a route through a junction
    // does not need the next song announced over the turn they are taking.
    if (_lens.directionsUnderWay) return true;

    // Glasses away: nothing to show, but still consumed. The track is not
    // recorded, so the next one is announced once they are back.
    if (!_lens.connected) return true;

    final track = format(notification.title, notification.content);
    if (track == null) return true;

    await _push(track, notification);
    return true;
  }

  /// A touchpad event, offered before anything else answers it. True when
  /// it drove the player, so the caller leaves it there.
  ///
  /// Returns at once for everything that is not the player's: a tap off the
  /// card is decided without reading any setting.
  Future<bool> handleGesture(GlassSide side, int event) async {
    if (_takesTheLensAway(event)) {
      _cardVersion = null;
      return false;
    }
    if (!MediaGestureRules.mayConcern(event)) return false;

    final onCard = cardOnLens;
    final isShortcut = event == StateEvent.doubleTapShortcut.id;
    if (!isShortcut && !onCard) return false;

    final command = MediaGestureRules.commandFor(
      event: event,
      side: side,
      cardOnLens: onCard,
      cardTaps: onCard && await isCardTapsEnabled(),
      shortcut: isShortcut
          ? await TempleGestureConfig.singleton
              .actionFor(TempleGesture.doubleTapShortcut)
          : GestureAction.firmware,
    );
    if (command == null) return false;

    if (isShortcut) {
      final now = _now();
      final last = _lastShortcut;
      _lastShortcut = now;
      if (last != null && now.difference(last) < _shortcutEcho) {
        debugPrint('NowPlayingService: [$side] shortcut echo, ignored');
        return true;
      }
    }

    debugPrint('NowPlayingService: [$side] ${command.name}');
    // Not awaited: the receiver should not sit on a skip's settle time
    // while the next event waits behind it.
    unawaited(perform(command));
    return true;
  }

  /// Events after which the card is no longer what the wearer sees: the
  /// firmware's own exit, the dashboard, a head lift.
  static bool _takesTheLensAway(int event) =>
      event == StateEvent.touchbarDoubleTap.id ||
      event == StateEvent.dashboardOpened.id ||
      event == StateEvent.headUp.id;

  /// Drives the player and shows the outcome on the lens.
  Future<void> perform(MediaCommand command) async {
    // Its messages and the card are written in the language chosen in the
    // app's screens, perhaps in another isolate.
    await LensStrings.load();
    final sessions = MediaSessions.singleton;
    final before = await sessions.current(prefer: _lastPackage);

    if (command == MediaCommand.show) {
      if (before == null) {
        await _showMessage(LensText.nothingPlaying.text);
      } else {
        await _showCard(before);
      }
      return;
    }

    if (!await sessions.send(command, before)) {
      await _showMessage(LensText.noPlayer.text);
      return;
    }

    if (before == null) {
      // Sent as a media key, to whichever player Android picks; without
      // notification access there is no session to read back.
      await _showMessage(switch (command) {
        MediaCommand.playPause => LensText.playPause.text,
        MediaCommand.next => LensText.nextTrack.text,
        MediaCommand.previous => LensText.previousTrack.text,
        MediaCommand.show => LensText.nothingPlaying.text,
      });
      return;
    }

    if (command == MediaCommand.playPause) {
      // Answered at once from what the player is about to be; asking it
      // back this soon would show the state it is just leaving.
      await _showCard(before.expectedAfter(command));
      return;
    }

    await Future.delayed(_skipSettle);
    final after = await sessions.current(prefer: before.package) ?? before;
    await _showCard(after);
  }

  /// Builds the two lines shown on the lens.
  ///
  /// Players put the track in the title and the artist in the text, but not
  /// all of them, and some append the album after a separator. Both fields
  /// are used and neither is assumed to be there.
  @visibleForTesting
  static String? format(String? title, String? content) {
    final track = title?.trim() ?? '';
    final artist = content?.trim() ?? '';

    if (track.isEmpty && artist.isEmpty) return null;
    if (artist.isEmpty) return track;
    if (track.isEmpty) return artist;

    final shown = artistOf(artist);

    if (shown.toLowerCase() == track.toLowerCase()) return track;

    return '$track\n$shown';
  }

  /// "Artist • Album" is more than a lens needs; the artist alone is the
  /// half that identifies the track to a listener.
  @visibleForTesting
  static String artistOf(String content) {
    final artist = content.trim();
    final justArtist = artist.split(RegExp(r'\s[•·—|]\s')).first.trim();
    return justArtist.isEmpty ? artist : justArtist;
  }

  Future<void> _push(
    String track,
    ServiceNotificationEvent notification,
  ) async {
    // The rewrite storm lands here: same track, nothing to say. Back on the
    // track already shown, a skip still waiting has nothing to say either.
    if (track == _lastTrack) {
      _cancelPending();
      return;
    }

    final now = _now();
    final last = _lastSent;
    if (last != null && now.difference(last) < _minimumInterval) {
      // Skipping quickly through a playlist: the latest track waits for the
      // end of the interval and is announced then, so the one settled on
      // is always shown, even when its player never posts it again.
      _pending = (track, notification);
      _pendingTimer ??= Timer(
        _minimumInterval - now.difference(last),
        () => unawaited(_announcePending()),
      );
      return;
    }

    _cancelPending();
    _lastTrack = track;
    _lastSent = now;

    final package = notification.packageName ?? '';
    final session = await _session(package);
    await _showCard(
      session != null && session.package == package
          ? session
          : _fromNotification(package, notification),
      remember: false,
    );
  }

  Future<void> _announcePending() async {
    _pendingTimer = null;
    final pending = _pending;
    _pending = null;
    if (pending == null || !await isEnabled()) return;
    if (_lens.directionsUnderWay) return;
    await _push(pending.$1, pending.$2);
  }

  void _cancelPending() {
    _pendingTimer?.cancel();
    _pendingTimer = null;
    _pending = null;
  }

  /// The card from the notification alone, when the session cannot be read
  /// (no notification access yet, or the player has not published one).
  static MediaSessionInfo _fromNotification(
    String package,
    ServiceNotificationEvent notification,
  ) {
    final content = notification.content?.trim() ?? '';
    return MediaSessionInfo(
      package: package,
      title: notification.title?.trim(),
      artist: content.isEmpty ? null : artistOf(content),
    );
  }

  Future<void> _showCard(
    MediaSessionInfo session, {
    bool remember = true,
  }) async {
    // Directions win the lens, even over a card the wearer asked for: the
    // command has gone through, the card can wait.
    if (_lens.directionsUnderWay) return;

    await LensStrings.load();
    final card = NowPlayingCard.build(
      session,
      width: LensTextWidth.current,
      source: supportedApps[session.package],
    );
    if (card == null) return;

    _lastPackage = session.package;
    if (remember) {
      // A card the wearer asked for already says which track this is; the
      // notification the player posts next must not announce it again.
      // A skip still waiting is older than this card.
      _lastTrack = format(session.title, session.artist) ?? _lastTrack;
      _lastSent = _now();
      _cancelPending();
    }

    await _display(card, isCard: true);
  }

  Future<void> _showMessage(String text) => _display(text, isCard: false);

  Future<void> _display(String text, {required bool isCard}) async {
    // With the display switched off the glasses are in silent mode, which
    // closes any text within a second (analysed in the firmware 1.6.6): a
    // card would only flash.
    if (!await _lens.displayEnabled()) {
      debugPrint('NowPlayingService: display switched off, card not shown');
      return;
    }
    // The version is taken by the call itself, synchronously, before its
    // first await: read now it is this text's, read after the await it may
    // already belong to whatever replaced it.
    final sending = _lens.show(text);
    final version = _lens.textVersion;
    _cardVersion = isCard ? version : null;
    _drawnVersion = version;

    try {
      await sending;
    } catch (e) {
      debugPrint('NowPlayingService: could not display: $e');
      if (_cardVersion == version) _cardVersion = null;
      return;
    }
    _scheduleClose(version);
  }

  /// Takes the card down once read, unless something else took the lens.
  ///
  /// The glasses keep whatever text was sent until told otherwise; left
  /// alone, a track announcement stayed up for the length of the song.
  ///
  /// It takes down only what this service drew: once any other text has
  /// taken the lens, or while directions are under way, it does nothing —
  /// its exit would close the navigation screen.
  void _scheduleClose(int version) {
    _expiry?.cancel();
    _expiry = Timer(_showFor, () async {
      _expiry = null;
      if (_drawnVersion != version || _lens.textVersion != version) return;
      if (_lens.directionsUnderWay) return;
      // Only the display is transient. What is playing stays known, so the
      // next notification for the same track is still recognised as a
      // repeat rather than announced a second time.
      _cardVersion = null;
      _drawnVersion = null;
      await _closeLens();
    });
  }

  Future<void> _closeLens() async {
    try {
      await _lens.close();
    } catch (e) {
      debugPrint('NowPlayingService: could not close the lens: $e');
    }
  }

  Future<void> _clear() async {
    _cancelPending();
    _expiry?.cancel();
    _expiry = null;
    _cardVersion = null;
    _drawnVersion = null;
    _lastTrack = null;
    _lastSent = null;
  }

  /// Forgets what is playing. For tests and for switching the feature off.
  @visibleForTesting
  Future<void> reset() => _clear();
}

/// Where the card goes: the glasses' text screen, as [NowPlayingService]
/// sees it. A seam for tests.
abstract interface class NowPlayingLens {
  /// [BluetoothManager.priorityTextVersion].
  int get textVersion;

  /// True while a trip owns the lens.
  bool get directionsUnderWay;

  bool get connected;

  /// The display switch of the settings, read fresh.
  Future<bool> displayEnabled();

  /// Sends priority text; [textVersion] moves synchronously, before the
  /// first await.
  Future<void> show(String text);

  /// Takes the text screen down.
  Future<void> close();
}

class _GlassesLens implements NowPlayingLens {
  const _GlassesLens();

  @override
  int get textVersion => BluetoothManager.singleton.priorityTextVersion;

  @override
  bool get directionsUnderWay =>
      NavigationService.singleton.isNavigating ||
      NativeNavigation.singleton.isOpen;

  @override
  bool get connected => BluetoothManager.singleton.isConnected;

  @override
  Future<bool> displayEnabled() =>
      BluetoothManager.singleton.isGlassesDisplayEnabled();

  @override
  Future<void> show(String text) =>
      BluetoothManager.singleton.sendPriorityText(text);

  @override
  Future<void> close() async {
    if (!await EvenAiScreen.singleton.close()) {
      await BluetoothManager.singleton
          .sendCommandToGlasses(ClearScreen.buildCommand());
    }
  }
}
