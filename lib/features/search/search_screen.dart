import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/api_client.dart';
import '../../data/models.dart';
import '../home/home_screen.dart';

/// People search by name / @username / code against the live backend.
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
  List<Message> _messages = const [];
  String? _error;
  bool _loading = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () => _search(value));
  }

  Future<void> _search(String value) async {
    if (value.trim().length < 2) {
      setState(() {
        _results = const [];
        _messages = const [];
        _error = null;
      });
      return;
    }
    // On-device smart message search (from:/has:/is:/before:/after:).
    unawaited(
      widget.state.smartSearchMessages(value).then((hits) {
        if (mounted) setState(() => _messages = hits);
      }),
    );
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
      appBar: AppBar(title: const Text('Find people')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _query,
              autofocus: true,
              onChanged: _onChanged,
              decoration: const InputDecoration(
                hintText: 'People, or messages: from:sahil has:media is:pinned',
                prefixIcon: Icon(Icons.search),
              ),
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
          if (_messages.isNotEmpty)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 260),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: _messages.length,
                itemBuilder: (context, i) {
                  final m = _messages[i];
                  return ListTile(
                    leading: const Icon(Icons.chat_bubble_outline),
                    title: Text(
                      m.body.isEmpty ? (m.mediaName ?? 'Message') : m.body,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(m.sender),
                  );
                },
              ),
            ),
          Expanded(
            child: _results.isEmpty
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
