import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// A faster way to the same server (16 Dec), the Mac app's FastRoute.swift. A hosted server's permanent address can go
/// the long way round (the provider's proxy abroad: 425 ms a request from India), while its Cloudflare quick tunnel is
/// near (80 ms, and it compresses replies) but changes its name at every restart. So the permanent address says what
/// the tunnel is called now (`GET /fast-address`), and requests go there. Only the transport: what Settings shows, what
/// a share link says and what is saved stay the permanent address. A server with no `/fast-address` is used as before.
///
/// Trust: the answer comes over TLS from the server that already receives your session token, only a
/// `*.trycloudflare.com` address is accepted, and it is never written to disk. Passwords keep to the permanent address.
class FastRoute {
  /// [fetch]: a GET that gives up after a few seconds.
  FastRoute(this.fetch);
  final Future<http.Response> Function(Uri) fetch;

  /// How long "this server has none" (or did not answer) stands before it is asked again.
  static const askAgainAfter = Duration(minutes: 10);

  Uri? _base; // the server the rest of this belongs to
  Uri? _fast;
  Future<void>? _asking;
  DateTime? _askedAt;

  /// The faster address for [base], if it is known by now. It never waits: the first requests after launch go by the
  /// permanent address, no slower than before, while this is asked for (1.4 to 2.2 s from India, 16 Dec).
  Uri? current(Uri base) {
    if (!eligible(base)) return null;
    if (base != _base) {
      _base = base;
      _fast = null;
      _asking = null;
      _askedAt = null;
    }
    final last = _askedAt;
    if (_fast == null && _asking == null && (last == null || DateTime.now().difference(last) >= askAgainAfter)) {
      _askedAt = DateTime.now();
      _asking = _ask(base).then((answer) {
        if (base != _base) return; // the server was changed while it was being asked
        _fast = answer;
        _asking = null;
      });
    }
    return _fast;
  }

  /// Tests: what has been asked for has been answered.
  Future<void> settled() => _asking ?? Future.value();

  /// [address] stopped working: ask again at the next request.
  void drop(Uri address) {
    if (_fast == address) {
      _fast = null;
      _askedAt = null;
    }
  }

  Future<Uri?> _ask(Uri base) async {
    try {
      final r = await fetch(base.replace(pathSegments: [...base.pathSegments.where((s) => s.isNotEmpty), 'fast-address']));
      if (r.statusCode != 200) return null;
      final address = accept(r.body);
      if (address == null) return null;
      // it must answer from here: a network can block the tunnel's domain, and an old name answers nothing
      final health = await fetch(address.replace(path: '/health'));
      return health.statusCode == 200 ? address : null;
    } catch (_) {
      return null;
    }
  }

  /// A hosted server over https. Not this computer or the local network (nothing is nearer), and not a tunnel itself.
  static bool eligible(Uri base) {
    final host = base.host.toLowerCase();
    if (base.scheme != 'https' || host.isEmpty) return false;
    final local = host == 'localhost' || host.endsWith('.local') || host.contains(':') || RegExp(r'^(\d{1,3}\.){3}\d{1,3}$').hasMatch(host);
    return !local && !host.endsWith('.trycloudflare.com');
  }

  /// `{"url": "https://<name>.trycloudflare.com"}`, and nothing but that shape of address.
  static Uri? accept(String body) {
    try {
      final text = (jsonDecode(body) as Map)['url'] as String;
      final u = Uri.parse(text);
      final plain = u.scheme == 'https' && RegExp(r'^[a-z0-9-]+\.trycloudflare\.com$').hasMatch(u.host) &&
          u.userInfo.isEmpty && !u.hasPort && !u.hasQuery && !u.hasFragment && (u.path.isEmpty || u.path == '/');
      return plain ? Uri.parse('https://${u.host}') : null;
    } catch (_) {
      return null;
    }
  }

  /// [url] (on [base]) as the same request on [fast]; null for an address that is not on [base].
  static Uri? swap(Uri url, Uri base, Uri fast) {
    if (url.scheme != base.scheme || url.host.toLowerCase() != base.host.toLowerCase() || url.port != base.port) return null;
    // the tunnel serves the server's root: a path the permanent address adds in front is not part of it
    final prefix = base.path.replaceAll(RegExp(r'/+$'), '');
    if (prefix.isNotEmpty && !url.path.startsWith('$prefix/')) return null;
    return Uri.parse('${fast.scheme}://${fast.host}${url.path.substring(prefix.length)}${url.hasQuery ? '?${url.query}' : ''}');
  }
}

/// The app's HTTP client: a request to the server goes by the faster address when there is one, and by the permanent one
/// when that fails.
class RoutedClient extends http.BaseClient {
  RoutedClient(this.inner, this.base) : route = FastRoute((u) => inner.get(u).timeout(const Duration(milliseconds: 2500)));

  final http.Client inner;
  final String Function() base;
  final FastRoute route;

  /// How long the near road may take to start answering before it is given up (under Api's own 20 s).
  static const patience = Duration(seconds: 15);

  static const _passwords = {'signin', 'signup', 'recover', 'recovery-codes'};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final home = Uri.tryParse(base());
    if (request is! http.Request || home == null || FastRoute.swap(request.url, home, home) == null) return inner.send(request);
    final segments = request.url.pathSegments;
    if (request.method == 'POST' && segments.length >= 2 && segments[segments.length - 2] == 'auth' && _passwords.contains(segments.last)) {
      return inner.send(request);
    }
    final fast = route.current(home);
    final quick = fast == null ? null : FastRoute.swap(request.url, home, fast);
    if (quick == null) return inner.send(request);
    final again = _copy(request, request.url); // made first: a request can be sent once
    final reads = request.method == 'GET' || request.method == 'HEAD';
    try {
      final r = await inner.send(_copy(request, quick)).timeout(patience);
      // Cloudflare answering for a tunnel that is not there: the request never reached the server. Not 502, which the
      // server itself sends when a source fails
      if (!const [521, 522, 523, 530].contains(r.statusCode)) return r;
      route.drop(fast!);
      unawaited(r.stream.drain<void>().catchError((_) {}));
    } on TimeoutException {
      route.drop(fast!);
      rethrow;
    } catch (e) {
      route.drop(fast!);
      // a write goes again only when it never left this device
      final neverLeft = ['Failed host lookup', 'Connection refused', 'HandshakeException'].any('$e'.contains);
      if (!reads && !neverLeft) rethrow;
    }
    return inner.send(again);
  }

  static http.Request _copy(http.Request r, Uri url) => http.Request(r.method, url)
    ..headers.addAll(r.headers)
    ..followRedirects = r.followRedirects
    ..maxRedirects = r.maxRedirects
    ..persistentConnection = r.persistentConnection
    ..bodyBytes = r.bodyBytes;

  @override
  void close() => inner.close();
}
