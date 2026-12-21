import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/voice_help.dart';

/// Voice-guided onboarding shared by account creation
/// (SignInScreen create mode) and first-open ID setup
/// (SetupIdScreen).
///
/// Rules, mirroring Help (language-first, 21 Dec):
/// - Hindi/English cards come before any field.
/// - Every step is written text first, spoken second: the text
///   is always on screen, voice is an aid, never the only copy.
/// - Replay / Mute / Skip are always available.
/// - If the phone has no voice for the chosen language we say
///   so honestly and keep the text — we never speak Hindi text
///   with an English voice (or vice versa) and pretend it worked.
/// - Offline system TTS only (see voice_help.dart); no cloud
///   voice, nothing leaves the phone.

class VoiceGuideStep {
  const VoiceGuideStep({
    required this.id,
    required this.titleEn,
    required this.titleHi,
    required this.bodyEn,
    required this.bodyHi,
  });
  final String id;
  final String titleEn;
  final String titleHi;
  final String bodyEn;
  final String bodyHi;

  String title(String language) => language == 'hi' ? titleHi : titleEn;
  String body(String language) => language == 'hi' ? bodyHi : bodyEn;
}

/// The disclaimer every new account / ID acknowledges. Plain
/// facts about how X Group works — no invented legal terms.
const disclaimerEn =
    'Once you create an account or ID, people can always find '
    'you by searching your name or @username — there is no '
    'option to hide completely. Your profile appears only '
    'when someone actually searches for you; there is no open '
    'list to browse. You can restrict who sees your profile '
    'photo, but your name, @username and code stay visible '
    'and tappable. An account is optional and no phone number '
    'is needed. '
    'Your chats stay on your phone; the server only delivers '
    'encrypted messages and cannot read them. Your password '
    'opens your encrypted backup — we cannot see it or reset '
    'it for you. Email reset changes your login password only; '
    'opening the backup also needs your recovery code. If you '
    'lose both your password and your recovery code, the '
    'backup cannot be opened by anyone, including us. Never '
    'share your password or recovery code — we will never ask '
    'for them.';

const disclaimerHi =
    'खाता या आईडी बनाने के बाद लोग आपका नाम या यूज़रनेम '
    'खोजकर आपको हमेशा पा सकते हैं — पूरी तरह छिपने का कोई '
    'विकल्प नहीं है। आपकी प्रोफ़ाइल तभी दिखती है जब कोई '
    'आपको सच में खोजे; देखने के लिए कोई खुली सूची नहीं है। '
    'आप तय कर सकते हैं कि प्रोफ़ाइल फ़ोटो कौन देखे, लेकिन '
    'आपका नाम, यूज़रनेम और कोड हमेशा दिखेंगे और दबाए जा '
    'सकेंगे। खाता बनाना वैकल्पिक है और फ़ोन नंबर की ज़रूरत '
    'नहीं है। '
    'आपकी चैट आपके फ़ोन पर रहती है; सर्वर सिर्फ एन्क्रिप्टेड '
    'संदेश पहुँचाता है और उन्हें पढ़ नहीं सकता। आपका पासवर्ड '
    'आपका एन्क्रिप्टेड बैकअप खोलता है — हम उसे देख या आपके '
    'लिए रीसेट नहीं कर सकते। ईमेल रीसेट से सिर्फ लॉगिन '
    'पासवर्ड बदलता है; बैकअप खोलने के लिए रिकवरी कोड भी '
    'चाहिए। अगर पासवर्ड और रिकवरी कोड दोनों खो गए, तो '
    'बैकअप कोई नहीं खोल सकता, हम भी नहीं। अपना पासवर्ड या '
    'रिकवरी कोड किसी के साथ साझा न करें — हम कभी नहीं '
    'माँगेंगे।';

String disclaimerText(String language) =>
    language == 'hi' ? disclaimerHi : disclaimerEn;

String disclaimerAckLabel(String language) => language == 'hi'
    ? 'मैं समझता/समझती हूँ और सहमत हूँ'
    : 'I understand and agree';

/// Owns language, current step, mute and voice availability for
/// one voice-guided screen. Screens call [goTo] when a field
/// gains focus so guidance follows the user; the panel's
/// Replay/Mute/Skip call the same controller.
class VoiceGuideController extends ChangeNotifier {
  VoiceGuideController({required this.steps, VoiceHelpTts? tts})
    : _tts = tts ?? SystemVoiceHelpTts();

  final List<VoiceGuideStep> steps;
  final VoiceHelpTts _tts;

  /// Null until the user picks Hindi/English — fields stay
  /// hidden until then (language first).
  String? language;
  int stepIndex = 0;
  bool muted = false;
  bool dismissed = false;
  bool voiceUnavailable = false;
  int _speakRun = 0;

