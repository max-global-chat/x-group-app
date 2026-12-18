import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../core/theme.dart';
import '../../data/models.dart';

class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key, required this.state, required this.chat});
  final AppState state;
  final Chat chat;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _composer = TextEditingController();
  final _scroll = ScrollController();
  List<Message> _messages = const [];

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    widget.state.removeListener(_load);
    widget.state.closedChat(widget.chat.id);
    _composer.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final messages = await widget.state.messages(widget.chat.id);
    if (!mounted) return;
    setState(() => _messages = messages);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _send() async {
    final text = _composer.text.trim();
    if (text.isEmpty) return;
    _composer.clear();
    await widget.state.sendText(widget.chat, text);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.chat.title, overflow: TextOverflow.ellipsis),
            Text(switch (widget.chat.kind) {
              ChatKind.group => 'Group',
              ChatKind.dm =>
                widget.chat.username != null
                    ? '@${widget.chat.username}'
                    : 'Direct message',
              ChatKind.saved => 'Only you can see these',
            }, style: const TextStyle(fontSize: 12, color: Colors.white70)),
          ],
        ),
      ),
      body: Column(
        children: [
          if (widget.chat.kind == ChatKind.dm)
            const MaterialBanner(
              content: Text(
                'Direct messages are end-to-end encrypted. '
                'Encryption is not in this build yet, so messages '
                'you send here are held on this phone, not sent '
                'as plain text.',
              ),
              actions: [SizedBox.shrink()],
            )
          else if (widget.chat.kind == ChatKind.group)
            const MaterialBanner(
              content: Text(
                'Group encryption is not in this build yet — '
                'messages you send here are not encrypted. '
                'Locked messages were encrypted by the sender.',
              ),
              actions: [SizedBox.shrink()],
            ),
          Expanded(
            child: _messages.isEmpty
                ? const Center(child: Text('No messages yet. Say hello!'))
                : ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.all(12),
                    itemCount: _messages.length,
                    itemBuilder: (context, i) {
                      final m = _messages[i];
                      return Align(
                        alignment: m.mine
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: Container(
                          margin: const EdgeInsets.symmetric(vertical: 3),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                          constraints: BoxConstraints(
                            maxWidth: MediaQuery.sizeOf(context).width * 0.78,
                          ),
                          decoration: BoxDecoration(
                            color: m.mine
                                ? (dark
                                      ? XColors.darkSurface
                                      : XColors.bubbleMine)
                                : (dark
                                      ? const Color(0xFF311A47)
                                      : XColors.bubbleTheirs),
                            borderRadius: BorderRadius.circular(18),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (!m.mine && widget.chat.kind == ChatKind.group)
                                Text(
                                  m.sender,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              Text(
                                m.body,
                                style: m.locked
                                    ? const TextStyle(
                                        fontStyle: FontStyle.italic,
                                      )
                                    : null,
                              ),
                              if (m.mine) ...[
                                const SizedBox(height: 2),
                                Icon(
                                  m.status == MessageStatus.sent
                                      ? Icons.done_all
                                      : Icons.schedule,
                                  size: 14,
                                  semanticLabel: m.status.name,
                                ),
                              ],
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _composer,
                      minLines: 1,
                      maxLines: 5,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(),
                      decoration: const InputDecoration(
                        hintText: 'Message',
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filled(
                    onPressed: _send,
                    icon: const Icon(Icons.send),
                    tooltip: 'Send',
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
