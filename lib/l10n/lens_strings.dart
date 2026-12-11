import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/services/vosk_model_manager.dart';
import 'package:g1_extended/utils/lens_layout.dart';

/// The languages the app writes its own lens texts in.
enum LensLanguage {
  english('en'),
  french('fr');

  const LensLanguage(this.code);

  /// ISO 639-1, as [SpeechModel.language] has it.
  final String code;

  /// French for any code that starts with `fr` (`fr`, `fr_FR`, `fr-CA`),
  /// English for everything else.
  static LensLanguage of(String code) =>
      code.trim().toLowerCase().startsWith('fr') ? french : english;
}

/// Where a text is drawn on the lens: the box it must fit, in pixels and
/// lines, measured as the app measures everything it sends ([LensLayout]).
class LensZone {
  const LensZone(this.width, this.lines);

  final int width;
  final int lines;

  /// A message on its own on the text screen (0x4E, the Even AI screen),
  /// at the narrowest column the Debug screen offers, so it fits whatever
  /// width was chosen.
  static const screen = LensZone(LensLayout.textWidth - 64, 2);

  /// A message that may take the whole screen.
  static const page =
      LensZone(LensLayout.textWidth - 64, LensLayout.linesPerScreen);

  /// One line of the text screen: a hint under a question, a status under
  /// a track.
  static const line = LensZone(LensLayout.textWidth - 64, 1);

  /// A dashboard note: the QuickNote box, 376 pixels (docs/protocol).
  static const note = LensZone(376, LensLayout.linesPerScreen);

  /// A short value inside a note or a card: a day, a month, the weather.
  static const label = LensZone(376, 1);

  /// The text of the translation screen, live captions: 488 pixels and
  /// five lines (analysed in firmware 1.6.6).
  static const caption =
      LensZone(LensLayout.captionWidth, LensLayout.linesPerScreen);
}

/// Every fixed text the app itself puts on the lens, in English and French.
///
/// What the assistant, Home Assistant or a navigation app writes is theirs
/// and goes through as it is; what the app writes follows the language
/// chosen in Settings → Voice: the language of the speech model, the one
/// dictation, the wake word, the assistant's prompt and Home Assistant
/// already use (see [LensStrings.load]). The phone's own screens stay in
/// English.
///
/// `{name}` marks a value filled in by [fill]. Each entry carries the zone it
/// is drawn in, so the tests can measure every translation where it lands.
enum LensText {
  // Dictation and recordings.
  nothingUnderstood(LensZone.page),
  noSoundFromMicrophone(LensZone.page),
  recordingNotSaved(LensZone.screen),
  recordingStillOnGlasses(LensZone.page),
  recordingNotDecoded(LensZone.screen),
  noSpeechModel(LensZone.page),
  transcriptionFailed(LensZone.screen),
  noteSaved(LensZone.line),
  noAssistant(LensZone.page),
  wakeWordListening(LensZone.screen),
  wakeWordNothingHeard(LensZone.screen),

  // Live captions.
  captionsNoAudio(LensZone.caption),
  captionsNothingHeard(LensZone.caption),

  // Voice commands.
  noted(LensZone.line),
  nothingToReplyTo(LensZone.screen),
  replyRefused(LensZone.page),
  couldNotReply(LensZone.screen),

  // Replying to a message: the questions, and what became of the reply.
  replyConfirm(LensZone.page),
  replyToWho(LensZone.page),
  replyGroup(LensZone.line),
  replyRecipientIn(LensZone.line),
  replySent(LensZone.screen),
  replyNotSent(LensZone.screen),
  replyNoAnswer(LensZone.screen),
  replyTooLong(LensZone.page),
  replyNotDisplayable(LensZone.page),
  replyWhat(LensZone.screen),
  replyNobodyNamed(LensZone.screen),
  replyGone(LensZone.page),
  noForecast(LensZone.screen),
  sayANumber(LensZone.screen),
  dialling(LensZone.screen),
  diallerFailed(LensZone.screen),

  // The assistant.
  nothingHeard(LensZone.screen),
  noClaudeKey(LensZone.screen),
  claudeDeclined(LensZone.screen),
  emptyAnswer(LensZone.screen),
  claudeKeptAsking(LensZone.screen),
  unexpectedReply(LensZone.screen),
  claudeTimedOut(LensZone.screen),
  claudeUnreachable(LensZone.screen),
  claudeKeyRefused(LensZone.screen),
  claudeModelForbidden(LensZone.screen),
  claudeNoSuchModel(LensZone.screen),
  claudeTooManyQuestions(LensZone.screen),
  claudeOverloaded(LensZone.screen),
  claudeStatus(LensZone.screen),
  noAnswerNothingConfirmed(LensZone.screen),

