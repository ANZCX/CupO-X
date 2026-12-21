import 'dart:ui';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/metadata/media_meta_service.dart';
import '../../core/models/media_meta.dart';
import '../../core/utils/device_profile.dart';
import '../theme/cupo_theme.dart';

/// 1:1 Flutter replica of CupO 2.0.4+'s signature top-right 16:9 cinema stage
/// with 3-direction 100% cloud-mist obsidian feathering and anti-stretch dual
/// mode (Mode A: high-res 16:9 landscape still; Mode B: blurred ambient canvas
/// + crisp original-aspect 2:3 poster card).
class CinemaBackdrop extends StatelessWidget {
  const CinemaBackdrop({
    super.key,
    required this.title,
    this.posterUrl = '',
    this.meta,
    this.height = 380,
    this.compact = false,
    this.overlay,
  });

  final String title;
  final String posterUrl;
  final MediaMeta? meta;
  final double height;
  final bool compact;
  final Widget? overlay;

  // Exact 8-stop left-edge S-curve feather from CupO CinemaBackdropView.java.
  static const List<Color> _leftFeatherColors = [
    Color(0xFF0A0B0E),
    Color(0xF70A0B0E),
    Color(0xD90A0B0E),
    Color(0x990A0B0E),
    Color(0x470A0B0E),
    Color(0x140A0B0E),
    Color(0x000A0B0E),
    Color(0x000A0B0E),
  ];
  static const List<double> _leftFeatherStops = [
    0.00,
    0.08,
    0.18,
    0.30,
    0.42,
    0.54,
    0.66,
    1.00,
  ];

  // Exact 8-stop bottom-edge feather from CupO CinemaBackdropView.java.
  static const List<Color> _bottomFeatherColors = [
    Color(0x380A0B0E),
    Color(0x000A0B0E),
    Color(0x000A0B0E),
    Color(0x2E0A0B0E),
    Color(0x800A0B0E),
    Color(0xCC0A0B0E),
    Color(0xF20A0B0E),
    Color(0xFF0A0B0E),
  ];
  static const List<double> _bottomFeatherStops = [
    0.00,
    0.12,
    0.46,
    0.60,
    0.73,
    0.85,
    0.94,
    1.00,
  ];

  // Exact 4-stop bottom-left diagonal corner feather.
  static const List<Color> _cornerFeatherColors = [
    Color(0xF20A0B0E),
    Color(0x9E0A0B0E),
    Color(0x330A0B0E),
    Color(0x000A0B0E),
  ];
  static const List<double> _cornerFeatherStops = [0.00, 0.30, 0.60, 1.00];

