import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobo_sales/screens/splash/splash_video_frame.dart';

/// The splash video is portrait; `cover` on a wide screen cropped most of it.
void main() {
  const video = Size(1080, 1920);

  test('portrait phone fills the screen', () {
    expect(
      splashVideoFit(screen: const Size(411, 914), video: video),
      BoxFit.cover,
    );
  });

  test('portrait tablet still fills it, cropping only the sides', () {
    expect(
      splashVideoFit(screen: const Size(800, 1280), video: video),
      BoxFit.cover,
    );
  });

  test('phone in landscape shows the whole video', () {
    expect(
      splashVideoFit(screen: const Size(914, 411), video: video),
      BoxFit.contain,
    );
  });

  test('tablet in landscape shows the whole video', () {
    expect(
      splashVideoFit(screen: const Size(1280, 800), video: video),
      BoxFit.contain,
    );
  });

  test('before sizes are known it falls back to cover', () {
    expect(splashVideoFit(screen: Size.zero, video: video), BoxFit.cover);
    expect(
      splashVideoFit(screen: const Size(411, 914), video: Size.zero),
      BoxFit.cover,
    );
  });

  group('the frame', () {
    Future<void> pump(WidgetTester t, Size screen) async {
      t.view.physicalSize = screen;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        const MaterialApp(
          home: SplashVideoFrame(videoSize: video, video: _fakeVideo),
        ),
      );
    }

    testWidgets('portrait covers the whole screen, no fade', (t) async {
      await pump(t, const Size(411, 914));
      expect(t.getSize(find.byType(FittedBox)), const Size(411, 914));
    });

    testWidgets('portrait draws the video once', (t) async {
      await pump(t, const Size(411, 914));
      expect(find.byKey(_videoKey), findsOneWidget);
    });

    testWidgets('landscape: whole video centred, sides drawn from the video', (
      t,
    ) async {
      await pump(t, const Size(914, 411));
      // Twice: once as the background (its plain corner), once in front.
      expect(find.byKey(_videoKey), findsNWidgets(2));
      final front = t.getSize(find.byType(AspectRatio));
      expect(front.height, 411);
      expect(front.width, closeTo(411 * 1080 / 1920, 0.5));
      // No hand-picked colour band and no fade: nothing to show as a seam.
      expect(find.byType(ShaderMask), findsNothing);
      // The front video's own edge pixels are cropped away, never drawn.
      final scaled = t.widget<Transform>(
        find
            .ancestor(
              of: find.byKey(_videoKey).last,
              matching: find.byType(Transform),
            )
            .first,
      );
      expect(
        scaled.transform.getMaxScaleOnAxis(),
        closeTo(SplashVideoFrame.edgeCrop, 1e-6),
      );
    });
  });
}

const _videoKey = ValueKey('video');
Widget _fakeVideo() =>
    const ColoredBox(key: _videoKey, color: Color(0xFFBC3154));
