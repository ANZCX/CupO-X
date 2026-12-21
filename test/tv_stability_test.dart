import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/metadata/media_meta_service.dart';
import 'package:cupo_x/core/models/live_models.dart';
import 'package:cupo_x/core/models/media_meta.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/sync/lan_history_sync.dart';
import 'package:cupo_x/core/utils/device_profile.dart';
import 'package:cupo_x/ui/pages/detail_page.dart';
import 'package:cupo_x/ui/pages/player_page.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Loopback extends HttpOverrides {}

class _OfflineMeta extends MediaMetaService {
  _OfflineMeta(StorageService storage) : super(storage: storage);

  @override
  Future<MediaMeta?> fetchMeta(String rawTitle, {String rawYear = ''}) async =>
      null;
}

class _OfflineManager extends SourceManager {
  _OfflineManager(StorageService storage)
    : super(storage: storage, mediaMetaService: _OfflineMeta(storage));

  @override
  Future<VodItem> loadDetail(
    VodItem item, {
    bool expandPanShares = true,
  }) async => item;
}

class _Routes extends NavigatorObserver {
  final pushed = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute != null) pushed.add(route);
  }
}

Future<StorageService> _storage() async {
  SharedPreferences.setMockInitialValues({});
  return StorageService(preferences: await SharedPreferences.getInstance());
}

