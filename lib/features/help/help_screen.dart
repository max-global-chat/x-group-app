import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../app/app_state.dart';
import '../../app/app_version.dart';
import '../../data/api_client.dart';
import '../../data/auth/auth_models.dart';
import '../../data/help_center.dart';
import '../../data/help_questions.dart';
import '../../data/voice_help.dart';
import 'help_chat_screen.dart';
import 'voice_help_screen.dart';

/// Help, language-first: opening Help asks Hindi or English
/// (big cards) before anything else. Then the localized
/// question list appears; tapping a question expands the
/// written answer AND speaks it in the chosen language, with
/// stop/replay. Help chat + voice-guided help sit below the
/// questions. The chosen language persists as the app language.
class HelpScreen extends StatefulWidget {
  const HelpScreen({super.key, required this.state, this.tts});
  final AppState state;

  /// Injectable for tests; defaults to offline system TTS.
  final VoiceHelpTts? tts;

  @override
  State<HelpScreen> createState() => _HelpScreenState();
}

class _HelpScreenState extends State<HelpScreen> {
  String _query = '';

  /// Null until the user picks Hindi/English on this visit —
  /// language choice always comes first, every time Help opens.
  String? _language;
  String? _expandedId;
  String? _speakingId;
  bool _voiceUnavailable = false;
  int _speakRun = 0;

  VoiceHelpTts get _tts => widget.tts ?? SystemVoiceHelpTts();
  bool get _hindi => _language == 'hi';

  @override
  void dispose() {
    _speakRun++;
    _tts.stop();
    super.dispose();
  }

  Future<void> _choose(String language) async {
    await widget.state.setLanguage(language);
    if (!mounted) return;
    setState(() {
      _language = language;
      _expandedId = null;
      _query = '';
    });
  }

  Future<void> _speak(HelpQuestion q) async {
    final language = _language ?? 'en';
    final run = ++_speakRun;
    await _tts.stop();
    if (!mounted || run != _speakRun) return;
    setState(() {
      _speakingId = q.id;
      _voiceUnavailable = false;
    });
    final ok = await _tts.speak(q.answer(language), ttsLocaleFor(language));
    if (!mounted || run != _speakRun) return;
    setState(() {
      _speakingId = null;
      _voiceUnavailable = !ok;
    });
  }

  Future<void> _stop() async {
    _speakRun++;
    await _tts.stop();
    if (mounted) setState(() => _speakingId = null);
  }

  Widget _languageCard({
    required String keyName,
    required String language,
    required String title,
    required String subtitle,
  }) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: Key(keyName),
        onTap: () => _choose(language),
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

