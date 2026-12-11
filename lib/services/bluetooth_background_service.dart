import 'dart:async';
import 'package:g1_extended/main.dart';
import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/services/bluetooth_manager.dart';
import 'package:g1_extended/services/lens_text_width.dart';
import 'package:g1_extended/services/update_service.dart';
import 'package:g1_extended/services/speedometer_service.dart';
import 'package:g1_extended/services/bluetooth_reciever.dart';
import 'package:g1_extended/services/wake_word_keeper.dart';
import 'package:g1_extended/utils/battery_optimization_helper.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

class BluetoothBackgroundService {
  // A new id on purpose.
  //
  // Android ignores changes to an existing channel's importance — the user
  // owns it once it has been created. The old channel was IMPORTANCE_MAX,
  // so every existing install would have kept a service notification that
  // behaves like an urgent alert no matter what this code says. Creating a
  // different channel and deleting the old one is the only way to change it.
  static const String _channelId = 'glasses_connection';
  static const String _retiredChannelId = 'bluetooth_background_service';

  /// The last line posted, so an unchanged status is not re-posted.
  static String? _lastNotificationStatus;
  static const int _notificationId = 999;

  static Timer? _heartbeatTimer;
  static Timer? _connectionMonitorTimer;
  static BluetoothManager? _bluetoothManager;
  static BluetoothReciever? _bluetoothReceiver;
  static bool _isRunning = false;

  /// Initialize and start the background service
  static Future<void> initialize() async {
    try {
      final service = FlutterBackgroundService();

      // Create notification channel for Android
      try {
        final flutterLocalNotificationsPlugin =
            FlutterLocalNotificationsPlugin();
        // Low, not max.
        //
        // The previous value was chosen "for better background processing",
        // which it does not affect: what keeps the process alive is the
        // foreground service type, not the channel's importance. All the
        // importance decided was how loudly a permanent, unremarkable status
        // line announced itself — at max it sat at the top of the shade and
        // reappeared there every time it was refreshed.
        const AndroidNotificationChannel channel = AndroidNotificationChannel(
          _channelId,
          'Glasses connection',
          description: 'The ongoing notification Android requires while the '
              'app keeps your glasses connected.',
          importance: Importance.low,
          playSound: false,
          enableVibration: false,
          showBadge: false,
        );

        await flutterLocalNotificationsPlugin
            .resolvePlatformSpecificImplementation<
                    AndroidFlutterLocalNotificationsPlugin>()
            ?.deleteNotificationChannel(_retiredChannelId);

        await flutterLocalNotificationsPlugin
            .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin>()
            ?.createNotificationChannel(channel);
      } catch (e) {
        // Handle notification initialization errors (e.g., in test environment)
        debugPrint(
            'BluetoothBackgroundService: Failed to initialize notifications: $e');
        if (kDebugMode) {
          // In debug/test mode, this is acceptable
          debugPrint(
              'BluetoothBackgroundService: Continuing without notifications in test environment');
        } else {
          rethrow;
        }
      }

      await service.configure(
        androidConfiguration: AndroidConfiguration(
          onStart: _onStart,
          autoStart: false,
          isForegroundMode: true,
          notificationChannelId: _channelId,
          initialNotificationTitle: 'G1 Extended',
          initialNotificationContent: 'Connected to glasses',
          foregroundServiceNotificationId: _notificationId,
          autoStartOnBoot: false,
        ),
        iosConfiguration: IosConfiguration(
          autoStart: false,
          onForeground: _onStart,
          onBackground: _onIosBackground,
        ),
      );
    } catch (e) {
      // Handle platform-specific errors (e.g., when running tests)
      debugPrint(
          'BluetoothBackgroundService: Platform not supported or in test environment: $e');
      if (kDebugMode) {
        // In debug/test mode, this is acceptable
        debugPrint(
            'BluetoothBackgroundService: Service initialization skipped in test environment');
        return;
      } else {
        rethrow;
      }
    }
  }

