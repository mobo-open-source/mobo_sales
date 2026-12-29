import 'package:flutter/material.dart';

/// Lays the splash video out for the screen it is on.
///
/// Portrait phones: the video covers the screen, as before. Wide screens: the
/// whole video, centred at its own aspect ratio, over a second copy of the
/// same video zoomed into its plain top-left corner. Both come from the one
/// decoder on the device, so the sides are exactly the video's own
/// background colour on every phone — a colour picked by hand differs by a
/// shade from how each device decodes the video, and shows as a seam.
class SplashVideoFrame extends StatelessWidget {
  const SplashVideoFrame({
    super.key,
    required this.videoSize,
    required this.video,
  });

  final Size videoSize;

  /// Builds the video. Called twice on a wide screen: a texture can be drawn
  /// more than once.
  final Widget Function() video;

  /// The patch of the video stretched over the background, in video pixels:
  /// [patchInset] in from the top-left corner and [patchSize] wide. Away
  /// from the edge on purpose — see [edgeCrop]. Flat in every frame of the
  /// current video (checked at 10 fps: the logo stays 36 px or more from the
  /// sides and only enters at the top).
  static const double patchInset = 32;
  static const double patchSize = 48;

  /// How much the front video is enlarged inside its clip, so its outermost
  /// pixels are never drawn. Many Android decoders pad the frame, and the
  /// very edge row and column can pick up that padding when the texture is
  /// scaled — a dark line where the video ends.
  static const double edgeCrop = 1.03;

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final fit = splashVideoFit(screen: screen, video: videoSize);
    if (fit == BoxFit.cover) {
      return SizedBox.expand(
        child: FittedBox(
          fit: BoxFit.cover,
          child: SizedBox(
            width: videoSize.width,
            height: videoSize.height,
            child: video(),
          ),
        ),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        // The sides: a flat patch of the same video, scaled to fill. Same
        // decoder as the front, so the colour matches on every device.
        ClipRect(
          child: FittedBox(
            fit: BoxFit.cover,
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: patchSize,
              height: patchSize,
              child: ClipRect(
                child: OverflowBox(
                  alignment: Alignment.topLeft,
                  minWidth: videoSize.width,
                  maxWidth: videoSize.width,
                  minHeight: videoSize.height,
                  maxHeight: videoSize.height,
                  child: Transform.translate(
                    offset: const Offset(-patchInset, -patchInset),
                    child: video(),
                  ),
                ),
              ),
            ),
          ),
        ),
        // The whole video, its outermost pixels cropped away.
        Center(
          child: AspectRatio(
            aspectRatio: videoSize.width / videoSize.height,
            child: ClipRect(
              child: Transform.scale(scale: edgeCrop, child: video()),
            ),
          ),
        ),
      ],
    );
  }
}

/// How the splash video fills the screen.
///
/// The video is portrait (1080x1920). On a portrait phone `cover` fills the
/// screen and crops only a sliver. On a screen much wider than the video —
/// a phone turned sideways, or a tablet — `cover` would crop most of its
/// height, logo included, so the whole video is shown instead, centred on the
/// scaffold's brand colour.
BoxFit splashVideoFit({required Size screen, required Size video}) {
  if (screen.isEmpty || video.isEmpty) return BoxFit.cover;
  final screenAspect = screen.width / screen.height;
  final videoAspect = video.width / video.height;
  return screenAspect > videoAspect * 1.3 ? BoxFit.contain : BoxFit.cover;
}