  Widget _languagePicker() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          'Choose your language / अपनी भाषा चुनें',
          key: const Key('help-language-title'),
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 8),
        const Text(
          'Questions and voice answers will be in this language.\n'
          'सवाल और आवाज़ में जवाब इसी भाषा में होंगे।',
        ),
        const SizedBox(height: 20),
        _languageCard(
          keyName: 'help-lang-hi',
          language: 'hi',
          title: 'हिंदी',
          subtitle: 'सवाल हिंदी में, जवाब सुनें हिंदी में',
        ),
        const SizedBox(height: 12),
        _languageCard(
          keyName: 'help-lang-en',
          language: 'en',
          title: 'English',
          subtitle: 'Questions in English, answers spoken in English',
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final language = _language;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          language == null
              ? 'Help & feedback / सहायता'
              : _hindi
              ? 'सहायता और प्रतिक्रिया'
              : 'Help & feedback',
        ),
        actions: [
          if (language != null)
            TextButton(
              key: const Key('help-change-language'),
              onPressed: () async {
                await _stop();
                if (mounted) setState(() => _language = null);
              },
              child: Text(_hindi ? 'English' : 'हिंदी'),
            ),
        ],
      ),
      body: language == null ? _languagePicker() : _questions(language),
    );
  }

  Widget _questions(String language) {
    final results = helpQuestions.where((q) => q.matches(_query)).toList();
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          key: const Key('faq-search'),
          decoration: InputDecoration(
            labelText: _hindi ? 'सहायता खोजें' : 'Search help',
            prefixIcon: const Icon(Icons.search),
          ),
          onChanged: (v) => setState(() => _query = v),
        ),
        const SizedBox(height: 8),
        Text(
          _hindi
              ? 'किसी सवाल पर दबाएँ — जवाब खुलेगा और हिंदी में सुनाई देगा।'
              : 'Tap a question — the answer opens and is spoken in English.',
          key: const Key('help-tap-hint'),
        ),
        if (_voiceUnavailable) ...[
          const SizedBox(height: 8),
          Text(
            _hindi
                ? 'इस फ़ोन पर हिंदी आवाज़ उपलब्ध नहीं है — जवाब नीचे पढ़ सकते हैं।'
                : 'No English voice on this phone — you can read the answer below.',
            key: const Key('help-voice-unavailable'),
          ),
        ],
        const SizedBox(height: 12),
        if (results.isEmpty)
          Text(
            _hindi
                ? 'कोई मेल नहीं। “पासवर्ड”, “Google” या “हटाएँ” आज़माएँ।'
                : 'No matches. Try “password”, “Google” or “delete”.',
          ),
        for (final q in results) ...[
          ListTile(
            key: Key('help-q-${q.id}'),
            contentPadding: EdgeInsets.zero,
            title: Text(q.question(language)),
            trailing: Icon(
              _expandedId == q.id
                  ? Icons.keyboard_arrow_up
                  : Icons.keyboard_arrow_down,
            ),
            onTap: () {
              if (_expandedId == q.id) {
                setState(() => _expandedId = null);
                _stop();
              } else {
                setState(() => _expandedId = q.id);
                _speak(q);
              }
            },
          ),
          if (_expandedId == q.id)
            Padding(
              padding: const EdgeInsets.fromLTRB(0, 0, 0, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(q.answer(language)),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      FilledButton.tonalIcon(
                        key: Key('help-replay-${q.id}'),
                        onPressed: () => _speak(q),
                        icon: const Icon(Icons.replay),
                        label: Text(_hindi ? 'फिर सुनें' : 'Replay'),
                      ),
                      const SizedBox(width: 12),
                      OutlinedButton.icon(
                        key: Key('help-stop-${q.id}'),
                        onPressed: _speakingId == q.id ? _stop : null,
                        icon: const Icon(Icons.stop),
                        label: Text(_hindi ? 'रोकें' : 'Stop'),
                      ),
                      if (_speakingId == q.id) ...[
                        const SizedBox(width: 12),
                        const Icon(Icons.volume_up, size: 20),
                      ],
                    ],
                  ),
                ],
              ),
            ),
        ],
        const Divider(height: 32),
        ListTile(
          key: const Key('help-chat-tile'),
          leading: const Icon(Icons.support_agent),
          title: Text(_hindi ? 'सहायता चैट' : 'Help chat'),
          subtitle: Text(
            _hindi
                ? 'अपनी समस्या चुनें या लिखें — कदम-दर-कदम मदद आवाज़ के साथ।'
                : 'Pick or type your issue — step-by-step help with voice.',
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => HelpChatScreen(
                state: widget.state,
                initialLanguage: language,
              ),
            ),
          ),
        ),
        ListTile(
          key: const Key('voice-help-tile'),
          leading: const Icon(Icons.record_voice_over_outlined),
          title: Text(_hindi ? 'आवाज़ से सहायता' : 'Voice-guided help'),
          subtitle: Text(
            _hindi
                ? 'पासवर्ड, सूचनाएँ, ग्रुप आदि कदम-दर-कदम सुनें।'
                : 'Hear step-by-step help: password, notifications, groups…',
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => VoiceHelpScreen(state: widget.state),
            ),
          ),
        ),
        const Divider(height: 32),
        ListTile(
          leading: const Icon(Icons.bug_report_outlined),
          title: Text(_hindi ? 'त्रुटि की रिपोर्ट करें' : 'Report a bug'),
          subtitle: Text(
            _hindi
                ? 'हो सके तो स्क्रीनशॉट जोड़ें। आपको टिकट नंबर मिलेगा।'
                : 'Add a screenshot if you can. You get a ticket number.',
          ),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => BugReportScreen(state: widget.state),
            ),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.feedback_outlined),
          title: Text(_hindi ? 'प्रतिक्रिया भेजें' : 'Send feedback'),
          subtitle: Text(
            _hindi
                ? 'विचार और सुझाव। आपको टिकट नंबर मिलेगा।'
                : 'Ideas and suggestions. You get a ticket number.',
          ),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) =>
                  BugReportScreen(state: widget.state, feedback: true),
            ),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.flag_outlined),
          title: Text(
            _hindi
                ? 'चैनल, ग्रुप या उपयोगकर्ता की रिपोर्ट करें'
                : 'Report a channel, group or user',
          ),
          subtitle: Text(
            _hindi
                ? 'स्पैम, धोखाधड़ी, परेशानी, नकल…'
                : 'Spam, scams, harassment, impersonation…',
          ),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => ChannelReportScreen(state: widget.state),
            ),
          ),
        ),
        const Divider(height: 32),
        ListTile(
          leading: const Icon(Icons.privacy_tip_outlined),
          title: const Text(HelpCenterContent.privacyTitle),
          subtitle: Text(
            _hindi
                ? 'क्या आपके फ़ोन पर रहता है, सर्वर क्या देखता है।'
                : 'What stays on your phone, what the server sees.',
          ),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => const LegalDocScreen(
                title: HelpCenterContent.privacyTitle,
                sections: HelpCenterContent.privacy,
              ),
            ),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.description_outlined),
          title: const Text(HelpCenterContent.termsTitle),
          subtitle: Text(
            _hindi
                ? 'उचित उपयोग, व्यवसाय उपकरण और भुगतान।'
                : 'Fair use, business tools and payments.',
          ),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => const LegalDocScreen(
                title: HelpCenterContent.termsTitle,
                sections: HelpCenterContent.terms,
              ),
            ),
          ),
        ),
        ListTile(
          leading: const Icon(Icons.info_outline),
          title: Text(_hindi ? 'ऐप जानकारी' : 'App info'),
          subtitle: const Text(AppVersion.label),
          onTap: () => Navigator.of(
            context,
          ).push(MaterialPageRoute(builder: (_) => const AppInfoScreen())),
        ),
      ],
    );
  }
}

