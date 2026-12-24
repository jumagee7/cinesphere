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

  testWidgets(
    'Windows decodes and advances a local MP4 through video_player',
    (tester) async {
      final result = await tester.runAsync(() async {
        final controller = VideoPlayerController.file(
          File('assets/videos/demo.mp4'),
        );
        try {
          await controller.initialize().timeout(const Duration(seconds: 45));
          _expectDecodedVideo(controller, 'MP4');
          await _playAndVerifyProgress(controller, minimum: 1);
          return 'MP4 decoded at ${controller.value.size.width}x'
              '${controller.value.size.height}; '
              'position=${controller.value.position}';
        } finally {
          await controller.dispose().timeout(const Duration(seconds: 10));
        }
      }).timeout(const Duration(minutes: 2));
      expect(result, isNotNull);
      expect(result!, contains('MP4 decoded'));
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  testWidgets(
    'Windows initializes and advances an HLS stream through video_player',
    (tester) async {
      final result = await tester.runAsync(() async {
        final controller = VideoPlayerController.networkUrl(
          Uri.parse('https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8'),
          httpHeaders: const {'User-Agent': 'Vyro-Windows-Playback-Smoke/1.0'},
        );
        try {
          await controller.initialize().timeout(const Duration(seconds: 60));
          _expectDecodedVideo(controller, 'HLS');
          await _playAndVerifyProgress(controller, minimum: 2);
          return 'HLS decoded at ${controller.value.size.width}x'
              '${controller.value.size.height}; '
              'position=${controller.value.position}';
        } finally {
          await controller.dispose().timeout(const Duration(seconds: 10));
        }
      }).timeout(const Duration(minutes: 2));
      expect(result, isNotNull);
      expect(result!, contains('HLS decoded'));
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

void _expectDecodedVideo(VideoPlayerController controller, String label) {
  final value = controller.value;
  if (!value.isInitialized || value.size.width <= 0 || value.size.height <= 0) {
    throw StateError(
      '$label did not initialize with valid decoded video dimensions: '
      'initialized=${value.isInitialized}, size=${value.size}',
    );
  }
}

Future<void> _playAndVerifyProgress(
  VideoPlayerController controller, {
  required int minimum,
}) async {
  await controller.play().timeout(const Duration(seconds: 10));
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    if (controller.value.position >= Duration(seconds: minimum)) {
      await controller.pause().timeout(const Duration(seconds: 10));
      return;
    }
    if (controller.value.hasError) {
      throw StateError('Playback error: ${controller.value.errorDescription}');
    }
  }
  throw StateError(
    'Playback position did not advance by $minimum seconds; '
    'current position=${controller.value.position}',
  );
}
