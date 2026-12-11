import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/services/experimental_features.dart';
import 'package:g1_extended/services/navigation_service.dart';
import 'package:g1_extended/services/now_playing_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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
