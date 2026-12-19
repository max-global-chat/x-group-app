import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:x_group_app/data/account_service.dart';
import 'package:x_group_app/data/crypto/signal_crypto.dart';
import 'package:x_group_app/data/database.dart';
import 'package:x_group_app/data/models.dart';
import 'package:x_group_app/data/transport/envelope.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('polls PWA wire', () {
    test('plainPoll shape + parse roundtrip with legacy mirrors', () {
      const m = Message(
        id: 'm_poll1',
        chatId: 'gc-abcdefghij',
        sender: 'Sahil',
        body: 'Lunch?',
        createdAt: 1700000000000,
        poll: PollData(
          question: 'Lunch?',
          options: ['Yes', 'No'],
          allowMultiple: false,
          voterVis: 'nobody',
          endAt: 1700003600000,
        ),
      );
      final wire = Envelope.plainPoll(
        message: m,
        fromId: 'u_me',
        name: 'Sahil',
        code: 'S0EF',
      );
      expect(wire['type'], 'poll');
      expect(wire['hideVoters'], true);
      expect(wire['anonymous'], true);
      expect(wire['voterVis'], 'nobody');
      final inbound = Envelope.parseObject(
        wire,
        room: 'gc-abcdefghij',
        myPubkey: 'a' * 64,
        myDeviceId: 'u_other',
      );
      expect(inbound!.message.poll!.question, 'Lunch?');
      expect(inbound.message.poll!.options, ['Yes', 'No']);
      expect(inbound.message.poll!.allowMultiple, false);
      expect(inbound.message.body, 'Lunch?');
    });

    test('invalid polls dropped; legacy hideVoters maps hidden', () {
      expect(
        PollData.fromWire({
          'question': 'x',
          'options': ['only'],
        }),
        isNull,
      );
      final legacy = PollData.fromWire({
        'question': 'x',
        'options': ['a', 'b'],
        'hideVoters': true,
      });
      expect(legacy!.voterVis, 'hidden');
      expect(legacy.anonymous, false);
      expect(legacy.canViewVotes(isCreator: true), false);
    });

    test('vote storage: one ballot, move, remove, pending poll', () async {
      final db = await AppDatabase.open(path: inMemoryDatabasePath);
      await db.savePollVote(
        const PollVote(
          chatId: 'gc-abcdefghij',
          pollId: 'm1',
          byId: 'u_a',
          byName: 'A',
          options: [0],
          ts: 1,
        ),
      );
      await db.savePollVote(
        const PollVote(
          chatId: 'gc-abcdefghij',
          pollId: 'm1',
          byId: 'u_a',
          byName: 'A',
          options: [1],
          ts: 2,
        ),
      );
      var votes = await db.pollVotes('gc-abcdefghij', 'm1');
      expect(votes.length, 1);
      expect(votes.single.options, [1]);
      await db.savePollVote(
        const PollVote(
          chatId: 'gc-abcdefghij',
          pollId: 'm1',
          byId: 'u_a',
          byName: 'A',
          options: [],
          ts: 3,
        ),
      );
      votes = await db.pollVotes('gc-abcdefghij', 'm1');
      expect(votes, isEmpty);
      await db.close();
    });
  });

  group('recovery bundle v4', () {
    test('password + recovery code both open; wrong secret fails', () async {
      final code = RecoveryCrypto.generateRecoveryCode();
      expect(RecoveryCrypto.normalizeRecoveryCode(code).length, 24);
      final enc = await RecoveryCrypto.encryptEnvelope(
        jsonEncode({'kind': 'x-group-recovery', 'v': 1}),
        password: 'correct horse battery',
        recoveryCode: code,
      );
      final env = jsonDecode(enc.envelope) as Map;
      expect(env['v'], 4);
      expect(env['kind'], 'x-group-recovery-encrypted');
      final byPw = await RecoveryCrypto.decryptEnvelope(
        enc.envelope,
        'correct horse battery',
        'password',
      );
      expect(jsonDecode(byPw.plainText)['kind'], 'x-group-recovery');
      final byCode = await RecoveryCrypto.decryptEnvelope(
        enc.envelope,
        code,
        'recovery',
      );
      expect(byCode.bundleKey, enc.bundleKey);
      await expectLater(
        RecoveryCrypto.decryptEnvelope(
          enc.envelope,
          'wrong password',
          'password',
        ),
        throwsA(anything),
      );
    });

    test('re-encrypt reusing key keeps recovery wrap valid', () async {
      final code = RecoveryCrypto.generateRecoveryCode();
      final first = await RecoveryCrypto.encryptEnvelope(
        'one',
        password: 'password-one',
        recoveryCode: code,
      );
      final second = await RecoveryCrypto.encryptEnvelope(
        'two',
        password: 'password-two',
        existingKey: first.bundleKey,
        existingRecoveryWrap: first.recoveryWrap,
      );
      final opened = await RecoveryCrypto.decryptEnvelope(
        second.envelope,
        code,
        'recovery',
      );
      expect(opened.plainText, 'two');
    });
  });

  group('usernames + safety uuid', () {
    test('validate mirrors PWA', () {
      expect(Usernames.validate('@Sahil_1'), isNull);
      expect(Usernames.validate('ab'), 'too_short');
      expect(Usernames.validate('.abc'), 'dot_start');
      expect(Usernames.validate('a..b'), 'dot_double');
      expect(Usernames.validate('admin'), 'reserved');
      expect(Usernames.normalize('@Sahil'), 'sahil');
    });

    test('uuidFor matches PWA construction', () {
      expect(
        SignalCrypto.uuidFor('0123456789abcdef0123456789abcdef${'0' * 32}'),
        '01234567-89ab-cdef-0123-456789abcdef',
      );
    });
  });
}
