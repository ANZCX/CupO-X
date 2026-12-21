import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../cloud/local_stream_proxy.dart';
import '../cloud/pan_resolver.dart';
import '../metadata/media_meta_service.dart';
import '../models/live_models.dart';
import '../models/playback_models.dart';
import '../models/site_config.dart';
import '../models/vod_item.dart';
import '../storage/storage_service.dart';
import '../sync/lan_history_sync.dart';
import '../update/update_service.dart';
import '../utils/crash_blackbox.dart';
import '../utils/http_client.dart';
import '../utils/poster_url_sanitizer.dart';
import '../utils/title_cleaner.dart';
import 'catpaw_bundle_host.dart';
import 'catvod_js_engine.dart';
import 'cms_source_engine.dart';
import 'douban_discovery_engine.dart';
import 'live_engine.dart';
import 'pan_site_engine.dart';
import 'pinyin_suggest_service.dart';
import 'subscription_loader.dart';

typedef _CatalogSnapshot = ({
  String url,
  MultiRepoConfig? manifest,
  String activeKey,
  List<SiteConfig> sites,
  List<LiveSourceConfig> lives,
});

/// Unified application controller (`ChangeNotifier`) coordinating subscriptions,
/// instant 0.1s Stale-While-Revalidate home snapshots, category paging, detail
/// loading with automatic cloud share expansion, live TV playlists, and
/// concurrent multi-site aggregate search (always ranking pan/wogg sites first).
class SourceManager extends ChangeNotifier {
  SourceManager({
    required this.storage,
    LanHistorySync? lanHistorySync,
    HttpClient? httpClient,
    CmsSourceEngine? cmsEngine,
    CatVodJsEngine? catvodJsEngine,
    PanSiteEngine? panSiteEngine,
    PanResolver? panResolver,
    SubscriptionLoader? subscriptionLoader,
    LiveEngine? liveEngine,
    MediaMetaService? mediaMetaService,
    DoubanDiscoveryEngine? doubanDiscoveryEngine,
    PinyinSuggestService? pinyinSuggestService,
    UpdateService? updateService,
  }) : lanHistorySync = lanHistorySync ?? LanHistorySync(storage),
       _http = httpClient ?? HttpClient() {
    _cmsEngine = cmsEngine ?? CmsSourceEngine(httpClient: _http);
    _catvodJsEngine = catvodJsEngine ?? CatVodJsEngine(httpClient: _http);
    _panResolver = panResolver ??
        PanResolver(
          storage: storage,
          httpClient: _http,
          streamProxy: LocalStreamProxy(dohResolver: _http.dohResolver),
        );
    _panSiteEngine = panSiteEngine ??
        PanSiteEngine(
          httpClient: _http,
          imageProxy: _panResolver.streamProxy,
        );
    _subscriptionLoader =
        subscriptionLoader ?? SubscriptionLoader(httpClient: _http);
    _liveEngine = liveEngine ?? LiveEngine(httpClient: _http);
    _mediaMetaService = mediaMetaService ??
        MediaMetaService(storage: storage, httpClient: _http);
    _doubanDiscovery =
        doubanDiscoveryEngine ?? DoubanDiscoveryEngine(httpClient: _http);
    _pinyinSuggest =
        pinyinSuggestService ?? PinyinSuggestService(httpClient: _http);
    _updateService = updateService ?? UpdateService();
  }

  final StorageService storage;
  final LanHistorySync lanHistorySync;
  final HttpClient _http;
  late final CmsSourceEngine _cmsEngine;
  late final CatVodJsEngine _catvodJsEngine;
  late final PanSiteEngine _panSiteEngine;
  late final PanResolver _panResolver;
  late final SubscriptionLoader _subscriptionLoader;
  late final LiveEngine _liveEngine;
  late final MediaMetaService _mediaMetaService;
  late final DoubanDiscoveryEngine _doubanDiscovery;
  late final PinyinSuggestService _pinyinSuggest;
  late final UpdateService _updateService;

  List<SiteConfig> _sites = const [];
  List<LiveSourceConfig> _liveSources = const [];
  MultiRepoConfig? _multiRepoConfig;
  bool _isSwitchingRepo = false;
  int _operation = 0;
  int _homeRequest = 0;
  int _catalogRevision = 0;
  final _searches = <void Function()>{};

  void _cancelSearches() {
    for (final stop in _searches.toList()) {
      stop();
    }
  }

  void _catalogChanged() {
    _catalogRevision++;
    _cancelSearches();
  }

  int get catalogRevision => _catalogRevision;
  int get selectionRevision => _operation;
  String get activeSourceId => activeSite?.sourceId ?? '';
  String _subscriptionUrl = '';
  final _inspections = <String, StoreHouseInspectionResult>{};
  int _liveSourcesRevision = 0;
  String _lastImportedLiveUrl = '';
  String _activeSiteKey = '';
  HomePageData _homeData = const HomePageData();
  bool _isLoadingHome = false;
  String _homeError = '';
  bool _initialized = false;

  CatVodJsEngine get catvodJsEngine => _catvodJsEngine;
  PanResolver get panResolver => _panResolver;
  LiveEngine get liveEngine => _liveEngine;
  MediaMetaService get mediaMetaService => _mediaMetaService;
  SubscriptionLoader get subscriptionLoader => _subscriptionLoader;
  PinyinSuggestService get pinyinSuggest => _pinyinSuggest;
  UpdateService get updateService => _updateService;

  List<SiteConfig> get sites => _sites;

  /// Built-in Douban Discovery virtual site pinned #1 followed by all playable sites.
  List<SiteConfig> get allBrowsableSites => List<SiteConfig>.unmodifiable([
        DoubanDiscoveryEngine.virtualSite,
        ..._sites,
      ]);

  List<LiveSourceConfig> get liveSources => _liveSources;
  MultiRepoConfig? get multiRepoConfig => _multiRepoConfig;
  bool get isMultiRepo => _multiRepoConfig?.isMultiRepo ?? false;
  bool get isSwitchingRepo => _isSwitchingRepo;
  List<StoreHouseItem> get storeHouses =>
      _multiRepoConfig?.storeHouses ?? const [];
  List<RepoRouteItem> get repoRoutes => _multiRepoConfig?.routes ?? const [];
  String get activeRepoDisplayName => _multiRepoConfig?.displayLabel ?? '';
  int get liveSourcesRevision => _liveSourcesRevision;
  String get lastImportedLiveUrl => _lastImportedLiveUrl;
  String get activeSiteKey => _activeSiteKey;
  HomePageData get homeData => _homeData;
  bool get isLoadingHome => _isLoadingHome;
  String get homeError => _homeError;
  bool get isInitialized => _initialized;

  /// Returns true once the user has bound Quark, UC, or Baidu cloud drive Cookie.
  bool get hasCloudDriveBound =>
      storage.isInitialized &&
      (storage.quarkCookie.trim().isNotEmpty ||
          storage.ucCookie.trim().isNotEmpty ||
          storage.baiduCookie.trim().isNotEmpty);

