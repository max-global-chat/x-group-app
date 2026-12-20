import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../app/app_state.dart';
import '../../data/device_first.dart';
import '../group/group_avatar.dart';
import '../group/join_screen.dart';

/// Explore public groups by category. Private groups are
/// hidden (server never lists them; client filters again).
/// Verified/featured/sponsor badges are monetization hooks:
/// OFF by default, explore-only, no payments anywhere.
class ExploreScreen extends StatefulWidget {
  const ExploreScreen({super.key, required this.state});
  final AppState state;

  @override
  State<ExploreScreen> createState() => _ExploreScreenState();
}

class _ExploreScreenState extends State<ExploreScreen> {
  String _category = 'all';
  String _query = '';
  List<ExploreGroup> _groups = const [];
  MonetizationHooks _hooks = const MonetizationHooks();
  bool _loading = true;
  String? _error;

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
      final result = await widget.state.api.exploreGroups(
        category: _category,
        query: _query,
      );
      if (!mounted) return;
      setState(() {
        _groups = result.groups;
        _hooks = result.hooks;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Could not load public groups. Check your connection.';
      });
    }
  }

  Future<void> _preview(ExploreGroup group) async {
    final join = await showModalBottomSheet<bool>(
      context: context,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GroupAvatar(name: group.name, logo: group.logo, radius: 36),
              const SizedBox(height: 12),
              Text(
                group.name,
                style: Theme.of(context).textTheme.titleLarge,
                textAlign: TextAlign.center,
              ),
              if (group.description.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(group.description, textAlign: TextAlign.center),
              ],
              const SizedBox(height: 6),
              Text(
                group.isFull
                    ? 'This group is full'
                    : '${group.memberCount} members',
              ),
              const SizedBox(height: 16),
              QrImageView(data: group.qrPayload, size: 160),
              const SizedBox(height: 8),
              SelectableText(group.inviteUrl, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: group.isFull
                    ? null
                    : () => Navigator.pop(context, true),
                child: Text(group.isFull ? 'This group is full' : 'Join Now'),
              ),
            ],
          ),
        ),
      ),
    );
    if (join != true || !mounted) return;
    // Same fail-closed Join Now path as invite links.
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => JoinGroupScreen(
          state: widget.state,
          roomId: group.room,
          previewName: group.name,
          previewLogo: group.logo.isEmpty ? null : group.logo,
          previewMemberCount: group.memberCount,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Explore groups')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: SearchBar(
              hintText: 'Search public groups',
              onSubmitted: (value) {
                _query = value;
                _load();
              },
            ),
          ),
          SizedBox(
            height: 44,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              children: [
                for (final category in exploreCategories)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(
                        category[0].toUpperCase() + category.substring(1),
                      ),
                      selected: _category == category,
                      onSelected: (_) {
                        _category = category;
                        _load();
                      },
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(_error!),
                        TextButton(
                          onPressed: _load,
                          child: const Text('Retry'),
                        ),
                      ],
                    ),
                  )
                : _groups.isEmpty
                ? const Center(child: Text('No public groups here yet.'))
                : ListView.builder(
                    itemCount: _groups.length,
                    itemBuilder: (context, i) {
                      final group = _groups[i];
                      final badges = group.badges(_hooks);
                      return ListTile(
                        leading: GroupAvatar(
                          name: group.name,
                          logo: group.logo,
                          radius: 26,
                        ),
                        title: Row(
                          children: [
                            Flexible(
                              child: Text(
                                group.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (badges.contains('verified'))
                              const Icon(Icons.verified, size: 16),
                          ],
                        ),
                        subtitle: Text(
                          [
                            if (group.description.isNotEmpty) group.description,
                            group.isFull
                                ? 'This group is full'
                                : '${group.memberCount} members',
                            if (badges.contains('featured')) 'Featured',
                            if (badges.contains('sponsored')) 'Sponsored',
                          ].join(' · '),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => _preview(group),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
