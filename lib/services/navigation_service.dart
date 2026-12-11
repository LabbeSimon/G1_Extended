import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:notification_listener_service/notification_event.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/services/experimental_features.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/navigation.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/glasses_event_log.dart';
import 'package:g1_extended/services/native_navigation.dart';
import 'package:g1_extended/services/navigation_capture.dart';
import 'package:g1_extended/services/navigation_log.dart';
import 'package:g1_extended/services/now_playing_service.dart';
import 'package:g1_extended/services/speedometer_service.dart';

/// Puts turn-by-turn directions on the glasses by reading the notification the
/// navigation app already posts.
///
/// There is no API for this and there does not need to be one: while it is
/// guiding you, Google Maps keeps an ongoing notification that carries the
/// manoeuvre, its distance and the road. Reading it costs nothing, works with
/// whatever app the user prefers, and stops the moment they stop navigating.
///
/// A trip starts with the first notification that reads as guidance and ends
/// when that notification is removed. In between, the latest instruction is
/// what the glasses should show, and a one-second keeper — the official app's
/// own cadence — makes them show it: the latest one only, never faster than
/// the lens can take, and again after a disconnection or a lost screen.
class NavigationService {
  NavigationService._internal()
      : _native = NativeNavigation.singleton,
        _showText = _sendPriorityText,
        _clearText = _sendClearScreen,
        _connected = (() => BluetoothManager.singleton.isConnected),
        _textVersion = (() => BluetoothManager.singleton.priorityTextVersion),
        _applySilence = BluetoothManager.singleton.applySilentMode,
        _othersStandAside = NowPlayingService.singleton.yieldToDirections,
        _speed = (() => SpeedometerService.singleton.label),
        _now = DateTime.now,
        _log = NavigationLog.singleton,
        _leftHandTraffic = (() => _drivesOnTheLeft) {
    _listenToNative(GlassesEventLog.instance.changes
        .where((events) => events.isNotEmpty)
        .map((events) => events.first.subcommand));
  }

  /// A service wired to stand-ins, for tests.
  @visibleForTesting
  NavigationService.test({
    required NativeNavigation native,
    required Future<void> Function(String line) showText,
    required Future<void> Function() clearText,
    required bool Function() connected,
    int Function()? textVersion,
    Future<void> Function()? applySilence,
    Future<void> Function()? othersStandAside,
    String? Function()? speed,
    DateTime Function()? now,
    Stream<int>? wearerEvents,
    NavigationLog? log,
  })  : _native = native,
        _showText = showText,
        _clearText = clearText,
        _connected = connected,
        _textVersion = textVersion ?? (() => 0),
        _applySilence = applySilence ?? (() async {}),
        _othersStandAside = othersStandAside ?? (() async {}),
        _speed = speed ?? (() => null),
        _now = now ?? DateTime.now,
        _log = log ?? NavigationLog.singleton,
        _leftHandTraffic = (() => false) {
    _listenToNative(wearerEvents ?? const Stream.empty());
  }

  static final NavigationService singleton = NavigationService._internal();
  factory NavigationService() => singleton;

  final NativeNavigation _native;
  final Future<void> Function(String line) _showText;
  final Future<void> Function() _clearText;
  final bool Function() _connected;

  /// [BluetoothManager.priorityTextVersion]: it moves whenever text takes
  /// the lens, which closes the navigation screen on the glasses.
  final int Function() _textVersion;

  /// [BluetoothManager.applySilentMode]: silent mode closes the navigation
  /// screen and text within a second, so it is lifted for the trip when the
  /// display is switched off, and put back at the end.
  final Future<void> Function() _applySilence;

  /// [NowPlayingService.yieldToDirections]: the track card comes down, and
  /// its timed close is called off, before the trip's first frame.
  final Future<void> Function() _othersStandAside;
  final String? Function() _speed;
  final DateTime Function() _now;
  final bool Function() _leftHandTraffic;

  /// Notifications read, and what became of them, for the diagnostic
  /// report.
  final NavigationLog _log;

  /// Apps whose ongoing notification is a turn instruction.
  static const Map<String, String> supportedApps = {
    'com.google.android.apps.maps': 'Google Maps',
    'com.waze': 'Waze',
    'com.organicmaps.app': 'Organic Maps',
    'net.osmand': 'OsmAnd',
    'net.osmand.plus': 'OsmAnd+',
    'com.mapbox.navigation': 'Mapbox',
  };

  static const String _enabledKey = 'navigation_enabled';
  static const String _nativeKey = 'navigation_native';

