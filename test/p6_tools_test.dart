import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:x_group_app/data/auth/auth_models.dart';
import 'package:x_group_app/data/business_tools.dart';
import 'package:x_group_app/data/help_center.dart';
import 'package:x_group_app/features/help/help_screen.dart';
import 'package:x_group_app/features/tools/orders_screen.dart';
import 'package:x_group_app/features/tools/tools_screen.dart';

void main() {
  group('money (display / manual records only)', () {
    test('payments are hard-disabled, no gateway', () {
      expect(BusinessToolsPolicy.paymentsEnabled, isFalse);
      expect(
        BusinessToolsPolicy.paymentsDisabledReason,
        contains('no money moves'),
      );
    });

    test('rupee format uses Indian grouping', () {
      expect(formatRupees(0), '₹0.00');
      expect(formatRupees(49900), '₹499.00');
      expect(formatRupees(12345650), '₹1,23,456.50');
      expect(formatRupees(-150), '-₹1.50');
    });

    test('parse amounts, reject junk', () {
      expect(parseRupeesToPaise('499'), 49900);
      expect(parseRupeesToPaise('₹1,250.5'), 125050);
      expect(parseRupeesToPaise(''), isNull);
      expect(parseRupeesToPaise('-5'), isNull);
      expect(parseRupeesToPaise('5.999'), isNull);
      expect(parseRupeesToPaise('abc'), isNull);
    });
  });

  group('links and UPI (display only)', () {
    test('normalize web urls, reject dangerous schemes', () {
      expect(normalizeWebUrl('example.com/menu'), 'https://example.com/menu');
      expect(normalizeWebUrl('https://example.com'), 'https://example.com');
      expect(normalizeWebUrl('javascript:alert(1)'), isNull);
      expect(normalizeWebUrl('data:text/html,x'), isNull);
      expect(normalizeWebUrl('not a url'), isNull);
      expect(normalizeWebUrl('https://user:pass@example.com'), isNull);
    });

    test('UPI id validation and display payload', () {
      expect(isValidUpiId('shop@okhdfc'), isTrue);
      expect(isValidUpiId('shop.name-1@okaxis'), isTrue);
      expect(isValidUpiId('not-an-id'), isFalse);
      expect(isValidUpiId('@okhdfc'), isFalse);
      final payload = upiDisplayPayload(
        upiId: 'shop@okhdfc',
        payeeName: 'My Shop',
      );
      expect(payload, startsWith('upi://pay?pa=shop%40okhdfc'));
      expect(payload, contains('pn=My%20Shop'));
      expect(payload, contains('cu=INR'));
      // Display only: no amount is baked in.
      expect(payload, isNot(contains('am=')));
    });
  });

  group('business profile', () {
    const profile = BusinessProfile(
      enabled: true,
      name: 'Fresh Bakery',
      category: 'Bakery',
      description: 'Breads and cakes',
      address: '12 MG Road',
      website: 'bakery.example.com',
      instagram: 'instagram.com/freshbakery',
      xHandle: '@freshbakery',
      upiId: 'freshbakery@okhdfc',
      hours: [
        DayHours(openMin: 540, closeMin: 1080), // Mon 9-6
        DayHours(closed: true),
      ],
    );

    test('validation', () {
      expect(profile.validate(), isNull);
      expect(const BusinessProfile(enabled: true).validate(), contains('name'));
      expect(profile.copyWith(upiId: 'bad').validate(), contains('UPI'));
      expect(
        profile.copyWith(website: 'javascript:x').validate(),
        contains('link'),
      );
    });

    test('hours: open, closed day, overnight', () {
      // 2026-12-21 is a Monday; 2026-12-22 a Tuesday.
      expect(profile.isOpenAt(DateTime(2026, 12, 21, 10)), isTrue);
      expect(profile.isOpenAt(DateTime(2026, 12, 21, 20)), isFalse);
      expect(profile.isOpenAt(DateTime(2026, 12, 22, 10)), isFalse);
      const night = DayHours(openMin: 18 * 60, closeMin: 2 * 60);
      expect(night.isOpenAtMinutes(23 * 60), isTrue);
      expect(night.isOpenAtMinutes(1 * 60), isTrue);
      expect(night.isOpenAtMinutes(12 * 60), isFalse);
      expect(formatMinutes(0), '12:00 AM');
      expect(formatMinutes(13 * 60 + 5), '1:05 PM');
    });

    test('share text carries hours, links, UPI warning', () {
      final text = profile.shareText();
      expect(text, contains('Fresh Bakery'));
      expect(text, contains('Monday: 9:00 AM – 6:00 PM'));
      expect(text, contains('Tuesday: Closed'));
      expect(text, contains('https://bakery.example.com'));
      expect(text, contains('X: @freshbakery'));
      expect(text, contains('check the name'));
      expect(text, contains('no phone number'));
    });
  });

  group('greeting / away / quick replies / lists', () {
    test('away applies outside hours only when configured', () {
      const data = BusinessToolsData(
        profile: BusinessProfile(
          hours: [DayHours(openMin: 540, closeMin: 1080)],
        ),
        away: AutoMessage(enabled: true, text: 'away'),
      );
      expect(data.awayAppliesAt(DateTime(2026, 12, 21, 10)), isFalse);
      expect(data.awayAppliesAt(DateTime(2026, 12, 21, 21)), isTrue);
      final always = data.copyWith(
        away: data.away.copyWith(outsideHoursOnly: false),
      );
      expect(always.awayAppliesAt(DateTime(2026, 12, 21, 10)), isTrue);
      final off = data.copyWith(away: data.away.copyWith(enabled: false));
      expect(off.awayAppliesAt(DateTime(2026, 12, 21, 21)), isFalse);
    });

    test('quick reply shortcut validation', () {
      expect(QuickReply.normalizeShortcut('/Price'), 'price');
      expect(QuickReply.validate('/price', 'It is ₹499'), isNull);
      expect(QuickReply.validate('/bad shortcut!', 'x'), isNotNull);
      expect(QuickReply.validate('/price', '  '), isNotNull);
    });

    test('customer list member parsing dedupes and caps', () {
      expect(CustomerList.parseMembers('Asha\n@ravi, asha\n\nMeera'), [
        'Asha',
        '@ravi',
        'Meera',
      ]);
    });
  });

  group('catalog, orders, manual payments', () {
    const data = BusinessToolsData(
      profile: BusinessProfile(name: 'Fresh Bakery', upiId: 'fb@okhdfc'),
      catalog: [
        CatalogItem(id: 'a', title: 'Cake', pricePaise: 49900),
        CatalogItem(id: 'b', title: 'Secret', visible: false),
        CatalogItem(id: 'c', title: 'Custom order'),
      ],
      orders: [
        ManualOrder(
          id: 'o1',
          customer: 'Asha',
          itemTitle: 'Cake',
          amountPaise: 49900,
        ),
        ManualOrder(
          id: 'o2',
          customer: 'Ravi',
          itemTitle: 'Cake',
          amountPaise: 10000,
          status: OrderStatus.cancelled,
        ),
      ],
      payments: [
        ManualPaymentRecord(
          id: 'p1',
          customer: 'Asha',
          amountPaise: 49900,
          method: PaymentMethod.upi,
        ),
        ManualPaymentRecord(
          id: 'p2',
          customer: 'Ravi',
          amountPaise: 20000,
          received: false,
        ),
      ],
    );

    test('catalog share hides hidden items, warns on UPI', () {
      final text = data.catalogShareText();
      expect(text, contains('Cake — ₹499.00'));
      expect(text, contains('Custom order — Ask for price'));
      expect(text, isNot(contains('Secret')));
      expect(text, contains('check the name'));
      expect(
        data.catalog.first.shareText(data.profile),
        contains('Message me on X Group to order'),
      );
    });

    test('manual totals exclude cancelled / pending correctly', () {
      expect(data.openOrderTotalPaise, 49900);
      expect(data.receivedTotalPaise, 49900);
      expect(data.pendingPaymentTotalPaise, 20000);
    });
  });

  group('persistence', () {
    test('round-trips through the settings blob', () async {
      final backing = <String, String>{};
      final store = BusinessToolsStore.memory(backing);
      await store.save(
        const BusinessToolsData(
          profile: BusinessProfile(
            enabled: true,
            name: 'Shop',
            upiId: 'shop@okaxis',
          ),
          greeting: AutoMessage(enabled: true, text: 'Namaste!'),
          quickReplies: [
            QuickReply(id: 'q1', shortcut: 'price', message: '₹499'),
          ],
          lists: [
            CustomerList(id: 'l1', name: 'Regulars', members: ['Asha']),
          ],
          catalog: [CatalogItem(id: 'c1', title: 'Cake', pricePaise: 100)],
          orders: [
            ManualOrder(
              id: 'o1',
              customer: 'Asha',
              itemTitle: 'Cake',
              amountPaise: 100,
              status: OrderStatus.confirmed,
            ),
          ],
          payments: [
            ManualPaymentRecord(id: 'p1', customer: 'Asha', amountPaise: 100),
          ],
        ),
      );
      expect(backing.keys, [BusinessToolsPolicy.storageKey]);
      // Fresh store over the same backing = app restart.
      final loaded = await BusinessToolsStore.memory(backing).load();
      expect(loaded.profile.name, 'Shop');
      expect(loaded.profile.upiId, 'shop@okaxis');
      expect(loaded.profile.weekHours, hasLength(7));
      expect(loaded.greeting.text, 'Namaste!');
      expect(loaded.quickReplies.single.shortcut, 'price');
      expect(loaded.lists.single.members, ['Asha']);
      expect(loaded.catalog.single.title, 'Cake');
      expect(loaded.orders.single.status, OrderStatus.confirmed);
      expect(loaded.payments.single.amountPaise, 100);
    });

    test('corrupt blob falls back to defaults, caps enforced', () async {
      final backing = {BusinessToolsPolicy.storageKey: '{not json'};
      final loaded = await BusinessToolsStore.memory(backing).load();
      expect(loaded.catalog, isEmpty);
      expect(loaded.greeting.text, isNotEmpty);

      final many = BusinessToolsData.fromJson({
        'catalog': [
          for (var i = 0; i < 500; i++) {'id': 'c$i', 'title': 'T$i'},
        ],
        'quickReplies': [
          for (var i = 0; i < 500; i++)
            {'id': 'q$i', 'shortcut': 's$i', 'message': 'm'},
        ],
      });
      expect(many.catalog, hasLength(BusinessToolsPolicy.maxCatalogItems));
      expect(many.quickReplies, hasLength(BusinessToolsPolicy.maxQuickReplies));
      // JSON encoding of the whole blob stays plain data.
      expect(jsonEncode(many.toJson()), contains('"v":1'));
    });
  });

  group('help center', () {
    test('privacy and terms state the real limits', () {
      final privacy = HelpCenterContent.privacy
          .map((s) => '${s.title} ${s.body}')
          .join('\n');
      final terms = HelpCenterContent.terms
          .map((s) => '${s.title} ${s.body}')
          .join('\n');
      expect(privacy, contains('end-to-end encrypted'));
      expect(privacy, contains('no payment gateway'));
      expect(privacy, contains('5,000'));
      expect(terms, contains('manual'));
      expect(terms, contains('does not take orders'));
      expect(
        HelpCenterContent.appInfoFacts.map((f) => f.$2).join(' '),
        contains('no money moves'),
      );
    });

    test('channel report validation and ticket text', () {
      const bad = ChannelReport(
        id: 'r1',
        target: ReportTarget.channel,
        targetName: ' ',
        reason: 'Spam or scam',
      );
      expect(bad.validate(), contains('channel'));
      const good = ChannelReport(
        id: 'r2',
        target: ReportTarget.channel,
        targetName: 'Free Money Daily',
        reason: 'Spam or scam',
        details: 'Posts fake giveaways',
      );
      expect(good.validate(), isNull);
      expect(good.ticketTitle, startsWith('[Report: Channel]'));
      expect(good.ticketDescription, contains('fake giveaways'));
    });

    test('report log persists newest first, capped', () async {
      final backing = <String, String>{};
      final log = ReportLog.memory(backing);
      await log.add(
        const ChannelReport(
          id: 'r1',
          target: ReportTarget.group,
          targetName: 'G',
          reason: 'Spam or scam',
        ),
      );
      final after = await log.add(
        const ChannelReport(
          id: 'r2',
          target: ReportTarget.user,
          targetName: '@x',
          reason: 'Impersonation',
          ticketId: 'T-9',
        ),
      );
      expect(after.map((r) => r.id), ['r2', 'r1']);
      final reloaded = await ReportLog.memory(backing).load();
      expect(reloaded.first.ticketId, 'T-9');
      expect(reloaded.last.ticketId, isNull); // not sent yet, honestly
    });

    test('FAQ answers business, payments and reporting', () {
      expect(Faq.search('upi payment'), isNotEmpty);
      expect(Faq.search('catalog'), isNotEmpty);
      expect(Faq.search('report channel'), isNotEmpty);
    });
  });

  group('widgets', () {
    Future<void> pumpTools(
      WidgetTester tester,
      BusinessToolsStore store,
    ) async {
      await tester.pumpWidget(MaterialApp(home: ToolsScreen(store: store)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }

    testWidgets('tools hub lists every tool', (tester) async {
      await pumpTools(tester, BusinessToolsStore.memory());
      for (final label in [
        'Business profile',
        'Catalog',
        'Orders',
        'Payments',
        'Greeting message',
        'Away message',
        'Quick replies',
        'Customer lists',
      ]) {
        await tester.scrollUntilVisible(find.text(label), 120);
        expect(find.text(label), findsOneWidget, reason: label);
      }
      expect(find.textContaining('manual records only'), findsWidgets);
    });

    testWidgets('add a catalog listing and a quick reply', (tester) async {
      final backing = <String, String>{};
      final store = BusinessToolsStore.memory(backing);
      await pumpTools(tester, store);

      await tester.tap(find.text('Catalog'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add listing'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('catalog-title')),
        'Chocolate cake',
      );
      await tester.enterText(find.byKey(const Key('catalog-price')), '499');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('Chocolate cake'), findsOneWidget);
      expect(find.textContaining('₹499.00'), findsOneWidget);

      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('Quick replies'), 120);
      await tester.tap(find.text('Quick replies'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('quick-reply-shortcut')),
        '/price',
      );
      await tester.enterText(
        find.byKey(const Key('quick-reply-message')),
        'Cake is ₹499',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text('/price'), findsOneWidget);

      final loaded = await BusinessToolsStore.memory(backing).load();
      expect(loaded.catalog.single.title, 'Chocolate cake');
      expect(loaded.catalog.single.pricePaise, 49900);
      expect(loaded.quickReplies.single.shortcut, 'price');
    });

    testWidgets('payments screen: gateway clearly disabled', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: OrdersScreen(
            store: BusinessToolsStore.memory(),
            paymentsFirst: true,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.textContaining('no money moves'), findsOneWidget);
      expect(find.text('Online payments — not available'), findsOneWidget);
      final button = tester.widget<FilledButton>(
        find.widgetWithText(
          FilledButton,
          'Collect payment online (unavailable)',
        ),
      );
      expect(button.onPressed, isNull);
    });

    testWidgets('legal doc and app info render offline', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: LegalDocScreen(
            title: HelpCenterContent.privacyTitle,
            sections: HelpCenterContent.privacy,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Privacy policy'), findsOneWidget);
      expect(find.textContaining('end-to-end encrypted'), findsWidgets);

      await tester.pumpWidget(const MaterialApp(home: AppInfoScreen()));
      await tester.pump();
      expect(find.text('App info'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('Open-source licences'), 120);
      expect(find.text('Open-source licences'), findsOneWidget);
    });
  });
}
