import 'dart:convert';
import 'dart:io';

import 'package:cupo_x/core/sources/lan_push_server.dart';
import 'package:cupo_x/core/utils/crash_blackbox.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const privateData = '''
http://hidden.invalid/x https://hidden.invalid/y rtsp://hidden.invalid/z rtmp://hidden.invalid/q
Cookie: sid=hidden; other=hidden
Authorization: Bearer hidden
token=hidden
sign=hidden
{"api_key": "hidden"}
2001:db8::17
10.22.33.44''';

  test('redacts URLs, entire headers, credentials and IPs', () {
    final text = CrashBlackBox.sanitize(privateData);
    expect(text, isNot(contains('hidden')));
    expect(text, isNot(contains('10.22.33.44')));
    expect(text, isNot(contains('db8')));
    expect(text, isNot(contains('://')));
    expect(text, contains('<redacted-ip>'));
  });

  test('only the latest 40 breadcrumbs remain in order', () async {
    final box = CrashBlackBox();
    for (var i = 0; i < 55; i++) {
      box.recordBreadcrumb('STEP', '$i');
    }
    final data = await box.collectDiagnostics();
    expect(
      data.breadcrumbs.map((line) => line.split(' ').last),
      List.generate(40, (i) => '${i + 15}'),
    );
  });

  Future<Directory> storage() async {
    final dir = await Directory.systemTemp.createTemp('cupox-test-');
    addTearDown(() => dir.delete(recursive: true));
    return dir;
  }

  test(
    'session marker survives crashes, not normal background exits',
    () async {
      final dir = await storage();
      final flag = File('${dir.path}/cupox_session_active.flag');
      final trail = File('${dir.path}/cupox_breadcrumbs.log');
      await flag.writeAsString('previous');
      await trail.writeAsString('last operation\n$privateData');
      final box = CrashBlackBox(storageDirOverride: dir);
      await box.init();
      await box.init();
      expect(box.hadAbnormalPreviousExit, isTrue);
      final previous =
          (await box.collectDiagnostics()).previousSessionBreadcrumbs;
      expect(previous, contains('last operation'));
      expect(previous, isNot(contains('hidden')));
      expect(
        await File('${dir.path}/cupox_last_abnormal.log').readAsString(),
        previous,
      );
      await box.markSessionInactive();
      final next = CrashBlackBox(storageDirOverride: dir);
      await next.init();
      expect(next.hadAbnormalPreviousExit, isFalse);
      expect(
        (await next.collectDiagnostics()).previousSessionBreadcrumbs,
        previous,
      );
      await Future.wait([next.markSessionInactive(), next.markSessionActive()]);
      expect(await flag.exists(), isTrue);
      for (var i = 0; i < 40; i++) {
        next.recordBreadcrumb('STEP', '中文' * 100);
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(await trail.length(), lessThanOrEqualTo(6144));
      expect(await trail.readAsLines(), hasLength(40));
      await next.clearAllLogs();
      expect(await flag.exists(), isTrue);
      expect(await trail.exists(), isFalse);
      expect((await next.collectDiagnostics()).breadcrumbs, isEmpty);
    },
  );

  test(
    'hooks delegate once, cap UTF-8 bytes, persist and clear both layers',
    () async {
      final dir = await storage();
      const channel = MethodChannel('test/diagnostics');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var cleared = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'clearNativeCrashLog') return cleared = true;
        return {
          'device': {
            'model': 'TV https://hidden.invalid/device',
            'abi': 'arm64',
            'availRamMb': 128,
            'totalRamMb': 1024,
          },
          'nativeCrashLog': privateData,
          'exitReasons': [
            {
              'reason': 'CRASH_NATIVE',
              'status': 11,
              'description': privateData,
              'traceSnippet': 'https://hidden.invalid/trace\n${'栈' * 9000}',
            },
          ],
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final box = CrashBlackBox(
        storageDirOverride: dir,
        deviceChannelOverride: channel,
      );
      await box.init();
      final dispatcher = PlatformDispatcher.instance;
      final flutter = FlutterError.onError;
      final previous = dispatcher.onError;
      var calls = 0;
      try {
        FlutterError.onError = (_) => calls++;
        dispatcher.onError = null;
        box.installFlutterHooks();
        box.installFlutterHooks();
        FlutterError.onError!(
          FlutterErrorDetails(exception: StateError('hidden')),
        );
        expect(calls, 1);
        final stack = StackTrace.fromString(
          '#0 frame\n$privateData\n${'栈' * 5000}',
        );
        expect(dispatcher.onError!(StateError('hidden'), stack), isFalse);
      } finally {
        FlutterError.onError = flutter;
        dispatcher.onError = previous;
      }
      await box.markSessionInactive();
      final file = File('${dir.path}/cupox_dart_crash.log');
      expect(await file.length(), lessThanOrEqualTo(12288));
      expect(await file.readAsString(), isNot(contains('hidden')));
      final data = await box.collectDiagnostics();
      expect(data.nativeCrashLog, isNot(contains('hidden')));
      expect(data.device['model'], isNot(contains('hidden')));
      expect(data.exitReasons.single.values.join(), isNot(contains('hidden')));
      final report = data.formatMarkdownReport();
      expect(report, contains('CRASH_NATIVE'));
      expect(report, contains('arm64'));
      expect(report, contains('#0 frame'));
      expect(report, isNot(contains('hidden')));
      expect(utf8.encode(report).length, lessThanOrEqualTo(20480));
      await box.clearAllLogs();
      expect(cleared, isTrue);
      expect(await file.exists(), isFalse);
    },
  );

  test('GET /crash requires pairing, escapes HTML, serves no push API and revokes the port', () async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<LanPushResult> reject(LanPushPayload _) async =>
        fail('unexpected push');
    final server = LanPushServer(
      preferredPort: 0,
      onPush: reject,
      crashReportProvider: () async =>
          'report <script>unsafe()</script>\n$privateData',
    );
    addTearDown(server.stop);
    await server.start();
    final uri = Uri.parse(server.crashUrl!).replace(host: '127.0.0.1');
    Future<(int, String)> request(Uri url, [String method = 'GET']) async {
      final req = await client.openUrl(method, url);
      final response = await req.close();
      return (response.statusCode, await utf8.decodeStream(response));
    }

    expect((await request(uri.replace(query: ''))).$1, 403);
    expect(
      (await request(uri.replace(queryParameters: {'token': 'wrong'}))).$1,
      403,
    );
    final (code, html) = await request(uri);
    expect(code, 200);
    expect(html, contains('report &lt;script&gt;unsafe()'));
    expect(html, isNot(contains('<script>unsafe()')));
    expect(html, isNot(contains('hidden')));
    expect(html.contains(server.pairToken!), isFalse);
    expect((await request(uri.replace(path: '/api/push'), 'POST')).$1, 404);
    await server.stop();
    expect(server.crashUrl, isNull);
    final push = LanPushServer(preferredPort: uri.port, onPush: reject);
    addTearDown(push.stop);
    await push.start();
    expect(push.port, uri.port);
    expect(
      (await request(Uri.parse(push.crashUrl!).replace(host: '127.0.0.1'))).$1,
      404,
    );
  });
}
