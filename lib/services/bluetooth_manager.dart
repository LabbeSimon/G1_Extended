import 'dart:async';
import 'dart:io';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/services/lens_emulator.dart';
import 'package:g1_extended/services/lens_text_width.dart';
import 'package:g1_extended/services/bluetooth_background_service.dart';
import 'package:g1_extended/services/bluetooth_reciever.dart';
import 'package:g1_extended/services/captions_lease.dart';
import 'package:g1_extended/services/glasses_microphone.dart';
import 'package:g1_extended/services/glasses_settings_service.dart';
import 'package:android_package_manager/android_package_manager.dart';
import 'package:g1_extended/models/dashboard/dashboard.dart';
import 'package:g1_extended/models/g1/bmp.dart';
import 'package:g1_extended/models/g1/command_guard.dart';
import 'package:g1_extended/models/g1/command_routing.dart';
import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/crc.dart';
import 'package:g1_extended/models/g1/dashboard.dart';
import 'package:g1_extended/models/g1/setup.dart';
import 'package:g1_extended/models/g1/battery.dart';
import 'package:g1_extended/models/g1/case_battery.dart';
import 'package:g1_extended/models/g1/device_information.dart';
import 'package:g1_extended/models/g1/glasses_state.dart';
import 'package:g1_extended/services/dashboard_controller.dart';
import 'package:g1_extended/models/g1/note.dart';
import 'package:g1_extended/models/g1/note_slots.dart';
import 'package:g1_extended/services/notes_library.dart';
import 'package:g1_extended/services/notification_apps.dart';
import 'package:g1_extended/services/widget_panel.dart';
import 'package:g1_extended/services/world_clocks.dart';
import 'package:g1_extended/models/g1/notification.dart';
import 'package:g1_extended/models/g1/text.dart';
import 'package:g1_extended/models/g1/text_screen.dart';
import 'package:g1_extended/services/head_up_angle_lease.dart';
import 'package:g1_extended/services/message_replies.dart';
import 'package:g1_extended/services/home_note_service.dart';
import 'package:g1_extended/services/native_navigation.dart';
import 'package:g1_extended/services/navigation_service.dart';
import 'package:g1_extended/services/now_playing_service.dart';
import 'package:g1_extended/services/notification_history.dart';
import 'package:g1_extended/services/notifications_listener.dart';
import 'package:g1_extended/services/stops_manager.dart';
import 'package:g1_extended/services/temple_router.dart';
import 'package:g1_extended/services/open_meteo_weather_service.dart';
import 'package:g1_extended/utils/glasses_text.dart';
import 'package:g1_extended/utils/utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:hive/hive.dart';
import 'package:notification_listener_service/notification_event.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../utils/constants.dart';
import '../utils/flow_gate.dart';
import '../models/g1/glass.dart';
import 'time_sync.dart';
import 'permission_manager.dart';

/* Bluetooth Magnager is the heart of the application
  * It is responsible for scanning for the glasses and connecting to them
  * It also handles the connection state of the glasses
  * It allows for sending commands to the glasses
  */

typedef OnUpdate = void Function(String message);

class BluetoothManager {
  NCSNotification? _lastNotification;

  /// The last notification sent to the glasses, if any.
  NCSNotification? get lastNotification => _lastNotification;
  static final BluetoothManager singleton = BluetoothManager._internal();

  factory BluetoothManager() {
    return singleton;
  }

  BluetoothManager._internal() {
    notificationListener = AndroidNotificationsListener(
      onData: _handleAndroidNotification,
    );

    // Not awaited here: this runs from the constructor. It is retried
    // whenever the app comes back to the foreground.
    notificationListener!.startListening();

    // Editing or pinning a note reaches the glasses immediately. Waiting for
    // the next sync meant up to a minute of the lens showing the old text,
    // which reads as the change not having been saved.
    _libraryChanges = NotesLibrary.singleton.changes.listen((_) {
      unawaited(writeNoteSlots());
    });

    // The displayTranscription channel was served by the iOS Swift layer only.
    // On Android nothing emits it, so the handler is gone; dictation reaches
    // the glasses through DictationService instead.
  }

  /// Tries again to receive notifications.
  ///
  /// Access is granted on a system settings page, so the app is in the
  /// background at the moment it happens and has no way to be told. Coming
  /// back to the foreground is the signal.
  Future<bool> retryNotificationListener() async {
    final listener = notificationListener;
    if (listener == null) return false;
    return listener.startListening();
  }

  bool get isReceivingNotifications =>
      notificationListener?.isListening ?? false;

  /// True while either side is already working through a reconnect loop.
  ///
  /// Lets anything else that notices a dropped link stand aside instead of
  /// starting a competing one.
  bool get isReconnecting =>
      (leftGlass?.isReconnecting ?? false) ||
      (rightGlass?.isReconnecting ?? false);

  /// Brings any pending reconnect attempt forward.
  ///
  /// After a long absence the loop settles into checking every few minutes,
  /// which is right for a pair left in a drawer and wrong the instant the
  /// user picks them up. Coming back to the foreground is the cue.
  void hurryReconnect() {
    leftGlass?.hurryReconnect();
    rightGlass?.hurryReconnect();
  }

  GlassesDashboard glassesDashboard = GlassesDashboard();
  DashboardController dashboardController = DashboardController();
  StopsManager stopsManager = StopsManager();

  /// Incremented each time sendPriorityText is called so in-flight sends abort.
  int _priorityTextVersion = 0;

  /// Changes whenever priority text takes the lens. A screen that recorded it
  /// when it drew itself can tell later whether it is still the one shown.
  int get priorityTextVersion => _priorityTextVersion;

  Timer? _syncTimer;

  /// Battery has its own timer on purpose.
  ///
  /// It used to be refreshed inside _sync, which the background service
  /// cancels when it takes over the heartbeat — so in the configuration the
  /// app actually runs in, the level was read twice just after connecting and
  /// never again. Keeping it separate means it survives whoever owns the
  /// heartbeat.
  Timer? _batteryTimer;

  static const Duration _batteryInterval = Duration(seconds: 90);

  Glass? leftGlass;
  Glass? rightGlass;

  AndroidNotificationsListener? notificationListener;

  StreamSubscription<void>? _libraryChanges;

  // Battery status management
  G1BatteryStatus _batteryStatus = G1BatteryStatus(lastUpdated: DateTime.now());
  final StreamController<G1BatteryStatus> _batteryStatusController =
      StreamController<G1BatteryStatus>.broadcast();
  final StreamController<bool> _connectionStatusController =
      StreamController<bool>.broadcast();
  Timer? _batteryUpdateTimer;
  bool _lastConnectionStatus = false;

  get isConnected =>
      leftGlass?.isConnected == true && rightGlass?.isConnected == true;
  get isScanning => _isScanning;

  /// Stream of battery status updates
  final StreamController<CaseBattery> _caseBatteryController =
      StreamController<CaseBattery>.broadcast();

  CaseBattery? _caseBattery;

  /// The charging case's level, or null while nothing has reported one.
  CaseBattery? get caseBattery => _caseBattery;

  Stream<CaseBattery> get caseBatteryStream =>
      _caseBatteryController.stream;

  /// Records a case reading (`F5 0F`, sent only while the glasses are in
  /// the case).
  void updateCaseBattery(CaseBattery reading) {
    final current = _caseBattery;

    if (current != null && current.percentage == reading.percentage) {
      return;
    }

    debugPrint('Case battery: $reading');
    _caseBattery = reading;
    if (!_caseBatteryController.isClosed) {
      _caseBatteryController.add(reading);
      WidgetPanel.schedule();
    }
  }

  Stream<G1BatteryStatus> get batteryStatusStream =>
      _batteryStatusController.stream;

  /// Stream of connection status updates (true when both glasses are connected)
  Stream<bool> get connectionStatusStream => _connectionStatusController.stream;

  /// Current battery status
  G1BatteryStatus get batteryStatus => _batteryStatus;

