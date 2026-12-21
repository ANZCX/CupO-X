import 'dart:async';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/playback_models.dart';
import '../../core/models/vod_item.dart';
import '../../core/sources/douban_discovery_engine.dart';
import '../../core/sources/source_manager.dart';
import '../../core/utils/crash_blackbox.dart';
import '../../core/utils/device_profile.dart';
import '../../core/utils/title_cleaner.dart';
import '../pages/browse_page.dart';
import '../pages/detail_page.dart';
import '../pages/home_page.dart';
import '../pages/library_page.dart';
import '../pages/live_page.dart';
import '../pages/player_page.dart';
import '../pages/search_page.dart';
import '../pages/settings_page.dart';
import '../theme/cupo_theme.dart';
import '../widgets/multi_repo_switcher_dialog.dart';
import '../widgets/tv_focusable.dart';

class _NavDestination {
  const _NavDestination({
    required this.label,
    required this.icon,
    required this.activeIcon,
  });

  final String label;
  final IconData icon;
  final IconData activeIcon;
}

/// 5-platform adaptive single-shell host:
/// - Widescreen (`width >= 840`: macOS / Windows / Android TV): strictly
///   isolated dual-`FocusScopeNode` architecture (`_railScopeNode` vs
///   `_contentScopeNode`), explicit D-Pad left-edge rail reveal, 120ms
///   debounced focus-to-switch navigation, mouse hover expansion, and 4-layer
///   Android TV / desktop back-button state machine.
/// - Mobile (`width < 840`: iPhone / Android phone): slim cinema top bar with
///   quick site capsule + frosted bottom bar with `SafeArea`.
class CupoShell extends StatefulWidget {
  const CupoShell({
    super.key,
    required this.sourceManager,
  });

  final SourceManager sourceManager;

  @override
  State<CupoShell> createState() => _CupoShellState();
}

class _CupoShellState extends State<CupoShell> with WidgetsBindingObserver {
  static const List<_NavDestination> _destinations = [
    _NavDestination(
      label: '首页',
      icon: Icons.home_outlined,
      activeIcon: Icons.home_rounded,
    ),
    _NavDestination(
      label: '片库',
      icon: Icons.grid_view_outlined,
      activeIcon: Icons.grid_view_rounded,
    ),
    _NavDestination(
      label: '搜索',
      icon: Icons.search_rounded,
      activeIcon: Icons.search_rounded,
    ),
    _NavDestination(
      label: '片单',
      icon: Icons.bookmarks_outlined,
      activeIcon: Icons.bookmarks_rounded,
    ),
    _NavDestination(
      label: '直播',
      icon: Icons.live_tv_outlined,
      activeIcon: Icons.live_tv_rounded,
    ),
    _NavDestination(
      label: '设置',
      icon: Icons.settings_outlined,
      activeIcon: Icons.settings_rounded,
    ),
  ];

  static const Duration _railAutoSwitchDelay = Duration(milliseconds: 120);

  final FocusScopeNode _railScopeNode =
      FocusScopeNode(debugLabel: 'CupoRailScope');
  final FocusScopeNode _contentScopeNode =
      FocusScopeNode(debugLabel: 'CupoContentScope');
  late final List<FocusNode> _railItemNodes = List<FocusNode>.generate(
    _destinations.length,
    (i) => FocusNode(debugLabel: 'CupoRailTab_$i'),
  );
  final FocusNode _repoSwitchNode =
      FocusNode(debugLabel: 'CupoRailRepoSwitch');
  final FocusNode _siteSwitchNode =
      FocusNode(debugLabel: 'CupoRailSiteSwitch');

  final GlobalKey<BrowsePageState> _browsePageKey =
      GlobalKey<BrowsePageState>();
  final GlobalKey<SearchPageState> _searchPageKey =
      GlobalKey<SearchPageState>();
  int _selectedIndex = 0;
  final _visited = <int>{0};
  late bool _hasUpdate;
  late (String?, bool, String) _navigation;

  (String?, bool, String) get _navigationLabels {
    final manager = widget.sourceManager;
    return (
      manager.activeSite?.name,
      manager.isMultiRepo,
      manager.activeRepoDisplayName
    );
  }

  int? _searchReturnTab;
  bool _railHovered = false;
  bool _railFocused = false;
  bool _isOpeningPlayer = false;
  String? _pendingSearchQuery;
  int _searchQueryNonce = 0;

  Timer? _tabFocusTimer;
  Timer? _exitPromptTimer;
  FocusNode? _lastContentFocusNode;
  int _railOpenedFromTab = 0;
  bool _backHandledThisFrame = false;
  bool _exitArmed = false;
  bool _initialContentFocused = false;

  bool get _railExpanded => _railHovered || _railFocused;
  bool get _railFocusable => _railFocused || _railHovered;

