import 'package:flutter/material.dart';

import '../../data/business_tools.dart';
import 'tools_common.dart';

/// Orders & payments — UI for MANUAL records only.
///
/// Online payments are clearly disabled: no gateway is
/// connected, no "pay now" button exists, and adding a record
/// charges, sends and confirms nothing. It is a notebook for
/// money the owner collects outside X Group.
class OrdersScreen extends StatefulWidget {
  const OrdersScreen({
    super.key,
    required this.store,
    this.paymentsFirst = false,
  });
  final BusinessToolsStore store;
  final bool paymentsFirst;

  @override
  State<OrdersScreen> createState() => _OrdersScreenState();
}

class _OrdersScreenState extends State<OrdersScreen>
    with ToolsDataState<OrdersScreen>, SingleTickerProviderStateMixin {
  @override
  BusinessToolsStore get store => widget.store;
  late final TabController _tabs;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(
      length: 2,
      vsync: this,
      initialIndex: widget.paymentsFirst ? 1 : 0,
    );
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  String _date(int ms) {
    if (ms <= 0) return '';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${d.day}/${d.month}/${d.year}';
  }

  Future<void> _addOrder() async {
    final d = data!;
    final customer = TextEditingController();
    final item = TextEditingController();
    final qty = TextEditingController(text: '1');
    final amount = TextEditingController();
    final note = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Record an order manually'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'This only notes the order on your phone. '
                'Nobody is charged or notified.',
              ),
              TextField(
                key: const Key('order-customer'),
                controller: customer,
                decoration: const InputDecoration(labelText: 'Customer'),
              ),
              if (d.catalog.isNotEmpty)
                DropdownButtonFormField<String>(
                  decoration: const InputDecoration(
                    labelText: 'From catalog (optional)',
                  ),
                  items: [
                    for (final c in d.catalog)
                      DropdownMenuItem(value: c.title, child: Text(c.title)),
                  ],
                  onChanged: (v) {
                    if (v != null) item.text = v;
                  },
                ),
              TextField(
                key: const Key('order-item'),
                controller: item,
                decoration: const InputDecoration(labelText: 'Item'),
              ),
              TextField(
                controller: qty,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'Quantity'),
              ),
              TextField(
                key: const Key('order-amount'),
                controller: amount,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: const InputDecoration(
                  labelText: 'Total amount in ₹',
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
            child: const Text('Save record'),
          ),
        ],
      ),
    );
    if (ok != true || data == null) return;
    final amountPaise = parseRupeesToPaise(amount.text);
    final quantity = int.tryParse(qty.text.trim()) ?? 0;
    if (customer.text.trim().isEmpty ||
        item.text.trim().isEmpty ||
        amountPaise == null ||
        quantity < 1) {
      if (mounted) {
        toolsSnack(
          context,
          'Fill customer, item, quantity and a plain ₹ amount.',
        );
      }
      return;
    }
    if (d.orders.length >= BusinessToolsPolicy.maxOrders) {
      if (mounted) toolsSnack(context, 'Order records are full.');
      return;
    }
    final order = ManualOrder(
      id: store.newId('order'),
      customer: customer.text.trim(),
      itemTitle: item.text.trim(),
      quantity: quantity,
      amountPaise: amountPaise,
      note: note.text.trim(),
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    await save(
      d.copyWith(orders: [order, ...d.orders]),
      'Order noted on this phone',
    );
  }

  Future<void> _addPayment() async {
    final d = data!;
    final customer = TextEditingController();
    final amount = TextEditingController();
    final note = TextEditingController();
    var method = PaymentMethod.cash;
    var received = true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: const Text('Record a payment manually'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'For money you already received (or are '
                  'waiting for) outside X Group — cash, your '
                  'own UPI, bank transfer. X Group moves no '
                  'money and verifies nothing.',
                ),
                TextField(
                  key: const Key('payment-customer'),
                  controller: customer,
                  decoration: const InputDecoration(labelText: 'Customer'),
                ),
                TextField(
                  key: const Key('payment-amount'),
                  controller: amount,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(labelText: 'Amount in ₹'),
                ),
                DropdownButtonFormField<PaymentMethod>(
                  initialValue: method,
                  decoration: const InputDecoration(
                    labelText: 'How it was paid',
                  ),
                  items: [
                    for (final m in PaymentMethod.values)
                      DropdownMenuItem(value: m, child: Text(m.label)),
                  ],
                  onChanged: (v) =>
                      setLocal(() => method = v ?? PaymentMethod.cash),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Already received'),
                  value: received,
                  onChanged: (v) => setLocal(() => received = v),
                ),
                TextField(
                  controller: note,
                  decoration: const InputDecoration(
                    labelText: 'Note (optional)',
                  ),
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
              child: const Text('Save record'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || data == null) return;
    final amountPaise = parseRupeesToPaise(amount.text);
    if (customer.text.trim().isEmpty ||
        amountPaise == null ||
        amountPaise == 0) {
      if (mounted) {
        toolsSnack(context, 'Fill customer and a plain ₹ amount.');
      }
      return;
    }
    if (d.payments.length >= BusinessToolsPolicy.maxPaymentRecords) {
      if (mounted) toolsSnack(context, 'Payment records are full.');
      return;
    }
    final record = ManualPaymentRecord(
      id: store.newId('pay'),
      customer: customer.text.trim(),
      amountPaise: amountPaise,
      method: method,
      received: received,
      note: note.text.trim(),
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    await save(
      d.copyWith(payments: [record, ...d.payments]),
      'Payment noted on this phone',
    );
  }

  @override
  Widget build(BuildContext context) {
    final d = data;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Orders & payments'),
        bottom: TabBar(
          controller: _tabs,
          tabs: const [
            Tab(text: 'Orders'),
            Tab(text: 'Payments'),
          ],
        ),
      ),
      body: d == null
          ? loadingBody()
          : Column(
              children: [
                const ToolsNote(
                  BusinessToolsPolicy.paymentsDisabledReason,
                  icon: Icons.payments_outlined,
                ),
                Expanded(
                  child: TabBarView(
                    controller: _tabs,
                    children: [_ordersTab(d), _paymentsTab(d)],
                  ),
                ),
              ],
            ),
      floatingActionButton: d == null
          ? null
          : AnimatedBuilder(
              animation: _tabs,
              builder: (context, _) => FloatingActionButton.extended(
                onPressed: _tabs.index == 0 ? _addOrder : _addPayment,
                icon: const Icon(Icons.add),
                label: Text(
                  _tabs.index == 0 ? 'Record order' : 'Record payment',
                ),
              ),
            ),
    );
  }

  Widget _ordersTab(BusinessToolsData d) {
    return ListView(
      children: [
        ListTile(
          title: const Text('Open orders total (manual records)'),
          trailing: Text(formatRupees(d.openOrderTotalPaise)),
        ),
        if (d.orders.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'No orders noted yet. When a customer orders by '
              'message, note it here to keep track.',
              textAlign: TextAlign.center,
            ),
          ),
        for (final order in d.orders)
          ListTile(
            leading: const Icon(Icons.receipt_long_outlined),
            title: Text('${order.itemTitle} × ${order.quantity}'),
            subtitle: Text(
              [
                order.customer,
                order.status.label,
                if (_date(order.createdAtMs).isNotEmpty)
                  _date(order.createdAtMs),
                if (order.note.isNotEmpty) order.note,
              ].join(' · '),
            ),
            trailing: Text(formatRupees(order.amountPaise)),
            onTap: () => _orderActions(d, order),
          ),
        const SizedBox(height: 80),
      ],
    );
  }

  Future<void> _orderActions(BusinessToolsData d, ManualOrder order) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final status in OrderStatus.values)
              ListTile(
                leading: Icon(
                  status == order.status
                      ? Icons.check_circle
                      : Icons.circle_outlined,
                ),
                title: Text('Mark ${status.label.toLowerCase()}'),
                onTap: () => Navigator.pop(context, status.name),
              ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Delete record'),
              onTap: () => Navigator.pop(context, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    if (action == 'delete') {
      if (await confirmToolsDelete(context, 'this order record')) {
        await save(
          d.copyWith(
            orders: [
              for (final e in d.orders)
                if (e.id != order.id) e,
            ],
          ),
          'Deleted',
        );
      }
      return;
    }
    final status = OrderStatus.values.firstWhere((s) => s.name == action);
    await save(
      d.copyWith(
        orders: [
          for (final e in d.orders)
            if (e.id == order.id) e.copyWith(status: status) else e,
        ],
      ),
      'Order marked ${status.label.toLowerCase()}',
    );
  }

  Widget _paymentsTab(BusinessToolsData d) {
    return ListView(
      children: [
        // The disabled gateway, stated plainly with a dead
        // button so nobody mistakes records for checkout.
        const ListTile(
          leading: Icon(Icons.block_outlined),
          title: Text('Online payments — not available'),
          subtitle: Text(
            'No payment gateway is connected. Customers pay '
            'you directly (for example by scanning your UPI '
            'QR); note it here afterwards.',
          ),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 16),
          child: FilledButton(
            onPressed: null,
            child: Text('Collect payment online (unavailable)'),
          ),
        ),
        ListTile(
          title: const Text('Received (manual records)'),
          trailing: Text(formatRupees(d.receivedTotalPaise)),
        ),
        ListTile(
          title: const Text('Still pending (manual records)'),
          trailing: Text(formatRupees(d.pendingPaymentTotalPaise)),
        ),
        if (d.payments.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Text('No payments noted yet.', textAlign: TextAlign.center),
          ),
        for (final payment in d.payments)
          ListTile(
            leading: Icon(
              payment.received
                  ? Icons.check_circle_outline
                  : Icons.schedule_outlined,
            ),
            title: Text(
              '${formatRupees(payment.amountPaise)} · ${payment.customer}',
            ),
            subtitle: Text(
              [
                payment.method.label,
                payment.received ? 'Received' : 'Pending',
                if (_date(payment.createdAtMs).isNotEmpty)
                  _date(payment.createdAtMs),
                if (payment.note.isNotEmpty) payment.note,
              ].join(' · '),
            ),
            trailing: PopupMenuButton<String>(
              onSelected: (action) async {
                if (action == 'toggle') {
                  await save(
                    d.copyWith(
                      payments: [
                        for (final e in d.payments)
                          if (e.id == payment.id)
                            e.copyWith(received: !e.received)
                          else
                            e,
                      ],
                    ),
                  );
                }
                if (action == 'delete') {
                  if (!mounted) return;
                  final yes = await confirmToolsDelete(
                    context,
                    'this payment record',
                  );
                  if (yes) {
                    await save(
                      d.copyWith(
                        payments: [
                          for (final e in d.payments)
                            if (e.id != payment.id) e,
                        ],
                      ),
                      'Deleted',
                    );
                  }
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: 'toggle',
                  child: Text(
                    payment.received ? 'Mark pending' : 'Mark received',
                  ),
                ),
                const PopupMenuItem(
                  value: 'delete',
                  child: Text('Delete record'),
                ),
              ],
            ),
          ),
        const SizedBox(height: 80),
      ],
    );
  }
}
