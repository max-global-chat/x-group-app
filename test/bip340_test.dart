import 'package:flutter_test/flutter_test.dart';
import 'package:x_group_app/data/transport/nostr_event.dart';
import 'package:x_group_app/data/transport/secp256k1.dart';

void main() {
  group('BIP340 official test vectors', () {
    // Vectors 0, 1, 15 (sign) and 5 (invalid pubkey) from
    // bitcoin/bips bip-0340/test-vectors.csv.
    final vectors = <(String, String, String, String, String)>[
      (
        '0000000000000000000000000000000000000000000000000000000000000003',
        'f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9',
        '0000000000000000000000000000000000000000000000000000000000000000',
        '0000000000000000000000000000000000000000000000000000000000000000',
        'e907831f80848d1069a5371b402410364bdf1c5f8307b0084c55f1ce2dca821525f66a4a85ea8b71e482a74f382d2ce5ebeee8fdb2172f477df4900d310536c0',
      ),
      (
        'b7e151628aed2a6abf7158809cf4f3c762e7160f38b4da56a784d9045190cfef',
        'dff1d77f2a671c5f36183726db2341be58feae1da2deced843240f7b502ba659',
        '0000000000000000000000000000000000000000000000000000000000000001',
        '243f6a8885a308d313198a2e03707344a4093822299f31d0082efa98ec4e6c89',
        '6896bd60eeae296db48a229ff71dfe071bde413e6d43f917dc8dcf8c78de33418906d11ac976abccb20b091292bff4ea897efcb639ea871cfa95f6de339e4b0a',
      ),
      (
        '0340034003400340034003400340034003400340034003400340034003400340',
        '778caa53b4393ac467774d09497a87224bf9fab6f6e68b23086497324d6fd117',
        '0000000000000000000000000000000000000000000000000000000000000000',
        '',
        '71535db165ecd9fbbc046e5ffaea61186bb6ad436732fccc25291a55895464cf6069ce26bf03466228f19a3a62db8a649f2d560fac652827d1af0574e427ab63',
      ),
    ];

    for (final (secret, pubkey, aux, message, signature) in vectors) {
      test('sign+verify pubkey ${pubkey.substring(0, 8)}', () async {
        expect(Secp256k1.publicKeyHex(Secp256k1.unhex(secret)), pubkey);
        final sig = await Secp256k1.sign(
          Secp256k1.unhex(secret),
          Secp256k1.unhex(message),
          auxRand: Secp256k1.unhex(aux),
        );
        expect(Secp256k1.hex(sig), signature);
        expect(
          await Secp256k1.verify(
            Secp256k1.unhex(pubkey),
            Secp256k1.unhex(message),
            sig,
          ),
          isTrue,
        );
      });
    }

    test('vector 5: pubkey not on curve rejected', () async {
      expect(
        await Secp256k1.verify(
          Secp256k1.unhex(
            'eefdea4cdb677750a420fee807eacF21eb9898ae79b9768766e4faa04a2d4a34'
                .toLowerCase(),
          ),
          Secp256k1.unhex(
            '243f6a8885a308d313198a2e03707344a4093822299f31d0082efa98ec4e6c89',
          ),
          Secp256k1.unhex(
            '6cff5c3ba86c69ea4b7376f31a9bcb4f74c1976089b2d9963da2e5543e17776969e89b4c5564d00349106b8497785dd7d1d713a8ae82b32fa79d5f7fc407d39b',
          ),
        ),
        isFalse,
      );
    });
  });

  group('Nostr event', () {
    test('sign, verify, tamper fails', () async {
      final secret = Secp256k1.generateSecret();
      final event = await NostrEvent.sign(
        secret: secret,
        kind: 1,
        tags: const [
          ['g', 'gc-abcdefghij'],
          ['c', 'messages'],
          ['push', '1'],
        ],
        content: '{"v":1,"id":"m_1","type":"text","text":"hi"}',
        createdAtSeconds: 1797624000,
      );
      expect(await event.verify(), isTrue);
      expect(event.tag('g'), 'gc-abcdefghij');
      final tampered = NostrEvent(
        id: event.id,
        pubkey: event.pubkey,
        createdAt: event.createdAt,
        kind: 1,
        tags: event.tags,
        content: '{"v":1,"id":"m_1","type":"text","text":"evil"}',
        sig: event.sig,
      );
      expect(await tampered.verify(), isFalse);
    });

    test('dm room derivation matches PWA', () {
      final a = 'a' * 64;
      final b = 'b' * 64;
      expect(Rooms.dmRoomId(a, b), 'dm-${'a' * 24}-${'b' * 24}');
      expect(Rooms.dmRoomId(b, a), Rooms.dmRoomId(a, b));
      expect(Rooms.dmRoomId(a, a), isNull);
      expect(Rooms.dmParty(Rooms.dmRoomId(a, b)!, b), isTrue);
      expect(Rooms.isGroup('gc-abcdefghij'), isTrue);
    });
  });
}
