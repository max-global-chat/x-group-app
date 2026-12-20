import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../../data/business_tools.dart';

void toolsSnack(BuildContext context, String text) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
}

Future<void> copyToolsText(
  BuildContext context,
  String text,
  String what,
) async {
  await Clipboard.setData(ClipboardData(text: text));
  if (context.mounted) toolsSnack(context, '$what copied');
}

Future<void> shareToolsText(String text) =>
    SharePlus.instance.share(ShareParams(text: text));

Future<bool> confirmToolsDelete(BuildContext context, String what) async {
  final yes = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('Delete $what?'),
      content: const Text('This removes it from this phone only.'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Delete'),
        ),
      ],
    ),
  );
  return yes == true;
}

/// Loads [BusinessToolsData] once, rebuilds on save. Every
/// mutation goes through [save] so the phone copy is always the
/// one on screen (no "saved" claim without a write).
mixin ToolsDataState<T extends StatefulWidget> on State<T> {
  BusinessToolsStore get store;
  BusinessToolsData? data;
  bool saving = false;

  @override
  void initState() {
    super.initState();
    store.load().then((loaded) {
      if (mounted) setState(() => data = loaded);
    });
  }

  Future<void> save(BusinessToolsData next, [String? message]) async {
    setState(() {
      data = next;
      saving = true;
    });
    try {
      await store.save(next);
      if (message != null && mounted) toolsSnack(context, message);
    } catch (_) {
      if (mounted) {
        toolsSnack(context, 'Could not save on this phone. Try again.');
      }
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Widget loadingBody() => const Center(child: CircularProgressIndicator());
}

class ToolsNote extends StatelessWidget {
  const ToolsNote(this.text, {super.key, this.icon = Icons.info_outline});
  final String text;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20),
          const SizedBox(width: 10),
          Expanded(child: Text(text)),
        ],
      ),
    );
  }
}
