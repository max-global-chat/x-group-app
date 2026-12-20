import 'dart:convert';

/// Phase 6 — Business / Creator tools (local-first).
///
/// Everything here lives ONLY on this phone (one JSON blob in the
/// existing `settings` table, so no schema bump and nothing leaves
/// the device). There is deliberately NO payment gateway and NO
/// money movement anywhere in this file:
///  * the UPI QR is display-only (the user shows it; a customer
///    scans it with their own UPI app — X Group never opens,
///    sends or confirms a payment), and
///  * orders / payments are manual records the owner types in,
///    like a notebook. Nothing is charged, settled or verified.
abstract final class BusinessToolsPolicy {
  /// Hard off. Flipping this needs a real gateway, KYC, refunds
  /// and a separate explicit decision — never a silent toggle.
  static const paymentsEnabled = false;
  static const paymentsDisabledReason =
      'Online payments are not available in X Group. No payment '
      'gateway is connected and no money moves through the app. '
      'Orders and payments here are manual records only — '
      'collect payment yourself (for example by showing your '
      'UPI QR) and note it down here.';
  static const autoReplyNote =
      'Saved on this phone. Automatic sending is not switched '
      'on yet, so nothing is sent for you — copy the text into '
      'a chat, or save it as a quick reply.';
  static const storageKey = 'p6_business_tools_v1';
  static const maxQuickReplies = 50;
  static const maxCatalogItems = 200;
  static const maxLists = 50;
  static const maxOrders = 500;
  static const maxPaymentRecords = 500;
  static const maxLinks = 10;
}

String _s(Object? v, [int max = 500]) {
  final t = (v is String ? v : '').trim();
  return t.length <= max ? t : t.substring(0, max);
}

