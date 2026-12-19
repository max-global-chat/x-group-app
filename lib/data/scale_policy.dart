/// Scale policy for very large groups (target: 100,000 members).
///
/// One place for every number that used to be an ad-hoc 5,000 (or
/// an unbounded loop) so native, web and server can be kept in
/// step. See docs/SCALE.md for the honest ceilings behind these
/// numbers: the cap is a product limit, not a promise that a free
/// shared host + public relays + pairwise sender-key distribution
/// feel instant at 100k. The design goal is that nothing is
/// O(members) on a hot path (send, render, meta edit, presence
/// tick) and nothing is O(members^2) anywhere:
///
/// - Roster: SQL pages over an indexed local table, never a full
///   in-memory list in the UI.
/// - Sender keys: distribution is batched, most-recently-active
///   first, and lazy for everyone else (they pull with a key
///   request when they actually return). A rotation therefore
///   costs O(batch) now and O(active) over time, not O(members)
///   blocking the send that triggered it — and a join storm
///   coalesces into one rotation per [joinRotateCoalesceMs]
///   window instead of one fanout per joiner.
/// - Presence: publish interval grows with group size and is
///   jittered deterministically per (room, device) so 100k
///   heartbeats spread out instead of thundering; ingest is
///   sampled at a fixed rate (a dropped heartbeat is harmless).
/// - Approval decisions: explicit approve/decline lists ride in
///   group meta, so they are capped ([maxExplicitDecisions]);
///   everyone who was already a member when approval was switched
///   on is grandfathered by epoch ([GroupSafety.approveSince]),
///   never enumerated into meta.
abstract final class GroupScale {
  /// Hard product cap per group (DMs unaffected). Existing
  /// members are never locked out; the cap blocks new joins.
  static const maxMembers = 100000;

  /// "Almost full" warning threshold (90% of the cap).
  static const almostFullAt = 90000;

  /// Roster page size for Group info (lazy SQL pages).
  static const rosterPageSize = 60;

  /// Message page size for chat history loads.
  static const messagePageSize = 100;

  /// Pending join-request page size for admins.
  static const pendingPageSize = 100;

  /// Explicit approve/decline decisions kept in group meta.
  /// Each entry is ~90 bytes of JSON republished on every meta
  /// edit and retained on relays, so this must stay small even
  /// though the group may hold [maxMembers]: pre-approval members
  /// are grandfathered by epoch, and only decisions made after
  /// approval was enabled are listed. 2,000 entries ≈ 180 KB of
  /// meta — already large; see docs/SCALE.md phase 2 (decision
  /// events) for approval-mode mega-groups.
  static const maxExplicitDecisions = 2000;
  static const maxExplicitDeclines = 500;

  /// At or below this many seen members, enabling approval still
  /// enumerates everyone into the explicit list (exact legacy
  /// behaviour, survives reinstalls). Above it, epoch
  /// grandfathering is used instead of a giant meta.
  static const enumerateGrandfatherUpTo = 2000;

  /// Sender-key distributions sent synchronously before a send /
  /// rotation returns. Covers every small group in full; in a
  /// mega-group the rest continue in background batches and
  /// inactive members pull lazily via key request on return.
  static const keyDistBatchSize = 250;

  /// Pause between background distribution batches, so a rotation
  /// in a 100k group is a trickle the relays/server can absorb
  /// (~250/s) instead of a 100k-message burst.
  static const keyDistBatchPauseMs = 1000;

  /// Members active within this window are distributed to first;
  /// everyone else is lazy (key request on activity). This is
  /// what keeps a rotation O(active) instead of O(members).
  static const keyDistActiveWindowMs = 30 * 24 * 60 * 60 * 1000;

  /// Global cap on key-request answers (each answer can be up to
  /// archiveMax+1 pairwise messages). Per-peer debounce already
  /// exists; this stops a join storm / Sybil flood from turning
  /// one phone into a key-distribution server. Requesters retry.
  static const keyReqAnswersPerMinute = 120;

  /// Presence heartbeats processed per second on ingest (both
  /// transports share the budget). Excess is dropped, not queued.
  static const presenceIngestPerSecond = 20;