  /// Returns `true` when [siteKey] corresponds to a cloud-drive pan site,
  /// `false` for a direct CMS/HTTP streaming site, or `null` when unknown /
  /// Douban discovery meta wall.
  bool? isPanSiteKey(String siteKey) {
    final trimmed = siteKey.trim();
    if (trimmed.isEmpty || DoubanDiscoveryEngine.isDoubanSiteKey(trimmed)) {
      return null;
    }
    for (final s in _sites) {
      if (s.key == trimmed) return s.type == SiteType.panHtml;
    }
    if (isWoggPrioritySite(siteName: trimmed, siteKey: trimmed)) {
      return true;
    }
    return null;
  }

  SiteConfig? get activeSite {
    if (_activeSiteKey.isEmpty ||
        DoubanDiscoveryEngine.isDoubanSiteKey(_activeSiteKey)) {
      return DoubanDiscoveryEngine.virtualSite;
    }
    for (final s in _sites) {
      if (s.key == _activeSiteKey && s.enabled) return s;
    }
    return DoubanDiscoveryEngine.virtualSite;
  }

  bool _disposed = false;

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    lanHistorySync.dispose();
    _cancelSearches();
    _operation++;
    _homeRequest++;
    unawaited(_catvodJsEngine.dispose());
    super.dispose();
  }

  /// Initializes storage, restores persisted sites, and synchronously loads
  /// the cached home snapshot for instant 0.1s SWR startup.
  Future<void> init() async {
    if (!storage.isInitialized) {
      await storage.init();
    }
    _sites = List.unmodifiable(_sortSitesByOrder(
      storage
          .getSites()
          .where((s) => !DoubanDiscoveryEngine.isDoubanSiteKey(s.key))
          .toList(),
    ));
    _liveSources = List.unmodifiable(storage.getLiveSources());
    _subscriptionUrl = storage.subscriptionUrl;
    _multiRepoConfig = _freezeManifest(storage.getMultiRepoConfig());
    _activeSiteKey = storage.activeSiteKey;
    if (_activeSiteKey.isEmpty) {
      _activeSiteKey = DoubanDiscoveryEngine.siteKey;
    }

    _written = _snapshot;
    final request = _homeRequest;
    final current = activeSite;
    if (current != null) {
      final cached = await _cachedHome(current);
      if (request == _homeRequest && cached != null && !cached.isEmpty) {
        _homeData = cached;
      }
    }

    _initialized = true;
    notifyListeners();
  }

  static MultiRepoConfig? _freezeManifest(MultiRepoConfig? config) {
    if (config == null || !config.isMultiRepo) return null;
    return config.copyWith(
        storeHouses: List.unmodifiable(config.storeHouses),
        routes: List.unmodifiable(config.routes));
  }

  int _beginSelection({bool busy = false}) {
    if (busy) _cancelSearches();
    final id = ++_operation;
    if (_isSwitchingRepo != busy) {
      _isSwitchingRepo = busy;
      if (busy) notifyListeners();
    }
    return id;
  }

  static const _obsolete = SubscriptionImportResult(warnings: ['已切换到其他选择']);

  Future<SubscriptionImportResult> _select(
    Future<SubscriptionImportResult> Function() load, {
    String? url,
    bool refresh = false,
    int? operation,
  }) async {
    final id = operation ?? _beginSelection(busy: true);
    try {
      final result = await load();
      if (id != _operation) return _obsolete;
      if (!result.usable &&
          (refresh || url == null || result.multiRepo?.isMultiRepo != true)) {
        return result;
      }
      final keep = refresh && result.sites.any((s) => s.key == _activeSiteKey);
      _isSwitchingRepo = false;
      final applied = await _applyImportResult(result,
          subscriptionUrl: url,
          activateFirstSite: !keep,
          updateMultiRepo: true,
          scheduleHome: true);
      return id == _operation ? applied : _obsolete;
    } catch (_) {
      if (id != _operation) return _obsolete;
      rethrow;
    } finally {
      if (id == _operation && _isSwitchingRepo) {
        _isSwitchingRepo = false;
        notifyListeners();
      }
    }
  }

  Future<SubscriptionImportResult> importSubscription(String url) =>
      _select(() => _subscriptionLoader.loadFromUrl(url),
          url: HttpClient.normalizeUrl(url));

  Future<SubscriptionImportResult> importSubscriptionText(String rawText,
          {String? baseUrl}) =>
      _select(() => _subscriptionLoader.loadFromText(rawText, baseUrl: baseUrl),
          url: HttpClient.normalizeUrl(baseUrl ?? ''));

  Future<SubscriptionImportResult?> refreshSubscription() async {
    final current = _multiRepoConfig;
    final url = current?.rootUrl ?? _subscriptionUrl;
    if (url.isEmpty) return null;
    _inspections.clear();
    return _select(
        () => _subscriptionLoader.loadFromUrl(
              url,
              preferredStoreHouseUrl: current?.activeStoreHouseUrl,
              preferredStoreHouseName: current?.activeStoreHouseName,
              preferredRouteUrl: current?.activeRouteUrl,
              preferredRouteName: current?.activeRouteName,
            ),
        url: url,
        refresh: true);
  }

  Future<StoreHouseInspectionResult> inspectStoreHouse(
      int storeHouseIndex) async {
    final current = _multiRepoConfig;
    if (current == null) throw RangeError('无效的仓库索引: $storeHouseIndex');
    final sh = current.storeHouses[storeHouseIndex];
    final cached = _inspections[sh.url];
    if (cached != null) return cached;
    final id = _operation;
    final inspected = await _subscriptionLoader.inspectStoreHouse(sh);
    if (id == _operation &&
        identical(current, _multiRepoConfig) &&
        (inspected.hasRoutes || inspected.directResult?.usable == true)) {
      _inspections[sh.url] = inspected;
    }
    return inspected;
  }

  // Keep the intent alive even when the dialog closes during inspection.
  Future<StoreHouseInspectionResult> openStoreHouse(int index) async {
    final sh = _multiRepoConfig!.storeHouses[index];
    final id = _beginSelection(busy: true);
    try {
      final inspected = await inspectStoreHouse(index);
      if (id != _operation) {
        return StoreHouseInspectionResult(
            storeHouse: sh, directResult: _obsolete);
      }
      if (inspected.hasRoutes) return inspected;
      final result = await _select(
          () async => _warehouseResult(
              index,
              inspected.directResult ??
                  const SubscriptionImportResult(warnings: ['该仓库未包含有效站源'])),
          operation: id);
      return StoreHouseInspectionResult(storeHouse: sh, directResult: result);
    } catch (_) {
      if (id == _operation) rethrow;
      return StoreHouseInspectionResult(storeHouse: sh, directResult: _obsolete);
    } finally {
      if (id == _operation && _isSwitchingRepo) {
        _isSwitchingRepo = false;
        notifyListeners();
      }
    }
  }

  SubscriptionImportResult _warehouseResult(
      int index, SubscriptionImportResult result) {
    final current = _multiRepoConfig!;
    final sh = current.storeHouses[index];
    return result.withSelection(result.usable
        ? current.copyWith(
            activeStoreHouseIndex: index,
            activeStoreHouseName: sh.name,
            activeStoreHouseUrl: sh.url,
            routes: const [],
            activeRouteIndex: -1,
            activeRouteName: '',
            activeRouteUrl: '',
          )
        : current);
  }

  Future<SubscriptionImportResult> switchStoreHouse(
    int storeHouseIndex, {
    int? preferredRouteIndex,
  }) =>
      _select(() async {
        final id = _operation;
        final inspected = await inspectStoreHouse(storeHouseIndex);
        if (id != _operation) return _obsolete;
        final routes = inspected.routes;
        if (routes.isEmpty) {
          return _warehouseResult(
              storeHouseIndex,
              inspected.directResult ??
                  const SubscriptionImportResult(warnings: ['该仓库未包含有效站源']));
        }
        final warnings = <String>[];
        var skipped = 0;
        var skippedPython = 0;
        if (preferredRouteIndex != null) {
          RangeError.checkValidIndex(preferredRouteIndex, routes);
        }
        final indices = preferredRouteIndex == null
            ? Iterable<int>.generate(routes.length)
            : [preferredRouteIndex];
        for (final index in indices) {
          final route = routes[index];
          try {
            final result =
                await _loadRoute(route, index, routes, storeHouseIndex);
            if (id != _operation) return _obsolete;
            if (result.usable) {
              return result.withSelection(result.multiRepo,
                  messages: [...warnings, ...result.warnings],
                  skippedPython: skippedPython + result.skippedPythonCount);
            }
            skipped += result.skippedJarCount;
            skippedPython += result.skippedPythonCount;
            warnings.addAll(result.warnings);
          } on Exception catch (e) {
            if (id != _operation) return _obsolete;
            warnings.add(
                '线路「${route.name}」加载失败：${HttpClient.redactCredentialsInText('$e')}');
          }
        }
        return SubscriptionImportResult(
            warnings: warnings,
            skippedJarCount: skipped,
            skippedPythonCount: skippedPython,
            multiRepo: _multiRepoConfig);
      });

  Future<SubscriptionImportResult> _loadRoute(RepoRouteItem route, int index,
      List<RepoRouteItem> routes, int warehouse) async {
    final current = _multiRepoConfig!;
    final sh = warehouse >= 0 ? current.storeHouses[warehouse] : null;
    final loaded = await _subscriptionLoader.loadFromUrl(route.url,
        depth: sh == null ? 1 : 2);
    if (!loaded.usable) return loaded.withSelection(current);
    return loaded.withSelection(current.copyWith(
      activeStoreHouseIndex: warehouse,
      activeStoreHouseName: sh?.name ?? '',
      activeStoreHouseUrl: sh?.url ?? '',
      routes: routes,
      activeRouteIndex: index,
      activeRouteName: route.name,
      activeRouteUrl: route.url,
    ));
  }

  Future<SubscriptionImportResult> switchRepoRoute(
    RepoRouteItem route, {
    int? routeIndex,
    StoreHouseItem? storeHouse,
    int? storeHouseIndex,
    List<RepoRouteItem>? routesOverride,
  }) =>
      _select(() {
        final current = _multiRepoConfig;
        if (current == null) throw StateError('当前不是多仓订阅，无法切换线路');
        final routes = routesOverride ?? current.routes;
        final index = routeIndex != null &&
                routeIndex >= 0 &&
                routes.elementAtOrNull(routeIndex)?.url == route.url
            ? routeIndex
            : routes.indexWhere((r) => r.url == route.url);
        if (index < 0) throw StateError('线路清单已变更，请重新选择');
        final warehouse = storeHouse == null
            ? storeHouseIndex ?? current.activeStoreHouseIndex
            : current.storeHouses.indexWhere((s) => s.url == storeHouse.url);
        if (storeHouse != null && warehouse < 0) {
          throw StateError('仓库清单已变更，请重新选择');
        }
        return _loadRoute(route, index, routes, warehouse);
      });

  Future<void> applySubscriptionResult(
    SubscriptionImportResult result, {
    String? subscriptionUrl,
    bool activateFirstSite = false,
    bool updateMultiRepo = false,
  }) {
    _beginSelection();
    return _applyImportResult(result,
        subscriptionUrl: subscriptionUrl,
        activateFirstSite: activateFirstSite,
        updateMultiRepo: updateMultiRepo);
  }

  Future<void> applyMergedBuiltinSubscription({
    required List<SiteConfig> sites,
    List<LiveSourceConfig>? lives,
    String? subscriptionUrl,
  }) =>
      _applyImportResult(
          SubscriptionImportResult(sites: sites, lives: lives ?? const []),
          subscriptionUrl: subscriptionUrl,
          builtin: true);

  /// Adds or replaces a single custom site manually.
  Future<void> addCustomSite(SiteConfig site) async {
    if (_sites.isNotEmpty && mapEquals(_sites.first.toJson(), site.toJson())) {
      return;
    }
    final updated = List<SiteConfig>.from(_sites)
      ..removeWhere((s) => s.key == site.key);
    updated.insert(0, site);
    _beginSelection();
    final old = activeSourceId;
    _sites = List.unmodifiable(updated);
    _catalogChanged();
    if (DoubanDiscoveryEngine.isDoubanSiteKey(_activeSiteKey) ||
        _activeSiteKey.isEmpty) {
      _activeSiteKey = site.key;
    }
    if (old != activeSourceId) _resetHome();
    await _publish(
        cleanup: _catvodJsEngine.stopUnusedCatPawBundles(
            keepBundleUrls: _extractCatPawBundleUrls(_sites)));
  }

  Future<void> addCustomLiveSource(LiveSourceConfig source) async {
    final normalized = LiveSourceConfig(
      name: source.name.trim().isNotEmpty ? source.name.trim() : '自定义直播源',
      url: source.url.trim(),
    );
    final updated = List<LiveSourceConfig>.from(_liveSources);
    final existingIdx = updated.indexWhere((l) => l.url == normalized.url);
    if (existingIdx >= 0) {
      updated[existingIdx] = normalized;
    } else {
      updated.add(normalized);
    }
    _lastImportedLiveUrl = normalized.url;
    if (_replaceLives(updated)) await _publish();
  }

  /// Fetches and validates a remote M3U / TXT live playlist [url] BEFORE
  /// persisting, ensuring unreachable URLs or empty playlists fail fast with a
  /// clear [FormatException] instead of silently adding broken sources.
  Future<({LiveSourceConfig source, List<LiveGroup> groups, int channelCount})>
      importLivePlaylistUrl(
    String url, {
    String name = '',
  }) async {
    final trimmedUrl = url.trim();
    final uri = Uri.tryParse(trimmedUrl);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        trimmedUrl.contains(RegExp(r'\s'))) {
      throw const FormatException('直播源链接必须是有效的 http:// 或 https:// 地址');
    }

    final parsedGroups = await _liveEngine.fetchFromUrl(trimmedUrl);
    final validGroups = LiveEngine.filterValidGroups(parsedGroups);
    final channelCount =
        validGroups.fold<int>(0, (sum, g) => sum + g.channels.length);
    if (validGroups.isEmpty || channelCount == 0) {
      throw const FormatException('该链接未解析到有效的 M3U 或 TXT 直播频道');
    }

    final resolvedName = _resolveLiveSourceName(
      explicitName: name,
      url: trimmedUrl,
      groups: validGroups,
      isM3u: false,
    );
    final config = LiveSourceConfig(name: resolvedName, url: trimmedUrl);
    await addCustomLiveSource(config);
    return (
      source: config,
      groups: validGroups,
      channelCount: channelCount,
    );
  }

  /// Validates raw M3U (`#EXTM3U`/`#EXTINF`) or TVBox TXT (`频道名,url`/`#genre#`)
  /// text, atomically persists it under `<ApplicationSupportDirectory>/pushed_lives/`,
  /// deduplicates identical playlists, and notifies listeners for instant UI refresh.
  Future<
      ({
        LiveSourceConfig source,
        List<LiveGroup> groups,
        int channelCount,
        bool isM3u,
      })> importLivePlaylistText(
    String rawContent, {
    String name = '',
  }) async {
    final trimmed = rawContent.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('直播源文本内容不能为空');
    }
    final parsed = await _liveEngine.parseValidatedAsync(trimmed);
    if (parsed.groups.isEmpty || parsed.channelCount == 0) {
      throw const FormatException(
        '未识别到有效的 M3U 或 TXT 直播频道，请确认包含 #EXTM3U/#EXTINF 或「频道名,直播地址」格式',
      );
    }

    final localUrl = await storage.saveLocalLivePlaylist(
      trimmed,
      isM3u: parsed.isM3u,
    );
    final resolvedName = _resolveLiveSourceName(
      explicitName: name,
      url: '',
      groups: parsed.groups,
      isM3u: parsed.isM3u,
    );
    final config = LiveSourceConfig(name: resolvedName, url: localUrl);
    await addCustomLiveSource(config);
    return (
      source: config,
      groups: parsed.groups,
      channelCount: parsed.channelCount,
      isM3u: parsed.isM3u,
    );
  }

  static String _resolveLiveSourceName({
    required String explicitName,
    required String url,
    required List<LiveGroup> groups,
    required bool isM3u,
  }) {
    final cleaned = explicitName.trim();
    if (cleaned.isNotEmpty) return cleaned;

    if (url.isNotEmpty) {
      final uri = Uri.tryParse(url);
      if (uri != null) {
        final seg = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : '';
        final stripped = seg.replaceFirst(RegExp(r'\.(m3u8?|txt)$', caseSensitive: false), '').trim();
        if (stripped.isNotEmpty && stripped.length <= 28) {
          return stripped;
        }
        if (uri.host.isNotEmpty) {
          return '直播源 · ${uri.host}';
        }
      }
    }

    if (groups.isNotEmpty &&
        groups.first.name.trim().isNotEmpty &&
        groups.first.name.trim() != '默认分组') {
      return '扫码直播 · ${groups.first.name.trim()}';
    }
    return isM3u ? '扫码直播源 (M3U)' : '扫码直播源 (TXT)';
  }

  Future<void> removeSite(String siteKey) async {
    final updated = List<SiteConfig>.from(_sites)
      ..removeWhere((s) => s.key == siteKey);
    if (updated.length == _sites.length) return;
    _beginSelection();
    _sites = List.unmodifiable(updated);
    _catalogChanged();
    if (_activeSiteKey == siteKey) {
      _activeSiteKey =
          _sites.isNotEmpty ? _sites.first.key : DoubanDiscoveryEngine.siteKey;
      _resetHome();
    }
    await _publish(
        cleanup: _catvodJsEngine.stopUnusedCatPawBundles(
            keepBundleUrls: _extractCatPawBundleUrls(_sites)));
  }

  Future<void> removeLiveSource(String url) async {
    final updated = List<LiveSourceConfig>.from(_liveSources)
      ..removeWhere((l) => l.url == url);
    if (!_replaceLives(updated)) return;
    await _publish();
    if (StorageService.isLocalLiveSourceUrl(url)) {
      await storage.deleteLocalLivePlaylist(url);
    }
  }

  /// Suggests Chinese movie/TV titles for Pinyin-initial queries (e.g. `QYN`),
  /// combining loaded Douban/site catalogs, history, favorites, and live
  /// public suggest endpoints.
  Future<List<String>> suggestTitles(String query, {int limit = 8}) async {
    final candidates = <String>[
      for (final item in _homeData.items) item.title,
    ];
    if (storage.isInitialized) {
      for (final item in storage.getWatchHistory()) {
        candidates.add(item.title);
      }
      for (final item in storage.getFavorites()) {
        candidates.add(item.title);
      }
      candidates.addAll(storage.getSearchHistory());
      final doubanSnap =
          await storage.readHomeSnapshot(DoubanDiscoveryEngine.siteKey);
      if (doubanSnap != null) {
        for (final item in doubanSnap.items) {
          candidates.add(item.title);
        }
      }
    }
    return _pinyinSuggest.suggest(
      query,
      localTitles: candidates,
      limit: limit,
    );
  }

  /// Convenience alias for [aggregateSearch].
  Stream<SearchChunk> searchStream(
    String keyword, {
    int concurrency = 4,
    List<SiteConfig>? sitesOverride,
  }) =>
      aggregateSearch(
        keyword,
        concurrency: concurrency,
        sitesOverride: sitesOverride,
      );

  Future<void> setActiveSite(String siteKey, {bool refreshHome = true}) async {
    if (siteKey == _activeSiteKey && !_homeData.isEmpty && !refreshHome) return;
    _beginSelection();
    _activeSiteKey = siteKey;
    _resetHome();
    final request = _homeRequest;
    final site = activeSite!;
    final persisted = _publish();
    final cached = await _cachedHome(site);
    if (request == _homeRequest && site.sourceId == activeSourceId) {
      if (cached != null) _homeData = cached;
      if (refreshHome) {
        await loadHome(forceRefresh: true);
      } else if (cached != null) {
        notifyListeners();
      }
    }
    await persisted;
  }

  void _resetHome() {
    _homeRequest++;
    _isLoadingHome = false;
    _homeData = const HomePageData();
    _homeError = '';
  }

  String? _owner(SiteConfig site) =>
      DoubanDiscoveryEngine.isDoubanSiteKey(site.key) ? null : site.sourceId;

  Future<HomePageData?> _cachedHome(SiteConfig site) =>
      storage.readHomeSnapshot(site.key, sourceId: _owner(site));

  Future<HomePageData> loadHome({bool forceRefresh = false}) async {
    final site = activeSite!;
    final request = ++_homeRequest;
    final source = site.sourceId;
    bool current() => request == _homeRequest && source == activeSourceId;
    _isLoadingHome = true;
    _homeError = '';
    notifyListeners();
    try {
      if (!forceRefresh && _homeData.isEmpty) {
        final cached = await _cachedHome(site);
        if (!current()) return _homeData;
        if (cached != null && !cached.isEmpty) {
          _homeData = cached;
          notifyListeners();
        }
      }
      final HomePageData fresh;
      if (DoubanDiscoveryEngine.isDoubanSiteKey(site.key)) {
        fresh = await _doubanDiscovery.fetchHome();
      } else if (site.type == SiteType.catvodJs) {
        fresh = await _catvodJsEngine.fetchHome(site);
      } else if (site.type == SiteType.panHtml) {
        fresh = await _panSiteEngine.fetchHome(site);
      } else {
        fresh = await _cmsEngine.fetchHome(site);
      }
      if (current() && !fresh.isEmpty) {
        _homeData = fresh;
        await storage.writeHomeSnapshot(site.key, fresh,
            sourceId: _owner(site));
      }
      return _homeData;
    } catch (e) {
      if (current()) {
        _homeError =
            '加载站源「${site.name}」首页失败: ${HttpClient.redactCredentialsInText('$e')}';
      }
      return _homeData;
    } finally {
      if (current()) {
        _isLoadingHome = false;
        notifyListeners();
      }
    }
  }

  Future<List<BrowseFilterGroup>> loadCategoryFilters(
    VodCategory category, {
    SiteConfig? siteOverride,
  }) async {
    final site = siteOverride ?? activeSite;
    if (site == null) return BrowseFilterSelection.defaultGroups;
    if (site.type == SiteType.catvodJs &&
        !DoubanDiscoveryEngine.isDoubanSiteKey(site.key)) {
      final groups = _catvodJsEngine.getCategoryFilters(site.key, category.typeId);
      if (groups.isNotEmpty) return groups;
      if (category.filters.isNotEmpty) {
        return [
          for (final entry in category.filters.entries)
            BrowseFilterGroup(
              key: entry.key,
              label: entry.key,
              options: [
                for (final opt in entry.value)
                  BrowseFilterOption(
                    label: opt['n'] ?? opt['name'] ?? '',
                    value: opt['v'] ?? opt['value'] ?? '',
                  ),
              ],
            ),
        ];
      }
      return BrowseFilterSelection.defaultGroups;
    }
    if (site.type == SiteType.panHtml &&
        !DoubanDiscoveryEngine.isDoubanSiteKey(site.key)) {
      return _panSiteEngine.fetchCategoryFilters(
        site,
        category.typeId,
        showUrl: category.showUrl,
      );
    }
    return BrowseFilterSelection.defaultGroups;
  }

  Future<List<VodItem>> loadCategory(
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
    SiteConfig? siteOverride,
  }) async {
    final site = siteOverride ?? activeSite;
    if (site == null) return const [];
    if (DoubanDiscoveryEngine.isDoubanSiteKey(site.key)) {
      return _doubanDiscovery.fetchCategory(
        typeId,
        page: page,
        filters: filters,
      );
    }
    if (site.type == SiteType.catvodJs) {
      return _catvodJsEngine.fetchCategory(
        site,
        typeId,
        page: page,
        filters: filters,
      );
    }
    if (site.type == SiteType.panHtml) {
      return _panSiteEngine.fetchCategory(
        site,
        typeId,
        page: page,
        filters: filters,
      );
    }
    return _cmsEngine.fetchCategory(
      site,
      typeId,
      page: page,
      filters: filters,
    );
  }

  /// Fetches complete detail info for [item]. When [expandPanShares] is true,
  /// any unexpanded Quark / UC share link episode is automatically expanded
  /// into its full sorted episode list.
  Future<VodItem> loadDetail(
    VodItem item, {
    bool expandPanShares = true,
  }) async {
    final site = _findSiteByKey(item.siteKey);
    VodItem detailed = item;
    if (site != null) {
      final fetched = switch (site.type) {
        SiteType.catvodJs => await _catvodJsEngine.fetchDetail(
          site,
          item.id,
          fallbackTitle: item.title,
        ),
        SiteType.panHtml => await _panSiteEngine.fetchDetail(site, item.id),
        SiteType.cmsJson || SiteType.cmsXml =>
          await _cmsEngine.fetchDetail(site, item.id),
      };
      if (fetched != null) {
        detailed = fetched.copyWith(
          title: fetched.title.isNotEmpty ? fetched.title : item.title,
          posterUrl:
              fetched.posterUrl.isNotEmpty ? fetched.posterUrl : item.posterUrl,
          remarks: fetched.remarks.isNotEmpty ? fetched.remarks : item.remarks,
        );
      }
    }

    if (!expandPanShares || detailed.playSources.isEmpty) {
      return detailed;
    }

    final expandedSources = <PlaySource>[];
    for (final source in detailed.playSources) {
      final expandedEpisodes = <PlayEpisode>[];
      for (final ep in source.episodes) {
        if (ep.isPanLink && !ep.isExpandedPanFile) {
          try {
            final children = await _panResolver.expandShareEpisodes(ep);
            expandedEpisodes.addAll(children);
          } catch (_) {
            // Keep unexpanded share link so user still sees it and gets a clear message on play.
            expandedEpisodes.add(ep);
          }
        } else {
          expandedEpisodes.add(ep);
        }
      }
      expandedSources.add(source.copyWith(episodes: expandedEpisodes));
    }

    return detailed.copyWith(playSources: expandedSources);
  }

  static const List<String> _cloudDriveDirectHostSuffixes = [
    'quark.cn',
    'uc.cn',
    'ucweb.com',
    'baidupcs.com',
    'pcs.baidu.com',
    'pan.baidu.com',
    'aliyundrive.com',
    'alipan.com',
  ];

  /// Returns `true` when [url] points directly to a known domestic cloud-drive
  /// download/CDN host (e.g. `*.pds.quark.cn`, `drive.uc.cn`, `*.pcs.baidu.com`)
  /// returned directly by a CatVod spider so it is automatically accelerated
  /// through [LocalStreamProxy] instead of single-connection `libmpv` direct.
  static bool isCloudDriveDirectStreamUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    final host = uri.host.trim().toLowerCase();
    if (host.isEmpty) return false;
    for (final suffix in _cloudDriveDirectHostSuffixes) {
      if (host == suffix || host.endsWith('.$suffix')) {
        return true;
      }
    }
    return false;
  }

  Future<PlayableStream> resolveEpisodeStream(
    PlayEpisode episode, {
    String? siteKey,
    String? playFlag,
  }) async {
    final unwrappedUrl = CmsSourceEngine.unwrapPushUrl(episode.url);
    final directPan = PanResolver.parsePanUrl(
      unwrappedUrl,
      fallbackPasscode: episode.passcode,
    );
    if (directPan != null) {
      return _panResolver.resolvePlayableStream(
        episode.copyWith(
          url: directPan.canonicalUrl,
          passcode: directPan.passcode,
          panProvider: directPan.provider.id,
        ),
      );
    }

    final effectiveSiteKey =
        (siteKey != null && siteKey.trim().isNotEmpty) ? siteKey.trim() : episode.siteKey;
    final site = effectiveSiteKey.isNotEmpty ? _findSiteByKey(effectiveSiteKey) : null;
    if (site != null && site.type == SiteType.catvodJs) {
      final effectiveFlag =
          (playFlag != null && playFlag.trim().isNotEmpty) ? playFlag.trim() : episode.playFlag;
      final playRes = await _catvodJsEngine.resolvePlay(
        site,
        flag: effectiveFlag,
        id: unwrappedUrl,
      );
      final resolvedPan = PanResolver.parsePanUrl(
        playRes.url,
        fallbackPasscode: episode.passcode,
      );
      if (resolvedPan != null) {
        return _panResolver.resolvePlayableStream(
          PlayEpisode(
            name: episode.name,
            url: resolvedPan.canonicalUrl,
            passcode: resolvedPan.passcode,
            panProvider: resolvedPan.provider.id,
            siteKey: site.key,
            playFlag: effectiveFlag,
          ),
        );
      }
      if (playRes.url.isNotEmpty) {
        final directCloudStream = isCloudDriveDirectStreamUrl(playRes.url);
        final enrichedVariants = playRes.variants
            .map(
              (v) => (v.useLocalProxy || isCloudDriveDirectStreamUrl(v.url))
                  ? (v.useLocalProxy ? v : v.copyWith(useLocalProxy: true))
                  : v,
            )
            .toList();
        return PlayableStream(
          url: playRes.url,
          headers: playRes.headers,
          title: episode.name,
          variants: enrichedVariants,
          subtitles: playRes.subtitles,
          useLocalProxy: directCloudStream,
        );
      }
    }

    return _panResolver.resolvePlayableStream(episode);
  }

  Future<List<LiveGroup>> loadLivePlaylist(LiveSourceConfig source) async {
    final rawGroups = StorageService.isLocalLiveSourceUrl(source.url)
        ? await _liveEngine.parseAsync(
            await storage.readLocalLivePlaylist(source.url),
          )
        : await _liveEngine.fetchFromUrl(source.url);
    return LiveEngine.filterValidGroups(rawGroups);
  }

  /// Concurrent multi-site real-time aggregate search.
  /// Pan / Wogg cloud-drive sites are ALWAYS scheduled first and marked with
  /// `isPanSite: true` so the UI keeps them pinned at the top of search results.
  Stream<SearchChunk> aggregateSearch(
    String keyword, {
    int concurrency = 4,
    List<SiteConfig>? sitesOverride,
  }) {
    return SearchPosterIndex().search(this, keyword,
        concurrency: concurrency, sitesOverride: sitesOverride);
  }

  Stream<SearchChunk> _search(String keyword, SearchPosterIndex posters,
      int concurrency, List<SiteConfig>? sitesOverride) {
    final kw = keyword.trim();
    if (kw.isEmpty || concurrency < 1) {
      return const Stream<SearchChunk>.empty();
    }

    final preferPanFirst = hasCloudDriveBound;
    final candidates = _sortSitesForSearch(
      (sitesOverride ?? _sites)
          .where(
            (s) =>
                s.enabled &&
                s.searchable &&
                !DoubanDiscoveryEngine.isDoubanSiteKey(s.key),
          )
          .toList(),
      panFirst: preferPanFirst,
    );

    if (candidates.isEmpty) {
      return const Stream<SearchChunk>.empty();
    }

    final wogg = Queue<SiteConfig>();
    final pan = Queue<SiteConfig>();
    final normal = Queue<SiteConfig>();
    for (final site in candidates) {
      if (isWoggPrioritySite(siteName: site.name, siteKey: site.key)) {
        wogg.add(site);
      } else {
        (isPanPrioritySite(site) ? pan : normal).add(site);
      }
    }
    // With two slots, keep one open for an instant-play site even when
    // cloud sources are pinned first in the results.
    final groups = preferPanFirst && concurrency != 2
        ? [wogg, pan, normal]
        : [wogg, normal, pan];
    var turn = 0;
    SiteConfig? nextSite() {
      for (var i = 0; i < groups.length; i++) {
        final group = groups[turn++ % groups.length];
        if (group.isNotEmpty) return group.removeFirst();
      }
      return null;
    }

    final controller = StreamController<SearchChunk>();
    final active = <SearchRequest>{};
    void stop() {
      _searches.remove(stop);
      for (final request in active) {
        request.cancel();
      }
      controller.close();
    }

    Future<void> worker() async {
      while (!controller.isClosed) {
        final site = nextSite();
        if (site == null) return;
        final request = SearchRequest();
        active.add(request);
        final isPan = isPanPrioritySite(site) ||
            isWoggPrioritySite(siteName: site.name, siteKey: site.key);
        try {
          final raw = await request.run(
              () => switch (site.type) {
                    SiteType.catvodJs => _catvodJsEngine.search(site, kw),
                    SiteType.panHtml => _panSiteEngine.search(site, kw),
                    SiteType.cmsJson ||
                    SiteType.cmsXml =>
                      _cmsEngine.search(site, kw),
                  },
              shared: site.type == SiteType.catvodJs);
          if (controller.isClosed) return;
          controller.add(SearchChunk(
            siteKey: site.key,
            siteName: site.name,
            isPanSite: isPan,
            items: posters.add(raw),
          ));
        } catch (e) {
          if (controller.isClosed) return;
          controller.add(SearchChunk(
            siteKey: site.key,
            siteName: site.name,
            isPanSite: isPan,
            error: e.toString(),
          ));
        } finally {
          active.remove(request);
        }
      }
    }

    final revision = _catalogRevision;
    controller.onListen = () async {
      if (_disposed || revision != _catalogRevision) return stop();
      _searches.add(stop);
      await Future.wait(List.generate(
        concurrency.clamp(1, candidates.length),
        (_) => worker(),
      ));
      if (controller.isClosed) return;
      _searches.remove(stop);
      controller.add(const SearchChunk(
        siteKey: '',
        siteName: '',
        isPanSite: false,
        completed: true,
      ));
      await controller.close();
    };
    controller.onCancel = () {
      if (!controller.isClosed) stop();
    };
    return controller.stream;
  }

  /// Canonical normalized title key used to match sibling entries of the same
  /// movie/series across sites (e.g. `小城良方（臻彩）` and `小城良方` both map
  /// to `小城良方`).
  static String posterLookupKey(String rawTitle) {
    final cleaned = TitleCleaner.cleanTitle(rawTitle);
    return TitleCleaner.normalizeKey(cleaned.isNotEmpty ? cleaned : rawTitle);
  }

  static int _posterQualityScore(String url) {
    final lower = url.toLowerCase();
    if (lower.contains('doubanio.com') || lower.contains('tmdb.org')) {
      return 3;
    }
    if (lower.contains('gimg0.baidu.com') ||
        lower.contains('gimg1.baidu.com') ||
        lower.contains('gimg2.baidu.com')) {
      return 1;
    }
    return 2;
  }

  static bool _isUsablePosterUrl(String url, Set<String> blockedUrls) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return false;
    if (blockedUrls.contains(trimmed)) return false;
    return !PosterUrlSanitizer.isPlaceholderUrl(trimmed);
  }

  /// Borrows valid posters among sibling items sharing the same cleaned title
  /// (plus optional [externalPosters], e.g. Douban fallback URLs), while
  /// replacing any empty, placeholder, or runtime-failed ([blockedUrls]) URL.
  static List<VodItem> backfillMissingPostersInItems(
    List<VodItem> items, {
    Set<String> blockedUrls = const {},
    Map<String, String> externalPosters = const {},
  }) {
    if (items.isEmpty) return items;

    final bestByKey = <String, String>{};
    void registerCandidate(String key, String rawUrl) {
      if (key.isEmpty) return;
      final url = PosterUrlSanitizer.sanitize(rawUrl);
      if (url.isEmpty || blockedUrls.contains(url)) return;
      final existing = bestByKey[key];
      if (existing == null ||
          _posterQualityScore(url) > _posterQualityScore(existing)) {
        bestByKey[key] = url;
      }
    }

    for (final entry in externalPosters.entries) {
      registerCandidate(entry.key, entry.value);
    }
    for (final item in items) {
      if (_isUsablePosterUrl(item.posterUrl, blockedUrls)) {
        registerCandidate(posterLookupKey(item.title), item.posterUrl);
      }
    }

    var changed = false;
    final out = <VodItem>[];
    for (final item in items) {
      final usable = _isUsablePosterUrl(item.posterUrl, blockedUrls);
      if (usable) {
        out.add(item);
        continue;
      }
      final key = posterLookupKey(item.title);
      final borrowed = bestByKey[key] ?? '';
      if (borrowed != item.posterUrl) {
        changed = true;
        out.add(item.copyWith(posterUrl: borrowed));
      } else {
        out.add(item);
      }
    }
    return changed ? out : items;
  }

  /// Cross-chunk sibling poster backfill for aggregated search results:
  /// whenever any card has an empty, placeholder, or runtime-broken poster URL,
  /// it inherits the best valid poster from any same-title entry across all
  /// accumulated [chunks] (or [externalPosters] from Douban fallback).
  static List<SearchChunk> backfillMissingPosters(
    List<SearchChunk> chunks, {
    Set<String> blockedUrls = const {},
    Map<String, String> externalPosters = const {},
  }) {
    if (chunks.isEmpty) return chunks;

    final bestByKey = <String, String>{};
    void registerCandidate(String key, String rawUrl) {
      if (key.isEmpty) return;
      final url = PosterUrlSanitizer.sanitize(rawUrl);
      if (url.isEmpty || blockedUrls.contains(url)) return;
      final existing = bestByKey[key];
      if (existing == null ||
          _posterQualityScore(url) > _posterQualityScore(existing)) {
        bestByKey[key] = url;
      }
    }

    for (final entry in externalPosters.entries) {
      registerCandidate(entry.key, entry.value);
    }
    for (final chunk in chunks) {
      for (final item in chunk.items) {
        if (_isUsablePosterUrl(item.posterUrl, blockedUrls)) {
          registerCandidate(posterLookupKey(item.title), item.posterUrl);
        }
      }
    }

    var anyChanged = false;
    final updatedChunks = <SearchChunk>[];
    for (final chunk in chunks) {
      var chunkChanged = false;
      final updatedItems = <VodItem>[];
      for (final item in chunk.items) {
        final usable = _isUsablePosterUrl(item.posterUrl, blockedUrls);
        if (usable) {
          updatedItems.add(item);
          continue;
        }
        final key = posterLookupKey(item.title);
        final borrowed = bestByKey[key] ?? '';
        if (borrowed != item.posterUrl) {
          chunkChanged = true;
          updatedItems.add(item.copyWith(posterUrl: borrowed));
        } else {
          updatedItems.add(item);
        }
      }
      if (chunkChanged) {
        anyChanged = true;
        updatedChunks.add(
          SearchChunk(
            siteKey: chunk.siteKey,
            siteName: chunk.siteName,
            isPanSite: chunk.isPanSite,
            items: updatedItems,
            completed: chunk.completed,
            error: chunk.error,
          ),
        );
      } else {
        updatedChunks.add(chunk);
      }
    }
    return anyChanged ? updatedChunks : chunks;
  }

  /// Deterministically sorts accumulated search chunks:
  /// - `wogg` / `玩偶` priority pan sites ALWAYS pin #1 regardless of Cookie.
  /// - When [panFirst] is true (cloud drive bound): remaining pan sites next.
  /// - When [panFirst] is false (no cloud drive bound): instant-play CMS next.
  static List<SearchChunk> sortSearchChunks(
    List<SearchChunk> chunks, {
    bool panFirst = true,
  }) {
    final copy = List<SearchChunk>.from(chunks);
    copy.sort((a, b) {
      final woggA = isWoggPrioritySite(siteName: a.siteName, siteKey: a.siteKey);
      final woggB = isWoggPrioritySite(siteName: b.siteName, siteKey: b.siteKey);
      if (woggA != woggB) {
        return woggA ? -1 : 1;
      }
      if (a.isPanSite != b.isPanSite) {
        if (panFirst) {
          return a.isPanSite ? -1 : 1;
        }
        return a.isPanSite ? 1 : -1;
      }
      return 0;
    });
    return copy;
  }

  static bool isWoggPrioritySite({
    required String siteName,
    required String siteKey,
  }) {
    final lowerName = siteName.toLowerCase();
    final lowerKey = siteKey.toLowerCase();
    return lowerName.contains('玩偶') ||
        lowerKey.contains('wogg') ||
        lowerKey.contains('wanou');
  }

  static bool isPanPrioritySite(SiteConfig site) {
    return site.type == SiteType.panHtml ||
        TitleCleaner.isPanPreferredSite(site.name, site.key);
  }

  static bool _isUtilityOnlySite(SiteConfig site) {
    final low = '${site.key} ${site.name}'.toLowerCase();
    return low.contains('baseset') ||
        low.contains('配置') ||
        low.contains('update_date') ||
        low.contains('gengxin') ||
        low.contains('日期') ||
        low.contains('qrcode') ||
        low.contains('webdav');
  }

  static SiteConfig _pickInitialActiveSite(List<SiteConfig> sites) {
    final enabled = sites.where((s) => s.enabled).toList();
    final pool = enabled.isNotEmpty ? enabled : sites;
    for (final s in pool) {
      if (!_isUtilityOnlySite(s)) return s;
    }
    return pool.first;
  }

  Future<void> clearSubscription() async {
    _beginSelection();
    if (_sites.isNotEmpty) _catalogChanged();
    _sites = const [];
    _multiRepoConfig = null;
    _inspections.clear();
    _subscriptionUrl = '';
    _activeSiteKey = DoubanDiscoveryEngine.siteKey;
    _resetHome();
    await _publish(cleanup: _catvodJsEngine.clearCache());
  }

  static Set<String> _extractCatPawBundleUrls(Iterable<SiteConfig> sites) {
    final out = <String>{};
    for (final s in sites) {
      final parsed = CatPawBundleHost.parseBundleSiteUrl(s.apiUrl);
      if (parsed != null) {
        out.add(parsed.bundleUrl);
      }
    }
    return out;
  }

  _CatalogSnapshot get _snapshot => (
        url: _subscriptionUrl,
        manifest: _multiRepoConfig,
        sites: _sites,
        lives: _liveSources,
        activeKey: _activeSiteKey
      );
  _CatalogSnapshot? _written, _pending;
  Future<void>? _writing;

  Future<void> _drainWrites() async {
    try {
      while (_pending != null) {
        final next = _pending!;
        _pending = null;
        final last = _written;
        await Future.wait([
          if (last?.url != next.url) storage.setSubscriptionUrl(next.url),
          if (last?.manifest != next.manifest)
            storage.saveMultiRepoConfig(next.manifest),
          if (last?.sites != next.sites) storage.saveSites(next.sites),
          if (last?.lives != next.lives) storage.saveLiveSources(next.lives),
          if (last?.activeKey != next.activeKey)
            storage.setActiveSiteKey(next.activeKey),
        ]);
        _written = next;
      }
    } finally {
      _writing = null;
    }
  }

  Future<void> _publish(
      {Future<void>? cleanup, bool scheduleHome = false}) async {
    _pending = _snapshot;
    final persisted = _writing ??= _drainWrites();
    if (scheduleHome) {
      // loadHome publishes the new catalog and loading state together.
      unawaited(loadHome(forceRefresh: true));
    } else {
      notifyListeners();
    }
    if (cleanup == null) return persisted;
    await Future.wait([persisted, cleanup]);
  }

  bool _replaceLives(List<LiveSourceConfig> next) {
    if (_liveSources.length == next.length &&
        !next.asMap().entries.any((e) =>
            _liveSources[e.key].url != e.value.url ||
            _liveSources[e.key].name != e.value.name)) {
      return false;
    }
    _liveSources = List.unmodifiable(next);
    _liveSourcesRevision++;
    if (!_liveSources.any((l) => l.url == _lastImportedLiveUrl)) {
      _lastImportedLiveUrl = '';
    }
    return true;
  }

  Future<SubscriptionImportResult> _applyImportResult(
    SubscriptionImportResult result, {
    String? subscriptionUrl,
    bool activateFirstSite = false,
    bool updateMultiRepo = false,
    bool scheduleHome = false,
    bool builtin = false,
  }) async {
    final oldSource = activeSourceId;
    final selection = result.multiRepo;
    if (subscriptionUrl != null) {
      _subscriptionUrl = HttpClient.normalizeUrl(subscriptionUrl);
    }
    if (updateMultiRepo) {
      _inspections.clear();
      _multiRepoConfig = _freezeManifest(selection);
    }
    Future<void>? cleanup;
    final next = _sortSitesByOrder([
      for (final site in result.sites)
        if (!DoubanDiscoveryEngine.isDoubanSiteKey(site.key))
          if (builtin || !updateMultiRepo)
            site
          else
            site.copyWith(
                warehouseUrl: selection == null
                    ? ''
                    : selection.hasStoreHouses
                        ? selection.activeStoreHouseUrl
                        : selection.rootUrl,
                routeUrl: selection?.activeRouteUrl ?? _subscriptionUrl),
    ]);
    if (next.isNotEmpty) {
      if (next.length != _sites.length ||
          next.asMap().entries.any(
              (e) => !mapEquals(e.value.toJson(), _sites[e.key].toJson()))) {
        _sites = List.unmodifiable(next);
        _catalogChanged();
      }
      final keep = _extractCatPawBundleUrls(_sites);
      cleanup = builtin
          ? _catvodJsEngine.stopUnusedCatPawBundles(keepBundleUrls: keep)
          : _catvodJsEngine.clearCache(keepBundleUrls: keep);
      if (activateFirstSite) {
        _activeSiteKey = _pickInitialActiveSite(_sites).key;
      } else if (!_sites.any((s) => s.key == _activeSiteKey)) {
        _activeSiteKey = DoubanDiscoveryEngine.siteKey;
      }
      if (oldSource != activeSourceId) _resetHome();
    }
    final previous = _liveSources;
    final changed = result.lives.isNotEmpty && _replaceLives(result.lives);
    await _publish(
        cleanup: cleanup,
        scheduleHome: scheduleHome && next.isNotEmpty);
    if (changed) {
      final retained = _liveSources.map((l) => l.url).toSet();
      for (final live in previous) {
        if (StorageService.isLocalLiveSourceUrl(live.url) &&
            !retained.contains(live.url)) {
          await storage.deleteLocalLivePlaylist(live.url);
        }
      }
    }
    if (next.isNotEmpty || result.lives.isNotEmpty) {
      CrashBlackBox.instance.recordBreadcrumb('REPO', 'sites=${_sites.length} lives=${_liveSources.length}');
    }
    return next.length == result.sites.length
        ? result
        : result.withSelection(selection, effectiveSites: next);
  }

  SiteConfig? _findSiteByKey(String key) {
    for (final s in _sites) {
      if (s.key == key) return s;
    }
    return null;
  }

  static List<SiteConfig> _sortSitesByOrder(List<SiteConfig> list) {
    final copy = List<SiteConfig>.from(list);
    copy.sort((a, b) => a.order.compareTo(b.order));
    return copy;
  }

  static List<SiteConfig> _sortSitesForSearch(
    List<SiteConfig> list, {
    required bool panFirst,
  }) {
    final copy = List<SiteConfig>.from(list);
    copy.sort((a, b) {
      final woggA = isWoggPrioritySite(siteName: a.name, siteKey: a.key);
      final woggB = isWoggPrioritySite(siteName: b.name, siteKey: b.key);
      if (woggA != woggB) return woggA ? -1 : 1;
      final panA = isPanPrioritySite(a);
      final panB = isPanPrioritySite(b);
      if (panA != panB) {
        if (panFirst) return panA ? -1 : 1;
        return panA ? 1 : -1;
      }
      return a.order.compareTo(b.order);
    });
    return copy;
  }
}

