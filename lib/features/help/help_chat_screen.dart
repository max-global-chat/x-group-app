import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/help_chat.dart';
import '../../data/voice_help.dart';
import '../account/account_hub_screen.dart';
import '../privacy/privacy_settings_screen.dart';
import '../settings/settings_screen.dart';
import 'help_screen.dart';

/// Chat-style help. First choose Hindi or English (persisted
/// as the app language, so UI + voice both follow), then pick
/// an issue chip or type it. The bot replies with step-by-step
/// instructions in the chosen language, a button that opens
/// the exact settings screen, and voice playback.
///
/// No recovery-code UI exists; recovery questions guide to
/// signing in with the same Google/email. The 4-digit
/// settings code is viewable only behind its gate in
/// Settings.
class HelpChatScreen extends StatefulWidget {
  const HelpChatScreen({
    super.key,
    required this.state,
    this.tts,
    this.initialLanguage,
  });
  final AppState state;
  final VoiceHelpTts? tts;

  /// Language already chosen on the Help screen ('hi'/'en'):
  /// skip the picker and start in that language. Null (opened
  /// directly) keeps the language-first picker.
  final String? initialLanguage;

  @override
  State<HelpChatScreen> createState() => _HelpChatScreenState();
}

class _Msg {
  _Msg.bot(this.text, {this.topicId}) : mine = false;
  _Msg.mine(this.text) : mine = true, topicId = null;
  final String text;
  final bool mine;
  final String? topicId; // bot answer for a topic (or 'other')
}

class _HelpChatScreenState extends State<HelpChatScreen> {
  late final VoiceHelpTts _tts = widget.tts ?? SystemVoiceHelpTts();
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final _messages = <_Msg>[];
  String? _language; // 'hi' | 'en', chosen first

  @override
  void initState() {
    super.initState();
    final initial = widget.initialLanguage;
    if (initial == 'hi' || initial == 'en') {
      _language = initial;
      _messages.add(_Msg.bot(_greeting(initial!)));
    }
  }

  String _greeting(String language) => language == 'hi'
      ? 'नमस्ते! मैं आपकी मदद करूँगा। नीचे अपनी समस्या चुनें, '
            'या लिखकर भेजें — जैसे "पासवर्ड भूल गया"।'
      : 'Hello! I will help you. Pick your issue below, '
            'or type it — for example "reset password".';
  bool _speaking = false;
  int _runId = 0;

  bool get _hindi => _language == 'hi';

  @override
  void dispose() {
    _runId++;
    unawaited(_tts.stop());
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _chooseLanguage(String language) async {
    await widget.state.setLanguage(language);
    if (!mounted) return;
    setState(() {
      _language = language;
      _messages.add(_Msg.bot(_greeting(language)));
    });
    _toBottom();
  }

  void _toBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _ask(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty || _language == null) return;
    _input.clear();
    final topicId = matchHelpTopic(trimmed) ?? 'other';
    setState(() {
      _messages.add(_Msg.mine(trimmed));
      _messages.add(_Msg.bot(_answerText(topicId), topicId: topicId));
    });
    _toBottom();
  }

  String _answerText(String topicId) {
    if (topicId == 'other') {
      return _hindi
          ? 'माफ़ करें, यह समस्या मेरी सूची में नहीं है। नीचे से '
                'कोई विषय चुनें, या "रिपोर्ट भेजें" दबाकर हमें लिखें — '
                'आपको टिकट नंबर मिलेगा।'
          : 'Sorry, that issue is not in my list. Pick a topic '
                'below, or tap "Send a report" to write to us — '
                'you will get a ticket number.';
    }
    final topic = helpTopicById(topicId)!;
    final steps = topic.steps(_language!);
    return [
      topic.title(_language!),
      for (var i = 0; i < steps.length; i++) '${i + 1}. ${steps[i]}',
    ].join('\n\n');
  }

  Future<void> _speak(String topicId) async {
    final topic = helpTopicById(topicId);
    if (topic == null) return;
    final run = ++_runId;
    setState(() => _speaking = true);
    for (final step in topic.steps(_language!)) {
      if (!mounted || run != _runId) return;
      final ok = await _tts.speak(step, ttsLocaleFor(_language!));
      if (!ok) break;
    }
    if (mounted && run == _runId) setState(() => _speaking = false);
  }

  Future<void> _stopSpeaking() async {
    _runId++;
    await _tts.stop();
    if (mounted) setState(() => _speaking = false);
  }

