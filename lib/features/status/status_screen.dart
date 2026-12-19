import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/feature_gaps.dart';

/// Status palette (index is what travels on the wire).
const statusColors = <Color>[
  Color(0xFFB45309),
  Color(0xFF065F46),
  Color(0xFF1E40AF),
  Color(0xFF7C2D12),
  Color(0xFF581C87),
  Color(0xFF831843),
  Color(0xFF134E4A),
  Color(0xFF111827),
];

String _ago(int ms) {
  final diff = DateTime.now().millisecondsSinceEpoch - ms;
  final mins = diff ~/ 60000;
  if (mins < 1) return 'just now';
  if (mins < 60) return '${mins}m ago';
  return '${mins ~/ 60}h ago';
}

/// 24-hour Status with audience privacy: shared only with the
/// contacts/groups the author picks, encrypted into those rooms,
/// gone everywhere after 24 hours. No public feed, no server copy.
class StatusScreen extends StatefulWidget {
  const StatusScreen({super.key, required this.state});
  final AppState state;

  @override
  State<StatusScreen> createState() => _StatusScreenState();
}

class _StatusScreenState extends State<StatusScreen> {
  List<StatusPost> _posts = const [];

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    widget.state.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final posts = await widget.state.statuses();
    if (mounted) setState(() => _posts = posts);
  }

  Future<void> _compose() async {
    final controller = TextEditingController();
    var audience = StatusAudience.contacts;
    var color = 0;
    final post = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: const Text('My status'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: statusColors[color],
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: TextField(
                    controller: controller,
                    maxLength: 700,
                    maxLines: 4,
                    style: const TextStyle(color: Colors.white, fontSize: 20),
                    decoration: const InputDecoration(
                      hintText: 'Type a status…',
                      hintStyle: TextStyle(color: Colors.white70),
                      border: InputBorder.none,
                      counterStyle: TextStyle(color: Colors.white70),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  children: [
                    for (var i = 0; i < statusColors.length; i++)
                      InkWell(
                        onTap: () => setLocal(() => color = i),
                        child: CircleAvatar(
                          radius: 16,
                          backgroundColor: statusColors[i],
                          child: color == i
                              ? const Icon(
                                  Icons.check,
                                  color: Colors.white,
                                  size: 16,
                                )
                              : null,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<StatusAudience>(
                  initialValue: audience,
                  decoration: const InputDecoration(
                    labelText: 'Who can see this',
                    helperText:
                        'Only people you already chat with. '
                        'Disappears after 24 hours.',
                  ),
                  items: [
                    for (final a in StatusAudience.values)
                      DropdownMenuItem(value: a, child: Text(a.label)),
                  ],
                  onChanged: (v) => setLocal(() => audience = v ?? audience),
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
              child: const Text('Post status'),
            ),
          ],
        ),
      ),
    );
    if (post != true || !mounted) return;
    try {
      await widget.state.postStatus(
        controller.text,
        audience: audience,
        color: color,
      );
      await _load();
    } on StateError catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.message)));
      }
    }
  }

  Future<void> _view(StatusPost post) async {
    await widget.state.markStatusSeen(post);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: statusColors[post.color.clamp(0, 7)],
        title: Text(
          '${post.mine ? 'My status' : post.authorName} · ${_ago(post.createdAt)}',
          style: const TextStyle(color: Colors.white, fontSize: 14),
        ),
        content: Text(
          post.text,
          style: const TextStyle(color: Colors.white, fontSize: 24),
        ),
        actions: [
          if (post.mine)
            TextButton(
              onPressed: () async {
                await widget.state.deleteStatus(post);
                if (context.mounted) Navigator.pop(context);
                await _load();
              },
              child: const Text(
                'Delete',
                style: TextStyle(color: Colors.white),
              ),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final mine = _posts.where((p) => p.mine).toList();
    final others = _posts.where((p) => !p.mine).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('Status')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _compose,
        icon: const Icon(Icons.add),
        label: const Text('My status'),
      ),
      body: ListView(
        children: [
          const ListTile(
            leading: Icon(Icons.lock_clock),
            title: Text('24-hour status, your audience only'),
            subtitle: Text(
              'Shared encrypted with the contacts or groups you '
              'choose — never public, never stored on a server, '
              'gone after 24 hours.',
            ),
          ),
          if (mine.isNotEmpty) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Text(
                'MY STATUS',
                style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12),
              ),
            ),
            for (final p in mine) _tile(p),
          ],
          if (others.isNotEmpty) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Text(
                'RECENT UPDATES',
                style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12),
              ),
            ),
            for (final p in others) _tile(p),
          ],
          if (_posts.isEmpty)
            const Padding(
              padding: EdgeInsets.all(32),
              child: Center(
                child: Text(
                  'No statuses yet. Tap My status to post one '
                  'for the next 24 hours.',
                  textAlign: TextAlign.center,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _tile(StatusPost p) => ListTile(
    leading: CircleAvatar(
      radius: 26,
      backgroundColor: statusColors[p.color.clamp(0, 7)],
      child: Text(
        p.authorName.characters.firstOrNull?.toUpperCase() ?? '?',
        style: const TextStyle(color: Colors.white),
      ),
    ),
    title: Text(p.mine ? 'My status' : p.authorName),
    subtitle: Text(
      '${p.text} · ${_ago(p.createdAt)}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    ),
    trailing: p.seen ? null : const Badge(label: Text('new')),
    onTap: () => _view(p),
  );
}
