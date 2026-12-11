import 'dart:convert';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/utils/lens_font.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// What the wearer answered.
enum YesNoAnswer { yes, no }

/// How the answer was given.
enum YesNoSource { voice, head, temple }

class YesNoResult {
  const YesNoResult(this.answer, this.source);

  final YesNoAnswer answer;
  final YesNoSource source;

  bool get isYes => answer == YesNoAnswer.yes;

  @override
  bool operator ==(Object other) =>
      other is YesNoResult && other.answer == answer && other.source == source;

  @override
  int get hashCode => Object.hash(answer, source);

  @override
  String toString() => '${answer.name} (${source.name})';
}

/// Why a question was never put to the wearer.
enum YesNoRefusal {
  /// The question does not fit on the lens whole, beside how to answer it.
  tooLong(
      'The question does not fit on the glasses: nothing was shown or '
      'confirmed.'),

  /// The question is in a script the lens cannot draw (Arabic, Hebrew…).
  /// Shown, it would have been replaced by "The glasses cannot show…", and
  /// a yes to that sentence went back as the answer to the real question.
  notDisplayable(
      'The glasses cannot show this question\'s script: nothing was shown '
      'or confirmed.'),

  /// Silent mode is on. Analysed in the firmware 1.6.6, the glasses then
  /// close whatever is shown within a second (F5 00) and stop reading the
  /// head: a question would vanish before it could be read. Nor is it
  /// spoken through the phone instead: silent mode is the wearer asking
  /// for nothing to interrupt them, and a question read aloud would.
  silentMode(
      'The glasses are in silent mode: the question was not shown, nothing '
      'was confirmed.'),

  /// The wearer asked something else since: a question for the older
  /// request would land over the newer one and take its answers.
  superseded(
      'A newer question replaced this one: nothing was shown or '
      'confirmed.');

  const YesNoRefusal(this.explanation);

  /// Said to whoever asked: the assistant, or the person testing.
  final String explanation;

  /// The same, for the lens, in the wearer's language.
  String get lensText => switch (this) {
        YesNoRefusal.tooLong => LensText.questionTooLong.text,
        YesNoRefusal.notDisplayable => LensText.questionNotDisplayable.text,
        YesNoRefusal.silentMode => LensText.questionSilentMode.text,
        YesNoRefusal.superseded => LensText.questionSuperseded.text,
      };
}

/// Thrown by an ask that showed nothing and listened to nothing.
///
/// Not a null answer: "no answer" means the wearer saw the question and
/// let it go, and the caller may treat the two differently — a question
/// that was never seen must never be taken as confirmed, nor left waiting
/// for a reply by voice.
class YesNoNotAsked implements Exception {
  const YesNoNotAsked(this.reason);

  final YesNoRefusal reason;

  @override
  String toString() => 'YesNoNotAsked(${reason.name})';
}

/// The words that count as an answer, in the two languages the speech
/// models cover.
///
/// Deliberately a short, closed list. "D'accord" or "okay" read as a yes in
/// isolation, but "pas d'accord" does not, and a list that has to reason
/// about negation is a list that will one day say yes for someone who said
/// no. A question that only takes oui or non is one the wearer can answer
/// without wondering whether they were understood.
abstract final class YesNoWords {
  static const Set<String> yes = {
    'oui', 'ouais', 'ouai', 'ouaip', //
    'yes', 'yeah', 'yep', 'yup',
  };

  static const Set<String> no = {
    'non', 'nan', //
    'no', 'nope', 'nah',
  };

  /// The closed grammar handed to Vosk.
  ///
  /// Both languages at once: Vosk skips, with a warning, any phrase its
  /// model's lexicon lacks, so the French model simply ignores "yeah" and the
  /// English one "ouais", and nobody has to keep the list in step with the
  /// installed language. "[unk]" is what lets everything else be heard as
  /// nothing — without it, a closed grammar forces every cough onto one of
  /// these words, and a cough would answer the question.
  static List<String> get grammar => [...yes, ...no, '[unk]'];