  // Home Assistant's conversation agent.
  houseNothingToSay(LensZone.screen),
  houseAddressUnusable(LensZone.screen),
  houseTokenRefused(LensZone.screen),
  houseStatus(LensZone.screen),
  houseSaidNothing(LensZone.screen),
  houseTimedOut(LensZone.screen),
  houseUnreachable(LensZone.screen),

  // A yes/no question that was never put to the wearer.
  questionTooLong(LensZone.page),
  questionNotDisplayable(LensZone.page),
  questionSilentMode(LensZone.page),
  questionSuperseded(LensZone.page),

  // The yes/no question: what was heard, and how to answer.
  heardYes(LensZone.line),
  heardNo(LensZone.line),
  heardNothing(LensZone.line),
  hintYes(LensZone.line),
  hintNo(LensZone.line),
  hintSayIt(LensZone.line),
  hintSay(LensZone.line),
  hintTapRight(LensZone.line),
  hintTapLeft(LensZone.line),
  hintRight(LensZone.line),
  hintLeft(LensZone.line),
  hintNodUp(LensZone.line),
  hintShake(LensZone.line),
  hintSayYesNo(LensZone.line),
  hintTempleYesNo(LensZone.line),

  // The music card.
  playing(LensZone.line),
  paused(LensZone.line),
  stopped(LensZone.line),
  playbackOn(LensZone.line),
  nothingPlaying(LensZone.screen),
  noPlayer(LensZone.screen),
  playPause(LensZone.screen),
  nextTrack(LensZone.screen),
  previousTrack(LensZone.screen),

  // Directions.
  navigationAsText(LensZone.line),

  // Notes and the notification history.
  templeHint(LensZone.note),
  clocks(LensZone.label),
  homeNote(LensZone.label),
  alarmArmed(LensZone.label),
  alarmDisarmed(LensZone.label),
  alarmTriggered(LensZone.label),
  justNow(LensZone.label),
  minutesAgo(LensZone.label),
  hoursAgo(LensZone.label),
  daysAgo(LensZone.label),

  // Scripts the lens cannot draw.
  cannotShowScript(LensZone.screen),
  or(LensZone.label),
  scriptHebrew(LensZone.label),
  scriptArabic(LensZone.label),
  scriptSyriac(LensZone.label),
  scriptDevanagari(LensZone.label),
  scriptBengali(LensZone.label),
  scriptThai(LensZone.label),
  scriptGeorgian(LensZone.label),
  scriptArmenian(LensZone.label),

  // Dates: seven, then twelve names separated by spaces.
  weekdays(LensZone.label),
  months(LensZone.label),

  // The weather, by WMO code (Open-Meteo).
  weatherClearSky(LensZone.label),
  weatherMainlyClear(LensZone.label),
  weatherPartlyCloudy(LensZone.label),
  weatherOvercast(LensZone.label),
  weatherFog(LensZone.label),
  weatherRimeFog(LensZone.label),
  weatherLightDrizzle(LensZone.label),
  weatherModerateDrizzle(LensZone.label),
  weatherDenseDrizzle(LensZone.label),
  weatherLightFreezingDrizzle(LensZone.label),
  weatherDenseFreezingDrizzle(LensZone.label),
  weatherSlightRain(LensZone.label),
  weatherModerateRain(LensZone.label),
  weatherHeavyRain(LensZone.label),
  weatherLightFreezingRain(LensZone.label),
  weatherHeavyFreezingRain(LensZone.label),
  weatherSlightSnow(LensZone.label),
  weatherModerateSnow(LensZone.label),
  weatherHeavySnow(LensZone.label),
  weatherSnowGrains(LensZone.label),
  weatherSlightRainShowers(LensZone.label),
  weatherModerateRainShowers(LensZone.label),
  weatherViolentRainShowers(LensZone.label),
  weatherSlightSnowShowers(LensZone.label),
  weatherHeavySnowShowers(LensZone.label),
  weatherThunderstorm(LensZone.label),
  weatherThunderstormSlightHail(LensZone.label),
  weatherThunderstormHeavyHail(LensZone.label),
  weatherUnknown(LensZone.label);

