import 'dart:io';

/// Optional HTTP proxy for restricted networks (Phase 7).
/// Applies to Dart HTTP/WebSocket traffic (server API, media,
/// Nostr relays) via [HttpOverrides]. Raw MQTT sockets cannot
/// use an HTTP proxy and remain a direct fallback — the UI
/// says exactly that, never claims full tunnelling.
class ProxyConfig {
  const ProxyConfig({this.enabled = false, this.host = '', this.port = 0});
  final bool enabled;
  final String host;
  final int port;

  bool get valid =>
      host.trim().isNotEmpty &&
      !host.contains(RegExp(r'[\s/@:]')) &&
      port >= 1 &&
      port <= 65535;
  bool get active => enabled && valid;
  String get findProxy => active ? 'PROXY ${host.trim()}:$port' : 'DIRECT';

  static String? validate(String host, String portText) {
    final h = host.trim();
    if (h.isEmpty) return 'Enter the proxy host.';
    if (h.contains(RegExp(r'[\s/@:]'))) {
      return 'Host only — no scheme, user, port or path.';
    }
    final port = int.tryParse(portText.trim());
    if (port == null || port < 1 || port > 65535) {
      return 'Port must be 1–65535.';
    }
    return null;
  }
}

class _ProxyOverrides extends HttpOverrides {
  _ProxyOverrides(this.config);
  final ProxyConfig config;
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..findProxy = (_) => config.findProxy;
}

/// Install/replace the global override. Existing long-lived
/// clients keep their old route until reconnect; new requests
/// and relay reconnects use the new setting.
void installProxy(ProxyConfig config) {
  HttpOverrides.global = config.active ? _ProxyOverrides(config) : null;
}
