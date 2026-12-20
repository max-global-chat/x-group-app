import 'package:flutter_test/flutter_test.dart';
import 'package:x_group_app/data/phase6_models.dart';

void main() {
  group('channel handle', () {
    test('valid', () => expect(channelHandleReason('@News.Daily'), isNull));
    test('reserved', () => expect(channelHandleReason('official'), 'reserved'));
    test('short', () => expect(channelHandleReason('ab'), 'too_short'));
    test('dot edge', () => expect(channelHandleReason('.news'), 'dot_edge'));
    test('bad chars', () => expect(channelHandleReason('a b'), 'bad_chars'));
  });

  group('channel cap 5000', () {
    ChannelSummary ch(int n, [ChannelRole? r]) => ChannelSummary(
      handle: 'news',
      name: 'News',
      memberCount: n,
      myRole: r,
    );
    test('4999 not full', () => expect(ch(4999).isFull, isFalse));
    test('5000 full', () => expect(ch(5000).isFull, isTrue));
    test('only owner/admin post', () {
      expect(ch(1, ChannelRole.owner).canPost, isTrue);
      expect(ch(1, ChannelRole.admin).canPost, isTrue);
      expect(ch(1, ChannelRole.follower).canPost, isFalse);
      expect(ch(1).canPost, isFalse);
    });
    test('fromJson role', () {
      final c = ChannelSummary.fromJson({
        'handle': 'news',
        'name': 'News',
        'memberCount': 5000,
        'myRole': 'follower',
      });
      expect(c.isFull, isTrue);
      expect(c.myRole, ChannelRole.follower);
    });
  });

  group('business hours', () {
    final biz = BusinessProfile.fromJson({
      'username': 'shop',
      'hours': {
        'mon': [
          ['09:00', '17:30'],
        ],
      },
      'catalog': [
        {'itemId': 1, 'name': 'Tea', 'priceLabel': 'Rs 499'},
      ],
    });
    test('catalog price is a label', () {
      expect(biz.catalog.single.priceLabel, 'Rs 499');
    });
    test('open inside range (Mon 2026-12-21 10:00)', () {
      expect(biz.isOpenAt(DateTime(2026, 12, 21, 10)), isTrue);
    });
    test('closed after range', () {
      expect(biz.isOpenAt(DateTime(2026, 12, 21, 18)), isFalse);
    });
    test('unset hours unknown', () {
      expect(const BusinessProfile(username: 'x').isOpenAt(DateTime.now()), isNull);
    });
  });

  group('privacy', () {
    test('round trip', () {
      final s = PrivacySetting.fromJson({
        'audience': 'contacts',
        'allow': ['bob'],
        'deny': [],
      });
      expect(s.audience, PrivacyAudience.contacts);
      expect(s.toJson('bio')['field'], 'bio');
    });
    test('fields fixed list', () {
      expect(phase6PrivacyFields, contains('read_receipts'));
      expect(phase6PrivacyFields.length, 8);
    });
  });
}
