import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/business_tools.dart';
import 'business_profile_screen.dart';
import 'catalog_screen.dart';
import 'orders_screen.dart';
import 'tools_common.dart';

/// Business & Creator tools hub. Everything is stored on this
/// phone; payments are manual records only (no gateway, no
/// money movement — see [BusinessToolsPolicy]).
class ToolsScreen extends StatefulWidget {
  ToolsScreen({
    super.key,
    AppState? state,
    BusinessToolsStore? store,
    this.embedded = false,
  }) : store =
           store ??
           BusinessToolsStore(get: state!.db.setting, set: state.db.setSetting);
  final BusinessToolsStore store;
  final bool embedded;

  @override
  State<ToolsScreen> createState() => _ToolsScreenState();
}

class _ToolsScreenState extends State<ToolsScreen>
    with ToolsDataState<ToolsScreen> {
  @override
  BusinessToolsStore get store => widget.store;

  void _open(Widget screen) {
    Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => screen)).then((_) async {
      final fresh = await store.load(force: true);
      if (mounted) setState(() => data = fresh);
    });
  }

  @override
  Widget build(BuildContext context) {
    final d = data;
    return Scaffold(
      appBar: widget.embedded
          ? null
          : AppBar(title: const Text('Business & creator tools')),
      body: d == null
          ? loadingBody()
          : ListView(
              children: [
                const ToolsNote(
                  'For shops and creators. Everything here is '
                  'saved only on this phone and shared only when '
                  'you share it.',
                  icon: Icons.storefront_outlined,
                ),
                ListTile(
                  leading: const Icon(Icons.storefront),
                  title: const Text('Business profile'),
                  subtitle: Text(
                    d.profile.enabled && d.profile.name.isNotEmpty
                        ? '${d.profile.name} · '
                              '${d.profile.isOpenAt(DateTime.now()) ? 'Open now' : 'Closed now'}'
                        : 'Name, hours, address, links, social, UPI QR',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _open(BusinessProfileScreen(store: store)),
                ),
                ListTile(
                  leading: const Icon(Icons.grid_view),
                  title: const Text('Catalog'),
                  subtitle: Text(
                    d.catalog.isEmpty
                        ? 'Add products or services to share'
                        : '${d.catalog.length} item(s) · share as text',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _open(CatalogScreen(store: store)),
                ),
                ListTile(
                  leading: const Icon(Icons.receipt_long_outlined),
                  title: const Text('Orders'),
                  subtitle: const Text(
                    'Manual records only — no online checkout',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _open(OrdersScreen(store: store)),
                ),
                ListTile(
                  leading: const Icon(Icons.payments_outlined),
                  title: const Text('Payments'),
                  subtitle: const Text(
                    'Not available in X Group — manual records only',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () =>
                      _open(OrdersScreen(store: store, paymentsFirst: true)),
                ),
                const Divider(),
                ListTile(
                  leading: const Icon(Icons.waving_hand_outlined),
                  title: const Text('Greeting message'),
                  subtitle: Text(d.greeting.enabled ? 'On' : 'Off'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () =>
                      _open(AutoMessageScreen(store: store, away: false)),
                ),
                ListTile(
                  leading: const Icon(Icons.nightlight_outlined),
                  title: const Text('Away message'),
                  subtitle: Text(
                    !d.away.enabled
                        ? 'Off'
                        : d.awayAppliesAt(DateTime.now())
                        ? 'On — applies right now'
                        : 'On — applies outside business hours',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () =>
                      _open(AutoMessageScreen(store: store, away: true)),
                ),
                ListTile(
                  leading: const Icon(Icons.bolt_outlined),
                  title: const Text('Quick replies'),
                  subtitle: Text(
                    d.quickReplies.isEmpty
                        ? 'Saved replies like /price, /address'
                        : '${d.quickReplies.length} saved',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _open(QuickRepliesScreen(store: store)),
                ),
                ListTile(
                  leading: const Icon(Icons.list_alt_outlined),
                  title: const Text('Customer lists'),
                  subtitle: Text(
                    d.lists.isEmpty
                        ? 'Group customers or followers by name'
                        : '${d.lists.length} list(s)',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _open(CustomerListsScreen(store: store)),
                ),
              ],
            ),
    );
  }
}

/// Greeting / away message editor.
class AutoMessageScreen extends StatefulWidget {
  const AutoMessageScreen({super.key, required this.store, required this.away});
  final BusinessToolsStore store;
  final bool away;

  @override
  State<AutoMessageScreen> createState() => _AutoMessageScreenState();
}

class _AutoMessageScreenState extends State<AutoMessageScreen>
    with ToolsDataState<AutoMessageScreen> {
  @override
  BusinessToolsStore get store => widget.store;
  final _text = TextEditingController();
  bool _seeded = false;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  AutoMessage get _message => widget.away ? data!.away : data!.greeting;

  @override
  Widget build(BuildContext context) {
    final d = data;
    if (d != null && !_seeded) {
      _seeded = true;
      _text.text = _message.text;
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.away ? 'Away message' : 'Greeting message'),
      ),
      body: d == null
          ? loadingBody()
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    widget.away
                        ? 'Use an away message'
                        : 'Use a greeting message',
                  ),
                  subtitle: Text(
                    widget.away
                        ? 'For when you are closed or away.'
                        : 'A welcome for people messaging you '
                              'for the first time.',
                  ),
                  value: _message.enabled,
                  onChanged: (v) => save(
                    widget.away
                        ? d.copyWith(away: d.away.copyWith(enabled: v))
                        : d.copyWith(greeting: d.greeting.copyWith(enabled: v)),
                  ),
                ),
                TextField(
                  key: const Key('auto-message-text'),
                  controller: _text,
                  maxLines: 5,
                  maxLength: 1000,
                  decoration: const InputDecoration(
                    labelText: 'Message',
                    border: OutlineInputBorder(),
                  ),
                ),
                if (widget.away)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Only outside business hours'),
                    subtitle: Text(
                      'Uses the hours in your business profile. '
                      'Right now you are '
                      '${d.profile.isOpenAt(DateTime.now()) ? 'open' : 'closed'}.',
                    ),
                    value: d.away.outsideHoursOnly,
                    onChanged: (v) => save(
                      d.copyWith(away: d.away.copyWith(outsideHoursOnly: v)),
                    ),
                  ),
                const SizedBox(height: 8),
                FilledButton(
                  onPressed: saving
                      ? null
                      : () {
                          final text = _text.text.trim();
                          if (text.isEmpty) {
                            toolsSnack(context, 'Write the message first.');
                            return;
                          }
                          save(
                            widget.away
                                ? d.copyWith(away: d.away.copyWith(text: text))
                                : d.copyWith(
                                    greeting: d.greeting.copyWith(text: text),
                                  ),
                            'Saved on this phone',
                          );
                        },
                  child: const Text('Save'),
                ),
                OutlinedButton.icon(
                  onPressed: () =>
                      copyToolsText(context, _text.text.trim(), 'Message'),
                  icon: const Icon(Icons.copy),
                  label: const Text('Copy to paste into a chat'),
                ),
                const ToolsNote(BusinessToolsPolicy.autoReplyNote),
              ],
            ),
    );
  }
}