  void _notifyConnectionStatusChanged() {
    final connected = isConnected;
    if (_lastConnectionStatus == connected) {
      return;
    }

    _lastConnectionStatus = connected;
    _connectionStatusController.add(connected);
    WidgetPanel.schedule();

    if (!connected) {
      _stopBatteryMonitoring();
      // The next link may find the glasses reset or written by another
      // phone: every slot is written again then.
      _noteSlotCache.forget();
      microphone.connectionLost();
      // Read again at the next connection rather than trusted from before.
      GlassesState.instance.reset();
      // Update the notification to show disconnected state, but keep the
      // background service running so it can attempt reconnection.
      _updateBackgroundServiceNotification();
    } else {
      // Unconditionally: it is idempotent, and the condition that used to
      // guard it was the bug.
      _setupBatteryMonitoring();
      // The allowlist first: until the glasses have it, they discard every
      // notification that arrives.
      unawaited(sendSetup());
      _readGlassModeSoon();
      HomeNoteService.singleton.connected();

      // A microphone closed while the link was down is still open on the
      // glasses; one still in use is opened again.
      unawaited(microphone.connectionRestored());

      // A yes/no question lowers the head-up angle while it waits; one cut
      // short by a crash or a dropped link left it lowered.
      unawaited(HeadUpAngleLease.recover());

      // Captions cut short by a crash or a dropped link left the
      // translation screen and the microphone open on the glasses.
      unawaited(CaptionsLease.recover());

      // Always start the background service notification when glasses connect
      _startBackgroundService();

      // Resend last notification if available
      if (_lastNotification != null) {
        sendNotification(_lastNotification!);
      }
    }
  }

  /// Update the background service notification without stopping the service
  void _updateBackgroundServiceNotification() async {
    try {
      final isRunning = await BluetoothBackgroundService.isRunning();
      if (isRunning) {
        await BluetoothBackgroundService.showConnectionNotification(
          isConnected: false,
          leftConnected: leftGlass?.isConnected ?? false,
          rightConnected: rightGlass?.isConnected ?? false,
        );
      }
    } catch (e) {
      debugPrint(
          'BluetoothManager: Failed to update background service notification: $e');
    }
  }

  /// Start the background service when glasses connect
  void _startBackgroundService() async {
    try {
      final isRunning = await BluetoothBackgroundService.isRunning();
      if (!isRunning) {
        debugPrint(
            'BluetoothManager: Starting background service - glasses connected');
        await BluetoothBackgroundService.start();
      }
      // Always show the connection notification when glasses connect
      // This ensures it pops up every time, even on reconnect
      await BluetoothBackgroundService.showConnectionNotification(
        isConnected: isConnected,
        leftConnected: leftGlass?.isConnected ?? false,
        rightConnected: rightGlass?.isConnected ?? false,
      );
    } catch (e) {
      debugPrint('BluetoothManager: Failed to start background service: $e');
    }
  }

  /// Stop the background service when glasses disconnect
  void _stopBackgroundService() async {
    try {
      final isRunning = await BluetoothBackgroundService.isRunning();
      if (isRunning) {
        debugPrint(
            'BluetoothManager: Stopping background service - glasses disconnected');
        await BluetoothBackgroundService.stop();
      }
    } catch (e) {
      debugPrint('BluetoothManager: Failed to stop background service: $e');
    }
  }

  Timer? _scanTimer;
  bool _isScanning = false;
  int _retryCount = 0;
  static const int maxRetries = 3;

  Future<String?> _getLastG1UsedUid(GlassSide side) async {
    final pref = await SharedPreferences.getInstance();
    return pref.getString(side == GlassSide.left ? 'left' : 'right');
  }

  Future<String?> _getLastG1UsedName(GlassSide side) async {
    final pref = await SharedPreferences.getInstance();
    return pref.getString(side == GlassSide.left ? 'leftName' : 'rightName');
  }

  Future<void> _saveLastG1Used(GlassSide side, String name, String uid) async {
    final pref = await SharedPreferences.getInstance();
    await pref.setString(side == GlassSide.left ? 'left' : 'right', uid);
    await pref.setString(
      side == GlassSide.left ? 'leftName' : 'rightName',
      name,
    );
  }

  /// The address and Bluetooth name saved for one temple, as the next
  /// reconnect will use them.
  Future<({String? id, String? name})> savedTemple(GlassSide side) async =>
      (id: await _getLastG1UsedUid(side), name: await _getLastG1UsedName(side));

  static String _advertisedSerialKey(GlassSide side) =>
      'glasses_advertised_serial_${side == GlassSide.left ? 'left' : 'right'}';

  /// The serial each temple broadcast the last time it was seen scanning.
  Future<({String? left, String? right})> advertisedSerials() async {
    final pref = await SharedPreferences.getInstance();
    return (
      left: pref.getString(_advertisedSerialKey(GlassSide.left)),
      right: pref.getString(_advertisedSerialKey(GlassSide.right)),
    );
  }

  /// Keeps the serial out of a temple's advertisement: it is only visible
  /// while scanning, and a reconnect from storage never scans.
  Future<bool> _rememberAdvertisement(AdvertisementData advertisement) async {
    final decoded =
        GlassesAdvertisement.fromManufacturerData(advertisement.manufacturerData);
    if (decoded == null) return false;
    final pref = await SharedPreferences.getInstance();
    await pref.setString(_advertisedSerialKey(decoded.side), decoded.serial);
    return true;
  }

  /// [_rememberAdvertisement] for a temple that must still be the saved
  /// one when its advertisement comes in.
  ///
  /// The serial scan runs for seconds. Unpairing in the meantime makes the
  /// temples drop the link and advertise again, right into that scan: kept
  /// without this check, the serial of glasses just forgotten was written
  /// back after [forgetGlasses] had cleared it.
  @visibleForTesting
  Future<bool> rememberSavedTempleAdvertisement(
    String remoteId,
    AdvertisementData advertisement,
  ) async {
    final saved = [
      await _getLastG1UsedUid(GlassSide.left),
      await _getLastG1UsedUid(GlassSide.right),
    ];
    if (!saved.contains(remoteId)) return false;
    return _rememberAdvertisement(advertisement);
  }

