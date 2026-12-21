import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:open_filex/open_filex.dart';

import '../../app/app_state.dart';
import '../../core/theme.dart';
import '../../data/models.dart';
import '../home/home_screen.dart' show openChat;

void _snack(BuildContext context, String text) {
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }
}

String _cleanError(Object e) => '$e'
    .replaceFirst('FormatException: ', '')
    .replaceFirst('Invalid argument(s): ', '')
    .replaceFirst('Bad state: ', '');

// ---------------- sticker picker ----------------

/// Recent / Favourites / My stickers. Tap sends; long-press
/// favourites or deletes. Create-from-photo and pack import
/// (zip or loose images) live in the header.
Future<void> showStickerPicker(
  BuildContext context,
  AppState state,
  Chat chat, {
  required Future<void> Function() onSent,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (context) =>
        _StickerPicker(state: state, chat: chat, onSent: onSent),
  );
}

class _StickerPicker extends StatefulWidget {
  const _StickerPicker({
    required this.state,
    required this.chat,
    required this.onSent,
  });
  final AppState state;
  final Chat chat;
  final Future<void> Function() onSent;

  @override
  State<_StickerPicker> createState() => _StickerPickerState();
}

class _StickerPickerState extends State<_StickerPicker> {
  List<Sticker> _all = const [];
  // Chats > Sticker suggestions off: no Recent (suggested)
  // tab, picker opens on My stickers.
  late int _tab = widget.state.p6.stickerSuggestions ? 0 : 2;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final all = await widget.state.stickers.all();
    if (mounted) setState(() => _all = all);
  }

  List<Sticker> get _shown => switch (_tab) {
    0 => _all.where((s) => s.lastUsedAt > 0).toList(),
    1 => _all.where((s) => s.favorite).toList(),
    _ => _all,
  };

  Future<void> _send(Sticker sticker) async {
    Navigator.pop(context);
    try {
      await widget.state.sendSticker(widget.chat, sticker);
      await widget.onSent();
    } catch (e) {
      if (mounted) _snack(context, _cleanError(e));
    }
  }

  Future<void> _create() async {
    final picked = await ImagePicker().pickImage(source: ImageSource.gallery);
    if (picked == null || !mounted) return;
    final bytes = await File(picked.path).readAsBytes();
    var outline = true;
    if (!mounted) return;
    final create = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: const Text('Make a sticker'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: Image.memory(
                  bytes,
                  width: 180,
                  height: 180,
                  fit: BoxFit.cover,
                  cacheWidth: 360,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Cropped square, resized and saved on this phone. '
                'Nothing is uploaded to make it.',
                style: TextStyle(fontSize: 12),
              ),
              SwitchListTile(
                title: const Text('White outline'),
                value: outline,
                onChanged: (v) => setLocal(() => outline = v),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Save sticker'),
            ),
          ],
        ),
      ),
    );
    if (create != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await widget.state.stickers.createFromPhoto(bytes, outline: outline);
      await _load();
      if (mounted) setState(() => _tab = 2);
      if (mounted) _snack(context, 'Sticker saved on this phone.');
    } catch (e) {
      if (mounted) _snack(context, _cleanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    final result = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      type: FileType.custom,
      allowedExtensions: ['zip', 'png', 'jpg', 'jpeg', 'webp', 'gif'],
    );
    if (result == null || !mounted) return;
    setState(() => _busy = true);
    try {
      var imported = 0;
      final loose = <(String, List<int>)>[];
      for (final f in result.files) {
        if (f.path == null) continue;
        final bytes = await File(f.path!).readAsBytes();
        if (f.extension?.toLowerCase() == 'zip') {
          final pack = f.name.replaceAll(
            RegExp(r'\.zip$', caseSensitive: false),
            '',
          );
          imported += (await widget.state.stickers.importZip(
            bytes,
            pack: pack.isEmpty ? 'Imported pack' : pack,
          )).length;
        } else {
          loose.add((f.name, bytes));
        }
      }
      if (loose.isNotEmpty) {
        imported += (await widget.state.stickers.importImages(loose)).length;
      }
      await _load();
      if (mounted) {
        setState(() => _tab = 2);
        _snack(
          context,
          '$imported sticker${imported == 1 ? '' : 's'} imported.',
        );
      }
    } catch (e) {
      if (mounted) _snack(context, _cleanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stickerMenu(Sticker sticker) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(sticker.favorite ? Icons.star : Icons.star_border),
              title: Text(
                sticker.favorite
                    ? 'Remove from favourites'
                    : 'Add to favourites',
              ),
              onTap: () => Navigator.pop(context, 'fav'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Delete sticker'),
              onTap: () => Navigator.pop(context, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (choice == 'fav') {
      await widget.state.stickers.setFavorite(sticker, !sticker.favorite);
    } else if (choice == 'delete') {
      await widget.state.stickers.delete(sticker);
    } else {
      return;
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shown;
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.62,
        child: Column(
          children: [
            Row(
              children: [
                const SizedBox(width: 16),
                const Text(
                  'Stickers',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                ),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.add_photo_alternate_outlined),
                  tooltip: 'Make a sticker from a photo',
                  onPressed: _busy ? null : _create,
                ),
                IconButton(
                  icon: const Icon(Icons.folder_zip_outlined),
                  tooltip: 'Import a sticker pack (zip or images)',
                  onPressed: _busy ? null : _import,
                ),
              ],
            ),
            // Scrollable so large text cannot overflow the sheet.
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: SegmentedButton<int>(
                segments: [
                  if (widget.state.p6.stickerSuggestions)
                    const ButtonSegment(value: 0, label: Text('Recent')),
                  ButtonSegment(value: 1, label: Text('Favourites')),
                  ButtonSegment(value: 2, label: Text('My stickers')),
                ],
                selected: {_tab},
                onSelectionChanged: (s) => setState(() => _tab = s.first),
              ),
            ),
            if (_busy) const LinearProgressIndicator(),
            Expanded(
              child: shown.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(switch (_tab) {
                          0 => 'Stickers you send will appear here.',
                          1 =>
                            'No favourites yet. Long-press a sticker, '
                                'or long-press one you receive.',
                          _ =>
                            'Make a sticker from a photo, or import '
                                'a pack (zip or images). They stay on '
                                'this phone.',
                        }, textAlign: TextAlign.center),
                      ),
                    )
                  : GridView.builder(
                      padding: const EdgeInsets.all(12),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 4,
                            crossAxisSpacing: 8,
                            mainAxisSpacing: 8,
                          ),
                      itemCount: shown.length,
                      itemBuilder: (context, i) {
                        final sticker = shown[i];
                        return Semantics(
                          button: true,
                          label:
                              'Sticker${sticker.favorite ? ', favourite' : ''}',
                          hint: 'Long press for options',
                          excludeSemantics: true,
                          onTap: () => _send(sticker),
                          onLongPress: () => _stickerMenu(sticker),
                          child: InkWell(
                            onTap: () => _send(sticker),
                            onLongPress: () => _stickerMenu(sticker),
                            child: Stack(
                              children: [
                                Positioned.fill(
                                  child: Image.file(
                                    File(sticker.path),
                                    fit: BoxFit.contain,
                                    cacheWidth: 256,
                                  ),
                                ),
                                if (sticker.favorite)
                                  const Positioned(
                                    right: 0,
                                    top: 0,
                                    child: Icon(Icons.star, size: 16),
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
      ),
    );
  }
}

// ---------------- contact card ----------------

Future<void> showContactComposer(
  BuildContext context,
  AppState state,
  Chat chat, {
  required Future<void> Function() onSent,
}) async {
  final card = await showDialog<ContactCard>(
    context: context,
    builder: (context) => _ContactComposer(state: state),
  );
  if (card == null || !context.mounted) return;
  try {
    await state.sendContact(chat, card);
    await onSent();
  } catch (e) {
    if (context.mounted) _snack(context, _cleanError(e));
  }
}

class _ContactComposer extends StatefulWidget {
  const _ContactComposer({required this.state});
  final AppState state;

  @override
  State<_ContactComposer> createState() => _ContactComposerState();
}

class _ContactComposerState extends State<_ContactComposer> {
  final _search = TextEditingController();
  final _name = TextEditingController();
  final _username = TextEditingController();
  final _code = TextEditingController();
  List<Person> _results = const [];
  Timer? _debounce;
  bool _loading = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    _name.dispose();
    _username.dispose();
    _code.dispose();
    super.dispose();
  }

  void _onSearch(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () async {
      if (value.trim().length < 2) {
        if (mounted) setState(() => _results = const []);
        return;
      }
      setState(() => _loading = true);
      try {
        final results = await widget.state.api.searchPeople(value);
        if (mounted) setState(() => _results = results);
      } catch (_) {
        if (mounted) setState(() => _results = const []);
      } finally {
        if (mounted) setState(() => _loading = false);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final me = widget.state.profile;
    return AlertDialog(
      title: const Text('Share contact'),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const CircleAvatar(child: Icon(Icons.person)),
                title: const Text('Share my contact'),
                subtitle: Text(
                  [
                    me.displayName,
                    if (widget.state.effectiveUsername != null)
                      '@${widget.state.effectiveUsername}',
                    if (me.code != null) me.code!,
                  ].join(' · '),
                ),
                onTap: () => Navigator.pop(
                  context,
                  ContactCard(
                    name: me.displayName,
                    username: widget.state.effectiveUsername,
                    code: me.code,
                    pubkey: widget.state.identity.publicKeyHex,
                  ),
                ),
              ),
              const Divider(),
              TextField(
                controller: _search,
                onChanged: _onSearch,
                decoration: const InputDecoration(
                  labelText: 'Find on X Group',
                  hintText: 'Name, @username or code',
                  prefixIcon: Icon(Icons.search),
                ),
              ),
              if (_loading) const LinearProgressIndicator(),
              for (final person in _results.take(6))
                ListTile(
                  contentPadding: EdgeInsets.zero,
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
                    ].join(' · '),
                  ),
                  onTap: () => Navigator.pop(
                    context,
                    ContactCard(
                      name: person.displayName,
                      username: person.username,
                      code: person.code,
                      pubkey: person.pubkey.isEmpty ? null : person.pubkey,
                      country: person.country,
                    ),
                  ),
                ),
              const Divider(),
              const Text(
                'Or type a contact',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              TextField(
                controller: _name,
                maxLength: 60,
                decoration: const InputDecoration(labelText: 'Name'),
              ),
              TextField(
                controller: _username,
                decoration: const InputDecoration(labelText: '@username'),
              ),
              TextField(
                controller: _code,
                maxLength: 4,
                textCapitalization: TextCapitalization.characters,
                decoration: const InputDecoration(
                  labelText: '4-character code (optional)',
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () {
            final card = ContactCard.fromWire({
              'name': _name.text,
              'username': _username.text,
              'code': _code.text,
            });
            if (card == null) {
              _snack(context, 'Add a name for the contact card.');
              return;
            }
            Navigator.pop(context, card);
          },
          child: const Text('Send contact'),
        ),
      ],
    );
  }
}

/// Contact card bubble; tap opens the DM (or explains).
class ContactBubble extends StatelessWidget {
  const ContactBubble({super.key, required this.state, required this.message});
  final AppState state;
  final Message message;

  @override
  Widget build(BuildContext context) {
    final card = message.contact!;
    return Semantics(
      button: true,
      label: 'Contact ${card.name}, tap to message',
      excludeSemantics: true,
      child: InkWell(
        onTap: () async {
          try {
            final chat = await state.openContact(card);
            if (context.mounted) await openChat(context, state, chat);
          } catch (e) {
            if (context.mounted) _snack(context, _cleanError(e));
          }
        },
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              backgroundColor: XColors.burntOrange,
              child: Text(
                card.name.characters.first.toUpperCase(),
                style: const TextStyle(color: Colors.white),
              ),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    card.name,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  Text(
                    [
                      if (card.username != null) '@${card.username}',
                      if (card.code != null) card.code!,
                      if (card.country.isNotEmpty) card.country,
                    ].join(' · '),
                    style: const TextStyle(fontSize: 12),
                  ),
                  const Text('Tap to message', style: TextStyle(fontSize: 12)),
                ],
              ),
            ),
            const Icon(Icons.chat_bubble_outline),
          ],
        ),
      ),
    );
  }
}

