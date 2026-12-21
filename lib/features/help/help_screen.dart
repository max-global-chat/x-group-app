import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../app/app_state.dart';
import '../../app/app_version.dart';
import '../../data/api_client.dart';
import '../../data/auth/auth_models.dart';
import '../../data/help_center.dart';
import 'help_chat_screen.dart';
import 'voice_help_screen.dart';

/// Help: searchable FAQ + bug report with optional screenshot.
/// Reports get a ticket number; the admin is emailed via the
/// server queue (docs/AUTH.md).
class HelpScreen extends StatefulWidget {
  const HelpScreen({super.key, required this.state});
  final AppState state;

  @override
  State<HelpScreen> createState() => _HelpScreenState();
}

class _HelpScreenState extends State<HelpScreen> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final results = Faq.search(_query);
    return Scaffold(
      appBar: AppBar(title: const Text('Help & feedback')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            key: const Key('faq-search'),
            decoration: const InputDecoration(
              labelText: 'Search help',
              prefixIcon: Icon(Icons.search),
            ),
            onChanged: (v) => setState(() => _query = v),
          ),
          const SizedBox(height: 12),
          ListTile(
            key: const Key('help-chat-tile'),
            leading: const Icon(Icons.support_agent),
            title: const Text('Help chat / सहायता चैट'),
            subtitle: const Text(
              'Choose Hindi or English, then pick or type your '
              'issue — step-by-step help with voice.',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => HelpChatScreen(state: widget.state),
              ),
            ),
          ),
          ListTile(
            key: const Key('voice-help-tile'),
            leading: const Icon(Icons.record_voice_over_outlined),
            title: Text(
              widget.state.effectiveLanguage == 'hi'
                  ? 'आवाज़ से सहायता'
                  : 'Voice-guided help',
            ),
            subtitle: Text(
              widget.state.effectiveLanguage == 'hi'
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
          const Divider(height: 24),
          if (results.isEmpty)
            const Text('No matches. Try “password”, “Google” or “delete”.'),
          for (final entry in results)
            ExpansionTile(
              title: Text(entry.question),
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(entry.answer),
                  ),
                ),
              ],
            ),
          const Divider(height: 32),
          ListTile(
            leading: const Icon(Icons.bug_report_outlined),
            title: const Text('Report a bug'),
            subtitle: const Text(
              'Add a screenshot if you can. You get a ticket number.',
            ),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => BugReportScreen(state: widget.state),
              ),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.feedback_outlined),
            title: const Text('Send feedback'),
            subtitle: const Text(
              'Ideas and suggestions. You get a ticket number.',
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
            title: const Text('Report a channel, group or user'),
            subtitle: const Text('Spam, scams, harassment, impersonation…'),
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
            subtitle: const Text(
              'What stays on your phone, what the server sees.',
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
            subtitle: const Text('Fair use, business tools and payments.'),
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
            title: const Text('App info'),
            subtitle: const Text(AppVersion.label),
            onTap: () => Navigator.of(
              context,
            ).push(MaterialPageRoute(builder: (_) => const AppInfoScreen())),
          ),
        ],
      ),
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