  /// Listens a few seconds for the saved temples' advertisements, for the
  /// serial they broadcast, when none is cached yet — glasses paired before
  /// the serial was kept, or reconnected from storage ever since.
  ///
  /// Best effort: a temple may not advertise while it is connected. Never
  /// runs alongside a pairing scan.
  Future<({String? left, String? right})> scanForAdvertisedSerials({
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final cached = await advertisedSerials();
    if (cached.left != null || cached.right != null) return cached;
    if (_isScanning || FlutterBluePlus.isScanningNow) return cached;

    final ids = [
      await _getLastG1UsedUid(GlassSide.left),
      await _getLastG1UsedUid(GlassSide.right),
    ].nonNulls.toList();
    if (ids.isEmpty) return cached;

    final found = Completer<void>();
    final subscription = FlutterBluePlus.onScanResults.listen((results) async {
      for (final result in results) {
        if (!ids.contains(result.device.remoteId.str)) continue;
        if (await rememberSavedTempleAdvertisement(
                result.device.remoteId.str, result.advertisementData) &&
            !found.isCompleted) {
          found.complete();
        }
      }
    });

    try {
      await FlutterBluePlus.startScan(
        withRemoteIds: ids,
        timeout: timeout,
        androidUsesFineLocation: true,
      );
      await Future.any([
        found.future,
        FlutterBluePlus.isScanning.where((scanning) => !scanning).first,
      ]);
    } catch (e) {
      debugPrint('BluetoothManager: advertisement scan failed: $e');
    } finally {
      await subscription.cancel();
      if (found.isCompleted && !_isScanning) await FlutterBluePlus.stopScan();
    }
    return advertisedSerials();
  }

  /// Forgets the glasses: drops both links and everything saved about them,
  /// so nothing reconnects until the next scan pairs a pair again.
  Future<void> forgetGlasses() => _connectionFlows.exclusive(() async {
        await _disconnectFromGlassesNow();
        final pref = await SharedPreferences.getInstance();
        for (final key in [
          'left',
          'right',
          'leftName',
          'rightName',
          _advertisedSerialKey(GlassSide.left),
          _advertisedSerialKey(GlassSide.right),
        ]) {
          await pref.remove(key);
        }
      });

  Future<void> initialize() async {
    FlutterBluePlus.setLogLevel(LogLevel.none);
    await glassesDashboard.initialize();
    stopsManager.reload();
    _syncTimer ??= Timer.periodic(const Duration(minutes: 1), (timer) {
      _sync();
    });
    _startBatteryTimer();
    // Its own minute tick, not the sync's: the background service stops
    // the sync timer, and the house note must go on in the background.
    // Each isolate runs it, and only the one holding the glasses reads.
    HomeNoteService.singleton.start(
      isConnected: () => isConnected,
      write: writeNoteSlots,
    );
  }

  void _startBatteryTimer() {
    _batteryTimer ??= Timer.periodic(_batteryInterval, (_) async {
      if (!isConnected) return;
      try {
        await requestBatteryInfo();
      } catch (e) {
        debugPrint('Error refreshing battery: $e');
      }
    });
  }

  /// Set whether heartbeat is managed externally (by background service)
  void setExternalHeartbeatManaged(bool managed) {
    if (managed) {
      _syncTimer?.cancel();
      _syncTimer = null;
    } else {
      // Restart internal sync timer if needed
      _syncTimer ??= Timer.periodic(const Duration(minutes: 1), (timer) {
        _sync();
      });
    }

    // The battery timer is not part of the heartbeat and keeps running
    // whoever owns it.
    _startBatteryTimer();

    // Propagate to glasses
    leftGlass?.setExternalHeartbeatManaged(managed);
    rightGlass?.setExternalHeartbeatManaged(managed);
  }

  /// Clean up all resources and connections
  Future<void> dispose() async {
    await _libraryChanges?.cancel();
    _libraryChanges = null;
    _batteryTimer?.cancel();
    _batteryTimer = null;
    // Stop battery monitoring
    _stopBatteryMonitoring();

    // Close battery status stream
    await _batteryStatusController.close();
    await _connectionStatusController.close();

    // Cancel all timers
    _syncTimer?.cancel();
    _syncTimer = null;
    _scanTimer?.cancel();
    _scanTimer = null;

    // Stop scanning
    stopScanning();

    // Disconnect and clean up glasses. Directly, not through the gate: the
    // manager is going away and must not wait behind queued flows whose
    // callbacks would land on the controllers just closed above.
    await _disconnectFromGlassesNow();

    // Note: NotificationListener doesn't have a dispose method
    // The stream is handled automatically
  }

  Future<void> _requestPermissions() async {
    if (!Platform.isAndroid && !Platform.isIOS) {
      return;
    }

    try {
      final bluetoothGranted =
          await PermissionManager.ensureGranted(AppPermission.bluetooth);
      final locationGranted =
          await PermissionManager.ensureGranted(AppPermission.location);

      if (!bluetoothGranted || !locationGranted) {
        debugPrint(
          'BluetoothManager: Missing permissions may limit scanning or connections.',
        );
      } else {
        debugPrint('BluetoothManager: Bluetooth permissions ready.');
      }
    } catch (e) {
      debugPrint('Error requesting Bluetooth permissions: $e');
      // Don't rethrow - let the app continue with limited functionality
    }
  }

  /// The manager's connection flows, one at a time.
  ///
  /// Reconnect-from-storage alone has five triggers — app startup, the crash
  /// dialog, the background service's init, its connection monitor, the home
  /// widget — plus the interface's Connect and Disconnect buttons, all of
  /// which reach the same two Glass fields. Unserialized, one flow's opening
  /// disconnectFromGlasses() is another flow's temple dying mid-setup:
  /// "PlatformException(setNotifyValue, device is disconnected)".
  final FlowGate _connectionFlows = FlowGate();

  Future<void> attemptReconnectFromStorage() {
    // Coalesced: several triggers firing together mean "please be
    // connected", not "reconnect that many times" — and a queued duplicate
    // would begin by tearing down the connection the first one just made.
    return _connectionFlows.coalesced(_reconnectFromStorage);
  }

  Future<void> _reconnectFromStorage() async {
    await initialize();

    final leftUid = await _getLastG1UsedUid(GlassSide.left);
    final rightUid = await _getLastG1UsedUid(GlassSide.right);

    // Each temple is reconnected in isolation: one temple failing used to
    // throw out of the whole method, which meant the crash dialog's Reconnect
    // button could bring back the left branch, hit a mid-setup drop on the
    // right, and surface a PlatformException to the crash reporter — which
    // showed a fresh crash dialog on top of the one just dismissed.
    //
    // A side that is already connected is left alone, and a stale instance
    // is disconnected before being replaced: an abandoned Glass keeps its
    // notification subscription and reconnect loop alive, so every packet
    // was handled once per abandoned instance.
    if (leftUid != null && leftGlass?.isConnected != true) {
      await leftGlass?.disconnect();
      leftGlass = Glass(
        name: await _getLastG1UsedName(GlassSide.left) ?? 'Left Glass',
        device: BluetoothDevice(remoteId: DeviceIdentifier(leftUid)),
        side: GlassSide.left,
      );
      leftGlass!.onConnectionStateChanged = _notifyConnectionStatusChanged;
      try {
        await leftGlass!.connect();
        _setReconnect(leftGlass!);
        _setupImmediateBatteryMonitoring(leftGlass!);
      } catch (e) {
        debugPrint('BluetoothManager: left temple reconnect failed: $e');
      }
    }

    if (rightUid != null && rightGlass?.isConnected != true) {
      await rightGlass?.disconnect();
      rightGlass = Glass(
        name: await _getLastG1UsedName(GlassSide.right) ?? 'Right Glass',
        device: BluetoothDevice(remoteId: DeviceIdentifier(rightUid)),
        side: GlassSide.right,
      );
      rightGlass!.onConnectionStateChanged = _notifyConnectionStatusChanged;
      try {
        await rightGlass!.connect();
        _setReconnect(rightGlass!);
        _setupImmediateBatteryMonitoring(rightGlass!);
      } catch (e) {
        debugPrint('BluetoothManager: right temple reconnect failed: $e');
      }
    }

    // Sync settings if both glasses are connected
    if (leftGlass?.isConnected == true && rightGlass?.isConnected == true) {
      _notifyConnectionStatusChanged();
      await _sync();
      _fetchVoiceNotesSoon();
    }
  }

  Future<void> startScanAndConnect({required OnUpdate onUpdate}) async {
    // Prevent multiple simultaneous scans
    if (_isScanning) {
      debugPrint('Scan already in progress, ignoring new scan request');
      onUpdate('Scan already in progress');
      return;
    }

    // Exclusive rather than coalesced: the user asked for a fresh scan and
    // gets one — but only after any in-flight reconnect has settled, instead
    // of tearing its half-built connections down from under it.
    return _connectionFlows.exclusive(() => _scanAndConnectFlow(onUpdate));
  }

  Future<void> _scanAndConnectFlow(OnUpdate onUpdate) async {
    try {
      // Request permissions but don't fail if denied
      await _requestPermissions();
    } catch (e) {
      debugPrint('Permission request failed: $e');
      onUpdate(
        'Permission request failed, continuing with limited functionality',
      );
      // Continue execution instead of returning
    }

    if (!await FlutterBluePlus.isSupported) {
      onUpdate('Bluetooth is not available');
      throw Exception('Bluetooth is not available');
    }

    final BluetoothAdapterState adapterState =
        await FlutterBluePlus.adapterState.first;
    if (adapterState != BluetoothAdapterState.on) {
      onUpdate('Bluetooth is turned off');
      throw Exception('Bluetooth is turned off');
    }

    // Stop any existing scan
    await FlutterBluePlus.stopScan();

    // Make sure old connections are properly cleaned up. The internal
    // variant: this flow already holds the gate the public one waits on.
    await _disconnectFromGlassesNow();

    // Reset state
    _isScanning = true;
    _retryCount = 0;
    leftGlass = null;
    rightGlass = null;

    await Future.delayed(
      const Duration(milliseconds: 500),
    ); // Give BT stack time to clean up
    await _startScan(onUpdate);
  }

  StreamSubscription? _scanSubscription;
  StreamSubscription? _scanningSubscription;

  Future<void> _startScan(OnUpdate onUpdate) async {
    try {
      await FlutterBluePlus.stopScan();
      debugPrint('Starting new scan attempt ${_retryCount + 1}/$maxRetries');

      // Cancel any existing subscriptions
      _scanSubscription?.cancel();
      _scanningSubscription?.cancel();

      // Set scan timeout
      _scanTimer?.cancel();
      _scanTimer = Timer(const Duration(seconds: 30), () {
        if (_isScanning) {
          _handleScanTimeout(onUpdate);
        }
      });

      await FlutterBluePlus.startScan(
        timeout: const Duration(seconds: 30),
        androidUsesFineLocation: true,
      );

      // Listen for scan results
      _scanSubscription = FlutterBluePlus.scanResults.listen(
        (results) {
          for (ScanResult result in results) {
            String deviceName = result.device.platformName;
            String deviceId = result.device.remoteId.str;
            debugPrint('Found device: $deviceName ($deviceId)');

            if (deviceName.isNotEmpty) {
              _handleDeviceFound(result, onUpdate);
            }
          }
        },
        onError: (error) {
          debugPrint('Scan results error: $error');
          onUpdate(error.toString());
        },
      );

      // Monitor scanning state
      _scanningSubscription = FlutterBluePlus.isScanning.listen((isScanning) {
        debugPrint('Scanning state changed: $isScanning');
        if (!isScanning && _isScanning) {
          _handleScanComplete(onUpdate);
        }
      });
    } catch (e) {
      debugPrint('Error in _startScan: $e');
      _isScanning = false;
      onUpdate('Scan failed: $e');
    }
  }

  void _handleDeviceFound(ScanResult result, OnUpdate onUpdate) async {
    String deviceName = result.device.platformName;
    Glass? glass;
    if (deviceName.contains('_L_') && leftGlass == null) {
      debugPrint('Found left glass: $deviceName');
      glass = Glass(
        name: deviceName,
        device: result.device,
        side: GlassSide.left,
      );
      glass.onConnectionStateChanged = _notifyConnectionStatusChanged;
      leftGlass = glass;
      onUpdate("Left glass found: ${glass.name}");
      await _saveLastG1Used(
        GlassSide.left,
        glass.name,
        glass.device.remoteId.str,
      );
    } else if (deviceName.contains('_R_') && rightGlass == null) {
      debugPrint('Found right glass: $deviceName');
      glass = Glass(
        name: deviceName,
        device: result.device,
        side: GlassSide.right,
      );
      glass.onConnectionStateChanged = _notifyConnectionStatusChanged;
      rightGlass = glass;
      onUpdate("Right glass found: ${glass.name}");
      await _saveLastG1Used(
        GlassSide.right,
        glass.name,
        glass.device.remoteId.str,
      );
    }
    if (glass != null) {
      // Not awaited: the side checks above must stay free of any await
      // before the field is claimed, or two results race for one temple.
      unawaited(_rememberAdvertisement(result.advertisementData));
      try {
        // Attempt connection up to 3 times
        int retries = 0;
        bool connected = false;
        while (!connected && retries < 3) {
          try {
            await glass.connect();
            connected = true;
          } catch (e) {
            retries++;
            debugPrint('Connection attempt $retries failed: $e');
            if (retries < 3) {
              await Future.delayed(Duration(seconds: 1));
            }
          }
        }

        if (!connected) {
          throw Exception('Failed to connect after 3 attempts');
        }

        _setReconnect(glass);

        // Set up battery monitoring immediately for this glass
        _setupImmediateBatteryMonitoring(glass);

        // Verify both glasses are connected before stopping scan
        if (leftGlass != null && rightGlass != null) {
          if (leftGlass!.isConnected && rightGlass!.isConnected) {
            _isScanning = false;
            stopScanning();
            await Future.delayed(
              const Duration(seconds: 2),
            ); // Increased delay for stability
            _notifyConnectionStatusChanged();
            await _sync();
            _fetchVoiceNotesSoon();
          }
        }
      } catch (e) {
        debugPrint('Error connecting to ${glass.side} glass: $e');
        if (glass.side == GlassSide.left) {
          leftGlass = null;
        } else {
          rightGlass = null;
        }
        _notifyConnectionStatusChanged();
        // Don't rethrow - let the scan continue to retry
      }
    }
  }

  /// Set up battery monitoring immediately for a single glass upon connection
  void _setupImmediateBatteryMonitoring(Glass glass) {
    // Set up battery response callback immediately
    glass.onBatteryResponse = (batteryInfo) {
      _updateBatteryStatus(batteryInfo);
    };

    // Request battery info immediately after connection
    Future.delayed(const Duration(milliseconds: 500), () async {
      if (glass.isConnected) {
        try {
          await glass.requestBatteryInfo();
          debugPrint('Immediate battery request sent to ${glass.side} glass');
        } catch (e) {
          debugPrint(
            'Error requesting immediate battery info from ${glass.side} glass: $e',
          );
        }
      }
    });

    // Follow up with additional requests to ensure we get the data
    Future.delayed(const Duration(seconds: 2), () async {
      if (glass.isConnected) {
        try {
          await glass.requestBatteryInfo();
          debugPrint('Follow-up battery request sent to ${glass.side} glass');
        } catch (e) {
          debugPrint(
            'Error in follow-up battery request from ${glass.side} glass: $e',
          );
        }
      }
    });
  }

  void _setReconnect(Glass glass) {
    // The Glass class now handles its own reconnection logic via its connectionStateSubscription
    debugPrint('[${glass.side} Glass] Reconnection handler configured');
  }

  void _handleScanTimeout(OnUpdate onUpdate) async {
    debugPrint('Scan timeout occurred');

    if (_retryCount < maxRetries && (leftGlass == null || rightGlass == null)) {
      _retryCount++;
      debugPrint('Retrying scan (Attempt $_retryCount/$maxRetries)');
      await _startScan(onUpdate);
    } else {
      _isScanning = false;
      stopScanning();
      onUpdate(
        leftGlass == null && rightGlass == null
            ? 'No glasses found'
            : 'Scan completed',
      );
    }
  }

  void _handleScanComplete(OnUpdate onUpdate) {
    if (_isScanning && (leftGlass == null || rightGlass == null)) {
      _handleScanTimeout(onUpdate);
    }
  }

  Future<void> connectToDevice(
    BluetoothDevice device, {
    required String side,
  }) async {
    try {
      debugPrint(
        'Attempting to connect to $side glass: ${device.platformName}',
      );
      await device.connect(timeout: const Duration(seconds: 15));
      debugPrint('Connected to $side glass: ${device.platformName}');

      List<BluetoothService> services = await device.discoverServices();
      debugPrint('Discovered ${services.length} services for $side glass');

      for (BluetoothService service in services) {
        if (service.uuid.toString().toUpperCase() ==
            BluetoothConstants.UART_SERVICE_UUID) {
          debugPrint('Found UART service for $side glass');
          for (BluetoothCharacteristic characteristic
              in service.characteristics) {
            if (characteristic.uuid.toString().toUpperCase() ==
                BluetoothConstants.UART_TX_CHAR_UUID) {
              debugPrint('Found TX characteristic for $side glass');
            } else if (characteristic.uuid.toString().toUpperCase() ==
                BluetoothConstants.UART_RX_CHAR_UUID) {
              debugPrint('Found RX characteristic for $side glass');
            }
          }
        }
      }
    } catch (e) {
      debugPrint('Error connecting to $side glass: $e');
      await device.disconnect();
      rethrow;
    }
  }

  void stopScanning() {
    _scanTimer?.cancel();
    FlutterBluePlus.stopScan().then((_) {
      debugPrint('Stopped scanning');
      _isScanning = false;
    }).catchError((error) {
      debugPrint('Error stopping scan: $error');
    });
  }

  /// Sends to one temple only, for requests whose reply does not name the
  /// side that answered.
  ///
  /// [allow] lets the one caller entitled to a dangerous command send it
  /// (see [CommandGuard]).
  Future<bool> sendTo(
    GlassSide side,
    List<int> command, {
    ExplicitCommand? allow,
  }) =>
      _writeTo(
        side == GlassSide.left ? leftGlass : rightGlass,
        command,
        allow: allow,
      );

  /// True when a write reached one temple and not the other.
  ///
  /// The lenses are then showing different things, and no amount of waiting
  /// fixes it: nothing rewrites a display that already looks correct from
  /// the app's point of view.
  bool _displayOutOfStep = false;

  bool get displayOutOfStep => _displayOutOfStep;

  static const int _writeAttempts = 3;

  /// Whether the text screen is known to be up, from what was sent and what
  /// the glasses reported since: a text that may find it closed goes after
  /// [TextMessage.opener].
  final TextScreenTracker textScreen = TextScreenTracker();

  /// Sends [TextMessage.opener] when the text screen may be closed, so that
  /// the page sent next is drawn rather than the firmware's listening page.
  /// The router waits for the right temple's answer to it, which is what
  /// the next page needs: sent before that answer, the page is drawn on the
  /// right lens and the left one keeps the listening page (verified in
  /// emulation of the firmware 1.6.6).
  Future<void> _openTextScreen() async {
    if (textScreen.isUp) return;
    await sendCommandToGlasses(TextMessage.opener());
  }

  late final TempleRouter _router = TempleRouter(
    write: (side, frame) =>
        _writeTo(side == GlassSide.left ? leftGlass : rightGlass, frame),
    awaitRightReply: (frame, timeout) => BluetoothReciever.singleton.awaitReply(
      frame[0],
      side: GlassSide.right,
      timeout: timeout,
      accept: CommandRouting.replyMatcher(frame),
    ),
  );

  /// Sends a frame to the temples [CommandRouting] names for it, and cares
  /// whether it arrives.
  ///
  /// Analysed in the firmware 1.6.6: the right temple is the master, and
  /// nothing written to one temple is replayed to the other. Content goes
  /// to both, the left first, then the right, whose answer is waited for;
  /// notifications need the left; the settings the right relays and what
  /// only the right runs (the IMU, voice recordings) go to the right alone;
  /// the rest to each temple. See [TempleRoute].
  ///
  /// Failures used to be swallowed one level down, so a write landing on the
  /// left and dropped on the right returned as a success and left the two
  /// lenses disagreeing until something else happened to write to them.
  ///
  /// Returns true only when every temple the route requires took it.
  Future<bool> sendCommandToGlasses(List<int> command) async {
    // The mirror is fed here rather than inside _writeTo: this is the one
    // place a command passes exactly once, and a mirror that saw the same
    // bytes twice would reassemble every chunked transfer wrong.
    LensEmulator.mirror.consume(command);

    final result = await _router.send(command);
    textScreen.sent(command, ok: result.ok);

    if (result.outOfStep) {
      // One temple has the new content and the other has the old. Flag it so
      // the next sync rewrites everything rather than leaving the pair
      // mismatched for as long as nothing else is displayed.
      debugPrint('BluetoothManager: write reached '
          '${result.left ? "left" : "right"} only — lenses out of step');
      _displayOutOfStep = true;
    } else if (result.route == TempleRoute.display && result.ok) {
      _displayOutOfStep = false;
    }

    return result.ok;
  }

  /// Writes to one temple, retrying a few times before giving up.
  ///
  /// Most write failures are momentary. Retrying costs a few hundred
  /// milliseconds and is what keeps the two sides showing the same thing.
  Future<bool> _writeTo(
    Glass? glass,
    List<int> command, {
    ExplicitCommand? allow,
  }) async {
    if (glass == null) return false;
    // A frame the guard refuses will be refused again: no retries.
    if (CommandGuard.refusal(command, allow: allow) != null) {
      return glass.sendData(command, allow: allow);
    }

    for (var attempt = 1; attempt <= _writeAttempts; attempt++) {
      if (await glass.sendData(command, allow: allow)) {
        // The firmware drops writes that arrive back to back.
        await Future.delayed(const Duration(milliseconds: 100));
        return true;
      }
      if (attempt < _writeAttempts) {
        await Future.delayed(Duration(milliseconds: 60 * attempt));
      }
    }

    debugPrint('BluetoothManager: gave up writing to ${glass.side} temple');
    return false;
  }

  Future<void> sendText(
    String text, {
    Duration delay = const Duration(seconds: 5),
  }) async {
    // Check if display is enabled in settings
    bool isDisplayEnabled = await _isGlassesDisplayEnabled();
    if (!isDisplayEnabled) {
      debugPrint(
        'Glasses display is disabled in settings. Text not displayed: $text',
      );
      return;
    }

    await _sendTextDirect(text, delay: delay);
  }

  /// Send text directly to glasses without display preference checks
  /// Used for dictation feedback and system messages
  Future<void> _sendTextDirect(
    String text, {
    Duration delay = const Duration(seconds: 5),
    int? cancelVersion,
    bool hold = false,
    bool still = false,
  }) async {
    // The display has no glyphs for Cyrillic, Arabic and several other
    // scripts. Sending them anyway draws blank boxes, which reads as a broken
    // app rather than a hardware limit.
    final textMsg = TextMessage(
      GlassesText.prepare(text),
      width: LensTextWidth.current,
      hold: hold,
      still: still,
    );
    final pages = textMsg.constructPages();

    for (int i = 0; i < pages.length; i++) {
      // Abort if newer text has been queued
      if (cancelVersion != null && _priorityTextVersion != cancelVersion) return;
      if (i == 0) await _openTextScreen();
      // A page can take several packets; they go out back to back, and the
      // pause is between pages.
      for (final packet in pages[i]) {
        await sendCommandToGlasses(packet);
      }
      // Reading time for this page before the next one replaces it.
      await Future.delayed(delay);
    }
  }

  /// Send text to the glasses, bypassing the "display enabled" preference.
  /// Used for dictation feedback and system messages the user must see.
  /// and any in-flight sends are cancelled, keeping the display responsive.
  ///
  /// The glasses close the last page by themselves about eight seconds
  /// after it arrives (status 0x40, analysed in firmware 1.6.6). [hold]
  /// keeps it up instead (status 0x30, never closed by the glasses): for a
  /// question waiting for its answer, a teleprompter page, a direction.
  /// Whoever holds a text clears it (0x18) when done. [still] keeps it up
  /// too, without the ring beside it (status 0x50, see [TextStatus.still]):
  /// for a card that stays for minutes and is refreshed in place.
  Future<void> sendPriorityText(
    String text, {
    Duration delay = const Duration(seconds: 5),
    bool streaming = false,
    bool hold = false,
    bool still = false,
  }) async {
    _priorityTextVersion++;
    final version = _priorityTextVersion;

    if (streaming) {
      // Streaming mode: send only the last page for instant feedback
      final textMsg = TextMessage(
        text,
        width: LensTextWidth.current,
      );
      final packets = textMsg.constructStreamingText();
      await _openTextScreen();
      for (final packet in packets) {
        await sendCommandToGlasses(packet);
      }
    } else {
      // Final send: display all pages with normal pacing
      debugPrint('Sending AI response to glasses (full): $text');
      await _sendTextDirect(
        text,
        delay: delay,
        cancelVersion: version,
        hold: hold,
        still: still,
      );
    }
  }

  Future<void> setDashboardLayout(List<int> option) async {
    // Check if display is enabled in settings
    bool isDisplayEnabled = await _isGlassesDisplayEnabled();
    if (!isDisplayEnabled) {
      debugPrint(
        'Glasses display is disabled in settings. Dashboard layout not changed.',
      );
      return;
    }

    // concat the command with the option
    List<int> command = DashboardLayout.DASHBOARD_CHANGE_COMMAND.toList();
    command.addAll(option);

    await sendCommandToGlasses(command);
  }

  /// Returns whether both temples took the note.
  Future<bool> sendNote(Note note) async {
    // Check if display is enabled in settings
    bool isDisplayEnabled = await _isGlassesDisplayEnabled();
    if (!isDisplayEnabled) {
      debugPrint('Glasses display is disabled in settings. Note not sent.');
      return false;
    }

    List<int> noteBytes = note.buildAddCommand();
    return sendCommandToGlasses(noteBytes);
  }

  Future<void> sendBitmap(Uint8List bitmap) async {
    // Check if display is enabled in settings
    bool isDisplayEnabled = await _isGlassesDisplayEnabled();
    if (!isDisplayEnabled) {
      debugPrint('Glasses display is disabled in settings. Bitmap not sent.');
      return;
    }

    List<Uint8List> textBytes = Utils.divideUint8List(bitmap, 194);

    debugPrint("Transmitting BMP");
    for (int i = 0; i < textBytes.length; i++) {
      await _sendBmpPacket(dataChunk: textBytes[i], seq: i);
      await Future.delayed(Duration(milliseconds: 100));
    }

    debugPrint("Send end packet");
    await _sendPacketEndPacket();
    await Future.delayed(Duration(milliseconds: 500));

    debugPrint("Sending CRC for bitmap");
    // Over the address and the image only, not the packets: see BmpCrc.
    await _sendCRCPacket(crc: BmpCrc.of(bitmap));
  }

  // Send a notification to the glasses
  Future<void> sendNotification(NCSNotification notification) async {
    // Check if display is enabled in settings
    bool isDisplayEnabled = await _isGlassesDisplayEnabled();
    if (!isDisplayEnabled) {
      debugPrint(
        'Glasses display is disabled in settings. Notification not sent: ${notification.title}',
      );
      return;
    }

    // Cache the last notification
    _lastNotification = notification;

    G1Notification notif = G1Notification(ncsNotification: notification);
    List<Uint8List> notificationChunks = await notif.constructNotification();

    // Routed as a notification: the left temple first, then the right.
    //
    // Analysed in the firmware 1.6.6, the left temple is where a
    // notification enters: it hands it to the right one, which confirms it
    // to both. The left alone is enough and both work; the right alone is
    // not. Both are kept, as this app has always sent them and as works on
    // real glasses, but only the left's write decides success.
    //
    // Left-only routing was once blamed for notifications never showing;
    // the header was missing its notifyId byte at the time too (see
    // docs/PROTOCOL_NOTES.md), and the firmware says the left is enough.
    for (Uint8List chunk in notificationChunks) {
      await sendCommandToGlasses(chunk);
      await Future.delayed(
        Duration(milliseconds: 50),
      ); // Small delay between chunks
    }
  }

  Future<String> _getAppDisplayName(String packageName) async {
    final pm = AndroidPackageManager();
    final name = await pm.getApplicationLabel(packageName: packageName);

    return name ?? packageName;
  }

  void _handleAndroidNotification(ServiceNotificationEvent notification) async {
    debugPrint(
      'Received notification: ${notification.toString()} from ${notification.packageName}',
    );

    // Keep hold of anything answerable, so "reply ..." has a target: the
    // reply action is read now, while the notification is still there.
    unawaited(MessageReplies.singleton.remember(notification));

    // Turn-by-turn directions take a different path: they are rewritten
    // several times a second and must not be treated as ordinary alerts.
    // Read even with the glasses away: a trip that ends meanwhile must end,
    // and one still under way is shown again when they are back.
    if (await NavigationService.singleton.handle(notification)) {
      return;
    }

    // A player's notification is rewritten as the position advances, so it
    // is not an alert either: left on the ordinary path, one song flashes
    // the lens over and over. NowPlayingService announces a track change
    // and swallows the rest — with the glasses away too, or every rewrite
    // would go into the history and push the real notifications out.
    if (await NowPlayingService.singleton.handle(notification)) {
      return;
    }

    final packageName = notification.packageName ?? '';
    if (packageName.isEmpty) {
      debugPrint('Notification has no package name, skipping');
      return;
    }

    try {
      // Everything reaches the glasses unless the user excluded the app.
      final blocklist = Hive.box('notificationBlocklist');
      if (blocklist.get(packageName, defaultValue: false) == true) {
        debugPrint('Notifications from $packageName are excluded, skipping');
        return;
      }
    } catch (e) {
      debugPrint('Could not read the notification blocklist: $e, allowing');
    }

    final appName = await _getAppDisplayName(packageName);

    // The glasses filter on their own allowlist, so an application they
    // have never been told about is discarded on arrival. Telling them at
    // the moment it first appears is what makes the *next* notification
    // from it arrive, rather than leaving it invisible until the ten
    // minute resync.
    if (await NotificationApps.singleton.remember(packageName, appName)) {
      debugPrint('BluetoothManager: first notification from $packageName, '
          'refreshing the glasses allowlist');
      // Awaited: with the list now read by the firmware, a notification sent
      // before its application is on it would be filtered out.
      await sendSetup();
    }

    // Into the history whether or not the glasses are reachable. It used to
    // sit inside the connected branch, which meant the history only recorded
    // what this isolate happened to forward — the app's history screen could
    // sit empty while the glasses recalled notifications happily from the
    // other isolate, and anything arriving while the glasses were in the
    // case was never recorded anywhere. The history's whole purpose is what
    // you missed; what you missed is precisely what arrives disconnected.
    NotificationHistory.singleton.remember(notification, appName);
    // A note slot is a channel this app already knows works; keep it fresh
    // in parallel with the 0x4B send below rather than waiting for the next
    // periodic sync, up to a minute away.
    //
    // Not during a trip. Analysed in the firmware 1.6.6, a notification
    // (screen 4) takes the lens from the navigation screen, which is then
    // closed; the notes are left alone as the official app leaves them.
    // Both catch up at the first sync after the trip, and the history has
    // the notification meanwhile.
    if (NavigationService.singleton.isNavigating) return;
    unawaited(writeNoteSlots());

    if (!isConnected) return;

    // A blank title, not just a falls back to the app's name.
    //
    // notification.title is often genuinely empty — a follow-up message in
    // a conversation already open, a summary line — and an empty header is
    // what every phone's own notification shade fills with the app's name
    // rather than showing nothing. The glasses have no such fallback of
    // their own; sending an empty title field is what an empty pane on the
    // lens looked like.
    final title = notification.title?.trim();
    NCSNotification ncsNotification = NCSNotification(
      msgId: NotificationIds.next(),
      action: 0,
      type: 0,
      appIdentifier: packageName,
      title: (title == null || title.isEmpty) ? appName : title,
      subtitle: '',
      message: notification.content ?? '',
      displayName: appName,
    );

    sendNotification(ncsNotification);
  }

  Future<List<int>?> _sendBmpPacket({
    required Uint8List dataChunk,
    int seq = 0,
  }) async {
    BmpPacket result = BmpPacket(seq: seq, data: dataChunk);

    List<int> bmpCommand = result.build();

    if (seq == 0) {
      // Insert the 4 required bytes
      bmpCommand.insertAll(2, [0x00, 0x1c, 0x00, 0x00]);
    }

    try {
      sendCommandToGlasses(bmpCommand);
      return bmpCommand;
    } catch (e) {
      return null;
    }
  }

  Future<List<int>?> _sendCRCPacket({required List<int> crc}) async {
    CrcPacket result = CrcPacket(data: crc);

    List<int> crcCommand = result.build();

    try {
      await leftGlass!.sendData(crcCommand);
      // wait for a reply to be sent over the crcReplies stream
      //await leftGlass!.replies.stream.firstWhere((d) => d[0] == Commands.CRC);
      debugPrint('CRC reply received from left glass');

      await rightGlass!.sendData(crcCommand);
      //await rightGlass!.replies.stream.firstWhere((d) => d[0] == Commands.CRC);
      debugPrint('CRC reply received from right glass');

      return crcCommand;
    } catch (e) {
      return null;
    }
  }

  Future<bool?> _sendPacketEndPacket() async {
    try {
      await leftGlass!.sendData([0x20, 0x0d, 0x0e]);
      //await leftGlass!.replies.stream.firstWhere((d) => d[0] == 0x20);
      await rightGlass!.sendData([0x20, 0x0d, 0x0e]);
      //await rightGlass!.replies.stream.firstWhere((d) => d[0] == 0x20);
    } catch (e) {
      debugPrint('Error in sendTextPacket: $e');
      return false;
    }
    return null;
  }

  Future<void> sync() async {
    await _sync();
  }

  /// Reads back whether the glasses are worn, in the case, or in silent
  /// mode (`2B`). The glasses report those as changes only and do not send
  /// them again after a reconnection; without this, the app would know
  /// nothing until the next change. Each temple answers for itself; the
  /// right one, read last, has the final word.
  void _readGlassModeSoon() {
    Future.delayed(const Duration(seconds: 3), () async {
      for (final side in [GlassSide.left, GlassSide.right]) {
        if (!isConnected) return;
        final mode = await GlassesSettingsService.singleton.readGlassMode(side);
        debugPrint('Glass mode ($side): $mode');
        if (mode != null) GlassesState.instance.onModeRead(mode);
      }
    });
  }

  /// Fetches the recordings the glasses made while the phone was away. Asked
  /// a few seconds after the pair is up, as the official app does, once the
  /// first burst of setup traffic has gone through.
  void _fetchVoiceNotesSoon() {
    Future.delayed(const Duration(seconds: 3), () {
      if (isConnected) BluetoothReciever().requestVoiceNoteList();
    });
  }

  /// Fills the glasses' four note slots from a single plan.
  ///
  /// This used to write the dashboard's items into slots one upward and then
  /// delete whatever was left over — every sixty seconds, unconditionally.
  /// Quick notes, meanwhile, replayed the wearer's own text on every
  /// reconnection. Each was right on its own and together they destroyed each
  /// other's work on a one minute cycle, which is why a note written by hand
  /// disappeared after a while, or on coming back to the app, seemingly at
  /// random.
  ///
  /// There is one writer now, and one rule: what a person typed outranks
  /// anything generated.
  /// Tells the glasses which applications may show notifications.
  ///
  /// Sent on connection and whenever a new application appears, not only on
  /// the ten minute cycle: a freshly connected pair with a stale or empty
  /// allowlist silently drops everything until the cycle comes round.
  Future<void> sendSetup() async {
    if (!isConnected) return;
    try {
      // Both temples: each keeps its own allowlist, and the left one, which
      // takes notifications in, must have it.
      final setup = await (await G1Setup.generateSetup()).constructSetup();
      for (final command in setup) {
        await sendCommandToGlasses(command);
      }
    } catch (e) {
      debugPrint('BluetoothManager: could not send the allowlist: $e');
    }
  }

  /// Public so that editing or pinning a note reaches the glasses at once
  /// rather than at the next sync, up to a minute later.
  Future<void> writeNoteSlots() => _writeNoteSlots();

  /// Whether the latest notification also takes a note slot.
  ///
  /// Born as the workaround while the 0x4B banner was broken; now that the
  /// banner works it is a preference — some wearers like the last message
  /// staying readable on the dashboard, others want their slots back.
  static const String noteSlotNotificationKey = 'notification_note_slot';

  Future<bool> isNotificationNoteSlotEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(noteSlotNotificationKey) ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<void> setNotificationNoteSlotEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(noteSlotNotificationKey, enabled);
    // Immediately: turning it off should clear the slot, not leave the last
    // notification stranded there until something else rewrites it.
    unawaited(writeNoteSlots());
  }