// ---------------- event card ----------------

String formatEventWhen(int when) {
  if (when <= 0) return 'Date to be decided';
  final d = DateTime.fromMillisecondsSinceEpoch(when);
  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  final hour = d.hour % 12 == 0 ? 12 : d.hour % 12;
  final ampm = d.hour < 12 ? 'am' : 'pm';
  return '${days[d.weekday - 1]} ${d.day} ${months[d.month - 1]} ${d.year}'
      ' · $hour:${d.minute.toString().padLeft(2, '0')} $ampm';
}

Future<void> showEventComposer(
  BuildContext context,
  AppState state,
  Chat chat, {
  required Future<void> Function() onSent,
}) async {
  final title = TextEditingController();
  final place = TextEditingController();
  final description = TextEditingController();
  var when = DateTime.now().add(const Duration(days: 1));
  when = DateTime(when.year, when.month, when.day, 10);
  final create = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setLocal) => AlertDialog(
        title: const Text('Create event'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: title,
                maxLength: 100,
                decoration: const InputDecoration(labelText: 'Title'),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.calendar_month),
                title: Text(formatEventWhen(when.millisecondsSinceEpoch)),
                subtitle: const Text('Tap to change date and time'),
                onTap: () async {
                  final date = await showDatePicker(
                    context: context,
                    initialDate: when,
                    firstDate: DateTime.now(),
                    lastDate: DateTime.now().add(const Duration(days: 3650)),
                  );
                  if (date == null || !context.mounted) return;
                  final time = await showTimePicker(
                    context: context,
                    initialTime: TimeOfDay.fromDateTime(when),
                  );
                  if (time == null) return;
                  setLocal(
                    () => when = DateTime(
                      date.year,
                      date.month,
                      date.day,
                      time.hour,
                      time.minute,
                    ),
                  );
                },
              ),
              TextField(
                controller: place,
                maxLength: 200,
                decoration: const InputDecoration(labelText: 'Place'),
              ),
              TextField(
                controller: description,
                maxLength: 500,
                maxLines: 3,
                decoration: const InputDecoration(labelText: 'Description'),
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
            child: const Text('Create event'),
          ),
        ],
      ),
    ),
  );
  if (create != true || !context.mounted) return;
  try {
    await state.sendEvent(
      chat,
      EventData(
        title: title.text,
        when: when.millisecondsSinceEpoch,
        location: place.text,
        description: description.text,
      ),
    );
    await onSent();
  } catch (e) {
    if (context.mounted) _snack(context, _cleanError(e));
  }
}

