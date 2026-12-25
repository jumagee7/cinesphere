import 'dart:convert';

import 'package:cinesphere/core/services/cast_bridge_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Cast bridge route decoding', () {
    test('decodes unpadded Base64URL resource paths', () {
      const original = 'https://cdn.example/live/segment.ts?token=secret';
      final encoded = base64Url.encode(utf8.encode(original)).replaceAll('=', '');
      expect(CastBridgeService.decodeRouteSegment(encoded), original);
    });

    test('decodes padded Base64URL resource paths', () {
      const original = '/storage/emulated/0/Movies/video.mp4';
      final encoded = base64Url.encode(utf8.encode(original));
      expect(CastBridgeService.decodeRouteSegment(encoded), original);
    });

    test('rejects malformed Base64URL resource paths', () {
      expect(
        () => CastBridgeService.decodeRouteSegment('not valid***'),
        throwsFormatException,
      );
    });
  });

  group('HLS URI attribute routing', () {
    test('rewrites media resource URI attributes', () {
      for (final line in [
        '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"',
        '#EXT-X-MAP:URI="init.mp4"',
        '#EXT-X-MEDIA:TYPE=AUDIO,URI="audio.m3u8"',
        '#EXT-X-PART:DURATION=0.2,URI="part.m4s"',
        '#EXT-X-PRELOAD-HINT:TYPE=PART,URI="next.m4s"',
        '#EXT-X-RENDITION-REPORT:URI="other.m3u8"',
      ]) {
        expect(
          CastBridgeService.shouldRewriteHlsUriAttribute(line),
          isTrue,
          reason: line,
        );
      }
    });

    test('does not route session metadata URI as a media resource', () {
      expect(
        CastBridgeService.shouldRewriteHlsUriAttribute(
          '#EXT-X-SESSION-DATA:DATA-ID="com.example",URI="metadata.html"',
        ),
        isFalse,
      );
    });
  });


  group('Cast provider header routing', () {
    test('keeps credentials on the manifest origin', () {
      expect(
        CastBridgeService.shouldForwardSensitiveHeaders(
          source: Uri.parse('https://origin.example/master.m3u8'),
          target: Uri.parse('https://origin.example/segment.ts'),
          manifestHosts: <String>{},
        ),
        isTrue,
      );
    });

    test('forwards credentials to hosts explicitly referenced by HLS', () {
      expect(
        CastBridgeService.shouldForwardSensitiveHeaders(
          source: Uri.parse('https://origin.example/master.m3u8'),
          target: Uri.parse('https://cdn.example/segment.ts'),
          manifestHosts: <String>{'cdn.example'},
        ),
        isTrue,
      );
    });

    test('does not forward credentials to unreferenced third-party hosts', () {
      expect(
        CastBridgeService.shouldForwardSensitiveHeaders(
          source: Uri.parse('https://origin.example/master.m3u8'),
          target: Uri.parse('https://tracker.example/pixel'),
          manifestHosts: <String>{'cdn.example'},
        ),
        isFalse,
      );
    });
  });

  group('Cast media response validation', () {
    test('rejects HTML pages returned in place of media', () {
      expect(CastBridgeService.isHtmlMediaResponse('text/html'), isTrue);
      expect(CastBridgeService.isHtmlMediaResponse('text/html; charset=utf-8'), isTrue);
      expect(CastBridgeService.isHtmlMediaResponse('application/xhtml+xml'), isTrue);
    });

    test('allows valid media and playlist content types', () {
      for (final type in [
        'video/mp2t',
        'video/mp4',
        'application/octet-stream',
        'application/vnd.apple.mpegurl',
      ]) {
        expect(CastBridgeService.isHtmlMediaResponse(type), isFalse, reason: type);
      }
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
