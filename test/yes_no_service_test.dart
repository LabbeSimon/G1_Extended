import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/services/yes_no_service.dart';

void main() {
  final service = YesNoService.instance;
  final defaultSilent = service.silentMode;

  tearDown(() => service.silentMode = defaultSilent);

  Matcher refused(YesNoRefusal reason) => throwsA(
      isA<YesNoNotAsked>().having((e) => e.reason, 'reason', reason));

  test('in silent mode nothing is shown: the glasses would close it', () {
    var checked = false;
    service.silentMode = () async {
      checked = true;
      return true;
    };
    expect(service.ask('Lights off?'), refused(YesNoRefusal.silentMode));
    expect(checked, isTrue);
    expect(service.isAsking, isFalse);
  });

  test('a question too long is refused before anything else', () {
    var checked = false;
    service.silentMode = () async {
      checked = true;
      return false;
    };
    expect(service.ask('word ' * 60), refused(YesNoRefusal.tooLong));
    expect(checked, isFalse);
  });
}