bool _b(Object? v) => v == true;
int _i(Object? v, [int fallback = 0]) => v is num ? v.toInt() : fallback;
List<dynamic> _l(Object? v) => v is List ? v : const [];
Map<String, dynamic> _m(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : const {};

/// ₹ formatting with Indian digit grouping (1,23,456.50).
String formatRupees(int paise) {
  final neg = paise < 0;
  final abs = paise.abs();
  final rupees = '${abs ~/ 100}';
  final rem = (abs % 100).toString().padLeft(2, '0');
  String grouped;
  if (rupees.length <= 3) {
    grouped = rupees;
  } else {
    final head = rupees.substring(0, rupees.length - 3);
    final tail = rupees.substring(rupees.length - 3);
    final parts = <String>[];
    var rest = head;
    while (rest.length > 2) {
      parts.insert(0, rest.substring(rest.length - 2));
      rest = rest.substring(0, rest.length - 2);
    }
    if (rest.isNotEmpty) parts.insert(0, rest);
    grouped = [...parts, tail].join(',');
  }
  return '${neg ? '-' : ''}₹$grouped.$rem';
}

/// Parse a user-typed amount ("1,250", "₹99.5") into paise.
/// Returns null when it is not a plain non-negative amount.
int? parseRupeesToPaise(String input) {
  final cleaned = input
      .trim()
      .replaceAll('₹', '')
      .replaceAll(',', '')
      .replaceAll(' ', '');
  if (cleaned.isEmpty) return null;
  if (!RegExp(r'^\d+(\.\d{1,2})?$').hasMatch(cleaned)) return null;
  final parts = cleaned.split('.');
  final rupees = int.tryParse(parts[0]);
  if (rupees == null || rupees > 100000000) return null;
  final paise = parts.length == 1 ? 0 : int.parse(parts[1].padRight(2, '0'));
  return rupees * 100 + paise;
}

/// Normalise a user-typed link to an https URL, or null when it
/// is not a safe web link (javascript:/data:/file: never pass).
String? normalizeWebUrl(String input) {
  var t = input.trim();
  if (t.isEmpty || t.contains(' ') || t.length > 500) return null;
  if (!t.contains('://')) t = 'https://$t';
  final uri = Uri.tryParse(t);
  if (uri == null) return null;
  if (uri.scheme != 'https' && uri.scheme != 'http') return null;
  if (!uri.host.contains('.') || uri.host.startsWith('.')) return null;
  if (uri.userInfo.isNotEmpty) return null;
  return uri.toString();
}

final _upiPattern = RegExp(r'^[A-Za-z0-9._\-]{2,64}@[A-Za-z]{2,32}$');

bool isValidUpiId(String input) => _upiPattern.hasMatch(input.trim());

/// Display-only UPI payload for a QR code / copyable text.
/// X Group never launches this URI and never moves money.
String upiDisplayPayload({required String upiId, String payeeName = ''}) {
  final pa = Uri.encodeComponent(upiId.trim());
  final pn = Uri.encodeComponent(
    payeeName.trim().isEmpty ? 'X Group' : payeeName.trim(),
  );
  return 'upi://pay?pa=$pa&pn=$pn&cu=INR';
}

class BusinessLink {
  const BusinessLink({required this.label, required this.url});
  final String label;
  final String url;
  Map<String, dynamic> toJson() => {'label': label, 'url': url};
  factory BusinessLink.fromJson(Map<String, dynamic> j) =>
      BusinessLink(label: _s(j['label'], 40), url: _s(j['url'], 500));
}

/// One weekday's hours. Minutes from midnight; [closed] wins.
/// close <= open means "past midnight" (e.g. 18:00–02:00).
class DayHours {
  const DayHours({
    this.closed = false,
    this.openMin = 540,
    this.closeMin = 1080,
  });
  final bool closed;
  final int openMin;
  final int closeMin;

  bool isOpenAtMinutes(int minute) {
    if (closed) return false;
    if (closeMin > openMin) return minute >= openMin && minute < closeMin;
    return minute >= openMin || minute < closeMin; // overnight
  }

  String get label => closed
      ? 'Closed'
      : '${formatMinutes(openMin)} – ${formatMinutes(closeMin)}';

  Map<String, dynamic> toJson() => {
    'closed': closed,
    'open': openMin,
    'close': closeMin,
  };
  factory DayHours.fromJson(Map<String, dynamic> j) => DayHours(
    closed: _b(j['closed']),
    openMin: _i(j['open'], 540).clamp(0, 1439),
    closeMin: _i(j['close'], 1080).clamp(0, 1439),
  );
}

String formatMinutes(int minute) {
  final h24 = (minute ~/ 60) % 24;
  final m = (minute % 60).toString().padLeft(2, '0');
  final suffix = h24 < 12 ? 'AM' : 'PM';
  final h12 = h24 % 12 == 0 ? 12 : h24 % 12;
  return '$h12:$m $suffix';
}

const weekdayNames = [
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

class BusinessProfile {
  const BusinessProfile({
    this.enabled = false,
    this.name = '',
    this.category = '',
    this.description = '',
    this.address = '',
    this.email = '',
    this.website = '',
    this.instagram = '',
    this.facebook = '',
    this.youtube = '',
    this.xHandle = '',
    this.links = const [],
    this.upiId = '',
    this.upiName = '',
    this.hours = const [],
  });

  final bool enabled;
  final String name;
  final String category;
  final String description;
  final String address;
  final String email;
  final String website;
  final String instagram;
  final String facebook;
  final String youtube;
  final String xHandle;
  final List<BusinessLink> links;

  /// Display only — shown as a QR / copyable text. Never charged.
  final String upiId;
  final String upiName;

  /// Exactly 7 entries, Monday first (padded on read).
  final List<DayHours> hours;

  List<DayHours> get weekHours => [
    for (var i = 0; i < 7; i++) i < hours.length ? hours[i] : const DayHours(),
  ];

  bool isOpenAt(DateTime now) =>
      weekHours[now.weekday - 1].isOpenAtMinutes(now.hour * 60 + now.minute);

  String? validate() {
    if (enabled && name.trim().isEmpty) {
      return 'Give your business or channel a name.';
    }
    if (upiId.trim().isNotEmpty && !isValidUpiId(upiId)) {
      return 'That UPI ID does not look right (example: name@okhdfc).';
    }
    for (final url in [website, instagram, facebook, youtube]) {
      if (url.trim().isNotEmpty && normalizeWebUrl(url) == null) {
        return 'One of the links is not a valid web link.';
      }
    }
    for (final link in links) {
      if (normalizeWebUrl(link.url) == null) {
        return 'The link “${link.label}” is not a valid web link.';
      }
    }
    if (email.trim().isNotEmpty &&
        !RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(email.trim())) {
      return 'That email address does not look right.';
    }
    return null;
  }

  /// Plain-text profile card for the share sheet.
  String shareText() {
    final lines = <String>[
      if (name.trim().isNotEmpty) name.trim(),
      if (category.trim().isNotEmpty) category.trim(),
      if (description.trim().isNotEmpty) description.trim(),
      if (address.trim().isNotEmpty) '📍 ${address.trim()}',
      for (var i = 0; i < 7; i++) '${weekdayNames[i]}: ${weekHours[i].label}',
      if (website.trim().isNotEmpty) normalizeWebUrl(website) ?? website,
      if (instagram.trim().isNotEmpty)
        'Instagram: ${normalizeWebUrl(instagram) ?? instagram}',
      if (facebook.trim().isNotEmpty)
        'Facebook: ${normalizeWebUrl(facebook) ?? facebook}',
      if (youtube.trim().isNotEmpty)
        'YouTube: ${normalizeWebUrl(youtube) ?? youtube}',
      if (xHandle.trim().isNotEmpty)
        'X: @${xHandle.trim().replaceAll('@', '')}',
      for (final l in links) '${l.label}: ${normalizeWebUrl(l.url) ?? l.url}',
      if (upiId.trim().isNotEmpty)
        'UPI ID: ${upiId.trim()} (please check the name in your '
            'UPI app before paying)',
      'Message me on X Group — no phone number needed.',
    ];
    return lines.join('\n');
  }

  BusinessProfile copyWith({
    bool? enabled,
    String? name,
    String? category,
    String? description,
    String? address,
    String? email,
    String? website,
    String? instagram,
    String? facebook,
    String? youtube,
    String? xHandle,
    List<BusinessLink>? links,
    String? upiId,
    String? upiName,
    List<DayHours>? hours,
  }) => BusinessProfile(
    enabled: enabled ?? this.enabled,
    name: name ?? this.name,
    category: category ?? this.category,
    description: description ?? this.description,
    address: address ?? this.address,
    email: email ?? this.email,
    website: website ?? this.website,
    instagram: instagram ?? this.instagram,
    facebook: facebook ?? this.facebook,
    youtube: youtube ?? this.youtube,
    xHandle: xHandle ?? this.xHandle,
    links: links ?? this.links,
    upiId: upiId ?? this.upiId,
    upiName: upiName ?? this.upiName,
    hours: hours ?? this.hours,
  );

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'name': name,
    'category': category,
    'description': description,
    'address': address,
    'email': email,
    'website': website,
    'instagram': instagram,
    'facebook': facebook,
    'youtube': youtube,
    'x': xHandle,
    'links': [for (final l in links) l.toJson()],
    'upiId': upiId,
    'upiName': upiName,
    'hours': [for (final h in weekHours) h.toJson()],
  };

  factory BusinessProfile.fromJson(Map<String, dynamic> j) => BusinessProfile(
    enabled: _b(j['enabled']),
    name: _s(j['name'], 80),
    category: _s(j['category'], 60),
    description: _s(j['description'], 1000),
    address: _s(j['address'], 300),
    email: _s(j['email'], 120),
    website: _s(j['website']),
    instagram: _s(j['instagram']),
    facebook: _s(j['facebook']),
    youtube: _s(j['youtube']),
    xHandle: _s(j['x'], 40),
    links: [
      for (final e in _l(j['links']).take(BusinessToolsPolicy.maxLinks))
        BusinessLink.fromJson(_m(e)),
    ],
    upiId: _s(j['upiId'], 80),
    upiName: _s(j['upiName'], 80),
    hours: [for (final e in _l(j['hours']).take(7)) DayHours.fromJson(_m(e))],
  );
}

class AutoMessage {
  const AutoMessage({
    this.enabled = false,
    this.text = '',
    this.outsideHoursOnly = true,
  });
  final bool enabled;
  final String text;

  /// Away message only: true = applies outside business hours.
  final bool outsideHoursOnly;

  AutoMessage copyWith({bool? enabled, String? text, bool? outsideHoursOnly}) =>
      AutoMessage(
        enabled: enabled ?? this.enabled,
        text: text ?? this.text,
        outsideHoursOnly: outsideHoursOnly ?? this.outsideHoursOnly,
      );

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'text': text,
    'outsideHoursOnly': outsideHoursOnly,
  };
  factory AutoMessage.fromJson(Map<String, dynamic> j) => AutoMessage(
    enabled: _b(j['enabled']),
    text: _s(j['text'], 1000),
    outsideHoursOnly: j['outsideHoursOnly'] != false,
  );
}

