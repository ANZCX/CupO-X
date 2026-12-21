import 'dart:async';
import 'dart:io' show File, FileSystemException, Platform;

import 'package:flutter/foundation.dart'
    show debugPrint, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:window_manager/window_manager.dart';

import '../../core/cloud/local_stream_proxy.dart';
import '../../core/cloud/pan_resolver.dart';
import '../../core/models/live_models.dart';
import '../../core/models/playback_models.dart' hide SubtitleTrack;
import '../../core/models/vod_item.dart';
import '../../core/player/dovi_p5_shader.dart';
import '../../core/player/live_channel_navigator.dart';
import '../../core/player/mpv_error_classifier.dart';
import '../../core/player/player_aspect_mode.dart';
import '../../core/player/stream_throttle_guard.dart';
import '../../core/sources/source_manager.dart';
import '../../core/utils/crash_blackbox.dart';
import '../../core/utils/device_profile.dart';
import '../../core/utils/title_cleaner.dart';
import '../theme/cupo_theme.dart';
import '../widgets/episode_picker_widgets.dart';
import '../widgets/player_touch_gesture_layer.dart';
import '../widgets/tv_focusable.dart';

/// Native `media_kit` (`libmpv`) 4K hardware-accelerated cinema player
/// supporting both VOD (with Quark/UC 4K direct resolution, history resume,
/// episode drawer, audio/subtitle tracks) and Live TV (with multi-line and
/// channel switching).
class PlayerPage extends StatefulWidget {
  const PlayerPage.vod({
    super.key,
    required this.sourceManager,
    required VodItem this.vod,
    this.initialRouteIndex = 0,
    this.initialEpisodeIndex = 0,
    this.initialPositionMs = 0,
    this.onOpenCloudSettings,
    @visibleForTesting this.testDisableNativePlayer = false,
  })  : liveGroups = const [],
        initialLiveGroupIndex = 0,
        initialLiveChannelIndex = 0,
        initialLiveLineIndex = 0,
        liveSourceUrl = '',
        testOnLiveOpen = null;

  const PlayerPage.live({
    super.key,
    required this.sourceManager,
    required this.liveGroups,
    this.initialLiveGroupIndex = 0,
    this.initialLiveChannelIndex = 0,
    this.initialLiveLineIndex = 0,
    this.liveSourceUrl = '',
    @visibleForTesting this.testDisableNativePlayer = false,
    @visibleForTesting this.testOnLiveOpen,
  })  : vod = null,
        initialRouteIndex = 0,
        initialEpisodeIndex = 0,
        initialPositionMs = 0,
        onOpenCloudSettings = null;

  final SourceManager sourceManager;
  final VodItem? vod;
  final int initialRouteIndex;
  final int initialEpisodeIndex;
  final int initialPositionMs;
  final VoidCallback? onOpenCloudSettings;
  final bool testDisableNativePlayer;
  final Future<void> Function(String url)? testOnLiveOpen;

  final List<LiveGroup> liveGroups;
  final int initialLiveGroupIndex;
  final int initialLiveChannelIndex;
  final int initialLiveLineIndex;
  final String liveSourceUrl;

  bool get isLiveMode => vod == null;

  @visibleForTesting
  static void debugPlayback(
    State<PlayerPage> state, {
    Duration? position,
    Duration? duration,
    Duration? buffered,
  }) {
    final session = state as _PlayerPageState;
    if (duration != null) {
      session._duration = duration;
      session._publishProgress();
    }
    if (buffered != null) session._onBuffer(buffered);
    if (position != null) session._onPosition(position);
  }

  @visibleForTesting
  static void debugProxyBuffering(State<PlayerPage> state, double speedBps) {
    final session = state as _PlayerPageState;
    session._isBuffering = true;
    session._isProxyAccelerated = true;
    session._proxySpeedBps = speedBps;
    session._publishBufferStatus();
  }

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  static const List<double> _speedOptions = [0.75, 1.0, 1.25, 1.5, 2.0, 3.0];

  bool _isDisposing = false;
  Player? _player;
  late final _mpvBuffers = CupoDeviceProfile.recommendedMpvBufferProfile(
    isConstrained: CupoDeviceProfile.isConstrainedTvOrLowMem,
    isLiveMode: widget.isLiveMode,
  );
  VideoController? _videoController;
  final GlobalKey<VideoState> _videoKey = GlobalKey<VideoState>();
  final FocusNode _keyboardFocusNode = FocusNode(debugLabel: 'PlayerRoot');
  final FocusNode _osdAspectFocusNode = FocusNode(debugLabel: 'PlayerOsdAspect');
  final FocusScopeNode _errorScopeNode =
      FocusScopeNode(debugLabel: 'PlayerErrorScope');
  final FocusNode _errorPrimaryFocusNode =
      FocusNode(debugLabel: 'PlayerErrorPrimary');

  final List<StreamSubscription<dynamic>> _subs = [];
  Future<void>? _mpvTuningFuture;
  Timer? _osdTimer;
  Timer? _progressSaveTimer;
  Timer? _hudHintTimer;
  Timer? _statsTimer;
  Timer? _liveConnectWatchdog;
  final LiveZapDebouncer _liveZapDebouncer = LiveZapDebouncer();

  // VOD state
  late int _routeIndex;
  late int _episodeIndex;
  int _pendingSeekMs = 0;
  List<StreamVariant> _variants = const [];
  int _selectedVariantIndex = 0;
  String? _activeProxyToken;
  bool _isProxyAccelerated = false;
  bool _hasReceivedValidPlayback = false;
  bool _retriedDirectWithoutProxy = false;
  int _autoFallbackStep = 0;

  // Live state
  late int _liveGroupIndex;
  late int _liveChannelIndex;
  late int _liveLineIndex;
  bool _isLiveDrawerOpen = false;
  bool _isModalSheetOpen = false;
  bool _wasErrorVisible = false;
  final Set<int> _liveTriedLines = {};

  // Playback telemetry
  final _playing = ValueNotifier(false);
  bool get _isPlaying => _playing.value;
  final _timeline = ValueNotifier((
    position: Duration.zero,
    duration: Duration.zero,
    buffered: Duration.zero,
    preview: null as double?,
  ));
  final _bufferStatus = ValueNotifier((false, ''));
  final _telemetry = ValueNotifier((false, ''));
  (String, int, int, int, int)? _lastSaved;

  bool _isBuffering = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _bufferedPosition = Duration.zero;
  double _bufferingPercent = 0.0;
  double _proxySpeedBps = 0.0;
  int _proxyActiveWorkers = 0;
  int _proxyEffectiveWorkers = 0;
  int _proxyMaxWorkers = 0;
  final AccountThrottleAutoSwitchGuard _throttleGuard =
      AccountThrottleAutoSwitchGuard();
  bool _hasAutoSwitchedThrottledStream = false;
  double _volume = 100.0;
  double _lastNonZeroVolume = 100.0;
  double _speed = 1.0;
  String _aspectMode = 'fit';
  bool _isDesktopFullscreen = false;
  bool _enteredDesktopFullscreen = false;
  bool _isDraggingSlider = false;
  double _dragSliderMs = 0;

  // Resolve & UI state
  int _loadSeq = 0;
  bool _isResolving = true;
  String _resolvingHint = '正在解析播放地址...';
  String _qualityLabel = '';
  String _errorMessage = '';
  final MpvStreamErrorSelfHealState _streamErrorSelfHeal =
      MpvStreamErrorSelfHealState();
  bool _needsCloudAuth = false;
  bool _osdVisible = true;
  bool get _showOsd => _osdVisible;
  set _showOsd(bool visible) {
    _osdVisible = visible;
    if (visible) {
      _publishProgress();
      _publishBufferStatus();
    }
  }

  bool _osdChildFocused = false;
  String _centerHudHint = '';

  // Dolby Vision dual-engine (Apple native AVPlayerLayer EDR + cross-platform GPU shader)
  static const MethodChannel _nativeEdrChannel = MethodChannel(
    'com.cupox.player/native_edr_channel',
  );
  static const String _nativeEdrViewType = 'com.cupox.player/native_edr_view';

  DoviEnginePreference _doviPref = DoviEnginePreference.auto;
  ActiveDoviEngine _activeDoviEngine = ActiveDoviEngine.none;
  bool _isNativeEdrActive = false;
  bool _nativeEdrFailed = false;
  String? _doviContainer;
  int? _doviContainerProfile;
  String? _activeStreamUrl;
  Map<String, String> _activeStreamHeaders = const {};
  String? _mpvColorMatrix;
  String? _mpvColorLevels;
  String? _mpvPrimaries;
  String? _mpvGamma;
  String? _mpvPixelFormat;
  String? _mpvHwPixelFormat;
  String? _appliedDoviShaderKey;
  File? _tempDoviShaderFile;
  Timer? _nativeEdrTimeoutTimer;
  Future<void> _doviSyncQueue = Future<void>.value();

  bool get _isApple => !kIsWeb && (Platform.isIOS || Platform.isMacOS);

