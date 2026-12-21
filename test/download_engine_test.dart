import 'dart:convert';
import 'dart:io';

import 'package:cinesphere/core/services/download_engine.dart';
import 'package:cinesphere/core/services/settings_service.dart';
import 'package:encrypt/encrypt.dart' as encrypt_pkg;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _master = '''#EXTM3U
#EXT-X-VERSION:3
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="/audio.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e",AUDIO="audio"
/360p.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=1280x720,CODECS="avc1.4d401f",AUDIO="audio",SUBTITLES="subs"
/720p.m3u8
''';

const _masterWithTargetTie = '''#EXTM3U
#EXT-X-VERSION:3
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=2560x1440
/1440p.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=1280x720
/720p.m3u8
''';

const _masterAboveTarget = '''#EXTM3U
#EXT-X-VERSION:3
#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=2560x1440
/1440p.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=3500000,RESOLUTION=1920x1080
/1080p.m3u8
''';

const _playlist360p = '''#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:4
#EXT-X-KEY:METHOD=AES-128,URI="/key.bin",IV=0x0123456789ABCDEF0123456789ABCDEF
#EXTINF:4.0,
/v360_0.ts
#EXTINF:4.0,
/v360_1.ts
#EXT-X-ENDLIST
''';

const _playlist720p = '''#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:4
#EXT-X-KEY:METHOD=AES-128,URI="/key.bin",IV=0x0123456789ABCDEF0123456789ABCDEF
#EXTINF:4.0,
/v720_0.ts
#EXTINF:4.0,
/v720_1.ts
#EXT-X-ENDLIST
''';

const _audio = '''#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:4
#EXT-X-KEY:METHOD=AES-128,URI="/audio_key.bin",IV=0x0123456789ABCDEF0123456789ABCDEF
#EXTINF:4.0,
/a0.ts
#EXT-X-ENDLIST
''';

const _ranged = '''#EXTM3U
#EXT-X-VERSION:4
#EXT-X-TARGETDURATION:4
#EXTINF:4.0,
#EXT-X-BYTERANGE:5@0
/range.ts
#EXTINF:4.0,
#EXT-X-BYTERANGE:5@5
/range.ts
#EXT-X-ENDLIST
''';

class _Server {
  late final HttpServer _server;

  /// Requests served per path, reset by tests that count refetches.
  final Map<String, int> hits = {};

  /// Paths that answer 500 on their next request (one-shot failure).
  final Set<String> failNext = {};

  String get base => 'http://127.0.0.1:${_server.port}';

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((req) async {
      try {
        final path = req.uri.path;
        hits[path] = (hits[path] ?? 0) + 1;
        if (failNext.remove(path)) {
          req.response.statusCode = HttpStatus.internalServerError;
          await req.response.close();
          return;
        }
        if (path == '/master.m3u8') return await _write(req, _master);
        if (path == '/master_target_tie.m3u8') {
          return await _write(req, _masterWithTargetTie);
        }
        if (path == '/master_above_target.m3u8') {
          return await _write(req, _masterAboveTarget);
        }
        if (path == '/obf_master.txt' ||
            path == '/720p.txt' ||
            path == '/audio.txt') {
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
          final source = path == '/obf_master.txt'
              ? _master
              : (path == '/720p.txt' ? _playlist720p : _audio);
          final plain = utf8.encode(source);
          final xorBytes = List<int>.generate(
              plain.length, (i) => plain[i] ^ key[i % key.length]);
          req.response.headers.contentType = ContentType.text;
          req.response.add(xorBytes);
          await req.response.close();
          return;
        }
        if (path == '/html_page') {
          req.response.headers.contentType = ContentType.html;
          req.response
              .write('<!DOCTYPE html><html><body>Not a video</body></html>');
          await req.response.close();
          return;
        }
        if (path == '/360p.m3u8') return await _write(req, _playlist360p);
        if (path == '/720p.m3u8') return await _write(req, _playlist720p);
        if (path == '/1080p.m3u8') return await _write(req, _playlist720p);
        if (path == '/1440p.m3u8') return await _write(req, _playlist720p);
        if (path == '/audio.m3u8') return await _write(req, _audio);
        if (path == '/ranged.m3u8') return await _write(req, _ranged);
        if (path == '/key.bin') return await _bytes(req, List.filled(16, 7));
        if (path == '/audio_key.bin') {
          return await _bytes(req, List.filled(16, 9));
        }
        if (path == '/v360_0.ts') {
          return await _bytes(req, utf8.encode('V360-0'));
        }
        if (path == '/v360_1.ts') {
          return await _bytes(req, utf8.encode('V360-1'));
        }
        if (path == '/v720_0.ts') {
          return await _bytes(req, utf8.encode('V720-0'));
        }
        if (path == '/v720_1.ts') {
          return await _bytes(req, utf8.encode('V720-1'));
        }
        if (path == '/a0.ts') return await _bytes(req, utf8.encode('AUDIO-0'));
        if (path == '/range.ts') {
          const body = 'AAAAABBBBBCCCCC';
          final range = req.headers.value('range');
          if (range != null) {
            final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
            if (m != null) {
              final start = int.parse(m.group(1)!);
              final end = int.parse(m.group(2)!);
              final slice = utf8.encode(body).sublist(start, end + 1);
              req.response.statusCode = HttpStatus.partialContent;
              return await _bytes(req, slice);
            }
          }
          return await _bytes(req, utf8.encode(body));
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      } catch (_) {
        // Client aborted early during the HLS sniff; nothing to do.
      }
    });
  }