  VoiceGuideStep get step => steps[stepIndex];
  bool get hindi => language == 'hi';
  bool get isLastStep => stepIndex >= steps.length - 1;

  Future<void> chooseLanguage(String value) async {
    language = value;
    dismissed = false;
    notifyListeners();
    await _speakCurrent();
  }

  /// Move guidance to [id] (field focus, entering verify,
  /// showing the recovery code) and speak it unless muted.
  Future<void> goTo(String id) async {
    final index = steps.indexWhere((s) => s.id == id);
    if (index < 0) return;
    stepIndex = index;
    dismissed = false;
    notifyListeners();
    await _speakCurrent();
  }

  /// Skip this step's guidance; on the last step, close the
  /// panel (it can be reopened — text is never lost for good).
  Future<void> skip() async {
    if (isLastStep) {
      dismissed = true;
      _speakRun++;
      notifyListeners();
      await _tts.stop();
      return;
    }
    stepIndex++;
    notifyListeners();
    await _speakCurrent();
  }

  /// Explicit replay always speaks, even if muted (tapping
  /// Replay is the user asking for voice again).
  Future<void> replay() async {
    muted = false;
    dismissed = false;
    notifyListeners();
    await _speakCurrent();
  }

  Future<void> toggleMute() async {
    muted = !muted;
    if (muted) _speakRun++;
    notifyListeners();
    if (muted) await _tts.stop();
  }

  Future<void> stop() async {
    _speakRun++;
    await _tts.stop();
  }

  Future<void> _speakCurrent() async {
    final lang = language;
    if (lang == null || muted) return;
    final run = ++_speakRun;
    await _tts.stop();
    if (run != _speakRun || muted) return;
    final locale = ttsLocaleFor(lang);
    // Honest fallback: no voice for this language on this
    // phone -> say so, keep the written step, speak nothing.
    final available = await _tts.languageAvailable(locale);
    if (run != _speakRun) return;
    if (!available) {
      voiceUnavailable = true;
      notifyListeners();
      return;
    }
    final ok = await _tts.speak(
      '${step.title(lang)}. ${step.body(lang)}',
      locale,
    );
    if (run != _speakRun) return;
    voiceUnavailable = !ok;
    notifyListeners();
  }

  @override
  void dispose() {
    _speakRun++;
    unawaited(_tts.stop());
    super.dispose();
  }
}

/// Hindi first, then English — same cards as Help.
class VoiceLanguageCards extends StatelessWidget {
  const VoiceLanguageCards({
    super.key,
    required this.onChoose,
    required this.keyPrefix,
  });
  final ValueChanged<String> onChoose;
  final String keyPrefix;

  Widget _card(
    BuildContext context, {
    required String keyName,
    required String language,
    required String title,
    required String subtitle,
  }) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: Key(keyName),
        onTap: () => onChoose(language),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
          child: Row(
            children: [
              const Icon(Icons.record_voice_over_outlined, size: 36),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: Theme.of(context).textTheme.headlineSmall,
                    ),
                    const SizedBox(height: 4),
                    Text(subtitle),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right, size: 28),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Choose your language / अपनी भाषा चुनें',
          key: Key('$keyPrefix-language-title'),
          style: Theme.of(context).textTheme.titleLarge,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 8),
        const Text(
          'Each step will be shown and spoken in this language.\n'
          'हर कदम इस भाषा में दिखेगा और सुनाई देगा।',
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: 20),
        _card(
          context,
          keyName: '$keyPrefix-lang-hi',
          language: 'hi',
          title: 'हिंदी',
          subtitle: 'कदम हिंदी में दिखेंगे और सुनाई देंगे',
        ),
        const SizedBox(height: 12),
        _card(
          context,
          keyName: '$keyPrefix-lang-en',
          language: 'en',
          title: 'English',
          subtitle: 'Steps shown and spoken in English',
        ),
      ],
    );
  }
}

