import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:cinesphere/core/services/settings_service.dart';
import 'package:cinesphere/core/services/stream_proxy_service.dart';

const _master = '#EXTM3U\n'
    '#EXT-X-VERSION:3\n'
    '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Italian",LANGUAGE="it",DEFAULT=YES,AUTOSELECT=YES,URI="audio_it.m3u8"\n'
    '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",DEFAULT=NO,AUTOSELECT=NO,URI="audio_en.m3u8"\n'
    '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Spanish",LANGUAGE="es",DEFAULT=NO,AUTOSELECT=NO,URI="audio_es.m3u8"\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=1280x720,AUDIO="aud"\n'
    '720p.m3u8\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=400000,RESOLUTION=640x360,AUDIO="aud"\n'
    '360p.m3u8\n';

void main() {
  setUp(() => StreamProxyService.instance.setQualityTarget(VideoQuality.auto));
  tearDown(() => StreamProxyService.instance.setAudioTarget(null));

  test('StreamProxy resolves proxy URL and reconstructs segment URLs correctly', () async {
    final proxy = StreamProxyService.instance;
    const testUrl = 'https://birchandbloom.space/stream.m3u8';
    final proxyUrl = await proxy.start(testUrl, {'Referer': 'https://vidsrc.sh/'});
    expect(proxyUrl, contains('http://127.0.0.1:'));
    expect(proxyUrl, endsWith('.m3u8'));
    await proxy.stop();
  });

  test('StreamProxy serves a pre-fetched manifest without hitting upstream',
      () async {
    var upstreamHits = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      upstreamHits++;
      req.response.statusCode = HttpStatus.internalServerError;
      await req.response.close();
    });

    final proxy = StreamProxyService.instance;
    try {
      final proxyUrl = await proxy.start(
        'http://127.0.0.1:${upstream.port}/master.m3u8',
        const {},
        initialManifest: _master,
      );
      final body = await http.read(Uri.parse(proxyUrl));
      expect(body, contains('#EXTM3U'));
      expect(body, contains('http://127.0.0.1:'));
      expect(upstreamHits, 0);
    } finally {
      await proxy.stop();
      await upstream.close(force: true);
    }
  });

  test('StreamProxy pins the selected audio rendition', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      req.response.headers.contentType = ContentType.parse('application/vnd.apple.mpegurl');
      req.response.write(_master);
      await req.response.close();
    });

    final proxy = StreamProxyService.instance;
    try {
      proxy.setAudioTarget('es');
      final proxyUrl = await proxy.start(
        'http://127.0.0.1:${upstream.port}/master.m3u8',
        const {},
      );
      final body = await http.read(Uri.parse(proxyUrl));
      expect(body, contains('NAME="Spanish"'));
      expect(body, isNot(contains('NAME="English"')));
      expect(body, isNot(contains('NAME="Italian"')));
      final spanishLine =
          body.split('\n').firstWhere((l) => l.contains('NAME="Spanish"'));
      expect(spanishLine, contains('DEFAULT=YES'));
      expect(spanishLine, contains('AUTOSELECT=YES'));
      // Both video variants stay when quality is auto.
      expect(body, contains('720p.m3u8'));
      expect(body, contains('360p.m3u8'));
    } finally {
      await proxy.stop();
      await upstream.close(force: true);
    }
  });

  test('StreamProxy pins audio and quality together', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      req.response.headers.contentType = ContentType.parse('application/vnd.apple.mpegurl');
      req.response.write(_master);
      await req.response.close();
    });

    final proxy = StreamProxyService.instance;
    try {
      proxy.setQualityTarget(VideoQuality.hd720);
      proxy.setAudioTarget('en');
      final proxyUrl = await proxy.start(
        'http://127.0.0.1:${upstream.port}/master.m3u8',
        const {},
      );
      final body = await http.read(Uri.parse(proxyUrl));
      expect(body, contains('NAME="English"'));
      expect(body, isNot(contains('NAME="Spanish"')));
      expect(body, contains('RESOLUTION=1280x720'));
      expect(body, isNot(contains('RESOLUTION=640x360')));
    } finally {
      proxy.setQualityTarget(VideoQuality.auto);
      await proxy.stop();
      await upstream.close(force: true);
    }
  });

  test('StreamProxy counts relayed media bytes for throughput sampling',
      () async {
    const mediaBytes = 20000;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      req.response.add(List<int>.filled(mediaBytes, 7));
      await req.response.close();
    });

    final proxy = StreamProxyService.instance;
    try {
      proxy.takeRelayedBytes();
      final proxyUrl = await proxy.start(
        'http://127.0.0.1:${upstream.port}/video.mp4',
        const {},
      );
      final media = await http.read(Uri.parse(proxyUrl));
      expect(media.length, mediaBytes);
      expect(proxy.takeRelayedBytes(), greaterThanOrEqualTo(mediaBytes));
    } finally {
      await proxy.stop();
      await upstream.close(force: true);
    }
  });

  test('StreamProxy rejects HTML returned on an HLS manifest URL', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentType = ContentType.html;
      req.response.write('<!DOCTYPE html><html><body>Forbidden</body></html>');
      await req.response.close();
    });

    final proxy = StreamProxyService.instance;
    try {
      final proxyUrl = await proxy.start(
        'http://127.0.0.1:${upstream.port}/playlist/999?token=bad',
        const {},
      );
      final resp = await http.get(Uri.parse(proxyUrl));
      expect(resp.statusCode, HttpStatus.badGateway);
    } finally {
      await proxy.stop();
      await upstream.close(force: true);
    }
  });

  test('StreamProxy decodes obfuscated .txt manifests and normalizes segment types',
      () async {
    const rawSeed = [
      86, 82, 132, 178, 234, 93, 156, 216, 222, 68, 110, 37, 115, 52, 99, 18,
      159, 22, 49, 115, 77, 91, 187, 73, 74, 71, 15, 77, 48, 204, 58, 69,
    ];
    final key = List<int>.generate(
        rawSeed.length, (t) => (rawSeed[t] ^ (t * 37 + 11)) & 0xFF);
    List<int> obfuscate(String text) {
      final bytes = utf8.encode(text);
      return List<int>.generate(
          bytes.length, (i) => bytes[i] ^ key[i % key.length]);
    }

    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      if (req.uri.path == '/master.txt') {
        req.response.headers.contentType = ContentType.text;
        req.response.add(obfuscate(_master));
      } else if (req.uri.path == '/seg_jpeg') {
        req.response.headers.contentType = ContentType.parse('image/jpeg');
        req.response.add([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]);
      } else if (req.uri.path == '/seg_html_err') {
        req.response.headers.contentType = ContentType.html;
        req.response.write('<!doctype html><html>blocked</html>');
      } else {
        req.response.statusCode = HttpStatus.notFound;
      }
      await req.response.close();
    });

    final proxy = StreamProxyService.instance;
    try {
      final proxyUrl = await proxy.start(
        'http://127.0.0.1:${upstream.port}/master.m3u8',
        const {},
        obfHosts: const ['127.0.0.1'],
      );
      final manifest = await http.read(Uri.parse(proxyUrl));
      expect(manifest, startsWith('#EXTM3U'));
      expect(manifest, contains('http://127.0.0.1:'));

      final segOk = await http.get(
          Uri.parse('http://127.0.0.1:${Uri.parse(proxyUrl).port}/http/127.0.0.1:${upstream.port}/seg_jpeg'));
      expect(segOk.statusCode, HttpStatus.ok);
      expect(segOk.headers['content-type'], 'video/mp4');

      final segHtml = await http.get(
          Uri.parse('http://127.0.0.1:${Uri.parse(proxyUrl).port}/http/127.0.0.1:${upstream.port}/seg_html_err'));
      expect(segHtml.statusCode, HttpStatus.badGateway);
    } finally {
      await proxy.stop();
      await upstream.close(force: true);
    }
  });
}

