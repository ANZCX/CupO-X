import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../models/playback_models.dart';
import '../storage/storage_service.dart';

typedef _History = ({List<WatchHistoryItem> items, Map<String, int> deleted});

class _Peer {
  _Peer(this.endpoint);
  final Uri endpoint;
  String deviceName = '';
  int updatedAt = 0, lastSeenMs = 0, synced = -1;
  Future<bool>? pending;
}

class LanHistorySync extends ChangeNotifier {
  LanHistorySync(this.storage, {this.discoveryPort = 45821, this.broadcast = true});

  final StorageService storage;
  final int discoveryPort;
  final bool broadcast;
  static const _timeout = Duration(seconds: 4);
  static const _limit = 1024 * 1024;
  final _peers = <String, _Peer>{};
  HttpServer? _server;
  HttpClient? _client;
  RawDatagramSocket? _udp;
  Timer? _pulse, _debounce;
  String _id = '';
  int _version = 0;
  bool _disposed = false;

  int get onlinePeerCount => _peers.length;
  bool get isRunning => _server != null;
  bool get isSyncing => _peers.values.any((p) => p.pending != null);
  DateTime? lastSyncAt;
  int get httpPort => _server?.port ?? 0;
  int get udpPort => _udp?.port ?? 0;
  int get _now => DateTime.now().millisecondsSinceEpoch;

  Future<void> setEnabled(bool value) async {
    await storage.setLanHistorySyncEnabled(value);
    await (value ? start() : stop());
  }

  static void _networkError(Object error) {
    debugPrint('[LanHistorySync] network stream error: ${error.runtimeType}');
  }

  @visibleForTesting
  static void debugNetworkError(Object error) => _networkError(error);

