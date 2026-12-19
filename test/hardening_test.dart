import 'package:flutter_test/flutter_test.dart';
import 'package:x_group_app/data/hardening.dart';
import 'package:x_group_app/data/models.dart';

Message msg(
  String id,
  String body, {
  int at = 1000,
  bool mine = false,
  bool pinned = false,
  String sender = 'Sahil',
  String? replyToId,
  PollData? poll,
  int? expiresAt,
  bool locked = false,
}) => Message(
  id: id,
  chatId: 'gc-test',
  sender: sender,
  body: body,
  createdAt: at,
  mine: mine,
  pinned: pinned,
  replyToId: replyToId,
  poll: poll,
  expiresAt: expiresAt,
  locked: locked,
);

void main() {
  group('sanitized logs', () {
    test('redacts tokens, hex, email, newlines', () {
      final out = sanitizedLog(
        'Bearer abc.def-123 token=xyz ${'a' * 64} me@example.com\nnext',
      );
      expect(out, isNot(contains('abc.def')));
      expect(out, isNot(contains('xyz')));
      expect(out, isNot(contains('a' * 32)));
      expect(out, isNot(contains('@example.com')));
      expect(out, isNot(contains('\n')));
    });
  });

  group('clock skew + token refresh', () {
    test('clamps hostile skew and refreshes before expiry', () {
      final clock = ClockSkew();
      clock.observe(9999999999999, 1000, first: true);
      expect(clock.offsetMs, 5 * 60 * 1000);
      expect(
        tokenNeedsRefresh(
          expiresAtMs: 100000,
          localNowMs: 90000,
          marginMs: 20000,
        ),
        isTrue,
      );
      expect(
        tokenNeedsRefresh(
          expiresAtMs: 100000,
          localNowMs: 1000,
          marginMs: 20000,
        ),
        isFalse,
      );
      expect(tokenNeedsRefresh(expiresAtMs: null, localNowMs: 1), isFalse);
    });
  });

  group('batch/cursor/idempotency', () {
    test('runBatched bounds concurrency and preserves order', () async {
      var inFlight = 0;
      var peak = 0;
      final out = await runBatched(List.generate(20, (i) => i), 3, (i) async {
        inFlight++;
        if (inFlight > peak) peak = inFlight;
        await Future<void>.delayed(const Duration(milliseconds: 2));
        inFlight--;
        return i * 2;
      });
      expect(out, List.generate(20, (i) => i * 2));
      expect(peak, lessThanOrEqualTo(3));
    });
    test('chunk/dedupe/cursor/key', () {
      expect(chunked([1, 2, 3, 4, 5], 2).length, 3);
      expect(dedupeById(['a', 'b', 'a'], (e) => e), ['a', 'b']);
      expect(advanceCursor(10, 5), 10);
      expect(advanceCursor(10, 12), 12);
      expect(advanceCursor(10, null), 10);
      expect(idempotencyKey('r', 'm'), idempotencyKey('r', 'm'));
      expect(idempotencyKey('r', 'm'), isNot(idempotencyKey('r', 'n')));
    });
  });

  group('low RAM', () {
    test('shrinks work, never features', () {
      const low = LowRamPolicy(enabled: true);
      const normal = LowRamPolicy(enabled: false);
      expect(low.messagePageSize, lessThan(normal.messagePageSize));
      expect(low.roomConcurrency, lessThan(normal.roomConcurrency));
      expect(low.prefetchMedia, isFalse);
      expect(LowRamPolicy.suggest(totalRamMb: 1024), isTrue);
      expect(LowRamPolicy.suggest(totalRamMb: 8192), isFalse);
    });
  });

  group('media guard', () {
    test('sniff + quarantine executables and mismatches', () {
      expect(sniffMime([0xFF, 0xD8, 0xFF, 0]), 'image/jpeg');
      expect(
        mediaVerdict(
          head: [0x4D, 0x5A, 0, 0],
          declaredMime: 'image/png',
          sizeBytes: 10,
        ).verdict,
        MediaVerdict.quarantine,
      );
      expect(
        mediaVerdict(
          head: [0x89, 0x50, 0x4E, 0x47],
          declaredMime: 'image/jpeg',
          sizeBytes: 10,
        ).verdict,
        MediaVerdict.quarantine,
      );
      expect(
        mediaVerdict(
          head: [0x89, 0x50, 0x4E, 0x47],
          declaredMime: 'image/png',
          sizeBytes: 10,
        ).verdict,
        MediaVerdict.ok,
      );
    });
    test('media URL guard blocks SSRF shapes', () {
      expect(mediaUrlAllowed('https://blossom.primal.net/abc'), isTrue);
      expect(mediaUrlAllowed('http://blossom.primal.net/abc'), isFalse);
      expect(mediaUrlAllowed('https://127.0.0.1/admin'), isFalse);
      expect(mediaUrlAllowed('https://localhost/x'), isFalse);
      expect(mediaUrlAllowed('https://user:pass@evil.example/x'), isFalse);
      expect(mediaUrlAllowed('https://nas.local/x'), isFalse);
    });
    test('checksum + resume plan', () {
      final hex = 'a' * 64;
      expect(checksumMatches(hex, hex.toUpperCase()), isTrue);
      expect(checksumMatches('zz', hex), isFalse);
      final missing = missingChunks(
        totalBytes: 1000,
        chunkBytes: 300,
        acked: {0, 2},
      );
      expect(missing.map((c) => c.index), [1, 3]);
      expect(missing.last.end, 1000);
      expect(
        uploadSessionMatches(
          savedSize: 100,
          savedSha256: hex,
          size: 100,
          sha256: hex,
        ),
        isTrue,
      );
      expect(
        uploadSessionMatches(
          savedSize: 101,
          savedSha256: hex,
          size: 100,
          sha256: hex,
        ),
        isFalse,
      );
    });
  });

  group('authz mirror + cap', () {
    test('5000 cap never locks out existing members', () {
      expect(canJoinGroup(memberCount: 5000, alreadyMember: false), isFalse);
      expect(canJoinGroup(memberCount: 5000, alreadyMember: true), isTrue);
      expect(canJoinGroup(memberCount: 4999, alreadyMember: false), isTrue);
      expect(canDeleteForEveryone(role: RoomRole.member, mine: false), isFalse);
      expect(canDeleteForEveryone(role: RoomRole.admin, mine: false), isTrue);
    });
  });

  group('features', () {
    test('spoiler parse + safe text', () {
      final segs = parseSpoilers('hi ||secret|| bye');
      expect(segs.where((s) => s.spoiler).single.text, 'secret');
      expect(spoilerSafeText('hi ||secret||'), isNot(contains('secret')));
      expect(parseSpoilers('a ||unclosed').every((s) => !s.spoiler), isTrue);
    });
    test('checklist parse/toggle/assignee', () {
      const body = '- [ ] Buy tickets @sahil2\n- [x] Book hall';
      final items = parseChecklist(body)!;
      expect(items.length, 2);
      expect(items.first.assignee, 'sahil2');
      expect(toggleChecklistItem(body, 0), contains('- [x] Buy tickets'));
      expect(parseChecklist('just prose\n- [ ] stray'), isNull);
    });
    test('forward guardrails + watermark once', () {
      expect(forwardGuard(msg('1', 'hi')).allowed, isTrue);
      expect(forwardGuard(msg('2', 'hi', locked: true)).allowed, isFalse);
      expect(forwardGuard(msg('3', 'hi', expiresAt: 9999)).allowed, isFalse);
      final once = forwardedBody(msg('4', 'hello'), nameSender: true);
      expect(once, startsWith('↪ Forwarded from Sahil'));
      final twice = forwardedBody(msg('5', once), nameSender: true);
      expect('↪ Forwarded'.allMatches(twice).length, 1);
    });
    test('reply chain is cycle-safe, oldest first', () {
      final a = msg('a', 'root', replyToId: 'c');
      final b = msg('b', 'mid', replyToId: 'a');
      final c = msg('c', 'leaf', replyToId: 'b');
      final chain = replyChain(c, {'a': a, 'b': b, 'c': c});
      expect(chain.map((m) => m.id), ['a', 'b', 'c']);
    });
    test('catch-up digest: pinned/mentions/polls/tasks', () {
      final poll = PollData(
        question: 'Lunch?',
        options: const ['Yes', 'No'],
        endAt: 999999,
      );
      final digest = catchUpDigest(
        [
          msg('1', 'pinned note', at: 2000, pinned: true),
          msg('2', 'hey @sahil2 look', at: 3000),
          msg('3', 'Lunch?', at: 4000, poll: poll),
          msg('4', '- [ ] Pay rent @sahil2', at: 5000),
          msg('5', 'old', at: 10),
          msg('6', 'mine @sahil2', at: 6000, mine: true),
        ],
        sinceMs: 1000,
        nowMs: 10000,
        myUsername: 'sahil2',
      );
      expect(digest.pinned.single.id, '1');
      expect(digest.mentions.map((m) => m.id), containsAll(['2', '4']));
      expect(digest.openPolls.single.id, '3');
      expect(digest.openTasks.single.id, '4');
      expect(digest.totalNew, 4);
    });
    test('timed poll countdown', () {
      const poll = PollData(question: 'Q', options: ['A', 'B'], endAt: 3600000);
      expect(pollCountdown(poll, 0), 'Ends in 1 h');
      expect(pollCountdown(poll, 3600000), 'Poll ended');
      expect(
        pollCountdown(const PollData(question: 'Q', options: ['A', 'B']), 0),
        isNull,
      );
    });
    test('smart search filters', () {
      final msgs = [
        msg('1', 'invoice https://example.com/x', at: 3000),
        msg('2', 'invoice plain', at: 2000, sender: 'Priya'),
        msg('3', 'other', at: 4000, pinned: true),
      ];
      expect(
        smartSearch(msgs, 'from:sahil has:link invoice').map((m) => m.id),
        ['1'],
      );
      expect(smartSearch(msgs, 'is:pinned').single.id, '3');
      expect(smartSearch(msgs, 'invoice').map((m) => m.id), ['1', '2']);
      final q = parseSmartQuery('weird:token hello');
      expect(q.terms, contains('weird:token'));
    });
  });
}
