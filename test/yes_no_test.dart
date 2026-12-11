import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/models/g1/glasses_settings.dart';
import 'package:g1_extended/models/g1/state_event.dart';
import 'package:g1_extended/models/yes_no.dart';
import 'package:g1_extended/services/glasses_event_log.dart';
import 'package:g1_extended/services/head_gestures.dart';
import 'package:g1_extended/services/head_up_angle_lease.dart';
import 'package:g1_extended/services/yes_no_session.dart';
import 'package:g1_extended/utils/lens_font.dart';
import 'package:g1_extended/utils/lens_layout.dart';

void main() {
  group('Words that answer', () {
    test('French and English yes', () {
      for (final said in ['oui', 'Ouais', 'yes', 'Yeah!', 'Oui.', 'oui oui']) {
        expect(YesNoWords.parse(said), YesNoAnswer.yes, reason: said);
      }
    });

    test('French and English no', () {
      for (final said in ['non', 'Nan', 'no', 'Non merci', 'NO!']) {
        expect(YesNoWords.parse(said), YesNoAnswer.no, reason: said);
      }
    });

    test('both, or neither, is no answer', () {
      expect(YesNoWords.parse('oui enfin non'), isNull);
      expect(YesNoWords.parse('peut-être'), isNull);
      expect(YesNoWords.parse('I do not know'), isNull);
      expect(YesNoWords.parse(''), isNull);
      // Containing the letters is not saying the word.
      expect(YesNoWords.parse('nonante'), isNull);
      expect(YesNoWords.parse('yesterday'), isNull);
    });

    test('the Vosk grammar holds every word plus the noise class', () {
      expect(YesNoWords.grammar, containsAll(['oui', 'non', 'yes', 'no']));
      expect(YesNoWords.grammar.last, '[unk]');
    });

    test('a confident Vosk word counts, a shaky one does not', () {
      expect(
        YesNoWords.parseVosk(
            '{"result":[{"conf":0.95,"word":"oui"}],"text":"oui"}'),
        YesNoAnswer.yes,
      );
      expect(
        YesNoWords.parseVosk(
            '{"result":[{"conf":0.40,"word":"non"}],"text":"non"}'),
        isNull,
      );
    });

    test('the noise class is ignored beside a real word', () {
      expect(
        YesNoWords.parseVosk('{"result":['
            '{"conf":1.0,"word":"[unk]"},{"conf":0.9,"word":"non"}],'
            '"text":"[unk] non"}'),
        YesNoAnswer.no,
      );
    });

    test('without word details the text is read', () {
      expect(YesNoWords.parseVosk('{"text":"ouais"}'), YesNoAnswer.yes);
      expect(YesNoWords.parseVosk('{"text":""}'), isNull);
      expect(YesNoWords.parseVosk('not json'), isNull);
    });
  });

  group('Nod from the head-up threshold', () {
    final t0 = DateTime(2026, 12, 9, 12);
    DateTime at(int ms) => t0.add(Duration(milliseconds: ms));

    test('up then down within a second is a nod', () {
      final nod = NodDetector();
      expect(nod.onEvent(StateEvent.headUp, at(0)), isNull);
      expect(nod.onEvent(StateEvent.headDown, at(400)), HeadGesture.nod);
    });

    test('hovering on the threshold is not a nod', () {
      final nod = NodDetector();
      nod.onEvent(StateEvent.headUp, at(0));
      expect(nod.onEvent(StateEvent.headDown, at(50)), isNull);
    });

    test('looking up at something is not a nod', () {
      final nod = NodDetector();
      nod.onEvent(StateEvent.headUp, at(0));
      expect(nod.onEvent(StateEvent.headDown, at(3000)), isNull);
    });

    test('the bounds themselves are nods', () {
      final nod = NodDetector();
      nod.onEvent(StateEvent.headUp, at(0));
      expect(nod.onEvent(StateEvent.headDown, at(120)), HeadGesture.nod);
      nod.onEvent(StateEvent.headUp, at(1000));
      expect(nod.onEvent(StateEvent.headDown, at(2500)), HeadGesture.nod);
    });

    test('a head already up when asked: lowering it answers nothing', () {
      final nod = NodDetector();
      expect(nod.onEvent(StateEvent.headDown, at(200)), isNull);
      // ...and keeping it down; coming back up much later is a new look.
      expect(nod.onEvent(StateEvent.headUp, at(5000)), isNull);
    });

    test('down then back up is a nod too, for a head resting above the line',
        () {
      final nod = NodDetector();
      nod.onEvent(StateEvent.headDown, at(0));
      expect(nod.onEvent(StateEvent.headUp, at(350)), HeadGesture.nod);
    });

    test('a crossing that ends a too-long look may begin a nod', () {
      final nod = NodDetector();
      nod.onEvent(StateEvent.headUp, at(0));
      expect(nod.onEvent(StateEvent.headDown, at(4000)), isNull);
      expect(nod.onEvent(StateEvent.headUp, at(4300)), HeadGesture.nod);
    });

    test('both temples reporting the same movement make one nod', () {
      final nod = NodDetector();
      nod.onEvent(StateEvent.headUp, at(0)); // left
      nod.onEvent(StateEvent.headUp, at(30)); // right
      expect(nod.onEvent(StateEvent.headDown, at(450)), HeadGesture.nod);
      expect(nod.onEvent(StateEvent.headDown, at(470)), isNull);
    });

    test('the first up counts, not a late duplicate', () {
      final nod = NodDetector();
      nod.onEvent(StateEvent.headUp, at(0));
      nod.onEvent(StateEvent.headUp, at(1400));
      // 1.6 s after the first: a look, however recent the second report.
      expect(nod.onEvent(StateEvent.headDown, at(1600)), isNull);
    });

    test('other events leave the state alone', () {
      final nod = NodDetector();
      nod.onEvent(StateEvent.headUp, at(0));
      expect(nod.onEvent(StateEvent.touchbarSingleTap, at(100)), isNull);
      expect(nod.onEvent(StateEvent.headDown, at(300)), HeadGesture.nod);
    });

    test('the source turns glasses events into nods, only while watched',
        () async {
      final events = StreamController<GlassesEvent>.broadcast();
      final source = TiltNodSource(events: events.stream, lease: () => null);
      expect(source.gestures, {HeadGesture.nod});

      final seen = <HeadGesture>[];
      final subscription = source.watch().listen(seen.add);
      events.add(GlassesEvent(side: 'left', subcommand: 0x02, at: at(0)));
      events.add(GlassesEvent(side: 'left', subcommand: 0x03, at: at(300)));
      await Future<void>.delayed(Duration.zero);
      expect(seen, [HeadGesture.nod]);

      await subscription.cancel();
      expect(events.hasListener, isFalse);
      await events.close();
    });
  });

  group('Which channel wins', () {
    final t0 = DateTime(2026, 12, 9, 12);
    DateTime at(int ms) => t0.add(Duration(milliseconds: ms));
    const yesHead = YesNoResult(YesNoAnswer.yes, YesNoSource.head);
    const noVoice = YesNoResult(YesNoAnswer.no, YesNoSource.voice);
    const yesTemple = YesNoResult(YesNoAnswer.yes, YesNoSource.temple);

    test('temple and voice count at once', () {
      expect(YesNoArbiter().offer(yesTemple, at(0)), yesTemple);
      expect(YesNoArbiter().offer(noVoice, at(0)), noVoice);
    });

    test('a head answer waits, then counts', () {
      final arbiter = YesNoArbiter();
      expect(arbiter.offer(yesHead, at(0)), isNull);
      expect(arbiter.deadline, at(1000));
      expect(arbiter.poll(at(999)), isNull);
      expect(arbiter.poll(at(1000)), yesHead);
    });

    test('a word during the hold overrides the head', () {
      final arbiter = YesNoArbiter();
      arbiter.offer(yesHead, at(0));
      expect(arbiter.offer(noVoice, at(600)), noVoice);
      expect(arbiter.poll(at(1000)), isNull);
      expect(arbiter.decided, noVoice);
    });

    test('nodding twice does not push the answer back', () {
      final arbiter = YesNoArbiter();
      arbiter.offer(yesHead, at(0));
      arbiter.offer(yesHead, at(800));
      expect(arbiter.deadline, at(1000));
    });

    test('the first explicit answer stands', () {
      final arbiter = YesNoArbiter();
      expect(arbiter.offer(noVoice, at(0)), noVoice);
      expect(arbiter.offer(yesTemple, at(10)), isNull);
      expect(arbiter.decided, noVoice);
    });
  });

  group('Temples during a question', () {
    test('right tap yes, left tap no, F5 00 is a closed screen', () {
      expect(YesNoTemple.interpret(right: true, subcommand: 0x01),
          TempleOutcome.yes);
      expect(YesNoTemple.interpret(right: false, subcommand: 0x01),
          TempleOutcome.no);
      expect(YesNoTemple.interpret(right: true, subcommand: 0x00),
          TempleOutcome.closed);
    });

    test('holds are swallowed, never an answer', () {
      expect(YesNoTemple.interpret(right: false, subcommand: 0x17),
          TempleOutcome.swallow);
      expect(YesNoTemple.interpret(right: true, subcommand: 0x18),
          TempleOutcome.swallow);
    });

    test('everything else passes through', () {
      for (final sub in [0x02, 0x03, 0x04, 0x06, 0x1E, 0x20]) {
        expect(YesNoTemple.interpret(right: true, subcommand: sub),
            TempleOutcome.pass);
      }
    });

    test('the router takes nothing when no question is up', () {
      final router = YesNoTempleRouter();
      expect(router.handle(right: true, subcommand: 0x01), isFalse);
      expect(router.handle(right: false, subcommand: 0x17), isFalse);
    });

    test('the router answers and swallows during a question', () async {
      final router = YesNoTempleRouter();
      final sink = _RecordingSink();
      final channel = TempleChannel(router);
      await channel.start(sink);

      expect(router.handle(right: true, subcommand: 0x01), isTrue);
      expect(router.handle(right: false, subcommand: 0x01), isTrue);
      expect(sink.answers, [
        (YesNoAnswer.yes, YesNoSource.temple),
        (YesNoAnswer.no, YesNoSource.temple),
      ]);
      expect(router.handle(right: true, subcommand: 0x02), isFalse);
      expect(router.handle(right: true, subcommand: 0x00), isTrue);
      expect(sink.dismissed, 1);
    });

    test('a hold begun during the question has its release swallowed after',
        () async {
      final router = YesNoTempleRouter();
      final channel = TempleChannel(router);
      await channel.start(_RecordingSink());
      expect(router.handle(right: false, subcommand: 0x17), isTrue);
      await channel.stop();
      // Reaching the receiver alone, this release would read as a tap.
      expect(router.handle(right: false, subcommand: 0x18), isTrue);
      expect(router.handle(right: false, subcommand: 0x18), isFalse);
    });

    test('releasing a hold during the question tells the voice to finish',
        () async {
      final router = YesNoTempleRouter();
      var released = 0;
      router.onHoldReleased = () => released++;
      final channel = TempleChannel(router);
      await channel.start(_RecordingSink());
      router.handle(right: false, subcommand: 0x17);
      router.handle(right: false, subcommand: 0x18);
      expect(released, 1);

      // Released after the question ended: nothing left to finish.
      router.handle(right: true, subcommand: 0x17);
      await channel.stop();
      router.handle(right: true, subcommand: 0x18);
      expect(released, 1);
    });

    test('an older question letting go does not unhook a newer one',
        () async {
      final router = YesNoTempleRouter();
      final older = TempleChannel(router);
      final newer = TempleChannel(router);
      final sink = _RecordingSink();
      await older.start(_RecordingSink());
      await newer.start(sink);
      await older.stop();
      expect(router.handle(right: true, subcommand: 0x01), isTrue);
      expect(sink.answers, hasLength(1));
    });

    test('a release that never came does not swallow the next dictation',
        () async {
      final router = YesNoTempleRouter();
      final channel = TempleChannel(router);
      await channel.start(_RecordingSink());
      expect(router.handle(right: false, subcommand: 0x17), isTrue);
      await channel.stop();
      // No F5 18 came. The next hold, outside any question, is a dictation:
      // its start and its release both reach the receiver.
      expect(router.handle(right: false, subcommand: 0x17), isFalse);
      expect(router.handle(right: false, subcommand: 0x18), isFalse);
    });

    test('a swallowed hold is forgotten after the firmware\'s 32 s', () async {
      var clock = DateTime(2026, 12, 9, 12);
      final router = YesNoTempleRouter(now: () => clock);
      final channel = TempleChannel(router);
      await channel.start(_RecordingSink());
      router.handle(right: false, subcommand: 0x17);
      await channel.stop();
      clock = clock.add(const Duration(seconds: 40));
      expect(router.handle(right: false, subcommand: 0x18), isFalse);
    });

    test('a hold begun before the question is released to its dictation',
        () async {
      final router = YesNoTempleRouter();
      await TempleChannel(router).start(_RecordingSink());
      expect(router.handle(right: false, subcommand: 0x18), isFalse);
    });
  });

  group('The question on the lens', () {
    List<String> lines(String text) => text.split('\n');

    test('one page at every candidate width', () {
      for (final width in [180, 220, 472]) {
        final page = lines(YesNoPrompt.layout(
          'Do you want me to turn off every light in the house now?',
          width: width,
        ));
        expect(page.length, lessThanOrEqualTo(LensLayout.linesPerScreen));
        for (final line in page) {
          expect(LensFont.fits(line, width), isTrue, reason: line);
        }
      }
    });

    test('a short question has room to breathe', () {
      expect(lines(YesNoPrompt.layout('Lights off?', width: 472)), [
        'Lights off?',
        '',
        'Yes: say it · tap R · nod up',
        'No: say it · tap L',
      ]);
    });

    test('a four-line question keeps its lines, the hints share one', () {
      final question = 'word ' * 30; // four lines of 472 pixels
      final page = lines(YesNoPrompt.layout(question, width: 472));
      expect(page, hasLength(5));
      expect(page.last, 'Say yes/no · R yes · L no · nod up');
    });

    test('a question too long even for four lines is cut, with an ellipsis',
        () {
      final page = lines(YesNoPrompt.layout('word ' * 80, width: 180));
      expect(page, hasLength(5));
      expect(page[3].endsWith('…'), isTrue);
      expect(page[4], 'R yes · L no');
    });

    test('only a question that fits whole may be asked', () {
      // Nine "word" to a line of 472 pixels.
      expect(YesNoPrompt.fitsWhole('word ' * 36, width: 472), isTrue);
      expect(YesNoPrompt.fitsWhole('word ' * 37, width: 472), isFalse);
      expect(YesNoPrompt.fitsWhole('word ' * 31, width: 180), isFalse);
      expect(YesNoPrompt.fitsWhole('   ', width: 472), isFalse);
    });

    test('narrow lenses get the short hints', () {
      expect(YesNoPrompt.hintLines(width: 220),
          ['Yes: say/tap R/nod up', 'No: say/tap L']);
      expect(YesNoPrompt.hintLines(width: 180),
          ['Yes: say/R/nod up', 'No: say/L']);
    });

    test('only what is listening is promised', () {
      expect(
        YesNoPrompt.hintLines(width: 472, voice: false, head: false),
        ['Yes: tap R', 'No: tap L'],
      );
      expect(
        YesNoPrompt.hintLines(width: 472, headShake: true),
        ['Yes: say it · tap R · nod up', 'No: say it · tap L · shake'],
      );
    });
  });

  group('The head-up angle during a question', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('lowered for the question, put back after, nothing left on disk',
        () async {
      final glasses = _FakeAngle(30);
      final lease = HeadUpAngleLease(control: glasses);
      await lease.lower();
      expect(glasses.degrees, HeadUpAngleLease.defaultQuestionAngle);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.get(HeadUpAngleLease.pendingKey), isNotNull);

      await lease.restore();
      expect(glasses.degrees, 30);
      expect(prefs.get(HeadUpAngleLease.pendingKey), isNull);
    });

    test('an angle already low enough is not touched', () async {
      final glasses = _FakeAngle(8);
      final lease = HeadUpAngleLease(control: glasses);
      await lease.lower();
      await lease.restore();
      expect(glasses.writes, isEmpty);
    });

    test('the level byte comes back with the angle, not 01', () async {
      final glasses = _FakeAngle(30, level: 2);
      final lease = HeadUpAngleLease(control: glasses);
      await lease.lower();
      expect(glasses.level, 1);
      await lease.restore();
      expect((glasses.degrees, glasses.level), (30, 2));

      // The same after a crash, from the note on disk.
      final again = _FakeAngle(40, level: 0);
      await HeadUpAngleLease(control: again).lower();
      await HeadUpAngleLease.recover(control: again);
      expect((again.degrees, again.level), (40, 0));
    });

    test('a level the glasses will not report: the angle is not touched',
        () async {
      final glasses = _FakeAngle(30, level: null);
      await HeadUpAngleLease(control: glasses).lower();
      expect(glasses.writes, isEmpty);
    });

    test('a note left by an older version is still restored', () async {
      SharedPreferences.setMockInitialValues(
          {HeadUpAngleLease.pendingKey: 35});
      final glasses = _FakeAngle(12);
      await HeadUpAngleLease.recover(control: glasses);
      expect((glasses.degrees, glasses.level), (35, 1));
    });

    test('an angle the glasses will not report is not touched', () async {
      final glasses = _FakeAngle(null);
      await HeadUpAngleLease(control: glasses).lower();
      expect(glasses.writes, isEmpty);
    });

    test('a question cut short is repaired on the next connection', () async {
      final glasses = _FakeAngle(40);
      await HeadUpAngleLease(control: glasses).lower();
      // The app dies here: no restore.
      expect(glasses.degrees, HeadUpAngleLease.defaultQuestionAngle);

      await HeadUpAngleLease.recover(control: glasses);
      expect(glasses.degrees, 40);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.get(HeadUpAngleLease.pendingKey), isNull);
    });

    test('the next question trusts the note on disk, not the lowered angle',
        () async {
      final glasses = _FakeAngle(40);
      await HeadUpAngleLease(control: glasses).lower();
      final next = HeadUpAngleLease(control: glasses);
      await next.lower();
      await next.restore();
      expect(glasses.degrees, 40);
    });

    test('a restore that does not reach the glasses keeps the note', () async {
      final glasses = _FakeAngle(30);
      final lease = HeadUpAngleLease(control: glasses);
      await lease.lower();
      glasses.reachable = false;
      await lease.restore();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.get(HeadUpAngleLease.pendingKey), isNotNull);
    });

    test('watching the head lowers the angle, and stopping restores it',
        () async {
      final glasses = _FakeAngle(30);
      final events = StreamController<GlassesEvent>.broadcast();
      final source = TiltNodSource(
        events: events.stream,
        lease: () => HeadUpAngleLease(control: glasses),
      );
      final subscription = source.watch().listen((_) {});
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(glasses.degrees, HeadUpAngleLease.defaultQuestionAngle);
      await subscription.cancel();
      expect(glasses.degrees, 30);
      await events.close();
    });
  });

  group('A question from start to finish', () {
    late _FakeLens lens;
    late _FakeChannel temple;
    late _FakeChannel voice;
    late _FakeChannel head;

    // Built inside fakeAsync, never in setUp: futures of a stream created
    // outside the fake zone complete on the real event loop, which a fake
    // clock never turns.
    YesNoSession session(
      FakeAsync async, {
      Stream<Object?>? redraw,
      bool connected = true,
      Duration voiceStartDelay = Duration.zero,
    }) {
      lens = _FakeLens()..connected = connected;
      temple = _FakeChannel(YesNoSource.temple);
      voice = _FakeChannel(YesNoSource.voice)..startDelay = voiceStartDelay;
      head = _FakeChannel(YesNoSource.head);
      final t0 = DateTime(2026, 12, 9, 12);
      return YesNoSession(
        lens: lens,
        channels: [temple, voice, head],
        prompt: 'Lights off?',
        timeout: const Duration(seconds: 15),
        redraw: redraw,
        now: () => t0.add(async.elapsed),
      );
    }

    test('the first clear answer is returned, and everything is let go', () {
      fakeAsync((async) {
        YesNoResult? result;
        var done = false;
        session(async).run().then((r) {
          result = r;
          done = true;
        });
        async.flushMicrotasks();
        expect(lens.shown, 1);
        expect(temple.started && voice.started && head.started, isTrue);

        temple.say(YesNoAnswer.yes);
        async.flushMicrotasks();
        expect(done, isTrue);
        expect(result, const YesNoResult(YesNoAnswer.yes, YesNoSource.temple));
        expect(temple.stopped && voice.stopped && head.stopped, isTrue);
        expect(lens.cleared, 1);
      });
    });

    test('no answer in time is null, with the lens cleared', () {
      fakeAsync((async) {
        Object? result = 'pending';
        session(async).run().then((r) => result = r);
        async.elapse(const Duration(seconds: 14));
        expect(result, 'pending');
        async.elapse(const Duration(seconds: 1));
        expect(result, isNull);
        expect(lens.cleared, 1);
        expect(voice.stopped, isTrue);
      });
    });

    test('a nod waits a second, and a word in that second wins', () {
      fakeAsync((async) {
        YesNoResult? result;
        session(async).run().then((r) => result = r);
        async.flushMicrotasks();

        head.say(YesNoAnswer.yes);
        async.elapse(const Duration(milliseconds: 700));
        expect(result, isNull);
        voice.say(YesNoAnswer.no);
        async.flushMicrotasks();
        expect(result, const YesNoResult(YesNoAnswer.no, YesNoSource.voice));
      });
    });

    test('a nod alone counts once its second is up', () {
      fakeAsync((async) {
        YesNoResult? result;
        session(async).run().then((r) => result = r);
        async.flushMicrotasks();

        head.say(YesNoAnswer.yes);
        async.elapse(const Duration(milliseconds: 999));
        expect(result, isNull);
        async.elapse(const Duration(milliseconds: 1));
        expect(result, const YesNoResult(YesNoAnswer.yes, YesNoSource.head));
      });
    });

    test('a nod still held when time runs out is not an answer',
        () {
      // The timeout is the wearer's whole window: a held answer that has
      // not settled by then is not given.
      fakeAsync((async) {
        Object? result = 'pending';
        session(async).run().then((r) => result = r);
        async.elapse(const Duration(milliseconds: 14500));
        head.say(YesNoAnswer.yes);
        async.elapse(const Duration(seconds: 2));
        expect(result, isNull);
      });
    });

    test('lost glasses end it at once, without writing to them', () {
      fakeAsync((async) {
        Object? result = 'pending';
        session(async).run().then((r) => result = r);
        async.flushMicrotasks();
        lens.drop();
        async.flushMicrotasks();
        expect(result, isNull);
        expect(lens.cleared, 0);
        expect(voice.stopped, isTrue);
      });
    });

    test('one temple lost: it ends, and the other one is cleared', () {
      fakeAsync((async) {
        Object? result = 'pending';
        session(async).run().then((r) => result = r);
        async.flushMicrotasks();
        lens.drop(oneTempleLeft: true);
        async.flushMicrotasks();
        expect(result, isNull);
        expect(lens.cleared, 1);
        expect(voice.stopped, isTrue);
      });
    });

    test('cancel ends it with null', () {
      fakeAsync((async) {
        Object? result = 'pending';
        final s = session(async);
        s.run().then((r) => result = r);
        async.flushMicrotasks();
        s.cancel();
        async.flushMicrotasks();
        expect(result, isNull);
        expect(lens.cleared, 1);
      });
    });

    test('a closed screen (F5 00) ends it with null, whatever closed it', () {
      fakeAsync((async) {
        Object? result = 'pending';
        session(async).run().then((r) => result = r);
        async.flushMicrotasks();
        temple.sink!.closed();
        async.flushMicrotasks();
        expect(result, isNull);
      });
    });

    test('nothing is shown or heard without glasses', () {
      fakeAsync((async) {
        Object? result = 'pending';
        final s = session(async, connected: false);
        s.run().then((r) => result = r);
        async.flushMicrotasks();
        expect(result, isNull);
        expect(lens.shown, 0);
        expect(voice.started, isFalse);
        // A later question waiting on this one is not left hanging.
        var over = false;
        s.finished.then((_) => over = true);
        async.flushMicrotasks();
        expect(over, isTrue);
      });
    });

    for (final connected in [true, false]) {
      test('cancelled before it runs: nothing shown, completed once '
          '(${connected ? 'connected' : 'glasses gone'})', () {
        fakeAsync((async) {
          final s = session(async, connected: connected);
          var finished = 0;
          s.finished.then((_) => finished++);
          // A newer question cancels this one while it waits on the wake
          // word's pause, before run().
          s.cancel();
          async.flushMicrotasks();
          Object? result = 'pending';
          s.run().then((r) => result = r);
          async.elapse(const Duration(seconds: 20));
          expect(result, isNull);
          expect(finished, 1);
          expect(lens.shown, 0);
          expect(voice.started, isFalse);
          // No timer left behind to fire on a later question.
          expect(async.pendingTimers, isEmpty);
        });
      });
    }

    test('answers after the end are ignored', () {
      fakeAsync((async) {
        final results = <YesNoResult?>[];
        session(async).run().then(results.add);
        async.flushMicrotasks();
        temple.say(YesNoAnswer.no);
        voice.say(YesNoAnswer.yes);
        async.flushMicrotasks();
        expect(results, [
          const YesNoResult(YesNoAnswer.no, YesNoSource.temple),
        ]);
      });
    });

    test('a channel still starting when it ends is stopped once started', () {
      fakeAsync((async) {
        session(async, voiceStartDelay: const Duration(seconds: 2)).run();
        async.flushMicrotasks();
        temple.say(YesNoAnswer.yes);
        async.flushMicrotasks();
        final stopsBefore = voice.stops;
        async.elapse(const Duration(seconds: 2));
        expect(voice.stops, greaterThan(stopsBefore));
      });
    });

    test('the answer waits for a channel still starting to be stopped', () {
      fakeAsync((async) {
        Object? result = 'pending';
        session(async, voiceStartDelay: const Duration(seconds: 2))
            .run()
            .then((r) => result = r);
        async.flushMicrotasks();
        temple.say(YesNoAnswer.yes);
        async.flushMicrotasks();
        // The voice is still opening its microphone: the next question
        // must not start under it.
        expect(result, 'pending');
        async.elapse(const Duration(seconds: 2));
        expect(result, const YesNoResult(YesNoAnswer.yes, YesNoSource.temple));
        expect(voice.stops, greaterThanOrEqualTo(2));
      });
    });

    test('a redraw in flight is finished before the lens is cleared', () {
      fakeAsync((async) {
        final downs = StreamController<Object?>.broadcast();
        session(async, redraw: downs.stream).run();
        async.flushMicrotasks();
        lens.showTakes = const Duration(milliseconds: 600);
        downs.add(null);
        async.elapse(const Duration(milliseconds: 100));
        temple.say(YesNoAnswer.yes);
        async.elapse(const Duration(seconds: 1));
        expect(lens.log, ['show', 'shown', 'show', 'shown', 'clear']);
        downs.close();
      });
    });

    test('the question is put back when the head comes down, not too often',
        () {
      fakeAsync((async) {
        final downs = StreamController<Object?>.broadcast();
        session(async, redraw: downs.stream).run();
        async.flushMicrotasks();
        expect(lens.shown, 1);
        downs.add(null);
        async.flushMicrotasks();
        expect(lens.shown, 2);
        downs.add(null);
        async.flushMicrotasks();
        expect(lens.shown, 2);
        async.elapse(const Duration(seconds: 1));
        downs.add(null);
        async.flushMicrotasks();
        expect(lens.shown, 3);
        downs.close();
      });
    });
  });
}