/// Add-to-calendar: Android calendar insert intent via platform
/// channel; elsewhere an .ics file the calendar app can import.
Future<void> addEventToCalendar(BuildContext context, EventData event) async {
  const channel = MethodChannel('dev.xgroup.app/calendar');
  try {
    final ok = await channel.invokeMethod<bool>('insertEvent', {
      'title': event.title,
      'description': event.description,
      'location': event.location,
      'begin': event.when,
      'end': event.when + 60 * 60 * 1000,
    });
    if (ok == true) return;
    throw MissingPluginException('no calendar handler');
  } catch (_) {
    // Fallback: .ics import.
    String stamp(int ms) {
      final d = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
      String two(int v) => v.toString().padLeft(2, '0');
      return '${d.year}${two(d.month)}${two(d.day)}T'
          '${two(d.hour)}${two(d.minute)}${two(d.second)}Z';
    }

    String esc(String v) => v
        .replaceAll('\\', '\\\\')
        .replaceAll(';', '\\;')
        .replaceAll(',', '\\,')
        .replaceAll('\n', '\\n');
    final ics =
        'BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//X Group//EN\r\n'
        'BEGIN:VEVENT\r\nUID:${event.when}@x-group\r\n'
        'DTSTAMP:${stamp(DateTime.now().millisecondsSinceEpoch)}\r\n'
        'DTSTART:${stamp(event.when)}\r\n'
        'DTEND:${stamp(event.when + 3600000)}\r\n'
        'SUMMARY:${esc(event.title)}\r\n'
        'LOCATION:${esc(event.location)}\r\n'
        'DESCRIPTION:${esc(event.description)}\r\n'
        'END:VEVENT\r\nEND:VCALENDAR\r\n';
    final file = File(
      '${Directory.systemTemp.path}/xgroup-event-${event.when}.ics',
    );
    await file.writeAsString(ics);
    final result = await OpenFilex.open(file.path);
    if (result.type != ResultType.done && context.mounted) {
      _snack(context, 'No calendar app found to add this event.');
    }
  }
}

