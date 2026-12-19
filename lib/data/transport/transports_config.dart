import 'dart:convert';

import 'package:http/http.dart' as http;

/// transports.json handling, byte-for-byte the PWA rules
/// (mergeTransportList in index.html): hardcoded lists are the
/// fallback; a fresh (<=24h) version-1 file may mark known
/// endpoints down and append healthy/degraded new ones (capped);
/// stale/corrupt/future files are ignored entirely. The file can
/// never leave zero relays or brokers.
abstract final class TransportsConfig {
  static const url = 'https://x-group.is-a.dev/transports.json';
  static const maxAgeMs = 24 * 60 * 60 * 1000;
  static const maxRelays = 12;
  static const maxBrokers = 8;

  /// PWA NOSTR_RELAYS (verified live, 9 Dec 2026).
  static const defaultRelays = [
    'wss://nos.lol',
    'wss://relay.primal.net',
    'wss://relay.damus.io',
    'wss://relay.snort.social',
    'wss://relay.nos.social',
    'wss://nostr.mom',
    'wss://offchain.pub',
  ];

  /// PWA BROKERS.
  static const defaultBrokers = [
    'wss://broker.emqx.io:8084/mqtt',
    'wss://broker.hivemq.com:8884/mqtt',
    'wss://test.mosquitto.org:8081/mqtt',
    'wss://mqtt.iotbhai.io',
  ];

  static final _wssUrl = RegExp(r'^wss://[A-Za-z0-9.\-:]+(/\S*)?$');

  static bool isTransportUrl(Object? u) => u is String && _wssUrl.hasMatch(u);

  /// Merge a decoded transports.json body. Null = unusable file,
  /// caller keeps the hardcoded lists exactly as they are.
  static ({List<String> relays, List<String> brokers})? merge(
    Object? data, {
    required int nowMs,
  }) {
    if (data is! Map) return null;
    if (data['version'] != 1) return null;
    final checkedAt = data['checkedAt'];
    if (checkedAt is! num || !checkedAt.isFinite) return null;
    if (checkedAt > nowMs + 60000) return null; // from the future
    if (nowMs - checkedAt > maxAgeMs) return null; // stale
    final relaysRaw = data['relays'];
    final brokersRaw = data['brokers'];
    if (relaysRaw is! List || brokersRaw is! List) return null;

    List<String> mergeList(List<dynamic> raw, List<String> hardcoded, int cap) {
      final down = <String>{};
      for (final e in raw) {
        if (e is Map && isTransportUrl(e['url']) && e['status'] == 'down') {
          down.add(e['url'] as String);
        }
      }
      final out = hardcoded.where((u) => !down.contains(u)).toList();
      for (final e in raw) {
        if (e is! Map || !isTransportUrl(e['url'])) continue;
        if (e['status'] != 'healthy' && e['status'] != 'degraded') continue;
        final u = e['url'] as String;
        if (out.contains(u)) continue;
        if (out.length >= cap) break;
        out.add(u);
      }
      return out;
    }

    final relays = mergeList(relaysRaw, defaultRelays, maxRelays);
    final brokers = mergeList(brokersRaw, defaultBrokers, maxBrokers);
    if (relays.isEmpty || brokers.isEmpty) return null;
    return (relays: relays, brokers: brokers);
  }

  /// Fetch once (5s cap, no-store). Any failure resolves null;
  /// nothing is ever surfaced to the user (PWA behaviour).
  static Future<({List<String> relays, List<String> brokers})?> fetch({
    http.Client? client,
    int? nowMs,
  }) async {
    final c = client ?? http.Client();
    try {
      final res = await c
          .get(Uri.parse(url), headers: {'Cache-Control': 'no-store'})
          .timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) return null;
      return merge(
        jsonDecode(res.body),
        nowMs: nowMs ?? DateTime.now().millisecondsSinceEpoch,
      );
    } catch (_) {
      return null;
    } finally {
      if (client == null) c.close();
    }
  }
}

/// Per-relay health score — same model as the PWA
/// (nostrRelayScore): flaky (repeated fast drops) or slow average
/// publish ACK (>2.5s over 2+ samples) = degraded; no live socket
/// = down; otherwise healthy. Score only orders fan-out and paces
/// retries; it never blocks a send.
enum RelayState { healthy, unknown, degraded, down }

class RelayScore {
  bool connected = false;
  bool flaky = false;
  int pubOk = 0;
  int pubFail = 0;
  int? lastPubMs;
  double? avgPubMs;
  int? lastEoseMs;
  int fastFails = 0;
  int? lastEventAt;
  int? lastEoseAt;

  static const slowMs = 2500;

  RelayState get state {
    if (flaky) return RelayState.degraded;
    if (!connected) {
      return pubOk == 0 && pubFail == 0 && lastEoseAt == null
          ? RelayState.unknown
          : RelayState.down;
    }
    final avg = avgPubMs ?? lastEoseMs?.toDouble();
    if (avg != null && avg > slowMs && pubOk >= 2) {
      return RelayState.degraded;
    }
    return RelayState.healthy;
  }

  double? get avgMs => avgPubMs ?? lastEoseMs?.toDouble();

  void notePublishOk(int ms) {
    pubOk++;
    lastPubMs = ms;
    avgPubMs = avgPubMs == null ? ms.toDouble() : (avgPubMs! + ms) / 2;
    connected = true;
    fastFails = 0;
    flaky = false;
  }

  void notePublishFail() {
    pubFail++;
  }

  /// Subscription died within the fast-failure window repeatedly:
  /// the relay accepts then drops (PWA noteRelaySubFailed).
  void noteSubFailed({required bool fast}) {
    connected = false;
    if (fast) {
      fastFails++;
      if (fastFails >= 3) flaky = true;
    }
  }

  void noteLive() {
    connected = true;
    fastFails = 0;
  }
}

/// Best-scored first: healthy, unknown, degraded, down; faster
/// average ACK first within a tier (no data last). PWA
/// nostrRelayOrder.
List<String> relayOrder(List<String> urls, Map<String, RelayScore> scores) {
  int rank(RelayState s) => switch (s) {
    RelayState.healthy => 0,
    RelayState.unknown => 1,
    RelayState.degraded => 2,
    RelayState.down => 3,
  };
  final out = [...urls];
  out.sort((a, b) {
    final sa = scores[a] ?? RelayScore();
    final sb = scores[b] ?? RelayScore();
    final r = rank(sa.state).compareTo(rank(sb.state));
    if (r != 0) return r;
    return (sa.avgMs ?? 1e9).compareTo(sb.avgMs ?? 1e9);
  });
  return out;
}

/// Retry pacing: healthy relays retry at the 5s base; degraded
/// back off exponentially to a 60s cap (PWA nostrPublishBackoffMs).
int relayRetryDelayMs(RelayScore? score, int attempts) {
  const base = 5000;
  const cap = 60000;
  final degraded =
      score != null && (score.flaky || score.state == RelayState.degraded);
  if (!degraded) return base;
  var d = base << attempts.clamp(0, 4);
  if (d > cap) d = cap;
  return d;
}