class QuickReply {
  const QuickReply({
    required this.id,
    required this.shortcut,
    required this.message,
  });
  final String id;

  /// Stored without the leading slash, lowercase (e.g. `price`).
  final String shortcut;
  final String message;

  static String normalizeShortcut(String input) =>
      input.trim().toLowerCase().replaceFirst(RegExp(r'^/'), '');

  static String? validate(String shortcut, String message) {
    final s = normalizeShortcut(shortcut);
    if (!RegExp(r'^[a-z0-9_]{1,24}$').hasMatch(s)) {
      return 'Shortcut: 1–24 letters, numbers or _ (example: /price).';
    }
    if (message.trim().isEmpty) return 'Write the reply message.';
    return null;
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'shortcut': shortcut,
    'message': message,
  };
  factory QuickReply.fromJson(Map<String, dynamic> j) => QuickReply(
    id: _s(j['id'], 64),
    shortcut: normalizeShortcut(_s(j['shortcut'], 24)),
    message: _s(j['message'], 2000),
  );
}

/// A named customer / audience list kept on this phone.
/// Sending to a list is NOT enabled — this is organisation only,
/// never a silent broadcast.
class CustomerList {
  const CustomerList({
    required this.id,
    required this.name,
    this.members = const [],
    this.note = '',
  });
  final String id;
  final String name;