  /// Below this, a word Vosk reports is treated as not heard.
  ///
  /// A grammar of a dozen words makes Vosk generous: anything vaguely
  /// vowel-shaped comes back as one of them, and the per-word confidence is
  /// the only thing that tells a real "non" from a sigh. The wake word uses
  /// 0.75 for the same reason; a yes/no is answered while looking at the
  /// question, so the speech is deliberate and a slightly lower bar still
  /// rejects the noise.
  static const double minConfidence = 0.7;

  /// The answer [text] gives, or null when it gives none or both.
  ///
  /// "Oui oui" is a yes. "Oui… enfin non" names both and is no answer at
  /// all: guessing which half was meant is how a question gets the wrong
  /// reply, and asking again costs the wearer a second.
  static YesNoAnswer? parse(String text) => _decide(_tokens(text));

  /// The answer in a Vosk result, counting only the words it was sure of.
  ///
  /// Reads the per-word confidences when the recogniser reported them
  /// (setWords), and falls back on the plain text otherwise.
  static YesNoAnswer? parseVosk(
    String json, {
    double minConfidence = YesNoWords.minConfidence,
  }) {
    final Object? decoded;
    try {
      decoded = jsonDecode(json);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;

    final words = decoded['result'];
    if (words is List) {
      final sure = <String>[];
      for (final entry in words) {
        if (entry is! Map) continue;
        final word = entry['word'];
        final conf = entry['conf'];
        if (word is! String) continue;
        if (conf is num && conf < minConfidence) continue;
        sure.addAll(_tokens(word));
      }
      return _decide(sure);
    }

    final text = decoded['text'];
    return text is String ? parse(text) : null;
  }

  static YesNoAnswer? _decide(Iterable<String> tokens) {
    var saidYes = false;
    var saidNo = false;
    for (final token in tokens) {
      if (yes.contains(token)) saidYes = true;
      if (no.contains(token)) saidNo = true;
    }
    if (saidYes == saidNo) return null;
    return saidYes ? YesNoAnswer.yes : YesNoAnswer.no;
  }

  /// Lower case, punctuation gone. "[unk]" becomes "unk", which is in
  /// neither list.
  static Iterable<String> _tokens(String text) => text
      .toLowerCase()
      .split(RegExp(r"[^a-zà-ÿ]+"))
      .where((token) => token.isNotEmpty);
}

/// Picks one answer when several channels speak.
///
/// The first clear answer wins, with one exception: the head. Its "yes" is
/// inferred from two threshold crossings rather than given on purpose, and
/// the same movement — chin up, then down — is how a good part of the
/// Mediterranean says no. So a head answer is held for [headHold] before it
/// counts, and anything said or tapped in that time replaces it. Voice and
/// temples are explicit and count at once; between those two, the first
/// one in decides.
class YesNoArbiter {
  YesNoArbiter({this.headHold = defaultHeadHold});

  /// How long a head answer waits for a contradiction.
  ///
  /// A word spoken at the same moment as the nod reaches the arbiter late:
  /// Vosk only finalises after about half a second of trailing silence, and
  /// the glasses audio is fed to it in 300 ms batches. A second covers both
  /// and is still short enough that answering with the head does not feel
  /// ignored.
  static const Duration defaultHeadHold = Duration(seconds: 1);

  final Duration headHold;

  /// Explicit beats inferred. Temple and voice share a rank on purpose: both
  /// are deliberate, and between two deliberate answers the earlier one is
  /// what the wearer meant first.
  static int rank(YesNoSource source) => switch (source) {
        YesNoSource.temple => 2,
        YesNoSource.voice => 2,
        YesNoSource.head => 1,
      };

  Duration holdFor(YesNoSource source) =>
      source == YesNoSource.head ? headHold : Duration.zero;

  YesNoResult? _pending;
  DateTime? _deadline;
  YesNoResult? _decided;

  /// The answer, once there is one.
  YesNoResult? get decided => _decided;

  /// When a held answer becomes final, if one is held.
  DateTime? get deadline => _deadline;