  /// Countries that drive on the left, where roundabouts and U-turns turn
  /// clockwise on the glasses' arrows.
  static const Set<String> _leftHandTrafficCountries = {
    'GB', 'IE', 'AU', 'NZ', 'IN', 'ZA', 'JP', 'HK', 'SG', 'MY', 'TH', 'ID',
    'KE', 'CY', 'MT', 'PK', 'BD', 'LK', 'MU', 'JM', 'TT', 'BB', 'BS', 'UG',
    'TZ', 'ZM', 'ZW', 'BW', 'NA', 'MZ',
  };

  /// How often the keeper looks: the official app's task timer.
  static const Duration tick = Duration(seconds: 1);

  /// The native screen takes a frame a second, as the official app sends
  /// it. Redrawing text faster than this is unreadable and drains the
  /// battery.
  static const Duration nativeInterval = Duration(seconds: 1);
  static const Duration textInterval = Duration(seconds: 2);
  static const Duration sendTolerance = Duration(milliseconds: 100);

  /// After the glasses refuse their navigation screen, text is used for this
  /// long before the screen is tried again. Each refusal costs seconds of
  /// retries, which must not be paid on every update.
  static const Duration nativeRetryAfter = Duration(minutes: 1);

  /// After the screen opened but its maps could not be got across, text is
  /// used for longer: trying again means up to [NativeNavigation.mapsDeadline]
  /// of waiting animation on the lens.
  static const Duration mapsRetryAfter = Duration(minutes: 5);

  /// A safety net only: a trip ends when the navigation app removes its
  /// notification. Maps can stay silent for over a minute on foot between
  /// two distance steps, so this is long.
  static const Duration staleAfter = Duration(minutes: 10);

  /// Long enough to read "you have arrived" before the screen closes.
  static const Duration arrivalHold = Duration(seconds: 5);

  /// The notification guiding the current trip; null between trips.
  int? _tripId;
  String? _tripPackage;
  bool get _inTrip => _tripPackage != null;

  _Update? _latest;

  /// What the lens shows now, as [_keyFor] describes it; null when it shows
  /// nothing of this trip or no longer can.
  String? _shownKey;
  bool _shownNative = false;
  bool _shownText = false;
  bool _arrivalSent = false;
  DateTime? _lastSent;
  DateTime? _nativeRefusedAt;
  Duration _nativeRetryAfter = nativeRetryAfter;

  /// The screen stayed on its waiting animation: the text says so above
  /// the direction until the screen works again.
  bool _mapsStuck = false;

  /// The send under way, if any. Whatever takes the lens down waits for
  /// it, or a screen opened or a text sent during the take-down would stay
  /// on the glasses with no trip left to close it.
  Future<void>? _sending;

  /// [_textVersion] when the navigation screen was last drawn.
  int? _nativeTextVersion;

  /// Whether this trip has put anything on the lens yet: silent mode lifted,
  /// the track card taken down. Silent mode is set back at the end.
  bool _tripOnLens = false;

  /// Set when the wearer dismisses the screen: nothing is shown again until
  /// the manoeuvre changes.
  String? _quietFor;

  Timer? _keeper;
  Timer? _expiry;
  Timer? _endLater;

  /// True while a trip is under way, so other things that want the display
  /// can stand aside.
  bool get isNavigating => _inTrip;

  /// The two switches, as last read for the trip.
  bool _enabled = true;
  bool _nativeOn = true;
  DateTime? _settingsReadAt;

  /// How long a reading of the switches is trusted. Notifications arrive
  /// several times a second; the switches change once in a blue moon.
  static const Duration settingsFreshFor = Duration(seconds: 10);

  /// Reads the switches again when the last reading is old.
  ///
  /// The settings screen writes them from the interface isolate, while the
  /// notifications are handled in the background service's, whose copy of
  /// the preferences only changes on a reload — without one, turning the
  /// directions off would take effect at the next start of the app.
  Future<void> _readSettings() async {
    final now = _now();
    final read = _settingsReadAt;
    if (read != null && now.difference(read) < settingsFreshFor) return;
    _settingsReadAt = now;
    final prefs = await SharedPreferences.getInstance();
    try {
      await prefs.reload();
    } catch (e) {
      debugPrint('NavigationService: could not reload the settings: $e');
    }
    _enabled = (prefs.getBool(_enabledKey) ?? true) &&
        (prefs.getBool(ExperimentalFeatures.key) ?? false);
    _nativeOn = prefs.getBool(_nativeKey) ?? true;
  }

