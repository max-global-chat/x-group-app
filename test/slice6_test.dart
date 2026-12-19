import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/transport/envelope.dart';
import 'package:x_group_app/data/transport/media_crypto.dart';
import 'package:x_group_app/data/voice_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('media blob encryption (PWA protocol)', () {
    test('AES-256-GCM roundtrip, ct||tag layout, hash verifies', () async {
      final plain = utf8.encode('hello hosted media' * 100);
      final enc = await MediaCrypto.encrypt(plain);
      expect(enc.bytes.length, plain.length + 16);
      expect(base64Decode(enc.keyB64).length, 32);
      expect(base64Decode(enc.ivB64).length, 12);
      expect(
        base64Decode(enc.tagB64),
        enc.bytes.sublist(enc.bytes.length - 16),
      );
      expect(enc.hashHex, await MediaCrypto.sha256Hex(enc.bytes));
      final back = await MediaCrypto.decrypt(
        enc.bytes,
        keyB64: enc.keyB64,
        ivB64: enc.ivB64,
        hashHex: enc.hashHex,
      );
      expect(back, plain);
    });

    test('tampered blob and wrong key are rejected', () async {
      final enc = await MediaCrypto.encrypt(utf8.encode('secret photo'));
      final tampered = [...enc.bytes];
      tampered[0] ^= 1;
      await expectLater(
        MediaCrypto.decrypt(
          tampered,
          keyB64: enc.keyB64,
          ivB64: enc.ivB64,
          hashHex: enc.hashHex,
        ),
        throwsA(isA<FormatException>()),
      );
      final other = await MediaCrypto.encrypt(utf8.encode('x'));
      await expectLater(
        MediaCrypto.decrypt(enc.bytes, keyB64: other.keyB64, ivB64: enc.ivB64),
        throwsA(anything),
      );
    });

    test('envelope carries media key fields + voice + reply', () {
      const m = Message(
        id: 'm1',
        chatId: 'gc-abcdefghij',
        sender: 'Me',
        body: '',
        createdAt: 1000,
        mediaName: 'voice.m4a',
        mediaType: 'audio/mp4',
        mediaSize: 999999,
        durationMs: 4200,
        peaks: [10, 50, 100],
        replyToId: 'm0',
        replyToSender: 'Asha',
        replyToSnippet: 'hi',
      );
      final obj = Envelope.plainMedia(
        message: m,
        fromId: 'u_me',
        name: 'Me',
        url: 'https://blossom.primal.net/abc',
        mediaKey: 'a2V5',
        mediaIv: 'aXY=',
        mediaTag: 'dGFn',
        mediaHash: 'a' * 64,
      );
      expect(obj['type'], 'audio');
      expect(obj['mediaKey'], 'a2V5');
      expect(obj['duration'], 4.2);
      expect(obj['peaks'], [10, 50, 100]);
      expect((obj['replyTo'] as Map)['id'], 'm0');
      final inbound = Envelope.parseObject(
        obj,
        room: 'gc-abcdefghij',
        myPubkey: 'f' * 64,
        myDeviceId: 'u_other',
      );
      expect(inbound!.message.mediaKey, 'a2V5');
      expect(inbound.message.durationMs, 4200);
      expect(inbound.message.peaks, [10, 50, 100]);
      expect(inbound.message.replyToSnippet, 'hi');
      expect(inbound.message.isVoice, isTrue);
    });
  });

  group('voice peaks', () {
    test('normalize to 40 bars 4..100', () {
      final peaks = VoiceRecorder.normalizePeaks(
        List.generate(100, (i) => -50.0 + i * 0.5),
      );
      expect(peaks.length, 40);
      expect(peaks.every((p) => p >= 4 && p <= 100), isTrue);
      expect(peaks.last, 100);
      expect(VoiceRecorder.normalizePeaks(const []), isEmpty);
    });
  });

  group('reactions / star / pin / edit / side outbox (DB v6)', () {
    late AppDatabase db;
    setUp(() async {
      db = await AppDatabase.open(path: inMemoryDatabasePath);
      await db.upsertChat(
        const Chat(id: 'gc-abcdefghij', kind: ChatKind.group, title: 'G'),
      );
      await db.insertIncoming(
        const Message(
          id: 'm1',
          chatId: 'gc-abcdefghij',
          sender: 'Asha',
          senderId: 'u_asha',
          body: 'hello',
          createdAt: 1000,
          mine: false,
        ),
        countUnread: false,
      );
    });
    tearDown(() => db.close());

    test('reaction add/replace/remove', () async {
      await db.applyReaction(
        const Reaction(
          chatId: 'gc-abcdefghij',
          targetId: 'm1',
          byId: 'u_me',
          byName: 'Me',
          emoji: '❤️',
          ts: 1,
        ),
        chatId: 'gc-abcdefghij',
        targetId: 'm1',
        byId: 'u_me',
      );
      expect((await db.reactionsFor('gc-abcdefghij')).single.emoji, '❤️');
      await db.applyReaction(
        null,
        chatId: 'gc-abcdefghij',
        targetId: 'm1',
        byId: 'u_me',
      );
      expect(await db.reactionsFor('gc-abcdefghij'), isEmpty);
    });

    test('star, pin LWW, edit', () async {
      await db.setStarred('m1', true);
      expect((await db.starredMessages()).single.id, 'm1');
      expect(await db.applyPin('m1', true, 2000), isTrue);
      expect(await db.applyPin('m1', false, 1500), isFalse); // older loses
      expect((await db.pinnedMessages('gc-abcdefghij')).single.id, 'm1');
      await db.applyEdit('m1', 'hello edited', 3000);
      final m = await db.messageById('m1');
      expect(m!.body, 'hello edited');
      expect(m.edited, isTrue);
    });

    test('side outbox queue/flush bookkeeping', () async {
      await db.queueSideEvent('r_1', 'gc-abcdefghij', 'reactions', {
        'id': 'r_1',
        'kind': 'reaction',
      });
      expect((await db.pendingSideEvents()).length, 1);
      await db.failSideEvent('r_1', 10000);
      final row = (await db.pendingSideEvents()).single;
      expect(row['attempts'], 1);
      expect(row['next_retry'], greaterThan(10000));
      await db.completeSideEvent('r_1');
      expect(await db.pendingSideEvents(), isEmpty);
    });
  });
}