  /// Takes an answer from a channel. Returns the decision if this settles
  /// it, null if it is held (see [deadline]) or ignored.
  YesNoResult? offer(YesNoResult result, DateTime now) {
    if (_decided != null) return null;

    final pending = _pending;
    if (pending != null && rank(result.source) <= rank(pending.source)) {
      // Something at least as explicit is already waiting; a second head
      // answer does not restart the clock, or a wearer nodding twice would
      // push their own answer away.
      return null;
    }

    final hold = holdFor(result.source);
    if (hold == Duration.zero) return _decide(result);

    _pending = result;
    _deadline = now.add(hold);
    return null;
  }

  /// Settles a held answer whose time has come.
  YesNoResult? poll(DateTime now) {
    final pending = _pending;
    final deadline = _deadline;
    if (_decided != null || pending == null || deadline == null) return null;
    if (now.isBefore(deadline)) return null;
    return _decide(pending);
  }

  YesNoResult _decide(YesNoResult result) {
    _decided = result;
    _pending = null;
    _deadline = null;
    return result;
  }
}

/// What a touchpad event means while a question is up.
enum TempleOutcome {
  /// Single tap on the right temple.
  yes,

  /// Single tap on the left temple.
  no,

  /// F5 00: the glasses closed whatever was on the lens. A double tap, but
  /// not only — analysed in the firmware 1.6.6, also silent mode (once a
  /// second), the glasses taken off or put away, overheating, a low
  /// battery, the end of their Even AI screen. Whatever the cause, the
  /// question is gone and the honest answer is none: never a "no", and
  /// never read as the wearer's decision.
  closed,

  /// A hold, kept away from the dictation it would otherwise start.
  swallow,

  /// Not ours; the receiver handles it as usual.
  pass,
}

/// Maps touchpad events to answers, during a question and only then.
///
/// Single taps are the one gesture free to take. The question is a text
/// page the app sent (`4E`, status 0x30 then 0x40), and analysed in the
/// firmware 1.6.6, on such a page the touched temple reports a single tap
/// (F5 01) and the glasses do nothing else with it — the teleprompter takes
/// them the same way. With status 0x70 or 0x71 the taps would stop coming,
/// so the question must not be sent that way. The question is laid out on
/// a single page, so there is no page to turn either.
///
/// Holds are left alone, on purpose. While a text page is up the firmware
/// refuses the hold that opens Even AI and sends no F5 17; on the other
/// temple a hold records its own quick note. Making a hold mean "no" would
/// promise a gesture that never comes. They are only swallowed, in case a
/// hold that began just before the question reports its release during it.
abstract final class YesNoTemple {
  /// F5 00, which is a closed screen rather than a double tap: see
  /// [TempleOutcome.closed].
  static const int screenClosed = 0x00;
  static const int singleTap = 0x01;
  static const int holdStart = 0x17;
  static const int holdEnd = 0x18;

  static TempleOutcome interpret({
    required bool right,
    required int subcommand,
  }) =>
      switch (subcommand) {
        singleTap => right ? TempleOutcome.yes : TempleOutcome.no,
        screenClosed => TempleOutcome.closed,
        holdStart || holdEnd => TempleOutcome.swallow,
        _ => TempleOutcome.pass,
      };
}

/// The question as it goes on the lens: one page, the question first, then
/// how to answer it.
///
/// One page because a second page is sent five seconds after the first, and
/// because a page turn is a tap — the very gesture that answers.
abstract final class YesNoPrompt {
  /// A question this short keeps two hint lines, one for yes and one for
  /// no, with a blank line between them and it when there is room.
  static const int roomyQuestionLines = LensLayout.linesPerScreen - 2;

  /// Lines a question may take at most: one screen less the single hint
  /// line.
  static const int maxQuestionLines = LensLayout.linesPerScreen - 1;

