import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/image_compressor.dart';
import 'package:x_group_app/data/media_store.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/transport/chunked_media.dart';
import 'package:x_group_app/data/transport/envelope.dart';
import 'package:x_group_app/data/transport/media_crypto.dart';
import 'package:x_group_app/data/voice_service.dart';

void main() {
  phase5Tests();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('voice HD / speed / scrub', () {
    test('HD config + speed cycle 0.5-2x + scrub clamp', () {
      expect(VoiceQuality.bitRate, 128000);
      expect(VoiceQuality.sampleRate, 48000);
      var speed = 1.0;
      final seen = <double>[];
      for (var i = 0; i < 5; i++) {
        speed = VoiceQuality.nextSpeed(speed);
        seen.add(speed);
      }
      expect(seen, [1.5, 2.0, 0.5, 0.75, 1.0]);
      expect(VoiceQuality.speedLabel(0.5), '0.5x');
      expect(VoiceQuality.speedLabel(2.0), '2x');
      expect(VoiceQuality.scrubFraction(-10, 150), 0);
      expect(VoiceQuality.scrubFraction(75, 150), 0.5);
      expect(VoiceQuality.scrubFraction(999, 150), 1);
    });
  });

  group('pagination', () {
    test('latest page first, cursor pages older, no dupes', () async {
      final db = await AppDatabase.open(path: inMemoryDatabasePath);
      const chat = Chat(id: 'gc-page12345', kind: ChatKind.group, title: 'T');
      await db.upsertChat(chat);
      for (var i = 0; i < 95; i++) {
        await db.insertIncoming(
          Message(
            id: 'm-${i.toString().padLeft(3, '0')}',
            chatId: chat.id,
            sender: 'A',
            body: 'msg $i',
            createdAt: 1000 + i,
            mine: false,
            status: MessageStatus.sent,
          ),
          countUnread: false,
        );
      }
      // messages() returns the LATEST, not oldest (root-cause fix).
      final latest = await db.messages(chat.id, limit: 40);
      expect(latest.first.body, 'msg 55');
      expect(latest.last.body, 'msg 94');

      final p1 = await db.messagesPage(chat.id, limit: 40);
      expect(p1.hasMore, isTrue);
      expect(p1.messages, hasLength(40));
      final p2 = await db.messagesPage(
        chat.id,
        limit: 40,
        beforeCreatedAt: p1.messages.first.createdAt,
        beforeId: p1.messages.first.id,
      );
      expect(p2.messages.first.body, 'msg 15');
      expect(p2.messages.last.body, 'msg 54');
      final p3 = await db.messagesPage(
        chat.id,
        limit: 40,
        beforeCreatedAt: p2.messages.first.createdAt,
        beforeId: p2.messages.first.id,
      );
      expect(p3.messages, hasLength(15));
      expect(p3.hasMore, isFalse);
      final all = [...p3.messages, ...p2.messages, ...p1.messages];
      expect(all.map((m) => m.id).toSet(), hasLength(95));
      await db.close();
    });
  });

  group('receipts / ticks', () {
    test('monotonic delivered->read, idempotent, no regress', () async {
      final db = await AppDatabase.open(path: inMemoryDatabasePath);
      const chat = Chat(id: 'dm-tick', kind: ChatKind.dm, title: 'S');
      await db.upsertChat(chat);
      await db.insertOutgoing(
        const Message(
          id: 'm1',
          chatId: 'dm-tick',
          sender: 'You',
          body: 'hi',
          createdAt: 1000,
        ),
      );
      await db.completeOutbox('m1');
      expect((await db.messageById('m1'))!.status, MessageStatus.sent);
      final r1 = await db.applyReceipt(
        const Receipt(
          chatId: 'dm-tick',
          messageId: 'm1',
          byId: 'peer',
          kind: 'delivered',
          ts: 2000,
        ),
      );
      expect(r1, MessageStatus.delivered);
      // Duplicate receipt: no change.
      expect(
        await db.applyReceipt(
          const Receipt(
            chatId: 'dm-tick',
            messageId: 'm1',
            byId: 'peer',
            kind: 'delivered',
            ts: 2001,
          ),
        ),
        isNull,
      );
      expect(
        await db.applyReceipt(
          const Receipt(
            chatId: 'dm-tick',
            messageId: 'm1',
            byId: 'peer',
            kind: 'played',
            ts: 3000,
          ),
        ),
        MessageStatus.read,
      );
      // Late delivered must not regress read; outbox completion
      // must not regress either.
      await db.applyReceipt(
        const Receipt(
          chatId: 'dm-tick',
          messageId: 'm1',
          byId: 'peer2',
          kind: 'delivered',
          ts: 4000,
        ),
      );
      await db.completeOutbox('m1');
      expect((await db.messageById('m1'))!.status, MessageStatus.read);
      expect(await db.receiptsFor('m1'), hasLength(3));
      await db.close();
    });

    test('failed -> retry resets queue + pending tick', () async {
      final db = await AppDatabase.open(path: inMemoryDatabasePath);
      await db.upsertChat(
        const Chat(id: 'gc-retry1234', kind: ChatKind.group, title: 'T'),
      );
      await db.insertOutgoing(
        const Message(
          id: 'm9',
          chatId: 'gc-retry1234',
          sender: 'You',
          body: 'x',
          createdAt: 1000,
        ),
      );
      await db.setMessageStatus('m9', MessageStatus.failed);
      expect((await db.messageById('m9'))!.status, MessageStatus.failed);
      await db.retryOutbox('m9');
      expect((await db.messageById('m9'))!.status, MessageStatus.pending);
      final row = (await db.pendingOutbox()).single;
      expect(row['attempts'], 0);
      expect(row['next_retry'], 0);
      await db.close();
    });
  });

  group('chunked media', () {
    test('plan/manifest round-trip + hostile manifest rejected', () {
      final size = ChunkedMedia.chunkSize * 2 + 123;
      expect(ChunkedMedia.shouldChunk(size), isTrue);
      expect(ChunkedMedia.chunkCount(size), 3);
      var manifest = ChunkManifest.plan(size);
      expect(manifest.complete, isFalse);
      manifest = manifest.withChunk(
        manifest.chunks[0].copyWith(
          url: 'https://blossom.example/abc',
          keyB64: base64Encode(List.filled(32, 1)),
          ivB64: base64Encode(List.filled(12, 2)),
          tagB64: base64Encode(List.filled(16, 3)),
          hashHex: 'a' * 64,
        ),
      );
      expect(manifest.uploadedCount, 1);
      final decoded = ChunkManifest.decode(manifest.encode());
      expect(decoded!.fileSize, size);
      expect(decoded.chunks[0].uploaded, isTrue);
      // Sizes not adding up / non-https / bad hash rejected.
      final bad = manifest.toJson();
      (bad['chunks'] as List)[1]['size'] = 5;
      expect(ChunkManifest.fromJson(bad), isNull);
      final bad2 = manifest.toJson();
      (bad2['chunks'] as List)[0]['url'] = 'http://evil.example/x';
      expect(ChunkManifest.fromJson(bad2), isNull);
    });

    test('per-chunk AES-GCM encrypt/decrypt + tamper fails', () async {
      final plain = Uint8List.fromList(List.generate(100000, (i) => i % 251));
      final enc = await MediaCrypto.encrypt(plain);
      expect(enc.bytes, isNot(equals(plain)));
      final back = await MediaCrypto.decrypt(
        enc.bytes,
        keyB64: enc.keyB64,
        ivB64: enc.ivB64,
        hashHex: enc.hashHex,
      );
      expect(back, plain);
      final tampered = [...enc.bytes];
      tampered[10] ^= 0xff;
      expect(
        () => MediaCrypto.decrypt(
          tampered,
          keyB64: enc.keyB64,
          ivB64: enc.ivB64,
          hashHex: enc.hashHex,
        ),
        throwsA(anything),
      );
    });

    test('envelope carries chunk manifest, parse validates', () {
      final manifest = ChunkManifest.plan(ChunkedMedia.chunkSize + 10);
      const msg = Message(
        id: 'big1',
        chatId: 'gc-big123456',
        sender: 'You',
        body: '',
        createdAt: 1000,
        mediaName: 'movie.mp4',
        mediaType: 'video/mp4',
        mediaSize: ChunkedMedia.chunkSize + 10,
      );
      final obj = Envelope.plainMedia(
        message: msg,
        fromId: 'me',
        name: 'You',
        chunks: manifest.toJson(),
      );
      final inbound = Envelope.parseObject(
        obj,
        room: 'gc-big123456',
        myPubkey: 'a' * 64,
        myDeviceId: 'me',
      );
      expect(inbound, isNotNull);
      final parsed = ChunkManifest.decode(inbound!.message.mediaChunks);
      expect(parsed!.chunks, hasLength(2));
    });

    test('transfer row persists progress for resume', () async {
      final db = await AppDatabase.open(path: inMemoryDatabasePath);
      await db.saveTransfer(
        const MediaTransfer(
          messageId: 'big1',
          chatId: 'gc-big123456',
          kind: 'upload',
          state: 'paused',
          totalChunks: 10,
          doneChunks: 4,
          manifest: '{}',
        ),
      );
      final t = await db.transfer('big1');
      expect(t!.state, 'paused');
      expect(t.progress, 0.4);
      await db.close();
    });
  });

  group('thumbnails', () {
    test('lazy thumbnail generated once, smaller than original', () async {
      final dir = await Directory.systemTemp.createTemp('xg-thumb-');
      addTearDown(() => dir.delete(recursive: true));
      final store = MediaStore(dir);
      final image = img.Image(width: 1600, height: 1200);
      img.fill(image, color: img.ColorRgb8(200, 100, 20));
      final src = File('${dir.path}/photo.jpg');
      await src.writeAsBytes(img.encodeJpg(image, quality: 90));
      final thumb = await store.thumbnailFor(
        chatId: 'gc-thumb1234',
        messageId: 'm1',
        sourcePath: src.path,
      );
      expect(thumb, isNotNull);
      final decoded = img.decodeImage(await thumb!.readAsBytes());
      expect(decoded!.width, 320);
      // Second call returns cached file.
      final again = await store.thumbnailFor(
        chatId: 'gc-thumb1234',
        messageId: 'm1',
        sourcePath: src.path,
      );
      expect(again!.path, thumb.path);
      // Non-image -> null, no crash.
      final junk = File('${dir.path}/junk.bin');
      await junk.writeAsBytes([1, 2, 3]);
      expect(
        await store.thumbnailFor(
          chatId: 'gc-thumb1234',
          messageId: 'm2',
          sourcePath: junk.path,
        ),
        isNull,
      );
    });
  });
}