  static bool isFull(int knownMembers) => knownMembers >= maxMembers;
  static bool isAlmostFull(int knownMembers) =>
      knownMembers >= almostFullAt && knownMembers < maxMembers;

  static int clampMemberCount(num? value) {
    if (value == null || !value.isFinite) return 0;
    final n = value.toInt();
    if (n < 0) return 0;
    return n > maxMembers ? maxMembers : n;
  }

  /// Presence publish interval for a group of [knownMembers].
  /// At 100k members even a 30-minute interval is ~55 heartbeats
  /// a second arriving at every online client, which is why
  /// ingest sampling (above) and an approximate online count are
  /// part of the design, not an afterthought. Small groups keep
  /// the snappy 60s behaviour.
  static int presenceIntervalMs(int knownMembers) {
    if (knownMembers <= 1000) return 60 * 1000;
    if (knownMembers <= 5000) return 5 * 60 * 1000;
    if (knownMembers <= 20000) return 15 * 60 * 1000;
    return 30 * 60 * 1000;
  }

  /// Deterministic spread of presence publishes across the
  /// interval: same (room, device) always lands at the same
  /// offset, different devices spread evenly. Returns ms to add
  /// to the base interval check (0..interval).
  static int presenceJitterMs(String roomId, String deviceId, int intervalMs) {
    if (intervalMs <= 0) return 0;
    var hash = 0x811c9dc5;
    for (final unit in '$roomId|$deviceId'.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash % intervalMs;
  }

  /// How long join-triggered sender-key rotations coalesce.
  /// Every existing member rotating on every join is the classic
  /// O(n^2) storm (100k members x 100k joins); coalescing bounds
  /// it to one rotation per window per sender. Small groups keep
  /// the responsive 5s. Note the full-history archive already
  /// lets a newcomer read pre-join messages by design, so a
  /// longer coalesce window costs no secrecy the product claims.
  static int joinRotateCoalesceMs(int knownMembers) {
    if (knownMembers <= 1000) return 5 * 1000;
    if (knownMembers <= 5000) return 60 * 1000;
    if (knownMembers <= 20000) return 10 * 60 * 1000;
    return 60 * 60 * 1000;
  }

  /// Estimated pairwise key-distribution messages one rotation
  /// costs a sender who distributes eagerly to everyone, vs the
  /// lazy/active-first policy. Used by docs/tests, not the UI.
  static ({int eager, int lazyFirstBatch}) rotationCost(
    int knownMembers, {
    required int activeMembers,
  }) {
    final active = activeMembers < 0
        ? 0
        : (activeMembers > knownMembers ? knownMembers : activeMembers);
    final first = active < keyDistBatchSize ? active : keyDistBatchSize;
    return (eager: knownMembers, lazyFirstBatch: first);
  }
}

/// Sliding-window rate limiter (pure, clock injected for tests).
class RateLimiter {
  RateLimiter({required this.maxEvents, required this.windowMs});

  final int maxEvents;
  final int windowMs;
  final List<int> _events = [];

  /// True (and records the event) when under the limit.
  bool tryAcquire(int nowMs) {
    final cutoff = nowMs - windowMs;
    _events.removeWhere((t) => t <= cutoff);
    if (_events.length >= maxEvents) return false;
    _events.add(nowMs);
    return true;
  }

  int get usedInWindow => _events.length;
}

/// Fixed-rate sampler for presence ingest: at most [perSecond]
/// events processed per wall-clock second; the rest are dropped.
/// [sampledRecently] drives the "≈N online" honesty in the UI.
class PresenceSampler {
  PresenceSampler({this.perSecond = GroupScale.presenceIngestPerSecond});

  final int perSecond;
  int _windowSecond = -1;
  int _count = 0;
  int _lastDroppedAtMs = 0;

  bool allow(int nowMs) {
    final second = nowMs ~/ 1000;
    if (second != _windowSecond) {
      _windowSecond = second;
      _count = 0;
    }
    if (_count >= perSecond) {
      _lastDroppedAtMs = nowMs;
      return false;
    }
    _count++;
    return true;
  }

  bool sampledRecently(int nowMs) =>
      _lastDroppedAtMs > 0 && nowMs - _lastDroppedAtMs <= 30000;
}