  /// Exact screen for each topic.
  Widget _targetFor(String topicId) {
    final state = widget.state;
    return switch (topicId) {
      'reset-password' => SettingsScreen(
        state: state,
        focusSection: SettingsSection.account,
      ),
      'change-password' => SettingsScreen(
        state: state,
        focusSection: state.accountUsername == null
            ? SettingsSection.account
            : SettingsSection.password,
      ),
      'username' => AccountHubScreen(state: state),
      'notifications-battery' => SettingsScreen(
        state: state,
        focusSection: SettingsSection.notifications,
      ),
      // Create/join starts from Home's + button.
      'group-create-join' => const SizedBox.shrink(),
      'gallery-toggle' => SettingsScreen(
        state: state,
        focusSection: SettingsSection.storage,
      ),
      'app-lock' => PrivacySettingsScreen(state: state),
      'settings-reset-code' => SettingsScreen(
        state: state,
        focusSection: SettingsSection.resetCode,
      ),
      _ => BugReportScreen(state: state),
    };
  }

  String _openLabel(String topicId) {
    if (topicId == 'other') {
      return _hindi ? 'रिपोर्ट भेजें' : 'Send a report';
    }
    return _hindi ? 'वह स्क्रीन खोलें' : 'Open that screen';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _language == null
              ? 'Help / सहायता'
              : (_hindi ? 'सहायता चैट' : 'Help chat'),
        ),
      ),
      body: _language == null ? _languagePicker() : _chat(),
    );
  }

  Widget _languagePicker() {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Icon(Icons.support_agent, size: 56),
          const SizedBox(height: 16),
          const Text(
            'Choose your language\nअपनी भाषा चुनें',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          const Text(
            'Help, instructions and voice will use this language. '
            'It also becomes your app language.\n'
            'सहायता, निर्देश और आवाज़ इसी भाषा में होंगे। '
            'यह आपके ऐप की भाषा भी बन जाएगी।',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 24),
          FilledButton(
            key: const Key('help-lang-hi'),
            onPressed: () => _chooseLanguage('hi'),
            child: const Text('हिन्दी (Hindi)'),
          ),
          const SizedBox(height: 12),
          FilledButton.tonal(
            key: const Key('help-lang-en'),
            onPressed: () => _chooseLanguage('en'),
            child: const Text('English'),
          ),
        ],
      ),
    );
  }

  Widget _chat() {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      children: [
        Expanded(
          child: ListView.builder(
            controller: _scroll,
            padding: const EdgeInsets.all(16),
            itemCount: _messages.length,
            itemBuilder: (context, i) {
              final msg = _messages[i];
              return Align(
                alignment: msg.mine
                    ? Alignment.centerRight
                    : Alignment.centerLeft,
                child: Container(
                  key: Key('help-msg-$i'),
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(12),
                  constraints: BoxConstraints(
                    maxWidth: MediaQuery.sizeOf(context).width * 0.85,
                  ),
                  decoration: BoxDecoration(
                    color: msg.mine
                        ? scheme.primaryContainer
                        : scheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(msg.text),
                      if (msg.topicId != null) ...[
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 8,
                          children: [
                            FilledButton.icon(
                              key: Key('help-open-${msg.topicId}'),
                              onPressed: () {
                                if (msg.topicId == 'group-create-join') {
                                  Navigator.of(
                                    context,
                                  ).popUntil((r) => r.isFirst);
                                  return;
                                }
                                Navigator.of(context).push(
                                  MaterialPageRoute(
                                    builder: (_) => _targetFor(msg.topicId!),
                                  ),
                                );
                              },
                              icon: const Icon(Icons.open_in_new, size: 18),
                              label: Text(_openLabel(msg.topicId!)),
                            ),
                            if (msg.topicId != 'other')
                              OutlinedButton.icon(
                                key: Key('help-voice-${msg.topicId}'),
                                onPressed: _speaking
                                    ? _stopSpeaking
                                    : () => _speak(msg.topicId!),
                                icon: Icon(
                                  _speaking ? Icons.stop : Icons.volume_up,
                                  size: 18,
                                ),
                                label: Text(
                                  _speaking
                                      ? (_hindi ? 'रोकें' : 'Stop')
                                      : (_hindi ? 'सुनें' : 'Listen'),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final topic in voiceHelpTopics)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ActionChip(
                      key: Key('help-chip-${topic.id}'),
                      label: Text(topic.title(_language!)),
                      onPressed: () => _ask(topic.title(_language!)),
                    ),
                  ),
                ActionChip(
                  key: const Key('help-chip-other'),
                  label: Text(_hindi ? 'अन्य समस्या' : 'Other issue'),
                  onPressed: () =>
                      _ask(_hindi ? 'अन्य समस्या' : 'other issue xyz'),
                ),
              ],
            ),
          ),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('help-chat-input'),
                    controller: _input,
                    textInputAction: TextInputAction.send,
                    onSubmitted: _ask,
                    decoration: InputDecoration(
                      hintText: _hindi
                          ? 'अपनी समस्या लिखें…'
                          : 'Type your issue…',
                      border: const OutlineInputBorder(
                        borderRadius: BorderRadius.all(Radius.circular(24)),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  key: const Key('help-chat-send'),
                  onPressed: () => _ask(_input.text),
                  icon: const Icon(Icons.send),
                  tooltip: _hindi ? 'भेजें' : 'Send',
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
