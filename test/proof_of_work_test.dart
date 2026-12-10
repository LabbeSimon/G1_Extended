import 'package:flutter_test/flutter_test.dart';

import 'package:g1_extended/services/proof_of_work.dart';

void main() {
  // Same shape as the server's challenges; the expected nonces were found
  // independently (Python hashlib), and PHP's hash('sha256') agrees on the
  // digests, so the phone and server count the same work.
  const challenge = '1.00112233445566778899aabbccddeeff.1796852828.12.'
      'abababababababababababababababababababababababababababababababab';

  group('leadingZeroBits', () {
    test('counts whole and partial bytes', () {
      expect(ProofOfWork.leadingZeroBits([0x80]), 0);
      expect(ProofOfWork.leadingZeroBits([0x01]), 7);
      expect(ProofOfWork.leadingZeroBits([0x00, 0x00, 0x10]), 19);
      expect(ProofOfWork.leadingZeroBits([0x00, 0xFF]), 8);
      expect(ProofOfWork.leadingZeroBits(List.filled(32, 0)), 256);
    });
  });

  group('solve', () {
    test('finds the smallest nonce, matching the reference', () {
      expect(ProofOfWork.solve(challenge, 8), 140);
      expect(ProofOfWork.solve(challenge, 12), 4996);
    });

    test('the answer verifies, and a neighbour does not', () {
      final nonce = ProofOfWork.solve(challenge, 12);
      expect(ProofOfWork.verify(challenge, nonce, 12), isTrue);
      expect(ProofOfWork.verify(challenge, nonce - 1, 12), isFalse);
    });

    test('difficulty zero is solved by the first nonce', () {
      expect(ProofOfWork.solve('anything', 0), 0);
    });

    test('refuses a difficulty that would grind for minutes', () {
      expect(() => ProofOfWork.solve(challenge, ProofOfWork.maxDifficulty + 1),
          throwsArgumentError);
    });

    test('runs on a background isolate', () async {
      expect(await ProofOfWork.solveInBackground(challenge, 8), 140);
    });

    test('the nonce depends on the challenge alone', () {
      // Nothing else goes in: same puzzle, same answer, on any phone.
      expect(ProofOfWork.solve(challenge, 10),
          ProofOfWork.solve(challenge, 10));
    });
  });

  group('PowChallenge.tryParse', () {
    test('reads the server answer', () {
      final c = PowChallenge.tryParse(
          {'challenge': challenge, 'difficulty': 17, 'expires': 1796852828});
      expect(c?.difficulty, 17);
      expect(c?.challenge, challenge);
    });

    test('rejects anything else', () {
      expect(PowChallenge.tryParse(null), isNull);
      expect(PowChallenge.tryParse({'challenge': challenge}), isNull);
      expect(
          PowChallenge.tryParse(
              {'challenge': '', 'difficulty': 17, 'expires': 1}),
          isNull);
      expect(
          PowChallenge.tryParse(
              {'challenge': challenge, 'difficulty': '17', 'expires': 1}),
          isNull);
    });
  });
}
