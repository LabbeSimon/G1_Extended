import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/command_guard.dart';
import 'package:g1_extended/models/g1/device_information.dart';
import 'package:g1_extended/models/g1/glasses_state.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/bluetooth_reciever.dart';

/// Reads and writes the settings held by the glasses themselves.
///
/// The glasses are the source of truth: every getter here asks the hardware
/// rather than trusting a local copy, because the wearer can change some of
/// these from the temple buttons. Values are cached only so a settings screen
/// has something to draw before the first reply arrives.
class GlassesSettingsService {
  GlassesSettingsService._internal();
  static final GlassesSettingsService singleton =
      GlassesSettingsService._internal();
  factory GlassesSettingsService() => singleton;

  BluetoothManager get _bluetooth => BluetoothManager.singleton;
  BluetoothReciever get _receiver => BluetoothReciever.singleton;

  int _displaySequence = 0;

  // ---------------------------------------------------------------- reading

  /// Reads the brightness the glasses are actually using, and caches it.
  ///
  /// The cache used to be written only when the app *set* a value, which made
  /// it a record of what this app had done rather than of what the hardware
  /// was doing. Anyone who had turned automatic brightness on from the
  /// official app, or reinstalled this one, got the default — off — until
  /// they opened the brightness screen, which asks the glasses directly.
  Future<BrightnessSetting?> readBrightness() async {
    final setting = await _ask(
      BrightnessSetting.buildGetCommand(),
      SettingsCommands.getBrightness,
      BrightnessSetting.parseResponse,
    );
    if (setting != null) {
      await _remember('glasses_brightness', setting.level);
      await _remember('glasses_brightness_auto', setting.auto);
    }
    return setting;
  }

  Future<HeadUpAngle?> readHeadUpAngle() => _ask(
        HeadUpAngle.buildGetCommand(),
        SettingsCommands.getHeadUpAngle,
        HeadUpAngle.parseResponse,
      );

  Future<DisplayPosition?> readDisplayPosition() => _ask(
        DisplayPosition.buildGetCommand(),
        SettingsCommands.getDisplayPosition,
        DisplayPosition.parseResponse,
      );

  Future<bool?> readWearDetection() => _ask(
        WearDetection.buildGetCommand(),
        SettingsCommands.getWearDetection,
        WearDetection.parseResponse,
      );

  Future<bool?> readSilentMode() => _ask(
        SilentMode.buildGetCommand(),
        SettingsCommands.getSilentMode,
        SilentMode.parseResponse,
      );

  /// Reads one temple's display mode and last wear or case state (`2B`).
  ///
  /// The glasses report a wear or case change once and never repeat it, so
  /// after a reconnection this is the only way to know it again.
  Future<GlassMode?> readGlassMode(GlassSide side) async {
    if (!_bluetooth.isConnected) return null;
    final reply = _receiver.awaitReply(
      GlassMode.command,
      side: side,
      timeout: const Duration(seconds: 1),
    );
    await _bluetooth.sendTo(side, GlassMode.buildCommand());
    final data = await reply;
    return data == null ? null : GlassMode.parse(data);
  }

  /// Reads one temple's firmware build string (`23 74`).
  ///
  /// [_ask] matches a reply by the command byte the glasses echo back, and
  /// this reply has none: it is bare ASCII. It goes through the receiver's
  /// next-frame path instead, which recognises the text itself.
  Future<String?> readFirmwareBuild(GlassSide side) async {
    if (!_bluetooth.isConnected) return null;
    final reply = _receiver.awaitNextFrame(
      side: side,
      accept: DeviceInfo.isFirmwareReply,
    );
    await _bluetooth.sendTo(side, DeviceInfo.buildFirmwareCommand());
    final data = await reply;
    return data == null ? null : DeviceInfo.parseFirmware(data);
  }