  /// The most recent notification, shaped for a note slot's name/text split.
  ///
  /// A note is one unchunked packet with single-byte length fields, unlike
  /// the multi-chunk 0x4B notification — so both parts are cut hard rather
  /// than risk a payload the firmware refuses.
  SlotContent? _latestNotificationSlot() {
    final items = NotificationHistory.singleton.items;
    if (items.isEmpty) return null;
    final latest = items.first;

    final body = latest.body.isEmpty
        ? latest.title
        : (latest.title.isEmpty ? latest.body : '${latest.title}\n${latest.body}');
    if (body.isEmpty) return null;

    String cut(String s, int max) =>
        s.length <= max ? s : '${s.substring(0, max - 1)}…';

    return SlotContent(name: cut(latest.app, 20), text: cut(body, 120));
  }

  /// The slot plan as it would be written right now.
  ///
  /// Shared between the actual write and the home screen's lens mirror, so
  /// the preview can never drift from what the glasses are really sent —
  /// they are the same computation, not two opinions of it.
  Future<Map<int, SlotContent?>> noteSlotPlan() async {
    // The cards, the clocks and the hint are written in the lens language,
    // perhaps chosen since in another isolate.
    await LensStrings.load();
    final generated = await glassesDashboard.generateDashboardItems();
    final library = NotesLibrary.singleton;

    // The extra time zones ride along as one generated note, after the
    // dashboard's own items: pinned notes always outrank both.
    final clocks = await WorldClocksService.singleton.slotContent();

    // A few values of the house, in the slot the wearer chose or, failing
    // that, the first one free: it is there to be seen without asking.
    final home = await HomeNoteService.singleton.placement();

    // Whatever arrived last, in a slot — when the wearer wants it there.
    // Below the dashboard's own items since those are curated by the
    // wearer, above the clock since news is more urgent than the time.
    final notification = await isNotificationNoteSlotEnabled()
        ? _latestNotificationSlot()
        : null;

    return NoteSlots.plan(
      userNotes: await library.pinnedSlots(),
      placed: {
        if (home != null && home.slot > 0) home.slot: home.content,
      },
      generated: [
        if (home != null && home.slot == 0) home.content,
        for (final note in generated)
          SlotContent(name: note.name, text: note.text),
        if (notification != null) notification,
        if (clocks != null) clocks,
      ],
      // Replaces the firmware's own "Hold right touchbar to add quicknote"
      // text, and only if a slot is going spare. It used to promise a hold
      // that starts a note and a second hold that saves it: the temple that
      // records quick notes sends the app nothing on a hold (analysed in
      // the firmware 1.6.6), so that toggle could never run. The glasses
      // record while the temple is held; the app fetches and keeps it.
      hint: SlotContent(
        name: 'G1 Extended',
        text: LensText.templeHint.text,
      ),
    );
  }

