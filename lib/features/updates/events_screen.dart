import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/models.dart';
import '../../data/updates.dart';
import '../group/group_avatar.dart';

String _cleanError(Object e) => e.toString().replaceFirst(
  RegExp(r'^(Bad state|Invalid argument\(s\)): '),
  '',
);

/// Chats an event can be created in from the Events screen.
List<Chat> eventTargetChats(AppState state) => state.chats
    .where(
      (c) =>
          !c.left &&
          !c.blocked &&
          !c.lockedChat &&
          !state.isChannelRoom(c.id) &&
          (c.kind != ChatKind.group || c.joinState == 'joined'),
    )
    .toList();

/// Create-event dialog: title, chat, date/time, place, notes.
/// Returns the created message, or null when cancelled.
Future<Message?> showCreateEventDialog(
  BuildContext context,
  AppState state,
) async {
  final targets = eventTargetChats(state);
  if (targets.isEmpty) {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(state.strings.newEvent),
        content: const Text(
          'Join or start a chat first — an event is shared with '
          'the people in that chat.',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: Text(state.strings.done),
          ),
        ],
      ),
    );
    return null;
  }
  final title = TextEditingController();
  final location = TextEditingController();
  final description = TextEditingController();
  var chat = targets.first;
  var when = DateTime.now().add(const Duration(days: 1));
  when = DateTime(when.year, when.month, when.day, 18);
  String? error;
  var busy = false;
  final created = await showDialog<Message>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: Text(state.strings.newEvent),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                key: const ValueKey('event-title'),
                controller: title,
                autofocus: true,
                maxLength: 100,
                decoration: const InputDecoration(labelText: 'Event title'),
                onChanged: (_) => setState(() => error = null),
              ),
              DropdownButtonFormField<Chat>(
                key: const ValueKey('event-chat'),
                initialValue: chat,
                decoration: const InputDecoration(labelText: 'Share in'),
                items: [
                  for (final c in targets)
                    DropdownMenuItem(
                      value: c,
                      child: Text(
                        c.kind == ChatKind.saved ? 'Saved messages' : c.title,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (v) => setState(() => chat = v ?? chat),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.event),
                title: Text(formatEventWhen(when.millisecondsSinceEpoch)),
                subtitle: const Text('Tap to change date and time'),
                onTap: () async {
                  final date = await showDatePicker(
                    context: context,
                    initialDate: when,
                    firstDate: DateTime.now(),
                    lastDate: DateTime.now().add(const Duration(days: 365 * 5)),
                  );
                  if (date == null || !context.mounted) return;
                  final time = await showTimePicker(
                    context: context,
                    initialTime: TimeOfDay.fromDateTime(when),
                  );
                  if (time == null) return;
                  setState(() {
                    when = DateTime(
                      date.year,
                      date.month,
                      date.day,
                      time.hour,
                      time.minute,
                    );
                    error = null;
                  });
                },
              ),
              TextField(
                controller: location,
                maxLength: 200,
                decoration: const InputDecoration(
                  labelText: 'Location (optional)',
                ),
              ),
              TextField(
                controller: description,
                maxLength: 500,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'Description (optional)',
                ),
              ),
              if (error != null)
                Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: busy ? null : () => Navigator.pop(context),
            child: Text(state.strings.cancel),
          ),
          FilledButton(
            key: const ValueKey('event-create-confirm'),
            onPressed: busy
                ? null
                : () async {
                    setState(() {
                      busy = true;
                      error = null;
                    });
                    try {
                      final message = await state.createEvent(
                        chat,
                        EventData(
                          title: title.text.trim(),
                          when: when.millisecondsSinceEpoch,
                          location: location.text.trim(),
                          description: description.text.trim(),
                        ),
                      );
                      if (context.mounted) Navigator.pop(context, message);
                    } catch (e) {
                      setState(() {
                        busy = false;
                        error = _cleanError(e);
                      });
                    }
                  },
            child: busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(state.strings.create),
          ),
        ],
      ),
    ),
  );
  title.dispose();
  location.dispose();
  description.dispose();
  return created;
}

/// Events across all chats: All / Upcoming / Not responded,
/// create, RSVP (Going/Maybe/Not going, tap again to clear),
/// cancel own event.
class EventsScreen extends StatefulWidget {
  const EventsScreen({super.key, required this.state});
  final AppState state;

  @override
  State<EventsScreen> createState() => _EventsScreenState();
}