  /// Free-text names / @usernames the owner typed.
  final List<String> members;
  final String note;

  static List<String> parseMembers(String input) {
    final seen = <String>{};
    final out = <String>[];
    for (final part in input.split(RegExp(r'[\n,]'))) {
      final t = part.trim();
      if (t.isEmpty || !seen.add(t.toLowerCase())) continue;
      out.add(t.length > 60 ? t.substring(0, 60) : t);
      if (out.length >= 500) break;
    }
    return out;
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'members': members,
    'note': note,
  };
  factory CustomerList.fromJson(Map<String, dynamic> j) => CustomerList(
    id: _s(j['id'], 64),
    name: _s(j['name'], 80),
    members: [for (final e in _l(j['members']).take(500)) _s(e, 60)],
    note: _s(j['note'], 500),
  );
}

class CatalogItem {
  const CatalogItem({
    required this.id,
    required this.title,
    this.description = '',
    this.pricePaise,
    this.link = '',
    this.sku = '',
    this.visible = true,
  });
  final String id;
  final String title;
  final String description;

  /// Null = "ask for price". Display only; nothing is charged.
  final int? pricePaise;
  final String link;
  final String sku;
  final bool visible;

  String get priceLabel =>
      pricePaise == null ? 'Ask for price' : formatRupees(pricePaise!);

  String shareText(BusinessProfile profile) {
    final lines = <String>[
      title.trim(),
      priceLabel,
      if (description.trim().isNotEmpty) description.trim(),
      if (sku.trim().isNotEmpty) 'Code: ${sku.trim()}',
      if (link.trim().isNotEmpty) normalizeWebUrl(link) ?? link.trim(),
      if (profile.name.trim().isNotEmpty) 'From ${profile.name.trim()}',
      if (profile.upiId.trim().isNotEmpty)
        'UPI ID: ${profile.upiId.trim()} (please check the name '
            'in your UPI app before paying)',
      'Message me on X Group to order — no phone number needed.',
    ];
    return lines.join('\n');
  }

