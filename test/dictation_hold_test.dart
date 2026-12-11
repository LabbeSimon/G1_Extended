import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/services/bluetooth_reciever.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    // The receiver reaches for the Bluetooth manager, whose constructor
    // touches these channels.
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channel in const [
      MethodChannel('x-slayer/notifications_channel'),
      MethodChannel('flutter_blue_plus/methods'),
      MethodChannel('plugin.csdcorp.com/speech_to_text'),
    ]) {
      messenger.setMockMethodCallHandler(channel, (call) async => false);
    }
  });

  test('a hold does not take the microphone from a running session',
      () async {
    final receiver = BluetoothReciever.singleton;
    final collector = receiver.voiceCollector..isRecording = true;
    addTearDown(() {
      collector.isRecording = false;
      collector.reset();
    });
    for (var seq = 200; seq < 210; seq++) {
      await collector.addChunk(seq, [seq]);
    }

    // Left hold: F5 17.
    receiver.handleEvenAICommand(GlassSide.left, 23);
    await pumpEventQueue();

    expect(collector.isRecording, isTrue);
    expect(await collector.getBufferedDataSnapshot(),
        [for (var seq = 200; seq < 210; seq++) seq]);

    // The stream carries on where it was, not from a renumbered start.
    await collector.addChunk(210, [210]);
    final packets = await collector.takePackets();
    expect(packets.last.index, 210);
  });
}
