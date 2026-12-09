import 'dart:async';

/// What the wearer answered.
enum YesNoAnswer { yes, no }

/// How the answer was given.
enum YesNoSource { voice, head, temple }

class YesNoResult {
  const YesNoResult(this.answer, this.source);

  final YesNoAnswer answer;
  final YesNoSource source;

  bool get isYes => answer == YesNoAnswer.yes;
}

/// Asks the wearer a closed question and waits for a yes or a no, given by
/// voice ("oui" / "non"), by the head (nod / shake) or by the temples.
///
/// This is the contract the assistant relies on. Whoever implements the
/// listening keeps this surface: [ask] shows [question] on the lens, listens
/// on every channel at once, and completes with the first clear answer, or
/// null on timeout, cancel or lost connection.
class YesNoService {
  YesNoService._();
  static final YesNoService instance = YesNoService._();

  /// Null until an answer channel is wired in.
  Future<YesNoResult?> ask(
    String question, {
    Duration timeout = const Duration(seconds: 15),
  }) async =>
      null;

  /// Stops a pending [ask], which then completes with null.
  void cancel() {}
}
