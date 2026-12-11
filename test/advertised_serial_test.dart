import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/services/bluetooth_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const leftId = 'AA:BB:CC:DD:EE:01';

  /// The left temple's advertisement, as flutter_blue_plus reports it.
  AdvertisementData advertisement(String serial) {
    final raw = [0x02, ...serial.codeUnits];
    final block = [...raw, ...List.filled(20 - raw.length, 0)];
    return AdvertisementData(
      advName: '',
      txPowerLevel: null,
      appearance: null,
      connectable: true,
      manufacturerData: {block[0] | (block[1] << 8): block.sublist(2)},
      serviceData: const {},
      serviceUuids: const [],
    );
  }

  setUp(() {
    // The manager's constructor touches these channels.
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channel in const [
      MethodChannel('x-slayer/notifications_channel'),
      MethodChannel('flutter_blue_plus/methods'),
    ]) {
      messenger.setMockMethodCallHandler(channel, (call) async => false);
    }
  });

  test('the saved temple\'s serial is kept', () async {
    SharedPreferences.setMockInitialValues({'left': leftId});
    expect(
      await BluetoothManager.singleton
          .rememberSavedTempleAdvertisement(leftId, advertisement('S100L')),
      isTrue,
    );
    expect((await BluetoothManager.singleton.advertisedSerials()).left,
        'S100L');
  });

  test('a temple forgotten during the scan is not written back', () async {
    // Unpairing cleared the addresses while the scan was still listening.
    SharedPreferences.setMockInitialValues({});
    expect(
      await BluetoothManager.singleton
          .rememberSavedTempleAdvertisement(leftId, advertisement('S100L')),
      isFalse,
    );
    final serials = await BluetoothManager.singleton.advertisedSerials();
    expect(serials.left, isNull);
    expect(serials.right, isNull);
  });
}
