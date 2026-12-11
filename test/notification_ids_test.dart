import 'package:flutter_test/flutter_test.dart';
import 'package:g1_extended/models/g1/notification.dart';

/// The glasses read msg_id as an integer saturated at 2^31 - 1, and drop a
/// notification whose id they already hold (analysed in firmware 1.6.6).
void main() {
  test('ids fit 31 bits and never repeat, even within one second', () {
    final at = DateTime(2026, 12, 11, 10);
    final ids = [for (var i = 0; i < 50; i++) NotificationIds.next(now: at)];
    expect(ids.toSet(), hasLength(50));
    for (final id in ids) {
      expect(id, greaterThan(0));
      expect(id, lessThanOrEqualTo(NotificationIds.max));
    }
  });

  test('a notification carries one of them in its JSON', () {
    final id = NotificationIds.next();
    final json = NCSNotification(
      msgId: id,
      appIdentifier: 'a',
      title: 't',
      subtitle: '',
      message: 'm',
      displayName: 'A',
    ).toJson();
    expect(json['msg_id'], id);
    expect(id, lessThan(1 << 31));
  });
}
