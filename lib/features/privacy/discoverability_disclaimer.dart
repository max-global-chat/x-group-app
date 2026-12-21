import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/discoverability.dart';

/// The mandatory-discoverability disclaimer, identical in ID
/// setup, post-signup onboarding, the existing-user one-time
/// notice and Privacy. With [onChanged] it is an acknowledgement
/// checkbox the caller requires before continuing; without it,
/// it is always-on information only — there is no switch.
class DiscoverabilityDisclaimerCard extends StatelessWidget {
  const DiscoverabilityDisclaimerCard({
    super.key,
    required this.language,
    this.checked = true,
    this.onChanged,
  });

  final String language;

  /// Acknowledgement checkbox state (ignored when [onChanged]
  /// is null: the disclaimer was already acknowledged).
  final bool checked;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.person_search, color: scheme.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    DiscoverabilityDisclaimer.title(language),
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(DiscoverabilityDisclaimer.body(language)),
            if (onChanged != null)
              CheckboxListTile(
                key: const Key('discoverability-ack'),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(DiscoverabilityDisclaimer.ackLabel(language)),
                value: checked,
                onChanged: (v) => onChanged!(v ?? false),
              )
            else
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  children: [
                    Icon(Icons.check_circle, size: 18, color: scheme.primary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(DiscoverabilityDisclaimer.alwaysOn(language)),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// One-time notice for existing users who predate mandatory
/// discoverability. Shown once (until acknowledged) after the
/// permission/setup gates; acknowledging persists the flag so
/// it never shows again, including across settings reset and
/// backup/restore.
class DiscoverabilityNoticeScreen extends StatefulWidget {
  const DiscoverabilityNoticeScreen({
    super.key,
    required this.state,
    required this.onDone,
  });
  final AppState state;
  final VoidCallback onDone;

  @override
  State<DiscoverabilityNoticeScreen> createState() =>
      _DiscoverabilityNoticeScreenState();
}

class _DiscoverabilityNoticeScreenState
    extends State<DiscoverabilityNoticeScreen> {
  bool _ack = false;
  bool _busy = false;

  Future<void> _continue() async {
    if (!_ack || _busy) return;
    setState(() => _busy = true);
    await widget.state.acknowledgeDiscoverabilityDisclaimer();
    if (mounted) widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    final language = widget.state.effectiveLanguage;
    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const SizedBox(height: 16),
            Image.asset('assets/logo.png', width: 88, height: 88),
            const SizedBox(height: 20),
            DiscoverabilityDisclaimerCard(
              language: language,
              checked: _ack,
              onChanged: (v) => setState(() => _ack = v),
            ),
            const SizedBox(height: 20),
            FilledButton(
              key: const Key('discoverability-continue'),
              onPressed: _ack && !_busy ? _continue : null,
              child: Text(DiscoverabilityDisclaimer.continueLabel(language)),
            ),
          ],
        ),
      ),
    );
  }
}
