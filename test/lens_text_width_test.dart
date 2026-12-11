import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/utils/lens_layout.dart';
import 'package:g1_extended/services/lens_text_width.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('falls back to what the code ships with', () async {
    expect(await LensTextWidth.load(), LensLayout.textWidth);
  });

  test('remembers a width across a restart', () async {
    await LensTextWidth.set(440);
    expect(LensTextWidth.current, 440);

    // A fresh start reads it back rather than reverting to the default.
    SharedPreferences.setMockInitialValues({'lens_text_width_px': 440});
    expect(await LensTextWidth.load(), 440);
  });

  test('a corrupted preference is ignored, not obeyed', () async {
    // A count of characters from before the switch to pixels is not read.
    SharedPreferences.setMockInitialValues({'lens_chars_per_line': 40});
    expect(await LensTextWidth.load(), LensLayout.textWidth);

    SharedPreferences.setMockInitialValues({'lens_text_width_px': 3});
    expect(await LensTextWidth.load(), LensLayout.textWidth);

    SharedPreferences.setMockInitialValues({'lens_text_width_px': 5000});
    expect(await LensTextWidth.load(), LensLayout.textWidth);
  });

  test('refuses to store a width nobody could read', () async {
    expect(() => LensTextWidth.set(40), throwsArgumentError);
    expect(() => LensTextWidth.set(1000), throwsArgumentError);
  });

  test('resetting comes back to the shipped width', () async {
    await LensTextWidth.set(408);
    await LensTextWidth.reset();

    expect(LensTextWidth.current, LensLayout.textWidth);
  });

  test('the candidates end at the firmware box, 472 pixels', () {
    expect(LensTextWidth.candidates, [408, 440, 472]);
  });
}
