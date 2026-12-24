import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(MediaKit.ensureInitialized);

  test('Windows Media Kit decodes and advances a local MP4', () async {
    final file = File('assets/videos/demo.mp4').absolute;
    expect(file.existsSync(), isTrue, reason: 'Smoke-test MP4 must exist.');

    final player = Player();
    final videoController = VideoController(player);
    try {
      print('[MP4] Opening local file');
      await player.open(Media(file.path), play: false)
          .timeout(const Duration(seconds: 60));
      print('[MP4] Open completed; starting playback');
      print('[HLS] Open completed; starting playback');
      await player.play().timeout(const Duration(seconds: 15));
      print('[HLS] Play completed; waiting for decoded position');
      print('[MP4] Play completed; waiting for decoded position');
      final position = await player.stream.position
          .firstWhere((value) => value >= const Duration(seconds: 1))
          .timeout(const Duration(seconds: 20));
      expect(position, greaterThanOrEqualTo(const Duration(seconds: 1)));
    } finally {
      await videoController.waitUntilFirstFrameRendered
          .timeout(const Duration(seconds: 15), onTimeout: () {});
      await player.dispose().timeout(const Duration(seconds: 15));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('Windows Media Kit plays an HLS stream', () async {
    final player = Player();
    final videoController = VideoController(player);
    try {
      print('[HLS] Opening remote stream');
      await player.open(
        Media(
          'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8',
          httpHeaders: const {
            'User-Agent': 'Vyro-Windows-Playback-Smoke/1.0',
          },
        ),
        play: false,
      ).timeout(const Duration(seconds: 60));
      await player.play().timeout(const Duration(seconds: 15));
      final position = await player.stream.position
          .firstWhere((value) => value >= const Duration(seconds: 2))
          .timeout(const Duration(seconds: 30));
      expect(position, greaterThanOrEqualTo(const Duration(seconds: 2)));
    } finally {
      await videoController.waitUntilFirstFrameRendered
          .timeout(const Duration(seconds: 15), onTimeout: () {});
      await player.dispose().timeout(const Duration(seconds: 15));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