/// Offline-readable privacy policy / terms of use.
class LegalDocScreen extends StatelessWidget {
  const LegalDocScreen({
    super.key,
    required this.title,
    required this.sections,
  });
  final String title;
  final List<LegalSection> sections;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          for (final section in sections) ...[
            Text(section.title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(section.body),
            const SizedBox(height: 20),
          ],
        ],
      ),
    );
  }
}

/// App info: version, what the app is/isn't, open-source
/// licences (libsignal is AGPL-3.0 — see repo LICENSE/NOTICE).
class AppInfoScreen extends StatelessWidget {
  const AppInfoScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('App info')),
      body: ListView(
        children: [
          const SizedBox(height: 24),
          Center(
            child: ExcludeSemantics(
              child: Image.asset('assets/logo.png', width: 96, height: 96),
            ),
          ),
          const SizedBox(height: 12),
          const Center(
            child: Text(
              'X Group',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
            ),
          ),
          const Center(child: Text(AppVersion.label)),
          const SizedBox(height: 16),
          for (final (label, value) in HelpCenterContent.appInfoFacts)
            ListTile(title: Text(label), subtitle: Text(value)),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.code_outlined),
            title: const Text('Open-source licences'),
            subtitle: const Text('Including Signal libsignal (AGPL-3.0).'),
            onTap: () => showLicensePage(
              context: context,
              applicationName: 'X Group',
              applicationVersion: AppVersion.full,
            ),
          ),
        ],
      ),
    );
  }
}

