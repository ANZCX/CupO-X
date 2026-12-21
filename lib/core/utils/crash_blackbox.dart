import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../update/update_service.dart';
import 'device_profile.dart';
import 'http_client.dart' as cupo_http;

String _limit(String text, int bytes) {
  final data = utf8.encode(text);
  if (data.length <= bytes) return text;
  while ((data[bytes] & 0xc0) == 0x80) { bytes--; }
  return utf8.decode(Uint8List.sublistView(data, 0, bytes));
}

class CrashBlackBox {
  static final instance = CrashBlackBox();
  static const kMaxBreadcrumbs = 40;
  static const _trail = 'cupox_breadcrumbs.log', _last = 'cupox_last_abnormal.log',
      _flag = 'cupox_session_active.flag', _dart = 'cupox_dart_crash.log';
  @visibleForTesting
  CrashBlackBox({Directory? storageDirOverride, MethodChannel? deviceChannelOverride})
      : _dir = storageDirOverride,
        _channel = deviceChannelOverride ?? (Platform.isAndroid ? const MethodChannel('com.cupo.x/device') : null);
  Directory? _dir;
  final MethodChannel? _channel;
  final _crumbs = ListQueue<String>();
  Timer? _timer;
  Future<void>? _init;
  Future<void> _pending = Future.value();
  bool hadAbnormalPreviousExit = false, _installed = false;
  String _previousSessionBreadcrumbs = '', _dartCrash = '';

  static final _url = RegExp(r'[a-z][a-z0-9+.-]{0,20}://\S+', caseSensitive: false);
  static final _credential = RegExp(
      r'''(set-cookie|cookie|authorization|bearer|(?:access[_-]?|refresh[_-]?)?token|secret|password|passwd|pwd|(?:api[_-]?)?key|signature|sign|sig)["']?[ \t]*[:=][^\r\n]*''', caseSensitive: false);
  static final _bearer = RegExp(r'\b(?:bearer|token)\s+\S+', caseSensitive: false);
  static final _ipv6 = RegExp(
      r'(?<![\w:])(?=[\da-f:]*::|(?:[\da-f]{1,4}:){7})(?:[\da-f]{0,4}:){2,7}[\da-f]{0,4}(?![\w:])', caseSensitive: false);
  static final _ipv4 = RegExp(r'\b(?:\d{1,3}\.){3}\d{1,3}\b');

  static String sanitize(String raw) => cupo_http.HttpClient.redactCredentialsInText(raw)
      .replaceAll(_url, '<redacted-url>')
      .replaceAllMapped(_credential, (m) => '${m[1]}=<redacted>')
      .replaceAll(_bearer, '<redacted>')
      .replaceAll(_ipv6, '<redacted-ip>')
      .replaceAll(_ipv4, '<redacted-ip>');

  File _file(String name) => File('${_dir!.path}/$name');
  Future<String> _read(String name) async => await _file(name).exists()
      ? sanitize(await _file(name).readAsString()) : '';
  Future<void> _delete(String name) async {
    if (await _file(name).exists()) await _file(name).delete();
  }
  // Serialize only our own tiny writes, including foreground/background transitions.
  Future<void> _write(Future<void> Function() action) =>
      _pending = _pending.then((_) => action()).catchError(
          (Object e) => debugPrint('[Crash] storage: ${e.runtimeType}'));

  Future<void> init() => _init ??= _write(() async {
    _dir ??= await getApplicationSupportDirectory();
    hadAbnormalPreviousExit = await _file(_flag).exists();
    _previousSessionBreadcrumbs = await _read(hadAbnormalPreviousExit ? _trail : _last);
    if (hadAbnormalPreviousExit) await _file(_last).writeAsString(_previousSessionBreadcrumbs);
    await _delete(_trail);
    await _activate();
    _dartCrash = await _read(_dart);
  });
  Future<void> _activate() => _file(_flag).writeAsString('${DateTime.now().toUtc()} v$kAppVersion');
  Future<void> markSessionActive() => _dir == null ? _pending : _write(_activate);
  Future<void> markSessionInactive() => _dir == null ? _pending : _write(() => _delete(_flag));

  void recordBreadcrumb(String tag, [String detail = '']) {
    final time = DateTime.now().toString().substring(11, 19);
    if (_crumbs.length == kMaxBreadcrumbs) _crumbs.removeFirst();
    _crumbs.add(_limit(sanitize('[$time] [$tag] $detail').replaceAll(RegExp(r'[\r\n]'), ' '), 150));
    if (_dir == null) return;
    _timer ??= Timer(const Duration(milliseconds: 350), () {
      _timer = null;
      _write(() => _file(_trail).writeAsString(_crumbs.join('\n')));
    });
  }