  /// What each slot was last given: a slot is written only when its
  /// content changed, not every minute (see [NoteSlotCache]).
  final NoteSlotCache _noteSlotCache = NoteSlotCache();

  /// One slot write at a time: the minute sync, a notification, an edited
  /// note and the house note may all ask together, and two plans written
  /// over each other would leave the cache believing the wrong one.
  final FlowGate _noteWrites = FlowGate();

  Future<void> _writeNoteSlots() => _noteWrites.exclusive(() async {
        if (!isConnected) return;

        final plan = await noteSlotPlan();

        for (final slot in _noteSlotCache.changed(plan)) {
          final content = plan[slot];

          final bool ok;
          if (content == null) {
            ok = await sendCommandToGlasses(
              Note(noteNumber: slot, name: 'Empty', text: '')
                  .buildDeleteCommand(),
            );
          } else {
            ok = await sendNote(Note(
              noteNumber: slot,
              name: content.name,
              text: content.text,
              revision: await NotesLibrary.singleton.nextRevision(),
            ));
          }

          if (ok) {
            _noteSlotCache.wrote(slot, content);
          } else {
            _noteSlotCache.failed(slot);
          }
        }
      });

  Future<void> _sync() async {
    if (!isConnected) {
      return;
    }

    // The official app leaves the dashboard and the notes alone while its
    // navigation screen is up: they would be drawn over the directions, or
    // take the screen from them. They catch up at the next minute after.
    if (!NativeNavigation.singleton.isOpen) {
      // Synchronize time and weather with glasses
      try {
        await TimeSync.updateTimeAndWeather();
      } catch (e) {
        debugPrint('Error synchronizing time with glasses: $e');
      }

      await _writeNoteSlots();

      if (_displayOutOfStep) {
        // Rewriting is the only way back into agreement: the app cannot read
        // what is on a lens, so it cannot tell which side is stale.
        debugPrint('BluetoothManager: lenses out of step, rewriting both');
        _displayOutOfStep = false;
        _noteSlotCache.forget();
        await _writeNoteSlots();
      }

      final dash = await dashboardController.updateDashboardCommand();
      for (var command in dash) {
        await sendCommandToGlasses(command);
      }
    }

    // every 10 minutes sync G1Setup
    if (DateTime.now().minute % 10 == 0) await sendSetup();

    await applySilentMode();

    if (isConnected) _setupBatteryMonitoring();
  }

