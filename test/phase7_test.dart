import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:x_group_app/core/strings.dart';
import 'package:x_group_app/data/group_meta.dart';
import 'package:x_group_app/data/member_contacts.dart';
import 'package:x_group_app/data/p6_settings.dart';
import 'package:x_group_app/data/proxy_config.dart';
import 'package:x_group_app/features/chat/chat_ui.dart';

void main() {
  test('phase7 defaults off: proxy cloud subscriptions', () {
    const s = P6Settings.defaults;
    expect(s.proxyEnabled, isFalse);
    expect(s.cloudStorageEnabled, isFalse);
    expect(s.subscriptionsEnabled, isFalse);
    expect(s.backupFrequency, 'off');
    final round = P6Settings.decode(
      s
          .copyWith(
            proxyEnabled: true,
            proxyHost: 'proxy.example',
            proxyPort: 8080,
            cloudStorageEnabled: true,
            subscriptionsEnabled: true,
          )
          .encode(),
    );
    expect(round.proxyHost, 'proxy.example');
    expect(round.proxyPort, 8080);
    expect(round.cloudStorageEnabled, isTrue);
    expect(round.subscriptionsEnabled, isTrue);
  });

  test('legacy auto-backup migrates cloud on, fresh stays off', () {
    expect(
      P6Settings.decode('{"backupFrequency":"always"}').cloudStorageEnabled,
      isTrue,
    );
    expect(P6Settings.decode('{}').cloudStorageEnabled, isFalse);
  });

  test('proxy validation and findProxy', () {
    expect(ProxyConfig.validate('proxy.example', '8080'), isNull);
    expect(ProxyConfig.validate('http://x', '8080'), isNotNull);
    expect(ProxyConfig.validate('x', '70000'), isNotNull);
    expect(
      const ProxyConfig(enabled: true, host: 'p', port: 3128).findProxy,
      'PROXY p:3128',
    );
    expect(const ProxyConfig().findProxy, 'DIRECT');
  });

  test('vCard escapes and carries only public identity', () {
    const m = GroupMember(
      id: '1',
      name: 'Asha; Rao, Jr',
      username: 'asha',
      code: 'AB12',
    );
    final v = MemberContacts.vCards([m]);
    expect(v, contains('FN:Asha\\; Rao\\, Jr'));
    expect(v, contains('@asha'));
    expect(v, contains('https://x-group.is-a.dev/#u=asha'));
    expect(v, isNot(contains('TEL')));
  });

  test('all language JSON assets share core keys', () {
    final codes = appLanguages.map((l) => l.code).toList();
    expect(
      codes,
      containsAll(['hi', 'mr', 'gu', 'ta', 'bn', 'te', 'kn', 'ml', 'pa', 'ur']),
    );
    Set<String>? keys;
    for (final code in codes) {
      final j =
          jsonDecode(File('assets/i18n/$code.json').readAsStringSync())
              as Map<String, dynamic>;
      keys ??= j.keys.toSet();
      expect(j.keys.toSet(), keys, reason: code);
      expect(j.values.every((v) => '$v'.trim().isNotEmpty), isTrue);
    }
    expect(const AppStrings('mr').settings, 'सेटिंग्ज');
    expect(const AppStrings('ur').tools, 'ٹولز');
    expect(const AppStrings('ta').enterIsSend, contains('Enter'));
  });

  testWidgets('composer hardware Enter sends only when enterIsSend', (
    tester,
  ) async {
    var sends = 0;
    final controller = TextEditingController(text: 'hi');
    Widget app(bool enter) => MaterialApp(
      home: Scaffold(
        body: ChatComposer(
          controller: controller,
          empty: false,
          strings: const AppStrings('en'),
          onEmoji: () {},
          onAttach: () {},
          onCamera: () {},
          onMic: () {},
          onSend: () => sends++,
          enterIsSend: enter,
        ),
      ),
    );
    await tester.pumpWidget(app(true));
    await tester.tap(find.byKey(const ValueKey('composer-field')));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(sends, 1);
    await tester.pumpWidget(app(false));
    await tester.tap(find.byKey(const ValueKey('composer-field')));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(sends, 1);
  });
}
