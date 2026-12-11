import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/l10n/lens_strings.dart';
import 'package:g1_extended/models/g1/glass.dart';
import 'package:g1_extended/services/assistant_service.dart';
import 'package:g1_extended/services/bluetooth_reciever.dart';
import 'package:g1_extended/services/dictation_service.dart';
import 'package:g1_extended/services/notes_library.dart';
import 'package:g1_extended/services/voice_recordings.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// The two holds: the left temple's is a question for the assistant, the
/// right temple's (the firmware's QuickNote) a dictated note.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  final dictation = DictationService.singleton;

  // What reached the outside world.
  late List<String> asked;
  late List<String> askedHouse;
  late List<String> lens;
  var assistantOn = false;
  var houseOn = false;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('holds-');
    Hive.init(dir.path);
    SharedPreferences.setMockInitialValues({});
    NotesLibrary.directoryForTest = dir;
    NotesLibrary.singleton.resetForTest();
    VoiceRecordings.directoryForTest = dir;
    VoiceRecordings.singleton.resetForTest();

    // The receiver reaches for the Bluetooth manager, whose constructor
    // touches these channels.
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channel in const [
      MethodChannel('x-slayer/notifications_channel'),
      MethodChannel('flutter_blue_plus/methods'),
      MethodChannel('plugin.csdcorp.com/speech_to_text'),
    ]) {
      messenger.setMockMethodCallHandler(channel, (call) async => false);
    }

    asked = [];
    askedHouse = [];
    lens = [];
    assistantOn = false;
    houseOn = false;
    dictation.outlets = DictationOutlets(
      assistantConfigured: () async => assistantOn,
      houseConfigured: () async => houseOn,
      askAssistant: (question, progress, isCurrent) async {
        asked.add(question);
        return const AssistantAnswer('the answer');
      },
      askHouse: (question, progress, isCurrent) async {
        askedHouse.add(question);
        return const AssistantAnswer('the house answer');
      },
      runCommand: (command) async => 'done',
      showText: (text) async => lens.add(text),
      closeLens: () async {},
    );
  });

  tearDown(() async {
    dictation.outlets = const DictationOutlets();
    NotesLibrary.directoryForTest = null;
    NotesLibrary.singleton.resetForTest();
    VoiceRecordings.directoryForTest = null;
    VoiceRecordings.singleton.resetForTest();
    await Hive.deleteFromDisk();
    await Hive.close();
    dir.deleteSync(recursive: true);
  });

  group('Left hold: a question for the assistant', () {
    test('goes to the assistant', () async {
      assistantOn = true;
      await dictation.record('quelle est la capitale du Pérou',
          recordingId: 'rec1');

      expect(asked, ['quelle est la capitale du Pérou']);
      expect(lens.last, 'the answer');
      final history = await dictation.history();
      expect(history.single.text, 'quelle est la capitale du Pérou\nthe answer');
      expect(history.single.recordingId, 'rec1');
    });

    test('even when it sounds like a note', () async {
      assistantOn = true;
      for (final phrase in [
        'note que le pain est fini',
        'prends note du rendez-vous',
        'remember that the keys are upstairs',
      ]) {
        expect(await dictation.routeQuestion(phrase),
            isA<QuestionForAssistant>(),
            reason: phrase);
        await dictation.record(phrase);
      }

      expect(asked, hasLength(3));
      expect(await NotesLibrary.singleton.all(), isEmpty,
          reason: 'notes are the right temple\'s');
    });

    test('Home Assistant answers when it is the only one connected',
        () async {
      houseOn = true;
      await dictation.record('combien de temps pour cuire un oeuf');

      expect(askedHouse, ['combien de temps pour cuire un oeuf']);
      expect(asked, isEmpty);
    });

    test('with no assistant: said on the lens, the question kept', () async {
      await dictation.record('note que le pain est fini',
          recordingId: 'rec2');

      expect(asked, isEmpty);
      expect(askedHouse, isEmpty);
      expect(lens, [LensText.noAssistant.text]);
      final history = await dictation.history();
      expect(history.single.text, 'note que le pain est fini');
      expect(history.single.recordingId, 'rec2');
      expect(await NotesLibrary.singleton.all(), isEmpty);
    });

    test('the no-assistant message exists in both languages', () {
      expect(LensStrings.textIn(LensLanguage.english, LensText.noAssistant),
          contains('No assistant'));
      expect(LensStrings.textIn(LensLanguage.french, LensText.noAssistant),
          contains('Aucun assistant'));
    });
  });

  group('Right hold: a dictated note', () {
    test('filed as a note and in the history, never asked', () async {
      assistantOn = true;
      houseOn = true;
      await dictation.record(
        'appelle le plombier demain',
        saveAsNote: true,
        recordingId: 'rec3',
        interactive: false,
      );

      expect(asked, isEmpty);
      expect(askedHouse, isEmpty);
      final notes = await NotesLibrary.singleton.all();
      expect(notes.single.body, 'appelle le plombier demain');
      final history = await dictation.history();
      expect(history.single.text, 'appelle le plombier demain');
      expect(history.single.recordingId, 'rec3');
      expect(lens, [
        '${LensText.noteSaved.text}\nappelle le plombier demain',
      ]);
    });

    test('the confirmation shows only the start of a long note', () {
      final long = List.filled(60, 'mot').join(' ');
      final shown = DictationService.noteConfirmation(long);
      final lines = shown.split('\n');
      expect(lines.first, LensText.noteSaved.text);
      expect(lines[1], endsWith('…'));
      expect(
        LensLayout.fits(lines[1],
            width: LensZone.screen.width, maxLines: LensZone.screen.lines),
        isTrue,
      );
    });

    test('a downloaded QuickNote is transcribed and filed, not asked',
        () async {
      assistantOn = true;
      final receiver = BluetoothReciever.singleton;
      final heard = <Uint8List>[];
      final decode = receiver.decodeAudio;
      final transcribe = receiver.transcribeAudio;
      addTearDown(() {
        receiver
          ..decodeAudio = decode
          ..transcribeAudio = transcribe;
      });
      receiver.decodeAudio = (encoded) async => Uint8List(3200);
      receiver.transcribeAudio = (pcm) async {
        heard.add(pcm);
        return 'acheter du pain';
      };

      // Recording #1, one packet: `1E len len seq 02 total index id data`.
      final audio = List<int>.generate(40, (i) => i);
      final length = 10 + audio.length;
      receiver.expectVoiceNoteForTest(1);
      await receiver.handleQuickNoteAudioData(GlassSide.right, [
        0x1E, length & 0xFF, length >> 8, 0, 0x02, //
        1, 0, 1, 0, 1, ...audio,
      ]);

      expect(heard, hasLength(1), reason: 'transcribed once');
      expect(asked, isEmpty);
      expect(askedHouse, isEmpty);

      final recordings = await VoiceRecordings.singleton.all();
      expect(recordings.single.transcript, 'acheter du pain');

      final history = await dictation.history();
      expect(history.single.text, 'acheter du pain');
      expect(history.single.recordingId, recordings.single.id);

      final notes = await NotesLibrary.singleton.all();
      expect(notes.single.body, 'acheter du pain');
      expect(lens, ['${LensText.noteSaved.text}\nacheter du pain']);
    });
  });
}
