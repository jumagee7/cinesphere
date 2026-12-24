import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_media_kit/video_player_media_kit.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    MediaKit.ensureInitialized();
    VideoPlayerMediaKit.ensureInitialized(windows: true);
  });

  testWidgets('Windows decodes and advances a local MP4 through video_player',
      (tester) async {
    final result = await tester.runAsync(() async {
      final controller = VideoPlayerController.file(
        File('assets/videos/demo.mp4'),
      );
      try {
        await controller.initialize().timeout(const Duration(seconds: 45));
        if (!controller.value.isInitialized ||
            controller.value.size.width <= 0 ||
            controller.value.size.height <= 0) {
          throw StateError('MP4 did not report valid decoded video dimensions.');
        }
        await controller.play();
        await Future<void>.delayed(const Duration(seconds: 4));
        await controller.pause();
        final position = controller.value.position;
        if (position < const Duration(seconds: 1)) {
          throw StateError('MP4 playback did not advance: $position');
        }
        return 'MP4 decoded at ${controller.value.size.width}x'
            '${controller.value.size.height}; position=$position';
      } finally {
        await controller.dispose();
      }
    });
    expect(result, isNotNull);
    expect(result!, contains('MP4 decoded'));
  });

  testWidgets('Windows plays an HLS stream through video_player', (tester) async {
    final result = await tester.runAsync(() async {
      final controller = VideoPlayerController.networkUrl(
        Uri.parse('https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8'),
        httpHeaders: const {'User-Agent': 'Vyro-Windows-Playback-Smoke/1.0'},
      );
      try {
        await controller.initialize().timeout(const Duration(seconds: 60));
        if (!controller.value.isInitialized ||
            controller.value.size.width <= 0 ||
            controller.value.size.height <= 0) {
          throw StateError('HLS did not report valid decoded video dimensions.');
        }
        await controller.play();
        await Future<void>.delayed(const Duration(seconds: 8));
        await controller.pause();
        final position = controller.value.position;
        if (position < const Duration(seconds: 2)) {
          throw StateError('HLS playback did not advance: $position');
        }
        return 'HLS decoded at ${controller.value.size.width}x'
            '${controller.value.size.height}; position=$position';
      } finally {
        await controller.dispose();
      }
    });
    expect(result, isNotNull);
    expect(result!, contains('HLS decoded'));
  });
}