  const LensText(this.zone);

  final LensZone zone;

  /// This text in the current language.
  String get text => LensStrings.textOf(this);

  /// This text with each `{name}` replaced by `values[name]`.
  String fill(Map<String, Object?> values) =>
      LensStrings.fillIn(text, values);
}

/// The lens language, cached for the paths that cannot await, and the texts
/// in it.
abstract final class LensStrings {
  static LensLanguage _language = LensLanguage.english;

  /// The language lens texts are written in right now.
  static LensLanguage get language => _language;

  /// Sets the language directly: when it is chosen in this isolate, and in
  /// tests.
  static void use(LensLanguage language) => _language = language;

  /// Reads the chosen language into the cache: at startup in each isolate,
  /// and again where the lens is about to be written to.
  ///
  /// The language is the speech model's, chosen in Settings → Voice: the
  /// one dictation understands, the one the assistant is told the wearer
  /// speaks and the one sentences reach Home Assistant in. A second setting
  /// could only disagree with it. Read fresh from storage: it is chosen in
  /// the app's screens, and the background service that holds the glasses
  /// is another isolate.
  static Future<LensLanguage> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      try {
        await prefs.reload();
      } catch (_) {
        // The copy already in memory is still the best guess.
      }
      _language = LensLanguage.of((await VoskModelManager.chosen()).language);
    } catch (e) {
      debugPrint('LensStrings: language not read, kept ${_language.code}: $e');
    }
    return _language;
  }

  /// [key] in the current language.
  static String textOf(LensText key) => textIn(_language, key);

  /// [key] in [language].
  static String textIn(LensLanguage language, LensText key) =>
      tables[language]![key]!;

  /// [template] with each `{name}` replaced; a name with no value is left.
  static String fillIn(String template, Map<String, Object?> values) =>
      template.replaceAllMapped(RegExp(r'\{([a-zA-Z]+)\}'), (match) {
        final value = values[match.group(1)];
        return value == null ? match.group(0)! : '$value';
      });

  /// The short name of [date]'s day: "Mon", "lun.".
  static String weekday(DateTime date) =>
      LensText.weekdays.text.split(' ')[date.weekday - 1];

  /// The short name of [date]'s month: "Dec", "déc.".
  static String month(DateTime date) =>
      LensText.months.text.split(' ')[date.month - 1];

  /// Every text, by language.
  @visibleForTesting
  static const Map<LensLanguage, Map<LensText, String>> tables = {
    LensLanguage.english: _english,
    LensLanguage.french: _french,
  };
}