  CatalogItem copyWith({
    String? title,
    String? description,
    int? pricePaise,
    bool clearPrice = false,
    String? link,
    String? sku,
    bool? visible,
  }) => CatalogItem(
    id: id,
    title: title ?? this.title,
    description: description ?? this.description,
    pricePaise: clearPrice ? null : (pricePaise ?? this.pricePaise),
    link: link ?? this.link,
    sku: sku ?? this.sku,
    visible: visible ?? this.visible,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'description': description,
    'pricePaise': pricePaise,
    'link': link,
    'sku': sku,
    'visible': visible,
  };
  factory CatalogItem.fromJson(Map<String, dynamic> j) => CatalogItem(
    id: _s(j['id'], 64),
    title: _s(j['title'], 120),
    description: _s(j['description'], 1000),
    pricePaise: j['pricePaise'] is num
        ? (j['pricePaise'] as num).toInt().clamp(0, 10000000000)
        : null,
    link: _s(j['link']),
    sku: _s(j['sku'], 40),
    visible: j['visible'] != false,
  );
}

enum OrderStatus { pending, confirmed, delivered, cancelled }

extension OrderStatusLabel on OrderStatus {
  String get label => switch (this) {
    OrderStatus.pending => 'Pending',
    OrderStatus.confirmed => 'Confirmed',
    OrderStatus.delivered => 'Delivered',
    OrderStatus.cancelled => 'Cancelled',
  };
}

/// A manual notebook entry. Creating one charges nobody and
/// notifies nobody.
class ManualOrder {
  const ManualOrder({
    required this.id,
    required this.customer,
    required this.itemTitle,
    this.quantity = 1,
    this.amountPaise = 0,
    this.status = OrderStatus.pending,
    this.note = '',
    this.createdAtMs = 0,
  });
  final String id;
  final String customer;
  final String itemTitle;
  final int quantity;
  final int amountPaise;
  final OrderStatus status;
  final String note;
  final int createdAtMs;

  ManualOrder copyWith({OrderStatus? status, String? note}) => ManualOrder(
    id: id,
    customer: customer,
    itemTitle: itemTitle,
    quantity: quantity,
    amountPaise: amountPaise,
    status: status ?? this.status,
    note: note ?? this.note,
    createdAtMs: createdAtMs,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'customer': customer,
    'item': itemTitle,
    'qty': quantity,
    'amountPaise': amountPaise,
    'status': status.name,
    'note': note,
    'createdAtMs': createdAtMs,
  };
  factory ManualOrder.fromJson(Map<String, dynamic> j) => ManualOrder(
    id: _s(j['id'], 64),
    customer: _s(j['customer'], 80),
    itemTitle: _s(j['item'], 120),
    quantity: _i(j['qty'], 1).clamp(1, 100000),
    amountPaise: _i(j['amountPaise']).clamp(0, 10000000000),
    status: OrderStatus.values.firstWhere(
      (s) => s.name == j['status'],
      orElse: () => OrderStatus.pending,
    ),
    note: _s(j['note'], 500),
    createdAtMs: _i(j['createdAtMs']),
  );
}

enum PaymentMethod { cash, upi, bank, other }

extension PaymentMethodLabel on PaymentMethod {
  String get label => switch (this) {
    PaymentMethod.cash => 'Cash',
    PaymentMethod.upi => 'UPI (received by you)',
    PaymentMethod.bank => 'Bank transfer',
    PaymentMethod.other => 'Other',
  };
}

/// Manual record of money the owner already received (or is
/// waiting for) OUTSIDE X Group. Never a transaction.
class ManualPaymentRecord {
  const ManualPaymentRecord({
    required this.id,
    required this.customer,
    required this.amountPaise,
    this.method = PaymentMethod.cash,
    this.received = true,
    this.note = '',
    this.createdAtMs = 0,
  });
  final String id;
  final String customer;
  final int amountPaise;
  final PaymentMethod method;
  final bool received;
  final String note;
  final int createdAtMs;