  /// Whether [question] goes on the lens whole. [layout] cuts one that does
  /// not, and a cut question must never be asked: the part cut is the part
  /// that says what a yes would do.
  static bool fitsWhole(String question, {required int width}) {
    final flat = question.replaceAll(RegExp(r'\s+'), ' ').trim();
    return flat.isNotEmpty &&
        LensLayout.fits(flat, width: width, maxLines: maxQuestionLines);
  }

  /// The text for the lens, line breaks included. The sender centres it.
  static String layout(
    String question, {
    required int width,
    bool voice = true,
    bool head = true,
    bool headShake = false,
    bool temple = true,
  }) {
    final flat = question.replaceAll(RegExp(r'\s+'), ' ').trim();
    final roomy = LensLayout.fits(flat, width: width, maxLines: roomyQuestionLines);

    // The assistant may use four lines (WearerQuestions.questionLines); the
    // hints then share one.
    final hints = roomy
        ? hintLines(
            width: width,
            voice: voice,
            head: head,
            headShake: headShake,
            temple: temple,
          )
        : [
            hintLine(
              width: width,
              voice: voice,
              head: head,
              headShake: headShake,
              temple: temple,
            ),
          ];
    final asked = LensLayout.wrap(
      LensLayout.fit(
        flat,
        width: width,
        maxLines: LensLayout.linesPerScreen - hints.length,
      ),
      width,
    );

    return [
      ...asked,
      if (asked.length + hints.length < LensLayout.linesPerScreen) '',
      ...hints,
    ].join('\n');
  }

  /// "Yes: say it · tap R · nod up" / "No: say it · tap L", shortened until
  /// it fits, and limited to the channels actually listening: a hint that
  /// promises a gesture nobody is watching for is worse than none.
  ///
  /// "Nod up", not "nod": the hint is drawn before it is known whether the
  /// glasses answer `#p`. When they do, any nod counts; when they do not,
  /// the head is only seen crossing the head-up angle, and an ordinary nod,
  /// chin down first, may never reach it. "Nod up" works either way. A
  /// shake is only promised when a head source that can see one is
  /// registered.
  static List<String> hintLines({
    required int width,
    bool voice = true,
    bool head = true,
    bool headShake = false,
    bool temple = true,
  }) {
    List<String> build(String say, bool tap, String sep) {
      final yes = [
        if (voice) say,
        if (temple)
          (tap ? LensText.hintTapRight : LensText.hintRight).text,
        if (head) LensText.hintNodUp.text,
      ];
      final no = [
        if (voice) say,
        if (temple) (tap ? LensText.hintTapLeft : LensText.hintLeft).text,
        if (headShake) LensText.hintShake.text,
      ];
      return [
        if (yes.isNotEmpty) LensText.hintYes.fill({'how': yes.join(sep)}),
        if (no.isNotEmpty) LensText.hintNo.fill({'how': no.join(sep)}),
      ];
    }

    final sayIt = LensText.hintSayIt.text;
    final say = LensText.hintSay.text;
    return _firstThatFits(width, [
      build(sayIt, true, ' · '),
      build(say, true, '/'),
      build(say, false, '/'),
    ]);
  }

  /// The same, on one line, under a question that needs four.
  static String hintLine({
    required int width,
    bool voice = true,
    bool head = true,
    bool headShake = false,
    bool temple = true,
  }) {
    final sayYesNo = LensText.hintSayYesNo.text;
    final templeYesNo = LensText.hintTempleYesNo.text;
    String build({required bool withHead}) => [
          if (voice) sayYesNo,
          if (temple) templeYesNo,
          if (withHead && head) LensText.hintNodUp.text,
          if (withHead && headShake) LensText.hintShake.text,
        ].join(' · ');

    return _firstThatFits(width, [
      [build(withHead: true)],
      [build(withHead: false)],
      [if (temple) templeYesNo else sayYesNo],
    ]).single;
  }

  static List<String> _firstThatFits(
      int width, List<List<String>> candidates) {
    for (final candidate in candidates) {
      if (candidate.every((line) => LensFont.fits(line, width))) {
        return candidate;
      }
    }
    return candidates.last;
  }
}