void main() {
  const mb = 1024 * 1024;
  tearDown(CupoDeviceProfile.resetForTesting);

  test('TV, low RAM flag and physical RAM select the constrained tier', () {
    expect(CupoDeviceProfile.isConstrainedTvOrLowMem, isFalse);
    CupoDeviceProfile.debugOverrideTotalRamMb = 0;
    expect(CupoDeviceProfile.isConstrainedTvOrLowMem, isFalse);
    CupoDeviceProfile.debugOverrideTotalRamMb = 2560;
    expect(CupoDeviceProfile.isConstrainedTvOrLowMem, isTrue);
    CupoDeviceProfile.debugOverrideTotalRamMb = 2561;
    expect(CupoDeviceProfile.isConstrainedTvOrLowMem, isFalse);
    CupoDeviceProfile.debugOverrideIsLowRamDevice = true;
    expect(CupoDeviceProfile.isConstrainedTvOrLowMem, isTrue);
    CupoDeviceProfile.debugOverrideIsLowRamDevice = false;
    CupoDeviceProfile.debugOverrideIsTv = true;
    expect(CupoDeviceProfile.isAndroidTvNative, isTrue);
    expect(CupoDeviceProfile.isConstrainedTvOrLowMem, isTrue);
    CupoDeviceProfile.resetForTesting();
    expect(CupoDeviceProfile.totalRamMb, isNull);
    expect(CupoDeviceProfile.isConstrainedTvOrLowMem, isFalse);
  });

  test('image and mpv limits preserve desktop and high RAM playback', () {
    expect(CupoDeviceProfile.recommendedImageCacheLimits(isConstrained: true), (
      maxCount: 80,
      maxBytes: 40 * mb,
    ));
    expect(
      CupoDeviceProfile.recommendedImageCacheLimits(isConstrained: false),
      (maxCount: 1000, maxBytes: 100 * mb),
    );
    final buffers = CupoDeviceProfile.recommendedMpvBufferProfile;
    expect(buffers(isConstrained: true, isLiveMode: false), (
      playerBufferBytes: 24 * mb,
      demuxerMaxBytes: 32 * mb,
      demuxerBackBytes: 8 * mb,
      cacheSecs: 25,
      streamBufferBytes: 512 * 1024,
    ));
    expect(buffers(isConstrained: true, isLiveMode: true), (
      playerBufferBytes: 16 * mb,
      demuxerMaxBytes: 16 * mb,
      demuxerBackBytes: 4 * mb,
      cacheSecs: 10,
      streamBufferBytes: 512 * 1024,
    ));
    for (final live in [false, true]) {
      expect(buffers(isConstrained: false, isLiveMode: live), (
        playerBufferBytes: 64 * mb,
        demuxerMaxBytes: 128 * mb,
        demuxerBackBytes: 32 * mb,
        cacheSecs: 60,
        streamBufferBytes: 2 * mb,
      ));
    }
  });

  test(
    'two Range windows share reservations alongside hot and HLS caches',
    () => HttpOverrides.runWithHttpOverrides(_checkProxy, _Loopback()),
  );

  testWidgets('two immediate play actions push just one player', (
    tester,
  ) async {
    final manager = _OfflineManager(await _storage());
    addTearDown(manager.dispose);
    final observer = _Routes();
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        navigatorObservers: [observer],
        home: DetailPage(
          sourceManager: manager,
          initialItem: const VodItem(
            siteKey: 'local',
            siteName: 'Local',
            id: 'one',
            title: 'Movie',
            playSources: [
              PlaySource(
                name: 'Local',
                episodes: [PlayEpisode(name: '1', url: 'file:///movie.mp4')],
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    final button = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('立即播放'),
        matching: find.byWidgetPredicate((w) => w is FilledButton),
      ),
    );
    button.onPressed!();
    button.onPressed!();
    expect(observer.pushed, hasLength(1));
    // Inspect the actual route before the frame that mounts the native player.
    final route = observer.pushed.single as MaterialPageRoute<void>;
    expect(
      route.builder(tester.element(find.byType(DetailPage))),
      isA<PlayerPage>(),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'late live open completion after immediate disposal is harmless',
    (tester) async {
      final manager = _OfflineManager(await _storage());
      addTearDown(manager.dispose);
      final opened = Completer<void>();
      var started = false;
      CupoDeviceProfile.debugOverrideIsTv = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: PlayerPage.live(
            sourceManager: manager,
            liveGroups: const [
              LiveGroup(
                name: 'Group',
                channels: [
                  LiveChannel(name: 'Channel', urls: ['file:///live.ts']),
                ],
              ),
            ],
            testDisableNativePlayer: true,
            testOnLiveOpen: (_) {
              started = true;
              return opened.future;
            },
          ),
        ),
      );
      await tester.pump();
      expect(started, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      opened.complete();
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  test('LAN stream and UDP setup errors degrade without escaping', () async {
    expect(
      () => LanHistorySync.debugNetworkError(StateError('offline')),
      returnsNormally,
    );
    final sync = LanHistorySync(await _storage(), discoveryPort: -1);
    await HttpOverrides.runZoned(
      sync.start,
      createHttpClient: (_) => throw UnsupportedError('offline'),
    );
    expect(sync.isRunning, isFalse);
    addTearDown(sync.dispose);
    await sync.start();
    expect(sync.udpPort, 0);
    expect(sync.isRunning, isTrue);
    await sync.stop();
  });
}

Future<void> _checkProxy() async {
  const piece = 16 * 1024;
  const segment = 188 * 8;
  const total = 8 * piece;
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  final firstPair = Completer<void>();
  final secondHead = Completer<void>();
  final release = Completer<void>();
  var pending = 0;
  server.listen((request) async {
    final response = request.response;
    final path = request.uri.path;
    if (path.endsWith('.m3u8')) {
      response.headers.set('Content-Type', 'application/vnd.apple.mpegurl');
      response.write(
        '#EXTM3U\n#EXTINF:2,\na.ts\n#EXTINF:2,\nb.ts\n#EXT-X-ENDLIST\n',
      );
    } else if (path.endsWith('.ts')) {
      response.headers.set('Content-Type', 'video/mp2t');
      response.add(Uint8List(segment));
    } else {
      final range = request.headers.value(HttpHeaders.rangeHeader)!;
      final bounds = range.substring(6).split('-').map(int.parse).toList();
      final start = bounds.first;
      final end = bounds.last;
      if (start != 0) {
        pending++;
        if (pending == 2) firstPair.complete();
        if (pending == 3) secondHead.complete();
        await release.future;
      }
      response.statusCode = HttpStatus.partialContent;
      response.headers.set('Content-Type', 'video/mp4');
      response.headers.set('Content-Range', 'bytes $start-$end/$total');
      response.contentLength = end - start + 1;
      response.add(Uint8List(response.contentLength));
    }
    await response.close();
  });

  final proxy = LocalStreamProxy(
    firstChunkSize: piece,
    chunkSize: piece,
    probeReadBytes: 4096,
    maxMemoryBytes: 3 * piece,
    maxConcurrency: 4,
  );
  addTearDown(proxy.dispose);
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  addTearDown(() => client.close(force: true));
  addTearDown(() {
    if (!release.isCompleted) release.complete();
  });
  final root = 'http://127.0.0.1:${server.port}';
  final hls = await proxy.registerStream(
    upstreamUrl: '$root/index.m3u8',
    headers: const {'Accept': '*/*'},
  );
  final playlist = await utf8.decodeStream(
    await (await client.getUrl(hls)).close(),
  );
  final urls = const LineSplitter()
      .convert(playlist)
      .where((line) => line.startsWith('http'))
      .toList();
  expect(urls, hasLength(2));
  // Reading the first segment starts prefetch of the second. Reading the
  // second waits for that same fetch without a timer or a network fixture.
  for (final url in urls) {
    final response = await (await client.getUrl(Uri.parse(url))).close();
    expect(
      await response.fold<int>(0, (sum, chunk) => sum + chunk.length),
      segment,
    );
  }
  expect(proxy.currentTotalMemoryBytes, segment);
  expect(proxy.peakTotalMemoryBytes, segment);

  final movie = await proxy.registerStream(
    upstreamUrl: '$root/movie.mp4',
    headers: const {},
  );
  Future<int> readRange(int start) async {
    final request = await client.getUrl(movie);
    request.headers.set(
      HttpHeaders.rangeHeader,
      'bytes=$start-${start + 2 * piece - 1}',
    );
    final response = await request.close();
    expect(response.statusCode, HttpStatus.partialContent);
    return response.fold<int>(0, (sum, chunk) => sum + chunk.length);
  }

  const timeout = Duration(seconds: 5);
  final first = readRange(piece);
  await firstPair.future.timeout(timeout);
  expect(proxy.currentTotalMemoryBytes, segment + 2 * piece);
  final second = readRange(4 * piece);
  await secondHead.future.timeout(timeout);
  expect(proxy.currentBufferedBytes, 0);
  expect(proxy.currentTotalMemoryBytes, segment + 3 * piece);
  expect(proxy.peakTotalMemoryBytes, proxy.currentTotalMemoryBytes);
  release.complete();
  expect(await Future.wait([first, second]).timeout(timeout), [
    2 * piece,
    2 * piece,
  ]);
  expect(proxy.currentBufferedBytes, 0);
  expect(proxy.currentTotalMemoryBytes, segment + 4 * piece);
  final peak = proxy.peakTotalMemoryBytes;
  expect(peak, greaterThanOrEqualTo(segment + 5 * piece));
  await proxy.unregisterByUrl(movie.toString());
  expect(proxy.currentTotalMemoryBytes, segment);
  await proxy.unregisterByUrl(hls.toString());
  expect(proxy.currentTotalMemoryBytes, 0);
  expect(proxy.peakTotalMemoryBytes, peak);
}