  ManualPaymentRecord copyWith({bool? received}) => ManualPaymentRecord(
    id: id,
    customer: customer,
    amountPaise: amountPaise,
    method: method,
    received: received ?? this.received,
    note: note,
    createdAtMs: createdAtMs,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'customer': customer,
    'amountPaise': amountPaise,
    'method': method.name,
    'received': received,
    'note': note,
    'createdAtMs': createdAtMs,
  };
  factory ManualPaymentRecord.fromJson(Map<String, dynamic> j) =>
      ManualPaymentRecord(
        id: _s(j['id'], 64),
        customer: _s(j['customer'], 80),
        amountPaise: _i(j['amountPaise']).clamp(0, 10000000000),
        method: PaymentMethod.values.firstWhere(
          (m) => m.name == j['method'],
          orElse: () => PaymentMethod.cash,
        ),
        received: j['received'] != false,
        note: _s(j['note'], 500),
        createdAtMs: _i(j['createdAtMs']),
      );
}

class BusinessToolsData {
  const BusinessToolsData({
    this.profile = const BusinessProfile(),
    this.greeting = const AutoMessage(
      text: 'Hi! Thanks for messaging. How can I help you?',
    ),
    this.away = const AutoMessage(
      text:
          'Thanks for your message. We are away right now and '
          'will reply when we are back.',
    ),
    this.quickReplies = const [],
    this.lists = const [],
    this.catalog = const [],
    this.orders = const [],
    this.payments = const [],
  });

  final BusinessProfile profile;
  final AutoMessage greeting;
  final AutoMessage away;
  final List<QuickReply> quickReplies;
  final List<CustomerList> lists;
  final List<CatalogItem> catalog;
  final List<ManualOrder> orders;
  final List<ManualPaymentRecord> payments;

  /// Whether the away message currently applies (for display;
  /// nothing is auto-sent — see [BusinessToolsPolicy.autoReplyNote]).
  bool awayAppliesAt(DateTime now) {
    if (!away.enabled) return false;
    if (!away.outsideHoursOnly) return true;
    return !profile.isOpenAt(now);
  }

  int get openOrderTotalPaise => orders
      .where((o) => o.status != OrderStatus.cancelled)
      .fold(0, (sum, o) => sum + o.amountPaise);
  int get receivedTotalPaise => payments
      .where((p) => p.received)
      .fold(0, (sum, p) => sum + p.amountPaise);
  int get pendingPaymentTotalPaise => payments
      .where((p) => !p.received)
      .fold(0, (sum, p) => sum + p.amountPaise);

  String catalogShareText() {
    final visible = catalog.where((c) => c.visible).toList();
    final lines = <String>[
      if (profile.name.trim().isNotEmpty) '${profile.name.trim()} — catalog',
      for (final item in visible)
        '• ${item.title.trim()} — ${item.priceLabel}'
            '${item.description.trim().isEmpty ? '' : '\n  ${item.description.trim()}'}',
      if (profile.upiId.trim().isNotEmpty)
        'UPI ID: ${profile.upiId.trim()} (please check the name '
            'in your UPI app before paying)',
      'Message me on X Group to order — no phone number needed.',
    ];
    return lines.join('\n');
  }

  BusinessToolsData copyWith({
    BusinessProfile? profile,
    AutoMessage? greeting,
    AutoMessage? away,
    List<QuickReply>? quickReplies,
    List<CustomerList>? lists,
    List<CatalogItem>? catalog,
    List<ManualOrder>? orders,
    List<ManualPaymentRecord>? payments,
  }) => BusinessToolsData(
    profile: profile ?? this.profile,
    greeting: greeting ?? this.greeting,
    away: away ?? this.away,
    quickReplies: quickReplies ?? this.quickReplies,
    lists: lists ?? this.lists,
    catalog: catalog ?? this.catalog,
    orders: orders ?? this.orders,
    payments: payments ?? this.payments,
  );