  List<FocusNode> get _railOrderNodes => [
        ..._railItemNodes,
        if (widget.sourceManager.isMultiRepo) _repoSwitchNode,
        _siteSwitchNode,
      ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    CupoFocusNavigationTracker.ensureInitialized();
    _syncRailFocusLock();
    widget.sourceManager.addListener(_onManagerChanged);
    _hasUpdate = widget.sourceManager.updateService.hasUpdate;
    _navigation = _navigationLabels;
    widget.sourceManager.updateService.addListener(_onUpdateChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focusContentFirst();
    });
  }

  void _syncRailFocusLock() {
    final enabled = _railFocusable;
    _railScopeNode.canRequestFocus = enabled;
    _railScopeNode.skipTraversal = !enabled;
    _railScopeNode.descendantsAreFocusable = enabled;
    _railScopeNode.descendantsAreTraversable = enabled;
    for (final n in _railOrderNodes) {
      n.canRequestFocus = enabled;
      n.skipTraversal = !enabled;
    }
    if (!widget.sourceManager.isMultiRepo) {
      _repoSwitchNode.canRequestFocus = false;
      _repoSwitchNode.skipTraversal = true;
    }
  }

  @override
  void didHaveMemoryPressure() {
    CrashBlackBox.instance.recordBreadcrumb('MEM', 'memory_pressure');
    debugPrint('[CupoShell] didHaveMemoryPressure: clearing imageCache & idle JS WebViews');
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
    unawaited(CupoDeviceProfile.trimIdleContexts());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final sync = widget.sourceManager.lanHistorySync;
    if (state == AppLifecycleState.resumed) {
      unawaited(CrashBlackBox.instance.markSessionActive());
      unawaited(sync.start());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached || state == AppLifecycleState.hidden) {
      unawaited(CrashBlackBox.instance.markSessionInactive());
      unawaited(sync.stop());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(widget.sourceManager.lanHistorySync.stop());
    _tabFocusTimer?.cancel();
    _exitPromptTimer?.cancel();
    widget.sourceManager.removeListener(_onManagerChanged);
    widget.sourceManager.updateService.removeListener(_onUpdateChanged);
    for (final node in _railItemNodes) {
      node.dispose();
    }
    _repoSwitchNode.dispose();
    _siteSwitchNode.dispose();
    _railScopeNode.dispose();
    _contentScopeNode.dispose();
    super.dispose();
  }

  void _onUpdateChanged() {
    final next = widget.sourceManager.updateService.hasUpdate;
    if (next != _hasUpdate) setState(() => _hasUpdate = next);
  }

  void _onManagerChanged() {
    if (!mounted) return;
    final next = _navigationLabels;
    if (_navigation != next) setState(() => _navigation = next);
    // During cold boot, HomePage initially renders only a loading spinner while
    // loadHome() fetches Douban / site posters. Pull initial focus onto the
    // first content CTA only once on boot; never re-pull focus later while the
    // user is scrolled down browsing pages.
    if (!_railFocused && !_initialContentFocused) {
      final primary = FocusManager.instance.primaryFocus;
      if (primary == null ||
          primary == _contentScopeNode ||
          !_isDescendantOf(primary, _contentScopeNode)) {
        _focusContentFirst();
      }
    }
  }

  bool _isDescendantOf(FocusNode? node, FocusNode ancestor) {
    var current = node;
    while (current != null) {
      if (current == ancestor) return true;
      current = current.parent;
    }
    return false;
  }

  EditableTextState? _focusedEditableTextState() {
    final primary = FocusManager.instance.primaryFocus;
    final ctx = primary?.context;
    if (ctx == null) return null;
    if (ctx is StatefulElement && ctx.state is EditableTextState) {
      return ctx.state as EditableTextState;
    }
    return ctx.findAncestorStateOfType<EditableTextState>();
  }

  bool _isTextInputFocused() => _focusedEditableTextState() != null;

  void _focusContentFirst({FocusNode? preferredNode}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _railFocused) return;
      if (!CupoBreakpoints.isWide(context)) return;
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) return;

      if (preferredNode != null &&
          preferredNode.canRequestFocus &&
          !preferredNode.skipTraversal &&
          preferredNode.context != null &&
          _isDescendantOf(preferredNode, _contentScopeNode)) {
        preferredNode.requestFocus();
        return;
      }

      if (preferredNode == null &&
          _selectedIndex == 2 &&
          (_searchPageKey.currentState?.focusInitialTvTarget() ?? false)) {
        _initialContentFocused = true;
        return;
      }

      final candidates = _contentScopeNode.traversalDescendants.where(
        (node) =>
            node.canRequestFocus &&
            !node.skipTraversal &&
            node.context != null &&
            node.rect.width > 0 &&
            node.rect.height > 0,
      );
      if (candidates.isNotEmpty) {
        final ordered = ReadingOrderTraversalPolicy()
            .sortDescendants(candidates, _contentScopeNode);
        if (ordered.isNotEmpty) {
          _initialContentFocused = true;
          ordered.first.requestFocus();
          return;
        }
      }
      _contentScopeNode.requestFocus();
    });
  }

  void _openRailFromRemote() {
    if (!mounted) return;
    _tabFocusTimer?.cancel();
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null &&
        primary != _contentScopeNode &&
        _isDescendantOf(primary, _contentScopeNode)) {
      _lastContentFocusNode = primary;
    } else {
      _lastContentFocusNode = null;
    }
    _railOpenedFromTab = _selectedIndex;

    if (!_railFocused) {
      setState(() {
        _railFocused = true;
        _syncRailFocusLock();
      });
    } else {
      _syncRailFocusLock();
    }

    final targetIndex = _selectedIndex.clamp(0, _railItemNodes.length - 1);
    _railItemNodes[targetIndex].requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_railFocused) return;
      _syncRailFocusLock();
      if (!_railItemNodes[targetIndex].hasFocus) {
        _railItemNodes[targetIndex].requestFocus();
      }
    });
  }

  void _closeRailToContent({bool preferPreviousFocus = true}) {
    _tabFocusTimer?.cancel();
    _visited.add(_selectedIndex);
    if (_selectedIndex != 2) _searchReturnTab = null;
    final sameTab = _selectedIndex == _railOpenedFromTab;
    final restoreNode =
        preferPreviousFocus && sameTab ? _lastContentFocusNode : null;

    if (_railFocused) {
      setState(() {
        _railFocused = false;
        _syncRailFocusLock();
      });
    } else {
      _syncRailFocusLock();
    }
    if (_railScopeNode.hasFocus) {
      _railScopeNode.unfocus();
    }
    _focusContentFirst(preferredNode: restoreNode);
  }

  void _cancelRailPreview() {
    _tabFocusTimer?.cancel();
    if (!_railFocused) return;
    setState(() {
      _selectedIndex = _railOpenedFromTab;
      _railFocused = false;
      _syncRailFocusLock();
    });
  }

  void _scheduleTabAutoSwitch(int index) {
    if (!_railFocused) return;
    _tabFocusTimer?.cancel();
    if (index == _selectedIndex) return;
    _tabFocusTimer = Timer(_railAutoSwitchDelay, () {
      if (!mounted || !_railFocused) return;
      if (_railItemNodes[index].hasFocus && _selectedIndex != index) {
        setState(() => _selectedIndex = index);
      }
    });
  }

  void _selectTab(
    int index, {
    bool closeRail = false,
    bool focusContent = false,
  }) {
    _tabFocusTimer?.cancel();
    final changed = _selectedIndex != index;
    setState(() {
      _visited.add(index);
      _selectedIndex = index;
      if (index != 2) _searchReturnTab = null;
      if (closeRail) {
        _railFocused = false;
        _syncRailFocusLock();
      }
    });
    if (closeRail && _railScopeNode.hasFocus) {
      _railScopeNode.unfocus();
    }
    if (focusContent || closeRail || (changed && !_railFocused)) {
      _focusContentFirst();
    }
  }

  void _searchTitle(String query, {int? returnTab}) {
    _tabFocusTimer?.cancel();
    setState(() {
      _pendingSearchQuery = query;
      _searchQueryNonce++;
      if (returnTab != null && returnTab != 2) {
        _searchReturnTab = returnTab;
      }
      _visited.add(2);
      _selectedIndex = 2;
      _railFocused = false;
      _syncRailFocusLock();
    });
    _focusContentFirst();
  }

  KeyEventResult _handleContentKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey != LogicalKeyboardKey.arrowLeft) {
      return KeyEventResult.ignored;
    }

    // Do not hijack left arrow while editing text inside a TextField unless
    // the field is empty and cursor is already at index 0.
    final editable = _focusedEditableTextState();
    if (editable != null) {
      final value = editable.textEditingValue;
      if (value.text.isNotEmpty) {
        return KeyEventResult.ignored;
      }
    }

    final primary = FocusManager.instance.primaryFocus;
    if (primary != null &&
        primary != _contentScopeNode &&
        _isDescendantOf(primary, _contentScopeNode)) {
      final moved = primary.focusInDirection(TraversalDirection.left);
      if (moved) {
        return KeyEventResult.handled;
      }
    }

    _openRailFromRemote();
    return KeyEventResult.handled;
  }

  KeyEventResult _handleRailKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.arrowRight) {
      _closeRailToContent();
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.arrowLeft) {
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.arrowUp) {
      final ordered = _railOrderNodes;
      final primary = FocusManager.instance.primaryFocus;
      var currentIdx = ordered.indexWhere((n) => n == primary || n.hasFocus);
      if (currentIdx == -1) {
        currentIdx = _selectedIndex.clamp(0, _railItemNodes.length - 1);
      }
      final nextIdx = key == LogicalKeyboardKey.arrowDown
          ? (currentIdx + 1).clamp(0, ordered.length - 1)
          : (currentIdx - 1).clamp(0, ordered.length - 1);
      ordered[nextIdx].requestFocus();
      return KeyEventResult.handled;
    }

    if (isTvActivateKey(key)) {
      final primary = FocusManager.instance.primaryFocus;
      if (widget.sourceManager.isMultiRepo &&
          (primary == _repoSwitchNode || _repoSwitchNode.hasFocus)) {
        _cancelRailPreview();
        _showMultiRepoSwitcherDialog();
        return KeyEventResult.handled;
      }
      if (primary == _siteSwitchNode || _siteSwitchNode.hasFocus) {
        _cancelRailPreview();
        _showSiteSwitcherDialog();
        return KeyEventResult.handled;
      }
      final tabIdx =
          _railItemNodes.indexWhere((n) => n == primary || n.hasFocus);
      if (tabIdx != -1) {
        _selectTab(tabIdx, closeRail: true, focusContent: true);
        return KeyEventResult.handled;
      }
    }

    return KeyEventResult.ignored;
  }

  KeyEventResult _handleShellKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;

    // Desktop quick search shortcut: Cmd/Ctrl + K
    if (key == LogicalKeyboardKey.keyK &&
        (HardwareKeyboard.instance.isMetaPressed ||
            HardwareKeyboard.instance.isControlPressed)) {
      _selectTab(2, closeRail: true, focusContent: true);
      return KeyEventResult.handled;
    }

    // On Android / Android TV, hardware KEYCODE_BACK (LogicalKeyboardKey.goBack)
    // natively dispatches Navigator.didPopRoute -> PopScope on key-up. Handling
    // goBack here on key-down would double-fire or collide with child route pops.
    if (key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.browserBack) {
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) {
        return KeyEventResult.ignored;
      }
      if (_isTextInputFocused()) {
        return KeyEventResult.ignored;
      }
      _handleBackAction();
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  void _handleBackAction() {
    if (!mounted) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;
    if (_isTextInputFocused()) return;

    // Guard against same-frame duplicate dispatch (hardware key + popRoute).
    if (_backHandledThisFrame) return;
    _backHandledThisFrame = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _backHandledThisFrame = false;
    });

    // Layer 3: Expanded rail collapses cleanly back into content.
    if (_railFocused) {
      _closeRailToContent();
      return;
    }

    // Layer 1.5: In BrowsePage with filter drawer open, Back closes drawer & focuses poster #1.
    if (_selectedIndex == 1 &&
        (_browsePageKey.currentState?.handleBackPressed() ?? false)) {
      return;
    }

    // Layer 1.6: In TV SearchPage with optional system keyboard open, Back returns to built-in keyboard.
    if (_selectedIndex == 2 &&
        (_searchPageKey.currentState?.handleBackPressed() ?? false)) {
      return;
    }

    // Layer 2: Douban-triggered SearchPage returns to its origin tab (Home/Browse).
    if (_selectedIndex == 2 && _searchReturnTab != null) {
      final targetTab = _searchReturnTab!;
      setState(() {
        _searchReturnTab = null;
        _selectedIndex = targetTab;
      });
      _focusContentFirst();
      return;
    }

    // Layer 4a: Non-Home primary tab returns to Home with rail collapsed.
    if (_selectedIndex != 0) {
      setState(() {
        _searchReturnTab = null;
        _selectedIndex = 0;
      });
      _focusContentFirst();
      return;
    }

    // Layer 4b: On Home with rail collapsed -> double-press within 2s to exit.
    if (_exitArmed) {
      _exitPromptTimer?.cancel();
      _exitArmed = false;
      SystemNavigator.pop();
      return;
    }
    _exitArmed = true;
    _exitPromptTimer?.cancel();
    _exitPromptTimer = Timer(const Duration(seconds: 2), () {
      _exitArmed = false;
    });
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      const SnackBar(
        content: Text('再按一次返回键退出 CupO-X'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  Future<void> _handleDoubanDiscoveryTap(VodItem item) async {
    if (widget.sourceManager.sites.isEmpty) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('尚未导入播放站源'),
          content: Text(
            '「${TitleCleaner.cleanTitle(item.title)}」来自豆瓣热播发现榜单。'
            '请先前往设置导入订阅或添加任意播放站源，之后点击海报即可自动全站聚搜秒播。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('稍后再说'),
            ),
            FilledButton.icon(
              autofocus: true,
              onPressed: () {
                Navigator.of(ctx).pop();
                _selectTab(5, closeRail: true, focusContent: true);
              },
              icon: const Icon(Icons.settings_rounded, size: 17),
              label: const Text('前往设置导入站源'),
            ),
          ],
        ),
      );
      if (mounted) _focusContentFirst();
      return;
    }

    final cleanTitle = TitleCleaner.cleanTitle(item.title);
    final originTab = _selectedIndex;
    _searchTitle(
      cleanTitle.isNotEmpty ? cleanTitle : item.title,
      returnTab: originTab,
    );
  }

  Future<void> _openDetail(VodItem item) async {
    if (DoubanDiscoveryEngine.isDoubanSiteKey(item.siteKey)) {
      await _handleDoubanDiscoveryTap(item);
      return;
    }
    final originTab = _selectedIndex;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DetailPage(
          sourceManager: widget.sourceManager,
          initialItem: item,
          onSearchSameTitle: (q) => _searchTitle(q, returnTab: originTab),
          onOpenCloudSettings: () =>
              _selectTab(5, closeRail: true, focusContent: true),
        ),
      ),
    );
    if (mounted) {
      setState(() => _railFocused = false);
      _focusContentFirst();
    }
  }

  Future<void> _playItemDirect(VodItem item) async {
    if (DoubanDiscoveryEngine.isDoubanSiteKey(item.siteKey)) {
      await _handleDoubanDiscoveryTap(item);
      return;
    }
    if (_isOpeningPlayer) return;
    _isOpeningPlayer = true;
    try {
      var target = item;
      if (target.playSources.isEmpty) {
        try {
          target = await widget.sourceManager.loadDetail(
            item,
            expandPanShares: true,
          );
        } catch (_) {
          // Fallback to detail page if fetch fails.
        }
      }
      if (!mounted) return;
      if (target.playSources.isEmpty) {
        await _openDetail(target);
        return;
      }

      final history = widget.sourceManager.storage
          .findWatchHistory(target.siteKey, target.id);
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => PlayerPage.vod(
            sourceManager: widget.sourceManager,
            vod: target,
            initialRouteIndex: history?.routeIndex ?? 0,
            initialEpisodeIndex: history?.episodeIndex ?? 0,
            initialPositionMs: history?.positionMs ?? 0,
            onOpenCloudSettings: () =>
                _selectTab(5, closeRail: true, focusContent: true),
          ),
        ),
      );
      if (mounted) {
        setState(() => _railFocused = false);
        _focusContentFirst();
      }
    } finally {
      _isOpeningPlayer = false;
    }
  }

  Future<void> _resumeHistory(WatchHistoryItem history) async {
    final stub = VodItem(
      id: history.vodId,
      siteKey: history.siteKey,
      siteName: history.siteName,
      title: history.title,
      posterUrl: history.posterUrl,
    );
    await _playItemDirect(stub);
  }

  Future<void> _showMultiRepoSwitcherDialog() async {
    final msg = await showMultiRepoSwitcherDialog(
      context,
      sourceManager: widget.sourceManager,
    );
    if (!mounted) return;
    if (msg != null && msg.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
    setState(() => _railFocused = false);
    _focusContentFirst();
  }

  Future<void> _showSiteSwitcherDialog() async {
    final sites = widget.sourceManager.allBrowsableSites;
    final activeKey = widget.sourceManager.activeSite?.key ?? '';
    final isMultiRepo = widget.sourceManager.isMultiRepo;
    final activeRepoLabel = widget.sourceManager.activeRepoDisplayName;
    var openRepoSwitcherAfterClose = false;

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('切换当前片源'),
        content: SizedBox(
          width: 380,
          height: (sites.length * 58.0).clamp(120.0, 420.0),
          child: ListView.separated(
            itemCount: sites.length,
            separatorBuilder: (_, _) => const SizedBox(height: 6),
            itemBuilder: (_, idx) {
              final s = sites[idx];
              final isCurrent = s.key == activeKey;
              final isDouban = DoubanDiscoveryEngine.isDoubanSiteKey(s.key);
              return CupoFocusableBox(
                autofocus: isCurrent,
                onTap: () {
                  Navigator.of(ctx).pop();
                  widget.sourceManager.setActiveSite(s.key);
                },
                builder: (_, focused, hovered) => Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: isCurrent
                        ? CupoColors.red.withValues(alpha: 0.18)
                        : (focused || hovered
                            ? CupoColors.surfaceElevated
                            : CupoColors.surface),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: focused
                          ? Colors.white
                          : (isCurrent ? CupoColors.red : CupoColors.hairline),
                      width: focused ? 2.0 : 1.0,
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        isDouban
                            ? Icons.local_fire_department_rounded
                            : (s.isPanSite
                                ? Icons.cloud_done_rounded
                                : Icons.dns_outlined),
                        color: isDouban
                            ? CupoColors.red
                            : (s.isPanSite
                                ? CupoColors.gold
                                : CupoColors.textSecondary),
                        size: 19,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              s.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: isCurrent || focused
                                    ? Colors.white
                                    : CupoColors.textPrimary,
                                fontSize: 13.5,
                                fontWeight: isCurrent || focused
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                            Text(
                              isDouban ? '内置影院发现 · 点击聚搜播放' : s.type.name,
                              style: const TextStyle(
                                color: CupoColors.textMuted,
                                fontSize: 11,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (isCurrent)
                        const Icon(
                          Icons.check_rounded,
                          color: CupoColors.red,
                          size: 19,
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        actions: [
          if (isMultiRepo)
            TextButton.icon(
              key: const ValueKey('site_dialog_switch_repo_btn'),
              onPressed: () {
                openRepoSwitcherAfterClose = true;
                Navigator.of(ctx).pop();
              },
              icon: const Icon(Icons.layers_rounded, size: 16),
              label: Text(
                activeRepoLabel.isNotEmpty ? '换仓 · $activeRepoLabel' : '切换仓库',
              ),
            ),
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              _selectTab(5, closeRail: true, focusContent: true);
            },
            child: const Text('管理站源'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (mounted) {
      if (openRepoSwitcherAfterClose) {
        await _showMultiRepoSwitcherDialog();
        return;
      }
      setState(() => _railFocused = false);
      _focusContentFirst();
    }
  }

  @override
  Widget build(BuildContext context) {
    final isWide = CupoBreakpoints.isWide(context);
    final rawPages = <Widget>[
      HomePage(
        sourceManager: widget.sourceManager,
        onOpenDetail: _openDetail,
        onPlayItem: _playItemDirect,
        onResumeHistory: _resumeHistory,
        onGoSettings: () => _selectTab(5, closeRail: true, focusContent: true),
      ),
      if (!_visited.contains(1))
        const SizedBox.shrink()
      else
        BrowsePage(
          key: _browsePageKey,
          sourceManager: widget.sourceManager,
          onOpenDetail: _openDetail,
        ),
      if (!_visited.contains(2))
        const SizedBox.shrink()
      else
        SearchPage(
          key: _searchPageKey,
          sourceManager: widget.sourceManager,
          onOpenDetail: _openDetail,
          onGoSettings: () =>
              _selectTab(5, closeRail: true, focusContent: true),
          externalQuery: _pendingSearchQuery,
          externalQueryNonce: _searchQueryNonce,
        ),
      if (!_visited.contains(3))
        const SizedBox.shrink()
      else
        LibraryPage(
          sourceManager: widget.sourceManager,
          onResumeHistory: _resumeHistory,
          onOpenDetail: _openDetail,
        ),
      if (!_visited.contains(4) && _selectedIndex != 4)
        const SizedBox.shrink()
      else
        LivePage(
          sourceManager: widget.sourceManager,
          isActiveTab: _selectedIndex == 4 && !_railFocused,
          onGoSettings: () =>
              _selectTab(5, closeRail: true, focusContent: true),
        ),
      if (!_visited.contains(5))
        const SizedBox.shrink()
      else
        SettingsPage(
          sourceManager: widget.sourceManager,
        ),
    ];

    // Strictly isolate hidden IndexedStack tabs so their offstage FocusNodes
    // can never steal or receive directional focus.
    final pages = <Widget>[
      for (var i = 0; i < rawPages.length; i++)
        Focus(
          canRequestFocus: false,
          skipTraversal: true,
          descendantsAreFocusable: i == _selectedIndex,
          descendantsAreTraversable: i == _selectedIndex,
          child: TickerMode(
            enabled: i == _selectedIndex && !_railFocused,
            child: rawPages[i],
          ),
        ),
    ];

    final bodyContent = IndexedStack(
      index: _selectedIndex,
      children: pages,
    );

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _handleBackAction();
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _handleShellKeyEvent,
        child: isWide
            ? _buildWideLayout(bodyContent)
            : _buildMobileLayout(bodyContent),
      ),
    );
  }

  Widget _navigationBackdrop({
    required double sigma,
    required Widget child,
  }) {
    if (CupoDeviceProfile.isTvMode(context) ||
        CupoDeviceProfile.isLowMemoryAndroid) {
      return ColoredBox(
        color: CupoColors.surface.withValues(alpha: 0.94),
        child: child,
      );
    }
    return BackdropFilter(
      filter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
      child: child,
    );
  }

  Widget _buildWideLayout(Widget content) {
    final activeSiteName = _navigation.$1 ?? '未选站源';
    final viewPadding = MediaQuery.paddingOf(context);
    final leftInset = viewPadding.left;
    final topInset = viewPadding.top;
    final bottomInset = viewPadding.bottom;
    const collapsedRailWidth = 72.0;
    const expandedRailWidth = 204.0;

    return Scaffold(
      backgroundColor: CupoColors.canvas,
      body: Stack(
        children: [
          // Content offset by collapsed rail width + horizontal left SafeArea
          // so notched/foldable iOS landscape devices never crowd the rail.
          Positioned.fill(
            left: collapsedRailWidth + leftInset,
            child: MediaQuery.removePadding(
              context: context,
              removeLeft: true,
              child: FocusScope(
                node: _contentScopeNode,
                onKeyEvent: _handleContentKeyEvent,
                child: content,
              ),
            ),
          ),

          // Collapsible frosted-glass navigation rail (72px ⇄ 204px net icon/nav
          // area + leftInset) isolated in _railScopeNode and locked out of focus
          // traversal unless explicitly opened via left-edge D-Pad or hover.
          Positioned(
            top: 0,
            bottom: 0,
            left: 0,
            child: MouseRegion(
              onEnter: (_) => setState(() {
                _railHovered = true;
                _syncRailFocusLock();
              }),
              onExit: (_) {
                setState(() {
                  _railHovered = false;
                  _syncRailFocusLock();
                });
                if (!_railFocused && _railScopeNode.hasFocus) {
                  _railScopeNode.unfocus();
                  if (CupoFocusNavigationTracker.isRecentDirectionalNavigation) {
                    _focusContentFirst();
                  }
                }
              },
              child: FocusScope(
                node: _railScopeNode,
                canRequestFocus: _railFocusable,
                skipTraversal: !_railFocusable,
                descendantsAreFocusable: _railFocusable,
                descendantsAreTraversable: _railFocusable,
                onKeyEvent: _handleRailKeyEvent,
                onFocusChange: (hasFocus) {
                  if (!hasFocus) _cancelRailPreview();
                },
                child: ClipRect(
                  child: _navigationBackdrop(
                    sigma: 22,
                    child: AnimatedContainer(
                      key: const ValueKey('cupo_wide_rail'),
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      width: (_railExpanded
                              ? expandedRailWidth
                              : collapsedRailWidth) +
                          leftInset,
                      decoration: BoxDecoration(
                        color: CupoColors.surfaceGlass,
                        border: const Border(
                          right: BorderSide(color: CupoColors.hairline),
                        ),
                        boxShadow: _railExpanded
                            ? [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.48),
                                  blurRadius: 28,
                                ),
                              ]
                            : const [],
                      ),
                      child: Padding(
                        padding: EdgeInsets.only(
                          left: leftInset,
                          top: topInset,
                          bottom: bottomInset,
                        ),
                        child: Column(
                          children: [
                            // Top Brand Mark
                            Padding(
                              padding:
                                  const EdgeInsets.fromLTRB(16, 20, 12, 22),
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: SingleChildScrollView(
                                  scrollDirection: Axis.horizontal,
                                  physics:
                                      const NeverScrollableScrollPhysics(),
                                  child: CupoBrandMark(
                                    logoSize: 34,
                                    showWordmark: _railExpanded,
                                    fontSize: 18,
                                  ),
                                ),
                              ),
                            ),

                            // 6 Nav Destinations (focus-to-switch 120ms debounced)
                            Expanded(
                              child: ListView.separated(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                                itemCount: _destinations.length,
                                separatorBuilder: (_, _) =>
                                    const SizedBox(height: 6),
                                itemBuilder: (_, idx) {
                                  final dest = _destinations[idx];
                                  final selected = idx == _selectedIndex;
                                  final showDot = idx == 5 && _hasUpdate;
                                  return _RailNavTile(
                                    focusNode: _railItemNodes[idx],
                                    canRequestFocus: _railFocusable,
                                    skipTraversal: !_railFocusable,
                                    icon: selected
                                        ? dest.activeIcon
                                        : dest.icon,
                                    label: dest.label,
                                    selected: selected,
                                    expanded: _railExpanded,
                                    showBadgeDot: showDot,
                                    onFocusGained: () =>
                                        _scheduleTabAutoSwitch(idx),
                                    onTap: () => _selectTab(
                                      idx,
                                      closeRail: _railFocused,
                                      focusContent: _railFocused,
                                    ),
                                  );
                                },
                              ),
                            ),

                            // Bottom quick multi-repo switcher (only in multi-repo mode)
                            if (widget.sourceManager.isMultiRepo)
                              Padding(
                                padding:
                                    const EdgeInsets.fromLTRB(10, 6, 10, 2),
                                child: _RailNavTile(
                                  key: const ValueKey('rail_quick_switch_repo_btn'),
                                  focusNode: _repoSwitchNode,
                                  canRequestFocus: _railFocusable,
                                  skipTraversal: !_railFocusable,
                                  icon: Icons.layers_rounded,
                                  label:
                                      '换仓 · ${widget.sourceManager.activeRepoDisplayName}',
                                  selected: false,
                                  expanded: _railExpanded,
                                  accentIconColor: CupoColors.gold,
                                  onFocusGained: () => _tabFocusTimer?.cancel(),
                                  onTap: () {
                                    _cancelRailPreview();
                                    _showMultiRepoSwitcherDialog();
                                  },
                                ),
                              ),

                            // Bottom quick site switcher (confirm-only, never
                            // auto-opens dialog when merely focused)
                            Padding(
                              padding:
                                  const EdgeInsets.fromLTRB(10, 8, 10, 14),
                              child: _RailNavTile(
                                focusNode: _siteSwitchNode,
                                canRequestFocus: _railFocusable,
                                skipTraversal: !_railFocusable,
                                icon: Icons.swap_horiz_rounded,
                                label: activeSiteName,
                                selected: false,
                                expanded: _railExpanded,
                                accentIconColor: CupoColors.gold,
                                onFocusGained: () => _tabFocusTimer?.cancel(),
                                onTap: () {
                                  _cancelRailPreview();
                                  _showSiteSwitcherDialog();
                                },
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
    );
  }

  Widget _buildMobileLayout(Widget content) {
    final activeSiteName = _navigation.$1 ?? '导入站源';
    // Only Home (0) and Browse (1) keep the top cinema brand + site switcher bar;
    // Search / Library / Live / Settings reclaim those ~56px for content.
    final showMobileTopBar = _selectedIndex == 0 || _selectedIndex == 1;

    return Scaffold(
      backgroundColor: CupoColors.canvas,
      body: Column(
        children: [
          if (showMobileTopBar)
            SafeArea(
              bottom: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
                child: Row(
                  children: [
                    const CupoBrandMark(logoSize: 28, fontSize: 17),
                    const Spacer(),
                    if (widget.sourceManager.isMultiRepo) ...[
                      InkWell(
                        key: const ValueKey('mobile_quick_switch_repo_btn'),
                        onTap: _showMultiRepoSwitcherDialog,
                        borderRadius: BorderRadius.circular(20),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: CupoColors.gold.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: CupoColors.gold.withValues(alpha: 0.5),
                            ),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.layers_rounded,
                                size: 14,
                                color: CupoColors.gold,
                              ),
                              SizedBox(width: 4),
                              Text(
                                '换仓',
                                style: TextStyle(
                                  color: CupoColors.gold,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    InkWell(
                      onTap: _showSiteSwitcherDialog,
                      borderRadius: BorderRadius.circular(20),
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 168),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: CupoColors.surface,
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: CupoColors.hairline),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.swap_horiz_rounded,
                              size: 15,
                              color: CupoColors.gold,
                            ),
                            const SizedBox(width: 5),
                            Flexible(
                              child: Text(
                                activeSiteName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: CupoColors.textPrimary,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Expanded(
            child: MediaQuery.removePadding(
              context: context,
              removeTop: showMobileTopBar,
              removeBottom: true,
              child: content,
            ),
          ),
        ],
      ),
      bottomNavigationBar: ClipRect(
        child: _navigationBackdrop(
          sigma: 20,
          child: Container(
            decoration: const BoxDecoration(
              color: Color(0xE00E1017),
              border: Border(top: BorderSide(color: CupoColors.hairline)),
            ),
            child: SafeArea(
              top: false,
              child: SizedBox(
                height: 60,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    for (var i = 0; i < _destinations.length; i++)
                      _MobileBottomItem(
                        icon: i == _selectedIndex
                            ? _destinations[i].activeIcon
                            : _destinations[i].icon,
                        label: _destinations[i].label,
                        selected: i == _selectedIndex,
                        showBadgeDot: i == 5 && _hasUpdate,
                        onTap: () => _selectTab(i),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RailNavTile extends StatefulWidget {
  const _RailNavTile({
    super.key,
    required this.focusNode,
    required this.canRequestFocus,
    required this.skipTraversal,
    required this.icon,
    required this.label,
    required this.selected,
    required this.expanded,
    required this.onTap,
    this.onFocusGained,
    this.accentIconColor,
    this.showBadgeDot = false,
  });

  final FocusNode focusNode;
  final bool canRequestFocus;
  final bool skipTraversal;
  final IconData icon;
  final String label;
  final bool selected;
  final bool expanded;
  final VoidCallback onTap;
  final VoidCallback? onFocusGained;
  final Color? accentIconColor;
  final bool showBadgeDot;

  @override
  State<_RailNavTile> createState() => _RailNavTileState();
}

class _RailNavTileState extends State<_RailNavTile> {
  bool _focused = false;
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final showLabel = widget.expanded && constraints.maxWidth >= 110;
        return Focus(
          focusNode: widget.focusNode,
          canRequestFocus: widget.canRequestFocus,
          skipTraversal: widget.skipTraversal,
          onFocusChange: (f) {
            if (_focused != f) setState(() => _focused = f);
            if (f) widget.onFocusGained?.call();
          },
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) {
              if (!_hovered) setState(() => _hovered = true);
            },
            onExit: (_) {
              if (_hovered) setState(() => _hovered = false);
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                height: 46,
                padding: EdgeInsets.symmetric(horizontal: showLabel ? 14 : 0),
                decoration: BoxDecoration(
                  color: widget.selected
                      ? CupoColors.red.withValues(alpha: 0.22)
                      : (_focused || _hovered
                          ? Colors.white.withValues(alpha: 0.10)
                          : Colors.transparent),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: _focused
                        ? Colors.white.withValues(alpha: 0.96)
                        : (widget.selected
                            ? CupoColors.red.withValues(alpha: 0.65)
                            : Colors.transparent),
                    width: _focused ? 2.0 : 1.0,
                  ),
                  boxShadow: _focused
                      ? [
                          BoxShadow(
                            color: Colors.white.withValues(alpha: 0.18),
                            blurRadius: 10,
                          ),
                        ]
                      : const [],
                ),
                child: ClipRect(
                  child: Row(
                    mainAxisAlignment: showLabel
                        ? MainAxisAlignment.start
                        : MainAxisAlignment.center,
                    children: [
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Icon(
                            widget.icon,
                            size: 22,
                            color: widget.selected
                                ? CupoColors.red
                                : (_focused
                                    ? Colors.white
                                    : (widget.accentIconColor ??
                                        CupoColors.textSecondary)),
                          ),
                          if (widget.showBadgeDot)
                            Positioned(
                              right: -2,
                              top: -2,
                              child: Container(
                                key: const ValueKey('settings_update_dot'),
                                width: 8,
                                height: 8,
                                decoration: const BoxDecoration(
                                  color: CupoColors.red,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (showLabel) ...[
                        const SizedBox(width: 14),
                        Expanded(
                          child: Text(
                            widget.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: widget.selected || _focused
                                  ? Colors.white
                                  : CupoColors.textPrimary,
                              fontSize: 14,
                              fontWeight: widget.selected || _focused
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _MobileBottomItem extends StatelessWidget {
  const _MobileBottomItem({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.showBadgeDot = false,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool showBadgeDot;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: InkWell(
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                Icon(
                  icon,
                  size: 22,
                  color: selected ? CupoColors.red : CupoColors.textSecondary,
                ),
                if (showBadgeDot)
                  Positioned(
                    right: -3,
                    top: -2,
                    child: Container(
                      key: const ValueKey('settings_update_dot'),
                      width: 8,
                      height: 8,
                      decoration: const BoxDecoration(
                        color: CupoColors.red,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                color: selected ? Colors.white : CupoColors.textSecondary,
                fontSize: 10.5,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