/// Event card bubble with RSVP buttons + counts.
class EventBubble extends StatelessWidget {
  const EventBubble({
    super.key,
    required this.state,
    required this.chat,
    required this.message,
    required this.rsvps,
    required this.onChanged,
  });
  final AppState state;
  final Chat chat;
  final Message message;
  final List<EventRsvp> rsvps;
  final Future<void> Function() onChanged;

  @override
  Widget build(BuildContext context) {
    final event = message.event!;
    final closed = event.closedAt(DateTime.now().millisecondsSinceEpoch);
    final myId = state.identity.deviceId;
    final mine = rsvps.where((r) => r.byId == myId).firstOrNull;
    int count(String response) =>
        rsvps.where((r) => r.response == response).length;
    const labels = {
      'going': 'Going',
      'maybe': 'Maybe',
      'notgoing': 'Not going',
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.event, color: XColors.burntOrange),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                event.title,
                style: const TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 16,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(formatEventWhen(event.when)),
        if (event.location.isNotEmpty) Text('📍 ${event.location}'),
        if (event.description.isNotEmpty) Text(event.description),
        if (event.cancelled)
          const Text(
            'Event cancelled',
            style: TextStyle(fontWeight: FontWeight.w700, color: Colors.red),
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          children: [
            for (final response in EventRsvp.choices)
              ChoiceChip(
                label: Text('${labels[response]} · ${count(response)}'),
                selected: mine?.response == response,
                onSelected: closed
                    ? null
                    : (_) async {
                        await state.toggleRsvp(chat, message, response);
                        await onChanged();
                      },
              ),
          ],
        ),
        Wrap(
          children: [
            TextButton(
              onPressed: () => _whosComing(context, labels),
              child: const Text("Who's coming"),
            ),
            if (!event.cancelled)
              TextButton(
                onPressed: () => addEventToCalendar(context, event),
                child: const Text('Add to calendar'),
              ),
            if (message.mine && !event.cancelled)
              TextButton(
                onPressed: () async {
                  await state.cancelEvent(chat, message);
                  await onChanged();
                },
                child: const Text('Cancel event'),
              ),
          ],
        ),
      ],
    );
  }

  Future<void> _whosComing(
    BuildContext context,
    Map<String, String> labels,
  ) async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text("${message.event!.title} — Who's coming"),
        content: SizedBox(
          width: double.maxFinite,
          child: rsvps.isEmpty
              ? const Text('No one has RSVP’d yet.')
              : ListView(
                  shrinkWrap: true,
                  children: [
                    for (final r in rsvps)
                      ListTile(
                        dense: true,
                        title: Text(
                          r.byId == state.identity.deviceId
                              ? '${r.byName} (you)'
                              : r.byName,
                        ),
                        trailing: Text(labels[r.response] ?? r.response),
                      ),
                  ],
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }
}