  void _capture(Object error, StackTrace? stack) {
    try {
      // Free-form exception messages can contain movie titles or local paths.
      final frames = LineSplitter.split(stack?.toString() ?? '').take(25).join('\n');
      _dartCrash = _limit(sanitize('${DateTime.now().toUtc()} ${error.runtimeType}\n$frames'), 12288);
      if (_dir != null) _write(() => _file(_dart).writeAsString(_dartCrash));
    } catch (e) {
      debugPrint('[Crash] capture: ${e.runtimeType}');
    }
  }
  void installFlutterHooks() {
    if (_installed) return;
    _installed = true;
    final flutter = FlutterError.onError ?? FlutterError.presentError;
    FlutterError.onError = (details) {
      _capture(details.exception, details.stack);
      flutter(details);
    };
    final previous = PlatformDispatcher.instance.onError;
    PlatformDispatcher.instance.onError = (error, stack) {
      _capture(error, stack);
      return previous?.call(error, stack) ?? false;
    };
  }

  Future<T?> _native<T>(String method) async {
    try {
      return await _channel?.invokeMethod<T>(method);
    } on Exception catch (e) {
      debugPrint('[Crash] $method: ${e.runtimeType}');
      return null;
    }
  }
  Future<CrashDiagnosticsSnapshot> collectDiagnostics() async {
    final native = await _native<Map>('getCrashDiagnostics');
    Map cleanFields(Map fields) => fields.map((key, value) =>
        MapEntry(key, value is String ? sanitize(value) : value));
    return CrashDiagnosticsSnapshot(
      hadAbnormalPreviousExit, List.unmodifiable(_crumbs), _previousSessionBreadcrumbs,
      _dartCrash, sanitize(native?['nativeCrashLog'] ?? ''),
      cleanFields(native?['device'] ?? {'model': CupoDeviceProfile.deviceModel, 'abi': CupoDeviceProfile.primaryAbi,
        'totalRamMb': CupoDeviceProfile.totalRamMb}),
      (native?['exitReasons'] as List? ?? []).cast<Map>().map(cleanFields).toList());
  }

  Future<void> clearAllLogs() async {
    _timer?.cancel();
    _timer = null;
    _crumbs.clear();
    _previousSessionBreadcrumbs = _dartCrash = '';
    hadAbnormalPreviousExit = false;
    await _pending;
    final native = await _native<bool>('clearNativeCrashLog');
    if (_dir != null) await Future.wait([_trail, _last, _dart].map(_delete));
    if (_channel != null && native != true) throw const FileSystemException('Native log');
  }
}

class CrashDiagnosticsSnapshot {
  const CrashDiagnosticsSnapshot(this.hadAbnormalPreviousExit, this.breadcrumbs,
      this.previousSessionBreadcrumbs, this.dartCrashLog, this.nativeCrashLog, this.device, this.exitReasons);
  final bool hadAbnormalPreviousExit;
  final List<String> breadcrumbs;
  final String previousSessionBreadcrumbs, dartCrashLog, nativeCrashLog;
  final Map device;
  final List<Map> exitReasons;

  String _format(bool brief) {
    final stack = [dartCrashLog, nativeCrashLog].where((s) => s.isNotEmpty).join('\n');
    return [
      'CupO-X v$kAppVersion+$kAppBuildNumber · ${Platform.operatingSystem} ${device['sdkInt'] ?? ''}',
      '上次会话 · ${hadAbnormalPreviousExit ? "疑似异常退出" : "未发现异常标记"}',
      '${device['model']} · ABI ${device['abi']} · RAM 可用/总计 ${device['availRamMb'] ?? "-"}/${device['totalRamMb'] ?? "-"} MB${device['lowMemory'] == true ? " (低内存)" : ""}',
      for (final e in exitReasons.take(brief ? 1 : 5))
        "${e['reason']} (${e['status']}) · PSS/RSS ${e['pssMb']}/${e['rssMb']} MB · ${e['timestamp']}",
      if (previousSessionBreadcrumbs.isNotEmpty) '上次异常操作\n${brief ? previousSessionBreadcrumbs.split('\n').last : previousSessionBreadcrumbs}',
      '本次操作\n${breadcrumbs.skip(brief && breadcrumbs.length > 3 ? breadcrumbs.length - 3 : 0).join('\n')}',
      if (stack.isNotEmpty) '异常堆栈\n${brief ? stack.split('\n').take(3).join('\n') : stack}',
      if (!brief) for (final e in exitReasons)
        "${e['reason']} ${e['description'] ?? ''}\n${e['traceSnippet'] ?? ''}",
    ].join('\n');
  }
  String get summary => _limit(_format(true), 1400);
  String formatMarkdownReport() => '## CupO-X 崩溃诊断\n```text\n${_limit(_format(false), 20440)}\n```';
}