  /// The glasses microphone. Right temple only: see [GlassesMicrophone].
  late final GlassesMicrophone microphone = GlassesMicrophone(
    sendToRight: (command) async =>
        await rightGlass?.sendData(command) ?? false,
  );

  /// Opens or closes the glasses microphone, on the right temple only.
  /// Never throws: a close that cannot be written is only logged.
  Future<void> setMicrophone(bool open) =>
      open ? microphone.open() : microphone.close();

  /// Drops this isolate's links to the glasses and stops their reconnect
  /// loops, leaving the background service alone: what the service's own
  /// isolate does when it is told to stop.
  Future<void> releaseGlasses() => _connectionFlows
      .exclusive(() => _disconnectFromGlassesNow(stopService: false));

  /// Stops the background service and waits until it has let go of its own
  /// links to the glasses. Returns false if it was still running at the end.
  Future<bool> stopBackgroundServiceAndWait() async {
    try {
      return await BluetoothBackgroundService.stopAndWait();
    } catch (e) {
      debugPrint('BluetoothManager: Failed to stop background service: $e');
      return false;
    }
  }

  Future<void> disconnectFromGlasses() {
    // Behind the gate: disconnecting in the middle of another flow's setup
    // is exactly the "device is disconnected" mid-discoverServices crash.
    // The user's intent still wins — it runs as soon as the flow settles,
    // and the end state is disconnected.
    return _connectionFlows.exclusive(_disconnectFromGlassesNow);
  }