  Future<void> start() async {
    if (_disposed || _client != null || !storage.lanHistorySyncEnabled) return;
    final HttpClient client;
    try {
      client = HttpClient()
        ..connectionTimeout = _timeout
        ..findProxy = (_) => 'DIRECT';
    } catch (error) {
      _networkError(error);
      return;
    }
    _client = client;
    try {
      final id = await storage.getOrCreateLanSyncDeviceId();
      if (_client != client) return;
      _id = id;
      final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      if (_client != client) {
        await server.close(force: true);
        return;
      }
      _server = server..idleTimeout = _timeout;
      server.listen((r) => _serve(r, client), onError: _networkError);
    } catch (error) {
      _networkError(error);
      if (_client == client) await stop();
      return;
    }
    storage.localWatchHistoryRevision.addListener(_changed);
    _version = _now;
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
      );
      if (_client != client) {
        socket.close();
        return;
      }
      _udp = socket;
      socket.broadcastEnabled = broadcast;
      socket.listen((event) {
        if (event != RawSocketEvent.read || _udp != socket) return;
        try {
          Datagram? packet;
          while ((packet = socket.receive()) != null) {
            _discover(packet!);
          }
        } catch (error) {
          _networkError(error);
        }
      }, onError: _networkError);
    } catch (error) {
      _networkError(error);
      // HTTP direct sync remains usable when the OS denies UDP broadcast.
      if (_client != client) return;
      _udp?.close();
      _udp = null;
    }
    if (_client != client) return;
    _pulse = Timer.periodic(const Duration(seconds: 30), (_) => _announce());
    _announce();
    notifyListeners();
  }

  Future<void> stop() async {
    storage.localWatchHistoryRevision.removeListener(_changed);
    _pulse?.cancel();
    _debounce?.cancel();
    _pulse = _debounce = null;
    _peers.clear();
    _udp?.close();
    _udp = null;
    _client?.close(force: true);
    _client = null;
    final server = _server;
    _server = null;
    final closed = server?.close(force: true);
    if (!_disposed) notifyListeners();
    await closed;
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(stop());
    super.dispose();
  }

  void _changed() {
    _advanceVersion();
    _debounce?.cancel();
    _debounce = Timer(const Duration(seconds: 2), syncNow);
  }

  Map<String, Object> get announcement => {
    'protocol': 'cupox_lan_sync',
    'v': 1,
    'deviceId': _id,
    'deviceName': 'CupO-X',
    'httpPort': httpPort,
    'updatedAt': _version,
  };

  void _announce() {
    final count = _peers.length;
    final cutoff = _now - 180000;
    _peers.removeWhere((_, p) => p.lastSeenMs < cutoff);
    if (count != _peers.length) notifyListeners();
    if (!broadcast || discoveryPort == 0) return;
    try {
      _udp?.send(
        utf8.encode(jsonEncode(announcement)),
        InternetAddress('255.255.255.255'),
        discoveryPort,
      );
    } catch (error) {
      _networkError(error);
    }
  }

  static bool _local(InternetAddress ip) {
    final b = ip.rawAddress;
    return ip.isLoopback ||
        ip.isLinkLocal ||
        b[0] == 10 ||
        (b[0] == 192 && b[1] == 168) ||
        (b[0] == 172 && b[1] >= 16 && b[1] <= 31);
  }

  void _discover(Datagram packet) {
    if (!_local(packet.address) || packet.data.length > 1024) return;
    try {
      if (jsonDecode(utf8.decode(packet.data))
          case {
            'protocol': 'cupox_lan_sync',
            'v': 1,
            'deviceId': String id,
            'deviceName': String name,
            'httpPort': int port,
            'updatedAt': int time,
          }
          when id != _id && id.isNotEmpty && port > 0 && port <= 65535) {
        final peer = _register(id, packet.address, port);
        peer.deviceName = name;
        peer.updatedAt = time;
        if (time > peer.synced) unawaited(_sync(peer));
      }
    } on FormatException {
      return;
    }
  }

  _Peer _register(String id, InternetAddress address, int port) {
    final uri = Uri(scheme: 'http', host: address.address, port: port);
    var peer = _peers[id];
    if (peer == null || peer.endpoint != uri) {
      _peers[id] = peer = _Peer(uri);
      notifyListeners();
    }
    return peer..lastSeenMs = _now;
  }

  @visibleForTesting
  Future<bool> syncWithPeer(InternetAddress address, int port) =>
      _sync(_register('${address.address}:$port', address, port));

  Future<int> syncNow() async {
    if (!isRunning) return 0;
    _announce();
    final results = await Future.wait(_peers.values.map(_sync));
    return results.where((ok) => ok).length;
  }

  Future<bool> _sync(_Peer peer) {
    final client = _client;
    if (client == null) return Future.value(false);
    if (peer.pending != null) return peer.pending!;
    final version = peer.updatedAt;
    peer.pending = _exchange(client, peer, version).whenComplete(() {
      peer.pending = null;
      if (_client == client) notifyListeners();
    });
    notifyListeners();
    return peer.pending!;
  }

  Future<bool> _exchange(HttpClient client, _Peer peer, int version) async {
    HttpClientRequest? request;
    try {
      request = await client.getUrl(peer.endpoint.resolve('/sync/history'));
      request.followRedirects = false;
      final response = await request.close().timeout(_timeout);
      if (response.statusCode != 200) {
        await response.drain<void>().timeout(_timeout);
        return false;
      }
      final remote = await _read(response);
      if (_client != client) return false;
      await _merge(remote);
      if (_client != client) return false;
      final delta = _payload(remote);
      if (delta != null) {
        request = await client.postUrl(peer.endpoint.resolve('/sync/merge'));
        request.followRedirects = false;
        request.headers.contentType = ContentType.json;
        request.add(delta);
        final reply = await request.close().timeout(_timeout);
        await reply.drain<void>().timeout(_timeout);
        if (reply.statusCode != 200) return false;
      }
      if (_client != client) return false;
      peer.synced = version;
      lastSyncAt = DateTime.now();
      return true;
    } on IOException {
      return false;
    } on TimeoutException {
      request?.abort();
      return false;
    } on FormatException {
      return false;
    }
  }

  void _advanceVersion() {
    final now = _now;
    _version = now > _version ? now : _version + 1;
  }

  Future<bool> _merge(_History data) async {
    final changed = await storage.mergeWatchHistory(data.items, remoteTombstones: data.deleted);
    // Relay a real change on the next heartbeat without scheduling an echo.
    if (changed) _advanceVersion();
    return changed;
  }

  List<int>? _payload([_History? remote]) {
    final known = {
      for (final item in remote?.items ?? const <WatchHistoryItem>[]) item.vodKey: item,
    };
    final subscription = storage.subscriptionUrl;
    final history = <Map<String, dynamic>>[];
    for (final item in storage.getWatchHistory()) {
      final row = item.forLan(subscription)?.toJson();
      if (row != null && !mapEquals(row, known[item.vodKey]?.toJson())) history.add(row);
    }
    final tombstones = storage.getWatchHistoryTombstones()
      ..removeWhere(
        (key, time) =>
            key.isEmpty ||
            (subscription.isNotEmpty && key.endsWith('::$subscription')) ||
            (remote?.deleted[key] ?? 0) >= time,
      );
    if (remote != null && history.isEmpty && tombstones.isEmpty) return null;
    return utf8.encode(jsonEncode({'history': history, 'tombstones': tombstones}));
  }

  Future<_History> _read(Stream<List<int>> stream) async {
    final bytes = BytesBuilder(copy: false);
    var oversized = false;
    await for (final chunk in stream.timeout(_timeout)) {
      if (oversized) continue;
      if (bytes.length + chunk.length > _limit) {
        if (stream is! HttpRequest) throw const _TooLarge();
        // Drain the chunk terminator without buffering more bytes. Cancelling
        // the request here can reset the TCP connection before 413 arrives.
        oversized = true;
      } else {
        bytes.add(chunk);
      }
    }
    if (oversized) throw const _TooLarge();
    final data = jsonDecode(utf8.decode(bytes.takeBytes()));
    if (data case {'history': List list, 'tombstones': Map<String, dynamic> map}) {
      final items = <WatchHistoryItem>[];
      for (final row in list) {
        if (row is! Map<String, dynamic>) throw const FormatException();
        items.add(WatchHistoryItem.fromLan(row));
      }
      if (map.entries.any((e) => e.key.isEmpty || e.value is! int || e.value < 0)) {
        throw const FormatException();
      }
      return (items: items, deleted: map.cast<String, int>());
    }
    throw const FormatException();
  }

  Future<void> _serve(HttpRequest request, HttpClient client) async {
    final out = request.response
      ..persistentConnection = false
      ..deadline = _timeout;
    try {
      final address = request.connectionInfo?.remoteAddress;
      if (address == null || !_local(address) || request.headers['origin'] != null) {
        out.statusCode = 403;
      } else if (request.method == 'GET' && request.uri.path == '/sync/history') {
        out.headers.contentType = ContentType.json;
        out.add(_payload()!);
      } else if (request.method == 'POST' && request.uri.path == '/sync/merge') {
        if (request.contentLength > _limit) throw const _TooLarge();
        final remote = await _read(request);
        if (_client != client) return;
        final changed = await _merge(remote);
        out.headers.contentType = ContentType.json;
        out.write(
          jsonEncode({
            'changed': changed,
            'historyCount': storage.getWatchHistory().length,
            'updatedAt': _version,
          }),
        );
      } else {
        out.statusCode = 404;
      }
    } on _TooLarge {
      out.statusCode = 413;
    } on FormatException {
      out.statusCode = 400;
    } on TimeoutException {
      out.statusCode = 408;
    } on IOException {
      return;
    } finally {
      try {
        await out.close();
      } on IOException {
        // Peer disconnected or the response deadline elapsed.
      }
    }
  }
}

class _TooLarge extends FormatException {
  const _TooLarge();
}