  bool get _isDesktop =>
      !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);
  bool get _shouldManageMobileOrientation =>
      !kIsWeb &&
      (Platform.isIOS ||
          (Platform.isAndroid && !CupoDeviceProfile.isAndroidTvNative));

  @override
  void initState() {
    super.initState();
    CrashBlackBox.instance.recordBreadcrumb('PLAYER', 'enter mode=${widget.isLiveMode ? "live" : "vod"}');
    final storage = widget.sourceManager.storage;
    _speed = storage.defaultSpeed;
    _aspectMode = storage.aspectRatioMode;
    _routeIndex = widget.initialRouteIndex;
    _episodeIndex = widget.initialEpisodeIndex;
    _pendingSeekMs = widget.initialPositionMs;
    _liveGroupIndex = widget.initialLiveGroupIndex;
    _liveChannelIndex = widget.initialLiveChannelIndex;
    _liveLineIndex = widget.initialLiveLineIndex;

    if (CupoDeviceProfile.isConstrainedTvOrLowMem) {
      PaintingBinding.instance.imageCache.clear();
      unawaited(CupoDeviceProfile.trimIdleContexts());
    }
    if (!widget.testDisableNativePlayer) {
      final player = Player(
        configuration: PlayerConfiguration(
          bufferSize: _mpvBuffers.playerBufferBytes,
        ),
      );
      _player = player;
      _videoController = VideoController(
        player,
        configuration: VideoControllerConfiguration(
          enableHardwareAcceleration: storage.hardwareDecode,
        ),
      );
      _mpvTuningFuture = _configureNativeMpv(
        hardwareDecode: storage.hardwareDecode,
      );

      _bindPlayerStreams();
      if (_isApple) {
        _nativeEdrChannel.setMethodCallHandler(_handleNativeEdrMethodCall);
      }
    }
    _enterImmersiveIfMobile();
    _syncDesktopFullscreenState();

    if (!widget.isLiveMode) {
      _progressSaveTimer = Timer.periodic(
        const Duration(seconds: 10),
        (_) => _persistWatchProgress(periodic: true),
      );
    }

    _loadCurrentMedia();
    _scheduleOsdAutoHide();
  }

  Future<void> _configureNativeMpv({required bool hardwareDecode}) async {
    if (_isDisposing || !mounted) return;
    try {
      final platform = _player?.platform;
      if (platform is! NativePlayer) return;

      final hwdec = hardwareDecode ? 'auto-safe' : 'no';
      final spec = _aspectSpec;
      final properties = <String, String>{
        'cache': 'yes',
        'cache-secs': _mpvBuffers.cacheSecs.toString(),
        'demuxer-max-bytes': _mpvBuffers.demuxerMaxBytes.toString(),
        'demuxer-max-back-bytes': _mpvBuffers.demuxerBackBytes.toString(),
        'demuxer-readahead-secs': _mpvBuffers.cacheSecs.toString(),
        'stream-buffer-size': _mpvBuffers.streamBufferBytes.toString(),
        'network-timeout': '20',
        'stream-lavf-o':
            'reconnect=1,reconnect_streamed=1,reconnect_delay_max=5',
        'hwdec': hwdec,
        'hr-seek': 'no',
        'video-aspect-override': spec.mpvAspectOverride,
        'keepaspect': spec.mpvKeepAspect,
        'panscan': spec.mpvPanscan,
      };

      for (final entry in properties.entries) {
        await _setMpvProperty(platform, entry.key, entry.value);
        if (_isDisposing || !mounted) return;
      }
    } catch (e) {
      debugPrint('[PlayerPage] mpv tuning failed: ${e.runtimeType}');
    }
  }

  Future<void> _setMpvProperty(
    NativePlayer platform,
    String key,
    String value,
  ) async {
    if (_isDisposing || !mounted) return;
    try {
      await platform.setProperty(key, value);
    } catch (e) {
      debugPrint('[PlayerPage] mpv $key failed: ${e.runtimeType}');
    }
  }

  void _pollProxyTelemetry() {
    if (!mounted) return;
    final token = _activeProxyToken;
    if (token == null || token.isEmpty) return;
    final stats = widget.sourceManager.panResolver.getProxyStats(token);
    var metadataChanged = false;
    if (stats.doviProfile != null && stats.doviProfile != _doviContainerProfile) {
      _doviContainerProfile = stats.doviProfile;
      metadataChanged = true;
    }
    if (stats.container != null && stats.container != _doviContainer) {
      _doviContainer = stats.container;
      metadataChanged = true;
    }
    if (metadataChanged) {
      _scheduleDoviSync();
    }
    final nextSpeed = stats.bytesPerSecond;
    final nextActive = stats.activeWorkers;
    final nextEffective = stats.effectiveConcurrency;
    final nextMax = stats.maxConcurrency;
    final workersChanged = nextActive != _proxyActiveWorkers ||
        nextEffective != _proxyEffectiveWorkers ||
        nextMax != _proxyMaxWorkers;
    final shouldRefreshUi = _isBuffering || _showOsd;
    if ((shouldRefreshUi &&
            ((nextSpeed - _proxySpeedBps).abs() >= 1024 || workersChanged)) ||
        (nextSpeed == 0 && _proxySpeedBps != 0)) {
      _proxySpeedBps = nextSpeed;
      _proxyActiveWorkers = nextActive;
      _proxyEffectiveWorkers = nextEffective;
      _proxyMaxWorkers = nextMax;
      _publishBufferStatus();
    }

    // Account-level UID global bucket hard-throttle guard:
    // Uses a 12s sliding cumulative window (triggering at >= 6s cumulative
    // throttling, including `speed == 0` full stalls) so intermittent
    // buffer -> play 1s -> buffer loops still smoothly auto-switch to the
    // highest available cloud-transcoded rate-limit-free variant.
    _checkAccountThrottleAutoSwitch(
      speedBps: nextSpeed,
      activeWorkers: nextActive,
    );
  }

  void _checkAccountThrottleAutoSwitch({
    required double speedBps,
    required int activeWorkers,
  }) {
    if (widget.isLiveMode ||
        _isResolving ||
        !_isProxyAccelerated ||
        _hasAutoSwitchedThrottledStream ||
        _variants.length <= 1) {
      _throttleGuard.reset();
      return;
    }
    if (!AccountThrottleAutoSwitchGuard.shouldSamplePlayback(
      isPlaying: _isPlaying,
      isDraggingSlider: _isDraggingSlider,
      hasError: _errorMessage.isNotEmpty,
      isResolving: _isResolving,
    )) {
      return;
    }
    final currentVariant =
        (_selectedVariantIndex >= 0 && _selectedVariantIndex < _variants.length)
            ? _variants[_selectedVariantIndex]
            : null;
    if (currentVariant == null ||
        AccountThrottleAutoSwitchGuard.isTranscodedVariant(currentVariant)) {
      _throttleGuard.reset();
      return;
    }
    final Duration? bufferedAhead = _duration.inMilliseconds > 0
        ? (_bufferedPosition > _position
            ? _bufferedPosition - _position
            : Duration.zero)
        : null;
    final triggered = _throttleGuard.recordSample(
      isBuffering: _isBuffering,
      speedBps: speedBps,
      activeWorkers: activeWorkers,
      bufferedAhead: bufferedAhead,
    );
    if (!triggered) return;

    final fallbackIdx =
        AccountThrottleAutoSwitchGuard.findTranscodedFallbackIndex(
      _variants,
      currentIndex: _selectedVariantIndex,
    );
    if (fallbackIdx == null) {
      _throttleGuard.reset();
      return;
    }
    _hasAutoSwitchedThrottledStream = true;
    _throttleGuard.reset();
    final target = _variants[fallbackIdx];
    _showHudHint('检测到账号原画限速，已自动切换至免限速 ${target.label}');
    unawaited(
      _openVariantAt(
        fallbackIdx,
        preservePosition: true,
        isAutoFallback: true,
      ),
    );
  }

  Future<void> _releaseActiveProxy({bool notify = true}) async {
    _statsTimer?.cancel();
    _statsTimer = null;
    final token = _activeProxyToken;
    _activeProxyToken = null;
    _isProxyAccelerated = false;
    _proxySpeedBps = 0;
    _proxyActiveWorkers = 0;
    _proxyEffectiveWorkers = 0;
    _proxyMaxWorkers = 0;
    _throttleGuard.reset();
    if (notify) _publishBufferStatus();
    _doviContainer = null;
    _doviContainerProfile = null;
    if (token != null && token.isNotEmpty) {
      await widget.sourceManager.panResolver.releaseProxyStream(token);
    }
  }

  void _publishProgress() {
    if (!_showOsd || widget.isLiveMode) return;
    _timeline.value = (
      position: _position,
      duration: _duration,
      buffered: _bufferedPosition,
      preview: _isDraggingSlider ? _dragSliderMs : null,
    );
    _publishTelemetry();
  }

  void _publishTelemetry() {
    if (_showOsd) _telemetry.value = (_isBuffering, _topTelemetryLabel);
  }

  void _publishBufferStatus() {
    _bufferStatus.value =
        (_isBuffering, _isBuffering ? _bufferingStatusLabel : '');
    _publishTelemetry();
  }

  void _onBuffer(Duration buffered) {
    _bufferedPosition = buffered;
    _publishProgress();
  }

  void _onPosition(Duration pos) {
    _position = pos;
    if (pos.inMilliseconds > 500) {
      _hasReceivedValidPlayback = true;
      _liveConnectWatchdog?.cancel();
    }
    final shouldAutoClearError = _streamErrorSelfHeal.onPlaybackPosition(
      errorMessage: _errorMessage,
      isPlaying: _isPlaying,
      isBuffering: _isBuffering,
      position: pos,
    );
    if (shouldAutoClearError) {
      debugPrint(
        '[PlayerPage] Auto-cleared mpv stream error after playback '
        'advanced to ${pos.inMilliseconds}ms: $_errorMessage',
      );
      setState(() => _errorMessage = '');
    }
    _publishProgress();
  }

  void _bindPlayerStreams() {
    final player = _player;
    if (player == null) return;
    _subs.add(
      player.stream.playing.listen((playing) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        _playing.value = playing;
      }),
    );
    _subs.add(
      player.stream.buffering.listen((buffering) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        _isBuffering = buffering;
        _publishBufferStatus();
      }),
    );
    _subs.add(
      player.stream.buffer.listen((buf) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        _onBuffer(buf);
      }),
    );
    _subs.add(
      player.stream.bufferingPercentage.listen((pct) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        if ((pct - _bufferingPercent).abs() >= 2 || pct >= 99) {
          _bufferingPercent = pct;
          _publishBufferStatus();
        }
      }),
    );
    _subs.add(
      player.stream.position.listen((pos) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        _onPosition(pos);
      }),
    );
    _subs.add(
      player.stream.duration.listen((dur) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        if (dur.inMilliseconds > 0) {
          _hasReceivedValidPlayback = true;
        }
        _duration = dur;
        _publishProgress();
        if (_pendingSeekMs > 0 && dur.inMilliseconds > 0) {
          final seekMs = _pendingSeekMs;
          _pendingSeekMs = 0;
          if (seekMs > 2000 && seekMs < dur.inMilliseconds - 3000) {
            final target = Duration(milliseconds: seekMs);
            _streamErrorSelfHeal.reanchor(target);
            player.seek(target);
            _showHudHint('已续播至 ${formatPlaybackTime(target.inMilliseconds)}');
          }
        }
      }),
    );
    _subs.add(
      player.stream.volume.listen((vol) {
        if (_isDisposing || !mounted || _isNativeEdrActive) return;
        setState(() => _volume = vol);
      }),
    );
    _subs.add(
      player.stream.completed.listen((completed) {
        if (_isDisposing || !mounted || _isNativeEdrActive || !completed || widget.isLiveMode) {
          return;
        }
        if (_hasNextEpisode) {
          _playEpisode(_episodeIndex + 1, seekMs: 0);
        }
      }),
    );
    _subs.add(
      player.stream.videoParams.listen((vp) {
        if (_isDisposing || !mounted) return;
        if (widget.isLiveMode && (vp.w ?? 0) > 0 && (vp.h ?? 0) > 0) {
          _hasReceivedValidPlayback = true;
          _liveConnectWatchdog?.cancel();
        }
        _mpvColorMatrix = vp.colormatrix;
        _mpvColorLevels = vp.colorlevels;
        _mpvPrimaries = vp.primaries;
        _mpvGamma = vp.gamma;
        _mpvPixelFormat = vp.pixelformat;
        _mpvHwPixelFormat = vp.hwPixelformat;
        _scheduleDoviSync();
      }),
    );
    _subs.add(
      player.stream.error.listen((err) {
        if (_isDisposing || !mounted || err.trim().isEmpty) return;
        if (MpvErrorClassifier.isNonFatalHardwareDecodeNoise(err)) {
          debugPrint('[PlayerPage] Ignored non-fatal mpv hwdec log: $err');
          return;
        }
        if (_tryAutoFallbackOnError(err)) {
          return;
        }
        setState(() {
          _errorMessage = '播放异常：$err';
          _streamErrorSelfHeal.recordStreamError(_position);
          _showOsd = true;
        });
      }),
    );
  }

  void _scheduleDoviSync() {
    if (_isDisposing || !mounted) return;
    _doviSyncQueue = _doviSyncQueue.then((_) => _syncDoviCorrection()).catchError(
      (Object e) => debugPrint('[PlayerPage] Dolby sync failed: ${e.runtimeType}'),
    );
  }

  DoviDetectionInput _buildDoviDetectionInput() {
    final ep = _currentEpisode;
    final variant = (_selectedVariantIndex >= 0 && _selectedVariantIndex < _variants.length)
        ? _variants[_selectedVariantIndex]
        : null;
    return DoviDetectionInput(
      title: widget.vod?.title ?? '',
      episodeName: ep?.name ?? '',
      fileName: ep?.panFileName ?? '',
      qualityLabel: variant?.label ?? _qualityLabel,
      streamUrl: _activeStreamUrl ?? variant?.url ?? '',
      container: _doviContainer,
      containerDoviProfile: _doviContainerProfile,
      colormatrix: _mpvColorMatrix,
      colorlevels: _mpvColorLevels,
      primaries: _mpvPrimaries,
      gamma: _mpvGamma,
      pixelformat: _mpvPixelFormat,
      hwPixelformat: _mpvHwPixelFormat,
      nativeEdrFailed: _nativeEdrFailed,
    );
  }

  Future<void> _handleNativeEdrMethodCall(MethodCall call) async {
    if (_isDisposing || !mounted || call.method != 'onState') return;
    final args = call.arguments;
    if (args is! Map) return;
    if (!_isNativeEdrActive) return;

    final failed = args['failed'] == true;
    final completed = args['completed'] == true;
    final playing = args['isPlaying'] == true;
    final buffering = args['isBuffering'] == true;
    final posMs = (args['positionMs'] as num?)?.toInt() ?? 0;
    final durMs = (args['durationMs'] as num?)?.toInt() ?? 0;

    if (failed) {
      await _fallbackFromNativeEdrToMpv(
        reason: '原生 EDR 不兼容当前流，已无缝切换至 GPU 校色',
      );
      return;
    }

    if (durMs > 0 || posMs > 500) {
      _hasReceivedValidPlayback = true;
      _nativeEdrTimeoutTimer?.cancel();
    }

    _playing.value = playing;
    _isBuffering = buffering;
    if (posMs >= 0) _position = Duration(milliseconds: posMs);
    if (durMs > 0) _duration = Duration(milliseconds: durMs);
    _publishProgress();
    _publishBufferStatus();

    if (completed && !widget.isLiveMode && _hasNextEpisode) {
      _playEpisode(_episodeIndex + 1, seekMs: 0);
    }
  }

  Future<void> _disposeNativeEdrPlayer() async {
    _nativeEdrTimeoutTimer?.cancel();
    _nativeEdrTimeoutTimer = null;
    if (!_isApple) return;
    try {
      await _nativeEdrChannel.invokeMethod<void>('dispose');
    } catch (e) {
      debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
    }
    if (!_isDisposing && mounted && _isNativeEdrActive) {
      setState(() => _isNativeEdrActive = false);
    } else {
      _isNativeEdrActive = false;
    }
  }

  String _resolveNativeEdrStreamUrl() {
    final token = _activeProxyToken;
    if (token != null && token.isNotEmpty) {
      final mp4Url = widget.sourceManager.panResolver.buildMp4ProxyUrl(token);
      if (mp4Url != null && mp4Url.isNotEmpty) {
        return mp4Url;
      }
    }
    return _activeStreamUrl ?? '';
  }

  Future<void> _openInNativeAppleEdr({required int positionMs}) async {
    if (_isDisposing || !mounted || !_isApple) return;
    final streamUrl = _resolveNativeEdrStreamUrl();
    if (streamUrl.isEmpty) return;

    try {
      await _player?.pause();
    } catch (e) {
      debugPrint('[PlayerPage] pause failed: ${e.runtimeType}');
    }
    if (_isDisposing || !mounted) return;

    _hasReceivedValidPlayback = false;
    _nativeEdrTimeoutTimer?.cancel();
    setState(() {
      _isNativeEdrActive = true;
      _activeDoviEngine = ActiveDoviEngine.nativeAppleEdr;
      _isBuffering = true;
      _publishBufferStatus();
    });

    final token = _activeProxyToken;
    final headers = (token != null && token.isNotEmpty)
        ? const <String, String>{}
        : _activeStreamHeaders;

    try {
      await _nativeEdrChannel.invokeMethod<void>('setVideoGravity', {
        'mode': _aspectSpec.appleVideoGravity,
      });
      if (_isDisposing || !mounted) return;
      await _nativeEdrChannel.invokeMethod<void>('open', {
        'url': streamUrl,
        'headers': headers,
        'positionMs': positionMs,
        'speed': _speed,
        'volume': _volume,
        'autoplay': true,
      });
      if (_isDisposing || !mounted) return;
      _nativeEdrTimeoutTimer = Timer(const Duration(seconds: 10), () {
        if (mounted && _isNativeEdrActive && !_hasReceivedValidPlayback) {
          unawaited(
            _fallbackFromNativeEdrToMpv(
              reason: '原生 EDR 缓冲超时，已切换至 GPU 校色',
            ),
          );
        }
      });
    } catch (e) {
      debugPrint('[PlayerPage] EDR open failed: ${e.runtimeType}');
      await _fallbackFromNativeEdrToMpv(
        reason: '原生 EDR 启动失败，已切换至 GPU 校色',
      );
    }
  }

  Future<void> _resumeMpvFromNativeEdr() async {
    if (_isDisposing || !mounted) return;
    final resumeMs = _position.inMilliseconds;
    await _disposeNativeEdrPlayer();
    if (_isDisposing || !mounted) return;
    _pendingSeekMs = resumeMs > 1500 ? resumeMs : 0;
    final url = _activeStreamUrl;
    if (url != null && url.isNotEmpty) {
      _streamErrorSelfHeal.clear();
      await _mpvTuningFuture;
      if (_isDisposing || !mounted) return;
      await _player?.open(
        Media(
          url,
          httpHeaders:
              _activeStreamHeaders.isNotEmpty ? _activeStreamHeaders : null,
        ),
      );
      if (_isDisposing || !mounted) return;
      await _player?.setRate(_speed);
      if (_isDisposing || !mounted) return;
      await _player?.setVolume(_volume);
      if (_isDisposing || !mounted) return;
      await _applyAspectToUnderlyingEngines(_aspectSpec);
      if (_isDisposing || !mounted) return;
      _syncVideoViewAspectParameters(_aspectSpec);
    }
  }

  Future<void> _fallbackFromNativeEdrToMpv({required String reason}) async {
    if (_isDisposing || !mounted) return;
    _nativeEdrFailed = true;
    await _resumeMpvFromNativeEdr();
    if (_isDisposing || !mounted) return;
    _showHudHint(reason);
    _scheduleDoviSync();
  }

  Future<void> _syncDoviCorrection() async {
    if (_isDisposing || !mounted) return;
    if (widget.isLiveMode) return;

    final seq = _loadSeq;
    final requireProfile5 = CupoDeviceProfile.isConstrainedTvOrLowMem &&
        _doviPref == DoviEnginePreference.auto;
    final targetEngine = requireProfile5 && _doviContainerProfile != 5
        ? ActiveDoviEngine.none
        : DoviP5Shader.selectEngine(
            _buildDoviDetectionInput(),
            isApple: _isApple,
            preference: _doviPref,
          );

    if (targetEngine == ActiveDoviEngine.nativeAppleEdr) {
      if (!_isNativeEdrActive && (_activeStreamUrl?.isNotEmpty ?? false)) {
        final resumeMs = _position.inMilliseconds > 1500
            ? _position.inMilliseconds
            : _pendingSeekMs;
        await _openInNativeAppleEdr(positionMs: resumeMs);
      } else if (mounted && _activeDoviEngine != ActiveDoviEngine.nativeAppleEdr) {
        setState(() => _activeDoviEngine = ActiveDoviEngine.nativeAppleEdr);
      }
      return;
    }

    if (_isNativeEdrActive) {
      await _resumeMpvFromNativeEdr();
      if (_isDisposing || !mounted) return;
    }

    final platform = _player?.platform;
    if (platform is! NativePlayer) return;

    final shouldEnableShader = targetEngine == ActiveDoviEngine.mpvGpuShader;
    final matrixKey = DoviP5Shader.normalizeColorMatrix(_mpvColorMatrix);
    final levelsKey = DoviP5Shader.normalizeColorLevels(_mpvColorLevels);
    final nextKey = shouldEnableShader ? '$matrixKey/$levelsKey' : 'off';

    if (nextKey != _appliedDoviShaderKey) {
      _appliedDoviShaderKey = nextKey;
      final storage = widget.sourceManager.storage;

      if (shouldEnableShader) {
        final file = await DoviP5Shader.writeTempShaderFile(
          colormatrix: _mpvColorMatrix,
          colorlevels: _mpvColorLevels,
        );
        if (_isDisposing || !mounted || seq != _loadSeq) {
          _deleteShader(file);
          return;
        }
        final prevFile = _tempDoviShaderFile;
        _tempDoviShaderFile = file;
        if (prevFile != null && prevFile.path != file.path) {
          _deleteShader(prevFile);
        }

        if (!kIsWeb && Platform.isAndroid && storage.hardwareDecode) {
          await _setMpvProperty(platform, 'hwdec', 'mediacodec-copy');
          if (_isDisposing || !mounted || seq != _loadSeq) return;
        }
        await _setMpvProperty(platform, 'glsl-shaders', file.path);
        if (_isDisposing || !mounted) return;
      } else {
        await _setMpvProperty(platform, 'glsl-shaders', '');
        if (_isDisposing || !mounted) return;
        if (!kIsWeb && Platform.isAndroid) {
          await _setMpvProperty(
            platform,
            'hwdec',
            storage.hardwareDecode ? 'auto-safe' : 'no',
          );
          if (_isDisposing || !mounted) return;
        }
      }
    }

    if (!_isDisposing && mounted && seq == _loadSeq) {
      setState(() => _activeDoviEngine = targetEngine);
    }
  }

  void _cycleDoviMode() {
    final DoviEnginePreference next;
    if (_isApple) {
      next = switch (_doviPref) {
        DoviEnginePreference.auto => DoviEnginePreference.nativeEdr,
        DoviEnginePreference.nativeEdr => DoviEnginePreference.gpuShader,
        DoviEnginePreference.gpuShader => DoviEnginePreference.off,
        DoviEnginePreference.off => DoviEnginePreference.auto,
      };
    } else {
      next = switch (_doviPref) {
        DoviEnginePreference.auto => DoviEnginePreference.gpuShader,
        DoviEnginePreference.gpuShader => DoviEnginePreference.off,
        DoviEnginePreference.nativeEdr => DoviEnginePreference.off,
        DoviEnginePreference.off => DoviEnginePreference.auto,
      };
    }
    setState(() => _doviPref = next);
    _scheduleDoviSync();

    final input = _buildDoviDetectionInput();
    final hint = switch (next) {
      DoviEnginePreference.auto => '杜比引擎：自动探测',
      DoviEnginePreference.nativeEdr => (_isApple && !input.supportsAppleNativeEdr)
          ? 'MKV 容器暂不支持苹果原生 EDR，已切回 GPU 校色'
          : '杜比引擎：苹果原生 1600nit EDR',
      DoviEnginePreference.gpuShader => '杜比引擎：GPU 着色器校色',
      DoviEnginePreference.off => '杜比引擎：已关闭',
    };
    _showHudHint(hint);
    _wakeOsd();
  }

  String get _doviPillLabel {
    if (_isApple) {
      return switch (_doviPref) {
        DoviEnginePreference.nativeEdr =>
          _activeDoviEngine == ActiveDoviEngine.nativeAppleEdr
              ? '杜比·原生EDR'
              : '杜比·GPU校色',
        DoviEnginePreference.gpuShader => '杜比·GPU校色',
        DoviEnginePreference.off => '杜比·关',
        DoviEnginePreference.auto => switch (_activeDoviEngine) {
            ActiveDoviEngine.nativeAppleEdr => '杜比·自动(EDR)',
            ActiveDoviEngine.mpvGpuShader => '杜比·自动(GPU)',
            ActiveDoviEngine.none => '杜比引擎',
          },
      };
    }
    return switch (_doviPref) {
      DoviEnginePreference.gpuShader => '杜比校色·开',
      DoviEnginePreference.nativeEdr => '杜比校色·开',
      DoviEnginePreference.off => '杜比校色·关',
      DoviEnginePreference.auto =>
        _activeDoviEngine == ActiveDoviEngine.mpvGpuShader
            ? '杜比校色·自动(开)'
            : '杜比校色',
    };
  }

  Future<void> _togglePlayOrPause() async {
    if (_isDisposing || !mounted) return;
    _liveConnectWatchdog?.cancel();
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>(_isPlaying ? 'pause' : 'play');
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    await _player?.playOrPause();
  }

  Future<void> _seekToPosition(Duration target) async {
    if (_isDisposing || !mounted) return;
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>(
          'seekTo',
          {'positionMs': target.inMilliseconds},
        );
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    _streamErrorSelfHeal.reanchor(target);
    await _player?.seek(target);
  }

  Future<void> _setPlaybackRate(double rate) async {
    if (_isDisposing || !mounted) return;
    setState(() => _speed = rate);
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>('setSpeed', {'speed': rate});
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    await _player?.setRate(rate);
  }

  Future<void> _setPlaybackVolume(double v) async {
    if (_isDisposing || !mounted) return;
    final clamped = v.clamp(0.0, 100.0);
    setState(() => _volume = clamped);
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>('setVolume', {'volume': clamped});
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    await _player?.setVolume(clamped);
  }

  /// Automatic resilience on startup / format errors:
  /// - Live TV mode: seamlessly fails over across untried backup lines of the
  ///   current channel (with strict visited-set anti-loop guard).
  /// - VOD mode:
  ///   1. If currently routed through [LocalStreamProxy], silently retry the same
  ///      variant directly (`upstreamUrl` + `upstreamHeaders`) once.
  ///   2. If direct playback also fails and a fallback quality variant exists
  ///      (e.g. `4K 流畅` / `2K` / `超清` HLS), switch automatically with a light HUD hint.
  bool _tryAutoFallbackOnError(String err, {bool fromOpenCatch = false}) {
    if (!fromOpenCatch &&
        MpvErrorClassifier.isNonFatalHardwareDecodeNoise(err)) {
      return false;
    }
    if (widget.isLiveMode) {
      // Ignore asynchronous duplicate mpv errors while actively switching
      // live lines or channels so a stale error never kills the new line.
      if (_isResolving && !fromOpenCatch) return true;
      final ch = _currentLiveChannel;
      if (ch == null || ch.urls.length <= 1) return false;
      final currentIdx = _liveLineIndex.clamp(0, ch.urls.length - 1);
      _liveTriedLines.add(currentIdx);
      final nextIdx = LiveChannelNavigator.nextFailoverLineIndex(
        totalLines: ch.urls.length,
        currentLineIndex: currentIdx,
        triedLineIndices: _liveTriedLines,
      );
      if (nextIdx == null) return false;
      _liveConnectWatchdog?.cancel();
      _streamErrorSelfHeal.clear();
      setState(() {
        _liveLineIndex = nextIdx;
        _errorMessage = '';
      });
      _showHudHint('线路 ${currentIdx + 1} 失败，自动切换备用源 ${nextIdx + 1}...');
      unawaited(_loadCurrentLiveChannel(isAutoFailover: true));
      return true;
    }
    if (_isResolving || _variants.isEmpty) return false;
    final lower = err.toLowerCase();
    // Strict fatal startup/format failure check: NEVER silently bypass
    // LocalStreamProxy to single-connection direct mode on transient/non-fatal
    // mpv messages (e.g. subtitle/audio track warnings before first frame).
    final isFatalOpenOrFormatError =
        lower.contains('failed to recognize file format') ||
            lower.contains('could not open') ||
            lower.contains('error loading') ||
            lower.contains('loading failed') ||
            lower.contains('unable to open') ||
            lower.contains('connection refused') ||
            lower.contains('http error 4') ||
            lower.contains('http error 5');
    if (!isFatalOpenOrFormatError) return false;

    // Priority rate-limit guard: if an original download stream hits HTTP
    // 429/403 risk-control/throttling and a rate-limit-free transcoded variant
    // is available, switch directly to the transcoded stream instead of
    // downgrading to single-connection direct original playback!
    final currentVariant =
        (_selectedVariantIndex >= 0 && _selectedVariantIndex < _variants.length)
            ? _variants[_selectedVariantIndex]
            : null;
    if (AccountThrottleAutoSwitchGuard.isRateLimitError(err) &&
        currentVariant != null &&
        !AccountThrottleAutoSwitchGuard.isTranscodedVariant(currentVariant) &&
        _autoFallbackStep < 2) {
      final transcodedIdx =
          AccountThrottleAutoSwitchGuard.findTranscodedFallbackIndex(
        _variants,
        currentIndex: _selectedVariantIndex,
      );
      if (transcodedIdx != null) {
        _autoFallbackStep = 2;
        _hasAutoSwitchedThrottledStream = true;
        _throttleGuard.reset();
        final target = _variants[transcodedIdx];
        _showHudHint('原画通道触发网盘限流，已自动切换至免限速 ${target.label}');
        unawaited(
          _openVariantAt(
            transcodedIdx,
            preservePosition: _position.inMilliseconds > 2000,
            forceBypassProxy: false,
            isAutoFallback: true,
          ),
        );
        return true;
      }
    }

    // Stage 1: bypass LocalStreamProxy only on confirmed fatal open/format errors
    // (never silently) so cloud streams stay multi-connection accelerated.
    if (_isProxyAccelerated &&
        !_retriedDirectWithoutProxy &&
        _autoFallbackStep == 0) {
      _retriedDirectWithoutProxy = true;
      _autoFallbackStep = 1;
      _showHudHint('代理兼容重试（单路直连）...');
      unawaited(
        _openVariantAt(
          _selectedVariantIndex,
          preservePosition: false,
          forceBypassProxy: true,
          isAutoFallback: true,
        ),
      );
      return true;
    }

    // Stage 2: switch to next available transcoded/alternate quality variant.
    if (_autoFallbackStep < 2) {
      final nextIdx =
          AccountThrottleAutoSwitchGuard.findTranscodedFallbackIndex(
                _variants,
                currentIndex: _selectedVariantIndex,
              ) ??
              (_selectedVariantIndex + 1 < _variants.length
                  ? _selectedVariantIndex + 1
                  : null);
      if (nextIdx != null && nextIdx < _variants.length) {
        _autoFallbackStep = 2;
        final nextVariant = _variants[nextIdx];
        final keepProxyForTranscoded = nextVariant.useLocalProxy &&
            (LocalStreamProxy.isPlaylistUrl(nextVariant.url) ||
                nextVariant.isTranscoded);
        _showHudHint('原画格式兼容异常，已自动切换流畅线路');
        unawaited(
          _openVariantAt(
            nextIdx,
            preservePosition: false,
            forceBypassProxy: !keepProxyForTranscoded,
            isAutoFallback: true,
          ),
        );
        return true;
      }
    }

    return false;
  }

  void _enterImmersiveIfMobile() {
    if (!_shouldManageMobileOrientation) return;
    SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  void _restoreMobileOrientation() {
    if (!_shouldManageMobileOrientation) return;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations(const []);
  }

  void _syncDesktopFullscreenState() {
    if (!_isDesktop) return;
    try {
      final win = WindowManager.instance.getCurrent();
      if (win != null) {
        _isDesktopFullscreen = win.isFullScreen;
      }
    } catch (_) {
      // Ignore if running in headless test environment.
    }
  }

  void _toggleDesktopFullscreen() {
    if (!_isDesktop) return;
    try {
      final win = WindowManager.instance.getCurrent();
      if (win == null) return;
      final next = !win.isFullScreen;
      win.isFullScreen = next;
      if (next) _enteredDesktopFullscreen = true;
      setState(() => _isDesktopFullscreen = next);
    } catch (_) {
      // Ignore window manager errors.
    }
  }

  @override
  void dispose() {
    CrashBlackBox.instance.recordBreadcrumb('PLAYER', 'dispose');
    _isDisposing = true;
    ++_loadSeq;
    _statsTimer?.cancel();
    _statsTimer = null;
    _osdTimer?.cancel();
    _progressSaveTimer?.cancel();
    _hudHintTimer?.cancel();
    _liveConnectWatchdog?.cancel();
    _liveZapDebouncer.cancel();
    _nativeEdrTimeoutTimer?.cancel();
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    unawaited(_persistWatchProgress());
    unawaited(_releaseActiveProxy(notify: false));
    if (_isApple && !widget.testDisableNativePlayer) {
      _nativeEdrChannel.setMethodCallHandler(null);
      unawaited(_disposeNativeEdrPlayer());
    }
    final player = _player;
    _player = null;
    _videoController = null;
    _timeline.dispose();
    _bufferStatus.dispose();
    _telemetry.dispose();
    _playing.dispose();
    _errorPrimaryFocusNode.dispose();
    _errorScopeNode.dispose();
    _osdAspectFocusNode.dispose();
    _keyboardFocusNode.dispose();
    _restoreMobileOrientation();
    if (_isDesktop && _enteredDesktopFullscreen) {
      try {
        final win = WindowManager.instance.getCurrent();
        if (win != null && win.isFullScreen) {
          win.isFullScreen = false;
        }
      } catch (_) {
        // Ignore on exit.
      }
    }
    super.dispose();
    // Let Video finish detaching its surface before touching the native handle.
    if (player != null) {
      unawaited(Future<void>.microtask(() => _releasePlayer(player)));
    }
  }

  Future<void> _releasePlayer(Player player) async {
    try {
      await _mpvTuningFuture;
    } catch (e) {
      debugPrint('[PlayerPage] tuning shutdown: ${e.runtimeType}');
    }
    try {
      await _doviSyncQueue;
    } catch (e) {
      debugPrint('[PlayerPage] Dolby shutdown: ${e.runtimeType}');
    }
    try {
      await player.stop();
    } catch (e) {
      debugPrint('[PlayerPage] stop failed: ${e.runtimeType}');
    }
    try {
      await player.dispose();
    } catch (e) {
      debugPrint('[PlayerPage] dispose failed: ${e.runtimeType}');
    }
    final shader = _tempDoviShaderFile;
    if (shader != null) _deleteShader(shader);
  }

  void _deleteShader(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException catch (e) {
      debugPrint('[PlayerPage] shader cleanup failed: ${e.runtimeType}');
    }
  }

  // ---------------------------------------------------------------------------
  // Media Loading & Progress Persistence
  // ---------------------------------------------------------------------------

  PlaySource? get _currentSource {
    final vod = widget.vod;
    if (vod == null || vod.playSources.isEmpty) return null;
    final safeIdx = _routeIndex.clamp(0, vod.playSources.length - 1);
    return vod.playSources[safeIdx];
  }

  PlayEpisode? get _currentEpisode {
    final src = _currentSource;
    if (src == null || src.episodes.isEmpty) return null;
    final safeIdx = _episodeIndex.clamp(0, src.episodes.length - 1);
    return src.episodes[safeIdx];
  }

  bool get _hasNextEpisode {
    final src = _currentSource;
    if (src == null) return false;
    return _episodeIndex + 1 < src.episodes.length;
  }

  LiveChannel? get _currentLiveChannel {
    if (widget.liveGroups.isEmpty) return null;
    final gIdx = _liveGroupIndex.clamp(0, widget.liveGroups.length - 1);
    final group = widget.liveGroups[gIdx];
    if (group.channels.isEmpty) return null;
    final cIdx = _liveChannelIndex.clamp(0, group.channels.length - 1);
    return group.channels[cIdx];
  }

  String get _displayTitle {
    if (widget.isLiveMode) {
      return _currentLiveChannel?.name ?? '电视直播';
    }
    final vodTitle = TitleCleaner.cleanTitle(widget.vod?.title ?? '');
    final epName = _currentEpisode?.name ?? '';
    return epName.isNotEmpty ? '$vodTitle · $epName' : vodTitle;
  }

  Future<void> _loadCurrentMedia() async {
    if (_isDisposing || !mounted) return;
    if (widget.isLiveMode) {
      await _loadCurrentLiveChannel();
      return;
    }

    final seq = ++_loadSeq;
    final ep = _currentEpisode;
    if (ep == null) {
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _errorMessage = '当前线路暂无可播放剧集';
      });
      return;
    }

    _streamErrorSelfHeal.clear();
    setState(() {
      _isResolving = true;
      _errorMessage = '';
      _needsCloudAuth = false;
      _variants = const [];
      _selectedVariantIndex = 0;
      _hasReceivedValidPlayback = false;
      _retriedDirectWithoutProxy = false;
      _autoFallbackStep = 0;
      _bufferedPosition = Duration.zero;
      _bufferingPercent = 0;
      _publishProgress();
      _publishBufferStatus();
      _resolvingHint = ep.panProvider == 'baidu'
          ? '正在解析百度网盘 (会员原画 / 1080P 免限速)...'
          : (ep.isPanLink ? '正在解析 4K 原画直链...' : '正在加载视频流...');
      _qualityLabel = ep.panProvider == 'baidu'
          ? '自动'
          : (ep.isPanLink ? '4K 原画' : '直链');
    });

    await _releaseActiveProxy();
    if (_isDisposing || !mounted || seq != _loadSeq) return;

    try {
      final stream = await widget.sourceManager.resolveEpisodeStream(
        ep,
        siteKey: widget.vod?.siteKey,
        playFlag: _currentSource?.name,
      );
      if (_isDisposing || !mounted || seq != _loadSeq) return;

      final variants = stream.variants.isNotEmpty
          ? stream.variants
          : [
              StreamVariant(
                label: stream.qualityLabel.isNotEmpty
                    ? stream.qualityLabel
                    : '直链',
                url: stream.url,
                headers: stream.headers,
                useLocalProxy: stream.useLocalProxy,
                mirrorUrls: stream.mirrorUrls,
                isVip: stream.isVip,
              ),
            ];
      _hasAutoSwitchedThrottledStream = false;
      _throttleGuard.reset();

      setState(() {
        _variants = variants;
        _selectedVariantIndex = 0;
      });

      await _openVariantAt(
        0,
        seq: seq,
        preservePosition: false,
      );
    } on PanAuthRequiredException catch (e) {
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _needsCloudAuth = true;
        _errorMessage = e.message;
        _showOsd = true;
      });
    } catch (e) {
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      final providerLabel = switch (ep.panProvider) {
        'quark' => '夸克网盘',
        'uc' => 'UC 网盘',
        'baidu' => '百度网盘',
        _ => '视频源',
      };
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _errorMessage = PanResolver.formatErrorMessage(
          e,
          providerName: providerLabel,
        );
        _showOsd = true;
      });
    }
  }

  Future<void> _openVariantAt(
    int index, {
    int? seq,
    bool preservePosition = true,
    bool forceBypassProxy = false,
    bool isAutoFallback = false,
  }) async {
    if (_isDisposing || !mounted) return;
    if (index < 0 || index >= _variants.length) return;
    final activeSeq = seq ?? ++_loadSeq;
    _statsTimer?.cancel();
    final variant = _variants[index];

    if (!isAutoFallback) {
      _retriedDirectWithoutProxy = false;
      _autoFallbackStep = 0;
    }
    _hasReceivedValidPlayback = false;
    _nativeEdrFailed = false;
    _doviContainer = null;
    _doviContainerProfile = null;
    _mpvColorMatrix = null;
    _mpvColorLevels = null;
    _mpvPrimaries = null;
    _mpvGamma = null;
    _mpvPixelFormat = null;
    _mpvHwPixelFormat = null;
    _appliedDoviShaderKey = null;
    await _disposeNativeEdrPlayer();
    if (_isDisposing || !mounted || activeSeq != _loadSeq) return;

    if (preservePosition && _position.inMilliseconds > 2000) {
      _pendingSeekMs = _position.inMilliseconds;
    }

    final shouldUseProxy = variant.useLocalProxy && !forceBypassProxy;
    final proxy = widget.sourceManager.panResolver.streamProxy;

    _streamErrorSelfHeal.clear();
    setState(() {
      _selectedVariantIndex = index;
      _isResolving = true;
      _errorMessage = '';
      _bufferedPosition = Duration.zero;
      _bufferingPercent = 0;
      _publishProgress();
      _publishBufferStatus();
      _activeDoviEngine = ActiveDoviEngine.none;
      _resolvingHint = shouldUseProxy
          ? (LocalStreamProxy.isPlaylistUrl(variant.url)
              ? '正在启动 ${proxy.hlsPrefetchCount} 路并发 HLS 预取缓冲 (${variant.label})...'
              : (variant.isVip == false
                  ? '正在启动 ${proxy.effectiveNonVipConcurrencyFor(variant.url)} 路非会员并发加速 (${variant.label})...'
                  : (variant.mirrorUrls.length > 1
                      ? '正在启动 ${proxy.multiMirrorConcurrency} 路多节点极速缓冲 (${variant.label})...'
                      : '正在启动 ${proxy.maxConcurrency} 路并发缓冲 (${variant.label})...')))
          : (isAutoFallback
              ? '正在自动兼容重连 (${variant.label})...'
              : '正在切换至 ${variant.label}...');
      _qualityLabel = variant.label;
    });

    await _releaseActiveProxy();
    if (_isDisposing || !mounted || activeSeq != _loadSeq) return;

    final ep = _currentEpisode;
    final epFileName = (ep != null && ep.panFileName.isNotEmpty)
        ? ep.panFileName
        : ep?.name;

    final resolver = widget.sourceManager.panResolver;
    final prepared = await resolver.prepareStreamForPlayback(
      url: variant.url,
      headers: variant.headers,
      qualityLabel: variant.label,
      useLocalProxy: shouldUseProxy,
      fileName: epFileName,
      mirrorUrls: variant.mirrorUrls,
      isVip: variant.isVip,
    );

    if (_isDisposing || !mounted || activeSeq != _loadSeq) {
      await resolver.releaseProxyStream(prepared.proxyToken);
      return;
    }

    _activeProxyToken = prepared.proxyToken;
    if (_activeProxyToken?.isNotEmpty == true) {
      _statsTimer = Timer.periodic(
        const Duration(milliseconds: 500),
        (_) => _pollProxyTelemetry(),
      );
    }
    _isProxyAccelerated = prepared.isProxied;
    _activeStreamUrl = prepared.url;
    _activeStreamHeaders = prepared.headers;

    if (_isApple && prepared.isProxied && prepared.proxyToken != null) {
      final probeStats = await widget.sourceManager.panResolver
          .probeProxyStats(prepared.proxyToken)
          .timeout(
            const Duration(seconds: 4),
            onTimeout: () => ProxyStreamStats.empty,
          );
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
      _doviContainer = probeStats.container;
      _doviContainerProfile = probeStats.doviProfile;
    }

    setState(() {
      _isResolving = false;
      _publishBufferStatus();
      _qualityLabel =
          prepared.qualityLabel.isNotEmpty ? prepared.qualityLabel : '直链';
    });

    final initialEngine = DoviP5Shader.selectEngine(
      _buildDoviDetectionInput(),
      isApple: _isApple,
      preference: _doviPref,
    );
    if (initialEngine == ActiveDoviEngine.nativeAppleEdr) {
      await _openInNativeAppleEdr(positionMs: _pendingSeekMs);
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
      if (preservePosition) {
        _showHudHint('已切换至 ${variant.label}');
      }
      _persistWatchProgress();
      _scheduleOsdAutoHide();
      return;
    }

    await _mpvTuningFuture;
    if (_isDisposing || !mounted || activeSeq != _loadSeq) return;

    final player = _player;
    if (player != null) {
      await player.open(
        Media(
          prepared.url,
          httpHeaders: prepared.headers.isNotEmpty ? prepared.headers : null,
        ),
      );
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
      _scheduleDoviSync();
      await player.setRate(_speed);
      if (_isDisposing || !mounted || activeSeq != _loadSeq) return;
    }
    if (preservePosition) {
      _showHudHint('已切换至 ${variant.label}');
    }
    _persistWatchProgress();
    _scheduleOsdAutoHide();
  }

  void _switchVodRoute(int nextRouteIndex) {
    final vod = widget.vod;
    if (vod == null ||
        nextRouteIndex < 0 ||
        nextRouteIndex >= vod.playSources.length ||
        nextRouteIndex == _routeIndex) {
      return;
    }
    _persistWatchProgress();
    final nextSource = vod.playSources[nextRouteIndex];
    final nextEpIdx = nextSource.episodes.isEmpty
        ? 0
        : _episodeIndex.clamp(0, nextSource.episodes.length - 1);
    final keepPos = _position.inMilliseconds > 2000 ? _position.inMilliseconds : 0;
    setState(() {
      _routeIndex = nextRouteIndex;
      _episodeIndex = nextEpIdx;
      _pendingSeekMs = keepPos;
      _position = Duration.zero;
      _duration = Duration.zero;
    });
    _showHudHint('切换线路：${nextSource.name}');
    _loadCurrentMedia();
  }

  Future<void> _loadCurrentLiveChannel({bool isAutoFailover = false}) async {
    if (_isDisposing || !mounted) return;
    final seq = ++_loadSeq;
    _liveConnectWatchdog?.cancel();
    final ch = _currentLiveChannel;
    if (ch == null || ch.urls.isEmpty) {
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _errorMessage = '该频道暂无可用直播线路';
      });
      return;
    }

    if (!isAutoFailover) {
      _liveTriedLines.clear();
    }
    _hasReceivedValidPlayback = false;

    final lineIdx = _liveLineIndex.clamp(0, ch.urls.length - 1);
    _liveTriedLines.add(lineIdx);
    final url = ch.urls[lineIdx];
    final lineHeaders = ch.headersForLine(lineIdx);
    final currentGroup = widget.liveGroups.isNotEmpty
        ? widget.liveGroups[_liveGroupIndex.clamp(0, widget.liveGroups.length - 1)]
        : null;
    if (currentGroup != null && widget.sourceManager.storage.isInitialized) {
      unawaited(
        widget.sourceManager.storage.setLastLiveChannel(
          sourceUrl: widget.liveSourceUrl,
          groupName: currentGroup.name,
          channelName: ch.name,
        ),
      );
    }
    _streamErrorSelfHeal.clear();
    setState(() {
      _isResolving = true;
      _errorMessage = '';
      _resolvingHint = '正在连接 ${ch.name}（线路 ${lineIdx + 1}）...';
      _qualityLabel = '直播 · 线路${lineIdx + 1}';
    });

    await _releaseActiveProxy();
    try {
      await _mpvTuningFuture;
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      final testOpen = widget.testOnLiveOpen;
      if (widget.testDisableNativePlayer && testOpen != null) {
        await testOpen(url);
      } else {
        await _player?.open(
          Media(
            url,
            httpHeaders: lineHeaders.isNotEmpty ? lineHeaders : null,
          ),
        );
      }
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      setState(() => _isResolving = false);
      _publishBufferStatus();
      _scheduleOsdAutoHide();

      // Multi-line startup timeout watchdog: if a dead backup URL hangs without
      // producing video/position within 12s, automatically fail over to the next
      // untried line so the user never stares at an endless spinner.
      if (ch.urls.length > 1) {
        _liveConnectWatchdog = Timer(const Duration(seconds: 12), () {
          if (_isDisposing || !mounted || seq != _loadSeq || _hasReceivedValidPlayback) return;
          if (_errorMessage.isNotEmpty) return;
          _tryAutoFallbackOnError('连接超时');
        });
      }
    } catch (e) {
      if (_isDisposing || !mounted || seq != _loadSeq) return;
      if (_tryAutoFallbackOnError(e.toString(), fromOpenCatch: true)) {
        return;
      }
      _streamErrorSelfHeal.clear();
      setState(() {
        _isResolving = false;
        _errorMessage = '直播流连接失败：$e';
        _showOsd = true;
      });
    }
  }

  void _switchNextLiveLineFromError() {
    final ch = _currentLiveChannel;
    if (ch == null || ch.urls.length <= 1) {
      unawaited(_loadCurrentLiveChannel());
      return;
    }
    final nextIdx = (_liveLineIndex + 1) % ch.urls.length;
    _streamErrorSelfHeal.clear();
    setState(() {
      _liveLineIndex = nextIdx;
      _errorMessage = '';
    });
    _showHudHint('切换线路 ${nextIdx + 1}');
    unawaited(_loadCurrentLiveChannel());
  }

  void _switchNextLiveChannelNow() {
    _liveZapDebouncer.cancel();
    final next = LiveChannelNavigator.step(
      widget.liveGroups,
      groupIndex: _liveGroupIndex,
      channelIndex: _liveChannelIndex,
      delta: 1,
    );
    if (next == null) return;
    _streamErrorSelfHeal.clear();
    setState(() {
      _liveGroupIndex = next.groupIndex;
      _liveChannelIndex = next.channelIndex;
      _liveLineIndex = 0;
      _errorMessage = '';
    });
    _showHudHint(next.hudLabel);
    unawaited(_loadCurrentLiveChannel());
  }

  void _playEpisode(int index, {int seekMs = 0}) {
    final src = _currentSource;
    if (src == null || index < 0 || index >= src.episodes.length) return;
    _persistWatchProgress();
    setState(() {
      _episodeIndex = index;
      _pendingSeekMs = seekMs;
      _position = Duration.zero;
      _duration = Duration.zero;
    });
    _loadCurrentMedia();
  }

  Future<void> _persistWatchProgress({bool periodic = false}) async {
    final vod = widget.vod;
    final ep = _currentEpisode;
    if (vod == null || ep == null) return;
    // Never overwrite valid resume progress with 0 while resolving, errored,
    // before duration is loaded, or before the initial resume seek has executed.
    if (_isResolving ||
        _errorMessage.isNotEmpty ||
        _duration.inMilliseconds <= 0 ||
        _pendingSeekMs > 0) {
      return;
    }
    final posMs = _position.inMilliseconds;
    final durMs = _duration.inMilliseconds;
    final progress = (vod.vodKey, _routeIndex, _episodeIndex, posMs, durMs);
    if (periodic && !_isPlaying && progress == _lastSaved) return;
    await widget.sourceManager.storage.upsertWatchHistory(
      WatchHistoryItem(
        vodKey: vod.vodKey,
        siteKey: vod.siteKey,
        siteName: vod.siteName,
        vodId: vod.id,
        title: TitleCleaner.cleanTitle(vod.title),
        posterUrl: vod.posterUrl,
        episodeName: ep.name,
        episodeIndex: _episodeIndex,
        routeIndex: _routeIndex,
        positionMs: posMs,
        durationMs: durMs,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    _lastSaved = progress;
  }

  // ---------------------------------------------------------------------------
  // OSD, Gestures & Keyboard Shortcuts
  // ---------------------------------------------------------------------------

  void _wakeOsd() {
    if (!_showOsd) {
      setState(() => _showOsd = true);
    }
    _scheduleOsdAutoHide();
  }

  void _toggleOsd({bool focusOsdOnOpen = false}) {
    final nextVisible = !_showOsd;
    setState(() => _showOsd = nextVisible);
    if (nextVisible) {
      _scheduleOsdAutoHide();
      if (focusOsdOnOpen) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_showOsd) return;
          if (_osdAspectFocusNode.canRequestFocus) {
            _osdAspectFocusNode.requestFocus();
          }
        });
      }
    } else {
      _osdTimer?.cancel();
      if (mounted && _keyboardFocusNode.canRequestFocus) {
        _keyboardFocusNode.requestFocus();
      }
    }
  }

  void _hideOsdAndRestoreFocus() {
    _osdTimer?.cancel();
    if (_showOsd) {
      setState(() => _showOsd = false);
    }
    if (mounted && _keyboardFocusNode.canRequestFocus) {
      _keyboardFocusNode.requestFocus();
    }
  }

  void _scheduleOsdAutoHide() {
    _osdTimer?.cancel();
    _osdTimer = Timer(const Duration(milliseconds: 3500), () {
      if (!mounted) return;
      if (_isPlaying && !_isDraggingSlider && _errorMessage.isEmpty) {
        setState(() => _showOsd = false);
        if (_keyboardFocusNode.canRequestFocus && !_isLiveDrawerOpen) {
          _keyboardFocusNode.requestFocus();
        }
      }
    });
  }

  void _showHudHint(String text) {
    _hudHintTimer?.cancel();
    setState(() => _centerHudHint = text);
    _hudHintTimer = Timer(const Duration(milliseconds: 1100), () {
      if (mounted) setState(() => _centerHudHint = '');
    });
  }

  void _seekRelative(int deltaSeconds) {
    if (widget.isLiveMode || _duration.inMilliseconds <= 0) return;
    final nextMs = (_position.inMilliseconds + deltaSeconds * 1000)
        .clamp(0, _duration.inMilliseconds);
    unawaited(_seekToPosition(Duration(milliseconds: nextMs)));
    _showHudHint(deltaSeconds > 0 ? '+${deltaSeconds}s' : '${deltaSeconds}s');
    _wakeOsd();
  }

  void _adjustVolume(double delta) {
    final next = (_volume + delta).clamp(0.0, 100.0);
    if (next > 0) _lastNonZeroVolume = next;
    unawaited(_setPlaybackVolume(next));
    _showHudHint('音量 ${next.round()}%');
    _wakeOsd();
  }

  void _toggleMute() {
    if (_volume > 0.5) {
      _lastNonZeroVolume = _volume;
      unawaited(_setPlaybackVolume(0));
      _showHudHint('已静音');
    } else {
      final restore = _lastNonZeroVolume > 5 ? _lastNonZeroVolume : 80.0;
      unawaited(_setPlaybackVolume(restore));
      _showHudHint('音量 ${restore.round()}%');
    }
    _wakeOsd();
  }

  void _zapLiveChannel(int delta) {
    final next = LiveChannelNavigator.step(
      widget.liveGroups,
      groupIndex: _liveGroupIndex,
      channelIndex: _liveChannelIndex,
      delta: delta,
    );
    if (next == null) return;
    // Immediately invalidate any in-flight live load / timeout watchdog so a
    // previous dead line cannot fire during the 180ms zap debounce window and
    // cross-talk into the newly selected channel.
    _liveConnectWatchdog?.cancel();
    _loadSeq++;
    _streamErrorSelfHeal.clear();
    setState(() {
      _liveGroupIndex = next.groupIndex;
      _liveChannelIndex = next.channelIndex;
      _liveLineIndex = 0;
      _errorMessage = '';
    });
    _showHudHint(next.hudLabel);
    _liveZapDebouncer.schedule(() {
      if (!mounted) return;
      unawaited(_loadCurrentLiveChannel());
    });
  }

  void _focusErrorPrimaryButton() {
    if (!mounted || _errorMessage.isEmpty) return;
    if (_isModalSheetOpen || _isLiveDrawerOpen) return;
    if (_errorPrimaryFocusNode.canRequestFocus) {
      _errorPrimaryFocusNode.requestFocus();
    } else if (_errorScopeNode.canRequestFocus) {
      _errorScopeNode.requestFocus();
    }
  }

  void _restorePlayerRootFocus() {
    if (!mounted || _errorMessage.isNotEmpty) return;
    if (_isModalSheetOpen || _isLiveDrawerOpen) return;
    if (_keyboardFocusNode.canRequestFocus) {
      _keyboardFocusNode.requestFocus();
    }
  }

  void _restoreFocusAfterModalClosed() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _isModalSheetOpen || _isLiveDrawerOpen) return;
      if (_errorMessage.isNotEmpty) {
        _focusErrorPrimaryButton();
      } else {
        _restorePlayerRootFocus();
      }
    });
  }

  void _syncErrorFocusTransition() {
    final errorVisible = _errorMessage.isNotEmpty;
    if (errorVisible && !_wasErrorVisible) {
      _wasErrorVisible = true;
      _osdTimer?.cancel();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _focusErrorPrimaryButton();
      });
    } else if (!errorVisible && _wasErrorVisible) {
      _wasErrorVisible = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _restorePlayerRootFocus();
      });
    }
  }

  void _openSourceOrEpisodeMenu() {
    if (widget.isLiveMode) {
      unawaited(_showLiveChannelDrawer());
      return;
    }
    if (_canSwitchQualityOrRoute) {
      unawaited(_showQualityAndRouteSheet());
      return;
    }
    if ((_currentSource?.episodes.length ?? 0) > 1) {
      unawaited(_showEpisodeOrChannelDrawer());
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final errorVisible = _errorMessage.isNotEmpty;
    final isBackKey = key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.browserBack ||
        key == LogicalKeyboardKey.goBack;
    final isMenuKey = LiveChannelNavigator.isMenuKey(key);
    final isDirectionKey = key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.tab;

    // When a modal sheet / drawer is open, never swallow its keys.
    if (_isModalSheetOpen || _isLiveDrawerOpen) {
      return KeyEventResult.ignored;
    }

    // Error overlay active (both VOD & Live): NEVER swallow D-Pad navigation,
    // select/enter activation, or menu key. Back still exits cleanly, Menu
    // opens route/channel switcher directly, and directional/select keys
    // operate the error overlay buttons (recovering focus into the card if
    // focus ever lingered on the player root).
    if (errorVisible) {
      if (isBackKey) {
        if (_isDesktop && _isDesktopFullscreen) {
          _toggleDesktopFullscreen();
        } else {
          Navigator.of(context).maybePop();
        }
        return KeyEventResult.handled;
      }
      if (isMenuKey) {
        _openSourceOrEpisodeMenu();
        return KeyEventResult.handled;
      }
      if (widget.isLiveMode) {
        if (key == LogicalKeyboardKey.channelUp) {
          _zapLiveChannel(-1);
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.channelDown) {
          _zapLiveChannel(1);
          return KeyEventResult.handled;
        }
      }
      if (isDirectionKey || isTvActivateKey(key)) {
        if (!_errorScopeNode.hasFocus) {
          _focusErrorPrimaryButton();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
      return KeyEventResult.ignored;
    }

    // When OSD is visible and focus is on an OSD control (e.g. TV remote D-pad),
    // allow directional and select/enter keys to operate the focused widget.
    final focusedOnOsdChild = _showOsd &&
        FocusManager.instance.primaryFocus != null &&
        FocusManager.instance.primaryFocus != _keyboardFocusNode;

    if (widget.isLiveMode) {
      final action = LiveChannelNavigator.routeLiveKey(
        key,
        drawerOpen: _isLiveDrawerOpen,
        focusedOnOsdChild: focusedOnOsdChild,
        osdVisible: _showOsd,
        errorVisible: false,
      );
      switch (action) {
        case LiveRemoteAction.zapPrev:
          _zapLiveChannel(-1);
          return KeyEventResult.handled;
        case LiveRemoteAction.zapNext:
          _zapLiveChannel(1);
          return KeyEventResult.handled;
        case LiveRemoteAction.openDrawer:
          unawaited(_showLiveChannelDrawer());
          return KeyEventResult.handled;
        case LiveRemoteAction.toggleOsd:
          if (_showOsd && !focusedOnOsdChild) {
            // OSD is already visible (e.g. initial 3.5s banner) while focus is
            // still on the player root: hand focus straight into the OSD bar.
            _scheduleOsdAutoHide();
            if (_osdAspectFocusNode.canRequestFocus) {
              _osdAspectFocusNode.requestFocus();
            }
          } else {
            _toggleOsd(focusOsdOnOpen: true);
          }
          return KeyEventResult.handled;
        case LiveRemoteAction.hideOsd:
          _hideOsdAndRestoreFocus();
          return KeyEventResult.handled;
        case LiveRemoteAction.playPause:
          unawaited(_togglePlayOrPause());
          _showHudHint(_isPlaying ? '暂停' : '播放');
          _wakeOsd();
          return KeyEventResult.handled;
        case LiveRemoteAction.back:
          if (_isDesktop && _isDesktopFullscreen) {
            _toggleDesktopFullscreen();
          } else {
            Navigator.of(context).maybePop();
          }
          return KeyEventResult.handled;
        case LiveRemoteAction.ignored:
          if (_showOsd || focusedOnOsdChild) {
            _scheduleOsdAutoHide();
          }
          return KeyEventResult.ignored;
      }
    }

    if (isMenuKey) {
      _openSourceOrEpisodeMenu();
      return KeyEventResult.handled;
    }

    if (focusedOnOsdChild &&
        (key == LogicalKeyboardKey.arrowLeft ||
            key == LogicalKeyboardKey.arrowRight ||
            key == LogicalKeyboardKey.arrowUp ||
            key == LogicalKeyboardKey.arrowDown ||
            key == LogicalKeyboardKey.select ||
            key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter ||
            key == LogicalKeyboardKey.gameButtonA)) {
      _scheduleOsdAutoHide();
      return KeyEventResult.ignored;
    }

    if (key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.mediaPlayPause) {
      unawaited(_togglePlayOrPause());
      _showHudHint(_isPlaying ? '暂停' : '播放');
      _wakeOsd();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      _seekRelative(-10);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      _seekRelative(10);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _adjustVolume(10);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      _adjustVolume(-10);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyF) {
      _toggleDesktopFullscreen();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyM) {
      _toggleMute();
      return KeyEventResult.handled;
    }
    if (isBackKey) {
      if (_isDesktop && _isDesktopFullscreen) {
        _toggleDesktopFullscreen();
      } else {
        Navigator.of(context).maybePop();
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  // ---------------------------------------------------------------------------
  // Track, Speed, Aspect & Drawer Modals
  // ---------------------------------------------------------------------------

  Future<void> _showTracksDialog() async {
    if (_isModalSheetOpen) return;
    final player = _player;
    final audioTracks = player == null
        ? const <AudioTrack>[]
        : player.state.tracks.audio
            .where((t) => t.id != 'auto' && t.id != 'no')
            .toList();
    final subTracks = player == null
        ? const <SubtitleTrack>[]
        : player.state.tracks.subtitle
            .where((t) => t.id != 'auto' && t.id != 'no')
            .toList();
    final activeAudio = player?.state.track.audio;
    final activeSub = player?.state.track.subtitle;

    _isModalSheetOpen = true;
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: CupoColors.surface,
        builder: (ctx) {
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '音轨与字幕',
                      style: TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 14),
                    const Text(
                      '音轨',
                      style: TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (audioTracks.isEmpty)
                      const Text(
                        '当前片源仅包含默认音轨',
                        style: TextStyle(
                          color: CupoColors.textMuted,
                          fontSize: 13,
                        ),
                      )
                    else
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (var i = 0; i < audioTracks.length; i++)
                            CupoFocusPill(
                              label: _formatAudioTrackLabel(audioTracks[i]),
                              selected: activeAudio?.id == audioTracks[i].id,
                              autofocus: activeAudio?.id == audioTracks[i].id ||
                                  (i == 0 && activeAudio == null),
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              onSelect: () {
                                if (_isDisposing || !mounted) return;
                                _player?.setAudioTrack(audioTracks[i]);
                                Navigator.of(ctx).pop();
                              },
                            ),
                        ],
                      ),
                    const SizedBox(height: 18),
                    const Text(
                      '内封 / 外挂字幕',
                      style: TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        CupoFocusPill(
                          label: '关闭字幕',
                          selected: activeSub == null || activeSub.id == 'no',
                          autofocus: audioTracks.isEmpty &&
                              (activeSub == null || activeSub.id == 'no'),
                          fontSize: 12.5,
                          borderRadius: 10,
                          backgroundColor: CupoColors.surfaceElevated,
                          onSelect: () {
                            if (_isDisposing || !mounted) return;
                            _player?.setSubtitleTrack(SubtitleTrack.no());
                            Navigator.of(ctx).pop();
                          },
                        ),
                        for (final track in subTracks)
                          CupoFocusPill(
                            label: _formatSubtitleTrackLabel(track),
                            selected: activeSub?.id == track.id,
                            autofocus: audioTracks.isEmpty &&
                                activeSub?.id == track.id,
                            fontSize: 12.5,
                            borderRadius: 10,
                            backgroundColor: CupoColors.surfaceElevated,
                            onSelect: () {
                              if (_isDisposing || !mounted) return;
                              _player?.setSubtitleTrack(track);
                              Navigator.of(ctx).pop();
                            },
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  Future<void> _showSpeedSheet() async {
    if (_isModalSheetOpen) return;
    _isModalSheetOpen = true;
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: CupoColors.surface,
        builder: (ctx) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '播放倍速',
                  style: TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    for (final rate in _speedOptions)
                      CupoFocusPill(
                        label: '${rate}x',
                        selected: (_speed - rate).abs() < 0.01,
                        autofocus: (_speed - rate).abs() < 0.01,
                        fontSize: 13,
                        borderRadius: 10,
                        backgroundColor: CupoColors.surfaceElevated,
                        onSelect: () {
                          if (!mounted) return;
                          unawaited(_setPlaybackRate(rate));
                          _showHudHint('倍速 ${rate}x');
                          Navigator.of(ctx).pop();
                        },
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  bool get _canSwitchQualityOrRoute {
    if (widget.isLiveMode) return false;
    final routeCount = widget.vod?.playSources.length ?? 0;
    return _variants.length > 1 || routeCount > 1;
  }

  Future<void> _showQualityAndRouteSheet() async {
    if (!_canSwitchQualityOrRoute || _isModalSheetOpen) return;
    final routes = widget.vod?.playSources ?? const <PlaySource>[];
    final hasVariants = _variants.length > 1;
    final safeRouteIndex = routes.isEmpty
        ? 0
        : _routeIndex.clamp(0, routes.length - 1);

    _isModalSheetOpen = true;
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: CupoColors.surface,
        builder: (ctx) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: SingleChildScrollView(
              child: FocusTraversalGroup(
                policy: OrderedTraversalPolicy(),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '清晰度与线路切换',
                      style: TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (hasVariants) ...[
                      const SizedBox(height: 14),
                      const Text(
                        '清晰度（支持 8 路原画 / CDN 流畅秒切）',
                        style: TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (var i = 0; i < _variants.length; i++)
                            CupoFocusPill(
                              key: ValueKey('player_variant_pill_$i'),
                              label: _variants[i].useLocalProxy
                                  ? '${_variants[i].label} · ${(LocalStreamProxy.isPlaylistUrl(_variants[i].url) || _variants[i].isTranscoded) ? '免限速代理' : (_variants[i].mirrorUrls.length > 1 ? '16路加速' : '${_variants[i].isVip == false ? widget.sourceManager.panResolver.streamProxy.effectiveNonVipConcurrencyFor(_variants[i].url) : widget.sourceManager.panResolver.streamProxy.maxConcurrency}路加速')}'
                                  : _variants[i].label,
                              selected: i == _selectedVariantIndex,
                              autofocus: i == _selectedVariantIndex,
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              onSelect: () {
                                Navigator.of(ctx).pop();
                                if (!mounted || i == _selectedVariantIndex) {
                                  return;
                                }
                                unawaited(
                                  _openVariantAt(i, preservePosition: true),
                                );
                              },
                            ),
                        ],
                      ),
                    ],
                    if (routes.length > 1) ...[
                      const SizedBox(height: 18),
                      const Text(
                        '播放线路',
                        style: TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (var i = 0; i < routes.length; i++)
                            CupoFocusPill(
                              key: ValueKey('player_route_pill_$i'),
                              label: routes[i].name,
                              selected: i == safeRouteIndex,
                              autofocus: !hasVariants && i == safeRouteIndex,
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              onSelect: () {
                                Navigator.of(ctx).pop();
                                if (!mounted) return;
                                _switchVodRoute(i);
                              },
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  static String _formatSpeed(double bytesPerSecond) {
    if (bytesPerSecond >= 1024 * 1024) {
      return '${(bytesPerSecond / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    if (bytesPerSecond >= 1024) {
      return '${(bytesPerSecond / 1024).toStringAsFixed(0)} KB/s';
    }
    return '';
  }

  String get _bufferingStatusLabel {
    final parts = <String>[];
    if (_bufferingPercent > 0 && _bufferingPercent < 99.5) {
      parts.add('正在缓冲 ${_bufferingPercent.round()}%');
    } else {
      parts.add('正在缓冲...');
    }
    final speed = _formatSpeed(_proxySpeedBps);
    if (speed.isNotEmpty) {
      parts.add(speed);
    }
    return parts.join(' · ');
  }

  String get _proxyWorkerBadge {
    final maxW = _proxyMaxWorkers;
    if (maxW <= 0) return '并发加速';
    final active = _proxyActiveWorkers.clamp(0, maxW);
    final eff = _proxyEffectiveWorkers > 0 ? _proxyEffectiveWorkers : maxW;
    if (active > 0) {
      return '$active/$maxW路加速';
    }
    return '$eff/$maxW路加速';
  }

  String get _topTelemetryLabel {
    final speed = _formatSpeed(_proxySpeedBps);
    if (_isResolving) return '解析中';
    if (_isBuffering) {
      if (speed.isNotEmpty) {
        return _isProxyAccelerated
            ? '缓冲中 · $_proxyWorkerBadge · $speed'
            : '缓冲中 · $speed';
      }
      if (_bufferingPercent > 0 && _bufferingPercent < 99.5) {
        return '缓冲中 ${_bufferingPercent.round()}%';
      }
      return '缓冲中...';
    }
    if (_isProxyAccelerated && speed.isNotEmpty) {
      return '$_proxyWorkerBadge · $speed';
    }
    if (!widget.isLiveMode && _duration.inMilliseconds > 0) {
      final aheadSec = (_bufferedPosition - _position).inSeconds;
      if (aheadSec >= 3) {
        return '已缓冲 +${aheadSec}s';
      }
    }
    return '';
  }

  void _syncVideoViewAspectParameters(PlayerAspectSpec spec) {
    final videoState = _videoKey.currentState;
    if (videoState == null) return;
    final current = videoState.videoViewParametersNotifier.value;
    final next = PlayerAspectSpec.buildVideoViewParameters(current, spec);
    if (next != current) {
      videoState.videoViewParametersNotifier.value = next;
    }
  }

  Future<void> _applyAspectToUnderlyingEngines(PlayerAspectSpec spec) async {
    if (_isDisposing || !mounted) return;
    if (_isNativeEdrActive) {
      try {
        await _nativeEdrChannel.invokeMethod<void>('setVideoGravity', {
          'mode': spec.appleVideoGravity,
        });
      } catch (e) {
        debugPrint('[PlayerPage] EDR channel failed: ${e.runtimeType}');
      }
      return;
    }
    final platform = _player?.platform;
    if (platform is NativePlayer) {
      await PlayerAspectSpec.applyToMpv(
        (key, value) => _setMpvProperty(platform, key, value),
        spec,
      );
    }
  }

  void _cycleAspectRatio() {
    final next = PlayerAspectSpec.nextOf(_aspectMode);
    setState(() => _aspectMode = next.id);
    // Run after VideoState.didUpdateWidget's own post-frame callback so we
    // explicitly reset aspectRatio back to null (bypassing media_kit_video's
    // VideoViewParameters.copyWith null-coalescing bug).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future<void>.microtask(() {
        if (!mounted) return;
        _syncVideoViewAspectParameters(_aspectSpec);
      });
    });
    unawaited(_applyAspectToUnderlyingEngines(next));
    _showHudHint('画面：${next.label}');
    _wakeOsd();
  }

  Future<void> _showEpisodeOrChannelDrawer() async {
    if (widget.isLiveMode) {
      await _showLiveChannelDrawer();
      return;
    }
    final src = _currentSource;
    if (src == null || _isModalSheetOpen) return;

    final isCompactHeight = MediaQuery.sizeOf(context).height < 450;
    _isModalSheetOpen = true;
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: CupoColors.surface,
        isScrollControlled: true,
        useSafeArea: true,
        constraints: const BoxConstraints(maxWidth: 900),
        builder: (ctx) => DraggableScrollableSheet(
          expand: false,
          initialChildSize: isCompactHeight ? 0.82 : 0.62,
          maxChildSize: 0.9,
          builder: (_, scrollCtrl) => PlayerEpisodeSheet(
            source: src,
            currentEpisodeIndex: _episodeIndex,
            scrollController: scrollCtrl,
            onSelectEpisode: (idx) {
              Navigator.of(ctx).pop();
              if (!mounted) return;
              _playEpisode(idx, seekMs: 0);
            },
          ),
        ),
      );
    } finally {
      _isModalSheetOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  Future<void> _showLiveChannelDrawer() async {
    if (widget.liveGroups.isEmpty || _isLiveDrawerOpen) return;
    _isLiveDrawerOpen = true;
    var activeGroupIdx = _liveGroupIndex.clamp(0, widget.liveGroups.length - 1);
    final currentChannel = _currentLiveChannel;

    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: CupoColors.surface,
        isScrollControlled: true,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setSheetState) {
            final group = widget.liveGroups[activeGroupIdx];
            return DraggableScrollableSheet(
              expand: false,
              initialChildSize: 0.65,
              maxChildSize: 0.85,
              builder: (_, scrollCtrl) => Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '切台与换线 · ${group.name}',
                      style: const TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (widget.liveGroups.length > 1) ...[
                      const SizedBox(height: 10),
                      SizedBox(
                        height: 44,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          itemCount: widget.liveGroups.length,
                          separatorBuilder: (_, _) => const SizedBox(width: 8),
                          itemBuilder: (_, gIdx) {
                            final g = widget.liveGroups[gIdx];
                            final selected = gIdx == activeGroupIdx;
                            return CupoFocusPill(
                              key: ValueKey('live_drawer_group_$gIdx'),
                              label: '${g.name} (${g.channels.length})',
                              selected: selected,
                              autoSelectOnFocus: false,
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 7,
                              ),
                              onSelect: () =>
                                  setSheetState(() => activeGroupIdx = gIdx),
                            );
                          },
                        ),
                      ),
                    ],
                    if (currentChannel != null &&
                        currentChannel.urls.length > 1) ...[
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (var i = 0; i < currentChannel.urls.length; i++)
                            CupoFocusPill(
                              key: ValueKey('live_drawer_line_$i'),
                              label: '线路 ${i + 1}',
                              selected: i == _liveLineIndex,
                              autoSelectOnFocus: false,
                              fontSize: 12.5,
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 7,
                              ),
                              onSelect: () {
                                Navigator.of(ctx).pop();
                                if (!mounted) return;
                                _liveConnectWatchdog?.cancel();
                                _streamErrorSelfHeal.clear();
                                setState(() {
                                  _liveLineIndex = i;
                                  _errorMessage = '';
                                });
                                _loadCurrentLiveChannel();
                              },
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 14),
                    Expanded(
                      child: ListView.separated(
                        controller: scrollCtrl,
                        itemCount: group.channels.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 6),
                        itemBuilder: (_, idx) {
                          final ch = group.channels[idx];
                          final selected = activeGroupIdx == _liveGroupIndex &&
                              idx == _liveChannelIndex;
                          return CupoFocusableBox(
                            key: ValueKey('live_drawer_ch_${activeGroupIdx}_$idx'),
                            autofocus: selected,
                            onTap: () {
                              _liveZapDebouncer.cancel();
                              _liveConnectWatchdog?.cancel();
                              Navigator.of(ctx).pop();
                              if (!mounted) return;
                              _streamErrorSelfHeal.clear();
                              setState(() {
                                _liveGroupIndex = activeGroupIdx;
                                _liveChannelIndex = idx;
                                _liveLineIndex = 0;
                                _errorMessage = '';
                              });
                              _loadCurrentLiveChannel();
                            },
                            builder: (_, focused, hovered) => AnimatedContainer(
                              duration: const Duration(milliseconds: 140),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 11,
                              ),
                              decoration: BoxDecoration(
                                color: selected
                                    ? CupoColors.red.withValues(alpha: 0.24)
                                    : (focused || hovered
                                        ? CupoColors.surfaceElevated
                                        : CupoColors.surfaceElevated
                                            .withValues(alpha: 0.65)),
                                borderRadius: BorderRadius.circular(11),
                                border: Border.all(
                                  color: focused
                                      ? Colors.white
                                      : (selected
                                          ? CupoColors.red
                                          : CupoColors.hairline),
                                  width: focused ? 2.2 : 1.0,
                                ),
                                boxShadow: focused
                                    ? [
                                        BoxShadow(
                                          color: Colors.white
                                              .withValues(alpha: 0.22),
                                          blurRadius: 10,
                                        ),
                                      ]
                                    : const [],
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      ch.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: selected || focused
                                            ? Colors.white
                                            : CupoColors.textPrimary,
                                        fontSize: 13.5,
                                        fontWeight: selected || focused
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    '${ch.urls.length} 线',
                                    style: TextStyle(
                                      color: focused
                                          ? Colors.white
                                          : CupoColors.textSecondary,
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      );
    } finally {
      _isLiveDrawerOpen = false;
      _restoreFocusAfterModalClosed();
    }
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  PlayerAspectSpec get _aspectSpec => PlayerAspectSpec.fromId(_aspectMode);

  BoxFit get _videoBoxFit => _aspectSpec.fit;

  double? get _videoAspectRatio => _aspectSpec.aspectRatio;

  String get _aspectLabel => _aspectSpec.shortLabel;

  @override
  Widget build(BuildContext context) {
    _syncErrorFocusTransition();
    final screenW = MediaQuery.sizeOf(context).width;
    final errorVisible = _errorMessage.isNotEmpty;
    final interceptBackToHideLiveOsd =
        widget.isLiveMode && _showOsd && _osdChildFocused && !errorVisible;

    return PopScope(
      canPop: !interceptBackToHideLiveOsd,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (interceptBackToHideLiveOsd) {
          _hideOsdAndRestoreFocus();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Focus(
          focusNode: _keyboardFocusNode,
          autofocus: true,
          onKeyEvent: _handleKeyEvent,
          child: MouseRegion(
            onHover: (_) => _wakeOsd(),
            child: Stack(
              fit: StackFit.expand,
              children: [
                // Native libmpv 4K Video surface or Apple AVPlayerLayer 1600-nit EDR view
                Center(
                  child: _isNativeEdrActive
                      ? _buildNativeAppleEdrSurface()
                      : (_videoController != null
                          ? Video(
                              key: _videoKey,
                              controller: _videoController!,
                              controls: NoVideoControls,
                              fit: _videoBoxFit,
                              aspectRatio: _videoAspectRatio,
                              fill: Colors.black,
                              subtitleViewConfiguration:
                                  const SubtitleViewConfiguration(
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 24,
                                  fontWeight: FontWeight.w600,
                                  shadows: [
                                    Shadow(color: Colors.black, blurRadius: 8),
                                  ],
                                ),
                                padding: EdgeInsets.only(bottom: 36),
                              ),
                            )
                          : const ColoredBox(color: Colors.black)),
                ),

                // Gesture layer (tap to toggle OSD; double-tap left/center/right;
                // mobile/tablet left-half brightness & right-half volume swipe)
                Positioned.fill(
                  child: PlayerTouchGestureLayer.realtime(
                    onTap: _toggleOsd,
                    onDoubleTapDown: (details) {
                      final dx = details.localPosition.dx;
                      if (dx < screenW * 0.32) {
                        _seekRelative(-10);
                      } else if (dx > screenW * 0.68) {
                        _seekRelative(10);
                      } else {
                        unawaited(_togglePlayOrPause());
                        _showHudHint(_isPlaying ? '暂停' : '播放');
                      }
                    },
                    allowHorizontalSeek: !widget.isLiveMode,
                    readProgress: () => (_position, _duration),
                    onHorizontalSeekCommit: (target) {
                      unawaited(_seekToPosition(target));
                    },
                  ),
                ),

                // Buffering / Resolving indicator
                ValueListenableBuilder(
                  valueListenable: _bufferStatus,
                  builder: (_, status, _) {
                    if (!_isResolving && (!status.$1 || errorVisible)) {
                      return const SizedBox.shrink();
                    }
                    return IgnorePointer(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 14,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xCC0A0B0E),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: CupoColors.hairline),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2.2,
                                  color: CupoColors.red,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Text(
                                _isResolving ? _resolvingHint : status.$2,
                                style: const TextStyle(
                                  color: CupoColors.textPrimary,
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),

                // Center transient HUD hint (+10s, Volume, Speed, Pause)
                if (_centerHudHint.isNotEmpty)
                  IgnorePointer(
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xD90A0B0E),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: CupoColors.hairlineStrong),
                        ),
                        child: Text(
                          _centerHudHint,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ),

                // Cinema OSD Overlay (excluded from focus & pointer when error
                // overlay is active so TV D-Pad stays cleanly on error actions)
                Focus(
                  canRequestFocus: false,
                  skipTraversal: true,
                  onFocusChange: (hasFocus) {
                    if (_osdChildFocused != hasFocus && mounted) {
                      setState(() => _osdChildFocused = hasFocus);
                    }
                  },
                  child: ExcludeFocus(
                    excluding: !_showOsd || errorVisible,
                    child: IgnorePointer(
                      ignoring: !_showOsd || errorVisible,
                      child: AnimatedOpacity(
                        opacity: _showOsd && !errorVisible ? 1.0 : 0.0,
                        duration: const Duration(milliseconds: 220),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            _buildTopBar(),
                            _buildBottomBar(),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),

                // Error / Cloud Auth Required overlay (topmost Z-layer with
                // isolated FocusScope and high-contrast TV action buttons)
                if (errorVisible) _buildErrorOverlay(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildErrorOverlay() {
    final hasBackupLiveLines = (_currentLiveChannel?.urls.length ?? 0) > 1;
    final hasLiveDrawer = widget.liveGroups.isNotEmpty;
    final showCloudBind = _needsCloudAuth && widget.onOpenCloudSettings != null;
    final hasVodSwitchRoute = _canSwitchQualityOrRoute;
    final hasVodEpisodes = (_currentSource?.episodes.length ?? 0) > 1;
    final hasMenuDrawer =
        widget.isLiveMode ? hasLiveDrawer : (hasVodSwitchRoute || hasVodEpisodes);

    final buttons = <Widget>[];
    var assignedPrimary = false;
    FocusNode? takePrimaryFocusNode() {
      if (assignedPrimary) return null;
      assignedPrimary = true;
      return _errorPrimaryFocusNode;
    }

    if (widget.isLiveMode) {
      if (hasBackupLiveLines) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('live_error_next_line_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: CupoTvActionButtonVariant.primary,
            icon: Icons.alt_route_rounded,
            label: '切换下一线路',
            onPressed: _switchNextLiveLineFromError,
          ),
        );
      }
      if (hasLiveDrawer) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('live_error_drawer_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: fn != null
                ? CupoTvActionButtonVariant.primary
                : CupoTvActionButtonVariant.secondary,
            icon: Icons.live_tv_rounded,
            label: '切换线路/选台',
            onPressed: () => unawaited(_showLiveChannelDrawer()),
          ),
        );
      }
      final retryFn = takePrimaryFocusNode();
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('live_error_retry_btn'),
          focusNode: retryFn,
          autofocus: retryFn != null,
          variant: retryFn != null
              ? CupoTvActionButtonVariant.primary
              : CupoTvActionButtonVariant.secondary,
          icon: Icons.refresh_rounded,
          label: '重试',
          onPressed: _loadCurrentMedia,
        ),
      );
      if (hasLiveDrawer) {
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('live_error_next_channel_btn'),
            variant: CupoTvActionButtonVariant.secondary,
            icon: Icons.skip_next_rounded,
            label: '切下一频道',
            onPressed: _switchNextLiveChannelNow,
          ),
        );
      }
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('live_error_back_btn'),
          variant: CupoTvActionButtonVariant.ghost,
          icon: Icons.arrow_back_rounded,
          label: '返回',
          onPressed: () => Navigator.of(context).pop(),
        ),
      );
    } else {
      if (showCloudBind) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_cloud_bind_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: CupoTvActionButtonVariant.primary,
            icon: Icons.qr_code_scanner_rounded,
            label: '前往设置扫码绑定',
            onPressed: () {
              Navigator.of(context).pop();
              widget.onOpenCloudSettings?.call();
            },
          ),
        );
      }
      if (hasVodSwitchRoute) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_switch_route_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: fn != null
                ? CupoTvActionButtonVariant.primary
                : CupoTvActionButtonVariant.secondary,
            icon: Icons.alt_route_rounded,
            label: '切换线路',
            onPressed: () => unawaited(_showQualityAndRouteSheet()),
          ),
        );
      }
      final retryFn = takePrimaryFocusNode();
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('vod_error_retry_btn'),
          focusNode: retryFn,
          autofocus: retryFn != null,
          variant: retryFn != null
              ? CupoTvActionButtonVariant.primary
              : CupoTvActionButtonVariant.secondary,
          icon: Icons.refresh_rounded,
          label: '重试',
          onPressed: _loadCurrentMedia,
        ),
      );
      if (hasVodEpisodes) {
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_episodes_btn'),
            variant: CupoTvActionButtonVariant.secondary,
            icon: Icons.video_library_rounded,
            label: '选集',
            onPressed: () => unawaited(_showEpisodeOrChannelDrawer()),
          ),
        );
      }
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('vod_error_back_btn'),
          variant: CupoTvActionButtonVariant.ghost,
          icon: Icons.arrow_back_rounded,
          label: '返回',
          onPressed: () => Navigator.of(context).pop(),
        ),
      );
    }

    return Positioned.fill(
      child: ColoredBox(
        color: Colors.black.withValues(alpha: 0.56),
        child: FocusScope(
          node: _errorScopeNode,
          autofocus: true,
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Container(
                key: const ValueKey('player_error_card'),
                constraints: const BoxConstraints(maxWidth: 520),
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 22,
                ),
                decoration: BoxDecoration(
                  color: CupoColors.surface.withValues(alpha: 0.97),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: CupoColors.hairlineStrong),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.65),
                      blurRadius: 28,
                      offset: const Offset(0, 12),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _needsCloudAuth
                          ? Icons.cloud_off_rounded
                          : Icons.error_outline_rounded,
                      color: _needsCloudAuth ? CupoColors.gold : CupoColors.red,
                      size: 38,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _errorMessage,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 14,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 18),
                    FocusTraversalGroup(
                      policy: OrderedTraversalPolicy(),
                      child: Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        alignment: WrapAlignment.center,
                        children: [
                          for (var i = 0; i < buttons.length; i++)
                            FocusTraversalOrder(
                              order: NumericFocusOrder(i.toDouble()),
                              child: buttons[i],
                            ),
                        ],
                      ),
                    ),
                    if (hasMenuDrawer) ...[
                      const SizedBox(height: 14),
                      Text(
                        widget.isLiveMode
                            ? '遥控器方向键切换操作 · 菜单键快速打开切台/换线列表'
                            : '遥控器方向键切换操作 · 菜单键快速打开换源/选集',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: CupoColors.textMuted,
                          fontSize: 11.5,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildTopBar() {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xD90A0B0E), Color(0x000A0B0E)],
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              IconButton(
                onPressed: () => Navigator.of(context).maybePop(),
                icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
                color: Colors.white,
                tooltip: '返回',
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _displayTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              ValueListenableBuilder(
                valueListenable: _telemetry,
                builder: (_, badge, _) {
                  if (badge.$2.isEmpty) return const SizedBox.shrink();
                  return Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: badge.$1
                            ? CupoColors.gold.withValues(alpha: 0.22)
                            : Colors.white.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: badge.$1
                              ? CupoColors.gold.withValues(alpha: 0.5)
                              : CupoColors.hairline,
                        ),
                      ),
                      child: Text(
                        badge.$2,
                        style: TextStyle(
                          color: badge.$1
                              ? CupoColors.gold
                              : CupoColors.textPrimary,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  );
                },
              ),
              if (_qualityLabel.isNotEmpty)
                InkWell(
                  onTap: _canSwitchQualityOrRoute
                      ? _showQualityAndRouteSheet
                      : null,
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: _qualityLabel.contains('4K')
                          ? CupoColors.red.withValues(alpha: 0.9)
                          : Colors.white.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _qualityLabel,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        if (_canSwitchQualityOrRoute) ...[
                          const SizedBox(width: 3),
                          const Icon(
                            Icons.keyboard_arrow_down_rounded,
                            size: 14,
                            color: Colors.white,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBottomBar() {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Color(0xE60A0B0E), Color(0x990A0B0E), Color(0x000A0B0E)],
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!widget.isLiveMode)
                ValueListenableBuilder(
                  valueListenable: _timeline,
                  builder: (_, progress, _) {
                    final totalMs = progress.duration.inMilliseconds.toDouble();
                    final currentMs = progress.preview ??
                        progress.position.inMilliseconds
                            .toDouble()
                            .clamp(0.0, totalMs);
                    return Row(
                      children: [
                        Text(
                          formatPlaybackTime(currentMs.round()),
                          style: const TextStyle(
                            color: CupoColors.textPrimary,
                            fontSize: 12,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                        Expanded(
                          child: Slider(
                            value: totalMs > 0
                                ? currentMs.clamp(0.0, totalMs)
                                : 0.0,
                            max: totalMs > 0 ? totalMs : 1.0,
                            secondaryTrackValue: progress
                                .buffered.inMilliseconds
                                .toDouble()
                                .clamp(0.0, totalMs),
                            onChangeStart: (v) {
                              _isDraggingSlider = true;
                              _dragSliderMs = v;
                              _publishProgress();
                              _osdTimer?.cancel();
                            },
                            onChanged: (v) {
                              _dragSliderMs = v;
                              _publishProgress();
                            },
                            onChangeEnd: (v) {
                              _isDraggingSlider = false;
                              _publishProgress();
                              unawaited(
                                _seekToPosition(
                                    Duration(milliseconds: v.round())),
                              );
                              _scheduleOsdAutoHide();
                            },
                          ),
                        ),
                        Text(
                          formatPlaybackTime(progress.duration.inMilliseconds),
                          style: const TextStyle(
                            color: CupoColors.textSecondary,
                            fontSize: 12,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    );
                  },
                ),
              const SizedBox(height: 4),
              Row(
                children: [
                  ValueListenableBuilder(
                    valueListenable: _playing,
                    builder: (_, playing, _) => IconButton(
                      onPressed: () {
                        unawaited(_togglePlayOrPause());
                        _wakeOsd();
                      },
                      icon: Icon(
                        playing
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        size: 28,
                        color: Colors.white,
                      ),
                      tooltip: playing ? '暂停' : '播放',
                    ),
                  ),
                  if (!widget.isLiveMode && _hasNextEpisode)
                    IconButton(
                      onPressed: () => _playEpisode(_episodeIndex + 1),
                      icon: const Icon(
                        Icons.skip_next_rounded,
                        size: 26,
                        color: Colors.white,
                      ),
                      tooltip: '下一集',
                    ),
                  if (_isDesktop) ...[
                    IconButton(
                      onPressed: _toggleMute,
                      icon: Icon(
                        _volume <= 0.5
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                        size: 21,
                        color: CupoColors.textPrimary,
                      ),
                      tooltip: '静音 (M)',
                    ),
                    SizedBox(
                      width: 88,
                      child: Slider(
                        value: _volume.clamp(0.0, 100.0),
                        max: 100,
                        onChanged: (v) {
                          if (v > 0) _lastNonZeroVolume = v;
                          unawaited(_setPlaybackVolume(v));
                          _wakeOsd();
                        },
                      ),
                    ),
                  ],
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (!widget.isLiveMode) ...[
                              if (_canSwitchQualityOrRoute) ...[
                                _OsdPillButton(
                                  label: _variants.length > 1
                                      ? '清晰度'
                                      : '线路',
                                  onTap: _showQualityAndRouteSheet,
                                ),
                                const SizedBox(width: 8),
                              ],
                              _OsdPillButton(
                                label: '${_speed}x',
                                onTap: _showSpeedSheet,
                              ),
                              const SizedBox(width: 8),
                              _OsdPillButton(
                                label: _doviPillLabel,
                                highlighted:
                                    _activeDoviEngine != ActiveDoviEngine.none,
                                onTap: _cycleDoviMode,
                              ),
                              const SizedBox(width: 8),
                            ],
                            _OsdPillButton(
                              key: const ValueKey('player_osd_tracks_btn'),
                              label: '音轨/字幕',
                              onTap: _showTracksDialog,
                            ),
                            const SizedBox(width: 8),
                            _OsdPillButton(
                              key: const ValueKey('player_osd_aspect_btn'),
                              focusNode: _osdAspectFocusNode,
                              label: _aspectLabel,
                              highlighted: _aspectMode !=
                                  PlayerAspectSpec.fitOriginal.id,
                              onTap: _cycleAspectRatio,
                            ),
                            const SizedBox(width: 8),
                            _OsdPillButton(
                              key: const ValueKey('player_osd_drawer_btn'),
                              label: widget.isLiveMode ? '切台/换线' : '选集',
                              onTap: _showEpisodeOrChannelDrawer,
                            ),
                            if (_isDesktop) ...[
                              const SizedBox(width: 6),
                              IconButton(
                                onPressed: _toggleDesktopFullscreen,
                                icon: Icon(
                                  _isDesktopFullscreen
                                      ? Icons.fullscreen_exit_rounded
                                      : Icons.fullscreen_rounded,
                                  color: Colors.white,
                                  size: 23,
                                ),
                                tooltip: '全屏 (F)',
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNativeAppleEdrSurface() {
    final Widget platformView;
    if (!kIsWeb && Platform.isIOS) {
      platformView = const IgnorePointer(
        child: UiKitView(viewType: _nativeEdrViewType),
      );
    } else if (!kIsWeb && Platform.isMacOS) {
      platformView = const IgnorePointer(
        child: AppKitView(viewType: _nativeEdrViewType),
      );
    } else {
      platformView = const SizedBox.shrink();
    }

    final ratio = _videoAspectRatio;
    if (ratio != null) {
      return AspectRatio(
        aspectRatio: ratio,
        child: platformView,
      );
    }
    return SizedBox.expand(child: platformView);
  }

  String _formatAudioTrackLabel(AudioTrack track) {
    final parts = <String>[
      if ((track.title ?? '').trim().isNotEmpty) track.title!.trim(),
      if ((track.language ?? '').trim().isNotEmpty) track.language!.trim(),
    ];
    return parts.isNotEmpty ? parts.join(' · ') : '音轨 ${track.id}';
  }

  String _formatSubtitleTrackLabel(SubtitleTrack track) {
    final parts = <String>[
      if ((track.title ?? '').trim().isNotEmpty) track.title!.trim(),
      if ((track.language ?? '').trim().isNotEmpty) track.language!.trim(),
    ];
    return parts.isNotEmpty ? parts.join(' · ') : '字幕 ${track.id}';
  }
}

class _OsdPillButton extends StatelessWidget {
  const _OsdPillButton({
    super.key,
    required this.label,
    required this.onTap,
    this.highlighted = false,
    this.focusNode,
  });

  final String label;
  final VoidCallback onTap;
  final bool highlighted;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    return CupoFocusableBox(
      focusNode: focusNode,
      ensureVisibleOnFocus: false,
      onTap: onTap,
      builder: (_, focused, hovered) => AnimatedScale(
        scale: focused ? 1.05 : 1.0,
        duration: const Duration(milliseconds: 120),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: highlighted
                ? CupoColors.red.withValues(alpha: focused ? 0.96 : 0.82)
                : (focused || hovered
                    ? Colors.white.withValues(alpha: 0.24)
                    : Colors.white.withValues(alpha: 0.12)),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: focused
                  ? Colors.white
                  : (highlighted ? CupoColors.red : CupoColors.hairline),
              width: focused ? 2.2 : 1.0,
            ),
            boxShadow: focused
                ? [
                    BoxShadow(
                      color: Colors.white.withValues(alpha: 0.28),
                      blurRadius: 10,
                    ),
                  ]
                : const [],
          ),
          child: Text(
            label,
            style: TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: focused || highlighted
                  ? FontWeight.w700
                  : FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}
