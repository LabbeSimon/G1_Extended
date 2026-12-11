import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/services/navigation_log.dart';

void main() {
  test('a redacted report keeps what was read and sent, not where to', () async {
    final log = NavigationLog.inMemory()
      ..notification(
        package: 'com.google.android.apps.maps',
        title: '200 m',
        content: 'Tournez à droite vers Rue de la République',
        ongoing: true,
        verdict: 'guidance',
        icon: 3,
        distance: '200 m',
        road: 'Rue de la République',
      )
      ..frame('small map',
          side: GlassSide.right, packets: 26, answer: 'taken', attempt: 1)
      ..state('maps taken', 'attempt 1');

    final redacted = (await log.report())['entries'] as List;
    final notification = redacted.first as Map;
    for (final field in NavigationLog.placeFields) {
      expect(notification.containsKey(field), isFalse, reason: field);
    }
    expect(notification['verdict'], 'guidance');
    expect(notification['icon'], 3);
    expect(notification['distance'], '200 m');
    expect(redacted[1], containsPair('kind', 'small map'));
    expect(redacted[1], containsPair('side', 'R'));
    expect(redacted[1], containsPair('packets', 26));
    expect(redacted[2], containsPair('what', 'maps taken'));

    final full = (await log.report(redacted: false))['entries'] as List;
    expect((full.first as Map)['road'], 'Rue de la République');
    expect((full.first as Map)['title'], '200 m');
  });

  test('notification texts are cut short', () {
    final long = 'x' * 200;
    expect(NavigationLog.cut(long)!.runes.length, NavigationLog.maxText + 1);
    expect(NavigationLog.cut('  Rue X  '), 'Rue X');
    expect(NavigationLog.cut(null), isNull);
  });

  test('heartbeats are counted, and listed only when they say something', () {
    final log = NavigationLog.inMemory();
    for (var i = 0; i < NavigationLog.beatsPerLine - 1; i++) {
      log.beat(answered: true);
    }
    expect(log.entries, isEmpty);
    log.beat(answered: false);
    expect(log.entries.single,
        allOf(containsPair('sent', NavigationLog.beatsPerLine),
            containsPair('answered', NavigationLog.beatsPerLine - 1),
            containsPair('answer', 'no answer')));
    log.beat(answered: true, alive: false);
    expect(log.entries.last, containsPair('answer', 'screen gone'));
  });

  test('only the last entries are kept', () {
    final log = NavigationLog.inMemory();
    for (var i = 0; i < NavigationLog.capacity + 10; i++) {
      log.state('open', '$i');
    }
    expect(log.entries, hasLength(NavigationLog.capacity));
    expect(log.entries.first['detail'], '10');
  });
}