class QuickRepliesScreen extends StatefulWidget {
  const QuickRepliesScreen({super.key, required this.store});
  final BusinessToolsStore store;

  @override
  State<QuickRepliesScreen> createState() => _QuickRepliesScreenState();
}

class _QuickRepliesScreenState extends State<QuickRepliesScreen>
    with ToolsDataState<QuickRepliesScreen> {
  @override
  BusinessToolsStore get store => widget.store;

  Future<void> _edit(QuickReply? existing) async {
    final shortcut = TextEditingController(
      text: existing == null ? '' : '/${existing.shortcut}',
    );
    final message = TextEditingController(text: existing?.message ?? '');
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(existing == null ? 'New quick reply' : 'Edit quick reply'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                key: const Key('quick-reply-shortcut'),
                controller: shortcut,
                decoration: const InputDecoration(
                  labelText: 'Shortcut',
                  hintText: '/price',
                ),
              ),
              TextField(
                key: const Key('quick-reply-message'),
                controller: message,
                maxLines: 4,
                maxLength: 2000,
                decoration: const InputDecoration(labelText: 'Message'),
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
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (ok != true || data == null) return;
    final problem = QuickReply.validate(shortcut.text, message.text);
    if (problem != null) {
      if (mounted) toolsSnack(context, problem);
      return;
    }
    final normalized = QuickReply.normalizeShortcut(shortcut.text);
    final d = data!;
    final duplicate = d.quickReplies.any(
      (q) => q.shortcut == normalized && q.id != existing?.id,
    );
    if (duplicate) {
      if (mounted) {
        toolsSnack(context, '/$normalized already exists.');
      }
      return;
    }
    final reply = QuickReply(
      id: existing?.id ?? store.newId('qr'),
      shortcut: normalized,
      message: message.text.trim(),
    );
    final next = existing == null
        ? [...d.quickReplies, reply]
        : [
            for (final q in d.quickReplies)
              if (q.id == reply.id) reply else q,
          ];
    if (next.length > BusinessToolsPolicy.maxQuickReplies) {
      if (mounted) {
        toolsSnack(
          context,
          'At most ${BusinessToolsPolicy.maxQuickReplies} quick replies.',
        );
      }
      return;
    }
    await save(d.copyWith(quickReplies: next), 'Quick reply saved');
  }

  @override
  Widget build(BuildContext context) {
    final d = data;
    return Scaffold(
      appBar: AppBar(title: const Text('Quick replies')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: d == null ? null : () => _edit(null),
        icon: const Icon(Icons.add),
        label: const Text('Add'),
      ),
      body: d == null
          ? loadingBody()
          : d.quickReplies.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'No quick replies yet. Save answers you type '
                  'often — price, address, timings — then copy '
                  'one into any chat with a tap.',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : ListView(
              children: [
                for (final q in d.quickReplies)
                  ListTile(
                    leading: const Icon(Icons.bolt_outlined),
                    title: Text('/${q.shortcut}'),
                    subtitle: Text(
                      q.message,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () =>
                        copyToolsText(context, q.message, '/${q.shortcut}'),
                    trailing: PopupMenuButton<String>(
                      onSelected: (action) async {
                        if (action == 'edit') await _edit(q);
                        if (!context.mounted) return;
                        if (action == 'delete' &&
                            await confirmToolsDelete(
                              context,
                              '/${q.shortcut}',
                            )) {
                          await save(
                            d.copyWith(
                              quickReplies: [
                                for (final e in d.quickReplies)
                                  if (e.id != q.id) e,
                              ],
                            ),
                            'Deleted',
                          );
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'edit', child: Text('Edit')),
                        PopupMenuItem(value: 'delete', child: Text('Delete')),
                      ],
                    ),
                  ),
                const ToolsNote(
                  'Tap a quick reply to copy it, then paste it '
                  'into a chat.',
                ),
                const SizedBox(height: 80),
              ],
            ),
    );
  }
}

class CustomerListsScreen extends StatefulWidget {
  const CustomerListsScreen({super.key, required this.store});
  final BusinessToolsStore store;

  @override
  State<CustomerListsScreen> createState() => _CustomerListsScreenState();
}

class _CustomerListsScreenState extends State<CustomerListsScreen>
    with ToolsDataState<CustomerListsScreen> {
  @override
  BusinessToolsStore get store => widget.store;

  Future<void> _edit(CustomerList? existing) async {
    final name = TextEditingController(text: existing?.name ?? '');
    final members = TextEditingController(
      text: existing?.members.join('\n') ?? '',
    );
    final note = TextEditingController(text: existing?.note ?? '');
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(existing == null ? 'New list' : 'Edit list'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                key: const Key('list-name'),
                controller: name,
                decoration: const InputDecoration(
                  labelText: 'List name',
                  hintText: 'Regular customers',
                ),
              ),
              TextField(
                key: const Key('list-members'),
                controller: members,
                maxLines: 6,
                decoration: const InputDecoration(
                  labelText: 'Members (one per line)',
                  hintText: 'Name or @username',
                ),
              ),
              TextField(
                controller: note,
                decoration: const InputDecoration(labelText: 'Note (optional)'),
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
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (ok != true || data == null) return;
    if (name.text.trim().isEmpty) {
      if (mounted) toolsSnack(context, 'Give the list a name.');
      return;
    }
    final d = data!;
    final list = CustomerList(
      id: existing?.id ?? store.newId('list'),
      name: name.text.trim(),
      members: CustomerList.parseMembers(members.text),
      note: note.text.trim(),
    );
    final next = existing == null
        ? [...d.lists, list]
        : [
            for (final e in d.lists)
              if (e.id == list.id) list else e,
          ];
    if (next.length > BusinessToolsPolicy.maxLists) {
      if (mounted) toolsSnack(context, 'Too many lists.');
      return;
    }
    await save(d.copyWith(lists: next), 'List saved on this phone');
  }

  @override
  Widget build(BuildContext context) {
    final d = data;
    return Scaffold(
      appBar: AppBar(title: const Text('Customer lists')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: d == null ? null : () => _edit(null),
        icon: const Icon(Icons.add),
        label: const Text('Add'),
      ),
      body: d == null
          ? loadingBody()
          : ListView(
              children: [
                const ToolsNote(
                  'Lists are saved only on this phone to help you '
                  'stay organised. Sending one message to a whole '
                  'list is not enabled — message people '
                  'individually or in a group, so nobody gets '
                  'unsolicited broadcasts.',
                ),
                if (d.lists.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      'No lists yet. For example: “Regular '
                      'customers”, “Wholesale”, “Followers”.',
                      textAlign: TextAlign.center,
                    ),
                  ),
                for (final list in d.lists)
                  ExpansionTile(
                    leading: const Icon(Icons.list_alt_outlined),
                    title: Text(list.name),
                    subtitle: Text(
                      '${list.members.length} member(s)'
                      '${list.note.isEmpty ? '' : ' · ${list.note}'}',
                    ),
                    children: [
                      for (final member in list.members)
                        ListTile(dense: true, title: Text(member)),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          TextButton.icon(
                            onPressed: () => _edit(list),
                            icon: const Icon(Icons.edit_outlined),
                            label: const Text('Edit'),
                          ),
                          TextButton.icon(
                            onPressed: () async {
                              if (await confirmToolsDelete(
                                context,
                                '“${list.name}”',
                              )) {
                                await save(
                                  d.copyWith(
                                    lists: [
                                      for (final e in d.lists)
                                        if (e.id != list.id) e,
                                    ],
                                  ),
                                  'Deleted',
                                );
                              }
                            },
                            icon: const Icon(Icons.delete_outline),
                            label: const Text('Delete'),
                          ),
                        ],
                      ),
                    ],
                  ),
                const SizedBox(height: 80),
              ],
            ),
    );
  }
}