/// Report a channel/group/user. Goes through the support-ticket
/// route (real ticket number, or an honest error if the server
/// update is not deployed) and is kept in a local log either way.
class ChannelReportScreen extends StatefulWidget {
  const ChannelReportScreen({super.key, required this.state});
  final AppState state;

  @override
  State<ChannelReportScreen> createState() => _ChannelReportScreenState();
}

class _ChannelReportScreenState extends State<ChannelReportScreen> {
  ReportTarget _target = ReportTarget.group;
  String _reason = reportReasons.first;
  final _name = TextEditingController();
  final _details = TextEditingController();
  final _email = TextEditingController();
  List<ChannelReport> _past = const [];
  bool _busy = false;
  String? _error;
  String? _ticketId;

  ReportLog get _log =>
      ReportLog(get: widget.state.db.setting, set: widget.state.db.setSetting);

  @override
  void initState() {
    super.initState();
    _log.load().then((reports) {
      if (mounted) setState(() => _past = reports);
    });
  }

  @override
  void dispose() {
    _name.dispose();
    _details.dispose();
    _email.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    var report = ChannelReport(
      id: 'report-${DateTime.now().millisecondsSinceEpoch}',
      target: _target,
      targetName: _name.text.trim(),
      reason: _reason,
      details: _details.text.trim(),
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    final problem = report.validate();
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ticket = await widget.state.api.submitBugReport(
        title: report.ticketTitle,
        description: report.ticketDescription,
        contactEmail: _email.text.trim().isEmpty ? null : _email.text.trim(),
        appVersion: AppVersion.full,
      );
      report = report.copyWith(ticketId: ticket);
      _past = await _log.add(report);
      if (mounted) setState(() => _ticketId = ticket);
    } on ApiException catch (e) {
      // Keep the local record so the report is not lost, but
      // say plainly that it has NOT reached us yet.
      _past = await _log.add(report);
      if (mounted) {
        setState(
          () => _error = e.statusCode == 404
              ? 'Reports will reach us once the server update is '
                    'deployed. Your report is saved on this phone '
                    'below — please send it again later.'
              : 'Could not send (${e.message}). Your report is '
                    'saved on this phone below — please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Report')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          if (_ticketId != null) ...[
            const Icon(Icons.check_circle, color: Colors.green, size: 48),
            const SizedBox(height: 12),
            Text(
              'Thanks — your report ticket is $_ticketId. '
              'Quote it if you follow up.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Done'),
            ),
          ] else ...[
            const Text(
              'Tell us about a channel, group or user breaking '
              'the rules. Only what you type here is sent — '
              'your encrypted messages are never included.',
            ),
            const SizedBox(height: 16),
            SegmentedButton<ReportTarget>(
              segments: [
                for (final t in ReportTarget.values)
                  ButtonSegment(value: t, label: Text(t.label)),
              ],
              selected: {_target},
              onSelectionChanged: (s) => setState(() => _target = s.first),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('report-target'),
              controller: _name,
              maxLength: 200,
              decoration: InputDecoration(
                labelText: '${_target.label} name, @username or link',
              ),
            ),
            DropdownButtonFormField<String>(
              key: const Key('report-reason'),
              initialValue: _reason,
              decoration: const InputDecoration(labelText: 'Reason'),
              items: [
                for (final r in reportReasons)
                  DropdownMenuItem(value: r, child: Text(r)),
              ],
              onChanged: (v) =>
                  setState(() => _reason = v ?? reportReasons.first),
            ),
            TextField(
              controller: _details,
              maxLines: 4,
              maxLength: 2000,
              decoration: const InputDecoration(
                labelText: 'What happened? (optional)',
              ),
            ),
            TextField(
              controller: _email,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(
                labelText: 'Contact email (optional)',
                helperText: 'Only used to reply about this report.',
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
            const SizedBox(height: 16),
            FilledButton(
              onPressed: _busy ? null : _submit,
              child: Text(_busy ? 'Sending…' : 'Send report'),
            ),
          ],
          if (_past.isNotEmpty) ...[
            const Divider(height: 40),
            Text(
              'Reports from this phone',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            for (final report in _past)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.flag_outlined),
                title: Text('${report.target.label}: ${report.targetName}'),
                subtitle: Text(
                  '${report.reason} · '
                  '${report.ticketId == null ? 'not sent yet' : 'ticket ${report.ticketId}'}',
                ),
              ),
          ],
        ],
      ),
    );
  }
}