  Future<void> _write(HttpRequest req, String body) async {
    req.response.headers.contentType =
        ContentType('application', 'vnd.apple.mpegurl');
    req.response.write(body);
    await req.response.close();
  }

  Future<void> _bytes(HttpRequest req, List<int> bytes) async {
    req.response.headers.contentType = ContentType('video', 'mp2t');
    req.response.add(bytes);
    await req.response.close();
  }

  Future<void> stop() => _server.close(force: true);
}

Future<List<DownloadProgressUpdate>> _download(
  _Server server,
  String path, {
  required String dir,
  required VideoQuality quality,
}) async {
  final updates = <DownloadProgressUpdate>[];
  final saved = await DownloadEngine.downloadStreamWithProgress(
    id: 'test',
    title: 'Test Movie',
    streamUrl: '${server.base}$path',
    quality: quality,
    headers: null,
    onProgress: updates.add,
    isCancelledOrPaused: () => false,
    showNotification: false,
    overrideDir: dir,
  );
  expect(saved, '$dir/index.m3u8');
  return updates;
}

void main() {
  late _Server server;
  late Directory tempDir;

  setUp(() async {
    server = _Server();
    await server.start();
    tempDir = Directory.systemTemp.createTempSync('cinesphere_dl_test_');
  });

  tearDown(() async {
    await server.stop();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('downloads the matching variant plus its separate audio rendition',
      () async {
    final updates = await _download(server, '/master.m3u8',
        dir: tempDir.path, quality: VideoQuality.hd720);

    expect(updates, isNotEmpty);
    expect(updates.last.progress, 1.0);
    expect(File('${tempDir.path}/index.m3u8').existsSync(), isTrue);
    expect(
      Directory(tempDir.path)
          .listSync()
          .whereType<File>()
          .where((file) => file.path.toLowerCase().endsWith('.mp4')),
      isEmpty,
    );

    final master = File('${tempDir.path}/index.m3u8').readAsStringSync();
    expect(master, contains('URI="audio.m3u8"'));
    expect(master, contains('AUDIO="audio"'));
    expect(master, contains('video.m3u8'));
    expect(master, contains('RESOLUTION=1280x720'));
    expect(master, isNot(contains('SUBTITLES')));
    expect(master, isNot(contains('CLOSED-CAPTIONS')));

    final video = File('${tempDir.path}/video.m3u8').readAsStringSync();
    expect(video, contains('URI="v_key_0.bin"'));
    expect(video, contains('v_seg_0000.ts'));
    expect(video, contains('v_seg_0001.ts'));
    expect(video, contains('IV=0x0123456789ABCDEF0123456789ABCDEF'));

    final audio = File('${tempDir.path}/audio.m3u8').readAsStringSync();
    expect(audio, contains('URI="a_key_0.bin"'));
    expect(audio, contains('a_seg_0000.ts'));

    expect(File('${tempDir.path}/v_key_0.bin').lengthSync(), 16);
    expect(File('${tempDir.path}/a_key_0.bin').lengthSync(), 16);

    // The 720p variant was chosen, and the audio track was fetched.
    expect(File('${tempDir.path}/v_seg_0000.ts').readAsStringSync(), 'V720-0');
    expect(File('${tempDir.path}/v_seg_0001.ts').readAsStringSync(), 'V720-1');
    expect(File('${tempDir.path}/a_seg_0000.ts').readAsStringSync(), 'AUDIO-0');
  });

  test('does not exceed the selected quality when equally close variants exist',
      () async {
    await _download(
      server,
      '/master_target_tie.m3u8',
      dir: tempDir.path,
      quality: VideoQuality.fullHd1080,
    );

    final master = File('${tempDir.path}/index.m3u8').readAsStringSync();
    expect(master, contains('RESOLUTION=1280x720'));
    expect(master, isNot(contains('RESOLUTION=2560x1440')));
    expect(server.hits['/720p.m3u8'], 1);
    expect(server.hits['/1440p.m3u8'] ?? 0, 0);
  });

  test('chooses the closest available variant when all exceed the preference',
      () async {
    await _download(
      server,
      '/master_above_target.m3u8',
      dir: tempDir.path,
      quality: VideoQuality.hd720,
    );

    final master = File('${tempDir.path}/index.m3u8').readAsStringSync();
    expect(master, contains('RESOLUTION=1920x1080'));
    expect(master, isNot(contains('RESOLUTION=2560x1440')));
    expect(server.hits['/1080p.m3u8'], 1);
    expect(server.hits['/1440p.m3u8'] ?? 0, 0);
  });

  test('honours HTTP byte ranges as standalone local segments', () async {
    await _download(server, '/ranged.m3u8',
        dir: tempDir.path, quality: VideoQuality.auto);

    final video = File('${tempDir.path}/video.m3u8').readAsStringSync();
    expect(video, isNot(contains('#EXT-X-BYTERANGE')));
    expect(video, contains('v_seg_0000.ts'));
    expect(video, contains('v_seg_0001.ts'));

    expect(File('${tempDir.path}/v_seg_0000.ts').readAsStringSync(), 'AAAAA');
    expect(File('${tempDir.path}/v_seg_0001.ts').readAsStringSync(), 'BBBBB');
  });

  test('retries a segment that fails once', () async {
    server.failNext.add('/v720_1.ts');

    final updates = await _download(server, '/master.m3u8',
        dir: tempDir.path, quality: VideoQuality.hd720);

    expect(updates.last.progress, 1.0);
    expect(File('${tempDir.path}/v_seg_0001.ts').readAsStringSync(), 'V720-1');
    expect(server.hits['/v720_1.ts'], 2);
  });

  test('resuming reuses staged segments instead of refetching them', () async {
    await _download(server, '/master.m3u8',
        dir: tempDir.path, quality: VideoQuality.hd720);
    server.hits.clear();

    await _download(server, '/master.m3u8',
        dir: tempDir.path, quality: VideoQuality.hd720);

    expect(server.hits['/v720_0.ts'] ?? 0, 0);
    expect(server.hits['/v720_1.ts'] ?? 0, 0);
    expect(server.hits['/a0.ts'] ?? 0, 0);
    // The playlists still have to be read to know the staged set is current.
    expect(server.hits['/720p.m3u8'], greaterThan(0));
    expect(server.hits['/audio.m3u8'], greaterThan(0));
  });

  test('a different playlist drops stale staged segments', () async {
    await _download(server, '/master.m3u8',
        dir: tempDir.path, quality: VideoQuality.hd720);
    expect(File('${tempDir.path}/v_seg_0000.ts').readAsStringSync(), 'V720-0');

    await _download(server, '/360p.m3u8',
        dir: tempDir.path, quality: VideoQuality.hd720);

    expect(File('${tempDir.path}/v_seg_0000.ts').readAsStringSync(), 'V360-0');
  });

  test('finished files mirror the in-app Movies and Series folders', () {
    const base = '/sdcard/Download/Vyro';
    expect(
      DownloadEngine.downloadPathIn(base, id: '42', title: 'Dune: Part Two'),
      '$base/Movies/Dune Part Two.mp4',
    );
    expect(
      DownloadEngine.downloadPathIn(
        base,
        id: '7',
        title: 'Carrie',
        seriesName: 'Carrie',
        season: 1,
        episode: 9,
        episodeTitle: 'The End',
      ),
      '$base/Series/Carrie/Season 1/Carrie - S01E09 - The End.mp4',
    );
  });

  test('episodes stage beside their file, movies stage out of the flat list',
      () {
    const base = '/sdcard/Download/Vyro';
    expect(
      DownloadEngine.hlsStagingDirIn(
        base,
        id: '7',
        title: 'Carrie',
        seriesName: 'Carrie',
        season: 1,
        episode: 9,
        episodeTitle: 'The End',
      ),
      '$base/Series/Carrie/Season 1/Carrie - S01E09 - The End',
    );
    expect(
      DownloadEngine.hlsStagingDirIn(base, id: '42', title: 'Heat'),
      '$base/.staging/Heat',
    );
  });

  test('savedMediaBytes reports the size of a single finished file', () async {
    final file = File('${tempDir.path}/movie.mp4')
      ..writeAsBytesSync(List<int>.filled(2048, 1));

    expect(await DownloadEngine.savedMediaBytes(file.path), 2048);
  });

  test('savedMediaBytes counts the whole folder behind a staged playlist',
      () async {
    final dir = Directory('${tempDir.path}/Heat')..createSync();
    File('${dir.path}/video.m3u8').writeAsStringSync('#EXTM3U');
    File('${dir.path}/v_seg_0000.ts')
        .writeAsBytesSync(List<int>.filled(1024, 1));

    final bytes =
        await DownloadEngine.savedMediaBytes('${dir.path}/video.m3u8');
    expect(bytes, 1031);
  });

  test('rejects HTML responses instead of saving them as a video file',
      () async {
    await expectLater(
      DownloadEngine.downloadStreamWithProgress(
        id: 'html_test',
        title: 'Bad Stream',
        streamUrl: '${server.base}/html_page',
        quality: VideoQuality.hd720,
        headers: null,
        onProgress: (_) {},
        isCancelledOrPaused: () => false,
        showNotification: false,
        overrideDir: tempDir.path,
      ),
      throwsA(isA<Exception>()),
    );
  });

  test('downloads XOR-obfuscated .txt manifests on obfHosts', () async {
    final updates = <DownloadProgressUpdate>[];
    final saved = await DownloadEngine.downloadStreamWithProgress(
      id: 'obf_test',
      title: 'Obf Movie',
      streamUrl: '${server.base}/obf_master.m3u8',
      quality: VideoQuality.hd720,
      headers: null,
      obfHosts: const ['127.0.0.1'],
      onProgress: updates.add,
      isCancelledOrPaused: () => false,
      showNotification: false,
      overrideDir: tempDir.path,
    );
    expect(saved, '${tempDir.path}/index.m3u8');
    expect(updates.last.progress, 1.0);
    expect(File('${tempDir.path}/v_seg_0000.ts').readAsStringSync(), 'V720-0');
  });

  test(
      'concatSegmentsForMux decrypts AES-128 segments (explicit and sequence IV)',
      () async {
    final keyBytes = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
    File('${tempDir.path}/key_0.bin').writeAsBytesSync(keyBytes);

    final plain0 = Uint8List(376);
    plain0[0] = 0x47;
    plain0[188] = 0x47;
    for (var i = 1; i < 188; i++) {
      plain0[i] = (i * 3) & 0xFF;
      plain0[188 + i] = (i * 5) & 0xFF;
    }
    final plain1 = Uint8List(188);
    plain1[0] = 0x47;
    for (var i = 1; i < 188; i++) {
      plain1[i] = (i * 7) & 0xFF;
    }

    const explicitIvHex = '0x00112233445566778899AABBCCDDEEFF';
    final iv0 = DownloadEngine.parseHexIv(explicitIvHex, 0);
    final iv1 = DownloadEngine.parseHexIv(null, 5);

    final encrypter = encrypt_pkg.Encrypter(
      encrypt_pkg.AES(encrypt_pkg.Key(keyBytes), mode: encrypt_pkg.AESMode.cbc),
    );
    final cipher0 =
        encrypter.encryptBytes(plain0, iv: encrypt_pkg.IV(iv0)).bytes;
    final cipher1 =
        encrypter.encryptBytes(plain1, iv: encrypt_pkg.IV(iv1)).bytes;

    File('${tempDir.path}/s0.ts').writeAsBytesSync(cipher0);
    File('${tempDir.path}/s1.ts').writeAsBytesSync(cipher1);

    final outPath = '${tempDir.path}/out.ts';
    await DownloadEngine.concatSegmentsForMux(
      destPath: outPath,
      hlsDir: tempDir.path,
      segments: const [
        (
          localName: 's0.ts',
          keyLocalName: 'key_0.bin',
          ivHex: explicitIvHex,
          mediaSequence: 0,
        ),
        (
          localName: 's1.ts',
          keyLocalName: 'key_0.bin',
          ivHex: null,
          mediaSequence: 5,
        ),
      ],
    );

    final combined = File(outPath).readAsBytesSync();
    expect(combined, [...plain0, ...plain1]);
  });

  test('stripLeadingNonTsSync strips CDN fake header while preserving fMP4',
      () {
    final tsPkt = Uint8List(386);
    // 10 fake PNG/garbage bytes before 2x188-byte MPEG-TS packets
    tsPkt[0] = 0x89;
    tsPkt[1] = 0x50;
    tsPkt[10] = 0x47;
    tsPkt[198] = 0x47;
    final stripped = DownloadEngine.stripLeadingNonTsSync(tsPkt);
    expect(stripped.length, 376);
    expect(stripped[0], 0x47);
    expect(stripped[188], 0x47);

    final fmp4 = Uint8List.fromList([
      0x00, 0x00, 0x00, 0x18,
      0x66, 0x74, 0x79, 0x70, // 'ftyp'
      0x69, 0x73, 0x6F, 0x6D,
    ]);
    expect(DownloadEngine.stripLeadingNonTsSync(fmp4), fmp4);
  });

  test('purgeDownloadArtifacts removes only the selected episode files', () async {
    final base = Directory('${tempDir.path}/safe-delete')..createSync();
    final staging = DownloadEngine.hlsStagingDirIn(
      base.path,
      id: 'show-s1e2',
      title: 'Example Show • S1 E2: Episode 2',
      seriesName: 'Example Show',
      season: 1,
      episode: 2,
      episodeTitle: 'Episode 2',
    );
    final output = DownloadEngine.downloadPathIn(
      base.path,
      id: 'show-s1e2',
      title: 'Example Show • S1 E2: Episode 2',
      seriesName: 'Example Show',
      season: 1,
      episode: 2,
      episodeTitle: 'Episode 2',
    );
    final sibling = DownloadEngine.downloadPathIn(
      base.path,
      id: 'show-s1e3',
      title: 'Example Show • S1 E3: Episode 3',
      seriesName: 'Example Show',
      season: 1,
      episode: 3,
      episodeTitle: 'Episode 3',
    );
    await Directory(staging).create(recursive: true);
    await File('$staging/segment_0001.ts').writeAsBytes([1, 2, 3]);
    await File(output).parent.create(recursive: true);
    await File(output).writeAsBytes([4, 5, 6]);
    await File(sibling).parent.create(recursive: true);
    await File(sibling).writeAsBytes([7, 8, 9]);

    final removed = await DownloadEngine.purgeDownloadArtifacts(
      id: 'show-s1e2',
      title: 'Example Show • S1 E2: Episode 2',
      seriesName: 'Example Show',
      season: 1,
      episode: 2,
      episodeTitle: 'Episode 2',
      storageTarget: DownloadStorageTarget(
        mode: DownloadStorageMode.customFolder,
        customPath: base.path,
      ),
    );

    expect(removed, isTrue);
    expect(await Directory(staging).exists(), isFalse);
    expect(await File(output).exists(), isFalse);
    expect(await File(sibling).exists(), isTrue);
  });

  test('resolveStorageTarget honors custom writable path and SAF fallback',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathChannel, (call) async => tempDir.path);
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pathChannel, null);
    });

    final customDir = Directory('${tempDir.path}/MyMovies')..createSync();
    final direct = await DownloadEngine.resolveStorageTarget(
      DownloadStorageTarget(
        mode: DownloadStorageMode.customFolder,
        customPath: customDir.path,
      ),
    );
    expect(direct.baseDir, customDir.path);
    expect(direct.safTreeUri, isNull);

    final saf = await DownloadEngine.resolveStorageTarget(
      const DownloadStorageTarget(
        mode: DownloadStorageMode.customFolder,
        customPath: '',
        customTreeUri:
            'content://com.android.externalstorage.documents/tree/primary%3AMovies',
      ),
    );
    expect(saf.baseDir, isNotEmpty);
    expect(
      saf.safTreeUri,
      'content://com.android.externalstorage.documents/tree/primary%3AMovies',
    );
  });

  test(
      'stripLeadingNonTsSync handles >4KB CDN preambles and decryptAes128Segment tolerates non-16-byte tail',
      () {
    // 16 KB fake prefix before 0x47 sync bytes
    final largePrefixTs = Uint8List(16384 + 376);
    largePrefixTs[0] = 0x89;
    largePrefixTs[1] = 0x50;
    largePrefixTs[16384] = 0x47;
    largePrefixTs[16384 + 188] = 0x47;
    final strippedLarge = DownloadEngine.stripLeadingNonTsSync(largePrefixTs);
    expect(strippedLarge.length, 376);
    expect(strippedLarge[0], 0x47);
    expect(strippedLarge[188], 0x47);

    // Non-multiple-of-16 trailing byte does not throw
    final key = Uint8List.fromList(List.generate(16, (i) => i + 1));
    final iv = Uint8List(16);
    final paddedCipherWithGarbageTail = Uint8List(35);
    final out = DownloadEngine.decryptAes128Segment(
      paddedCipherWithGarbageTail,
      key,
      iv,
    );
    expect(out, isNotEmpty);
  });
}
