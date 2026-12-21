import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:x_group_app/core/strings.dart';
import 'package:x_group_app/data/api_client.dart';

void main() {
  group('Hindi strings', () {
    test('key surfaces localized, English default intact', () {
      const en = AppStrings('en');
      const hi = AppStrings('hi');
      expect(en.settings, 'Settings');
      expect(hi.settings, 'सेटिंग्स');
      expect(hi.newGroup, 'नया ग्रुप');
      expect(hi.notifications, 'सूचनाएँ');
      expect(hi.unreadLabel(3), contains('3'));
      expect(hi.noChats, isNot(en.noChats));
    });
  });

  group('FCM registration client', () {
    test(
      'register-device body carries rooms/muted/proof, no content',
      () async {
        late Map<String, dynamic> sent;
        late Uri sentUri;
        final client = MockClient((request) async {
          sentUri = request.url;
          sent = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response('{"ok":true,"rooms":1}', 200);
        });
        final api = ApiClient(
          client: client,
          baseUrl: 'https://example.test/api',
        );
        final ok = await api.registerPushToken(
          'token-abc_123:xyz',
          'u_device1',
          rooms: ['gc-abcdefghij'],
          muted: ['gc-zzzzzzzzzz'],
          pubkey: 'a' * 64,
          proof: {'kind': 1, 'id': 'b' * 64},
        );
        expect(ok.ok, isTrue);
        expect(sentUri.path, endsWith('/push/register-device'));
        expect(sent['token'], 'token-abc_123:xyz');
        expect(sent['targetKind'], 'token');
        expect(sent['rooms'], ['gc-abcdefghij']);
        expect(sent['muted'], ['gc-zzzzzzzzzz']);
        expect(sent['pub'], 'a' * 64);
        expect(sent.containsKey('text'), isFalse);
        expect(sent.containsKey('preview'), isFalse);
      },
    );

    test('unregister-device posts token only', () async {
      late Map<String, dynamic> sent;
      final client = MockClient((request) async {
        sent = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response('{"ok":true,"removed":1}', 200);
      });
      final api = ApiClient(
        client: client,
        baseUrl: 'https://example.test/api',
      );
      expect(await api.unregisterPushToken('token-abc_123:xyz'), isTrue);
      expect(sent, {'token': 'token-abc_123:xyz'});
    });
  });
}