  /// Reads the head's pitch from one temple (`#p`), in hundredths of a
  /// degree, or null when that temple does not answer with one.
  ///
  /// Headerless like `23 74`, so it takes the same next-frame path,
  /// recognised by its `pitch: ` text. [timeout] is short because the head
  /// is polled several times a second: a reply later than that describes a
  /// head that has already moved on.
  Future<int?> readHeadPitch(
    GlassSide side, {
    Duration timeout = const Duration(milliseconds: 300),
  }) async {
    if (!_bluetooth.isConnected) return null;
    final reply = _receiver.awaitNextFrame(
      side: side,
      accept: HeadPitch.isReply,
      timeout: timeout,
    );
    // Not waited for on success: the write is followed by a 100 ms pause
    // that keeps writes apart, and the poller already spaces its requests
    // that far. Waiting for it too would slow the polling to one request
    // every write plus 100 ms. A failed write is waited for, so retries
    // do not pile up behind the next request.
    final sent = _bluetooth.sendTo(side, HeadPitch.buildCommand());
    final data = await reply;
    if (data == null) {
      await sent;
      return null;
    }
    return HeadPitch.parse(data);
  }

  /// Reads the glasses' firmware versions, as one line for display.
  ///
  /// One `2C` reply carries both — the master temple's and the slave's,
  /// whichever temple sends it — so the left temple is asked, and the
  /// right one only if the left stays silent. When neither answers, each
  /// temple's build string gives its own version; then the last line read.
  Future<String?> readFirmwareVersion() async {
    final prefs = await SharedPreferences.getInstance();
    if (!_bluetooth.isConnected) return prefs.getString(_firmwareKey);

    String? described;
    for (final side in GlassSide.values) {
      final reply = _receiver.awaitReply(
        FirmwareVersion.command,
        side: side,
        timeout: const Duration(seconds: 2),
      );
      await _bluetooth.sendTo(side, FirmwareVersion.buildCommand());
      final data = await reply;
      final versions = data == null ? null : FirmwareVersion.fromDeviceInfo(data);
      if (versions != null) {
        described = FirmwareVersion.describe(
          master: versions.master,
          slave: versions.slave,
        );
        break;
      }
    }

    described ??= FirmwareVersion.describeTemples(
      left: FirmwareVersion.fromBuildString(
        await readFirmwareBuild(GlassSide.left),
      ),
      right: FirmwareVersion.fromBuildString(
        await readFirmwareBuild(GlassSide.right),
      ),
    );
    if (described == null) return prefs.getString(_firmwareKey);
    await prefs.setString(_firmwareKey, described);
    return described;
  }

