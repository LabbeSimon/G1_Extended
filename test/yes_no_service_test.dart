import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/services/yes_no_service.dart';

void main() {
  final service = YesNoService.instance;
  final defaultSilent = service.silentMode;

  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() => service.silentMode = defaultSilent);

  Matcher refused(YesNoRefusal reason) => throwsA(
      isA<YesNoNotAsked>().having((e) => e.reason, 'reason', reason));

  test('in silent mode nothing is shown: the glasses would close it',
      () async {
    var checked = false;
    service.silentMode = () async {
      checked = true;
      return true;
    };
    await expectLater(
        service.ask('Lights off?'), refused(YesNoRefusal.silentMode));
    expect(checked, isTrue);
    expect(service.isAsking, isFalse);
  });

  test('a question too long is refused before anything else', () async {
    var checked = false;
    service.silentMode = () async {
      checked = true;
      return false;
    };
    await expectLater(
        service.ask('word ' * 60), refused(YesNoRefusal.tooLong));
    expect(checked, isFalse);
  });

  test('a question the lens cannot draw is not replaced, it is refused',
      () async {
    service.silentMode = () async => false;
    await expectLater(service.ask('Позвонить Ивану?'),
        refused(YesNoRefusal.notDisplayable));
  });

  test('the width chosen elsewhere is read before the question is laid out',
      () async {
    service.silentMode = () async => true;
    // Four lines at forty, far more at twenty.
    final question = 'word ' * 30;
    await expectLater(service.ask(question), refused(YesNoRefusal.silentMode));

    // Set by the screens, in another isolate: only storage changed here.
    SharedPreferences.setMockInitialValues({'lens_chars_per_line': 20});
    await expectLater(service.ask(question), refused(YesNoRefusal.tooLong));
  });
}
