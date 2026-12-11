import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/services/experimental_features.dart';
import 'package:g1_extended/services/navigation_service.dart';
import 'package:g1_extended/services/now_playing_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Reaching the services builds the Bluetooth manager, which starts the
  // notification listener and the Bluetooth plugin: neither exists here.
  setUpAll(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channel in const [
      MethodChannel('x-slayer/notifications_channel'),
      MethodChannel('flutter_blue_plus/methods'),
    ]) {
      messenger.setMockMethodCallHandler(channel, (call) async => false);
    }
  });

  test('off by default: no directions and no music card', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await ExperimentalFeatures.isEnabled(), isFalse);
    expect(await NavigationService.singleton.isEnabled(), isFalse);
    expect(await NowPlayingService.singleton.isEnabled(), isFalse);
  });

  test('turned on, each feature follows its own switch again', () async {
    SharedPreferences.setMockInitialValues({'now_playing_enabled': false});
    await ExperimentalFeatures.setEnabled(true);
    expect(await NavigationService.singleton.isEnabled(), isTrue);
    expect(await NowPlayingService.singleton.isEnabled(), isFalse);
  });
}
