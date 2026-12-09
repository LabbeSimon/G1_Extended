import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// A puzzle from the feedback server.
class PowChallenge {
  const PowChallenge({
    required this.challenge,
    required this.difficulty,
    required this.expires,
  });

  /// Opaque, signed by the server: 16 random bytes, an expiry, the
  /// difficulty. Nothing in it relates to this phone or its user.
  final String challenge;

  /// Leading zero bits the hash must start with.
  final int difficulty;

  /// Seconds since the epoch.
  final int expires;

  /// Null if the server's answer is not a usable puzzle.
  static PowChallenge? tryParse(Object? json) {
    if (json is! Map) return null;
    final challenge = json['challenge'];
    final difficulty = json['difficulty'];
    final expires = json['expires'];
    if (challenge is! String || challenge.isEmpty || challenge.length > 200) {
      return null;
    }
    if (difficulty is! int || expires is! int) return null;
    return PowChallenge(
      challenge: challenge,
      difficulty: difficulty,
      expires: expires,
    );
  }
}

/// Disposable work: find a number such that SHA-256(challenge + number)
/// starts with enough zero bits.
///
/// It exists only to make sending in bulk expensive for a robot. The input
/// is the server's random challenge and a counter; the output is that
/// counter. No device detail and no user data goes in, so nothing can be
/// learned from the result except that a second or so of work was done.
abstract final class ProofOfWork {
  /// Beyond this the phone would grind for minutes: treat it as a server
  /// misconfiguration and try again later rather than drain the battery.
  static const int maxDifficulty = 24;

  /// Leading zero bits of [digest].
  static int leadingZeroBits(List<int> digest) {
    var bits = 0;
    for (final byte in digest) {
      if (byte == 0) {
        bits += 8;
        continue;
      }
      var b = byte;
      while (b & 0x80 == 0) {
        bits++;
        b <<= 1;
      }
      break;
    }
    return bits;
  }

  /// Whether [nonce] solves [challenge] at [difficulty].
  static bool verify(String challenge, int nonce, int difficulty) =>
      leadingZeroBits(
              sha256.convert(utf8.encode('$challenge$nonce')).bytes) >=
          difficulty;

  /// The smallest nonce that solves the puzzle. Synchronous and CPU-bound:
  /// call [solveInBackground] from the interface.
  static int solve(String challenge, int difficulty) {
    if (difficulty < 0 || difficulty > maxDifficulty) {
      throw ArgumentError.value(difficulty, 'difficulty');
    }
    // One buffer, the challenge once, the counter's digits rewritten in
    // place: no string building inside the loop.
    final prefix = utf8.encode(challenge);
    final buffer = Uint8List(prefix.length + 20)..setRange(0, prefix.length, prefix);
    final digits = Uint8List(20);

    for (var nonce = 0;; nonce++) {
      var n = nonce;
      var count = 0;
      do {
        digits[count++] = 0x30 + n % 10;
        n ~/= 10;
      } while (n > 0);
      for (var i = 0; i < count; i++) {
        buffer[prefix.length + i] = digits[count - 1 - i];
      }
      final digest = sha256
          .convert(Uint8List.sublistView(buffer, 0, prefix.length + count))
          .bytes;
      if (leadingZeroBits(digest) >= difficulty) return nonce;
    }
  }

  /// [solve] on another isolate, so the interface keeps drawing.
  static Future<int> solveInBackground(String challenge, int difficulty) =>
      Isolate.run(() => solve(challenge, difficulty));
}
