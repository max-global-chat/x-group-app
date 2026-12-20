import 'dart:io';

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';

import '../../app/app_state.dart';
import '../../data/media_store.dart';
import '../../data/models.dart';

/// Per-chat gallery: photos/videos/files/voice shared in this
/// chat, lazy thumbnails, tap to open or download, per-chat
/// auto-download override, and a failure banner with retry
/// (failures used to be swallowed silently).
class ChatGalleryScreen extends StatefulWidget {
  const ChatGalleryScreen({super.key, required this.state, required this.chat});
  final AppState state;
  final Chat chat;

  @override
  State<ChatGalleryScreen> createState() => _ChatGalleryScreenState();
}

class _ChatGalleryScreenState extends State<ChatGalleryScreen> {
  String _filter = 'all'; // all|photos|videos|files|voice
  List<Message> _media = const [];
  bool _loading = true;

  Chat get _chat =>
      widget.state.chats.where((c) => c.id == widget.chat.id).firstOrNull ??
      widget.chat;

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
    final media = await widget.state.chatGallery(widget.chat.id);
    if (!mounted) return;
    setState(() {
      _media = media;
      _loading = false;
    });
  }

  bool _matches(Message m) => switch (_filter) {
    'photos' => m.isImage,
    'videos' => m.mediaType?.startsWith('video/') ?? false,
    'voice' => m.isVoice,
    'files' =>
      !m.isImage && !m.isVoice && !(m.mediaType?.startsWith('video/') ?? false),
    _ => true,
  };

  IconData _iconFor(Message m) {
    if (m.isVoice) return Icons.mic;
    if (m.mediaType?.startsWith('video/') ?? false) return Icons.videocam;
    if (m.isImage) return Icons.photo;
    return Icons.insert_drive_file;
  }

  Future<void> _tap(Message m) async {
    if (m.mediaOnDevice) {
      await OpenFilex.open(m.mediaPath!);
    } else {
      final ok = await widget.state.downloadMedia(m);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(ok ? 'Saved to this phone.' : 'Download failed.'),
        ),
      );
      await _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = widget.state.strings;
    final failures = widget.state.downloadFailures[widget.chat.id] ?? const [];
    final now = DateTime.now().millisecondsSinceEpoch;
    final visible = _media
        .where(
          (m) =>
              !m.viewOnce &&
              !m.locked &&
              !m.deleted &&
              (m.expiresAt == null || m.expiresAt! > now),
        )
        .where(_matches)
        .toList();
    return Scaffold(
      appBar: AppBar(title: Text('${_chat.title} · ${strings.media}')),
      body: Column(
        children: [
          if (failures.isNotEmpty)
            MaterialBanner(
              leading: const Icon(Icons.cloud_off),
              content: Text(
                '${failures.length} download${failures.length == 1 ? '' : 's'} '
                'failed. ${failures.first.reason}',
              ),
              actions: [
                TextButton(
                  onPressed: () =>
                      widget.state.dismissDownloadFailures(widget.chat.id),
                  child: Text(strings.dismiss),
                ),
                TextButton(
                  onPressed: () async {
                    await widget.state.retryDownloadFailures(widget.chat.id);
                    await _load();
                  },
                  child: Text(strings.retry),
                ),
              ],
            ),
          ListTile(
            leading: const Icon(Icons.download),
            title: const Text('Auto-download in this chat'),
            subtitle: Text(switch (_chat.autoDownload) {
              'always' => 'Always download media here',
              'never' => 'Never — tap to download manually',
              _ => 'Use the app setting',
            }),
            trailing: SizedBox(
              width: 128,
              child: DropdownButton<String>(
                isExpanded: true,
                value: _chat.autoDownload,
                items: const [
                  DropdownMenuItem(value: 'default', child: Text('Default')),
                  DropdownMenuItem(value: 'always', child: Text('Always')),
                  DropdownMenuItem(value: 'never', child: Text('Never')),
                ],
                onChanged: (v) async {
                  if (v != null) {
                    await widget.state.setChatAutoDownload(_chat, v);
                  }
                },
              ),
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                for (final (value, label) in [
                  ('all', strings.all),
                  ('photos', strings.photos),
                  ('videos', strings.videos),
                  ('files', strings.files),
                  ('voice', strings.voice),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(label),
                      selected: _filter == value,
                      onSelected: (_) => setState(() => _filter = value),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : visible.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        strings.noGalleryItems(_filter),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  )
                : GridView.builder(
                    padding: const EdgeInsets.all(4),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 3,
                          crossAxisSpacing: 4,
                          mainAxisSpacing: 4,
                        ),
                    itemCount: visible.length,
                    itemBuilder: (context, i) {
                      final m = visible[i];
                      if (m.isImage &&
                          !m.isGif &&
                          m.mediaOnDevice &&
                          m.thumbPath == null) {
                        WidgetsBinding.instance.addPostFrameCallback(
                          (_) => widget.state.ensureThumbnail(m),
                        );
                      }
                      return Semantics(
                        button: true,
                        label:
                            '${m.mediaName ?? (m.isVoice
                                    ? 'voice note'
                                    : m.isImage
                                    ? 'photo'
                                    : 'file')}'
                            '${m.mediaOnDevice ? '' : ', tap to download'}',
                        excludeSemantics: true,
                        onTap: () => _tap(m),
                        child: InkWell(
                          onTap: () => _tap(m),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              if (m.isImage && m.mediaOnDevice)
                                Image.file(
                                  File(m.thumbPath ?? m.mediaPath!),
                                  fit: BoxFit.cover,
                                  cacheWidth: 360,
                                  errorBuilder: (_, _, _) => const ColoredBox(
                                    color: Colors.black12,
                                    child: Icon(Icons.broken_image),
                                  ),
                                )
                              else
                                ColoredBox(
                                  color: Colors.black12,
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Icon(_iconFor(m), size: 32),
                                      Padding(
                                        padding: const EdgeInsets.all(4),
                                        child: Text(
                                          '${m.mediaName ?? 'File'}\n'
                                          '${MediaStore.formatBytes(m.mediaSize)}',
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          textAlign: TextAlign.center,
                                          style: const TextStyle(fontSize: 11),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              if (!m.mediaOnDevice)
                                const Positioned(
                                  right: 4,
                                  bottom: 4,
                                  child: Icon(
                                    Icons.download,
                                    size: 18,
                                    color: Colors.white,
                                    shadows: [
                                      Shadow(
                                        color: Colors.black,
                                        blurRadius: 4,
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
