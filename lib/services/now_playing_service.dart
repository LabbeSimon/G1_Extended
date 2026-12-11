import 'dart:async';
import 'dart:convert';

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
import 'package:g1_extended/services/glasses_teleprompter.dart';
import 'package:g1_extended/services/lens_text_width.dart';
import 'package:g1_extended/services/media_sessions.dart';
import 'package:g1_extended/services/native_navigation.dart';
import 'package:g1_extended/services/navigation_service.dart';
import 'package:g1_extended/services/yes_no_service.dart';

/// What is playing, on the lens.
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
///
/// Two ways to show it, chosen in the Music screen ([isKeepEnabled]):
///
///  * kept (the default): the card stays on the lens for as long as the
///    music plays, sent with `TextStatus.still` so that the glasses never
///    close it by themselves. A new track or a pause redraws it at once, the
///    progress every [refreshEvery] when it changed; a pause of [pausedFor],
///    the player stopping or going away, or a double tap take it down.
///    Anything else that needs the lens — directions, the assistant, a
///    notification, a question — has it: the card steps aside and comes
///    back once the lens has been quiet for [comeBackAfter], if the music
///    still plays. Kept only when the player's session can be read; from
///    the notification alone nothing would say when the music stops.
///  * for [showFor] at each new track, as before.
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
  static const String _keepKey = 'now_playing_keep';

  /// What the last card said and where it came from, for the Music screen:
  /// written by the isolate that holds the glasses, read by the interface.
  static const String lastCardKey = 'now_playing_last_card';

  /// Even a genuine track change is not worth interrupting the lens for more
  /// often than this — skipping through a playlist would otherwise redraw
  /// once per skip, faster than anything can be read.
  static const Duration _minimumInterval = Duration(seconds: 3);

  /// How long a card stays when it is not kept: long enough to read four
  /// lines and reach for a temple.
  static const Duration showFor = Duration(seconds: 8);

  /// How often a kept card's progress is read again, and redrawn when it
  /// changed. The bar has some forty steps, a song a few minutes: finer
  /// would redraw the lens for a second's difference.
  static const Duration refreshEvery = Duration(seconds: 15);

  /// A kept card on a paused player comes down after this long.
  static const Duration pausedFor = Duration(seconds: 30);

  /// Once something else has had the lens, how long nothing may have been
  /// sent to it before the card comes back. A notification shows for a few
  /// seconds and an answer's last page for eight after its arrival.
  static const Duration comeBackAfter = Duration(seconds: 10);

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

  /// Whether the player's notification was ongoing — playing, for the
  /// players listed — when [_lastTrack] was recorded.
  bool? _lastOngoing;
  DateTime? _lastSent;

  /// The latest track skipped to within [_minimumInterval] of the last
  /// card, announced when the interval is over.
  (String, ServiceNotificationEvent)? _pending;
  Timer? _pendingTimer;

  /// The timed close of a card that is not kept.
  Timer? _expiry;

  /// While a card is kept: its refresh, and the close of a paused one.
  Timer? _refresh;
  Timer? _pauseTimer;

  /// [BluetoothManager.priorityTextVersion] when the card was drawn; null
  /// when the card is not up.
  int? _cardVersion;

  /// The same, for whatever this service last drew, card or message: the
  /// only text its closing may take down.
  int? _drawnVersion;

  /// [NowPlayingLens.contentVersion] right after this service drew; null
  /// while it is drawing.
  int? _ownContent;

  /// The text of the card on the lens, so that a refresh that would draw
  /// the same thing draws nothing.
  String? _cardText;

  /// The wearer closed the kept card: it stays closed until the next track
  /// or until the music resumes.
  bool _dismissed = false;

  DateTime? _lastShortcut;

  /// The player last shown, so a command goes back to it when several have a
  /// session and none is playing.
  String? _lastPackage;

  /// True while a track is known to be playing or paused.
  bool get isShowing => _lastTrack != null;

  /// What is playing, or null when nothing is.
  String? get current => _lastTrack;

  /// True while the card is kept on the lens and refreshed.
  bool get isKept => _refresh != null || _pauseTimer != null;

  /// Read fresh from disk, like [isCardTapsEnabled]: the switch is set in
  /// the interface isolate, and the one holding the glasses would otherwise
  /// keep the value it started with.
  Future<bool> isEnabled() async {
    final prefs = await _prefs();
    return (prefs.getBool(_enabledKey) ?? true) &&
        (prefs.getBool(ExperimentalFeatures.key) ?? false);
  }

  Future<void> setEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, enabled);
    if (!enabled) await _takeDown();
  }

  /// Whether the card stays on the lens while the music plays (true, the
  /// default) or shows for [showFor] at each new track. Read fresh from
  /// disk, for the same reason as [isEnabled].
  Future<bool> isKeepEnabled() async {
    final prefs = await _prefs();
    return prefs.getBool(_keepKey) ?? true;
  }

  Future<void> setKeepEnabled(bool keep) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keepKey, keep);
  }

  /// Whether taps on the card skip tracks. Off until chosen. The card is
  /// sent with a status between 0x30 and 0x50, and on such a page the
  /// glasses report a tap rather than act on it (analysed in the firmware
  /// 1.6.6, see [MediaGestureRules]); not yet tried on a pair of glasses.
  ///
  /// Read fresh from disk: set in the interface isolate, used in whichever
  /// one holds the glasses.
  Future<bool> isCardTapsEnabled() async {
    final prefs = await _prefs();
    return prefs.getBool(_cardTapsKey) ?? false;
  }

  Future<void> setCardTapsEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_cardTapsKey, enabled);
  }

  static Future<SharedPreferences> _prefs() async {
    final prefs = await SharedPreferences.getInstance();
    try {
      await prefs.reload();
    } catch (e) {
      debugPrint('NowPlayingService: could not reload the settings: $e');
    }
    return prefs;
  }

  /// What the last card said, as [lastCardKey] keeps it: its lines, whether
  /// it came from the player's session or from its notification alone, and
  /// when. Null before the first card.
  static Future<({String text, bool fromSession, DateTime at})?>
      lastCard() async {
    final raw = (await _prefs()).getString(lastCardKey);
    if (raw == null) return null;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      return (
        text: map['text'] as String,
        fromSession: map['session'] as bool,
        at: DateTime.parse(map['at'] as String),
      );
    } catch (_) {
      return null;
    }
  }

  /// True while the card is the thing on the lens: drawn, not taken down,
  /// and nothing has been sent to the lens since.
  bool get cardOnLens {
    if (_cardVersion == null || _cardVersion != _lens.textVersion) {
      return false;
    }
    final own = _ownContent;
    return own == null || own == _lens.contentVersion;
  }

  /// A trip is about to put directions on the lens. Directions win it, so
  /// what this service drew comes down now, before the navigation screen
  /// is asked for — analysed in the firmware 1.6.6, the glasses ignore
  /// that request while a text is up — and its timed close is called off:
  /// fired later, it would close the navigation screen instead. A kept card
  /// comes back after the trip, if the music still plays.
  Future<void> yieldToDirections() async {
    _expiry?.cancel();
    _expiry = null;
    final drawn = _drawnVersion;
    _drawnVersion = null;
    _cardVersion = null;
    _cardText = null;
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
      // The player went away with its card still up: the card comes down
      // now, if it is still what this service left on the lens.
      await _takeDown();
      return true;
    }

    final keep = await isKeepEnabled();

    // Directions win the lens. Someone following a route through a junction
    // does not need the next song announced over the turn they are taking.
    // A kept card is remembered, to come back after the trip.
    if (_lens.directionsUnderWay) {
      if (keep) {
        _lastPackage = notification.packageName;
        _startRefresh();
      }
      return true;
    }

    // Glasses away: nothing to show, but still consumed. The track is not
    // recorded, so the next one is announced once they are back.
    if (!_lens.connected) return true;

    final track = format(notification.title, notification.content);
    if (track == null) return true;

    await _push(track, notification, keep: keep);
    return true;
  }

  /// A touchpad event, offered before anything else answers it. True when
  /// it drove the player, so the caller leaves it there.
  ///
  /// Returns at once for everything that is not the player's: a tap off the
  /// card is decided without reading any setting.
  Future<bool> handleGesture(GlassSide side, int event) async {
    if (event == StateEvent.touchbarDoubleTap.id) {
      // F5 00, a screen closed: the wearer's double tap, silent mode, the
      // glasses taken off. On the card, that is the wearer closing it; it
      // stays closed until the next track. Off the card, it is something
      // else ending, and a kept card may come back after it.
      if (cardOnLens) _dismiss();
      return false;
    }
    if (event == StateEvent.dashboardOpened.id) {
      // The dashboard opens only on an empty lens: the card is gone.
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
        _dismissed = false;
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

    _dismissed = false;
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
    ServiceNotificationEvent notification, {
    required bool keep,
  }) async {
    final ongoing = notification.onGoing == true;
    final sameTrack = track == _lastTrack;

    // The rewrite storm lands here: same track, nothing to say. Back on the
    // track already shown, a skip still waiting has nothing to say either.
    // A kept card also says whether the music plays: a pause or a resume
    // redraws it.
    if (sameTrack && (!keep || ongoing == _lastOngoing)) {
      _cancelPending();
      return;
    }

    final now = _now();
    final last = _lastSent;
    if (!sameTrack &&
        last != null &&
        now.difference(last) < _minimumInterval) {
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
    _lastOngoing = ongoing;
    _lastSent = now;

    // Closed by the wearer: a new track or the music resuming shows the card
    // again, a pause does not.
    if (!sameTrack || ongoing) _dismissed = false;
    if (_dismissed) return;

    final package = notification.packageName ?? '';
    final session = await _session(package);
    final readable = session != null && session.package == package;
    await _showCard(
      readable ? session : _fromNotification(package, notification),
      remember: false,
      fromSession: readable,
      keep: keep,
    );
  }

  Future<void> _announcePending() async {
    _pendingTimer = null;
    final pending = _pending;
    _pending = null;
    if (pending == null || !await isEnabled()) return;
    if (_lens.directionsUnderWay) return;
    await _push(pending.$1, pending.$2, keep: await isKeepEnabled());
  }

  void _cancelPending() {
    _pendingTimer?.cancel();
    _pendingTimer = null;
    _pending = null;
  }

  /// The card from the notification alone, when the session cannot be read
  /// (no notification access yet, or the player has not published one).
  /// The players listed keep their notification ongoing while they play.
  static MediaSessionInfo _fromNotification(
    String package,
    ServiceNotificationEvent notification,
  ) {
    final content = notification.content?.trim() ?? '';
    return MediaSessionInfo(
      package: package,
      title: notification.title?.trim(),
      artist: content.isEmpty ? null : artistOf(content),
      playback: notification.onGoing == true
          ? MediaPlayback.playing
          : MediaPlayback.unknown,
    );
  }

  Future<void> _showCard(
    MediaSessionInfo session, {
    bool remember = true,
    bool fromSession = true,
    bool? keep,
  }) async {
    // Directions win the lens, even over a card the wearer asked for: the
    // command has gone through, the card can wait.
    if (_lens.directionsUnderWay) return;
    // Glasses away, or held by the other isolate: nothing to draw or keep.
    if (!_lens.connected) return;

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
      _lastOngoing = session.isPlaying;
      _lastSent = _now();
      _cancelPending();
    }

    // Kept only when the session says when the music stops.
    final kept = fromSession && (keep ?? await isKeepEnabled());
    final drawn = await _display(card, isCard: true, kept: kept);
    _remember(card, fromSession: fromSession);
    if (!drawn) return;
    if (kept) {
      _follow(session.playback);
    } else {
      _stopKeeping();
    }
  }

  Future<void> _showMessage(String text) => _display(text, isCard: false);

  /// Draws [text]; true once it is on its way to the lens.
  Future<bool> _display(
    String text, {
    required bool isCard,
    bool kept = false,
  }) async {
    // With the display switched off the glasses are in silent mode, which
    // closes any text within a second (analysed in the firmware 1.6.6): a
    // card would only flash.
    if (!await _lens.displayEnabled()) {
      debugPrint('NowPlayingService: display switched off, card not shown');
      return false;
    }
    _expiry?.cancel();
    _expiry = null;
    // The version is taken by the call itself, synchronously, before its
    // first await: read now it is this text's, read after the await it may
    // already belong to whatever replaced it.
    final sending = _lens.show(text, still: kept);
    final version = _lens.textVersion;
    _cardVersion = isCard ? version : null;
    _drawnVersion = version;
    _ownContent = null;
    _cardText = isCard ? text : null;

    try {
      await sending;
    } catch (e) {
      debugPrint('NowPlayingService: could not display: $e');
      if (_cardVersion == version) {
        _cardVersion = null;
        _cardText = null;
      }
      return false;
    }
    if (_drawnVersion == version) _ownContent = _lens.contentVersion;
    if (!kept) _scheduleClose(version);
    return true;
  }

  /// Keeps the card [playback] describes: refreshed while it plays, taken
  /// down after [pausedFor] of pause, at once when the player stopped.
  void _follow(MediaPlayback playback) {
    if (playback.isPlaying || playback == MediaPlayback.unknown) {
      _pauseTimer?.cancel();
      _pauseTimer = null;
      _startRefresh();
      return;
    }
    _refresh?.cancel();
    _refresh = null;
    if (playback == MediaPlayback.stopped) {
      unawaited(_takeDown());
      return;
    }
    _pauseTimer ??= Timer(pausedFor, () => unawaited(_pausedTooLong()));
  }

  void _startRefresh() {
    _refresh ??= Timer.periodic(refreshEvery, (_) => unawaited(_tick()));
  }

  void _stopKeeping() {
    _refresh?.cancel();
    _refresh = null;
    _pauseTimer?.cancel();
    _pauseTimer = null;
  }

  bool _ticking = false;

  /// Every [refreshEvery] while a card is kept: the progress, a track or a
  /// state the notifications did not tell, and the card's return once
  /// something else is done with the lens.
  Future<void> _tick() async {
    if (_ticking) return;
    _ticking = true;
    try {
      await _refreshNow();
    } finally {
      _ticking = false;
    }
  }

  Future<void> _refreshNow() async {
    // Never over directions; the card waits for the end of the trip.
    if (_lens.directionsUnderWay || !_lens.connected) return;
    if (!await isEnabled() || !await isKeepEnabled()) {
      await _takeDown();
      return;
    }

    final session = await _session(_lastPackage ?? '');
    if (session == null || !session.hasTrack) {
      // The player is gone, or cannot be read any more.
      await _takeDown();
      return;
    }

    final track = format(session.title, session.artist);
    if (track != _lastTrack) {
      _lastTrack = track;
      _dismissed = false;
    }
    _lastOngoing = session.isPlaying;
    _lastPackage = session.package;

    if (session.playback == MediaPlayback.stopped) {
      await _takeDown();
      return;
    }

    await LensStrings.load();
    final card = NowPlayingCard.build(
      session,
      width: LensTextWidth.current,
      source: supportedApps[session.package],
    );
    // The same card drawn again costs the battery and shows nothing new.
    final changed = card != null && card != _cardText;

    // A player that does not say is taken at its word that it plays.
    if (!session.isPlaying && session.playback != MediaPlayback.unknown) {
      // Paused without a notification saying so: the card says it, and
      // comes down after the pause; one that stepped aside stays away.
      if (cardOnLens && changed) await _showCard(session, remember: false);
      _follow(session.playback);
      return;
    }

    if (_dismissed) return;

    if (cardOnLens) {
      if (changed) await _showCard(session, remember: false);
      return;
    }

    // Something else had the lens: back once it has been left alone.
    if (_lens.othersHolding || _lens.quietFor < comeBackAfter) return;
    debugPrint('NowPlayingService: the lens is free again, card back');
    await _showCard(session, remember: false);
  }

  Future<void> _pausedTooLong() async {
    _pauseTimer = null;
    final session = await _session(_lastPackage ?? '');
    if (session != null && session.hasTrack && session.isPlaying) {
      // Resumed without a notification: kept again.
      _lastOngoing = true;
      _startRefresh();
      return;
    }
    debugPrint('NowPlayingService: paused for $pausedFor, card down');
    await _takeDown(forgetTrack: false);
  }

  /// The wearer closed the card on the glasses: nothing to send, the lens
  /// is already clear.
  void _dismiss() {
    debugPrint('NowPlayingService: card closed on the glasses');
    _dismissed = true;
    _stopKeeping();
    _expiry?.cancel();
    _expiry = null;
    _cardVersion = null;
    _drawnVersion = null;
    _cardText = null;
  }

  /// Takes down what this service drew, if it is still what the lens shows
  /// and no trip is under way, and stops keeping it. [forgetTrack] false
  /// keeps the track known, so that the paused player's next notification
  /// is not announced again.
  Future<void> _takeDown({bool forgetTrack = true}) async {
    final drawn = _drawnVersion;
    final onLens = drawn != null &&
        drawn == _lens.textVersion &&
        !_lens.directionsUnderWay;
    if (forgetTrack) {
      await _clear();
    } else {
      _stopKeeping();
      _expiry?.cancel();
      _expiry = null;
      _cardVersion = null;
      _drawnVersion = null;
      _cardText = null;
    }
    if (onLens) await _closeLens();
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
    _expiry = Timer(showFor, () async {
      _expiry = null;
      if (_drawnVersion != version || _lens.textVersion != version) return;
      if (_lens.directionsUnderWay) return;
      // Only the display is transient. What is playing stays known, so the
      // next notification for the same track is still recognised as a
      // repeat rather than announced a second time.
      _cardVersion = null;
      _drawnVersion = null;
      _cardText = null;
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

  /// Keeps what the card said for the Music screen. Never throws.
  void _remember(String card, {required bool fromSession}) {
    unawaited(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          lastCardKey,
          jsonEncode({
            'text': card,
            'session': fromSession,
            'at': _now().toIso8601String(),
          }),
        );
      } catch (e) {
        debugPrint('NowPlayingService: could not keep the last card: $e');
      }
    }());
  }

  Future<void> _clear() async {
    _cancelPending();
    _stopKeeping();
    _expiry?.cancel();
    _expiry = null;
    _cardVersion = null;
    _drawnVersion = null;
    _ownContent = null;
    _cardText = null;
    _dismissed = false;
    _lastTrack = null;
    _lastOngoing = null;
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

  /// `TextScreenTracker.contentVersion`: moves with everything sent to the
  /// lens, the card included.
  int get contentVersion;

  /// How long since anything was last sent to the lens.
  Duration get quietFor;

  /// True while something else holds the lens without sending to it: a
  /// question waiting for its answer, the teleprompter, the microphone.
  bool get othersHolding;

  /// True while a trip owns the lens.
  bool get directionsUnderWay;

  bool get connected;

  /// The display switch of the settings, read fresh.
  Future<bool> displayEnabled();

  /// Sends priority text; [textVersion] moves synchronously, before the
  /// first await. [still] keeps it up (see `TextStatus.still`); otherwise
  /// the glasses close it about eight seconds later.
  Future<void> show(String text, {bool still = false});

  /// Takes the text screen down.
  Future<void> close();
}

class _GlassesLens implements NowPlayingLens {
  const _GlassesLens();

  @override
  int get textVersion => BluetoothManager.singleton.priorityTextVersion;

  @override
  int get contentVersion =>
      BluetoothManager.singleton.textScreen.contentVersion;

  @override
  Duration get quietFor {
    final at = BluetoothManager.singleton.textScreen.lastContentAt;
    return at == null ? const Duration(days: 1) : DateTime.now().difference(at);
  }

  @override
  bool get othersHolding =>
      YesNoService.instance.isAsking ||
      GlassesTeleprompter.isActive ||
      BluetoothManager.singleton.microphone.wanted;

  @override
  bool get directionsUnderWay =>
      NavigationService.singleton.isNavigating ||
      NativeNavigation.singleton.isOpen;

  @override
  bool get connected => BluetoothManager.singleton.isConnected;

  @override
  Future<bool> displayEnabled() =>
      BluetoothManager.singleton.isGlassesDisplayEnabled();

  // One page, read at once: no reading time to wait out after it, which
  // would also leave the card unaccounted for that long.
  @override
  Future<void> show(String text, {bool still = false}) =>
      BluetoothManager.singleton
          .sendPriorityText(text, delay: Duration.zero, still: still);

  @override
  Future<void> close() async {
    if (!await EvenAiScreen.singleton.close()) {
      await BluetoothManager.singleton
          .sendCommandToGlasses(ClearScreen.buildCommand());
    }
  }
}