  Future<bool> isEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getBool(_enabledKey) ?? true) &&
        await ExperimentalFeatures.isEnabled();
  }

  Future<void> setEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, enabled);
    _enabled = enabled;
    if (!enabled) await _endTrip();
  }

  /// Whether directions use the glasses' own navigation screen — an arrow,
  /// the distance and the road, where the official app puts them — rather
  /// than a line of text.
  Future<bool> isNativeEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_nativeKey) ?? true;
  }

  Future<void> setNativeEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_nativeKey, enabled);
    _nativeOn = enabled;
    // Whatever is on the lens is in the other form: take it down, and the
    // keeper shows the trip again in the new one.
    await _takeDown();
    _nativeRefusedAt = null;
    _nativeRetryAfter = nativeRetryAfter;
    _mapsStuck = false;
  }

  static bool get _drivesOnTheLeft {
    final parts = Platform.localeName.split(RegExp('[_-]'));
    return parts.length > 1 &&
        _leftHandTrafficCountries.contains(parts[1].toUpperCase());
  }

  /// True when this notification is a navigation instruction rather than
  /// something the ordinary notification path should handle.
  bool isNavigation(ServiceNotificationEvent notification) {
    final package = notification.packageName ?? '';
    if (!supportedApps.containsKey(package)) return false;
    // A Maps notification that is not ongoing is a search result or a
    // reminder, not a manoeuvre.
    return notification.onGoing == true;
  }

  /// Handles a navigation notification. Returns true when it consumed it, so
  /// the caller does not also send it down the normal notification path.
  ///
  /// Called whether or not the glasses are connected: a trip that ends
  /// while they are away must still end, and one under way when they come
  /// back is shown by the keeper.
  ///
  /// One at a time, in the order they arrive: the receiver does not wait
  /// for one before passing the next, and an update held up by a reload of
  /// the settings would otherwise land after a newer one, or bring a trip
  /// back to life after its removal.
  Future<bool> handle(ServiceNotificationEvent notification) {
    final result = _handling.then((_) => _handleNow(notification));
    _handling = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<void> _handling = Future.value();

  Future<bool> _handleNow(ServiceNotificationEvent notification) async {
    // Raw material for the debug screen's capture, recorded for every
    // notification from a navigation app — including the ones isNavigation
    // rejects, because "it does not detect the instructions" is exactly a
    // claim about what gets rejected.
    final package = notification.packageName ?? '';
    if (supportedApps.containsKey(package)) {
      NavigationCapture.singleton.record(
        notification,
        ongoing: notification.onGoing == true,
      );
    }

    void log(String verdict, [NavigationRoute? route]) => _log.notification(
          package: package,
          title: notification.title,
          content: notification.content,
          ongoing: notification.onGoing == true,
          verdict: verdict,
          icon: route?.icon,
          distance: route?.distance,
          road: route?.road,
          arrived: route?.arrived ?? false,
        );

    if (notification.hasRemoved == true && _isTrip(notification)) {
      log('trip removed');
      _tripRemoved();
      return true;
    }
    if (!isNavigation(notification)) {
      if (supportedApps.containsKey(package)) log('not ongoing');
      return false;
    }
    if (notification.hasRemoved == true) return true;
    await _readSettings();
    if (!_enabled) {
      log('directions off');
      if (_inTrip) await _endTrip();
      return true;
    }

    final route = NavigationRoute.parse(
      notification.title,
      notification.content,
      leftHandTraffic: _leftHandTraffic(),
    );
    if (route == null) {
      log('empty');
      return true;
    }

    // Another ongoing notification from the same app — location sharing,
    // a GPS search — is not the trip, and must neither start one nor
    // replace its instruction.
    if (!_isTrip(notification) && !route.isGuidance) {
      log('not guidance, no trip', route);
      return true;
    }
    if (!_inTrip) _log.state('trip', supportedApps[package]);
    log(route.isGuidance ? 'guidance' : 'not guidance, kept', route);

    _tripId = notification.id;
    _tripPackage = package;
    _endLater?.cancel();
    _endLater = null;
    _latest = _Update(
      format(notification.title, notification.content) ?? route.road,
      route,
    );
    if (!route.arrived) _arrivalSent = false;
    _expiry?.cancel();
    _expiry = Timer(staleAfter, () => unawaited(_endTrip()));
    _keeper ??= Timer.periodic(tick, (_) => unawaited(_keep()));
    // Not awaited: the next notification must not queue behind a send.
    unawaited(_keep());
    return true;
  }

  bool _isTrip(ServiceNotificationEvent notification) =>
      _inTrip &&
      notification.packageName == _tripPackage &&
      notification.id == _tripId;

  /// The navigation app took its notification down: the trip is over.
  void _tripRemoved() {
    if (_latest?.route.arrived == true) {
      _endLater ??= Timer(arrivalHold, () => unawaited(_endTrip()));
    } else {
      unawaited(_endTrip());
    }
  }

  /// Builds the line shown on the lens from the notification's two fields.
  ///
  /// Maps puts the manoeuvre and distance in the title and the road in the
  /// text, but which is which varies by version and locale, so both are used
  /// and neither is assumed to be present.
  @visibleForTesting
  static String? format(String? title, String? content) {
    final manoeuvre = title?.trim() ?? '';
    final road = content?.trim() ?? '';

    if (manoeuvre.isEmpty && road.isEmpty) return null;
    if (road.isEmpty) return manoeuvre;
    if (manoeuvre.isEmpty) return road;

    // Maps sometimes repeats the road in both fields.
    if (road.toLowerCase().contains(manoeuvre.toLowerCase())) return road;
    if (manoeuvre.toLowerCase().contains(road.toLowerCase())) return manoeuvre;

    return '$manoeuvre\n$road';
  }

  /// What would be on the lens for [update]. The native screen carries the
  /// speed, so a new reading is worth a frame; text is only redrawn for a
  /// new instruction.
  static String _keyFor(_Update update, {required bool native, String? speed}) =>
      native ? '${update.route}|${speed ?? ''}' : update.text;

  /// The manoeuvre alone, for the wearer's dismissal: a new distance to the
  /// same turn does not bring the screen back, a new turn does.
  static String _manoeuvreOf(_Update update) =>
      '${update.route.icon}|${update.route.road}';

  /// [wearerEvents] are the glasses' 0xF5 sub-codes, as they arrive.
  void _listenToNative(Stream<int> wearerEvents) {
    _native.ended.listen((why) {
      _shownKey = null;
      _shownNative = false;
      if (why == NavigationEnd.wearer && _latest != null) {
        _quietFor = _manoeuvreOf(_latest!);
      }
    });
    // The text closed on the glasses (F5 00: a double tap, or the glasses
    // closing it themselves): nothing is left on the lens, and it stays
    // quiet until the next manoeuvre, as the navigation screen does.
    wearerEvents.listen((subcommand) {
      if (subcommand != StateEvent.touchbarDoubleTap.id || !_shownText) return;
      _shownText = false;
      _shownKey = null;
      final latest = _latest;
      if (latest != null) _quietFor = _manoeuvreOf(latest);
    });
  }

  /// Brings the lens up to date with the latest instruction, if it is time.
  Future<void> _keep() async {
    // One at a time: the keeper and a fresh notification can both get here.
    if (_sending != null) return;
    final sending = _keepGuarded();
    _sending = sending;
    try {
      await sending;
    } finally {
      _sending = null;
    }
  }

  Future<void> _keepGuarded() async {
    try {
      await _keepOnce();
    } catch (e) {
      debugPrint('NavigationService: could not display directions: $e');
    }
  }

  Future<void> _keepOnce() async {
    final update = _latest;
    if (update == null) return;
    if (!_connected()) {
      // Whatever was on the lens is gone with the link: shown again once
      // the glasses are back, text as well as the screen.
      _shownKey = null;
      return;
    }

    // Text sent by anything else — an answer, a dictation — takes the lens
    // from the navigation screen: analysed in the firmware 1.6.6, a 0x4E
    // text closes the screen it replaces. Its heartbeat would go on keeping
    // a screen that is no longer there, so it is closed here, and the
    // directions wait for the next manoeuvre as after a dismissal.
    if (_shownNative && _textVersion() != _nativeTextVersion) {
      await _native.close();
      _shownNative = false;
      _shownKey = null;
      _quietFor = _manoeuvreOf(update);
    }

    if (_quietFor != null) {
      if (_quietFor == _manoeuvreOf(update)) return;
      _quietFor = null;
    }

    final now = _now();
    final native = _nativeWanted(update, now);
    final speed = _speed();
    final key = _keyFor(update, native: native, speed: speed);
    final arrival = native && update.route.arrived && !_arrivalSent;
    if (key == _shownKey && !arrival) return;

    final interval = native ? nativeInterval : textInterval;
    // A little short of the interval: the keeper ticks at the same pace,
    // and a tick landing a few milliseconds early would skip a whole one.
    final last = _lastSent;
    if (last != null && now.difference(last) < interval - sendTolerance) {
      return;
    }

    if (!_tripOnLens) {
      _tripOnLens = true;
      await _othersStandAside();
      await _applySilence();
    }

    _lastSent = now;
    if (native) {
      // Taken before the exchange: a text that lands during it means the
      // glasses may have ignored the screen.
      final version = _textVersion();
      if (await _native.show(update.route, speed: speed ?? '')) {
        _shownKey = key;
        _shownNative = true;
        _nativeTextVersion = version;
        _mapsStuck = false;
        if (update.route.arrived && !_arrivalSent) {
          _arrivalSent = true;
          await _native.arrive(
              update.route.road.isEmpty ? update.text : update.route.road);
        }
        return;
      }
      // A screen that stayed on its waiting animation is tried again
      // later than one refused outright, and the text says why it is text.
      _mapsStuck = _native.lastFailure == NavigationFailure.maps;
      _nativeRetryAfter = _mapsStuck ? mapsRetryAfter : nativeRetryAfter;
      debugPrint('NavigationService: no navigation screen, using text');
      _log.state('text instead',
          '${_native.lastFailure?.name ?? 'refused'}, native screen again in '
          '${_nativeRetryAfter.inMinutes} min');
      _nativeRefusedAt = now;
    }

    // One screen at a time. The text would replace the navigation screen
    // on the glasses anyway, but its heartbeat would keep running and,
    // answered for a screen that is gone, read as the wearer's dismissal.
    // This is the way from the screen to text, whether the screen was
    // refused, switched off in the settings or left for a notification
    // that is not guidance.
    if (_shownNative || _native.isOpen) await _native.close();
    _shownNative = false;

    var line = speed == null ? update.text : '${update.text}  ·  $speed';
    if (_mapsStuck) line = '${LensText.navigationAsText.text}\n$line';
    // Directions bypass the display preference, silent mode lifted above:
    // someone who turned the display off is not navigating with it.
    await _showText(line);
    _shownKey = _keyFor(update, native: false);
    _shownText = true;
  }

  bool _nativeWanted(_Update update, DateTime now) {
    if (!_nativeOn) return false;
    // A rewrite of the trip's notification that is not guidance — Maps
    // recalculating — stays on a screen already open, under the default
    // arrow, rather than swapping the screen for text and back.
    if (!update.route.isGuidance && !_shownNative) return false;
    final refused = _nativeRefusedAt;
    return refused == null || now.difference(refused) >= _nativeRetryAfter;
  }

  /// Takes down whatever this trip put on the lens, once the send under
  /// way has finished: a screen still opening, or the second half of a
  /// text, would otherwise land after the take-down.
  Future<void> _takeDown() async {
    final sending = _sending;
    if (sending != null) await sending;
    final text = _shownText;
    _shownKey = null;
    _shownNative = false;
    _shownText = false;
    _lastSent = null;
    try {
      // Unconditionally: the screen's own queue decides whether it is open,
      // after any opening still in it.
      await _native.close();
      // Exit to the dashboard. Blank text left the text window up.
      if (text && _connected()) await _clearText();
    } catch (e) {
      debugPrint('NavigationService: could not clear the display: $e');
    }
  }

  Future<void> _endTrip() async {
    _keeper?.cancel();
    _keeper = null;
    _expiry?.cancel();
    _expiry = null;
    _endLater?.cancel();
    _endLater = null;
    final wasInTrip = _inTrip;
    _tripId = null;
    _tripPackage = null;
    _latest = null;
    _quietFor = null;
    _arrivalSent = false;
    _nativeRefusedAt = null;
    _nativeRetryAfter = nativeRetryAfter;
    _mapsStuck = false;
    if (wasInTrip) _log.state('trip over');
    if (wasInTrip || _native.isOpen || _sending != null) await _takeDown();
    if (_tripOnLens) {
      _tripOnLens = false;
      // No trip any more, so silent mode goes back to the display switch.
      await _applySilence();
    }
  }

  /// Held: a direction is re-sent only when it changes, and the glasses
  /// would close it about eight seconds in. The end of the trip clears it.
  static Future<void> _sendPriorityText(String line) =>
      BluetoothManager.singleton.sendPriorityText(line, hold: true);

  static Future<void> _sendClearScreen() async {
    await BluetoothManager.singleton
        .sendCommandToGlasses(ClearScreen.buildCommand());
  }
}

/// One instruction as received: the text line, and what was read from it.
class _Update {
  const _Update(this.text, this.route);

  final String text;
  final NavigationRoute route;
}
