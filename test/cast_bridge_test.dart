import 'dart:convert';

import 'package:cinesphere/core/services/cast_bridge_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Cast bridge route decoding', () {
    test('decodes unpadded Base64URL path segments', () {
      const original = 'https://cdn.example/live/segment.ts?token=secret';
      final encoded = base64Url.encode(utf8.encode(original)).replaceAll('=', '');
      expect(CastBridgeService.decodeRouteSegment(encoded), original);
    });

    test('decodes Base64URL path segments with existing padding', () {
      const original = '/storage/emulated/0/Movies/video.mp4';
      final encoded = base64Url.encode(utf8.encode(original));
      expect(CastBridgeService.decodeRouteSegment(encoded), original);
    });

    test('rejects malformed Base64URL path segments', () {
      expect(
        () => CastBridgeService.decodeRouteSegment('not valid***'),
        throwsFormatException,
      );
    });
  });

  group('Cast HLS resource detection', () {
    test('recognizes HLS playlists by extension', () {
      expect(
        CastBridgeService.isManifestResource(
          url: 'https://cdn.example/master.m3u8?token=abc',
        ),
        isTrue,
      );
      expect(
        CastBridgeService.isManifestResource(
          url: 'https://cdn.example/variant.m3u',
        ),
        isTrue,
      );
    });

    test('recognizes extensionless playlists by MIME type', () {
      expect(
        CastBridgeService.isManifestResource(
          url: 'https://cdn.example/live/playlist?id=42',
          contentType: 'application/vnd.apple.mpegurl; charset=utf-8',
        ),
        isTrue,
      );
      expect(
        CastBridgeService.isManifestResource(
          url: 'https://cdn.example/live/playlist',
          contentType: 'application/x-mpegURL',
        ),
        isTrue,
      );
    });

    test('does not mistake fMP4 segments or encryption keys for playlists', () {
      for (final url in [
        'https://cdn.example/segment-001.m4s',
        'https://cdn.example/init.mp4',
        'https://cdn.example/key?id=abc',
        'https://cdn.example/audio.aac',
        'https://cdn.example/subtitles.vtt',
      ]) {
        expect(
          CastBridgeService.isManifestResource(url: url),
          isFalse,
          reason: url,
        );
      }
    });

    test('does not mistake extensionless binary resources for playlists', () {
      expect(
        CastBridgeService.isManifestResource(
          url: 'https://cdn.example/segment?id=123',
          contentType: 'video/mp2t',
        ),
        isFalse,
      );
      expect(
        CastBridgeService.isManifestResource(
          url: 'https://cdn.example/key?id=123',
          contentType: 'application/octet-stream',
        ),
        isFalse,
      );
    });
  });
}