  Future<void> _disconnectFromGlassesNow({bool stopService = true}) async {
    debugPrint('Disconnecting from glasses');
    textScreen.reset();

    try {
      await leftGlass?.disconnect();
    } catch (e) {
      debugPrint('Error disconnecting left glass: $e');
    } finally {
      leftGlass = null;
    }

    try {
      await rightGlass?.disconnect();
    } catch (e) {
      debugPrint('Error disconnecting right glass: $e');
    } finally {
      rightGlass = null;
    }

    _notifyConnectionStatusChanged();
    // Stop background service on explicit user-initiated disconnect
    if (stopService) _stopBackgroundService();
  }

  /// See [_isGlassesDisplayEnabled].
  Future<bool> isGlassesDisplayEnabled() => _isGlassesDisplayEnabled();

  /// Whether the user wants content pushed to the glasses display at all.
  /// Stored locally; defaults to enabled.
  ///
  /// Read fresh from disk: the switch is set in the interface isolate, and
  /// the one holding the glasses would otherwise go on putting the old
  /// silent mode back at every sync until it restarts.
  Future<bool> _isGlassesDisplayEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return prefs.getBool('glasses_display_enabled') ?? true;
    } catch (e) {
      debugPrint('Error checking glasses display preference: $e');
      return true;
    }
  }

  /// Turns the glasses display on or off.
  static Future<void> setGlassesDisplayEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('glasses_display_enabled', enabled);
  }

  /// Silent mode as the app wants it now: on while the display is switched
  /// off, except during a trip.
  ///
  /// Analysed in the firmware 1.6.6: while silent mode is on, the glasses
  /// close whatever is shown within a second — the navigation screen and
  /// text alike — and report it with `F5 00`. Directions can only reach a
  /// lens that is not silent, so a trip lifts it until it ends.
  Future<bool> _silentWanted() async =>
      !await _isGlassesDisplayEnabled() &&
      !NavigationService.singleton.isNavigating;

  /// Puts the glasses' silent mode where [_silentWanted] says: at each
  /// sync, and when a trip starts or ends.
  Future<void> applySilentMode() async => setSilentMode(await _silentWanted());

  Future<void> setSilentMode(bool enabled) async {
    if (!isConnected) {
      debugPrint('Cannot set silent mode: glasses not connected');
      return;
    }
    debugPrint('Setting silent mode: $enabled');
    // The glasses send no F5 04 / 05 for a mode the app sets: noted here, so
    // the screen closings it causes are not taken for the wearer's.
    GlassesState.instance.onSilentSet(enabled);
    // The answer, 03 C9, comes whatever the glasses did with it.
    await sendCommandToGlasses(SilentMode.buildSetCommand(enabled));
  }

  Future<void> clearGlassesDisplay() async {
    if (!isConnected) {
      debugPrint('Cannot clear display: glasses not connected');
      return;
    }
    debugPrint('Clearing glasses display');
    // 0x18 closes the text screen. A blank page did not: it was another
    // text, shown empty until the glasses closed it.
    await sendCommandToGlasses(ClearScreen.buildCommand());
  }

  /// Updates weather data on the glasses
  Future<void> updateWeather() async {
    if (!isConnected) {
      debugPrint('Cannot update weather: glasses not connected');
      return;
    }

    try {
      await TimeSync.updateTimeAndWeather();
      debugPrint('Weather updated successfully');
    } catch (e) {
      debugPrint('Error updating weather: $e');
    }
  }

  /// Gets current weather information
  Future<String> getCurrentWeatherInfo() async {
    try {
      final weatherService = OpenMeteoWeatherService();
      final weatherData = await weatherService.getCurrentWeather();

      if (weatherData != null) {
        return '${weatherData.latitude.toStringAsFixed(2)}, ${weatherData.longitude.toStringAsFixed(2)}: ${weatherData.description}, ${weatherData.temperature.round()}°C';
      } else {
        return 'No weather data available';
      }
    } catch (e) {
      debugPrint('Error getting weather info: $e');
      return 'Error fetching weather data';
    }
  }

  /// Request battery information from both glasses
  Future<void> requestBatteryInfo() async {
    if (!isConnected) {
      debugPrint('Cannot request battery: glasses not connected');
      return;
    }

    debugPrint('Requesting battery info from both glasses');

    // Request from left glass
    if (leftGlass?.isConnected == true) {
      await leftGlass!.requestBatteryInfo();
    }

    // Request from right glass
    if (rightGlass?.isConnected == true) {
      await rightGlass!.requestBatteryInfo();
    }
  }

  /// Attaches the battery callbacks and makes sure the poll is running.
  ///
  /// Safe to call as often as you like, and it is called on every
  /// connection. It used to be guarded by whether a timer field was null,
  /// which is what made the battery reading die for good: the timer cancelled
  /// itself when the glasses were momentarily unreachable without clearing
  /// the field, so the guard then said monitoring was already running while
  /// nothing was, and the callbacks stayed detached for the rest of the
  /// session. The level read once at first pairing and never again.
  void _setupBatteryMonitoring() {
    // Set up battery response callbacks for both glasses
    if (leftGlass != null) {
      leftGlass!.onBatteryResponse = (batteryInfo) {
        _updateBatteryStatus(batteryInfo);
      };
    }

    if (rightGlass != null) {
      rightGlass!.onBatteryResponse = (batteryInfo) {
        _updateBatteryStatus(batteryInfo);
      };
    }

    // The periodic poll lives in _batteryTimer, started once at initialise
    // and never cancelled. There used to be a second timer here that stopped
    // itself whenever the glasses were briefly unreachable — see
    // _stopBatteryMonitoring for what that cost.
    _startBatteryTimer();

    // Request initial battery info immediately, then retry a few times to ensure we get it
    _requestBatteryInfoWithRetry();
  }

  /// Request battery info with automatic retries for faster initial display
  Future<void> _requestBatteryInfoWithRetry() async {
    // Request immediately
    requestBatteryInfo();

    // Retry every 2 seconds for the first 10 seconds to get battery info quickly
    for (int i = 0; i < 5; i++) {
      await Future.delayed(const Duration(seconds: 2));
      if (isConnected) {
        requestBatteryInfo();
      } else {
        break;
      }
    }
  }

  /// Update internal battery status and broadcast changes
  void _updateBatteryStatus(G1BatteryInfo batteryInfo) {
    debugPrint('Updating battery status: ${batteryInfo.toString()}');

    final now = DateTime.now();
    if (batteryInfo.side == GlassSide.left) {
      _batteryStatus = _batteryStatus.copyWith(
        leftBattery: batteryInfo,
        lastUpdated: now,
      );
    } else {
      _batteryStatus = _batteryStatus.copyWith(
        rightBattery: batteryInfo,
        lastUpdated: now,
      );
    }

    // Broadcast the updated status
    _batteryStatusController.add(_batteryStatus);
    WidgetPanel.schedule();
  }

  /// Called when the link drops.
  ///
  /// Deliberately does almost nothing. It used to detach both battery
  /// callbacks, on the reasoning that a disconnected pair has no battery to
  /// report — but a callback on a disconnected glass simply never fires,
  /// while a detached one stays detached, and reattaching depended on a guard
  /// that a self-cancelling timer had already broken.
  ///
  /// The poll skips its work when disconnected rather than stopping, so there
  /// is nothing here to restart and nothing to get wrong.
  void _stopBatteryMonitoring() {
    _batteryUpdateTimer?.cancel();
    _batteryUpdateTimer = null;
  }
}
