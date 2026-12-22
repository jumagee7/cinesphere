import 'dart:async';

import 'package:cinesphere/core/services/stream_resolver_service.dart';
import 'package:cinesphere/core/services/streaming_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('camera-copy classifier recognizes provider server labels', () {
    expect(
      StreamSourceClassifier.isCameraCopy([
        {'name': 'CAM 1080p', 'url': 'https://cdn.example/video.m3u8'},
      ]),
      isTrue,
    );
    expect(
      StreamSourceClassifier.isCameraCopy([
        {'serverName': 'HDTS release', 'quality': '720p'},
      ]),
      isTrue,
    );
    expect(
      StreamSourceClassifier.isCameraCopy([
        {'name': 'WEB-DL 1080p', 'quality': '1080p'},
      ]),
      isFalse,
    );
  });

  test('direct resolver racing follows the configured source count', () {
    expect(
      StreamingService.shouldRaceDirectResolvers(
        quickPlay: true,
        parallelSourceCount: 1,
        forDownload: false,
      ),
      isFalse,
    );
    expect(
      StreamingService.shouldRaceDirectResolvers(
        quickPlay: true,
        parallelSourceCount: 2,
        forDownload: false,
      ),
      isTrue,
    );
    expect(
      StreamingService.shouldRaceDirectResolvers(
        quickPlay: false,
        parallelSourceCount: 2,
        forDownload: false,
      ),
      isFalse,
    );
    expect(
      StreamingService.shouldRaceDirectResolvers(
        quickPlay: true,
        parallelSourceCount: 2,
        forDownload: true,
      ),
      isFalse,
    );
  });

  test('direct resolvers return the first usable stream', () async {
    final slowerResolver = Completer<ResolvedStream?>();
    const fasterStream = ResolvedStream(url: 'https://media.example/fast.m3u8');
    final result = StreamingService.firstUsableDirectResolver(
      [
        () => slowerResolver.future,
        () async =>
            const ResolvedStream(url: 'https://media.example/rejected.m3u8'),
        () async => fasterStream,
      ],
      excludeUrls: const ['https://media.example/rejected.m3u8'],
    );

    expect(await result, same(fasterStream));

    slowerResolver.complete(
      const ResolvedStream(url: 'https://media.example/slow.m3u8'),
    );
    await Future<void>.delayed(const Duration());
  });
}
