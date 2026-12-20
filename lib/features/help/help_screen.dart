import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../app/app_state.dart';
import '../../app/app_version.dart';
import '../../data/api_client.dart';
import '../../data/auth/auth_models.dart';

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
        ],
      ),
    );
  }
}

class BugReportScreen extends StatefulWidget {
  const BugReportScreen({super.key, required this.state});
  final AppState state;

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
        title: _title.text.trim(),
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
      appBar: AppBar(title: const Text('Report a bug')),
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