  Map<String, dynamic> toJson() => {
    'v': 1,
    'profile': profile.toJson(),
    'greeting': greeting.toJson(),
    'away': away.toJson(),
    'quickReplies': [for (final q in quickReplies) q.toJson()],
    'lists': [for (final l in lists) l.toJson()],
    'catalog': [for (final c in catalog) c.toJson()],
    'orders': [for (final o in orders) o.toJson()],
    'payments': [for (final p in payments) p.toJson()],
  };

  /// Tolerant read: corrupt/partial JSON falls back to defaults
  /// field by field instead of wiping the owner's tools.
  factory BusinessToolsData.fromJson(Map<String, dynamic> j) =>
      BusinessToolsData(
        profile: BusinessProfile.fromJson(_m(j['profile'])),
        greeting: j['greeting'] is Map
            ? AutoMessage.fromJson(_m(j['greeting']))
            : const BusinessToolsData().greeting,
        away: j['away'] is Map
            ? AutoMessage.fromJson(_m(j['away']))
            : const BusinessToolsData().away,
        quickReplies: [
          for (final e in _l(
            j['quickReplies'],
          ).take(BusinessToolsPolicy.maxQuickReplies))
            QuickReply.fromJson(_m(e)),
        ].where((q) => q.id.isNotEmpty).toList(),
        lists: [
          for (final e in _l(j['lists']).take(BusinessToolsPolicy.maxLists))
            CustomerList.fromJson(_m(e)),
        ].where((l) => l.id.isNotEmpty).toList(),
        catalog: [
          for (final e in _l(
            j['catalog'],
          ).take(BusinessToolsPolicy.maxCatalogItems))
            CatalogItem.fromJson(_m(e)),
        ].where((c) => c.id.isNotEmpty).toList(),
        orders: [
          for (final e in _l(j['orders']).take(BusinessToolsPolicy.maxOrders))
            ManualOrder.fromJson(_m(e)),
        ].where((o) => o.id.isNotEmpty).toList(),
        payments: [
          for (final e in _l(
            j['payments'],
          ).take(BusinessToolsPolicy.maxPaymentRecords))
            ManualPaymentRecord.fromJson(_m(e)),
        ].where((p) => p.id.isNotEmpty).toList(),
      );
}

typedef SettingGetter = Future<String?> Function(String key);
typedef SettingSetter = Future<void> Function(String key, String? value);

/// Persists [BusinessToolsData] in the app `settings` table
/// (on-device only). Get/set are injected so tests need no DB.
class BusinessToolsStore {
  BusinessToolsStore({required this.get, required this.set});
  final SettingGetter get;
  final SettingSetter set;

  BusinessToolsData? _cache;
  int _counter = 0;

  factory BusinessToolsStore.memory([Map<String, String>? backing]) {
    final map = backing ?? <String, String>{};
    return BusinessToolsStore(
      get: (key) async => map[key],
      set: (key, value) async {
        if (value == null) {
          map.remove(key);
        } else {
          map[key] = value;
        }
      },
    );
  }

  String newId(String prefix) =>
      '$prefix-${DateTime.now().millisecondsSinceEpoch}-${_counter++}';

  Future<BusinessToolsData> load({bool force = false}) async {
    if (_cache != null && !force) return _cache!;
    BusinessToolsData data;
    try {
      final raw = await get(BusinessToolsPolicy.storageKey);
      final decoded = raw == null ? null : jsonDecode(raw);
      data = decoded is Map
          ? BusinessToolsData.fromJson(decoded.cast<String, dynamic>())
          : const BusinessToolsData();
    } catch (_) {
      data = const BusinessToolsData(); // corrupt blob: start clean
    }
    return _cache = data;
  }

  Future<BusinessToolsData> save(BusinessToolsData data) async {
    _cache = data;
    await set(BusinessToolsPolicy.storageKey, jsonEncode(data.toJson()));
    return data;
  }

  Future<BusinessToolsData> update(
    BusinessToolsData Function(BusinessToolsData current) change,
  ) async => save(change(await load()));
}
