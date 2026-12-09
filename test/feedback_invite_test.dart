import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/services/feedback_invite.dart';

void main() {
  final start = DateTime(2026, 12, 1, 9);

  group('isDue', () {
    test('needs both enough days of use and enough time', () {
      bool due(int days, Duration age) => FeedbackInvite.isDue(
            firstOpen: start,
            distinctDays: days,
            now: start.add(age),
            done: false,
          );

      expect(due(5, const Duration(days: 7)), isTrue);
      expect(due(4, const Duration(days: 30)), isFalse);
      expect(due(10, const Duration(days: 6)), isFalse);
    });

    test('never once done', () {
      expect(
        FeedbackInvite.isDue(
          firstOpen: start,
          distinctDays: 50,
          now: start.add(const Duration(days: 100)),
          done: true,
        ),
        isFalse,
      );
    });
  });

  group('recordOpen', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('counts distinct days, not openings', () async {
      // Ten openings on the first day are still one day.
      for (var i = 0; i < 10; i++) {
        expect(
            await FeedbackInvite.recordOpen(
                now: start.add(Duration(minutes: i))),
            isFalse);
      }
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getInt('feedback_invite_days'), 1);
    });

    test('offers once after five days over a week, then never', () async {
      final days = [0, 1, 3, 5, 8];
      final answers = <bool>[];
      for (final d in days) {
        answers.add(
            await FeedbackInvite.recordOpen(now: start.add(Duration(days: d))));
      }
      expect(answers, [false, false, false, false, true]);

      // The card marks it done as soon as it shows.
      await FeedbackInvite.markDone();
      expect(
          await FeedbackInvite.recordOpen(
              now: start.add(const Duration(days: 9))),
          isFalse);
      expect(
          await FeedbackInvite.recordOpen(
              now: start.add(const Duration(days: 400))),
          isFalse);
    });

    test('done before it was due: it never appears', () async {
      await FeedbackInvite.markDone();
      for (var d = 0; d < 30; d++) {
        expect(
            await FeedbackInvite.recordOpen(now: start.add(Duration(days: d))),
            isFalse);
      }
      expect(await FeedbackInvite.isDone(), isTrue);
    });
  });
}