const Map<LensText, String> _english = {
  LensText.nothingUnderstood:
      'Nothing understood.\nHold the temple and ask again.',
  LensText.noSoundFromMicrophone:
      'No sound from the glasses microphone.\nHold the temple and ask again.',
  LensText.recordingNotSaved: 'Could not save that recording.',
  LensText.recordingStillOnGlasses:
      'Could not save that recording.\nIt is still on the glasses.',
  LensText.recordingNotDecoded: 'Recording kept, but it could not be decoded.',
  LensText.noSpeechModel:
      'Recording saved.\nNo speech model — Settings > Voice.',
  LensText.transcriptionFailed: 'Transcription failed. The recording is kept.',
  LensText.noteSaved: 'Note saved',
  LensText.noAssistant: 'No assistant set up: Settings > Assistant.\n'
      'Your question is kept in Dictation.',
  LensText.wakeWordListening: 'Listening...\nAsk your question.',
  LensText.wakeWordNothingHeard: 'Nothing heard.\nSay the wake word again.',
  LensText.captionsNoAudio: 'No sound from the glasses microphone. '
      'Stop the captions on the phone and start them again.',
  LensText.captionsNothingHeard:
      'Microphone on. Nothing recognised yet: speak close to the glasses.',
  LensText.noted: 'Noted',
  LensText.nothingToReplyTo: 'Nothing recent to reply to',
  LensText.replyRefused:
      'This app takes no reply from here: nothing was sent.',
  LensText.couldNotReply: 'Could not reply',
  LensText.replyConfirm: 'To {who}: "{message}" Send?',
  LensText.replyToWho: 'Reply to {who}?',
  LensText.replyGroup: '{who} (group)',
  LensText.replyRecipientIn: '{who} on {source}',
  LensText.replySent: 'Sent to {who}',
  LensText.replyNotSent: 'Not sent.',
  LensText.replyNoAnswer: 'No answer: nothing was sent.',
  LensText.replyTooLong:
      'Too long to confirm on the glasses: nothing was sent.',
  LensText.replyNotDisplayable:
      'The glasses cannot show this reply: nothing was sent.',
  LensText.replyWhat: 'Say what to reply: nothing was sent.',
  LensText.replyNobodyNamed: 'No recent message from {who}',
  LensText.replyGone:
      'This message can no longer be answered: nothing was sent.',
  LensText.noForecast: 'No forecast available',
  LensText.sayANumber: 'Say a number, or dial {who} yourself',
  LensText.dialling: 'Dialling {number}',
  LensText.diallerFailed: 'Could not open the dialler',
  LensText.nothingHeard: 'Nothing was heard',
  LensText.noClaudeKey: 'No Claude API key set',
  LensText.claudeDeclined: 'Claude declined to answer',
  LensText.emptyAnswer: 'Empty answer',
  LensText.claudeKeptAsking: 'Claude kept asking',
  LensText.unexpectedReply: 'Unexpected reply',
  LensText.claudeTimedOut: 'Claude did not answer in time',
  LensText.claudeUnreachable: 'Could not reach Claude',
  LensText.claudeKeyRefused: 'Claude refused the API key',
  LensText.claudeModelForbidden: 'This API key may not use {model}',
  LensText.claudeNoSuchModel: 'Claude has no model called {model}',
  LensText.claudeTooManyQuestions:
      'Too many questions to Claude, wait a moment',
  LensText.claudeOverloaded: 'Claude is overloaded, ask again',
  LensText.claudeStatus: 'Claude returned {status}',
  LensText.noAnswerNothingConfirmed: 'No answer, nothing was confirmed.',
  LensText.houseNothingToSay: 'Nothing to say.',
  LensText.houseAddressUnusable: 'That address is not usable.',
  LensText.houseTokenRefused: 'The token was refused.',
  LensText.houseStatus: 'Home Assistant answered {status}.',
  LensText.houseSaidNothing: 'Home Assistant had nothing to say.',
  LensText.houseTimedOut: 'Home Assistant did not answer in time.',
  LensText.houseUnreachable: 'Could not reach Home Assistant.',
  LensText.questionTooLong: 'The question does not fit on the glasses: '
      'nothing was shown or confirmed.',
  LensText.questionNotDisplayable: 'The glasses cannot show this '
      'question\'s script: nothing was shown or confirmed.',
  LensText.questionSilentMode: 'The glasses are in silent mode: the '
      'question was not shown, nothing was confirmed.',
  LensText.questionSuperseded: 'A newer question replaced this one: '
      'nothing was shown or confirmed.',
  LensText.heardYes: 'Yes',
  LensText.heardNo: 'No',
  LensText.heardNothing: 'No answer',
  LensText.hintYes: 'Yes: {how}',
  LensText.hintNo: 'No: {how}',
  LensText.hintSayIt: 'say it',
  LensText.hintSay: 'say',
  LensText.hintTapRight: 'tap R',
  LensText.hintTapLeft: 'tap L',
  LensText.hintRight: 'R',
  LensText.hintLeft: 'L',
  LensText.hintNodUp: 'nod up',
  LensText.hintShake: 'shake',
  LensText.hintSayYesNo: 'Say yes/no',
  LensText.hintTempleYesNo: 'R yes · L no',
  LensText.playing: 'Playing',
  LensText.paused: 'Paused',
  LensText.stopped: 'Stopped',
  LensText.playbackOn: '{state} on {source}',
  LensText.nothingPlaying: 'Nothing is playing',
  LensText.noPlayer: 'No player to control',
  LensText.playPause: 'Play / pause',
  LensText.nextTrack: 'Next track',
  LensText.previousTrack: 'Previous track',
  LensText.navigationAsText: 'Map screen stuck: text directions',
  LensText.templeHint:
      'Hold a temple and speak:\none side asks Even AI,\nthe other saves a note',
  LensText.clocks: 'Clocks',
  LensText.homeNote: 'Home',
  LensText.alarmArmed: 'armed',
  LensText.alarmDisarmed: 'off',
  LensText.alarmTriggered: 'ALARM!',
  LensText.justNow: 'now',
  LensText.minutesAgo: '{count}m ago',
  LensText.hoursAgo: '{count}h ago',
  LensText.daysAgo: '{count}d ago',
  LensText.cannotShowScript: 'The glasses cannot show {scripts} text',
  LensText.or: 'or',
  LensText.scriptHebrew: 'Hebrew',
  LensText.scriptArabic: 'Arabic',
  LensText.scriptSyriac: 'Syriac',
  LensText.scriptDevanagari: 'Devanagari',
  LensText.scriptBengali: 'Bengali',
  LensText.scriptThai: 'Thai',
  LensText.scriptGeorgian: 'Georgian',
  LensText.scriptArmenian: 'Armenian',
  LensText.weekdays: 'Mon Tue Wed Thu Fri Sat Sun',
  LensText.months: 'Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec',
  LensText.weatherClearSky: 'Clear sky',
  LensText.weatherMainlyClear: 'Mainly clear',
  LensText.weatherPartlyCloudy: 'Partly cloudy',
  LensText.weatherOvercast: 'Overcast',
  LensText.weatherFog: 'Fog',
  LensText.weatherRimeFog: 'Depositing rime fog',
  LensText.weatherLightDrizzle: 'Light drizzle',
  LensText.weatherModerateDrizzle: 'Moderate drizzle',
  LensText.weatherDenseDrizzle: 'Dense drizzle',
  LensText.weatherLightFreezingDrizzle: 'Light freezing drizzle',
  LensText.weatherDenseFreezingDrizzle: 'Dense freezing drizzle',
  LensText.weatherSlightRain: 'Slight rain',
  LensText.weatherModerateRain: 'Moderate rain',
  LensText.weatherHeavyRain: 'Heavy rain',
  LensText.weatherLightFreezingRain: 'Light freezing rain',
  LensText.weatherHeavyFreezingRain: 'Heavy freezing rain',
  LensText.weatherSlightSnow: 'Slight snow',
  LensText.weatherModerateSnow: 'Moderate snow',
  LensText.weatherHeavySnow: 'Heavy snow',
  LensText.weatherSnowGrains: 'Snow grains',
  LensText.weatherSlightRainShowers: 'Slight rain showers',
  LensText.weatherModerateRainShowers: 'Moderate rain showers',
  LensText.weatherViolentRainShowers: 'Violent rain showers',
  LensText.weatherSlightSnowShowers: 'Slight snow showers',
  LensText.weatherHeavySnowShowers: 'Heavy snow showers',
  LensText.weatherThunderstorm: 'Thunderstorm',
  LensText.weatherThunderstormSlightHail: 'Thunderstorm with slight hail',
  LensText.weatherThunderstormHeavyHail: 'Thunderstorm with heavy hail',
  LensText.weatherUnknown: 'Unknown weather',
};

