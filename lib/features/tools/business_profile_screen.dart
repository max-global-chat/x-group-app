import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../data/business_tools.dart';
import 'tools_common.dart';

/// Business / creator profile: hours, description, address,
/// links, social and a display-only UPI QR. Stored on this
/// phone; shared only when the owner taps Share.
class BusinessProfileScreen extends StatefulWidget {
  const BusinessProfileScreen({super.key, required this.store});
  final BusinessToolsStore store;

  @override
  State<BusinessProfileScreen> createState() => _BusinessProfileScreenState();
}

class _BusinessProfileScreenState extends State<BusinessProfileScreen>
    with ToolsDataState<BusinessProfileScreen> {
  @override
  BusinessToolsStore get store => widget.store;

  final _name = TextEditingController();
  final _category = TextEditingController();
  final _description = TextEditingController();
  final _address = TextEditingController();
  final _email = TextEditingController();
  final _website = TextEditingController();
  final _instagram = TextEditingController();
  final _facebook = TextEditingController();
  final _youtube = TextEditingController();
  final _xHandle = TextEditingController();
  final _upiId = TextEditingController();
  final _upiName = TextEditingController();
  bool _enabled = false;
  List<DayHours> _hours = const [];
  List<BusinessLink> _links = const [];
  bool _seeded = false;

  @override
  void dispose() {
    for (final c in [
      _name,
      _category,
      _description,
      _address,
      _email,
      _website,
      _instagram,
      _facebook,
      _youtube,
      _xHandle,
      _upiId,
      _upiName,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  void _seed(BusinessProfile p) {
    _seeded = true;
    _enabled = p.enabled;
    _name.text = p.name;
    _category.text = p.category;
    _description.text = p.description;
    _address.text = p.address;
    _email.text = p.email;
    _website.text = p.website;
    _instagram.text = p.instagram;
    _facebook.text = p.facebook;
    _youtube.text = p.youtube;
    _xHandle.text = p.xHandle;
    _upiId.text = p.upiId;
    _upiName.text = p.upiName;
    _hours = p.weekHours;
    _links = p.links;
  }

  BusinessProfile _fromForm() => BusinessProfile(
    enabled: _enabled,
    name: _name.text.trim(),
    category: _category.text.trim(),
    description: _description.text.trim(),
    address: _address.text.trim(),
    email: _email.text.trim(),
    website: _website.text.trim(),
    instagram: _instagram.text.trim(),
    facebook: _facebook.text.trim(),
    youtube: _youtube.text.trim(),
    xHandle: _xHandle.text.trim(),
    links: _links,
    upiId: _upiId.text.trim(),
    upiName: _upiName.text.trim(),
    hours: _hours,
  );

  Future<void> _saveProfile() async {
    final profile = _fromForm();
    final problem = profile.validate();
    if (problem != null) {
      toolsSnack(context, problem);
      return;
    }
    await save(data!.copyWith(profile: profile), 'Business profile saved');
  }

  Future<void> _editDay(int index) async {
    var day = _hours[index];
    final result = await showDialog<DayHours>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: Text(weekdayNames[index]),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Closed'),
                value: day.closed,
                onChanged: (v) => setLocal(
                  () => day = DayHours(
                    closed: v,
                    openMin: day.openMin,
                    closeMin: day.closeMin,
                  ),
                ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Opens'),
                trailing: Text(formatMinutes(day.openMin)),
                enabled: !day.closed,
                onTap: () async {
                  final picked = await showTimePicker(
                    context: context,
                    initialTime: TimeOfDay(
                      hour: day.openMin ~/ 60,
                      minute: day.openMin % 60,
                    ),
                  );
                  if (picked != null) {
                    setLocal(
                      () => day = DayHours(
                        closed: day.closed,
                        openMin: picked.hour * 60 + picked.minute,
                        closeMin: day.closeMin,
                      ),
                    );
                  }
                },
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Closes'),
                trailing: Text(formatMinutes(day.closeMin)),
                enabled: !day.closed,
                onTap: () async {
                  final picked = await showTimePicker(
                    context: context,
                    initialTime: TimeOfDay(
                      hour: day.closeMin ~/ 60,
                      minute: day.closeMin % 60,
                    ),
                  );
                  if (picked != null) {
                    setLocal(
                      () => day = DayHours(
                        closed: day.closed,
                        openMin: day.openMin,
                        closeMin: picked.hour * 60 + picked.minute,
                      ),
                    );
                  }
                },
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, day),
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
    if (result != null) {
      setState(() {
        _hours = [
          for (var i = 0; i < 7; i++)
            if (i == index) result else _hours[i],
        ];
      });
    }
  }

  Future<void> _editLink(BusinessLink? existing, int? index) async {
    final label = TextEditingController(text: existing?.label ?? '');
    final url = TextEditingController(text: existing?.url ?? '');
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(existing == null ? 'Add link' : 'Edit link'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: label,
              decoration: const InputDecoration(
                labelText: 'Label',
                hintText: 'Menu, Bookings, Portfolio…',
              ),
            ),
            TextField(
              controller: url,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'Link',
                hintText: 'example.com/menu',
              ),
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
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    if (label.text.trim().isEmpty || normalizeWebUrl(url.text) == null) {
      if (mounted) {
        toolsSnack(context, 'Give the link a label and a valid web address.');
      }
      return;
    }
    final link = BusinessLink(
      label: label.text.trim(),
      url: normalizeWebUrl(url.text)!,
    );
    setState(() {
      _links = index == null
          ? [..._links, link]
          : [
              for (var i = 0; i < _links.length; i++)
                if (i == index) link else _links[i],
            ];
    });
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    String? hint,
    int maxLines = 1,
    int? maxLength,
    TextInputType? keyboardType,
    Key? key,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      key: key,
      controller: controller,
      maxLines: maxLines,
      maxLength: maxLength,
      keyboardType: keyboardType,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        border: const OutlineInputBorder(),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final d = data;
    if (d != null && !_seeded) _seed(d.profile);
    final upiId = _upiId.text.trim();
    final upiValid = isValidUpiId(upiId);
    return Scaffold(
      appBar: AppBar(title: const Text('Business profile')),
      body: d == null
          ? loadingBody()
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Business / creator profile'),
                  subtitle: const Text(
                    'Saved on this phone. Share it when you choose.',
                  ),
                  value: _enabled,
                  onChanged: (v) => setState(() => _enabled = v),
                ),
                _field(
                  _name,
                  'Business or channel name',
                  key: const Key('business-name'),
                  maxLength: 80,
                ),
                _field(
                  _category,
                  'Category',
                  hint: 'Bakery, Tutor, Musician…',
                  maxLength: 60,
                ),
                _field(
                  _description,
                  'Description',
                  maxLines: 4,
                  maxLength: 1000,
                ),
                _field(_address, 'Address', maxLines: 2, maxLength: 300),
                _field(
                  _email,
                  'Contact email (optional)',
                  keyboardType: TextInputType.emailAddress,
                ),
                const Divider(height: 32),
                Text(
                  'Business hours',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                for (var i = 0; i < 7; i++)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(weekdayNames[i]),
                    trailing: Text(_hours[i].label),
                    onTap: () => _editDay(i),
                  ),
                const Divider(height: 32),
                Text(
                  'Links & social',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 12),
                _field(
                  _website,
                  'Website',
                  hint: 'example.com',
                  keyboardType: TextInputType.url,
                ),
                _field(
                  _instagram,
                  'Instagram link',
                  hint: 'instagram.com/yourname',
                  keyboardType: TextInputType.url,
                ),
                _field(
                  _facebook,
                  'Facebook link',
                  keyboardType: TextInputType.url,
                ),
                _field(
                  _youtube,
                  'YouTube link',
                  keyboardType: TextInputType.url,
                ),
                _field(_xHandle, 'X username', hint: '@yourname'),
                for (var i = 0; i < _links.length; i++)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.link),
                    title: Text(_links[i].label),
                    subtitle: Text(_links[i].url),
                    onTap: () => _editLink(_links[i], i),
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline),
                      tooltip: 'Remove link',
                      onPressed: () => setState(
                        () => _links = [
                          for (var j = 0; j < _links.length; j++)
                            if (j != i) _links[j],
                        ],
                      ),
                    ),
                  ),
                if (_links.length < BusinessToolsPolicy.maxLinks)
                  OutlinedButton.icon(
                    onPressed: () => _editLink(null, null),
                    icon: const Icon(Icons.add_link),
                    label: const Text('Add another link'),
                  ),
                const Divider(height: 32),
                Text(
                  'UPI QR (display only)',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                const Text(
                  'Show this QR so a customer can pay you with '
                  'their own UPI app. X Group does not process, '
                  'confirm or guarantee any payment — always '
                  'check the name and amount in the UPI app.',
                ),
                const SizedBox(height: 12),
                _field(
                  _upiId,
                  'Your UPI ID',
                  hint: 'name@okhdfc',
                  key: const Key('business-upi'),
                ),
                _field(_upiName, 'Name shown to payer (optional)'),
                OutlinedButton(
                  onPressed: () => setState(() {}),
                  child: const Text('Update QR preview'),
                ),
                if (upiId.isNotEmpty && !upiValid)
                  const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: Text(
                      'That UPI ID does not look right yet, so no '
                      'QR is shown.',
                    ),
                  ),
                if (upiValid) ...[
                  const SizedBox(height: 12),
                  Center(
                    child: QrImageView(
                      data: upiDisplayPayload(
                        upiId: upiId,
                        payeeName: _upiName.text.trim().isEmpty
                            ? _name.text.trim()
                            : _upiName.text.trim(),
                      ),
                      size: 220,
                      backgroundColor: Colors.white,
                    ),
                  ),
                  Center(child: SelectableText(upiId)),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      TextButton.icon(
                        onPressed: () =>
                            copyToolsText(context, upiId, 'UPI ID'),
                        icon: const Icon(Icons.copy),
                        label: const Text('Copy UPI ID'),
                      ),
                      TextButton.icon(
                        onPressed: () => shareToolsText(
                          'Pay ${_name.text.trim().isEmpty ? 'me' : _name.text.trim()} '
                          'on UPI: $upiId\n'
                          'Please check the name in your UPI app '
                          'before paying.',
                        ),
                        icon: const Icon(Icons.share),
                        label: const Text('Share UPI ID'),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: saving ? null : _saveProfile,
                  child: const Text('Save business profile'),
                ),
                OutlinedButton.icon(
                  onPressed: () {
                    final profile = _fromForm();
                    final problem = profile.validate();
                    if (problem != null) {
                      toolsSnack(context, problem);
                      return;
                    }
                    shareToolsText(profile.shareText());
                  },
                  icon: const Icon(Icons.share),
                  label: const Text('Share profile as text'),
                ),
              ],
            ),
    );
  }
}