  @override
  Widget build(BuildContext context) {
    final screenWidth = MediaQuery.sizeOf(context).width;
    final isWide = screenWidth >= CupoBreakpoints.wide;
    final backdropUrl = meta?.backdropUrl.trim() ?? '';
    final effectivePoster =
        posterUrl.trim().isNotEmpty ? posterUrl.trim() : (meta?.posterUrl ?? '');
    final hasLandscapeStill = backdropUrl.isNotEmpty;

    final stageKey = ValueKey(
      hasLandscapeStill ? 'A:$backdropUrl' : 'B:$effectivePoster:$title',
    );

    return Container(
      color: CupoColors.canvas,
      height: height,
      width: double.infinity,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (isWide)
            _buildWideStage(
              stageKey: stageKey,
              hasLandscapeStill: hasLandscapeStill,
              backdropUrl: backdropUrl,
              posterUrl: effectivePoster,
              screenWidth: screenWidth,
            )
          else
            _buildMobileStage(
              stageKey: stageKey,
              hasLandscapeStill: hasLandscapeStill,
              backdropUrl: backdropUrl,
              posterUrl: effectivePoster,
            ),
          if (overlay != null)
            Positioned.fill(
              child: overlay!,
            ),
        ],
      ),
    );
  }

  Widget _buildWideStage({
    required Key stageKey,
    required bool hasLandscapeStill,
    required String backdropUrl,
    required String posterUrl,
    required double screenWidth,
  }) {
    final stageWidth = (screenWidth * (compact ? 0.56 : 0.64)).clamp(460.0, 920.0);

    return Align(
      alignment: Alignment.topRight,
      child: SizedBox(
        width: stageWidth,
        height: height,
        child: Stack(
          fit: StackFit.expand,
          children: [
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 300),
              switchInCurve: Curves.easeOut,
              switchOutCurve: Curves.easeIn,
              transitionBuilder: (child, animation) => FadeTransition(
                key: ObjectKey(animation),
                opacity: animation,
                child: child,
              ),
              layoutBuilder: (currentChild, previousChildren) => Stack(
                fit: StackFit.expand,
                children: [
                  ...previousChildren,
                  ?currentChild,
                ],
              ),
              child: hasLandscapeStill
                  ? _ModeALandscapeStill(
                      key: stageKey,
                      url: backdropUrl,
                    )
                  : _ModeBVerticalPosterStage(
                      key: stageKey,
                      posterUrl: posterUrl,
                      compact: compact,
                      isWide: true,
                    ),
            ),
            // Layer 1: Left-edge 8-stop S-curve feather -> 100% obsidian at x=0
            const IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.centerLeft,
                    end: Alignment.centerRight,
                    colors: _leftFeatherColors,
                    stops: _leftFeatherStops,
                  ),
                ),
              ),
            ),
            // Layer 2: Bottom-edge 8-stop feather -> 100% obsidian at y=h
            const IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: _bottomFeatherColors,
                    stops: _bottomFeatherStops,
                  ),
                ),
              ),
            ),
            // Layer 3: Bottom-left diagonal corner feather melting the lower-left right angle
            const IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomLeft,
                    end: Alignment(0.16, -0.30),
                    colors: _cornerFeatherColors,
                    stops: _cornerFeatherStops,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMobileStage({
    required Key stageKey,
    required bool hasLandscapeStill,
    required String backdropUrl,
    required String posterUrl,
  }) {
    return Stack(
      fit: StackFit.expand,
      children: [
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 300),
          switchInCurve: Curves.easeOut,
          switchOutCurve: Curves.easeIn,
          transitionBuilder: (child, animation) => FadeTransition(
            key: ObjectKey(animation),
            opacity: animation,
            child: child,
          ),
          layoutBuilder: (currentChild, previousChildren) => Stack(
            fit: StackFit.expand,
            children: [
              ...previousChildren,
              ?currentChild,
            ],
          ),
          child: hasLandscapeStill
              ? _ModeALandscapeStill(
                  key: stageKey,
                  url: backdropUrl,
                )
              : _ModeBVerticalPosterStage(
                  key: stageKey,
                  posterUrl: posterUrl,
                  compact: compact,
                  isWide: false,
                ),
        ),
        // Top vignette + smooth bottom fade into obsidian canvas
        const IgnorePointer(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Color(0x990A0B0E),
                  Color(0x260A0B0E),
                  Color(0x220A0B0E),
                  Color(0x990A0B0E),
                  Color(0xE60A0B0E),
                  Color(0xFF0A0B0E),
                ],
                stops: [0.0, 0.16, 0.42, 0.70, 0.88, 1.0],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _ModeALandscapeStill extends StatelessWidget {
  const _ModeALandscapeStill({super.key, required this.url});

  final String url;

  @override
  Widget build(BuildContext context) {
    final constrained =
        CupoDeviceProfile.isTvMode(context) ||
        CupoDeviceProfile.isLowMemoryAndroid;
    final width =
        MediaQuery.sizeOf(context).width *
        MediaQuery.devicePixelRatioOf(context);
    return SizedBox.expand(
      child: CachedNetworkImage(
        imageUrl: url,
        memCacheWidth: width.ceil().clamp(1, constrained ? 720 : 1280),
        httpHeaders: MediaMetaService.imageHeadersFor(url),
        width: double.infinity,
        height: double.infinity,
        fit: BoxFit.cover,
        alignment: const Alignment(0, -0.15),
        fadeInDuration: const Duration(milliseconds: 220),
        placeholder: (_, _) => const _AmbientFallbackGradient(),
        errorWidget: (_, _, _) => const _AmbientFallbackGradient(),
      ),
    );
  }
}

class _ModeBVerticalPosterStage extends StatelessWidget {
  const _ModeBVerticalPosterStage({
    super.key,
    required this.posterUrl,
    required this.compact,
    required this.isWide,
  });

  final String posterUrl;
  final bool compact;
  final bool isWide;

  @override
  Widget build(BuildContext context) {
    if (posterUrl.isEmpty) {
      return const _AmbientFallbackGradient();
    }

    final constrained =
        CupoDeviceProfile.isTvMode(context) ||
        CupoDeviceProfile.isLowMemoryAndroid;
    final headers = MediaMetaService.imageHeadersFor(posterUrl);
    final posterHeight = compact ? 156.0 : (isWide ? 228.0 : 186.0);
    final posterWidth = posterHeight * 2 / 3;

    return Stack(
      fit: StackFit.expand,
      children: [
        if (constrained)
          const _AmbientFallbackGradient()
        else
          ClipRect(
            child: ImageFiltered(
              imageFilter: ImageFilter.blur(sigmaX: 28, sigmaY: 28),
              child: Opacity(
                opacity: 0.42,
                child: CachedNetworkImage(
                  imageUrl: posterUrl,
                  httpHeaders: headers,
                  fit: BoxFit.cover,
                  placeholder: (_, _) => const _AmbientFallbackGradient(),
                  errorWidget: (_, _, _) => const _AmbientFallbackGradient(),
                ),
              ),
            ),
          ),
        // Crisp original-aspect 2:3 vertical poster card (never stretched)
        Align(
          alignment: isWide ? Alignment.centerRight : Alignment.topRight,
          child: Padding(
            padding: EdgeInsets.only(
              right: isWide ? 48 : 20,
              top: isWide ? 0 : 18,
              bottom: isWide ? 24 : 0,
            ),
            child: Container(
              width: posterWidth,
              height: posterHeight,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: CupoColors.hairlineStrong),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.65),
                    blurRadius: 28,
                    offset: const Offset(0, 12),
                  ),
                ],
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(13),
                child: CachedNetworkImage(
                  imageUrl: posterUrl,
                  httpHeaders: headers,
                  memCacheWidth: constrained ? 320 : 480,
                  fit: BoxFit.cover,
                  placeholder: (_, _) => Container(color: CupoColors.surface),
                  errorWidget: (_, _, _) => Container(
                    color: CupoColors.surface,
                    alignment: Alignment.center,
                    child: const Icon(
                      Icons.movie_outlined,
                      color: CupoColors.textMuted,
                      size: 32,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _AmbientFallbackGradient extends StatelessWidget {
  const _AmbientFallbackGradient();

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: const Alignment(0.55, -0.35),
          radius: 1.1,
          colors: [
            CupoColors.red.withValues(alpha: 0.16),
            const Color(0xFF141824),
            CupoColors.canvas,
          ],
          stops: const [0.0, 0.45, 1.0],
        ),
      ),
    );
  }
}
