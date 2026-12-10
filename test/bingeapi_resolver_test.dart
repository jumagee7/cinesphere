import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cinesphere/core/services/bingeapi_resolver_service.dart';
import 'package:cinesphere/core/services/settings_service.dart';
import 'package:cinesphere/core/services/stream_resolver_service.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('BingeApiResolverService decrypts BBCrypto AES-CTR-SHA256 payload', () {
    const ticket = 'test-ticket-123';
    final key = BingeApiResolverService.deriveKey(ticket);

    final iv = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
    final payload = {'ok': true, 'url': 'https://cdn.example/master.m3u8'};
    final plain = utf8.encode(jsonEncode(payload));
    final cipher = Uint8List(plain.length);

    var counter = 0;
    for (var offset = 0; offset < plain.length; offset += 32) {
      final input = Uint8List(key.length + iv.length + 4);
      input.setAll(0, key);
      input.setAll(key.length, iv);
      final ctr = key.length + iv.length;
      input[ctr] = (counter >> 24) & 0xFF;
      input[ctr + 1] = (counter >> 16) & 0xFF;
      input[ctr + 2] = (counter >> 8) & 0xFF;
      input[ctr + 3] = counter & 0xFF;
      final pad = sha256.convert(input).bytes;
      final n = (plain.length - offset) > 32 ? 32 : (plain.length - offset);
      for (var j = 0; j < n; j++) {
        cipher[offset + j] = plain[offset + j] ^ pad[j];
      }
      counter++;
    }

    final enc = base64Url
        .encode(Uint8List.fromList([...iv, ...cipher]))
        .replaceAll('=', '');

    final decrypted = BingeApiResolverService.decryptPayload(enc, key);
    expect(decrypted, isNotNull);
    expect(decrypted!['ok'], isTrue);
    expect(decrypted['url'], 'https://cdn.example/master.m3u8');
  });

  test('BingeApiResolverService detects and rewrites obfuscated .m3u8 URLs',
      () {
    const hosts = ['brewerynearyou.cfd', '9199c425.uda7w02y.workers.dev'];
    const url = 'https://9199c425.uda7w02y.workers.dev/abc/master.m3u8?r=xyz';

    expect(BingeApiResolverService.isObfuscatedManifestUrl(url, hosts), isTrue);
    expect(
      BingeApiResolverService.rewriteObfuscatedManifestUrl(url),
      'https://9199c425.uda7w02y.workers.dev/abc/master.txt?r=xyz',
    );
    expect(
      BingeApiResolverService.isObfuscatedManifestUrl(
        'https://brewerynearyou.cfd/seg.html?t=1',
        hosts,
      ),
      isFalse,
    );
  });

  test('StreamManifestUtils distinguishes HLS manifests from HTML pages', () {
    expect(StreamManifestUtils.isValidHlsManifest('#EXTM3U\n#EXT-X-VERSION:3'),
        isTrue);
    expect(
        StreamManifestUtils.isValidHlsManifest('<!DOCTYPE html><html></html>'),
        isFalse);
    expect(StreamManifestUtils.looksLikeHtml('  <!doctype html><html></html>'),
        isTrue);
    expect(
      StreamManifestUtils.bytesLookLikeHtml(
          utf8.encode('<!DOCTYPE html><html>Forbidden</html>')),
      isTrue,
    );
    expect(
      StreamManifestUtils.bytesLookLikeHtml([0x47, 0x40, 0x11, 0x10]),
      isFalse,
    );
  });

  test(
      'BingeApiResolverService rejects mismatched title or IMDb ID from player config',
      () {
    expect(
      BingeApiResolverService.matchesExpectedMetadata(
        expectedTitle: 'Breeder',
        expectedImdbId: 'tt11003228',
        actualTitle: 'Breeder',
        actualImdbId: 'tt11003228',
      ),
      isTrue,
    );
    expect(
      BingeApiResolverService.matchesExpectedMetadata(
        expectedTitle: 'Breeder',
        expectedImdbId: 'tt11003228',
        actualTitle: 'Spurlos in Marseille',
        actualImdbId: 'tt10340648',
      ),
      isFalse,
    );
    expect(
      BingeApiResolverService.matchesExpectedMetadata(
        expectedTitle: 'Breeder',
        actualTitle: 'Some Other Movie',
      ),
      isFalse,
    );
  });

  test(
      'BingeAPI prefers the best server at or below the requested download quality',
      () {
    final servers = [
      {'label': '4K server', 'quality': '2160p'},
      {'label': '1080p server', 'quality': '1080p'},
      {'label': '720p server', 'quality': '720p'},
      {'label': 'unknown server'},
    ];

    final ordered = BingeApiResolverService.orderServersForQuality(
      servers,
      VideoQuality.fullHd1080,
    );

    expect(ordered.map((server) => server['label']), [
      '1080p server',
      '720p server',
      '4K server',
      'unknown server',
    ]);

    final highest = BingeApiResolverService.orderServersForQuality(
      servers,
      VideoQuality.highest,
    );
    expect(highest.map((server) => server['label']), [
      '4K server',
      '1080p server',
      '720p server',
      'unknown server',
    ]);
  });

  test('fixed-quality playback returns the first usable server by priority',
      () async {
    final highestPriority = Completer<ResolvedStream?>();
    final lowerPriority = Completer<ResolvedStream?>();
    const lowerStream = ResolvedStream(url: 'https://media.example/lower.m3u8');

    final result = BingeApiResolverService.firstUsableInPriorityOrder([
      () => highestPriority.future,
      () => lowerPriority.future,
    ]);

    lowerPriority.complete(lowerStream);
    await Future<void>.delayed(Duration.zero);
    highestPriority.complete(null);
    expect(await result, same(lowerStream));
  });

  test('fixed-quality playback does not wait for lower-priority probes',
      () async {
    final lowerPriority = Completer<ResolvedStream?>();
    const preferredStream =
        ResolvedStream(url: 'https://media.example/preferred.m3u8');

    final result = BingeApiResolverService.firstUsableInPriorityOrder([
      () async => preferredStream,
      () => lowerPriority.future,
    ]);

    expect(await result, same(preferredStream));
    lowerPriority.complete(null);
  });

  test('camera-copy detection uses explicit release metadata, not resolution',
      () {
    expect(
      StreamSourceClassifier.isCameraCopy([
        {'release_name': 'Some.Movie.CAMRip.1080p'},
      ]),
      isTrue,
    );
    expect(
      StreamSourceClassifier.isCameraCopy([
        {'source_type': 'HDTS'},
      ]),
      isTrue,
    );
    expect(
      StreamSourceClassifier.isCameraCopy([
        {'quality': '1080p', 'label': 'Yildun'},
        {'title': 'Camera Obscura'},
        {'release': 'Campaign'},
      ]),
      isFalse,
    );
  });
}