void phase5Tests() {
  group('phase5 avatar pipeline', () {
    test('square crop WebP 512-1024 within byte cap', () {
      final image = img.Image(width: 1600, height: 900);
      img.fill(image, color: img.ColorRgb8(30, 120, 200));
      final jpg = img.encodeJpg(image, quality: 90);
      final avatar = AvatarCompressor.squareAvatar(jpg, maxBytes: 21000);
      expect(avatar, isNotNull);
      expect(avatar!.width, avatar.height);
      expect(avatar.width, inInclusiveRange(512, 1024));
      expect(avatar.mime, 'image/webp');
      expect(avatar.dataUrl, startsWith('data:image/webp;base64,'));
      expect(avatar.bytes.length, lessThanOrEqualTo(21000));
      // WebP magic bytes RIFF....WEBP
      expect(String.fromCharCodes(avatar.bytes.sublist(0, 4)), 'RIFF');
      expect(String.fromCharCodes(avatar.bytes.sublist(8, 12)), 'WEBP');
      // Small source upscales into the 512 floor.
      final small = img.Image(width: 200, height: 300);
      img.fill(small, color: img.ColorRgb8(200, 30, 30));
      final smallAvatar = AvatarCompressor.squareAvatar(
        img.encodePng(small),
        maxBytes: 145000,
      );
      expect(smallAvatar!.width, 512);
      // Undecodable -> null.
      expect(AvatarCompressor.squareAvatar([1, 2, 3], maxBytes: 21000), isNull);
    });

    test('rate limit 5/hr with retry-after', () {
      const now = 10000000;
      final stamps = [for (var i = 0; i < 5; i++) now - i * 60000];
      expect(AvatarRateLimit.canChange(stamps, now), isFalse);
      expect(
        AvatarRateLimit.retryAfterMinutes(stamps, now),
        inInclusiveRange(1, 60),
      );
      expect(AvatarRateLimit.canChange(stamps.sublist(1), now), isTrue);
      // Old stamps expire.
      expect(
        AvatarRateLimit.canChange([
          for (var i = 0; i < 5; i++) now - 3700000 - i,
        ], now),
        isTrue,
      );
    });
  });
}
