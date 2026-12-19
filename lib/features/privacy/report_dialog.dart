import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/models.dart';
import '../../data/privacy/privacy_models.dart';

/// Report flow: reason + details + optional block. Returns true
/// when a report was filed. Honest copy: no central moderation
/// server exists — the report is kept on this phone, blocking
/// works immediately, group reports reach group admins E2EE.
Future<bool> showReportDialog(
  BuildContext context,
  AppState state, {
  required Chat chat,
  Message? message,
}) async {
  var reason = ReportRecord.reasons.first;
  var alsoBlock = chat.kind == ChatKind.dm;
  final details = TextEditingController();
  final filed = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: Text(
          message != null
              ? 'Report message'
              : chat.kind == ChatKind.group
              ? 'Report group'
              : 'Report ${chat.title}',
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'There is no central X Group moderation team to '
                'send this to. The report is saved on your phone, '
                'blocking works right away, and a group report '
                'also goes to the group admins, encrypted.',
              ),
              const SizedBox(height: 12),
              RadioGroup<String>(
                groupValue: reason,
                onChanged: (v) => setState(() => reason = v ?? reason),
                child: Column(
                  children: [
                    for (final r in ReportRecord.reasons)
                      RadioListTile<String>(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        value: r,
                        title: Text(r),
                      ),
                  ],
                ),
              ),
              TextField(
                controller: details,
                maxLines: 3,
                maxLength: 500,
                decoration: const InputDecoration(
                  labelText: 'Details (optional)',
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  message != null && chat.kind == ChatKind.group
                      ? 'Also block ${message.sender}'
                      : 'Also block',
                ),
                subtitle: const Text('They are not told.'),
                value: alsoBlock,
                onChanged: (v) => setState(() => alsoBlock = v),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Report'),
          ),
        ],
      ),
    ),
  );
  if (filed != true) return false;
  await state.report(
    chat: chat,
    reason: reason,
    details: details.text,
    message: message,
    alsoBlock: alsoBlock,
  );
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          alsoBlock ? 'Reported and blocked.' : 'Report saved on this phone.',
        ),
      ),
    );
  }
  return true;
}

Future<bool> confirmBlock(
  BuildContext context,
  AppState state,
  Chat chat,
) async {
  final blocked = state.isBlockedChat(chat);
  final sure = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(blocked ? 'Unblock ${chat.title}?' : 'Block ${chat.title}?'),
      content: Text(
        blocked
            ? 'They will be able to message you again.'
            : 'They will not be able to message you or see your '
                  'status. They are not told. Chat history stays '
                  'on your phone.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text(blocked ? 'Unblock' : 'Block'),
        ),
      ],
    ),
  );
  if (sure != true) return false;
  if (blocked) {
    final person = state.blocked
        .where((b) => b.pubkey == chat.peerPubkey)
        .firstOrNull;
    if (person != null) await state.unblock(person);
  } else {
    await state.blockChat(chat);
  }
  return true;
}