  /// Show or update the connection notification immediately
  static Future<void> showConnectionNotification({
    bool isConnected = true,
    bool leftConnected = false,
    bool rightConnected = false,
  }) async {
    try {
      final flutterLocalNotificationsPlugin = FlutterLocalNotificationsPlugin();

      String status;
      if (isConnected) {
        status = 'Connected to glasses';
      } else if (leftConnected || rightConnected) {
        status =
            'Partially connected (${leftConnected ? 'L' : ''}${rightConnected ? 'R' : ''})';
      } else {
        status = 'Disconnected - trying to reconnect...';
      }

      await flutterLocalNotificationsPlugin.show(
        _notificationId,
        'G1 Extended',
        status,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _channelId,
            'G1 Extended',
            icon: 'app_logo',
            ongoing: true,
            importance: Importance.low,
            priority: Priority.low,
            category: AndroidNotificationCategory.service,
            onlyAlertOnce: true,
            showWhen: false,
            usesChronometer: false,
            playSound: false,
            enableVibration: false,
            autoCancel: false,
            setAsGroupSummary: false,
          ),
        ),
      );
      debugPrint(
          'BluetoothBackgroundService: Connection notification shown - $status');
    } catch (e) {
      debugPrint(
          'BluetoothBackgroundService: Failed to show connection notification: $e');
    }
  }

  /// Start the background service
  static Future<void> start() async {
    try {
      // Check if already running to prevent multiple instances
      if (await isRunning()) {
        debugPrint(
            'BluetoothBackgroundService: Service already running, ignoring start request');
        return;
      }

      final service = FlutterBackgroundService();
      await service.startService();
    } catch (e) {
      // Handle platform-specific errors (e.g., when running tests)
      debugPrint('BluetoothBackgroundService: Failed to start service: $e');
      if (kDebugMode) {
        // In debug/test mode, this is acceptable
        debugPrint(
            'BluetoothBackgroundService: Service start skipped in test environment');
        return;
      } else {
        rethrow;
      }
    }
  }

  /// Stop the background service
  static Future<void> stop() async {
    try {
      final service = FlutterBackgroundService();
      service.invoke("stop");
      _heartbeatTimer?.cancel();
      _isRunning = false;
    } catch (e) {
      // Handle platform-specific errors (e.g., when running tests)
      debugPrint('BluetoothBackgroundService: Failed to stop service: $e');
      if (kDebugMode) {
        // In debug/test mode, this is acceptable
        debugPrint(
            'BluetoothBackgroundService: Service stop skipped in test environment');
        _heartbeatTimer?.cancel();
        _isRunning = false;
        return;
      } else {
        rethrow;
      }
    }
  }

  /// Stops the service and waits, up to [within], until it is gone.
  ///
  /// Its isolate holds a link of its own to the glasses, with its own
  /// reconnect loop; the stop handler lets go of both before the service
  /// ends. Returns true once the service no longer runs.
  static Future<bool> stopAndWait({
    Duration within = const Duration(seconds: 4),
  }) async {
    if (!await isRunning()) return true;
    await stop();
    final deadline = DateTime.now().add(within);
    while (DateTime.now().isBefore(deadline)) {
      if (!await isRunning()) return true;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    debugPrint('BluetoothBackgroundService: still running after $within');
    return false;
  }

  /// Check if the service is running
  static Future<bool> isRunning() async {
    try {
      final service = FlutterBackgroundService();
      return await service.isRunning();
    } catch (e) {
      // Handle platform-specific errors (e.g., when running tests)
      debugPrint(
          'BluetoothBackgroundService: Failed to check service status: $e');
      if (kDebugMode) {
        // In debug/test mode, return false as a safe default
        debugPrint(
            'BluetoothBackgroundService: Returning false for service status in test environment');
        return false;
      } else {
        rethrow;
      }
    }
  }

  @pragma('vm:entry-point')
  static Future<void> _onStart(ServiceInstance service) async {
    debugPrint('BluetoothBackgroundService: Starting background service');

    // Prevent multiple instances
    if (_isRunning) {
      debugPrint(
          'BluetoothBackgroundService: Service already running, ignoring start');
      return;
    }

    _isRunning = true;

    // Says so when an update exists, without waiting to be opened. The
    // banner is only seen from inside the app; this service runs anyway,
    // checks a few times a day, and posts one ordinary notification whose
    // tap opens the app — the banner does the rest. Same id every time, so
    // a second check updates rather than stacks.
    Timer.periodic(const Duration(hours: 6), (_) async {
      try {
        final update = await UpdateService.singleton.check();
        if (update == null) return;
        await FlutterLocalNotificationsPlugin().show(
          43,
          'G1 Extended ${update.version}',
          'Une mise à jour est prête — ouvrez l\'application pour '
              'l\'installer en un geste.',
          const NotificationDetails(
            android: AndroidNotificationDetails(
              'updates',
              'Updates',
              channelDescription:
                  'Says when a new version is ready to install.',
              importance: Importance.defaultImportance,
              priority: Priority.defaultPriority,
              playSound: false,
            ),
          ),
        );
      } catch (e) {
        debugPrint('BluetoothBackgroundService: update check failed: $e');
      }
    });

    // Storage first, and in this isolate specifically.
    //
    // Hive is per-isolate: this one had none, so every read and write it
    // attempted failed silently behind a catch — the notification blocklist
    // came back empty here, and a note dictated from the temple, which this
    // isolate is the one to receive, had nowhere to go.
    try {
      await initHiveForThisIsolate();
    } catch (e) {
      debugPrint('BluetoothBackgroundService: storage unavailable: $e');
    }
    // This isolate lays out what the glasses show, the assistant's answers
    // and questions included: it needs the width the wearer chose.
    try {
      await LensTextWidth.load();
    } catch (e) {
      debugPrint('BluetoothBackgroundService: no lens width: $e');
    }
    // And the language of what the app itself writes on the lens, read
    // again wherever the lens is about to be written to.
    await LensStrings.load();

    // Initialize Bluetooth Manager and Receiver with error handling
    try {
      _bluetoothManager = BluetoothManager.singleton;
      await _bluetoothManager!.initialize();

      // Initialize Bluetooth Receiver to handle voice commands
      _bluetoothReceiver = BluetoothReciever.singleton;

      // Try to reconnect to previously connected glasses
      await _bluetoothManager!.attemptReconnectFromStorage();

      // Set external heartbeat management to prevent duplicate heartbeats
      _bluetoothManager!.setExternalHeartbeatManaged(true);
    } catch (e) {
      debugPrint(
          'BluetoothBackgroundService: Failed to initialize or reconnect: $e');
      _isRunning = false;
      service.stopSelf();
      return;
    }

    // Start heartbeat timer - send every 28 seconds as per protocol
    _startHeartbeatTimer();

    // Start connection monitoring timer - check every 60 seconds
    _startConnectionMonitorTimer();

    // The wake word, here rather than in the interface: this isolate holds
    // the glasses and goes on with the app closed. It listens only while
    // the microphone service the interface started is up, and only with
    // the glasses connected (and worn, if so chosen).
    unawaited(WakeWordKeeper.singleton.start());

    // Commands arriving from the home screen widget.
    //
    // The tap itself ran on a throwaway isolate that could do no more than
    // write a preference and pass word here. This isolate holds the actual
    // BluetoothManager, so this is where the request becomes an action —
    // and it is re-broadcast afterwards so the interface isolate, if alive,
    // follows the same change instead of discovering it at its next resume.
    service.on('widgetCommand').listen((event) async {
      final action = event?['action'];
      debugPrint('BluetoothBackgroundService: widget asked for $action');

      switch (action) {
        case 'speed':
          await SpeedometerService.singleton.syncWithPreference();
        case 'reconnect':
          _bluetoothManager?.hurryReconnect();
          await _bluetoothManager?.attemptReconnectFromStorage();
      }

      service.invoke('widgetCommandApplied', {'action': action});
    });

    // Listen for service stop
    service.on('stop').listen((event) async {
      debugPrint('BluetoothBackgroundService: Received stop command');
      await WakeWordKeeper.singleton.stop();
      await handleStop(
        release: () async => _bluetoothManager?.releaseGlasses(),
        stopSelf: service.stopSelf,
      );
    });

    // Update notification every 60 seconds to show connection status
    Timer.periodic(const Duration(seconds: 60), (timer) async {
      if (!_isRunning) {
        timer.cancel();
        return;
      }

      try {
        await _updateNotification(service);
      } catch (e) {
        debugPrint(
            'BluetoothBackgroundService: Error updating notification: $e');
      }
    });

    debugPrint(
        'BluetoothBackgroundService: Background service started successfully');
  }

  @pragma('vm:entry-point')
  static Future<bool> _onIosBackground(ServiceInstance service) async {
    debugPrint('BluetoothBackgroundService: iOS background mode');
    return true;
  }

  static void _startHeartbeatTimer() {
    _heartbeatTimer?.cancel();

    // Every 15 seconds: analysed in the firmware 1.6.6, a temple on a link
    // marked Android hangs up after thirty seconds without any frame from
    // the phone, and any frame starts that clock again (see
    // Glass.sendHeartbeat). LinkLog records every drop with how long the
    // temple had gone without a write.
    _heartbeatTimer =
        Timer.periodic(const Duration(seconds: 15), (timer) async {
      if (!_isRunning || _bluetoothManager == null) {
        timer.cancel();
        return;
      }

      try {
        await _sendHeartbeat();
      } catch (e) {
        // Deliberately not reconnecting from here.
        //
        // A failing heartbeat means the link is already down, and the link
        // going down is what Glass listens for — its own reconnect loop is
        // running by the time this fires. Starting another from here meant
        // that while the glasses were away, this fired every fifteen seconds
        // and each failure kicked off a third attempt alongside the loop and
        // the monitor below.
        debugPrint('BluetoothBackgroundService: Heartbeat failed: $e');
      }
    });
  }

  static Future<void> _sendHeartbeat() async {
    try {
      if (_bluetoothManager?.leftGlass?.isConnected == true) {
        await _bluetoothManager!.leftGlass!.sendHeartbeat();
      }

      if (_bluetoothManager?.rightGlass?.isConnected == true) {
        await _bluetoothManager!.rightGlass!.sendHeartbeat();
      }

      debugPrint('BluetoothBackgroundService: Heartbeat sent');
    } catch (e) {
      debugPrint('BluetoothBackgroundService: Error sending heartbeat: $e');
    }
  }

  static Future<void> _attemptReconnect() async {
    debugPrint('BluetoothBackgroundService: Attempting to reconnect...');

    try {
      if (_bluetoothManager == null) {
        _bluetoothManager = BluetoothManager.singleton;
        await _bluetoothManager!.initialize();
      }

      await _bluetoothManager!.attemptReconnectFromStorage();

      // Re-enable external heartbeat management
      _bluetoothManager!.setExternalHeartbeatManaged(true);
    } catch (e) {
      debugPrint('BluetoothBackgroundService: Reconnection failed: $e');
    }
  }

  /// A safety net, not the mechanism.
  ///
  /// Reconnection belongs to Glass, which is told the moment the link drops.
  /// This exists only for the case that leaves no event behind — the whole
  /// stack having been torn down under us — so it runs slowly and stands
  /// aside whenever a reconnect is already in progress.
  ///
  /// It used to run every fifteen seconds and reconnect unconditionally, so
  /// with the glasses away it competed with the reconnect loop and with the
  /// heartbeat's own retry: three attempts on the radio, roughly six hundred
  /// wake-ups an hour between them, none aware of the others.
  static const Duration _monitorInterval = Duration(minutes: 2);

  static void _startConnectionMonitorTimer() {
    _connectionMonitorTimer?.cancel();

    _connectionMonitorTimer = Timer.periodic(_monitorInterval, (timer) async {
      if (!_isRunning || _bluetoothManager == null) {
        timer.cancel();
        return;
      }

      try {
        final manager = _bluetoothManager!;
        if (manager.isConnected || manager.isReconnecting) return;

        debugPrint(
            'BluetoothBackgroundService: down with no reconnect running, '
            'starting one');
        await _attemptReconnect();
      } catch (e) {
        debugPrint('BluetoothBackgroundService: Connection monitor error: $e');
      }
    });
  }

  static Future<void> _updateNotification(ServiceInstance service) async {
    try {
      if (service is AndroidServiceInstance) {
        if (await service.isForegroundService()) {
          final isConnected = _bluetoothManager?.isConnected ?? false;
          final leftConnected =
              _bluetoothManager?.leftGlass?.isConnected ?? false;
          final rightConnected =
              _bluetoothManager?.rightGlass?.isConnected ?? false;

          String status;
          if (isConnected) {
            status = 'Connected to glasses';
          } else if (leftConnected || rightConnected) {
            status =
                'Partially connected (${leftConnected ? 'L' : ''}${rightConnected ? 'R' : ''})';
          } else {
            status = 'Disconnected - trying to reconnect...';
          }

          // Nothing to say, nothing to post.
          //
          // This ran every sixty seconds regardless, so the same unchanged
          // line was rewritten a thousand times a day, each rewrite moving it
          // back to the top of the shade.
          if (status == _lastNotificationStatus) return;
          _lastNotificationStatus = status;

          final flutterLocalNotificationsPlugin =
              FlutterLocalNotificationsPlugin();
          await flutterLocalNotificationsPlugin.show(
            _notificationId,
            'G1 Extended',
            status,
            const NotificationDetails(
              android: AndroidNotificationDetails(
                _channelId,
                'G1 Extended',
                icon: 'app_logo',
                ongoing: true,
                importance: Importance.low,
                priority: Priority.low,
                category: AndroidNotificationCategory.service,
                onlyAlertOnce: true,
                // No timestamp. It is re-posted whenever the status changes,
                // and a visible time turning back to "now" is what made a
                // permanent notification look like a new one each time.
                showWhen: false,
                usesChronometer: false,
                playSound: false,
                enableVibration: false,
                // Add these for better background service persistence
                autoCancel: false,
                setAsGroupSummary: false,
              ),
            ),
          );
        }
      }
    } catch (e) {
      debugPrint(
          'BluetoothBackgroundService: Error in _updateNotification: $e');
    }
  }

  /// Ends the service: timers first, then this isolate's own links to the
  /// glasses, then the service itself.
  ///
  /// The links used to be left to the engine's teardown. Until then the
  /// temples' reconnect loops kept running here, two seconds after a drop,
  /// with this isolate's copy of the saved addresses: glasses just unpaired
  /// from the interface could be reconnected from here. Letting go is given
  /// [within]; the service stops after that whatever happened.
  @visibleForTesting
  static Future<void> handleStop({
    required Future<void> Function() release,
    required void Function() stopSelf,
    Duration within = const Duration(seconds: 2),
  }) async {
    _stopService();
    try {
      await release().timeout(within);
    } catch (e) {
      debugPrint('BluetoothBackgroundService: could not release glasses: $e');
    }
    stopSelf();
  }

  static void _stopService() {
    debugPrint('BluetoothBackgroundService: Stopping service');
    _isRunning = false;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _connectionMonitorTimer?.cancel();
    _connectionMonitorTimer = null;

    // Re-enable internal heartbeat management
    if (_bluetoothManager != null) {
      _bluetoothManager!.setExternalHeartbeatManaged(false);
    }

    // Clean up Bluetooth receiver
    _bluetoothReceiver?.dispose();
    _bluetoothReceiver = null;
  }

  /// Request battery optimization exemption for better background performance
  static Future<void> requestBatteryOptimizationExemption() async {
    // This will help the app stay active in the background
    try {
      final isDisabled =
          await BatteryOptimizationHelper.isBatteryOptimizationDisabled();
      if (!isDisabled) {
        debugPrint(
            'BluetoothBackgroundService: Battery optimization is enabled, performance may be limited');
        debugPrint(
            'BluetoothBackgroundService: ${BatteryOptimizationHelper.getBatteryOptimizationExplanation()}');
      } else {
        debugPrint(
            'BluetoothBackgroundService: Battery optimization is disabled, good for background performance');
      }
    } catch (e) {
      debugPrint(
          'BluetoothBackgroundService: Error checking battery optimization: $e');
    }
  }
}