  /// The line from the last successful read.
  Future<String?> cachedFirmwareVersion() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_firmwareKey);
  }

  static const String _firmwareKey = 'glasses_firmware';

  /// Where versions were kept per temple, when `2C` was read as "right
  /// temple first": no longer written, removed on unpair.
  static const List<String> _legacyFirmwareKeys = [
    'glasses_firmware_left',
    'glasses_firmware_right',
  ];

  Future<Duration?> readUptime() => _ask(
        DeviceInfo.buildUptimeCommand(),
        SettingsCommands.timeSinceBoot,
        DeviceInfo.parseUptime,
      );

  /// Reads both temples' serial numbers, one after the other.
  ///
  /// The reply is the same `34` on either side, so asking both at once would
  /// let the second request supersede the first. A temple that does not
  /// answer keeps the serial it gave last time: it does not change.
  Future<({String? left, String? right})> readSerials() async {
    final left = await _readSerial(GlassSide.left);
    final right = await _readSerial(GlassSide.right);
    return (left: left, right: right);
  }

  /// The serials from the last successful read, for drawing before the
  /// glasses answer or while they are away.
  Future<({String? left, String? right})> cachedSerials() async {
    final prefs = await SharedPreferences.getInstance();
    return (
      left: prefs.getString('glasses_serial_left'),
      right: prefs.getString('glasses_serial_right'),
    );
  }

  Future<String?> _readSerial(GlassSide side) async {
    final key = 'glasses_serial_${side == GlassSide.left ? 'left' : 'right'}';
    final prefs = await SharedPreferences.getInstance();
    if (!_bluetooth.isConnected) return prefs.getString(key);

    final reply = _receiver.awaitReply(SettingsCommands.getSerial, side: side);
    await _bluetooth.sendTo(side, TempleSerial.buildCommand());
    final data = await reply;

    final serial = data == null ? null : TempleSerial.parseResponse(data);
    if (serial == null) return prefs.getString(key);
    await prefs.setString(key, serial);
    return serial;
  }

  // ---------------------------------------------------------------- writing

  Future<void> setBrightness(BrightnessSetting setting) async {
    await _sendBoth(setting.buildSetCommand());
    await _remember('glasses_brightness', setting.level);
    await _remember('glasses_brightness_auto', setting.auto);
  }

  Future<void> setHeadUpAngle(HeadUpAngle angle) async {
    await _sendBoth(angle.buildSetCommand());
    await _remember('glasses_headup_angle', angle.degrees);
  }

  /// Applies a display position using the two-step preview the glasses
  /// require: show it, give the wearer [previewFor] to judge it, then commit.
  ///
  /// Skipping the commit leaves the display permanently on, so it runs in a
  /// `finally` even if the preview send fails.
  Future<void> setDisplayPosition(
    DisplayPosition position, {
    Duration previewFor = const Duration(seconds: 3),
  }) async {
    final sequence = _displaySequence = (_displaySequence + 1) & 0xFF;

    // The official app needs no debug mode for this: preview, then commit.
    try {
      await _sendBoth(
        position.buildSetCommand(sequence: sequence, preview: true),
      );
      await Future.delayed(previewFor);
    } finally {
      await _sendBoth(
        position.buildSetCommand(sequence: sequence, preview: false),
      );
    }

    await _remember('glasses_display_height', position.height);
    await _remember('glasses_display_depth', position.depth);
  }

  /// Sets the dashboard layout and what fills its second pane.
  Future<void> setDashboardLayout({
    required DashboardMode mode,
    required DashboardPane pane,
  }) async {
    _displaySequence = (_displaySequence + 1) & 0xFF;
    await _sendBoth(DashboardLayoutCommand.build(
      mode: mode,
      pane: pane,
      sequence: _displaySequence,
    ));
    await _remember('dashboard_mode', mode.index);
    await _remember('dashboard_pane', pane.index);
  }

  Future<void> setWearDetection(bool enabled) async {
    await _sendBoth(WearDetection.buildSetCommand(enabled));
    await _remember('glasses_wear_detection', enabled);
  }

  /// Sets silent mode, then returns the state the glasses report — not
  /// the one asked for: the `03` answer is C9 whatever happened. Null when
  /// they do not say.
  Future<bool?> setSilentMode(bool enabled) async {
    GlassesState.instance.onSilentSet(enabled);
    await _sendBoth(SilentMode.buildSetCommand(enabled));
    return readSilentMode();
  }

  int _nextSequence() => _displaySequence = (_displaySequence + 1) & 0xFF;

  /// Runs the head-up zero calibration.
  ///
  /// The wearer is asked, on the lens, to look straight ahead and tap the
  /// touchpad. At the tap, the head's pitch is recorded as the base
  /// (`10 … 02 01 01`, see [ZeroCalibration]); then the flow is closed.
  ///
  /// Returns true when the wearer tapped and the glasses took the record
  /// frame, false on timeout or refusal. The closing command is sent
  /// either way: leaving the glasses in calibration mode would keep the
  /// dashboard locked.
  Future<bool> calibrateZeroAngle({
    Duration waitForWearer = const Duration(seconds: 45),
  }) async {
    if (!_bluetooth.isConnected) return false;

    await _sendBoth(ZeroCalibration.buildPrelude());
    await Future.delayed(const Duration(milliseconds: 120));

    await _sendBoth(ZeroCalibration.buildDashboardLock());
    await Future.delayed(const Duration(milliseconds: 120));

    // Registered before the prompt goes up, or a quick wearer could tap
    // before anyone is listening. Only the single tap is taken; any other
    // touchpad event goes on to its usual handler.
    final tap = _receiver.awaitReply(
      0xF5,
      timeout: waitForWearer,
      accept: ZeroCalibration.isWearerTap,
    );

    await _sendBoth(ZeroCalibration.buildOpen(_nextSequence()));

    try {
      if (await tap == null) return false;

      final sequence = _nextSequence();
      final accepted = _receiver.awaitReply(
        SettingsCommands.flow,
        accept: (data) => ZeroCalibration.isAccepted(data, sequence),
      );
      await _sendBoth(ZeroCalibration.buildRecord(sequence));
      return await accepted != null;
    } finally {
      await _sendBoth(ZeroCalibration.buildClose(_nextSequence()));
    }
  }

  /// Puts every glasses-side setting back where it started.
  Future<void> restoreDefaults() async {
    await setBrightness(const BrightnessSetting(level: 20, auto: false));
    await setHeadUpAngle(const HeadUpAngle(30));
    await setWearDetection(true);
    await setSilentMode(false);
    await setDashboardLayout(
      mode: DashboardMode.dual,
      pane: DashboardPane.notes,
    );
    await setDisplayPosition(const DisplayPosition(height: 4, depth: 5));
  }

  Future<void> clearScreen() async {
    await _sendBoth(ClearScreen.buildCommand());
  }

  /// Unpairs the glasses the way the official app does: `47` to each
  /// temple, a second for them to act on it, then both links dropped. This
  /// app also forgets their addresses and everything read from them, so the
  /// next pair starts clean from a scan.
  Future<void> unpair() async {
    // The background service holds a link of its own, and its own reconnect
    // loop: left running, it would see the temples drop after `47` and
    // reconnect them two seconds later, unpaired or not. It lets go first.
    await _bluetooth.stopBackgroundServiceAndWait();

    // Each temple that is there, even if its partner is not.
    // 47 is refused everywhere else (CommandGuard): this, reached only
    // from the confirmation dialog of the Device information screen, is
    // its one path.
    final left = await _bluetooth.sendTo(
      GlassSide.left,
      Unpair.buildCommand(),
      allow: ExplicitCommand.unpair,
    );
    final right = await _bluetooth.sendTo(
      GlassSide.right,
      Unpair.buildCommand(),
      allow: ExplicitCommand.unpair,
    );
    if (left || right) await Future.delayed(const Duration(seconds: 1));
    await _bluetooth.forgetGlasses();

    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_firmwareKey);
    for (final key in _legacyFirmwareKeys) {
      await prefs.remove(key);
    }
    for (final side in GlassSide.values) {
      await prefs.remove(
        'glasses_serial_${side == GlassSide.left ? 'left' : 'right'}',
      );
    }
  }

  // ----------------------------------------------------------------- cached

  /// Last known values, for drawing a settings screen before the glasses reply.
  Future<Map<String, Object>> cachedValues() async {
    final prefs = await SharedPreferences.getInstance();
    return {
      'brightness': prefs.getInt('glasses_brightness') ?? 20,
      'brightnessAuto': prefs.getBool('glasses_brightness_auto') ?? false,
      'headUpAngle': prefs.getInt('glasses_headup_angle') ?? 30,
      'displayHeight': prefs.getInt('glasses_display_height') ?? 4,
      'displayDepth': prefs.getInt('glasses_display_depth') ?? 5,
      'wearDetection': prefs.getBool('glasses_wear_detection') ?? true,
      'dashboardMode': prefs.getInt('dashboard_mode') ?? DashboardMode.dual.index,
      'dashboardPane': prefs.getInt('dashboard_pane') ?? DashboardPane.notes.index,
    };
  }

  // ---------------------------------------------------------------- plumbing

  /// Sends [command] and waits for the glasses to answer with [replyCommand].
  Future<T?> _ask<T>(
    Uint8List command,
    int replyCommand,
    T? Function(List<int>) parse,
  ) async {
    if (!_bluetooth.isConnected) return null;

    final reply = _receiver.awaitReply(replyCommand);
    await _sendBoth(command);

    final data = await reply;
    if (data == null) return null;

    try {
      return parse(data);
    } catch (e) {
      debugPrint('GlassesSettingsService: could not parse reply: $e');
      return null;
    }
  }

  /// Every settings command, every reply-carrying request included, to the
  /// temples the routing table names. Despite the name, kept to spare a
  /// rename, that is not always both.
  ///
  /// Analysed in the firmware 1.6.6: most settings are applied by each
  /// temple on its own and go to both; a reply reaching both radios
  /// completes the request on the first arrival and the second is dropped,
  /// harmlessly. The head-up angle and its read, the horizontal pitch of the
  /// calibration and the dashboard lock belong to the right temple, the
  /// master, which alone runs the IMU: they go to the right only, so the
  /// value read back is the one in use. See `CommandRouting`.
  Future<void> _sendBoth(List<int> command) async {
    await _bluetooth.sendCommandToGlasses(command);
  }

  Future<void> _remember(String key, Object value) async {
    final prefs = await SharedPreferences.getInstance();
    if (value is int) await prefs.setInt(key, value);
    if (value is bool) await prefs.setBool(key, value);
  }
}
