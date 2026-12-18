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
                hintText: 'Name, @username or code',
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