// French typography puts a space before « : » and the like; a plain one
// here, since the lens skips the no-break kind (GlassesText.prepare would
// replace it anyway). No « œ »: the built-in font lacks it.
const Map<LensText, String> _french = {
  LensText.nothingUnderstood:
      'Rien compris.\nMaintenez la branche et reposez la question.',
  LensText.noSoundFromMicrophone: 'Aucun son du micro des lunettes.\n'
      'Maintenez la branche et reposez la question.',
  LensText.recordingNotSaved: 'Impossible de garder cet enregistrement.',
  LensText.recordingStillOnGlasses:
      'Impossible de garder cet enregistrement.\nIl reste sur les lunettes.',
  LensText.recordingNotDecoded: 'Enregistrement gardé, mais illisible.',
  LensText.noSpeechModel:
      'Enregistrement gardé.\nAucun modèle vocal : Settings > Voice.',
  LensText.transcriptionFailed:
      'Échec de la transcription. L\'enregistrement est gardé.',
  LensText.noteSaved: 'Note enregistrée',
  LensText.noAssistant: 'Aucun assistant configuré : Settings > Assistant.\n'
      'Votre question est gardée dans Dictation.',
  LensText.wakeWordListening: 'Je vous écoute...\nPosez votre question.',
  LensText.wakeWordNothingHeard:
      'Rien entendu.\nRedites le mot d\'éveil.',
  LensText.captionsNoAudio: 'Aucun son du micro des lunettes. '
      'Arrêtez les sous-titres sur le téléphone, puis relancez-les.',
  LensText.captionsNothingHeard:
      'Micro ouvert. Rien de reconnu pour l\'instant : parlez près des '
      'lunettes.',
  LensText.noted: 'Noté',
  LensText.nothingToReplyTo: 'Aucun message récent auquel répondre',
  LensText.replyRefused:
      'Cette appli ne prend pas de réponse d\'ici : rien n\'est envoyé.',
  LensText.couldNotReply: 'Réponse impossible',
  LensText.replyConfirm: 'À {who} : « {message} » Envoyer ?',
  LensText.replyToWho: 'Répondre à {who} ?',
  LensText.replyGroup: '{who} (groupe)',
  LensText.replyRecipientIn: '{who} sur {source}',
  LensText.replySent: 'Envoyé à {who}',
  LensText.replyNotSent: 'Non envoyé.',
  LensText.replyNoAnswer: 'Pas de réponse : rien n\'est envoyé.',
  LensText.replyTooLong:
      'Trop long pour être confirmé sur les lunettes : rien n\'est envoyé.',
  LensText.replyNotDisplayable:
      'Les lunettes ne savent pas afficher cette réponse : rien n\'est '
      'envoyé.',
  LensText.replyWhat: 'Dites quoi répondre : rien n\'est envoyé.',
  LensText.replyNobodyNamed: 'Aucun message récent de {who}',
  LensText.replyGone:
      'Ce message ne peut plus recevoir de réponse : rien n\'est envoyé.',
  LensText.noForecast: 'Aucune prévision disponible',
  LensText.sayANumber: 'Dites un numéro, ou appelez {who} vous-même',
  LensText.dialling: 'Appel du {number}',
  LensText.diallerFailed: 'Impossible d\'ouvrir le clavier d\'appel',
  LensText.nothingHeard: 'Rien entendu',
  LensText.noClaudeKey: 'Aucune clé API Claude',
  LensText.claudeDeclined: 'Claude a refusé de répondre',
  LensText.emptyAnswer: 'Réponse vide',
  LensText.claudeKeptAsking: 'Claude a posé trop de questions',
  LensText.unexpectedReply: 'Réponse inattendue',
  LensText.claudeTimedOut: 'Claude n\'a pas répondu à temps',
  LensText.claudeUnreachable: 'Claude est injoignable',
  LensText.claudeKeyRefused: 'Claude a refusé la clé API',
  LensText.claudeModelForbidden: 'Cette clé API n\'a pas accès à {model}',
  LensText.claudeNoSuchModel: 'Claude n\'a aucun modèle nommé {model}',
  LensText.claudeTooManyQuestions:
      'Trop de questions à Claude, patientez un peu',
  LensText.claudeOverloaded: 'Claude est saturé, reposez la question',
  LensText.claudeStatus: 'Claude a renvoyé l\'erreur {status}',
  LensText.noAnswerNothingConfirmed: 'Pas de réponse, rien n\'est confirmé.',
  LensText.houseNothingToSay: 'Rien à transmettre.',
  LensText.houseAddressUnusable: 'Adresse de Home Assistant inutilisable.',
  LensText.houseTokenRefused: 'Home Assistant a refusé le jeton.',
  LensText.houseStatus: 'Home Assistant a répondu {status}.',
  LensText.houseSaidNothing: 'Home Assistant n\'a rien répondu.',
  LensText.houseTimedOut: 'Home Assistant n\'a pas répondu à temps.',
  LensText.houseUnreachable: 'Home Assistant est injoignable.',
  LensText.questionTooLong: 'La question ne tient pas sur les lunettes : '
      'rien n\'est affiché ni confirmé.',
  LensText.questionNotDisplayable: 'Les lunettes ne savent pas afficher '
      'l\'écriture de la question : rien n\'est affiché ni confirmé.',
  LensText.questionSilentMode: 'Les lunettes sont en mode silencieux : '
      'question non affichée, rien n\'est confirmé.',
  LensText.questionSuperseded: 'Une question plus récente l\'a remplacée : '
      'rien n\'est affiché ni confirmé.',
  LensText.heardYes: 'Oui',
  LensText.heardNo: 'Non',
  LensText.heardNothing: 'Pas de réponse',
  LensText.hintYes: 'Oui : {how}',
  LensText.hintNo: 'Non : {how}',
  LensText.hintSayIt: 'à voix haute',
  LensText.hintSay: 'voix',
  LensText.hintTapRight: 'appui D',
  LensText.hintTapLeft: 'appui G',
  LensText.hintRight: 'D',
  LensText.hintLeft: 'G',
  LensText.hintNodUp: 'tête levée',
  LensText.hintShake: 'tête secouée',
  LensText.hintSayYesNo: 'Dites oui/non',
  LensText.hintTempleYesNo: 'D oui · G non',
  LensText.playing: 'Lecture',
  LensText.paused: 'En pause',
  LensText.stopped: 'Arrêté',
  LensText.playbackOn: '{state} sur {source}',
  LensText.nothingPlaying: 'Aucune lecture en cours',
  LensText.noPlayer: 'Aucun lecteur à piloter',
  LensText.playPause: 'Lecture / pause',
  LensText.nextTrack: 'Titre suivant',
  LensText.previousTrack: 'Titre précédent',
  LensText.navigationAsText: 'Écran GPS bloqué : guidage en texte',
  LensText.templeHint: 'Maintenez une branche et parlez :\n'
      'l\'une interroge Even AI,\nl\'autre garde une note',
  LensText.clocks: 'Horloges',
  LensText.homeNote: 'Maison',
  LensText.alarmArmed: 'armée',
  LensText.alarmDisarmed: 'désarmée',
  LensText.alarmTriggered: 'ALARME !',
  LensText.justNow: 'à l\'instant',
  LensText.minutesAgo: 'il y a {count} min',
  LensText.hoursAgo: 'il y a {count} h',
  LensText.daysAgo: 'il y a {count} j',
  LensText.cannotShowScript:
      'Les lunettes ne savent pas afficher cette écriture ({scripts})',
  LensText.or: 'ou',
  LensText.scriptHebrew: 'hébreu',
  LensText.scriptArabic: 'arabe',
  LensText.scriptSyriac: 'syriaque',
  LensText.scriptDevanagari: 'devanagari',
  LensText.scriptBengali: 'bengali',
  LensText.scriptThai: 'thaï',
  LensText.scriptGeorgian: 'géorgien',
  LensText.scriptArmenian: 'arménien',
  LensText.weekdays: 'lun. mar. mer. jeu. ven. sam. dim.',
  LensText.months:
      'janv. févr. mars avr. mai juin juil. août sept. oct. nov. déc.',
  LensText.weatherClearSky: 'Ciel dégagé',
  LensText.weatherMainlyClear: 'Plutôt dégagé',
  LensText.weatherPartlyCloudy: 'Partiellement nuageux',
  LensText.weatherOvercast: 'Couvert',
  LensText.weatherFog: 'Brouillard',
  LensText.weatherRimeFog: 'Brouillard givrant',
  LensText.weatherLightDrizzle: 'Bruine légère',
  LensText.weatherModerateDrizzle: 'Bruine modérée',
  LensText.weatherDenseDrizzle: 'Bruine dense',
  LensText.weatherLightFreezingDrizzle: 'Bruine verglaçante légère',
  LensText.weatherDenseFreezingDrizzle: 'Bruine verglaçante dense',
  LensText.weatherSlightRain: 'Pluie faible',
  LensText.weatherModerateRain: 'Pluie modérée',
  LensText.weatherHeavyRain: 'Pluie forte',
  LensText.weatherLightFreezingRain: 'Pluie verglaçante faible',
  LensText.weatherHeavyFreezingRain: 'Pluie verglaçante forte',
  LensText.weatherSlightSnow: 'Neige faible',
  LensText.weatherModerateSnow: 'Neige modérée',
  LensText.weatherHeavySnow: 'Neige forte',
  LensText.weatherSnowGrains: 'Neige en grains',
  LensText.weatherSlightRainShowers: 'Averses faibles',
  LensText.weatherModerateRainShowers: 'Averses modérées',
  LensText.weatherViolentRainShowers: 'Averses violentes',
  LensText.weatherSlightSnowShowers: 'Averses de neige faibles',
  LensText.weatherHeavySnowShowers: 'Averses de neige fortes',
  LensText.weatherThunderstorm: 'Orage',
  LensText.weatherThunderstormSlightHail: 'Orage avec grêle faible',
  LensText.weatherThunderstormHeavyHail: 'Orage avec forte grêle',
  LensText.weatherUnknown: 'Météo inconnue',
};
