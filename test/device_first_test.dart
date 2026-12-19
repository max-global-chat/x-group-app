import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/device_first.dart';
import 'package:x_group_app/data/gallery_saver.dart';
import 'package:x_group_app/data/image_compressor.dart';

void main() {
  group('device-first defaults', () {
    test('photos+audio auto-download ON on Wi-Fi and mobile', () {
      const s = DeviceFirstSettings.defaults;
      for (final net in [NetworkKind.wifi, NetworkKind.mobile]) {
        expect(s.shouldAutoDownload(MediaKind.photo, net), isTrue);
        expect(s.shouldAutoDownload(MediaKind.audio, net), isTrue);
      }
      expect(s.saveToGallery, isTrue);
    });

    test('per network/type cells are configurable + persist', () {
      final s = DeviceFirstSettings.defaults
          .copyWith(
            network: NetworkKind.mobile,
            kind: MediaKind.photo,
            value: false,
          )
          .copyWith(saveToGallery: false);
      expect(
        s.shouldAutoDownload(MediaKind.photo, NetworkKind.mobile),
        isFalse,
      );
      expect(s.shouldAutoDownload(MediaKind.photo, NetworkKind.wifi), isTrue);
      expect(s.saveToGallery, isFalse);
      final restored = DeviceFirstSettings.fromJson(
        jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>,
      );
      expect(
        restored.shouldAutoDownload(MediaKind.photo, NetworkKind.mobile),
        isFalse,
      );
      expect(restored.saveToGallery, isFalse);
    });

    test('roaming/offline never auto-download', () {
      const s = DeviceFirstSettings.defaults;
      expect(
        s.shouldAutoDownload(MediaKind.photo, NetworkKind.roaming),
        isFalse,
      );
      expect(
        s.shouldAutoDownload(MediaKind.audio, NetworkKind.offline),
        isFalse,
      );
    });

    test('media kind classification', () {
      expect(mediaKindOf(mimeType: 'image/webp'), MediaKind.photo);
      expect(mediaKindOf(fileName: 'voice.m4a'), MediaKind.audio);
      expect(mediaKindOf(mimeType: 'video/mp4'), MediaKind.video);
      expect(mediaKindOf(fileName: 'report.pdf'), MediaKind.document);
    });
  });

  group('adaptive quality + WebP caps', () {
    test('4G/3G profiles shrink caps', () {
      expect(AdaptiveQuality.forNetwork(NetworkKind.wifi).maxBytes, 900000);
      expect(AdaptiveQuality.forNetwork(NetworkKind.mobile).label, '4G');
      expect(
        AdaptiveQuality.forNetwork(NetworkKind.mobile, downlinkMbps: 1).label,
        '3G',
      );
      expect(
        AdaptiveQuality.forNetwork(
          NetworkKind.mobile,
          downlinkMbps: 0.2,
        ).maxBytes,
        80000,
      );
    });

    test('WebP compression respects the hard byte cap', () {
      final source = img.Image(width: 1200, height: 900);
      for (var y = 0; y < source.height; y++) {
        for (var x = 0; x < source.width; x++) {
          source.setPixelRgb(
            x,
            y,
            (x * 7 + y) % 256,
            (y * 5 + x) % 256,
            (x + y) % 256,
          );
        }
      }
      final png = img.encodePng(source);
      final result = ImageCompressor.compressWebP(png, AdaptiveQuality.threeG);
      expect(result, isNotNull);
      expect(result!.isWebP, isTrue);
      expect(
        result.bytes.length,
        lessThanOrEqualTo(AdaptiveQuality.threeG.maxBytes),
      );
      expect(result.width, lessThanOrEqualTo(800));
    });
  });

  group('relay ACK + TTL', () {
    test('group TTL clamps to 24-72h', () {
      expect(RelayTtl.clampGroupHours(1), 24);
      expect(RelayTtl.clampGroupHours(48), 48);
      expect(RelayTtl.clampGroupHours(999), 72);
      expect(RelayTtl.dmHours, 72);
      expect(RelayTtl.statusHours, 24);
    });

    test('ACK payload is ids only, deduped and capped', () {
      final payload = ackPayload(
        room: 'gc-abcdefghij',
        messageIds: ['a', 'a', 'b', ''],
        deviceId: 'dev1',
        pubkey: 'ab' * 32,
      );
      expect(payload['messageIds'], ['a', 'b']);
      expect(payload['storedOnDevice'], isTrue);
      expect(payload.containsKey('body'), isFalse);
      expect(payload.containsKey('content'), isFalse);
    });
  });

  group('explore + monetization hooks', () {
    test('private groups hidden, 5000 cap is strict', () {
      final priv = ExploreGroup.fromJson({
        'room': 'gc-aaaaaaaaaa',
        'name': 'Secret',
        'visibility': 'private',
      });
      expect(priv.isPublic, isFalse);
      final full = ExploreGroup.fromJson({
        'room': 'gc-bbbbbbbbbb',
        'name': 'Big',
        'memberCount': 5000,
        'visibility': 'public',
      });
      expect(full.isFull, isTrue);
      expect(maxGroupMembers, 5000);
    });

    test('hooks OFF by default: badges suppressed, no payments', () {
      const group = ExploreGroup(
        room: 'gc-cccccccccc',
        name: 'X',
        verified: true,
        featured: true,
        sponsored: true,
      );
      expect(group.badges(const MonetizationHooks()), isEmpty);
      expect(const MonetizationHooks().paymentsEnabled, isFalse);
      expect(group.badges(const MonetizationHooks(enabled: true)), [
        'verified',
        'featured',
        'sponsored',
      ]);
      expect(MonetizationHooks.fromJson(null).enabled, isFalse);
    });

    test('invite slug + QR payload', () {
      expect(isValidInviteSlug('cricket-fans'), isTrue);
      expect(isValidInviteSlug('Bad Slug!'), isFalse);
      expect(isValidInviteSlug('ab'), isFalse);
      const group = ExploreGroup(
        room: 'gc-dddddddddd',
        name: 'Cricket',
        slug: 'cricket-fans',
      );
      expect(group.inviteUrl, 'https://x-group.is-a.dev/join/cricket-fans');
      expect(group.qrPayload, group.inviteUrl);
    });
  });

  group('i18n JSON', () {
    test('EN/HI key sets match and fallback works', () {
      final en =
          jsonDecode(File('assets/i18n/en.json').readAsStringSync())
              as Map<String, dynamic>;
      final hi =
          jsonDecode(File('assets/i18n/hi.json').readAsStringSync())
              as Map<String, dynamic>;
      expect(hi.keys.toSet(), en.keys.toSet());
      final catalog = I18nCatalog.fromJson('hi', hi, en);
      expect(catalog.t('explore'), isNot('explore'));
      expect(
        catalog.t('explore.members', vars: {'count': '42'}),
        contains('42'),
      );
      expect(catalog.t('missing.key'), 'missing.key');
      expect(I18n.assetFor('hi'), 'assets/i18n/hi.json');
      expect(I18n.assetFor('fr'), 'assets/i18n/en.json');
    });
  });

  group('gallery saver policy', () {
    test('album + mime + document exclusion', () {
      expect(GallerySaver.albumName, 'X Group');
      expect(GallerySaver.mimeFor('a.webp', null), 'image/webp');
      expect(GallerySaver.mimeFor('a.m4a', null), 'audio/mp4');
      expect(GallerySaver.galleryEligible(MediaKind.photo), isTrue);
      expect(GallerySaver.galleryEligible(MediaKind.document), isFalse);
    });
  });

  group('api client device-first', () {
    test('ack/explore/admin hit staged endpoints', () async {
      final seen = <String>[];
      final client = MockClient((request) async {
        seen.add('${request.method} ${request.url.path}');
        if (request.url.path.endsWith('/relay/ack')) {
          return http.Response('{"ok":true,"purged":2}', 200);
        }
        if (request.url.path.endsWith('/explore')) {
          return http.Response(
            jsonEncode({
              'ok': true,
              'groups': [
                {
                  'room': 'gc-eeeeeeeeee',
                  'name': 'Public',
                  'visibility': 'public',
                  'memberCount': 12,
                },
                {
                  'room': 'gc-ffffffffff',
                  'name': 'Hidden',
                  'visibility': 'private',
                },
              ],
              'monetization': {'enabled': false, 'paymentsEnabled': false},
            }),
            200,
          );
        }
        if (request.url.path.endsWith('/admin/login')) {
          return http.Response('{"ok":true,"token":"owner-token"}', 200);
        }
        if (request.url.path.endsWith('/admin/stats')) {
          expect(request.headers['Authorization'], 'Bearer owner-token');
          return http.Response(
            '{"ok":true,"dau":3,"mau":9,"groups":2,"relayMessages":5,'
            '"diskBytes":1024,"openReports":1,'
            '"monetization":{"enabled":false}}',
            200,
          );
        }
        return http.Response('{"ok":false}', 404);
      });
      final api = ApiClient(
        client: client,
        baseUrl: 'https://example.test/api',
      );
      expect(
        await api.ackStored(
          room: 'dm-${'a' * 24}-${'b' * 24}',
          messageIds: ['m1', 'm2'],
          deviceId: 'dev1',
        ),
        2,
      );
      final explore = await api.exploreGroups(category: 'sports');
      expect(explore.groups.map((g) => g.name), ['Public']);
      expect(explore.hooks.enabled, isFalse);
      expect(explore.hooks.paymentsEnabled, isFalse);
      final token = await api.ownerLogin('secret');
      final stats = await api.ownerStats(token);
      expect(stats.dau, 3);
      expect(stats.mau, 9);
      expect(seen, contains('POST /api/relay/ack'));
      expect(seen, contains('GET /api/explore'));
    });
  });
}