/// Positions are stable within a site even when another group takes priority.
typedef _PosterSlot = ({List<VodItem> items, int index, String key});

class SearchPosterIndex {
  final _keys = <String, String>{};
  final _best = <String, String>{};
  final _choices = <String, Set<String>>{};
  final _pending = <String, List<_PosterSlot>>{};
  final _byUrl = <String, List<_PosterSlot>>{};
  final _blocked = <String>{};

  Stream<SearchChunk> search(SourceManager manager, String keyword,
          {int concurrency = 4, List<SiteConfig>? sitesOverride}) =>
      manager._search(keyword, this, concurrency, sitesOverride);

  bool needsPoster(String key) => _pending.containsKey(key);

  Iterable<MapEntry<String, VodItem>> get missing sync* {
    for (final entry in _pending.entries) {
      final slot = entry.value.first;
      yield MapEntry(entry.key, slot.items[slot.index]);
    }
  }

  List<VodItem> add(List<VodItem> raw) {
    final items = raw.toList(growable: false);
    final touched = <String>{};
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final key = _keys.putIfAbsent(
          item.title, () => SourceManager.posterLookupKey(item.title));
      final url = PosterUrlSanitizer.sanitize(item.posterUrl);
      final slot = (items: items, index: i, key: key);
      if (url.isNotEmpty && !_blocked.contains(url)) {
        _register(key, url);
        _assign(slot, url);
      } else {
        _assign(slot, '');
      }
      touched.add(key);
    }
    for (final key in touched) {
      _fill(key);
    }
    return items;
  }

  void _assign(_PosterSlot slot, String url) {
    final item = slot.items[slot.index];
    if (url != item.posterUrl) {
      slot.items[slot.index] = item.copyWith(posterUrl: url);
    }
    if (url.isNotEmpty) {
      (_byUrl[url] ??= []).add(slot);
    } else if (slot.key.isNotEmpty) {
      (_pending[slot.key] ??= []).add(slot);
    }
  }

  void _register(String key, String url) {
    if (key.isEmpty) return;
    (_choices[key] ??= {}).add(url);
    _consider(key, url);
  }

  void _consider(String key, String url) {
    final best = _best[key];
    if (best == null ||
        SourceManager._posterQualityScore(url) >
            SourceManager._posterQualityScore(best)) {
      _best[key] = url;
    }
  }

  bool _fill(String key) {
    final url = _best[key];
    if (url == null) return false;
    final waiting = _pending.remove(key);
    if (waiting == null) return false;
    for (final slot in waiting) {
      _assign(slot, url);
    }
    return true;
  }

  bool supply(String key, String raw) {
    final url = PosterUrlSanitizer.sanitize(raw);
    if (url.isEmpty || _blocked.contains(url)) return false;
    _register(key, url);
    return _fill(key);
  }

  bool reject(String url) {
    final affected = _byUrl.remove(url);
    if (affected == null) return false;
    _blocked.add(url);
    final keys = <String>{};
    for (final slot in affected) {
      keys.add(slot.key);
      _assign(slot, '');
    }
    for (final key in keys) {
      final choices = _choices[key];
      choices?.remove(url);
      if (_best[key] == url) {
        _best.remove(key);
        for (final other in choices!) {
          _consider(key, other);
        }
      }
      _fill(key);
    }
    return true;
  }
}
