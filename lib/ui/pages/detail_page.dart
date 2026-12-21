import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/cloud/pan_resolver.dart';
import '../../core/models/media_meta.dart';
import '../../core/models/playback_models.dart';
import '../../core/models/vod_item.dart';
import '../../core/sources/source_manager.dart';
import '../../core/utils/title_cleaner.dart';
import '../theme/cupo_theme.dart';
import '../widgets/cinema_backdrop.dart';
import '../widgets/episode_picker_widgets.dart';
import '../widgets/tv_focusable.dart';
import 'player_page.dart';

/// Full-bleed immersive detail page (zero mini-player window!) featuring
/// `CinemaBackdrop`, metadata & expandable synopsis, primary red Play/Resume
/// CTA, Favorite / Search-same-title / Reverse-order controls, route pills
/// with automatic cloud-drive share expansion, and paginated episode grid.
class DetailPage extends StatefulWidget {
  const DetailPage({
    super.key,
    required this.sourceManager,
    required this.initialItem,
    this.onSearchSameTitle,
    this.onOpenCloudSettings,
  });

  final SourceManager sourceManager;
  final VodItem initialItem;
  final ValueChanged<String>? onSearchSameTitle;
  final VoidCallback? onOpenCloudSettings;

  /// Resolves the cloud drive provider for a single episode.
  static PanProvider? detectPanProviderForEpisode(PlayEpisode ep) {
    switch (ep.panProvider.trim().toLowerCase()) {
      case 'quark':
        return PanProvider.quark;
      case 'uc':
        return PanProvider.uc;
      case 'baidu':
        return PanProvider.baidu;
    }
    return PanResolver.detectProvider(ep.url);
  }

  /// Resolves the cloud drive provider representing [source], if any.
  static PanProvider? detectPanProviderForSource(PlaySource source) {
    for (final ep in source.episodes) {
      final p = detectPanProviderForEpisode(ep);
      if (p != null) return p;
    }
    return _nameProvider(source.name);
  }

  static PanProvider? _nameProvider(String name) {
    final lower = name.toLowerCase();
    if (lower.contains('百度')) return PanProvider.baidu;
    if (lower.contains('夸克')) return PanProvider.quark;
    if (lower.contains('uc')) return PanProvider.uc;
    return null;
  }

  /// Formats an episode/resource chip with an unmistakable `[夸克]` / `[UC]` /
  /// `[百度]` source badge plus purified quality/episode spec so cluttered raw
  /// release names or bare `#1` labels never confuse the user.
  static String formatEpisodeChipLabel(
    PlayEpisode ep, {
    PlaySource? source,
    int index = 0,
    int maxLen = 34,
  }) {
    final provider = detectPanProviderForEpisode(ep) ??
        (source != null ? detectPanProviderForSource(source) : null);
    return _resolvedLabel(ep, provider, index, maxLen);
  }

  static String _resolvedLabel(
      PlayEpisode ep, PanProvider? provider, int index, int maxLen) {
    if (provider == null) {
      return _formatEpisodeLabel(ep.name, maxLen: maxLen);
    }

    final prefix = switch (provider) {
      PanProvider.quark => '[夸克]',
      PanProvider.uc => '[UC]',
      PanProvider.baidu => '[百度]',
    };
    final bodyMaxLen = (maxLen - prefix.length - 1).clamp(10, maxLen);
    final rawCandidate = _chooseCleanCandidate(ep, provider);
    final purified = _purifyPanResourceSpec(
      rawCandidate,
      index: index,
      maxLen: bodyMaxLen,
    );
    return '$prefix $purified';
  }

  static String _chooseCleanCandidate(PlayEpisode ep, PanProvider provider) {
    final name = ep.name.trim();
    final fileName = ep.panFileName.trim();
    final isGenericName = name.isEmpty ||
        RegExp(
          r'^(?:夸克|UC|百度)?(?:网盘)?\s*#?\d+$',
          caseSensitive: false,
        ).hasMatch(name) ||
        name == provider.displayName;
    if (isGenericName && fileName.isNotEmpty) return fileName;
    if (name.isNotEmpty) return name;
    return fileName;
  }

