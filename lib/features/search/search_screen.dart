import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/app_state.dart';
import '../../data/api_client.dart';
import '../../data/feature_gaps.dart';
import '../../data/models.dart';
import '../../data/privacy/privacy_database.dart';
import '../home/home_screen.dart';

/// Search with tabs: People (live backend) | Messages | Media |
/// Links | Docs (on-device, locked chats excluded). Optional
/// [chatId] scopes the on-device tabs to one chat.
class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key, required this.state, this.chatId});
  final AppState state;
  final String? chatId;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen>
    with SingleTickerProviderStateMixin {
  final _query = TextEditingController();
  Timer? _debounce;
  late final TabController _tabs = TabController(length: 5, vsync: this);
  List<Person> _people = const [];
  List<({Message message, String chatTitle})> _messages = const [];
  List<({Message message, String chatTitle})> _media = const [];
  List<({Message message, String chatTitle})> _docs = const [];
  List<({Message message, String chatTitle, List<String> links})> _links =
      const [];
  String? _error;
  bool _loading = false;

  /// Monotonic search generation: a slow earlier query must
  /// never overwrite a newer one's results (stale guard).
  int _generation = 0;
  String _peopleQuery = '';
  bool _peopleSearched = false;
  MessageSearchKind _kind = MessageSearchKind.all;

  @override
  void initState() {
    super.initState();
    _tabs.addListener(() {
      if (!_tabs.indexIsChanging) {
        setState(() {});
        _search(_query.text);
      }
    });
    _search('');
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    _tabs.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () => _search(value));
  }

  Future<void> _search(String value) async {
    final generation = ++_generation;
    bool stale() => !mounted || generation != _generation;
    final tab = _tabs.index;
    if (tab == 0) {
      if (value.trim().length < 2) {
        setState(() {
          _people = const [];
          _error = null;
          _peopleSearched = false;
          _loading = false;
        });
        return;
      }
      setState(() => _loading = true);
      try {
        final results = await widget.state.api.searchPeople(value);
        if (stale()) return;
        setState(() {
          _people = results;
          _error = null;
          _peopleQuery = value.trim();
          _peopleSearched = true;
        });
      } on ApiException catch (e) {
        if (!stale()) setState(() => _error = e.message);
      } finally {
        if (!stale()) setState(() => _loading = false);
      }
      return;
    }
    final db = widget.state.db;
    switch (tab) {
      case 1:
        // Smart operators (from:/has:/is:/before:/after:) run
        // on-device over recent messages; plain text uses the
        // indexed DB search. Locked chats excluded either way.
        if (RegExp(r'\b(from|has|is|before|after):').hasMatch(value)) {
          final hits = await widget.state.smartSearchMessages(value);
          final chats = {for (final c in await db.chats()) c.id: c};
          final r = [
            for (final m in hits)
              if ((widget.chatId == null || m.chatId == widget.chatId) &&
                  !(chats[m.chatId]?.lockedChat ?? false))
                (message: m, chatTitle: chats[m.chatId]?.title ?? ''),
          ];
          if (!stale()) setState(() => _messages = r);
        } else {
          final r = await db.searchMessages(
            value,
            chatId: widget.chatId,
            kind: _kind,
          );
          if (!stale()) setState(() => _messages = r);
        }
      case 2:
        final r = await db.searchFiles(
          'media',
          query: value,
          chatId: widget.chatId,
        );
        if (!stale()) setState(() => _media = r);
      case 3:
        final r = await db.searchLinks(query: value, chatId: widget.chatId);
        if (!stale()) setState(() => _links = r);
      case 4:
        final r = await db.searchFiles(
          'docs',
          query: value,
          chatId: widget.chatId,
        );
        if (!stale()) setState(() => _docs = r);
    }
  }

  Future<void> _openMessage(Message message) async {
    final chat = await widget.state.db.chat(message.chatId);
    if (chat == null || !mounted) return;
    await openChat(context, widget.state, chat, focusMessageId: message.id);
  }

  Future<void> _openLink(String link) async {
    final uri = Uri.tryParse(link);
    var ok = false;
    if (uri != null && (uri.scheme == 'https' || uri.scheme == 'http')) {
      try {
        ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      } catch (_) {
        ok = false;
      }
    }
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(widget.state.strings.couldNotOpenLink)),
      );
    }
  }

  String _when(int ms) =>
      widget.state.strings.shortDate(DateTime.fromMillisecondsSinceEpoch(ms));

  @override
  Widget build(BuildContext context) {
    final strings = widget.state.strings;
    return Scaffold(
      appBar: AppBar(
        title: Text(strings.search),
        bottom: TabBar(
          controller: _tabs,
          isScrollable: true,
          tabs: [
            Tab(text: strings.people),
            Tab(text: strings.messages),
            Tab(text: strings.media),
            Tab(text: strings.links),
            Tab(text: strings.docs),
          ],
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: _query,
              autofocus: true,
              onChanged: _onChanged,
              decoration: InputDecoration(
                hintText: strings.searchHint,
                prefixIcon: const Icon(Icons.search),
              ),
            ),
          ),
          if (_tabs.index == 1)
            SizedBox(
              height: 52,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                children: [
                  for (final (kind, label) in [
                    (MessageSearchKind.all, strings.all),
                    (MessageSearchKind.media, strings.mediaAndFiles),
                    (MessageSearchKind.links, strings.links),
                    (MessageSearchKind.starred, strings.starred),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        label: Text(label),
                        selected: _kind == kind,
                        onSelected: (_) {
                          setState(() => _kind = kind);
                          _search(_query.text);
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
            child: TabBarView(
              controller: _tabs,
              children: [
                _peopleTab(),
                _messagesTab(),
                _filesTab(_media, media: true),
                _linksTab(),
                _filesTab(_docs, media: false),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _empty(String text) => Center(
    child: Padding(padding: const EdgeInsets.all(24), child: Text(text)),
  );

  Widget _peopleTab() {
    final strings = widget.state.strings;
    if (_people.isEmpty) {
      if (_loading) return const Center(child: CircularProgressIndicator());
      return _empty(
        _peopleSearched
            ? strings.noPeopleFound(_peopleQuery)
            : strings.searchPeopleHint,
      );
    }
    return ListView.builder(
      itemCount: _people.length,
      itemBuilder: (context, i) {
        final person = _people[i];
        return ListTile(
          leading: CircleAvatar(
            child: Text(person.displayName.characters.first.toUpperCase()),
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
            final state = widget.state;
            if (person.pubkey == state.identity.publicKeyHex ||
                (person.username != null &&
                    person.username == state.effectiveUsername)) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('That is you. Use Saved messages for notes.'),
                ),
              );
              return;
            }
            try {
              final chat = await state.openDm(person);
              if (!context.mounted) return;
              Navigator.of(context).pop();
              await openChat(context, state, chat);
            } catch (e) {
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      '$e'
                          .replaceFirst('Bad state: ', '')
                          .replaceFirst('Invalid argument(s): ', ''),
                    ),
                  ),
                );
              }
            }
          },
        );
      },
    );
  }

  Widget _messagesTab() {
    final strings = widget.state.strings;
    if (_query.text.trim().isEmpty) {
      return _empty(strings.typeToSearchMessages);
    }
    if (_messages.isEmpty) return _empty(strings.noMessagesFound);
    return ListView.builder(
      itemCount: _messages.length,
      itemBuilder: (context, i) {
        final e = _messages[i];
        return ListTile(
          leading: const Icon(Icons.chat_bubble_outline),
          title: Text(
            e.message.body,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '${e.chatTitle} · ${e.message.sender} · ${_when(e.message.createdAt)}',
          ),
          onTap: () => _openMessage(e.message),
        );
      },
    );
  }

  Widget _filesTab(
    List<({Message message, String chatTitle})> items, {
    required bool media,
  }) {
    if (items.isEmpty) {
      final strings = widget.state.strings;
      return _empty(media ? strings.noMediaYet : strings.noDocumentsYet);
    }
    if (media) {
      return GridView.builder(
        padding: const EdgeInsets.all(4),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          mainAxisSpacing: 4,
          crossAxisSpacing: 4,
        ),
        itemCount: items.length,
        itemBuilder: (context, i) {
          final m = items[i].message;
          return Semantics(
            button: true,
            label:
                '${m.isVoice
                    ? 'voice note'
                    : m.isImage
                    ? 'photo'
                    : 'file'}'
                ', ${items[i].chatTitle}',
            excludeSemantics: true,
            onTap: () => _openMessage(m),
            child: InkWell(
              onTap: () => _openMessage(m),
              child: m.isImage && m.mediaOnDevice
                  ? Image.file(
                      File(m.mediaPath!),
                      fit: BoxFit.cover,
                      cacheWidth: 360,
                    )
                  : ColoredBox(
                      color: Theme.of(
                        context,
                      ).colorScheme.surfaceContainerHighest,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            m.isVoice
                                ? Icons.mic
                                : (m.mediaType?.startsWith('video/') ?? false)
                                ? Icons.videocam
                                : Icons.photo,
                          ),
                          Padding(
                            padding: const EdgeInsets.all(4),
                            child: Text(
                              items[i].chatTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 11),
                            ),
                          ),
                        ],
                      ),
                    ),
            ),
          );
        },
      );
    }
    return ListView.builder(
      itemCount: items.length,
      itemBuilder: (context, i) {
        final e = items[i];
        return ListTile(
          leading: const Icon(Icons.insert_drive_file_outlined),
          title: Text(
            e.message.mediaName ?? 'File',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '${e.chatTitle} · ${e.message.sender} · ${_when(e.message.createdAt)}',
          ),
          onTap: () => _openMessage(e.message),
        );
      },
    );
  }

  Widget _linksTab() {
    final strings = widget.state.strings;
    if (_links.isEmpty) return _empty(strings.noLinksYet);
    return ListView.builder(
      itemCount: _links.length,
      itemBuilder: (context, i) {
        final e = _links[i];
        return Column(
          children: [
            for (final link in e.links)
              ListTile(
                leading: const Icon(Icons.link),
                title: Text(link, maxLines: 2, overflow: TextOverflow.ellipsis),
                subtitle: Text(
                  '${e.chatTitle} · ${e.message.sender} · ${_when(e.message.createdAt)}',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.chat_bubble_outline),
                      tooltip: strings.jumpToMessage,
                      onPressed: () => _openMessage(e.message),
                    ),
                    IconButton(
                      icon: const Icon(Icons.copy),
                      tooltip: strings.copyLink,
                      onPressed: () async {
                        final messenger = ScaffoldMessenger.of(context);
                        await Clipboard.setData(ClipboardData(text: link));
                        messenger.showSnackBar(
                          SnackBar(content: Text(strings.linkCopied)),
                        );
                      },
                    ),
                  ],
                ),
                onTap: () => _openLink(link),
              ),
          ],
        );
      },
    );
  }
}