class _EventsScreenState extends State<EventsScreen> {
  EventFilter _filter = EventFilter.all;
  List<EventItem> _items = const [];
  bool _loading = true;
  String? _error;
  final _busyIds = <String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final items = await widget.state.loadEvents();
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _cleanError(e);
      });
    }
  }

  Future<void> _create() async {
    final created = await showCreateEventDialog(context, widget.state);
    if (created != null && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Event created.')));
      await _load();
    }
  }

  Future<void> _rsvp(EventItem item, String response) async {
    if (_busyIds.contains(item.message.id)) return;
    setState(() => _busyIds.add(item.message.id));
    try {
      await widget.state.rsvpEvent(item, response);
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(_cleanError(e))));
      }
    } finally {
      if (mounted) setState(() => _busyIds.remove(item.message.id));
    }
  }

  Future<void> _cancel(EventItem item) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Cancel "${item.event.title}"?'),
        content: const Text('Everyone in the chat will see it cancelled.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(widget.state.strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Cancel event'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    await widget.state.cancelEvent(item.chat, item.message);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final strings = widget.state.strings;
    final now = DateTime.now().millisecondsSinceEpoch;
    final visible = filterEvents(_items, _filter, now);
    return Scaffold(
      appBar: AppBar(
        title: Text(strings.events),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Refresh',
            onPressed: _loading ? null : _load,
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('events-create'),
        onPressed: _create,
        icon: const Icon(Icons.event),
        label: Text(strings.newEvent),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
            child: SegmentedButton<EventFilter>(
              segments: [
                ButtonSegment(value: EventFilter.all, label: Text(strings.all)),
                ButtonSegment(
                  value: EventFilter.upcoming,
                  label: Text(strings.upcoming),
                ),
                ButtonSegment(
                  value: EventFilter.notResponded,
                  label: Text(strings.notResponded),
                ),
              ],
              selected: {_filter},
              onSelectionChanged: (s) => setState(() => _filter = s.first),
            ),
          ),
          Expanded(child: _body(context, visible, now)),
        ],
      ),
    );
  }

  Widget _body(BuildContext context, List<EventItem> visible, int now) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _load,
              child: Text(widget.state.strings.retry),
            ),
          ],
        ),
      );
    }
    if (visible.isEmpty) {
      final text = switch (_filter) {
        EventFilter.all =>
          'No events yet. Create one and share it with a chat.',
        EventFilter.upcoming => 'No upcoming events.',
        EventFilter.notResponded =>
          'Nothing waiting for your response. You are all caught up.',
      };
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.event_busy, size: 48),
              const SizedBox(height: 12),
              Text(text, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _create,
                child: Text(widget.state.strings.newEvent),
              ),
            ],
          ),
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.builder(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 88),
        itemCount: visible.length,
        itemBuilder: (context, i) => _eventCard(context, visible[i], now),
      ),
    );
  }

  Widget _eventCard(BuildContext context, EventItem item, int now) {
    final strings = widget.state.strings;
    final event = item.event;
    final blockReason = item.rsvpBlockReason(now);
    final busy = _busyIds.contains(item.message.id);
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                GroupAvatar(
                  name: item.chat.title,
                  logo: item.chat.logo,
                  radius: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        event.title,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      Text(
                        '${item.chat.kind == ChatKind.saved ? 'Saved messages' : item.chat.title}'
                        ' · ${item.mine ? 'You' : item.message.sender}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                if (event.cancelled)
                  const Chip(label: Text('Cancelled'))
                else if (!item.isUpcomingAt(now))
                  const Chip(label: Text('Ended')),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                const Icon(Icons.schedule, size: 18),
                const SizedBox(width: 8),
                Expanded(child: Text(formatEventWhen(event.when))),
              ],
            ),
            if (event.location.isNotEmpty) ...[
              const SizedBox(height: 6),
              Row(
                children: [
                  const Icon(Icons.place_outlined, size: 18),
                  const SizedBox(width: 8),
                  Expanded(child: Text(event.location)),
                ],
              ),
            ],
            if (event.description.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(event.description),
            ],
            const SizedBox(height: 10),
            Text(
              '${item.countOf('going')} ${strings.going} · '
              '${item.countOf('maybe')} ${strings.maybe} · '
              '${item.countOf('notgoing')} ${strings.notGoing}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (item.rsvps.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                item.rsvps
                    .take(12)
                    .map(
                      (r) =>
                          '${r.byName.isEmpty ? 'Someone' : r.byName} '
                          '(${switch (r.response) {
                            'going' => strings.going,
                            'maybe' => strings.maybe,
                            _ => strings.notGoing,
                          }})',
                    )
                    .join(', '),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            const SizedBox(height: 10),
            if (blockReason != null)
              Row(
                children: [
                  const Icon(Icons.lock_outline, size: 18),
                  const SizedBox(width: 8),
                  Expanded(child: Text(blockReason)),
                ],
              )
            else
              Wrap(
                spacing: 8,
                children: [
                  for (final (response, label) in [
                    ('going', strings.going),
                    ('maybe', strings.maybe),
                    ('notgoing', strings.notGoing),
                  ])
                    ChoiceChip(
                      key: ValueKey('rsvp-${item.message.id}-$response'),
                      label: Text(label),
                      selected: item.myResponse == response,
                      onSelected: busy ? null : (_) => _rsvp(item, response),
                    ),
                ],
              ),
            if (item.mine && !event.cancelled && item.isUpcomingAt(now))
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: busy ? null : () => _cancel(item),
                  child: const Text('Cancel event'),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
