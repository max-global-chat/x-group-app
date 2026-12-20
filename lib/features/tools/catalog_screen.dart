import 'package:flutter/material.dart';

import '../../data/business_tools.dart';
import 'tools_common.dart';

/// Catalog / listings: local CRUD + share as text. There is no
/// online shop and no checkout — customers message the owner.
class CatalogScreen extends StatefulWidget {
  const CatalogScreen({super.key, required this.store});
  final BusinessToolsStore store;

  @override
  State<CatalogScreen> createState() => _CatalogScreenState();
}

class _CatalogScreenState extends State<CatalogScreen>
    with ToolsDataState<CatalogScreen> {
  @override
  BusinessToolsStore get store => widget.store;

  Future<void> _edit(CatalogItem? existing) async {
    final title = TextEditingController(text: existing?.title ?? '');
    final description = TextEditingController(
      text: existing?.description ?? '',
    );
    final price = TextEditingController(
      text: existing?.pricePaise == null
          ? ''
          : (existing!.pricePaise! / 100).toStringAsFixed(
              existing.pricePaise! % 100 == 0 ? 0 : 2,
            ),
    );
    final link = TextEditingController(text: existing?.link ?? '');
    final sku = TextEditingController(text: existing?.sku ?? '');
    var visible = existing?.visible ?? true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: Text(existing == null ? 'New listing' : 'Edit listing'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  key: const Key('catalog-title'),
                  controller: title,
                  maxLength: 120,
                  decoration: const InputDecoration(
                    labelText: 'Title',
                    hintText: 'Chocolate cake 500g',
                  ),
                ),
                TextField(
                  controller: description,
                  maxLines: 3,
                  maxLength: 1000,
                  decoration: const InputDecoration(labelText: 'Description'),
                ),
                TextField(
                  key: const Key('catalog-price'),
                  controller: price,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Price in ₹ (blank = ask for price)',
                  ),
                ),
                TextField(
                  controller: link,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: 'Link (optional)',
                  ),
                ),
                TextField(
                  controller: sku,
                  decoration: const InputDecoration(
                    labelText: 'Code / SKU (optional)',
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Show in shared catalog'),
                  value: visible,
                  onChanged: (v) => setLocal(() => visible = v),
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
      ),
    );
    if (ok != true || data == null) return;
    if (title.text.trim().isEmpty) {
      if (mounted) toolsSnack(context, 'Give the listing a title.');
      return;
    }
    int? pricePaise;
    if (price.text.trim().isNotEmpty) {
      pricePaise = parseRupeesToPaise(price.text);
      if (pricePaise == null) {
        if (mounted) {
          toolsSnack(
            context,
            'Price must be a plain amount, like 499 or 499.50.',
          );
        }
        return;
      }
    }
    if (link.text.trim().isNotEmpty && normalizeWebUrl(link.text) == null) {
      if (mounted) toolsSnack(context, 'That link is not a valid web link.');
      return;
    }
    final d = data!;
    final item = CatalogItem(
      id: existing?.id ?? store.newId('item'),
      title: title.text.trim(),
      description: description.text.trim(),
      pricePaise: pricePaise,
      link: link.text.trim().isEmpty ? '' : normalizeWebUrl(link.text)!,
      sku: sku.text.trim(),
      visible: visible,
    );
    final next = existing == null
        ? [...d.catalog, item]
        : [
            for (final e in d.catalog)
              if (e.id == item.id) item else e,
          ];
    if (next.length > BusinessToolsPolicy.maxCatalogItems) {
      if (mounted) toolsSnack(context, 'Catalog is full.');
      return;
    }
    await save(d.copyWith(catalog: next), 'Listing saved on this phone');
  }

  @override
  Widget build(BuildContext context) {
    final d = data;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Catalog'),
        actions: [
          IconButton(
            icon: const Icon(Icons.share),
            tooltip: 'Share whole catalog',
            onPressed: d == null || d.catalog.every((c) => !c.visible)
                ? null
                : () => shareToolsText(d.catalogShareText()),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: d == null ? null : () => _edit(null),
        icon: const Icon(Icons.add),
        label: const Text('Add listing'),
      ),
      body: d == null
          ? loadingBody()
          : ListView(
              children: [
                const ToolsNote(
                  'Your catalog lives on this phone. Share a '
                  'listing or the whole catalog as text into any '
                  'chat or app — customers then message you to '
                  'order. There is no online checkout in X Group.',
                ),
                if (d.catalog.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      'No listings yet. Add your first product '
                      'or service.',
                      textAlign: TextAlign.center,
                    ),
                  ),
                for (final item in d.catalog)
                  ListTile(
                    leading: Icon(
                      item.visible
                          ? Icons.shopping_bag_outlined
                          : Icons.visibility_off_outlined,
                    ),
                    title: Text(item.title),
                    subtitle: Text(
                      [
                        item.priceLabel,
                        if (!item.visible) 'hidden from shared catalog',
                        if (item.description.isNotEmpty) item.description,
                      ].join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () => _edit(item),
                    trailing: PopupMenuButton<String>(
                      onSelected: (action) async {
                        switch (action) {
                          case 'share':
                            await shareToolsText(item.shareText(d.profile));
                          case 'copy':
                            await copyToolsText(
                              context,
                              item.shareText(d.profile),
                              'Listing',
                            );
                          case 'toggle':
                            await save(
                              d.copyWith(
                                catalog: [
                                  for (final e in d.catalog)
                                    if (e.id == item.id)
                                      e.copyWith(visible: !e.visible)
                                    else
                                      e,
                                ],
                              ),
                            );
                          case 'delete':
                            if (await confirmToolsDelete(
                              context,
                              '“${item.title}”',
                            )) {
                              await save(
                                d.copyWith(
                                  catalog: [
                                    for (final e in d.catalog)
                                      if (e.id != item.id) e,
                                  ],
                                ),
                                'Deleted',
                              );
                            }
                        }
                      },
                      itemBuilder: (_) => [
                        const PopupMenuItem(
                          value: 'share',
                          child: Text('Share listing'),
                        ),
                        const PopupMenuItem(
                          value: 'copy',
                          child: Text('Copy listing text'),
                        ),
                        PopupMenuItem(
                          value: 'toggle',
                          child: Text(
                            item.visible
                                ? 'Hide from shared catalog'
                                : 'Show in shared catalog',
                          ),
                        ),
                        const PopupMenuItem(
                          value: 'delete',
                          child: Text('Delete'),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 80),
              ],
            ),
    );
  }
}
