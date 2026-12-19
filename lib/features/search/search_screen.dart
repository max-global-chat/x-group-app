import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/api_client.dart';
import '../../data/feature_gaps.dart';
import '../../data/models.dart';
import '../home/home_screen.dart';

/// People search (backend, public fields) + message search
/// (THIS phone's decrypted history only — the query and results
/// never leave the device, unlike cloud search).
class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key, required this.state});
  final AppState state;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final _query = TextEditingController();
  Timer? _debounce;
  List<Person> _results = const [];
  String? _error;
  bool _loading = false;
  bool _messagesMode = false;
  MessageSearchKind _kind = MessageSearchKind.all;
  List<(Message, String)> _messageResults = const [];

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(
      Duration(milliseconds: _messagesMode ? 200 : 350),
      () => _messagesMode ? _searchMessages() : _search(value),
    );
  }

  Future<void> _searchMessages() async {
    final results = await widget.state.searchMessages(_query.text, kind: _kind);
    if (!mounted) return;
    setState(() => _messageResults = results);
  }

  Future<void> _search(String value) async {
    if (value.trim().length < 2) {
      setState(() {
        _results = const [];
        _error = null;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final results = await widget.state.api.searchPeople(value);
      if (!mounted) return;
      setState(() => _results = results);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Search')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
            child: SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('People')),
                ButtonSegment(value: true, label: Text('Messages')),
              ],
              selected: {_messagesMode},
              onSelectionChanged: (v) {
                setState(() => _messagesMode = v.first);
                if (_messagesMode) _searchMessages();
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _query,
              autofocus: true,
              onChanged: _onChanged,
              decoration: InputDecoration(
                hintText: _messagesMode
                    ? 'Search your messages (on this phone only)'
                    : 'Name, @username or code',
                prefixIcon: const Icon(Icons.search),
              ),
            ),
          ),
          if (_messagesMode)
            SizedBox(
              height: 44,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                children: [
                  for (final (kind, label) in const [
                    (MessageSearchKind.all, 'All'),
                    (MessageSearchKind.media, 'Media & files'),
                    (MessageSearchKind.links, 'Links'),
                    (MessageSearchKind.starred, 'Starred'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(label),
                        selected: _kind == kind,
                        onSelected: (_) {
                          setState(() => _kind = kind);
                          _searchMessages();
                        },
                      ),
                    ),
                ],
              ),
            ),
          if (_loading) const LinearProgressIndicator(),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          Expanded(
            child: _messagesMode
                ? _messageResults.isEmpty
                      ? const Center(
                          child: Text(
                            'No messages match. Search runs only '
                            'on this phone.',
                          ),
                        )
                      : ListView.builder(
                          itemCount: _messageResults.length,
                          itemBuilder: (context, i) {
                            final (m, chatTitle) = _messageResults[i];
                            final t = DateTime.fromMillisecondsSinceEpoch(
                              m.createdAt,
                            );
                            return ListTile(
                              leading: Icon(
                                m.hasMedia
                                    ? Icons.attach_file
                                    : m.starred
                                    ? Icons.star
                                    : Icons.chat_bubble_outline,
                              ),
                              title: Text(
                                m.body.isNotEmpty
                                    ? m.body
                                    : (m.mediaName ?? 'Message'),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                '$chatTitle · ${m.sender} · '
                                '${t.day}/${t.month}/${t.year}',
                              ),
                              onTap: () async {
                                final chat = widget.state.chats
                                    .where((c) => c.id == m.chatId)
                                    .firstOrNull;
                                if (chat == null || !context.mounted) {
                                  return;
                                }
                                Navigator.of(context).pop();
                                await openChat(context, widget.state, chat);
                              },
                            );
                          },
                        )
                : _results.isEmpty
                ? const Center(
                    child: Text('Search by name, @username or 4-char code.'),
                  )
                : ListView.builder(
                    itemCount: _results.length,
                    itemBuilder: (context, i) {
                      final person = _results[i];
                      return ListTile(
                        leading: CircleAvatar(
                          child: Text(
                            person.displayName.characters.first.toUpperCase(),
                          ),
                        ),
                        title: Text(person.displayName),
                        subtitle: Text(
                          [
                            if (person.username != null) '@${person.username}',
                            if (person.code != null) person.code!,
                            if (person.country.isNotEmpty) person.country,
                          ].join(' · '),
                        ),
                        trailing: const Icon(Icons.chat_bubble_outline),
                        onTap: () async {
                          final chat = await widget.state.openDm(person);
                          if (!context.mounted) return;
                          Navigator.of(context).pop();
                          await openChat(context, widget.state, chat);
                        },
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