class _RecordingSink implements YesNoSink {
  final answers = <(YesNoAnswer, YesNoSource)>[];
  var dismissed = 0;

  @override
  void answer(YesNoAnswer answer, YesNoSource source) =>
      answers.add((answer, source));

  @override
  void closed() => dismissed++;
}

class _FakeLens implements YesNoLens {
  bool connected = true;
  Duration showTakes = Duration.zero;
  final log = <String>[];
  bool oneTempleLeft = false;
  int shown = 0;
  int cleared = 0;
  final _connection = StreamController<bool>.broadcast();

  void drop({bool oneTempleLeft = false}) {
    connected = false;
    this.oneTempleLeft = oneTempleLeft;
    _connection.add(false);
  }

  @override
  bool get isConnected => connected;

  @override
  bool get anyTempleConnected => connected || oneTempleLeft;

  @override
  Stream<bool> get connection => _connection.stream;

  @override
  Future<void> show(String text) async {
    shown++;
    log.add('show');
    if (showTakes > Duration.zero) await Future<void>.delayed(showTakes);
    log.add('shown');
  }

  @override
  Future<void> clear() async {
    cleared++;
    log.add('clear');
  }
}

class _FakeChannel implements YesNoChannel {
  _FakeChannel(this.source);

  @override
  final YesNoSource source;

  YesNoSink? sink;
  bool started = false;
  int stops = 0;
  Duration startDelay = Duration.zero;

  bool get stopped => stops > 0;

  void say(YesNoAnswer answer) => sink!.answer(answer, source);

  @override
  Future<bool> start(YesNoSink sink) async {
    if (startDelay > Duration.zero) await Future<void>.delayed(startDelay);
    this.sink = sink;
    started = true;
    return true;
  }

  @override
  Future<void> stop() async => stops++;
}

class _FakeAngle implements HeadUpAngleControl {
  _FakeAngle(this.degrees, {this.level = 1});

  int? degrees;
  int? level;
  bool reachable = true;
  final writes = <int>[];

  @override
  Future<HeadUpAngle?> read() async =>
      degrees == null ? null : HeadUpAngle(degrees!, level: level);

  @override
  Future<bool> write(HeadUpAngle value) async {
    if (!reachable) return false;
    writes.add(value.degrees);
    degrees = value.degrees;
    level = value.level;
    return true;
  }
}
