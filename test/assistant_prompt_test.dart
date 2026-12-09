import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/services/assistant_service.dart';
import 'package:g1_extended/utils/lens_layout.dart';

void main() {
  group('Building the system prompt', () {
    test('adds what the lens holds and the wearer\'s language', () {
      final prompt =
          AssistantService.systemPrompt(base: 'Be kind.', language: 'fr');
      expect(prompt, startsWith('Be kind.'));
      expect(prompt, contains('5 lines of about 40 characters'));
      expect(prompt, contains('under 160 characters'));
      expect(prompt, contains('The wearer speaks French'));
    });

    test('follows a narrower lens', () {
      final prompt = AssistantService.systemPrompt(
          base: '', language: 'en', width: 25);
      expect(prompt, contains('about 25 characters'));
      expect(prompt, contains('under 100 characters'));
      expect(prompt, contains('The wearer speaks English'));
      expect(prompt, isNot(startsWith('\n')));
    });

    test('a language it has no name for is passed as its code', () {
      expect(AssistantService.systemPrompt(base: '', language: 'de'),
          contains('The wearer speaks de'));
    });
  });

  group('The editable part', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('an old default saved by the settings screen reads as the new one',
        () async {
      SharedPreferences.setMockInitialValues({
        'assistant_prompt':
            'You are shown on a pair of smart glasses with room for about '
                'two short lines. Answer in one or two sentences, under 200 '
                'characters. No preamble, no markdown, no lists. If you '
                'cannot answer briefly, say so.',
      });
      expect(await AssistantService.singleton.prompt(),
          AssistantService.defaultPrompt);
    });

    test('saving the default does not pin it', () async {
      await AssistantService.singleton.setPrompt(AssistantService.defaultPrompt);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('assistant_prompt'), isFalse);
    });

    test('a prompt of their own is kept', () async {
      await AssistantService.singleton.setPrompt('Réponds en alexandrins.');
      expect(await AssistantService.singleton.prompt(),
          'Réponds en alexandrins.');
    });

    test('the full prompt carries the dictation language', () async {
      SharedPreferences.setMockInitialValues(
          {'speech_model_id': 'vosk-model-small-fr-0.22'});
      expect(await AssistantService.singleton.fullPrompt(),
          contains('The wearer speaks French'));
    });
  });

  group('An answer fits one screen', () {
    test('at the default width', () {
      final short = AssistantService.shorten('Une réponse bavarde. ' * 30);
      expect(LensLayout.fits(short, width: 40), isTrue);
      expect(short.length, lessThanOrEqualTo(AssistantService.maxAnswerLength));
    });

    test('at a narrower one', () {
      final short =
          AssistantService.shorten('Une réponse bavarde. ' * 30, width: 25);
      expect(LensLayout.fits(short, width: 25), isTrue);
    });
  });
}
