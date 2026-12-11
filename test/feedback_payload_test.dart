import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/models/feedback.dart';

void main() {
  const id = '1b4e28ba-2fa1-41d2-883f-0016d3cca427';
  final now = DateTime.utc(2026, 12, 9, 21, 30, 5, 123);

  group('validation', () {
    test('a message is required, blank does not count', () {
      expect(FeedbackPayload.messageError(''), isNotNull);
      expect(FeedbackPayload.messageError('   \n '), isNotNull);
      expect(FeedbackPayload.messageError('Bigger font please'), isNull);
    });

    test('the message is capped in characters, not bytes', () {
      expect(FeedbackPayload.messageError('é' * 2000), isNull);
      expect(FeedbackPayload.messageError('x' * 2001), isNotNull);
    });

    test('the length counts code points, as the server does', () {
      // A flag is two code points: 1000 of them are 2000, the limit.
      final flags = '\u{1F1EB}\u{1F1F7}' * 1000;
      expect(FeedbackPayload.messageLength(flags), 2000);
      expect(FeedbackPayload.messageError(flags), isNull);
      expect(FeedbackPayload.messageError('$flags!'), isNotNull);
      expect(FeedbackPayload.messageLength('  hi \u0007 '), 2);
    });

    test('e-mail is optional but must look like one', () {
      expect(FeedbackPayload.emailError(''), isNull);
      expect(FeedbackPayload.emailError('  '), isNull);
      expect(FeedbackPayload.emailError('someone@example.org'), isNull);
      expect(FeedbackPayload.emailError('first.last+g1@mail.co.uk'), isNull);
      expect(FeedbackPayload.emailError('not an address'), isNotNull);
      expect(FeedbackPayload.emailError('a@b'), isNotNull);
      expect(FeedbackPayload.emailError('a@b.c\nBcc: x@y.z'), isNotNull);
      expect(FeedbackPayload.emailError('${'a' * 250}@b.co'), isNotNull);
    });

    test('e-mail agrees with the server (PHP FILTER_VALIDATE_EMAIL)', () {
      // Each verdict as given by PHP 8's filter_var on the server.
      final verdicts = <String, bool>{
        'someone@example.org': true,
        'a@1.fr': true,
        '${'a' * 64}@example.org': true,
        '${'a' * 65}@example.org': false,
        'a@${'b' * 63}.fr': true,
        'a@${'b' * 64}.fr': false,
        'a@b.123': false,
        'a@b.0c': false,
        'a@b.c0': true,
        'a@b.xn--p1ai': true,
        'a@b--c.fr': true,
        'a@-b.fr': false,
        'a@b-.fr': false,
        'a@b.fr-': false,
        'a..b@c.fr': false,
        '.a@b.fr': false,
        'a.@b.fr': false,
        'A@B.FR': true,
      };
      verdicts.forEach((address, accepted) {
        expect(FeedbackPayload.emailError(address) == null, accepted,
            reason: address);
      });
    });

    test('rating is 1 to 5 or nothing', () {
      expect(FeedbackPayload.ratingError(null), isNull);
      expect(FeedbackPayload.ratingError(1), isNull);
      expect(FeedbackPayload.ratingError(5), isNull);
      expect(FeedbackPayload.ratingError(0), isNotNull);
      expect(FeedbackPayload.ratingError(6), isNotNull);
    });

    test('characters the server refuses are taken out, not refused', () {
      final payload = FeedbackPayload.fromForm(
        id: id,
        type: FeedbackType.bug,
        message: 'a\r\nb\tc \x1b[2J\x07\r\u009b \u202Egpj.exe\u2066\u2028 '
            '👨\u200D👩\u200D👧',
        tech: const FeedbackTechInfo(firmware: 'V 1.4.5\nV 1.4.6\x00\u202E'),
        now: now,
      );
      final json = payload.toJson();
      expect(json['message'], 'a\nb\tc [2J gpj.exe 👨\u200D👩\u200D👧');
      expect(json['tech'], {'firmware': 'V 1.4.5 V 1.4.6'});
      expect(FeedbackPayload.messageError('\x1b\u202E \x07'), isNotNull);
    });

    test('a message queued by an older version is cleaned when sent', () {
      final old = FeedbackPayload(
        id: id,
        type: FeedbackType.opinion,
        message: 'ok\u202E\x1b',
        createdAt: now,
      );
      expect(old.toJson()['message'], 'ok');
    });

    test('fromForm refuses what the checks refuse', () {
      expect(
        () => FeedbackPayload.fromForm(
            id: id, type: FeedbackType.bug, message: ' '),
        throwsArgumentError,
      );
      expect(
        () => FeedbackPayload.fromForm(
            id: id, type: FeedbackType.bug, message: 'hi', email: 'nope'),
        throwsArgumentError,
      );
    });
  });

  group('payload', () {
    test('only what was typed: optional fields are left out', () {
      final payload = FeedbackPayload.fromForm(
        id: id,
        type: FeedbackType.feature,
        message: '  Show the date on the lens \r\n please ',
        now: now,
      );

      expect(payload.toJson(), {
        'schema': 1,
        'id': id,
        'type': 'feature',
        'message': 'Show the date on the lens \n please',
        'createdAt': '2026-12-09T21:30:05.000Z',
      });
    });

    test('rating, e-mail and technical details when given', () {
      final payload = FeedbackPayload.fromForm(
        id: id,
        type: FeedbackType.opinion,
        message: 'Love it',
        rating: 4,
        email: ' me@example.org ',
        tech: const FeedbackTechInfo(
            app: '1.2.4 (45)', android: 'Android 14 (SDK 34)'),
        now: now,
      );
      final json = payload.toJson();

      expect(json['type'], 'opinion');
      expect(json['rating'], 4);
      expect(json['email'], 'me@example.org');
      expect(json['tech'],
          {'app': '1.2.4 (45)', 'android': 'Android 14 (SDK 34)'});
    });

    test('technical details with nothing in them are not sent', () {
      final payload = FeedbackPayload.fromForm(
        id: id,
        type: FeedbackType.bug,
        message: 'Crash',
        tech: const FeedbackTechInfo(),
      );
      expect(payload.toJson().containsKey('tech'), isFalse);
    });

    test('technical fields are clipped to 64 characters', () {
      final tech = FeedbackTechInfo(firmware: 'v' * 100).toJson();
      expect(tech['firmware']!.length, FeedbackTechInfo.maxFieldLength);
    });

    test('nothing identifying sneaks in', () {
      final json = FeedbackPayload.fromForm(
        id: id,
        type: FeedbackType.bug,
        message: 'x',
        tech: const FeedbackTechInfo(
            app: 'a', android: 'b', firmware: 'c'),
      ).toJson();
      expect(json.keys.toSet(),
          {'schema', 'id', 'type', 'message', 'tech', 'createdAt'});
      expect((json['tech'] as Map).keys.toSet(),
          {'app', 'android', 'firmware'});
    });

    test('a full message stays under the server limit with its proof', () {
      // Three-byte characters, the worst a normal script produces.
      final payload = FeedbackPayload.fromForm(
        id: id,
        type: FeedbackType.feature,
        message: '漢' * FeedbackPayload.maxMessageLength,
        email: '${'a' * 60}@example.org',
        rating: 5,
        tech: FeedbackTechInfo(
            app: 'a' * 64, android: 'b' * 64, firmware: 'c' * 64),
      );
      final body = payload.encodeWithProof(
        challenge: '1.${'0' * 32}.1796852828.24.${'f' * 64}',
        nonce: 9007199254740991,
      );
      expect(utf8.encode(body).length, lessThanOrEqualTo(8192));
    });

    test('the proof travels in the body but not in the stored payload', () {
      final payload = FeedbackPayload.fromForm(
          id: id, type: FeedbackType.bug, message: 'x', now: now);
      final body = jsonDecode(
              payload.encodeWithProof(challenge: 'c', nonce: 42))
          as Map<String, dynamic>;
      expect(body['challenge'], 'c');
      expect(body['nonce'], 42);
      expect(body.containsKey('website'), isFalse);
      expect(payload.toJson().containsKey('nonce'), isFalse);
    });

    test('survives a round trip through the outbox', () {
      final original = FeedbackPayload.fromForm(
        id: id,
        type: FeedbackType.bug,
        message: 'Lens goes blank',
        rating: 2,
        email: 'me@example.org',
        tech: const FeedbackTechInfo(firmware: 'V 1.4.5'),
        now: now,
      );
      final copy = FeedbackPayload.fromJson(
          jsonDecode(jsonEncode(original.toJson())) as Map<String, dynamic>);
      expect(copy.toJson(), original.toJson());
    });
  });
}
