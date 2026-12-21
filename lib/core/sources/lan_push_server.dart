import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../utils/crash_blackbox.dart';
import '../utils/http_client.dart' as cupo_http;
import 'source_manager.dart';
import 'subscription_loader.dart';

/// Supported configuration payload types pushed from a phone browser over LAN.
enum LanPushType {
  subscriptionUrl,
  subscriptionJson,
  liveUrl,
  liveText,
  quarkCookie,
  ucCookie,
  baiduCookie,
  tmdbToken;

  String get wireName => switch (this) {
        LanPushType.subscriptionUrl => 'subscription_url',
        LanPushType.subscriptionJson => 'subscription_json',
        LanPushType.liveUrl => 'live_url',
        LanPushType.liveText => 'live_text',
        LanPushType.quarkCookie => 'quark_cookie',
        LanPushType.ucCookie => 'uc_cookie',
        LanPushType.baiduCookie => 'baidu_cookie',
        LanPushType.tmdbToken => 'tmdb_token',
      };

  static LanPushType? parse(String? raw) {
    final normalized = (raw ?? '').trim().toLowerCase();
    return switch (normalized) {
      'subscription_url' || 'url' || 'sub_url' => LanPushType.subscriptionUrl,
      'subscription_json' || 'json' || 'sub_json' =>
        LanPushType.subscriptionJson,
      'live_url' => LanPushType.liveUrl,
      'live_text' || 'live_m3u' || 'live_txt' => LanPushType.liveText,
      'quark_cookie' || 'quark' => LanPushType.quarkCookie,
      'uc_cookie' || 'uc' => LanPushType.ucCookie,
      'baidu_cookie' || 'baidu' => LanPushType.baiduCookie,
      'tmdb_token' || 'tmdb' => LanPushType.tmdbToken,
      _ => null,
    };
  }
}

class LanPushPayload {
  const LanPushPayload({
    required this.type,
    required this.value,
    this.fileName = '',
    this.name = '',
  });

  final LanPushType type;
  final String value;
  final String fileName;
  final String name;
}

class LanPushResult {
  const LanPushResult({
    required this.ok,
    required this.message,
    this.siteCount = 0,
    this.liveCount = 0,
    this.importedName = '',
    this.groupCount = 0,
    this.channelCount = 0,
    this.statusCode,
  });

  final bool ok;
  final String message;
  final int siteCount;
  final int liveCount;
  final String importedName;
  final int groupCount;
  final int channelCount;
  final int? statusCode;
}

typedef LanPushHandler = Future<LanPushResult> Function(LanPushPayload payload);

/// Ephemeral pure-Dart `dart:io` LAN push server for zero-typing TV / desktop
/// configuration via phone QR scan.
///
/// Listens on `0.0.0.0:9988` (falling back to an ephemeral port if occupied)
/// ONLY while the QR modal is open, and strictly closes its socket on [stop].
class LanPushServer {
  LanPushServer({
    required this.onPush,
    this.crashReportProvider,
    this.preferredPort = defaultPort,
    this.maxBodyBytes = defaultMaxBodyBytes,
  });

  static const int defaultPort = 9988;
  static const int defaultMaxBodyBytes = 8 * 1024 * 1024; // 8 MB cap (headroom for 5 MB M3U + JSON escaping)
  static const String tokenHeaderName = 'x-cupo-token';
  static const String tokenQueryParam = 'token';
  static const int _pairTokenRandomBytes = 24;

  final LanPushHandler onPush;
  final Future<String> Function()? crashReportProvider;
  final int preferredPort;
  final int maxBodyBytes;

  HttpServer? _server;
  String? _lanIp;
  String? _pairToken;

  bool get isRunning => _server != null;
  int? get port => _server?.port;
  String? get lanIp => _lanIp;
  String? get pairToken => _pairToken;
  String? get pushUrl => _url('/');
  String? get crashUrl => _url('/crash');

  String? _url(String path) {
    final ip = _lanIp;
    final p = _server?.port;
    final token = _pairToken;
    if (ip == null || p == null || token == null || token.isEmpty) return null;
    return 'http://$ip:$p$path?$tokenQueryParam=$token';
  }

  /// Generates a high-entropy 192-bit URL-safe pairing token using [Random.secure].
  static String _generatePairToken() {
    final rng = Random.secure();
    final bytes = List<int>.generate(
      _pairTokenRandomBytes,
      (_) => rng.nextInt(256),
    );
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  /// Constant-time string comparison over UTF-8 bytes to prevent timing leaks.
  static bool constantTimeEquals(String a, String b) {
    final aBytes = utf8.encode(a);
    final bBytes = utf8.encode(b);
    final maxLen =
        aBytes.length > bBytes.length ? aBytes.length : bBytes.length;
    var diff = aBytes.length ^ bBytes.length;
    for (var i = 0; i < maxLen; i++) {
      final x = i < aBytes.length ? aBytes[i] : 0;
      final y = i < bBytes.length ? bBytes[i] : 0;
      diff |= x ^ y;
    }
    return diff == 0 && aBytes.isNotEmpty;
  }

  /// Returns the scannable URL for the active page.
  Future<String> start({int? portOverride}) async {
    if (_server != null) return crashReportProvider == null ? pushUrl! : crashUrl!;

    final ip = await detectLocalLanIpv4();
    final targetPort = portOverride ?? preferredPort;
    HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.anyIPv4, targetPort);
    } on SocketException {
      server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    }

    _server = server;
    _pairToken = _generatePairToken();
    _lanIp = ip;

    server.listen(
      (request) {
        unawaited(_handleRequest(request));
      },
      onError: (_) {
        // Ignore transient LAN client socket errors.
      },
    );