class BugReportScreen extends StatefulWidget {
  const BugReportScreen({
    super.key,
    required this.state,
    this.feedback = false,
  });
  final AppState state;

  /// True = general feedback/ideas, false = bug report. Both
  /// use the same support-ticket route; feedback is tagged so
  /// it is not mistaken for a defect.
  final bool feedback;

  @override
  State<BugReportScreen> createState() => _BugReportScreenState();
}

class _BugReportScreenState extends State<BugReportScreen> {
  final _title = TextEditingController();
  final _description = TextEditingController();
  final _email = TextEditingController();
  List<int>? _screenshot;
  bool _busy = false;
  String? _error;
  String? _ticketId;

  @override
  void dispose() {
    _title.dispose();
    _description.dispose();
    _email.dispose();
    super.dispose();
  }

  Future<void> _pickScreenshot() async {
    final picked = await ImagePicker().pickImage(source: ImageSource.gallery);
    if (picked == null) return;
    final bytes = await picked.readAsBytes();
    setState(() => _screenshot = bytes);
  }

  Future<void> _submit() async {
    final draft = BugReportDraft(
      title: _title.text,
      description: _description.text,
      contactEmail: _email.text,
      screenshotBytes: _screenshot?.length,
    );
    final problem = draft.validate();
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ticket = await widget.state.api.submitBugReport(
        title: widget.feedback
            ? '[Feedback] ${_title.text.trim()}'.substring(
                0,
                '[Feedback] ${_title.text.trim()}'.length.clamp(0, 120),
              )
            : _title.text.trim(),
        description: _description.text.trim(),
        contactEmail: _email.text.trim().isEmpty ? null : _email.text.trim(),
        screenshotBase64: _screenshot == null
            ? null
            : base64Encode(_screenshot!),
        appVersion: AppVersion.full,
      );
      if (mounted) setState(() => _ticketId = ticket);
    } on ApiException catch (e) {
      if (mounted) {
        setState(
          () => _error = e.statusCode == 404
              ? 'Bug reports will work once the server update is '
                    'deployed. Please try again later.'
              : e.message,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.feedback ? 'Send feedback' : 'Report a bug'),
      ),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          if (_ticketId != null) ...[
            const Icon(Icons.check_circle, color: Colors.green, size: 48),
            const SizedBox(height: 12),
            Text(
              'Thanks — your ticket is $_ticketId. '
              'Quote it if you follow up.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Done'),
            ),
          ] else ...[
            TextField(
              controller: _title,
              maxLength: 120,
              decoration: const InputDecoration(
                labelText: 'Short title',
                hintText: 'e.g. Notification arrives late',
              ),
            ),
            TextField(
              controller: _description,
              maxLines: 6,
              maxLength: 4000,
              decoration: const InputDecoration(
                labelText: 'What happened?',
                hintText:
                    'What did you do, what did you expect, '
                    'what happened instead?',
              ),
            ),
            TextField(
              controller: _email,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(
                labelText: 'Contact email (optional)',
                helperText: 'Only used to reply about this ticket.',
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _busy ? null : _pickScreenshot,
              icon: const Icon(Icons.attach_file),
              label: Text(
                _screenshot == null
                    ? 'Attach screenshot'
                    : 'Screenshot attached '
                          '(${(_screenshot!.length / 1024).round()} KB)',
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
            const SizedBox(height: 16),
            FilledButton(
              onPressed: _busy ? null : _submit,
              child: Text(_busy ? 'Sending…' : 'Send report'),
            ),
          ],
        ],
      ),
    );
  }
}