/// Current step: written text always, voice when available,
/// Replay / Mute / Skip controls.
class VoiceGuidancePanel extends StatelessWidget {
  const VoiceGuidancePanel({
    super.key,
    required this.controller,
    required this.keyPrefix,
  });
  final VoiceGuideController controller;
  final String keyPrefix;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final language = controller.language;
        if (language == null) return const SizedBox.shrink();
        final hindi = controller.hindi;
        if (controller.dismissed) {
          return Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: Key('$keyPrefix-guide-reopen'),
              onPressed: controller.replay,
              icon: const Icon(Icons.record_voice_over_outlined),
              label: Text(hindi ? 'आवाज़ मार्गदर्शन' : 'Voice guide'),
            ),
          );
        }
        final step = controller.step;
        return Card(
          key: Key('$keyPrefix-guide-panel'),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              // Min: the panel lives in a bottom bar and must
              // never swallow the form above it.
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  hindi
                      ? 'कदम ${controller.stepIndex + 1} / ${controller.steps.length}'
                      : 'Step ${controller.stepIndex + 1} of ${controller.steps.length}',
                  style: Theme.of(context).textTheme.labelMedium,
                ),
                const SizedBox(height: 4),
                Text(
                  step.title(language),
                  key: Key('$keyPrefix-guide-title'),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 4),
                // Text always — voice never replaces the words.
                // Long steps (disclaimer) scroll inside the
                // panel instead of pushing the form away.
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 110),
                  child: SingleChildScrollView(
                    child: Text(
                      step.body(language),
                      key: Key('$keyPrefix-guide-text'),
                    ),
                  ),
                ),
                if (controller.voiceUnavailable) ...[
                  const SizedBox(height: 8),
                  Text(
                    hindi
                        ? 'इस फ़ोन पर हिंदी आवाज़ उपलब्ध नहीं है — '
                              'ऊपर लिखा कदम पढ़ सकते हैं।'
                        : 'No English voice on this phone — '
                              'you can read the step above.',
                    key: Key('$keyPrefix-voice-unavailable'),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton.icon(
                      key: Key('$keyPrefix-guide-replay'),
                      onPressed: controller.replay,
                      icon: const Icon(Icons.replay),
                      label: Text(hindi ? 'फिर सुनें' : 'Replay'),
                    ),
                    TextButton.icon(
                      key: Key('$keyPrefix-guide-mute'),
                      onPressed: controller.toggleMute,
                      icon: Icon(
                        controller.muted
                            ? Icons.volume_up_outlined
                            : Icons.volume_off_outlined,
                      ),
                      label: Text(
                        controller.muted
                            ? (hindi ? 'आवाज़ चालू करें' : 'Unmute')
                            : (hindi ? 'आवाज़ बंद करें' : 'Mute'),
                      ),
                    ),
                    TextButton.icon(
                      key: Key('$keyPrefix-guide-skip'),
                      onPressed: controller.skip,
                      icon: const Icon(Icons.skip_next_outlined),
                      label: Text(hindi ? 'छोड़ें' : 'Skip'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Disclaimer text (always visible) + acknowledgement checkbox.
/// Creating an account — by form or Google — and creating an
/// ID stay disabled until this is ticked.
class DisclaimerAck extends StatelessWidget {
  const DisclaimerAck({
    super.key,
    required this.language,
    required this.value,
    required this.onChanged,
    required this.checkboxKey,
    this.helperText,
    this.compact = false,
  });
  final String language;
  final bool value;
  final ValueChanged<bool> onChanged;
  final Key checkboxKey;
  final String? helperText;

  /// Compact (sign-in screen): checkbox + Read button opening
  /// the full disclaimer, so returning users still see the
  /// password fields and Forgot links without scrolling.
  /// Create/SetupId always show the full text inline.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final hindi = language == 'hi';
    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Checkbox(
                key: checkboxKey,
                value: value,
                onChanged: (v) => onChanged(v ?? false),
              ),
              Expanded(child: Text(disclaimerAckLabel(language))),
              TextButton(
                key: const Key('disclaimer-read'),
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (context) => AlertDialog(
                    title: Text(
                      hindi
                          ? 'शुरू करने से पहले समझें'
                          : 'Please understand first',
                    ),
                    content: SingleChildScrollView(
                      child: Text(disclaimerText(language)),
                    ),
                    actions: [
                      FilledButton(
                        onPressed: () => Navigator.pop(context),
                        child: Text(hindi ? 'ठीक है' : 'OK'),
                      ),
                    ],
                  ),
                ),
                child: Text(hindi ? 'पढ़ें' : 'Read'),
              ),
            ],
          ),
          if (helperText != null)
            Text(helperText!, style: Theme.of(context).textTheme.bodySmall),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          hindi ? 'शुरू करने से पहले समझें' : 'Please understand first',
          style: Theme.of(context).textTheme.titleSmall,
        ),
        const SizedBox(height: 4),
        Text(
          disclaimerText(language),
          style: Theme.of(context).textTheme.bodySmall,
        ),
        if (helperText != null) ...[
          const SizedBox(height: 4),
          Text(helperText!, style: Theme.of(context).textTheme.bodySmall),
        ],
        CheckboxListTile(
          key: checkboxKey,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: value,
          onChanged: (v) => onChanged(v ?? false),
          title: Text(disclaimerAckLabel(language)),
        ),
      ],
    );
  }
}