    return crashReportProvider == null ? pushUrl! : crashUrl!;
  }

  /// Strictly closes the listening socket, revokes the pairing token, and
  /// releases the port immediately.
  Future<void> stop() async {
    final server = _server;
    _server = null;
    _lanIp = null;
    _pairToken = null;
    if (server != null) {
      try {
        await server.close(force: true);
      } catch (_) {
        // Ignore shutdown races.
      }
    }
  }

  /// Applies a [LanPushPayload] directly against [SourceManager] and returns a
  /// clear Chinese result suitable for both the TV/desktop UI and phone browser.
  static Future<LanPushResult> applyPayloadToSourceManager(
    SourceManager manager,
    LanPushPayload payload,
  ) async {
    final value = payload.value.trim();
    if (value.isEmpty) {
      return const LanPushResult(
        ok: false,
        message: '推送内容不能为空',
        statusCode: HttpStatus.badRequest,
      );
    }

    switch (payload.type) {
      case LanPushType.subscriptionUrl:
        final uri = Uri.tryParse(value);
        if (uri == null ||
            (uri.scheme != 'http' && uri.scheme != 'https') ||
            uri.host.isEmpty) {
          return const LanPushResult(
            ok: false,
            message: '订阅链接必须是有效的 http:// 或 https:// 地址',
            statusCode: HttpStatus.badRequest,
          );
        }
        try {
          final res = await manager.importSubscription(value);
          final multi = res.multiRepo;
          if (res.sites.isEmpty && res.lives.isEmpty) {
            if (multi != null && multi.isMultiRepo) {
              final hint = res.isAndroidJarOnly
                  ? SubscriptionLoader.kAndroidJarOnlyMessage
                  : '默认线路暂不可用，可在设置页或顶栏点击「换仓」切换其他线路';
              return LanPushResult(
                ok: true,
                message: '已保存多仓订阅，未启用新站（共 ${multi.totalOptionCount} 条线路），$hint',
              );
            }
            return LanPushResult(
              ok: false,
              message: res.isAndroidJarOnly
                  ? SubscriptionLoader.kAndroidJarOnlyMessage
                  : '订阅解析完成，但未发现可用的跨平台站源或直播源',
              statusCode: HttpStatus.badRequest,
            );
          }
          final msg = (multi != null && multi.isMultiRepo)
              ? '已导入多仓「${multi.displayLabel}」（共 ${multi.totalOptionCount} 条线路），${res.loadSummary}'
              : '已导入 ${res.loadSummary}';
          return LanPushResult(
            ok: true,
            message: msg,
            siteCount: res.sites.length,
            liveCount: res.lives.length,
          );
        } catch (e) {
          return LanPushResult(
            ok: false,
            message:
                '在线订阅拉取或解析失败：${cupo_http.HttpClient.redactCredentialsInText('$e')}',
            statusCode: HttpStatus.badRequest,
          );
        }

      case LanPushType.subscriptionJson:
        try {
          final res = await manager.importSubscriptionText(value);
          final multi = res.multiRepo;
          if (res.sites.isEmpty && res.lives.isEmpty) {
            if (multi != null && multi.isMultiRepo) {
              final hint = res.isAndroidJarOnly
                  ? SubscriptionLoader.kAndroidJarOnlyMessage
                  : '默认线路暂不可用，可在设置页或顶栏点击「换仓」切换其他线路';
              return LanPushResult(
                ok: true,
                message: '已保存多仓订阅，未启用新站（共 ${multi.totalOptionCount} 条线路），$hint',
              );
            }
            return LanPushResult(
              ok: false,
              message: res.isAndroidJarOnly
                  ? SubscriptionLoader.kAndroidJarOnlyMessage
                  : 'JSON 内容中未找到有效的站源或直播源',
              statusCode: HttpStatus.badRequest,
            );
          }
          final msg = (multi != null && multi.isMultiRepo)
              ? '已导入多仓「${multi.displayLabel}」（共 ${multi.totalOptionCount} 条线路），${res.loadSummary}'
              : '已导入 ${res.loadSummary}';
          return LanPushResult(
            ok: true,
            message: msg,
            siteCount: res.sites.length,
            liveCount: res.lives.length,
          );
        } catch (e) {
          return LanPushResult(
            ok: false,
            message: 'JSON 解析失败，请检查格式是否正确：$e',
            statusCode: HttpStatus.badRequest,
          );
        }

      case LanPushType.liveUrl:
        try {
          final hintName = payload.name.trim().isNotEmpty
              ? payload.name.trim()
              : _nameFromFileName(payload.fileName);
          final res = await manager.importLivePlaylistUrl(
            value,
            name: hintName,
          );
          return LanPushResult(
            ok: true,
            message:
                '已导入直播源「${res.source.name}」（共 ${res.groups.length} 个分组、${res.channelCount} 个频道）',
            liveCount: manager.liveSources.length,
            importedName: res.source.name,
            groupCount: res.groups.length,
            channelCount: res.channelCount,
          );
        } on FormatException catch (e) {
          return LanPushResult(
            ok: false,
            message: e.message,
            statusCode: HttpStatus.badRequest,
          );
        } catch (e) {
          return LanPushResult(
            ok: false,
            message: '直播源链接拉取或解析失败：$e',
            statusCode: HttpStatus.badRequest,
          );
        }

      case LanPushType.liveText:
        try {
          final hintName = payload.name.trim().isNotEmpty
              ? payload.name.trim()
              : _nameFromFileName(payload.fileName);
          final res = await manager.importLivePlaylistText(
            value,
            name: hintName,
          );
          return LanPushResult(
            ok: true,
            message:
                '已导入直播源「${res.source.name}」（共 ${res.groups.length} 个分组、${res.channelCount} 个频道）',
            liveCount: manager.liveSources.length,
            importedName: res.source.name,
            groupCount: res.groups.length,
            channelCount: res.channelCount,
          );
        } on FormatException catch (e) {
          return LanPushResult(
            ok: false,
            message: e.message,
            statusCode: HttpStatus.badRequest,
          );
        } catch (e) {
          return LanPushResult(
            ok: false,
            message: '直播源文本解析失败：$e',
            statusCode: HttpStatus.badRequest,
          );
        }

      case LanPushType.quarkCookie:
        await manager.storage.setQuarkCookie(value);
        return const LanPushResult(
          ok: true,
          message: '夸克网盘 Cookie 已同步保存',
        );

      case LanPushType.ucCookie:
        await manager.storage.setUcCookie(value);
        return const LanPushResult(
          ok: true,
          message: 'UC 网盘 Cookie 已同步保存',
        );

      case LanPushType.baiduCookie:
        await manager.storage.setBaiduCookie(value);
        return const LanPushResult(
          ok: true,
          message: '百度网盘 Cookie 已同步保存',
        );

      case LanPushType.tmdbToken:
        await manager.storage.setTmdbToken(value);
        return const LanPushResult(
          ok: true,
          message: 'TMDB Token 已同步保存',
        );
    }
  }

  /// Probes local network interfaces and selects the best private LAN IPv4
  /// address (`192.168.*` > `10.*` > `172.16-31.*`), skipping loopback,
  /// link-local (`169.254.*`), and deprioritizing virtual/TUN adapters.
  static Future<String> detectLocalLanIpv4() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
        includeLinkLocal: false,
      );
      return selectBestLanIpv4(
        interfaces
            .expand(
              (iface) => iface.addresses.map(
                (addr) => (interfaceName: iface.name, address: addr.address),
              ),
            )
            .toList(),
      );
    } catch (_) {
      return '127.0.0.1';
    }
  }

  /// Pure selector exposed for deterministic testing of IPv4 ranking rules.
  static String selectBestLanIpv4(
    List<({String interfaceName, String address})> candidates,
  ) {
    String? bestIp;
    var bestScore = -1;

    for (final item in candidates) {
      final ip = item.address.trim();
      if (ip.isEmpty || ip.startsWith('127.') || ip.startsWith('169.254.')) {
        continue;
      }
      final score = _scoreLanCandidate(item.interfaceName, ip);
      if (score > bestScore) {
        bestScore = score;
        bestIp = ip;
      }
    }

    return bestIp ?? '127.0.0.1';
  }

  static int _scoreLanCandidate(String ifaceName, String ip) {
    final lowerName = ifaceName.toLowerCase();
    final isVirtual = lowerName.startsWith('utun') ||
        lowerName.startsWith('tun') ||
        lowerName.startsWith('tap') ||
        lowerName.startsWith('docker') ||
        lowerName.startsWith('vmnet') ||
        lowerName.startsWith('bridge') ||
        lowerName.startsWith('awdl') ||
        lowerName.startsWith('llw') ||
        lowerName.startsWith('pdp_ip');

    int base;
    if (ip.startsWith('192.168.')) {
      base = 300;
    } else if (ip.startsWith('10.')) {
      base = 240;
    } else if (_isPrivate172(ip)) {
      base = 200;
    } else if (ip.startsWith('198.18.') || ip.startsWith('198.19.')) {
      // Proxy TUN fake-IP range
      base = 20;
    } else {
      base = 100;
    }

    if (isVirtual) {
      base -= 120;
    } else if (lowerName == 'en0' ||
        lowerName == 'wlan0' ||
        lowerName == 'eth0') {
      base += 20;
    }
    return base;
  }

  static bool _isPrivate172(String ip) {
    if (!ip.startsWith('172.')) return false;
    final parts = ip.split('.');
    if (parts.length != 4) return false;
    final second = int.tryParse(parts[1]) ?? -1;
    return second >= 16 && second <= 31;
  }

  // ---------------------------------------------------------------------------
  // HTTP Handling
  // ---------------------------------------------------------------------------

  bool _verifyToken(String? candidate) {
    final expected = _pairToken;
    if (expected == null || expected.isEmpty) return false;
    final trimmed = (candidate ?? '').trim();
    if (trimmed.isEmpty) return false;
    return constantTimeEquals(expected, trimmed);
  }

  /// Extracts a pairing token from `X-CupO-Token` header or `?token=` query.
  String? _extractRequestToken(HttpRequest request) {
    final headerToken = request.headers.value(tokenHeaderName);
    if (headerToken != null && headerToken.trim().isNotEmpty) {
      return headerToken.trim();
    }
    final queryToken = request.uri.queryParameters[tokenQueryParam];
    if (queryToken != null && queryToken.trim().isNotEmpty) {
      return queryToken.trim();
    }
    return null;
  }

  /// Validates browser `Origin` (and `Referer` when `Origin` is absent) against
  /// the request's `Host` header to block cross-site CSRF from malicious tabs.
  bool _isAllowedOriginOrReferer(HttpRequest request) {
    final hostHeader = (request.headers.value(HttpHeaders.hostHeader) ?? '')
        .trim();
    final serverPort = _server?.port;
    final parsedHost = hostHeader.isNotEmpty
        ? Uri.tryParse('http://$hostHeader')
        : null;
    final expectedHost = parsedHost?.host.toLowerCase();
    final expectedPort = (parsedHost != null && parsedHost.hasPort)
        ? parsedHost.port
        : (serverPort ?? 80);

    bool matchesHost(Uri uri) {
      final scheme = uri.scheme.toLowerCase();
      if (scheme != 'http' && scheme != 'https') return false;
      if (uri.host.isEmpty) return false;
      final effectivePort = uri.hasPort
          ? uri.port
          : (scheme == 'https' ? 443 : 80);
      if (expectedHost != null && expectedHost.isNotEmpty) {
        return uri.host.toLowerCase() == expectedHost &&
            effectivePort == expectedPort;
      }
      return serverPort != null && effectivePort == serverPort;
    }

    final origin = request.headers.value('origin')?.trim();
    if (origin != null && origin.isNotEmpty) {
      if (origin.toLowerCase() == 'null') return false;
      final originUri = Uri.tryParse(origin);
      if (originUri == null) return false;
      return matchesHost(originUri);
    }

    final referer = request.headers.value(HttpHeaders.refererHeader)?.trim();
    if (referer != null && referer.isNotEmpty) {
      final refererUri = Uri.tryParse(referer);
      if (refererUri == null) return false;
      return matchesHost(refererUri);
    }

    return true;
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    response.headers.set('Cache-Control', 'no-store');
    response.headers.set('Referrer-Policy', 'no-referrer');
    response.headers.set('X-Frame-Options', 'DENY');
    response.headers.set('X-Content-Type-Options', 'nosniff');

    try {
      final path = request.uri.path;
      final method = request.method.toUpperCase();

      final provider = crashReportProvider;
      final pushPage = provider == null && (path == '/' || path == '/index.html');
      if (method == 'GET' && (path == '/crash' || pushPage)) {
        response.headers.contentType = ContentType.html;
        if (!_verifyToken(_extractRequestToken(request))) {
          response.statusCode = HttpStatus.forbidden;
          response.write(_forbiddenPageHtml);
        } else if (pushPage) {
          response.write(_renderPushWebHtml(_pairToken!));
        } else if (provider == null) {
          response.statusCode = HttpStatus.notFound;
        } else {
          response.write(_crashHtml(await provider()));
        }
        await response.close();
      } else if (provider == null && method == 'POST' && path == '/api/push') {
        await _handlePushApi(request);
      } else if (provider == null && method == 'POST' && path == '/api/push/live') {
        await _handleLivePushApi(request);
      } else {
        await _writeJson(response, HttpStatus.notFound, const {'ok': false, 'message': '接口不存在'});
      }
    } catch (_) {
      try {
        await _writeJson(
          response,
          HttpStatus.internalServerError,
          const {'ok': false, 'message': '本地推送服务处理异常'},
        );
      } catch (_) {
        // Ignore broken client socket.
      }
    }
  }

  Future<Map<dynamic, dynamic>?> _readJsonObjectBody(HttpRequest request) async {
    final response = request.response;

    if (request.contentLength > maxBodyBytes) {
      await _writeJson(
        response,
        HttpStatus.requestEntityTooLarge,
        const {'ok': false, 'message': '推送内容超过 8 MB 上限'},
      );
      return null;
    }

    final bytes = <int>[];
    await for (final chunk in request) {
      if (bytes.length + chunk.length > maxBodyBytes) {
        await _writeJson(
          response,
          HttpStatus.requestEntityTooLarge,
          const {'ok': false, 'message': '推送内容超过 8 MB 上限'},
        );
        return null;
      }
      bytes.addAll(chunk);
    }

    final String rawBody;
    try {
      rawBody = utf8.decode(bytes);
    } catch (_) {
      await _writeJson(
        response,
        HttpStatus.badRequest,
        const {'ok': false, 'message': '请求体不是有效的 UTF-8 文本'},
      );
      return null;
    }

    final dynamic decoded;
    try {
      decoded = jsonDecode(rawBody);
    } catch (_) {
      await _writeJson(
        response,
        HttpStatus.badRequest,
        const {'ok': false, 'message': '请求体不是合法的 JSON 格式'},
      );
      return null;
    }

    if (decoded is! Map) {
      await _writeJson(
        response,
        HttpStatus.badRequest,
        const {'ok': false, 'message': '请求体必须为 JSON 对象'},
      );
      return null;
    }

    return decoded;
  }

  Future<void> _dispatchPayload(
    HttpResponse response,
    LanPushPayload payload,
  ) async {
    final result = await onPush(payload);
    final status =
        result.statusCode ?? (result.ok ? HttpStatus.ok : HttpStatus.badRequest);
    await _writeJson(response, status, {
      'ok': result.ok,
      'message': result.message,
      'name': result.importedName,
      'siteCount': result.siteCount,
      'liveCount': result.liveCount,
      'groupCount': result.groupCount,
      'channelCount': result.channelCount,
    });
  }

  /// Verifies Origin/Referer CSRF protection and pairing token before parsing
  /// or applying any mutating API call. Rejects unauthorized requests with 403.
  Future<Map<dynamic, dynamic>?> _authorizeAndReadJsonBody(
    HttpRequest request,
  ) async {
    if (!_isAllowedOriginOrReferer(request)) {
      await _writeJson(
        request.response,
        HttpStatus.forbidden,
        const {
          'ok': false,
          'message': '拒绝跨站请求，请使用手机扫描屏幕二维码打开的页面推送',
        },
      );
      return null;
    }

    final preToken = _extractRequestToken(request);
    if (preToken != null) {
      if (!_verifyToken(preToken)) {
        await _writeJson(
          request.response,
          HttpStatus.forbidden,
          const {
            'ok': false,
            'message': '配对令牌无效或已过期，请重新扫描屏幕上的二维码',
          },
        );
        return null;
      }
      return _readJsonObjectBody(request);
    }

    // No header/query token: check body token without leaking 400 parse errors
    // to unauthenticated callers.
    if (request.contentLength > maxBodyBytes) {
      await _writeJson(
        request.response,
        HttpStatus.forbidden,
        const {
          'ok': false,
          'message': '缺少有效配对令牌，请重新扫描屏幕上的二维码',
        },
      );
      return null;
    }

    final bytes = <int>[];
    await for (final chunk in request) {
      if (bytes.length + chunk.length > maxBodyBytes) {
        await _writeJson(
          request.response,
          HttpStatus.forbidden,
          const {
            'ok': false,
            'message': '缺少有效配对令牌，请重新扫描屏幕上的二维码',
          },
        );
        return null;
      }
      bytes.addAll(chunk);
    }

    dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (_) {
      decoded = null;
    }

    final bodyToken =
        decoded is Map ? decoded[tokenQueryParam]?.toString().trim() : null;
    if (!_verifyToken(bodyToken)) {
      await _writeJson(
        request.response,
        HttpStatus.forbidden,
        const {
          'ok': false,
          'message': '缺少有效配对令牌，请重新扫描屏幕上的二维码',
        },
      );
      return null;
    }

    return decoded as Map<dynamic, dynamic>;
  }

  Future<void> _handlePushApi(HttpRequest request) async {
    final decoded = await _authorizeAndReadJsonBody(request);
    if (decoded == null) return;

    final payload = _extractPayload(decoded);
    if (payload == null) {
      await _writeJson(
        request.response,
        HttpStatus.badRequest,
        const {'ok': false, 'message': '缺少有效的推送类型 (type) 或内容 (value)'},
      );
      return;
    }

    await _dispatchPayload(request.response, payload);
  }

  Future<void> _handleLivePushApi(HttpRequest request) async {
    final decoded = await _authorizeAndReadJsonBody(request);
    if (decoded == null) return;

    final payload = _extractLivePayload(decoded);
    if (payload == null) {
      await _writeJson(
        request.response,
        HttpStatus.badRequest,
        const {'ok': false, 'message': '请提供有效的直播源链接 (url) 或 M3U / TXT 文本内容 (content)'},
      );
      return;
    }

    await _dispatchPayload(request.response, payload);
  }

  static String _nameFromFileName(String fileName) {
    final trimmed = fileName.trim();
    if (trimmed.isEmpty) return '';
    return trimmed
        .replaceFirst(RegExp(r'\.(m3u8?|txt|json)$', caseSensitive: false), '')
        .trim();
  }

  static LanPushPayload? _extractLivePayload(Map<dynamic, dynamic> body) {
    final name = (body['name'] ?? '').toString().trim();
    final fileName = (body['fileName'] ?? '').toString().trim();
    final mode = (body['mode'] ?? '').toString().trim().toLowerCase();
    final typeRaw = (body['type'] ?? '').toString().trim().toLowerCase();

    if (mode == 'url' || typeRaw == 'live_url') {
      final raw = (body['url'] ?? body['value'] ?? '').toString().trim();
      if (raw.isEmpty) return null;
      return LanPushPayload(
        type: LanPushType.liveUrl,
        value: raw,
        name: name,
        fileName: fileName,
      );
    }

    if (mode == 'text' ||
        mode == 'content' ||
        typeRaw == 'live_text' ||
        typeRaw == 'live_m3u' ||
        typeRaw == 'live_txt') {
      final raw = (body['content'] ?? body['text'] ?? body['value'] ?? '')
          .toString()
          .trim();
      if (raw.isEmpty) return null;
      return LanPushPayload(
        type: LanPushType.liveText,
        value: raw,
        name: name,
        fileName: fileName,
      );
    }

    if (body['url'] is String && (body['url'] as String).trim().isNotEmpty) {
      return LanPushPayload(
        type: LanPushType.liveUrl,
        value: (body['url'] as String).trim(),
        name: name,
        fileName: fileName,
      );
    }

    final rawText = (body['content'] ?? body['text'] ?? '').toString().trim();
    if (rawText.isNotEmpty) {
      return LanPushPayload(
        type: LanPushType.liveText,
        value: rawText,
        name: name,
        fileName: fileName,
      );
    }

    final rawVal = (body['value'] ?? '').toString().trim();
    if (rawVal.isEmpty) return null;
    final looksLikeSingleUrl = !rawVal.contains('\n') &&
        !rawVal.contains(',') &&
        (rawVal.startsWith('http://') || rawVal.startsWith('https://'));
    return LanPushPayload(
      type: looksLikeSingleUrl ? LanPushType.liveUrl : LanPushType.liveText,
      value: rawVal,
      name: name,
      fileName: fileName,
    );
  }

  static LanPushPayload? _extractPayload(Map<dynamic, dynamic> body) {
    final explicitType = LanPushType.parse(body['type']?.toString());
    if (explicitType != null) {
      final rawVal = body['value'] ??
          (explicitType == LanPushType.liveUrl
              ? body['url']
              : (explicitType == LanPushType.liveText
                  ? (body['content'] ?? body['text'])
                  : null));
      final val = rawVal is String
          ? rawVal
          : (rawVal != null ? jsonEncode(rawVal) : '');
      if (val.trim().isEmpty) return null;
      return LanPushPayload(
        type: explicitType,
        value: val,
        fileName: (body['fileName'] ?? '').toString().trim(),
        name: (body['name'] ?? '').toString().trim(),
      );
    }

    // Convenience fallback keys for manual curl/script pushes.
    if (body['url'] is String && (body['url'] as String).trim().isNotEmpty) {
      return LanPushPayload(
        type: LanPushType.subscriptionUrl,
        value: (body['url'] as String).trim(),
      );
    }
    if (body['json'] != null) {
      final val = body['json'] is String
          ? (body['json'] as String)
          : jsonEncode(body['json']);
      if (val.trim().isNotEmpty) {
        return LanPushPayload(type: LanPushType.subscriptionJson, value: val);
      }
    }
    if (body['quarkCookie'] is String &&
        (body['quarkCookie'] as String).trim().isNotEmpty) {
      return LanPushPayload(
        type: LanPushType.quarkCookie,
        value: (body['quarkCookie'] as String).trim(),
      );
    }
    if (body['ucCookie'] is String &&
        (body['ucCookie'] as String).trim().isNotEmpty) {
      return LanPushPayload(
        type: LanPushType.ucCookie,
        value: (body['ucCookie'] as String).trim(),
      );
    }
    if (body['baiduCookie'] is String &&
        (body['baiduCookie'] as String).trim().isNotEmpty) {
      return LanPushPayload(
        type: LanPushType.baiduCookie,
        value: (body['baiduCookie'] as String).trim(),
      );
    }
    if (body['baidu_cookie'] is String &&
        (body['baidu_cookie'] as String).trim().isNotEmpty) {
      return LanPushPayload(
        type: LanPushType.baiduCookie,
        value: (body['baidu_cookie'] as String).trim(),
      );
    }
    if (body['tmdbToken'] is String &&
        (body['tmdbToken'] as String).trim().isNotEmpty) {
      return LanPushPayload(
        type: LanPushType.tmdbToken,
        value: (body['tmdbToken'] as String).trim(),
      );
    }
    return null;
  }

  static Future<void> _writeJson(
    HttpResponse response,
    int statusCode,
    Map<String, Object?> data,
  ) async {
    response.statusCode = statusCode;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(data));
    await response.close();
  }

  // ---------------------------------------------------------------------------
  // Embedded Dark Mobile-First Responsive Web UI (`GET /?token=<pairToken>`)
  // ---------------------------------------------------------------------------

  static String _crashHtml(String report) => '''<!doctype html>
<html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>CupO-X 崩溃诊断日志</title>
<style>body{background:#121318;color:#eee;font:16px system-ui;margin:5% auto;padding:0 16px;max-width:900px}
button,a{display:inline-block;padding:12px;margin:4px;border:0;border-radius:10px;background:#303443;color:white;text-decoration:none;font:inherit}
button{background:#b72540}pre{white-space:pre-wrap;overflow-wrap:anywhere;line-height:1.6}</style>
<h2>崩溃诊断日志</h2><button id="copy">一键复制报告</button>
<a id="save" download="cupox-crash.txt">下载 .txt</a>
<a href="https://github.com/kbykb/CupO-X/issues" rel="noreferrer" target="_blank">打开 GitHub Issues</a>
<pre id="log">${const HtmlEscape().convert(CrashBlackBox.sanitize(report))}</pre>
<script>
const text=document.querySelector('#log').textContent, button=document.querySelector('#copy');
document.querySelector('#save').href=URL.createObjectURL(new Blob([text],{type:'text/plain;charset=utf-8'}));
button.onclick=async()=>{
  try { await navigator.clipboard.writeText(text); button.textContent='已复制'; }
  catch (error) {
    const box=document.createElement('textarea'); box.value=text; document.body.append(box); box.select();
    button.textContent=document.execCommand('copy')?'已复制':'请长按正文复制'; box.remove();
  }
};
</script></html>''';

  static String _renderPushWebHtml(String token) {
    // Token is base64url-only; jsonEncode guarantees safe JS string injection.
    return _pushWebHtmlTemplate.replaceFirst(
      '__CUPO_PAIR_TOKEN_LITERAL__',
      jsonEncode(token),
    );
  }

  static const String _forbiddenPageHtml = r'''<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>CupO-X · 配对令牌无效</title>
<style>
  body {
    margin: 0;
    min-height: 100vh;
    display: flex;
    align-items: center;
    justify-content: center;
    background: #0A0B0E;
    color: #F5F6FA;
    font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Microsoft YaHei", sans-serif;
    padding: 24px;
  }
  .box {
    max-width: 420px;
    background: #14171F;
    border: 1px solid rgba(255,255,255,0.12);
    border-radius: 16px;
    padding: 24px;
    text-align: center;
  }
  h1 { margin: 0 0 10px; font-size: 18px; color: #EF4444; }
  p { margin: 0; font-size: 13.5px; color: #A0A6B5; line-height: 1.6; }
</style>
</head>
<body>
<div class="box">
  <h1>403 · 配对令牌无效或已过期</h1>
  <p>请重新扫描屏幕上的二维码，再打开局域网推送页面。</p>
</div>
</body>
</html>
''';

  static const String _pushWebHtmlTemplate = r'''<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1" />
<title>CupO-X 局域网扫码推送配置</title>
<style>
  :root {
    --bg: #0A0B0E;
    --card: #14171F;
    --elev: #1C202B;
    --line: rgba(255,255,255,0.09);
    --text: #F5F6FA;
    --muted: #9BA3B4;
    --red: #E50914;
    --red-hover: #F6121D;
    --ok: #22C55E;
    --err: #EF4444;
  }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    min-height: 100vh;
    background: radial-gradient(circle at top, #1A1D29 0%, var(--bg) 52%);
    color: var(--text);
    font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Microsoft YaHei", sans-serif;
    padding: 20px 16px 40px;
  }
  .wrap { max-width: 560px; margin: 0 auto; }
  .header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin-bottom: 18px;
  }
  .brand { font-size: 20px; font-weight: 800; letter-spacing: 0.4px; }
  .brand span { color: var(--red); }
  .badge {
    font-size: 11px;
    color: var(--muted);
    background: var(--elev);
    border: 1px solid var(--line);
    padding: 4px 10px;
    border-radius: 999px;
  }
  .tabs {
    display: grid;
    grid-template-columns: repeat(4, 1fr);
    gap: 8px;
    margin-bottom: 14px;
  }
  @media (max-width: 380px) {
    .tabs { grid-template-columns: repeat(2, 1fr); }
  }
  .tab {
    border: 1px solid var(--line);
    background: var(--card);
    color: var(--muted);
    padding: 10px 8px;
    border-radius: 12px;
    font-size: 13px;
    font-weight: 600;
    cursor: pointer;
    transition: all .15s ease;
  }
  .tab.active {
    background: var(--red);
    border-color: var(--red);
    color: #fff;
  }
  .card {
    background: var(--card);
    border: 1px solid var(--line);
    border-radius: 16px;
    padding: 18px;
    box-shadow: 0 12px 32px rgba(0,0,0,0.35);
  }
  .panel { display: none; }
  .panel.active { display: block; }
  h2 { margin: 0 0 6px; font-size: 16px; }
  p.desc { margin: 0 0 14px; font-size: 12.5px; color: var(--muted); line-height: 1.5; }
  label { display: block; font-size: 12.5px; color: var(--muted); margin: 12px 0 6px; }
  input[type="text"], textarea {
    width: 100%;
    background: var(--elev);
    color: var(--text);
    border: 1px solid var(--line);
    border-radius: 11px;
    padding: 11px 12px;
    font-size: 13.5px;
    outline: none;
    font-family: inherit;
  }
  textarea { resize: vertical; min-height: 120px; line-height: 1.45; }
  textarea.code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; }
  input:focus, textarea:focus { border-color: var(--red); }
  .file-row {
    display: flex;
    align-items: center;
    gap: 10px;
    margin-bottom: 10px;
  }
  .file-btn {
    display: inline-flex;
    align-items: center;
    gap: 6px;
    padding: 9px 14px;
    border-radius: 10px;
    background: var(--elev);
    border: 1px solid var(--line);
    color: var(--text);
    font-size: 13px;
    font-weight: 600;
    cursor: pointer;
  }
  .file-name { font-size: 12px; color: var(--muted); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  button.primary {
    width: 100%;
    margin-top: 14px;
    padding: 12px 16px;
    border: 0;
    border-radius: 11px;
    background: var(--red);
    color: #fff;
    font-size: 14px;
    font-weight: 700;
    cursor: pointer;
  }
  button.primary:active { background: var(--red-hover); }
  button.primary:disabled { opacity: 0.55; cursor: wait; }
  .mini-group {
    padding: 12px;
    background: rgba(255,255,255,0.02);
    border: 1px solid var(--line);
    border-radius: 12px;
    margin-bottom: 12px;
  }
  .mini-group:last-child { margin-bottom: 0; }
  .status {
    margin-top: 14px;
    padding: 12px 14px;
    border-radius: 12px;
    font-size: 13px;
    line-height: 1.5;
    display: none;
    border: 1px solid transparent;
  }
  .status.ok {
    display: block;
    background: rgba(34, 197, 94, 0.14);
    border-color: rgba(34, 197, 94, 0.4);
    color: #86EFAC;
  }
  .status.err {
    display: block;
    background: rgba(239, 68, 68, 0.14);
    border-color: rgba(239, 68, 68, 0.4);
    color: #FCA5A5;
  }
</style>
</head>
<body>
<div class="wrap">
  <div class="header">
    <div class="brand">CupO-<span>X</span> 局域网推送</div>
    <div class="badge">同 Wi-Fi 直连 · 零云端中转</div>
  </div>

  <div class="tabs">
    <button class="tab active" onclick="switchTab('url', this)">订阅链接</button>
    <button class="tab" onclick="switchTab('live', this)">导入直播源</button>
    <button class="tab" onclick="switchTab('json', this)">传 JSON</button>
    <button class="tab" onclick="switchTab('auth', this)">网盘 / TMDB</button>
  </div>

  <div class="card">
    <div id="panel-url" class="panel active">
      <h2>推送在线订阅 URL</h2>
      <p class="desc">支持 CatVodNode 聚合包 (<code>index.js.md5</code> / <code>index.js</code>，兼容 <code>user:pass@</code> Basic Auth)、CatVodOpen 单站 (.js / config.json)、TVBox JSON 订阅或单站 CMS/网盘地址，推送后设备自动导入、切换并刷新首页。</p>
      <label for="subUrl">订阅地址 (http / https)</label>
      <input id="subUrl" type="text" placeholder="https://.../cupo_x_sources.json" autocomplete="off" />
      <button class="primary" onclick="pushData('subscription_url', document.getElementById('subUrl').value, this)">一键推送订阅</button>
    </div>

    <div id="panel-live" class="panel">
      <h2>导入直播源</h2>
      <p class="desc">支持粘贴 M3U / TXT 直播源订阅链接，或直接粘贴 / 上传 <code>#EXTM3U</code>、TVBox <code>#genre#</code> 直播源文本，校验通过后即时刷新直播页频道。</p>

      <div class="mini-group">
        <label style="margin-top:0;" for="liveUrlName">方式一：直播源链接 URL（名称可选）</label>
        <input id="liveUrlName" type="text" placeholder="直播源名称（可选，如：高清央视卫视）" autocomplete="off" />
        <label for="liveUrl">直播源订阅地址 (M3U / TXT)</label>
        <input id="liveUrl" type="text" placeholder="https://.../live.m3u 或 https://.../tv.txt" autocomplete="off" />
        <button class="primary" style="margin-top:10px;" onclick="pushLive('url', document.getElementById('liveUrl').value, document.getElementById('liveUrlName').value, this)">一键推送直播链接</button>
      </div>

      <div class="mini-group">
        <label style="margin-top:0;" for="liveTextName">方式二：粘贴 M3U / TXT 直播源文本（名称可选）</label>
        <input id="liveTextName" type="text" placeholder="直播源名称（可选，如：家庭自建直播）" autocomplete="off" />
        <div class="file-row" style="margin-top:10px;">
          <label class="file-btn" style="margin:0;">
            选择本地 .m3u / .txt 文件
            <input id="liveFile" type="file" accept=".m3u,.m3u8,.txt,text/plain,audio/x-mpegurl,application/vnd.apple.mpegurl" style="display:none;" onchange="loadLiveFile(this)" />
          </label>
          <span id="liveFileName" class="file-name">未选择文件</span>
        </div>
        <textarea id="liveText" class="code" placeholder="#EXTM3U&#10;#EXTINF:-1 group-title=&quot;央视&quot;,CCTV-1&#10;http://example.com/cctv1.m3u8&#10;&#10;或 TVBox TXT 格式：&#10;央视,#genre#&#10;CCTV-1,http://example.com/cctv1.m3u8"></textarea>
        <button class="primary" style="margin-top:10px;" onclick="pushLive('text', document.getElementById('liveText').value, document.getElementById('liveTextName').value, this, currentLiveFileName)">一键导入直播源文本</button>
      </div>
    </div>

    <div id="panel-json" class="panel">
      <h2>粘贴 JSON 或上传本地 .json 文件</h2>
      <p class="desc">可直接选择手机里的 <code>cupo_x_sources.json</code> 或 CatVodOpen 配置，或直接粘贴整段 JSON / Base64 订阅内容。</p>
      <div class="file-row">
        <label class="file-btn" style="margin:0;">
          选择本地 .json 文件
          <input id="jsonFile" type="file" accept=".json,.txt,application/json,text/plain" style="display:none;" onchange="loadJsonFile(this)" />
        </label>
        <span id="fileName" class="file-name">未选择文件</span>
      </div>
      <textarea id="jsonText" class="code" placeholder='{"sites": [...], "lives": [...]}'></textarea>
      <button class="primary" onclick="pushData('subscription_json', document.getElementById('jsonText').value, this, currentFileName)">一键导入 JSON 配置</button>
    </div>

    <div id="panel-auth" class="panel">
      <h2>零打字同步网盘 Cookie 与 TMDB</h2>
      <p class="desc">适合电视端快速配置，所有凭据仅在当前局域网内直传到目标设备本地存储。</p>
      <div class="mini-group">
        <label style="margin-top:0;" for="quarkCookie">夸克网盘 Cookie</label>
        <textarea id="quarkCookie" style="min-height:72px;" placeholder="粘贴完整夸克网页端 Cookie..."></textarea>
        <button class="primary" style="margin-top:10px;" onclick="pushData('quark_cookie', document.getElementById('quarkCookie').value, this)">推送夸克 Cookie</button>
      </div>
      <div class="mini-group">
        <label style="margin-top:0;" for="ucCookie">UC 网盘 Cookie</label>
        <textarea id="ucCookie" style="min-height:72px;" placeholder="粘贴完整 UC 网盘 Cookie..."></textarea>
        <button class="primary" style="margin-top:10px;" onclick="pushData('uc_cookie', document.getElementById('ucCookie').value, this)">推送 UC Cookie</button>
      </div>
      <div class="mini-group">
        <label style="margin-top:0;" for="baiduCookie">百度网盘 Cookie (BDUSS=...; STOKEN=...)</label>
        <textarea id="baiduCookie" style="min-height:72px;" placeholder="粘贴包含 BDUSS / STOKEN 的百度网盘 Cookie..."></textarea>
        <button class="primary" style="margin-top:10px;" onclick="pushData('baidu_cookie', document.getElementById('baiduCookie').value, this)">推送百度 Cookie</button>
      </div>
      <div class="mini-group">
        <label style="margin-top:0;" for="tmdbToken">TMDB API Key / Bearer Token</label>
        <input id="tmdbToken" type="text" placeholder="可选 TMDB 刮削密钥..." autocomplete="off" />
        <button class="primary" style="margin-top:10px;" onclick="pushData('tmdb_token', document.getElementById('tmdbToken').value, this)">推送 TMDB Token</button>
      </div>
    </div>

    <div id="statusBox" class="status"></div>
  </div>
</div>

<script>
const CUPO_PAIR_TOKEN = __CUPO_PAIR_TOKEN_LITERAL__;
let currentFileName = '';
let currentLiveFileName = '';
function switchTab(id, btn) {
  document.querySelectorAll('.tab').forEach(b => b.classList.remove('active'));
  document.querySelectorAll('.panel').forEach(p => p.classList.remove('active'));
  btn.classList.add('active');
  document.getElementById('panel-' + id).classList.add('active');
}
function showStatus(ok, msg) {
  const box = document.getElementById('statusBox');
  box.className = 'status ' + (ok ? 'ok' : 'err');
  box.textContent = msg;
}
function decodeSmartBytes(buffer) {
  const bytes = new Uint8Array(buffer);
  try {
    return new TextDecoder('utf-8', { fatal: true }).decode(bytes);
  } catch (_) {
    try {
      return new TextDecoder('gb18030').decode(bytes);
    } catch (__) {
      return new TextDecoder('utf-8').decode(bytes);
    }
  }
}
function loadJsonFile(input) {
  const file = input.files && input.files[0];
  if (!file) return;
  if (file.size > 5 * 1024 * 1024) {
    showStatus(false, '文件超过 5 MB 上限，请精简后再上传');
    return;
  }
  currentFileName = file.name || '';
  document.getElementById('fileName').textContent = currentFileName;
  const reader = new FileReader();
  reader.onload = function(e) {
    document.getElementById('jsonText').value = decodeSmartBytes(e.target.result);
    showStatus(true, '已读取文件「' + currentFileName + '」，请点击下方按钮导入');
  };
  reader.onerror = function() {
    showStatus(false, '读取本地文件失败');
  };
  reader.readAsArrayBuffer(file);
}
function loadLiveFile(input) {
  const file = input.files && input.files[0];
  if (!file) return;
  if (file.size > 5 * 1024 * 1024) {
    showStatus(false, '直播源文件超过 5 MB 上限，请精简后再上传');
    return;
  }
  currentLiveFileName = file.name || '';
  document.getElementById('liveFileName').textContent = currentLiveFileName;
  const nameInput = document.getElementById('liveTextName');
  if (!nameInput.value.trim() && currentLiveFileName) {
    nameInput.value = currentLiveFileName.replace(/\.(m3u8?|txt)$/i, '');
  }
  const reader = new FileReader();
  reader.onload = function(e) {
    document.getElementById('liveText').value = decodeSmartBytes(e.target.result);
    showStatus(true, '已读取直播源文件「' + currentLiveFileName + '」（自动兼容 UTF-8 / GBK），请点击下方按钮导入');
  };
  reader.onerror = function() {
    showStatus(false, '读取本地直播源文件失败');
  };
  reader.readAsArrayBuffer(file);
}
async function pushLive(mode, value, name, btn, fileName) {
  const trimmed = (value || '').trim();
  if (!trimmed) {
    showStatus(false, mode === 'url' ? '请先输入直播源链接 URL' : '请先粘贴或选择 M3U / TXT 直播源文本');
    return;
  }
  const origText = btn.textContent;
  btn.disabled = true;
  btn.textContent = mode === 'url' ? '校验并导入中...' : '解析并导入中...';
  try {
    const body = { mode: mode, name: (name || '').trim(), fileName: fileName || '' };
    if (mode === 'url') {
      body.url = trimmed;
    } else {
      body.content = trimmed;
    }
    const res = await fetch('/api/push/live', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        'X-CupO-Token': CUPO_PAIR_TOKEN
      },
      body: JSON.stringify(body)
    });
    const data = await res.json().catch(() => ({ ok: false, message: '设备返回了非 JSON 响应' }));
    showStatus(Boolean(res.ok && data.ok), data.message || (res.ok ? '直播源导入成功' : '直播源导入失败'));
  } catch (err) {
    showStatus(false, '无法连接到设备，请确认弹窗未关闭且手机与设备在同一 Wi-Fi：' + err);
  } finally {
    btn.disabled = false;
    btn.textContent = origText;
  }
}
async function pushData(type, value, btn, fileName) {
  const trimmed = (value || '').trim();
  if (!trimmed) {
    showStatus(false, '请先填写或选择需要推送的内容');
    return;
  }
  const origText = btn.textContent;
  btn.disabled = true;
  btn.textContent = '推送中...';
  try {
    const res = await fetch('/api/push', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        'X-CupO-Token': CUPO_PAIR_TOKEN
      },
      body: JSON.stringify({ type: type, value: trimmed, fileName: fileName || '' })
    });
    const data = await res.json().catch(() => ({ ok: false, message: '设备返回了非 JSON 响应' }));
    showStatus(Boolean(res.ok && data.ok), data.message || (res.ok ? '推送成功' : '推送失败'));
  } catch (err) {
    showStatus(false, '无法连接到设备，请确认弹窗未关闭且手机与设备在同一 Wi-Fi：' + err);
  } finally {
    btn.disabled = false;
    btn.textContent = origText;
  }
}
</script>
</body>
</html>
''';
}
