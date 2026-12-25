import 'dart:convert';
import 'dart:io';

import 'package:cinesphere/core/services/diagnostic_service.dart';
import 'package:cinesphere/core/services/playback_buffer_config.dart';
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

const _masterWithTargetTie = '#EXTM3U\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=2560x1440\n'
    '1440p.m3u8\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=1280x720\n'
    '720p.m3u8\n';

const _masterAboveTarget = '#EXTM3U\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=9000000,RESOLUTION=2560x1440\n'
    '1440p.m3u8\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080\n'
    '1080p.m3u8\n';

void main() {
  setUp(() {
    StreamProxyService.instance.setQualityTarget(VideoQuality.auto);
    StreamProxyService.instance.setQualityPinned(false);
    StreamProxyService.instance.configureSlowRequestThreshold(
      const Duration(seconds: 2),
    );
  });
  tearDown(() {
    StreamProxyService.instance.setAudioTarget(null);
    StreamProxyService.instance.configureSlowRequestThreshold(
      const Duration(seconds: 2),
    );
  });

  test('StreamProxy resolves proxy URL and reconstructs segment URLs correctly',
      () async {
    final proxy = StreamProxyService.instance;
    const testUrl = 'https://birchandbloom.space/stream.m3u8';
    final proxyUrl =
        await proxy.start(testUrl, {'Referer': 'https://vidsrc.sh/'});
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
      req.response.headers.contentType =
          ContentType.parse('application/vnd.apple.mpegurl');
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
      req.response.headers.contentType =
          ContentType.parse('application/vnd.apple.mpegurl');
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

  test('fixed quality never selects a rendition above its target', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      req.response.headers.contentType =
          ContentType.parse('application/vnd.apple.mpegurl');
      req.response.write(_masterWithTargetTie);
      await req.response.close();
    });

    final proxy = StreamProxyService.instance;
    try {
      proxy.setQualityTarget(VideoQuality.fullHd1080);
      final proxyUrl = await proxy.start(
        'http://127.0.0.1:${upstream.port}/master.m3u8',
        const {},
      );
      final body = await http.read(Uri.parse(proxyUrl));
      expect(body, contains('RESOLUTION=1280x720'));
      expect(body, isNot(contains('RESOLUTION=2560x1440')));
    } finally {
      proxy.setQualityTarget(VideoQuality.auto);
      await proxy.stop();
      await upstream.close(force: true);
    }
  });

  test('fixed quality chooses the closest available rendition above target',
      () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      req.response.headers.contentType =
          ContentType.parse('application/vnd.apple.mpegurl');
      req.response.write(_masterAboveTarget);
      await req.response.close();
    });

    final proxy = StreamProxyService.instance;
    try {
      proxy.setQualityTarget(VideoQuality.hd720);
      final proxyUrl = await proxy.start(
        'http://127.0.0.1:${upstream.port}/master.m3u8',
        const {},
      );
      final body = await http.read(Uri.parse(proxyUrl));
      expect(body, contains('RESOLUTION=1920x1080'));
      expect(body, isNot(contains('RESOLUTION=2560x1440')));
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

  test('aggregates successful proxy requests without logging signed URLs',
      () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      req.response.add(List<int>.filled(128, 7));
      await req.response.close();
    });

    final proxy = StreamProxyService.instance;
    final diagnostics = DiagnosticService.instance;
    const secret = 'proxy-secret-token';
    proxy.configureSlowRequestThreshold(Duration.zero);
    final sourceUrl =
        'http://127.0.0.1:${upstream.port}/video.mp4?token=$secret';
    try {
      final proxyUrl = await proxy.start(sourceUrl, const {});
      final logsBeforeRequest = diagnostics.logs.length;
      final body = await http.read(Uri.parse(proxyUrl));
      expect(body.length, 128);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        diagnostics.logs
            .skip(logsBeforeRequest)
            .where((entry) =>
                entry.tag == 'StreamProxy' &&
                entry.message.contains('Slow media request'))
            .length,
        1,
      );
      expect(proxy.requestStats.totalRequests, 1);
      expect(proxy.requestStats.successfulRequests, 1);
      expect(proxy.requestStats.failedRequests, 0);
      expect(proxy.requestStats.slowRequests, 1);

      diagnostics.info('Test', 'Resolved signed source: $sourceUrl');
      expect(diagnostics.logs.last.message, contains('[URL redacted]'));
      expect(diagnostics.logs.last.message, isNot(contains(secret)));
      diagnostics.info('Test', 'Cookie: session=$secret');
      expect(diagnostics.logs.last.message, isNot(contains(secret)));

      await proxy.stop();
      expect(
        diagnostics.logs.any(
          (entry) =>
              entry.tag == 'StreamProxy' &&
              entry.message.contains('Proxy request summary') &&
              entry.message.contains('1 total, 1 successful'),
        ),
        isTrue,
      );
      expect(
        diagnostics.logs.every(
          (entry) =>
              !entry.message.contains(secret) &&
              !(entry.details?.contains(secret) ?? false),
        ),
        isTrue,
      );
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

  test(
      'StreamProxy decodes obfuscated .txt manifests and normalizes segment types',
      () async {
    const rawSeed = [
      86,
      82,
      132,
      178,
      234,
      93,
      156,
      216,
      222,
      68,
      110,
      37,
      115,
      52,
      99,
      18,
      159,
      22,
      49,
      115,
      77,
      91,
      187,
      73,
      74,
      71,
      15,
      77,
      48,
      204,
      58,
      69,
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

      final segOk = await http.get(Uri.parse(
          'http://127.0.0.1:${Uri.parse(proxyUrl).port}/http/127.0.0.1:${upstream.port}/seg_jpeg'));
      expect(segOk.statusCode, HttpStatus.ok);
      expect(segOk.headers['content-type'], 'video/mp4');

      final segHtml = await http.get(Uri.parse(
          'http://127.0.0.1:${Uri.parse(proxyUrl).port}/http/127.0.0.1:${upstream.port}/seg_html_err'));
      expect(segHtml.statusCode, HttpStatus.badGateway);
    } finally {
      await proxy.stop();
      await upstream.close(force: true);
    }
  });

  test('StreamProxy Auto mode keeps all variants and prioritizes 720p first',
      () async {
    const multiMaster = '#EXTM3U\n'
        '#EXT-X-VERSION:3\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=3840x2160\n'
        '2160p.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720\n'
        '720p.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=854x480\n'
        '480p.m3u8\n';

    final proxy = StreamProxyService.instance;
    proxy.setQualityTarget(VideoQuality.auto);
    try {
      final proxyUrl = await proxy.start(
        'https://cdn.example.com/master.m3u8',
        const {},
        initialManifest: multiMaster,
      );
      final body = await http.read(Uri.parse(proxyUrl));
      expect(body, contains('2160p.m3u8'));
      expect(body, contains('720p.m3u8'));
      expect(body, contains('480p.m3u8'));
      // 720p is ordered first for fast startup while retaining all variants.
      expect(body.indexOf('720p.m3u8'), lessThan(body.indexOf('2160p.m3u8')));
    } finally {
      await proxy.stop();
    }
  });

  test(
      'StreamProxy startLocalMedia serves offline HLS (.ts PNG strip) and MP4 byte ranges',
      () async {
    final tmpDir = Directory.systemTemp.createTempSync('proxy_local_test_');
    final proxy = StreamProxyService.instance;
    try {
      // 1. Offline HLS with disguised PNG prefix before 0x47 sync bytes
      final segBytes = List<int>.filled(10 + 376, 0)
        ..[0] = 0x89
        ..[1] = 0x50
        ..[10] = 0x47
        ..[198] = 0x47;
      await File('${tmpDir.path}/seg_0000.ts').writeAsBytes(segBytes);
      final m3u8File = File('${tmpDir.path}/index.m3u8');
      await m3u8File.writeAsString(
        '#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nseg_0000.ts\n#EXT-X-ENDLIST\n',
      );

      final hlsUrl = await proxy.startLocalMedia(m3u8File.path);
      expect(hlsUrl, endsWith('.m3u8'));
      final m3u8Res = await http.get(Uri.parse(hlsUrl));
      expect(m3u8Res.statusCode, HttpStatus.ok);
      expect(m3u8Res.body, contains('seg_0000.ts'));

      final segUrl = hlsUrl.replaceFirst('stream.m3u8', 'seg_0000.ts');
      final segRes = await http.get(Uri.parse(segUrl));
      expect(segRes.statusCode, HttpStatus.ok);
      expect(segRes.headers['content-type'], 'video/mp2t');
      expect(segRes.bodyBytes.length, 376);
      expect(segRes.bodyBytes.first, 0x47);
      await proxy.stop();

      // 2. Offline MP4 byte-range support
      final mp4File = File('${tmpDir.path}/movie.mp4');
      await mp4File.writeAsBytes(List<int>.generate(1024, (i) => i & 0xFF));
      final mp4Url = await proxy.startLocalMedia(mp4File.path);
      expect(mp4Url, endsWith('.mp4'));
      final req = await HttpClient().getUrl(Uri.parse(mp4Url));
      req.headers.set('Range', 'bytes=100-199');
      final resp = await req.close();
      expect(resp.statusCode, HttpStatus.partialContent);
      expect(resp.headers.value('content-range'), 'bytes 100-199/1024');
      final slice = await resp.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(slice.length, 100);
      expect(slice.first, 100);
    } finally {
      await proxy.stop();
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    }
  });

  test('local HLS proxy preserves encrypted TS segment bytes', () async {
    final tmpDir = Directory.systemTemp.createTempSync('proxy_encrypted_hls_');
    final proxy = StreamProxyService.instance;
    try {
      final encryptedBytes = List<int>.filled(400, 0x33)
        ..[10] = 0x47
        ..[198] = 0x47;
      final playlist = File('${tmpDir.path}/index.m3u8');
      await playlist.writeAsString(
        '#EXTM3U\n'
        '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
        '#EXTINF:4.0,\n'
        'encrypted.ts\n'
        '#EXT-X-ENDLIST\n',
      );
      await File('${tmpDir.path}/encrypted.ts').writeAsBytes(encryptedBytes);

      final url = await proxy.startLocalMedia(playlist.path);
      final segmentUrl = url.replaceFirst('stream.m3u8', 'encrypted.ts');
      final response = await http.get(Uri.parse(segmentUrl));

      expect(response.statusCode, HttpStatus.ok);
      expect(response.bodyBytes, encryptedBytes);
    } finally {
      await proxy.stop();
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    }
  });

  test('pinned quality keeps reading ahead even when throughput measures low',
      () async {
    const segCount = 6;
    final hits = <String, int>{};
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((req) async {
      final path = req.uri.path;
      hits[path] = (hits[path] ?? 0) + 1;
      if (path.endsWith('.m3u8')) {
        req.response.headers.contentType =
            ContentType.parse('application/vnd.apple.mpegurl');
        final buffer = StringBuffer(
            '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n');
        for (var i = 0; i < segCount; i++) {
          buffer.write('#EXTINF:6.0,\nseg$i.ts\n');
        }
        buffer.write('#EXT-X-ENDLIST\n');
        req.response.write(buffer.toString());
        await req.response.close();
        return;
      }
      // Slow enough that the measured throughput lands far below the thresholds
      // the un-pinned neighbour prefetch bails out on — so a read-ahead here can
      // only come from the pinned path.
      await Future<void>.delayed(const Duration(milliseconds: 120));
      req.response.headers.contentType = ContentType.parse('video/mp2t');
      req.response.add(List<int>.filled(2000, 7));
      await req.response.close();
    });

    final proxy = StreamProxyService.instance;
    try {
      proxy.configureBuffer(PlaybackBufferConfig.vod);
      proxy.setQualityPinned(true);
      final proxyUrl = await proxy.start(
        'http://127.0.0.1:${upstream.port}/master.m3u8',
        const {},
      );
      final port = Uri.parse(proxyUrl).port;
      String viaProxy(String upstreamPath) =>
          'http://127.0.0.1:$port/http/127.0.0.1:${upstream.port}$upstreamPath';

      // Learn the segment list (media playlist), then play the first segment.
      await http.read(Uri.parse(viaProxy('/720p.m3u8')));
      await http.read(Uri.parse(viaProxy('/seg0.ts')));

      // The rest of the playlist should be pulled ahead of the playhead.
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      bool pulledAhead() {
        for (var i = 1; i < segCount; i++) {
          if ((hits['/seg$i.ts'] ?? 0) == 0) return false;
        }
        return true;
      }

      while (DateTime.now().isBefore(deadline) && !pulledAhead()) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      for (var i = 1; i < segCount; i++) {
        expect(hits['/seg$i.ts'] ?? 0, greaterThan(0),
            reason: 'expected read-ahead for seg$i.ts');
      }
    } finally {
      proxy.setQualityPinned(false);
      await proxy.stop();
      await upstream.close(force: true);
    }
  });
}