  static String _purifyPanResourceSpec(
    String raw, {
    required int index,
    required int maxLen,
  }) {
    var s = raw
        .replaceAll(RegExp(r'https?://\S+'), ' ')
        .replaceAll(
          RegExp(
            r'\.(?:mp4|mkv|avi|mov|flv|ts|m4v|webm|rmvb|wmv|mpg|mpeg|iso)$',
            caseSensitive: false,
          ),
          '',
        )
        .replaceAll(RegExp(r'[【\[](?:更多|关注|微信|资源|分享|首发|压制|字幕组)[^】\]]*[】\]]'), ' ')
        .replaceAll(
          RegExp(
            r'(?:百度网盘|夸克网盘|UC\s*网盘|网盘资源|转存观看|复制链接|立即下载)',
            caseSensitive: false,
          ),
          ' ',
        )
        .trim();

    if (s.isEmpty || RegExp(r'^#?\d+$').hasMatch(s)) {
      return '资源${index + 1}';
    }

    // Preserve full descriptive variety/dated cloud filenames (e.g.
    // `2026.10.29_第3期（下）加更版_4K`) so different editions under the same
    // episode never collapse into duplicate `第03集 · 4K` chips. Bare movie
    // qualifiers like `加长版`/`完整版` are excluded so movies such as
    // `指环王.2001.加长版.2160p.REMUX.mkv` still purify cleanly below.
    final isDescriptiveVariety = RegExp(
      r'(?:20\d{2}[.\-_]\d{1,2}[.\-_]\d{1,2}|第\s*\d+\s*期|正片|加更|沉浸|纯享|抢鲜|先导|幕后|衍生|花絮|未播|彩蛋|特辑|番外|会员版|直拍|陪看)',
    ).hasMatch(s);
    if (isDescriptiveVariety) {
      final cleanedVariety = s.replaceAll(RegExp(r'\s+'), ' ').trim();
      return _formatEpisodeLabel(cleanedVariety, maxLen: maxLen);
    }

    // Extract explicit episode marker (S01E01 / EP01 / E01 / 第01集 / SP01).
    String? epToken;
    final seMatch =
        RegExp(r'\b(S\d{1,2}E\d{1,3})\b', caseSensitive: false).firstMatch(s);
    if (seMatch != null) {
      epToken = seMatch.group(1)!.toUpperCase();
    } else {
      final zhEpMatch = RegExp(r'第\s*0*(\d{1,4})\s*[集话期]').firstMatch(s);
      if (zhEpMatch != null) {
        final numStr = zhEpMatch.group(1)!.padLeft(2, '0');
        epToken = '第$numStr集';
      } else {
        final eMatch = RegExp(
          r'(?:^|[\s._\-\[\(])(EP?\d{1,4}|SP\d{1,2}|OVA\d{1,2})(?:$|[\s._\-\]\)])',
          caseSensitive: false,
        ).firstMatch(s);
        if (eMatch != null) {
          epToken = eMatch.group(1)!.toUpperCase();
        }
      }
    }

    // Extract standardized quality & edition tags.
    final specs = <String>[];
    void addSpec(String tag) {
      if (!specs.contains(tag)) specs.add(tag);
    }

    final upper = s.toUpperCase();
    if (upper.contains('4K') || upper.contains('2160P')) {
      addSpec('4K');
    } else if (upper.contains('1080P')) {
      addSpec('1080P');
    } else if (upper.contains('720P')) {
      addSpec('720P');
    }

    if (s.contains('杜比视界') ||
        upper.contains('DOLBY VISION') ||
        RegExp(r'(?:^|[\s._\-])DV(?:$|[\s._\-])').hasMatch(upper)) {
      addSpec('杜比视界');
    }
    if (upper.contains('HDR10+')) {
      addSpec('HDR10+');
    } else if (upper.contains('HDR')) {
      addSpec('HDR');
    }
    if (s.contains('原盘') ||
        upper.contains('REMUX') ||
        upper.contains('BDMV')) {
      addSpec('原盘');
    } else if (s.contains('蓝光') || upper.contains('BLURAY')) {
      addSpec('蓝光');
    }
    if (upper.contains('60FPS') || s.contains('高帧率') || s.contains('高码')) {
      addSpec('高码');
    }
    if (s.contains('特效字幕')) {
      addSpec('特效字幕');
    } else if (s.contains('国粤双语') || s.contains('双语')) {
      addSpec('双语');
    } else if (s.contains('中字') || s.contains('内嵌字幕')) {
      addSpec('中字');
    }

    if (epToken != null) {
      if (specs.isEmpty) return epToken;
      return '$epToken · ${specs.take(2).join(' ')}';
    }

    if (specs.isNotEmpty) {
      // Preserve short edition qualifiers if present (e.g. IMAX / 导剪版).
      if (upper.contains('IMAX')) addSpec('IMAX');
      if (s.contains('导剪版') || s.contains('导演剪辑版')) addSpec('导剪版');
      if (s.contains('加长版')) addSpec('加长版');
      return _formatEpisodeLabel(specs.take(3).join(' '), maxLen: maxLen);
    }

    // No standard spec token matched (e.g. custom named folder/edition):
    // clean separators & release-group clutter into a concise readable label.
    final normalized = s
        .replaceAll(
          RegExp(
            r'\b(?:WEB-?DL|WEBRip|x26[45]|H\.?26[45]|HEVC|AVC|AAC|DDP?5\.1|Atmos|DTS(?:-HD)?)\b',
            caseSensitive: false,
          ),
          ' ',
        )
        .replaceAll(RegExp(r'[._]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (normalized.isEmpty) return '资源${index + 1}';
    return _formatEpisodeLabel(normalized, maxLen: maxLen);
  }

  /// Preserves both leading title and trailing quality/edition tokens when
  /// displaying long cloud-drive filenames so different 4K versions remain distinct.
  static String _formatEpisodeLabel(String raw, {int maxLen = 32}) {
    final s = raw.trim();
    if (s.length <= maxLen) return s;
    final head = (maxLen * 0.56).floor();
    final tail = maxLen - head - 1;
    if (head <= 4 || tail <= 4) return s;
    return '${s.substring(0, head)}…${s.substring(s.length - tail)}';
  }

  @override
  State<DetailPage> createState() => _DetailPageState();
}

/// One immutable route object owns one set of labels, in original order.
class EpisodeRouteLabels {
  EpisodeRouteLabels._(PlaySource source) {
    providers = source.episodes
        .map(DetailPage.detectPanProviderForEpisode)
        .toList(growable: false);
    requiredProviders = providers.nonNulls.toSet();
    provider =
        requiredProviders.firstOrNull ?? DetailPage._nameProvider(source.name);
    labels = List.generate(
        providers.length,
        (i) => DetailPage._resolvedLabel(
            source.episodes[i], providers[i] ?? provider, i, 160),
        growable: false);
    hasLongNames = EpisodePickerHelper.hasLongTitles(labels);
  }

  static final _cache = Expando<EpisodeRouteLabels>();
  factory EpisodeRouteLabels(PlaySource source) =>
      _cache[source] ??= EpisodeRouteLabels._(source);

  late final List<PanProvider?> providers;
  late final Set<PanProvider> requiredProviders;
  late final PanProvider? provider;
  late final List<String> labels;
  late final bool hasLongNames;

  int originalIndex(int displayIndex, bool reversed) =>
      reversed ? labels.length - 1 - displayIndex : displayIndex;
}

class _DetailPageState extends State<DetailPage> {
  static const int _pageChunkSize = 20;

  late VodItem _vod;
  MediaMeta? _meta;
  WatchHistoryItem? _history;
  bool _isFavorite = false;
  bool _isOpeningPlayer = false;
  bool _isLoadingDetail = true;
  String _detailError = '';
  bool _synopsisExpanded = false;
  bool _reversedOrder = false;
  int _selectedRouteIndex = 0;
  int _selectedChunkIndex = 0;

  @override
  void initState() {
    super.initState();
    _vod = _withOrderedRoutes(widget.initialItem);
    _refreshLocalState();
    _loadMetadataAndDetail();
  }

  void _refreshLocalState() {
    final storage = widget.sourceManager.storage;
    _history = storage.findWatchHistory(_vod.siteKey, _vod.id);
    _isFavorite = storage.isFavorite(_vod.siteKey, _vod.id);
    if (_history != null && _vod.playSources.isNotEmpty) {
      _selectedRouteIndex =
          _history!.routeIndex.clamp(0, _vod.playSources.length - 1);
    }
  }

  Future<void> _loadMetadataAndDetail() async {
    if (mounted) {
      setState(() {
        _isLoadingDetail = true;
        _detailError = '';
      });
    }
    final metaFuture = widget.sourceManager.mediaMetaService.fetchMeta(
      _vod.title,
      rawYear: _vod.year,
    );
    final detailFuture = widget.sourceManager.loadDetail(
      _vod,
      expandPanShares: true,
    );

    metaFuture.then((meta) {
      if (mounted && meta != null) {
        setState(() => _meta = meta);
      }
    }).catchError((_) {});

    try {
      final detailed = _withOrderedRoutes(await detailFuture);
      if (!mounted) return;
      setState(() {
        _vod = detailed;
        _isLoadingDetail = false;
        _detailError = '';
        if (_history != null && _vod.playSources.isNotEmpty) {
          _selectedRouteIndex =
              _history!.routeIndex.clamp(0, _vod.playSources.length - 1);
        } else {
          _selectedRouteIndex = 0;
        }
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoadingDetail = false;
          _detailError = '详情加载失败：$e';
        });
      }
    }
  }

  Future<void> _toggleFavorite() async {
    final added = await widget.sourceManager.storage.toggleFavorite(
      FavoriteItem(
        vodKey: _vod.vodKey,
        siteKey: _vod.siteKey,
        siteName: _vod.siteName,
        vodId: _vod.id,
        title: TitleCleaner.cleanTitle(_vod.title),
        posterUrl: _vod.posterUrl,
        remarks: _vod.remarks,
        year: _vod.year,
        addedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    if (!mounted) return;
    setState(() => _isFavorite = added);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(added ? '已加入我的片单' : '已从我的片单移除')),
    );
  }

  Future<void> _openPlayer({
    required int routeIndex,
    required int episodeIndex,
    int positionMs = 0,
  }) async {
    if (_isOpeningPlayer) return;
    _isOpeningPlayer = true;
    try {
      if (_vod.playSources.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('当前影片暂无可播放线路')),
        );
        return;
      }
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => PlayerPage.vod(
            sourceManager: widget.sourceManager,
            vod: _vod,
            initialRouteIndex: routeIndex,
            initialEpisodeIndex: episodeIndex,
            initialPositionMs: positionMs,
            onOpenCloudSettings: () {
              Navigator.of(context).maybePop();
              widget.onOpenCloudSettings?.call();
            },
          ),
        ),
      );
      if (mounted) {
        setState(_refreshLocalState);
      }
    } finally {
      _isOpeningPlayer = false;
    }
  }

  PanProvider? _detectSourcePanProvider(PlaySource source) =>
      EpisodeRouteLabels(source).provider;

  bool _routeNeedsCloudBinding(PlaySource source) {
    final storage = widget.sourceManager.storage;
    for (final provider in EpisodeRouteLabels(source).requiredProviders) {
      if (provider == PanProvider.quark &&
          storage.quarkCookie.trim().isEmpty) {
        return true;
      }
      if (provider == PanProvider.uc && storage.ucCookie.trim().isEmpty) {
        return true;
      }
      if (provider == PanProvider.baidu &&
          storage.baiduCookie.trim().isEmpty) {
        return true;
      }
    }
    return false;
  }

  VodItem _withOrderedRoutes(VodItem item) {
    if (item.playSources.length <= 1) return item;
    final indexed = item.playSources.asMap().entries.toList();
    int tierFor(PlaySource source) {
      final pan = _detectSourcePanProvider(source);
      if (pan == null) return 1; // Direct HTTP / HLS immediately playable
      return _routeNeedsCloudBinding(source) ? 2 : 0; // Bound pan routes #1!
    }

    indexed.sort((a, b) {
      final cmp = tierFor(a.value).compareTo(tierFor(b.value));
      return cmp != 0 ? cmp : a.key.compareTo(b.key);
    });
    return item.copyWith(
      playSources: [for (final e in indexed) e.value],
    );
  }

  String _buildRoutePillLabel(PlaySource source) {
    final count = source.episodes.length;
    final pan = _detectSourcePanProvider(source);
    if (pan == null) {
      final clean = source.name.trim();
      return clean.contains('直连') ? '$clean ($count)' : '$clean ($count) · 直连';
    }
    final bound = !_routeNeedsCloudBinding(source);
    final bindTag = bound ? '已绑定' : '未绑·点此扫码';
    if (pan == PanProvider.baidu) {
      return '百度网盘 ($count) · $bindTag · 自动: SVIP原画/普通1080P';
    }
    return '${pan.displayName} ($count) · $bindTag';
  }

  String _bindingPromptForRoute(PlaySource source) {
    final pan = _detectSourcePanProvider(source);
    return switch (pan) {
      PanProvider.baidu =>
        '该线路为百度网盘资源（自动适配 SVIP 原画 / 普通 1080P 免限速），扫码或粘贴 Cookie 绑定后即可秒播。',
      PanProvider.quark =>
        '该线路为夸克网盘 4K 原画资源，扫码登录或粘贴 Cookie 后即可免转码秒播。',
      PanProvider.uc =>
        '该线路为 UC 网盘 4K 原画资源，绑定 UC Cookie 后即可免转码秒播。',
      null =>
        '该线路为 4K 原画网盘资源，绑定夸克 / UC / 百度账号后即可免转码秒播。',
    };
  }

  @override
  Widget build(BuildContext context) {
    final isWide = CupoBreakpoints.isWide(context);
    final viewPadding = MediaQuery.paddingOf(context);
    final cleanTitle = TitleCleaner.cleanTitle(_vod.title);
    final effectiveYear =
        _vod.year.isNotEmpty ? _vod.year : (_meta?.year ?? '');
    final parsedScore = TitleCleaner.extractScore(_vod.score) ??
        ((_meta != null && _meta!.hasValidRating) ? _meta!.rating : null);
    final overview =
        _vod.content.isNotEmpty ? _vod.content : (_meta?.overview ?? '');
    final metaGenres = _meta?.genres ?? const <String>[];
    final existingGenreTags = <String>[
      if (_vod.typeName.isNotEmpty) _vod.typeName,
      ...metaGenres,
    ];
    final cleanRemark = TitleCleaner.cleanRemarks(_vod.remarks);
    final showRemarkPill = cleanRemark.isNotEmpty &&
        !TitleCleaner.isDuplicateRemarks(cleanRemark, existingGenreTags);

    final cleanDirector = TitleCleaner.cleanPeopleList(_vod.director);
    final cleanActor = TitleCleaner.cleanPeopleList(_vod.actor);

    final activeSource = _vod.playSources.isNotEmpty
        ? _vod.playSources[_selectedRouteIndex.clamp(0, _vod.playSources.length - 1)]
        : null;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        // Keep Escape / browserBack for desktop keyboards; Android TV hardware
        // KEYCODE_BACK natively pops this route once via didPopRoute without
        // leaking a second back event to the underlying CupoShell.
        const SingleActivator(LogicalKeyboardKey.escape): () {
          Navigator.of(context).maybePop();
        },
        const SingleActivator(LogicalKeyboardKey.browserBack): () {
          Navigator.of(context).maybePop();
        },
      },
      child: Focus(
        canRequestFocus: false,
        child: Scaffold(
          backgroundColor: CupoColors.canvas,
          body: Stack(
            children: [
              CustomScrollView(
                slivers: [
                  SliverToBoxAdapter(
                    child: CinemaBackdrop(
                      title: cleanTitle,
                      posterUrl: _vod.posterUrl,
                      meta: _meta,
                      height: isWide ? 420 : 350,
                      overlay: SafeArea(
                        bottom: false,
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(
                            isWide ? 36 : 18,
                            68,
                            isWide ? 36 : 18,
                            16,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Spacer(),
                              // Title + Metadata Badges
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: isWide ? 620 : double.infinity,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      cleanTitle,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: CupoColors.textPrimary,
                                        fontSize: isWide ? 34 : 24,
                                        fontWeight: FontWeight.w800,
                                        height: 1.15,
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    Wrap(
                                      spacing: 8,
                                      runSpacing: 8,
                                      children: [
                                        if (parsedScore != null)
                                          _MetaPill(
                                            text:
                                                '★ ${parsedScore.toStringAsFixed(1)}',
                                            color: CupoColors.gold,
                                            background: CupoColors.gold
                                                .withValues(alpha: 0.16),
                                          ),
                                        if (effectiveYear.isNotEmpty)
                                          _MetaPill(text: effectiveYear),
                                        if (_vod.area.isNotEmpty)
                                          _MetaPill(text: _vod.area),
                                        if (_vod.typeName.isNotEmpty)
                                          _MetaPill(text: _vod.typeName),
                                        if (_vod.siteName.isNotEmpty)
                                          _MetaPill(text: _vod.siteName),
                                        if (showRemarkPill)
                                          _MetaPill(text: cleanRemark),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),

                  // Actions, Cast & Synopsis
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        (isWide ? 36 : 18) + viewPadding.left,
                        0,
                        (isWide ? 36 : 18) + viewPadding.right,
                        viewPadding.bottom,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 8),
                          _buildActionBar(),
                          if (cleanDirector.isNotEmpty ||
                              cleanActor.isNotEmpty) ...[
                            const SizedBox(height: 18),
                            if (cleanDirector.isNotEmpty)
                              Text(
                                '导演：$cleanDirector',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: CupoColors.textSecondary,
                                  fontSize: 13,
                                ),
                              ),
                            if (cleanActor.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                '主演：$cleanActor',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: CupoColors.textSecondary,
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          ],
                          if (overview.isNotEmpty) ...[
                            const SizedBox(height: 12),
                            CupoFocusableBox(
                              onTap: () => setState(
                                () => _synopsisExpanded = !_synopsisExpanded,
                              ),
                              builder: (_, focused, hovered) => Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: focused
                                      ? Colors.white.withValues(alpha: 0.06)
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: focused
                                        ? Colors.white.withValues(alpha: 0.85)
                                        : Colors.transparent,
                                    width: 1.5,
                                  ),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      overview,
                                      maxLines: _synopsisExpanded ? 20 : 3,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: CupoColors.textSecondary,
                                        fontSize: 14,
                                        height: 1.6,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      _synopsisExpanded ? '收起简介' : '展开完整简介',
                                      style: const TextStyle(
                                        color: CupoColors.textPrimary,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(height: 24),
                          _buildRoutesAndEpisodes(activeSource),
                          const SizedBox(height: 48),
                        ],
                      ),
                    ),
                  ),
                ],
              ),

              // Floating glass Back pill pinned at top-left regardless of scroll
              Positioned(
                top: 0,
                left: 0,
                child: SafeArea(
                  bottom: false,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 16, left: 20),
                    child: CupoFocusableBox(
                      ensureVisibleOnFocus: false,
                      onTap: () => Navigator.of(context).maybePop(),
                      builder: (_, focused, hovered) => ClipRRect(
                        borderRadius: BorderRadius.circular(24),
                        child: BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 140),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 9,
                            ),
                            decoration: BoxDecoration(
                              color: focused || hovered
                                  ? const Color(0xDD222736)
                                  : const Color(0xB814171F),
                              borderRadius: BorderRadius.circular(24),
                              border: Border.all(
                                color: focused
                                    ? Colors.white
                                    : CupoColors.hairlineStrong,
                                width: focused ? 2.0 : 1.0,
                              ),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.arrow_back_ios_new_rounded,
                                  size: 15,
                                  color: Colors.white,
                                ),
                                SizedBox(width: 6),
                                Text(
                                  '返回',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildActionBar() {
    final hasResume = _history != null && _history!.positionMs > 3000;
    final primaryLabel = hasResume
        ? '继续播放 ${_history!.episodeName} ${formatPlaybackTime(_history!.positionMs)}'
        : '立即播放';

    return Wrap(
      spacing: 12,
      runSpacing: 10,
      children: [
        FilledButton.icon(
          autofocus: true,
          onPressed: () {
            if (hasResume) {
              _openPlayer(
                routeIndex: _history!.routeIndex,
                episodeIndex: _history!.episodeIndex,
                positionMs: _history!.positionMs,
              );
            } else {
              _openPlayer(routeIndex: _selectedRouteIndex, episodeIndex: 0);
            }
          },
          icon: const Icon(Icons.play_arrow_rounded, size: 22),
          label: Text(primaryLabel),
        ),
        OutlinedButton.icon(
          onPressed: _toggleFavorite,
          icon: Icon(
            _isFavorite ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
            size: 18,
            color: _isFavorite ? CupoColors.gold : CupoColors.textPrimary,
          ),
          label: Text(_isFavorite ? '已收藏' : '收藏'),
        ),
        OutlinedButton.icon(
          onPressed: () {
            final kw = TitleCleaner.cleanTitle(_vod.title);
            Navigator.of(context).pop();
            widget.onSearchSameTitle?.call(kw);
          },
          icon: const Icon(Icons.search_rounded, size: 18),
          label: const Text('搜同名'),
        ),
        OutlinedButton.icon(
          onPressed: () => setState(() => _reversedOrder = !_reversedOrder),
          icon: const Icon(Icons.swap_vert_rounded, size: 18),
          label: Text(_reversedOrder ? '正序' : '倒序'),
        ),
      ],
    );
  }

  Widget _buildRoutesAndEpisodes(PlaySource? activeSource) {
    if (_isLoadingDetail && _vod.playSources.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 28),
        child: Row(
          children: [
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2.2,
                color: CupoColors.red,
              ),
            ),
            SizedBox(width: 12),
            Text(
              '正在加载片源线路并展开网盘分集...',
              style: TextStyle(color: CupoColors.textSecondary, fontSize: 13.5),
            ),
          ],
        ),
      );
    }

    if (_vod.playSources.isEmpty || activeSource == null) {
      final msg = _detailError.isNotEmpty
          ? _detailError
          : '当前站点未解析到可播放线路，可重试加载或点击「搜同名」切换其他站源。';
      return Container(
        key: const ValueKey('detail_empty_error_card'),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: CupoColors.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: _detailError.isNotEmpty
                ? CupoColors.red.withValues(alpha: 0.45)
                : CupoColors.hairline,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  _detailError.isNotEmpty
                      ? Icons.error_outline_rounded
                      : Icons.info_outline_rounded,
                  color: _detailError.isNotEmpty
                      ? CupoColors.red
                      : CupoColors.textSecondary,
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    msg,
                    style: const TextStyle(
                      color: CupoColors.textPrimary,
                      fontSize: 13.5,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                CupoTvActionButton(
                  key: const ValueKey('detail_error_retry_btn'),
                  variant: CupoTvActionButtonVariant.primary,
                  icon: Icons.refresh_rounded,
                  label: '重试加载',
                  ensureVisibleOnFocus: true,
                  onPressed: _loadMetadataAndDetail,
                ),
                if (widget.onSearchSameTitle != null)
                  CupoTvActionButton(
                    key: const ValueKey('detail_error_search_same_btn'),
                    variant: CupoTvActionButtonVariant.secondary,
                    icon: Icons.search_rounded,
                    label: '搜同名换源',
                    ensureVisibleOnFocus: true,
                    onPressed: () {
                      final kw = TitleCleaner.cleanTitle(_vod.title);
                      Navigator.of(context).pop();
                      widget.onSearchSameTitle?.call(kw);
                    },
                  ),
              ],
            ),
          ],
        ),
      );
    }

    final needsCloudAuth = _routeNeedsCloudBinding(activeSource);
    final total = activeSource.episodes.length;
    final routeLabels = EpisodeRouteLabels(activeSource);
    final useChunks = total > 24;
    final chunkCount = useChunks ? (total / _pageChunkSize).ceil() : 1;
    final safeChunk = _selectedChunkIndex.clamp(0, chunkCount - 1);
    final start = safeChunk * _pageChunkSize;
    final visibleCount =
        useChunks ? (total - start).clamp(0, _pageChunkSize) : total;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Route switcher pills
        Row(
          children: [
            const Text(
              '播放线路',
              style: TextStyle(
                color: CupoColors.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            if (_isLoadingDetail) ...[
              const SizedBox(width: 10),
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: CupoColors.red,
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 10),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              for (var i = 0; i < _vod.playSources.length; i++) ...[
                if (i > 0) const SizedBox(width: 10),
                CupoFocusPill(
                  key: ValueKey('detail_route_$i'),
                  label: _buildRoutePillLabel(_vod.playSources[i]),
                  selected: i == _selectedRouteIndex,
                  autoSelectOnFocus: true,
                  onSelect: () {
                    setState(() {
                      _selectedRouteIndex = i;
                      _selectedChunkIndex = 0;
                    });
                  },
                ),
              ],
            ],
          ),
        ),

        if (needsCloudAuth) ...[
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: CupoColors.gold.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: CupoColors.gold.withValues(alpha: 0.35)),
            ),
            child: Row(
              children: [
                const Icon(Icons.cloud_outlined, color: CupoColors.gold),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _bindingPromptForRoute(activeSource),
                    style: const TextStyle(
                      color: CupoColors.textPrimary,
                      fontSize: 13,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed: () {
                    Navigator.of(context).pop();
                    widget.onOpenCloudSettings?.call();
                  },
                  child: const Text('去扫码绑定'),
                ),
              ],
            ),
          ),
        ],

        if (useChunks) ...[
          const SizedBox(height: 14),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                for (var c = 0; c < chunkCount; c++) ...[
                  if (c > 0) const SizedBox(width: 8),
                  CupoFocusPill(
                    key: ValueKey('detail_chunk_$c'),
                    label:
                        '${c * _pageChunkSize + 1}-${((c + 1) * _pageChunkSize).clamp(1, total)}',
                    selected: c == safeChunk,
                    autoSelectOnFocus: true,
                    fontSize: 12,
                    borderRadius: 8,
                    selectedColor: CupoColors.surfaceElevated,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    onSelect: () {
                      setState(() => _selectedChunkIndex = c);
                    },
                  ),
                ],
              ],
            ),
          ),
        ],

        const SizedBox(height: 14),
        Builder(
          builder: (_) {
            return EpisodeAdaptiveCollection(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: visibleCount,
              isLongTitleMode: routeLabels.hasLongNames,
              itemBuilder: (_, idx, layout) {
                final originalIndex =
                    routeLabels.originalIndex(start + idx, _reversedOrder);
                final isResumedEp = _history != null &&
                    _history!.routeIndex == _selectedRouteIndex &&
                    _history!.episodeIndex == originalIndex;
                final fullName = EpisodePickerHelper.fullTitle(
                    activeSource.episodes[originalIndex]);
                final displayLabel = routeLabels.labels[originalIndex];

                return EpisodeInteractiveTile(
                  key: ValueKey('detail_episode_tile_$originalIndex'),
                  fullTitle: fullName,
                  onTap: () => _openPlayer(
                    routeIndex: _selectedRouteIndex,
                    episodeIndex: originalIndex,
                    positionMs: isResumedEp ? _history!.positionMs : 0,
                  ),
                  builder: (_, focused, hovered) => AnimatedContainer(
                    duration: const Duration(milliseconds: 140),
                    constraints: const BoxConstraints(
                      minHeight: EpisodePickerHelper.minTileHeight,
                    ),
                    padding: EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: layout.isLongTitleMode ? 10 : 6,
                    ),
                    decoration: BoxDecoration(
                      color: isResumedEp
                          ? CupoColors.red.withValues(alpha: 0.22)
                          : (focused || hovered
                              ? CupoColors.surfaceElevated
                              : CupoColors.surface),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: focused
                            ? Colors.white
                            : (isResumedEp
                                ? CupoColors.red
                                : (hovered
                                    ? Colors.white.withValues(alpha: 0.35)
                                    : CupoColors.hairline)),
                        width: focused
                            ? (isResumedEp ? 2.4 : 2.0)
                            : (isResumedEp ? 1.3 : 1.0),
                      ),
                      boxShadow: focused
                          ? [
                              BoxShadow(
                                color: Colors.white.withValues(alpha: 0.20),
                                blurRadius: 10,
                              ),
                            ]
                          : const [],
                    ),
                    alignment: layout.isLongTitleMode
                        ? Alignment.centerLeft
                        : Alignment.center,
                    child: Align(
                      alignment: layout.isLongTitleMode
                          ? Alignment.centerLeft
                          : Alignment.center,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        mainAxisAlignment: layout.isLongTitleMode
                            ? MainAxisAlignment.start
                            : MainAxisAlignment.center,
                        children: [
                          if (isResumedEp) ...[
                            const Icon(
                              Icons.play_arrow_rounded,
                              size: 16,
                              color: CupoColors.red,
                            ),
                            const SizedBox(width: 4),
                          ],
                        if (layout.isLongTitleMode)
                          Expanded(
                            child: Text(
                              displayLabel,
                              softWrap: true,
                              maxLines: layout.maxLines,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.left,
                              style: TextStyle(
                                color: isResumedEp || focused
                                    ? Colors.white
                                    : CupoColors.textPrimary,
                                fontSize: 12.5,
                                height: 1.35,
                                fontWeight: isResumedEp || focused
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          )
                        else
                          Flexible(
                            child: Text(
                              displayLabel,
                              softWrap: false,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: isResumedEp || focused
                                    ? Colors.white
                                    : CupoColors.textPrimary,
                                fontSize: 12.5,
                                height: 1.25,
                                fontWeight: isResumedEp || focused
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                      ],
                    ),
                    ),
                  ),
                );
              },
            );
          },
        ),
      ],
    );
  }

  /// Formats display string nicely.
}

class _MetaPill extends StatelessWidget {
  const _MetaPill({
    required this.text,
    this.color = CupoColors.textPrimary,
    this.background = const Color(0x991C202B),
  });

  final String text;
  final Color color;
  final Color background;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: CupoColors.hairline),
      ),
      child: Text(
        text,
        style: TextStyle(
          color: color,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
