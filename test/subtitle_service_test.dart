import 'dart:convert';
import 'dart:typed_data';

import 'package:cinesphere/core/models/movie.dart';
import 'package:cinesphere/core/models/profile.dart';
import 'package:cinesphere/core/services/stream_resolver_service.dart';
import 'package:cinesphere/core/services/subtitle_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:subtitle/subtitle.dart' as sub_pkg;

List<int> _xorEncodeBingeBytes(String plain) {
  const seed = [
    86, 82, 132, 178, 234, 93, 156, 216, 222, 68, 110, 37, 115, 52, 99, 18,
    159, 22, 49, 115, 77, 91, 187, 73, 74, 71, 15, 77, 48, 204, 58, 69,
  ];
  final key = List<int>.generate(seed.length, (t) => (seed[t] ^ (t * 37 + 11)) & 0xFF);
  final raw = utf8.encode(plain);
  final out = Uint8List(raw.length);
  for (var i = 0; i < raw.length; i++) {
    out[i] = raw[i] ^ key[i % key.length];
  }
  return out;
}

void main() {

  group('Profile Kids catalogue filtering', () {
    Movie title(String rating, List<String> genres, {bool tv = false}) => Movie(
          id: '1',
          tmdbId: 1,
          title: 'Test',
          description: '',
          imageUrl: '',
          backdropUrl: '',
          rating: 0,
          duration: '',
          genres: genres,
          badges: const [],
          year: 2026,
          ageRating: rating,
          isTV: tv,
        );

    final created = DateTime(2026);

    test('Kids allows verified G/PG titles across genres only', () {
      final profile = Profile(
        id: 'kids',
        name: 'Kids',
        colorSeed: 0,
        emoji: '🐼',
        isKids: true,
        createdAt: created,
      );
      expect(profile.allows(title('PG', ['Action'])), isTrue);
      expect(profile.allows(title('G', ['Animation'])), isTrue);
      expect(profile.allows(title('', ['Family'])), isFalse);
      expect(profile.allows(title('PG-13', ['Animation'])), isFalse);
      expect(profile.allows(title('TV-PG', ['Family'], tv: true)), isTrue);
      expect(profile.allows(title('TV-14', ['Family'], tv: true)), isFalse);
    });

    test('Kids Ultra also requires a child-oriented genre', () {
      final profile = Profile(
        id: 'ultra',
        name: 'Kids Ultra',
        colorSeed: 0,
        emoji: '🐼',
        isKids: true,
        isKidsUltra: true,
        createdAt: created,
      );
      expect(profile.allows(title('PG', ['Animation'])), isTrue);
      expect(profile.allows(title('G', ['Drama'])), isFalse);
      expect(profile.allows(title('', ['Family'])), isFalse);
    });

    test('profile JSON keeps Kids Ultra mode across reloads', () {
      final profile = Profile(
        id: 'ultra',
        name: 'Kids Ultra',
        colorSeed: 0,
        emoji: '🐼',
        isKids: true,
        isKidsUltra: true,
        createdAt: created,
      );
      final restored = Profile.fromJson(profile.toJson());
      expect(restored.isKids, isTrue);
      expect(restored.isKidsUltra, isTrue);
    });
  });

  group('SubtitleService language matching & track selection', () {
    test('matches ISO-639-1, ISO-639-2, locale tags, and full names', () {
      const enTrack = SubtitleTrack(
          label: 'English (OpenSubtitles)', language: 'eng', url: 'https://a/1');
      const esTrack = SubtitleTrack(
          label: 'Spanish', language: 'spa', url: 'https://a/2');
      const ptBrTrack = SubtitleTrack(
          label: 'Português (BR)', language: 'pob', url: 'https://a/3');

      expect(SubtitleService.languageMatches(enTrack, 'English'), isTrue);
      expect(SubtitleService.languageMatches(enTrack, 'en'), isTrue);
      expect(SubtitleService.languageMatches(esTrack, 'Spanish'), isTrue);
      expect(SubtitleService.languageMatches(esTrack, 'es-ES'), isTrue);
      expect(SubtitleService.languageMatches(ptBrTrack, 'Portuguese'), isTrue);
      expect(SubtitleService.languageMatches(esTrack, 'English'), isFalse);
    });

    test('pickBestTrack prefers settings language, falls back to English and respects exclusions', () {
      const tracks = [
        SubtitleTrack(label: 'French', language: 'fre', url: 'https://a/fr'),
        SubtitleTrack(label: 'Spanish #1', language: 'spa', url: 'https://a/es1'),
        SubtitleTrack(label: 'English #1', language: 'eng', url: 'https://a/en1'),
        SubtitleTrack(label: 'Spanish #2', language: 'spa', url: 'https://a/es2'),
      ];

      expect(
        SubtitleService.pickBestTrack(tracks, 'Spanish')?.url,
        'https://a/es1',
      );
      expect(
        SubtitleService.pickBestTrack(
          tracks,
          'Spanish',
          excludeUrls: {'https://a/es1'},
        )?.url,
        'https://a/es2',
      );
      expect(
        SubtitleService.pickBestTrack(tracks, 'Japanese')?.url,
        'https://a/en1',
      );
      expect(
        SubtitleService.pickBestTrack(
          tracks,
          'Japanese',
          excludeUrls: {'https://a/en1', 'https://a/es1', 'https://a/es2'},
        )?.url,
        'https://a/fr',
      );
    });
  });

  group('SubtitleService OpenSubtitles v3 parsing & fetch', () {
    test('filters out binary .sub/.idx, deduplicates, prefers language + UTF-8', () {
      final jsonBody = jsonEncode({
        'subtitles': [
          {
            'id': '1',
            'url': 'https://subs5.strem.io/file/1',
            'lang': 'fre',
            'SubEncoding': 'UTF-8',
            'subtitleFileName': 'Movie.fre.srt',
          },
          {
            'id': '2',
            'url': 'https://subs5.strem.io/file/bin-sub',
            'lang': 'eng',
            'SubEncoding': 'UTF-8',
            'subtitleFileName': 'Movie.eng.sub',
          },
          {
            'id': '3',
            'url': 'https://subs5.strem.io/file/bin-idx',
            'lang': 'eng',
            'SubEncoding': 'UTF-8',
            'subtitleFileName': 'Movie.eng.idx',
          },
          {
            'id': '4',
            'url': 'https://subs5.strem.io/file/en-cp1252',
            'lang': 'eng',
            'SubEncoding': 'CP1252',
            'subtitleFileName': 'Movie.eng.srt',
          },
          {
            'id': '5',
            'url': 'https://subs5.strem.io/file/en-utf8',
            'lang': 'eng',
            'SubEncoding': 'UTF-8',
            'subtitleFileName': 'Movie.eng.utf8.srt',
          },
          {
            'id': '6',
            'url': 'https://subs5.strem.io/file/en-utf8',
            'lang': 'eng',
            'SubEncoding': 'UTF-8',
            'subtitleFileName': 'Duplicate.srt',
          },
          {
            'id': '7',
            'url': 'https://subs5.strem.io/file/es-utf8',
            'lang': 'spa',
            'SubEncoding': 'UTF-8',
            'subtitleFileName': 'Movie.spa.srt',
          },
        ],
      });

      final parsed = SubtitleService.parseOpenSubtitlesJson(
        jsonBody,
        preferredLanguage: 'Spanish',
      );

      expect(
        parsed.map((t) => t.url),
        [
          'https://subs5.strem.io/file/es-utf8',
          'https://subs5.strem.io/file/en-utf8',
          'https://subs5.strem.io/file/en-cp1252',
          'https://subs5.strem.io/file/1',
        ],
      );
    });

    test(
      'retries season-zero specials as season one when no S00 tracks exist',
      () async {
        final requestedUris = <String>[];
        final client = MockClient((req) async {
          requestedUris.add(req.url.toString());
          if (req.url.path.contains(':0:1.json')) {
            return http.Response(jsonEncode({'subtitles': []}), 200);
          }
          return http.Response(
            jsonEncode({
              'subtitles': [
                {
                  'id': 's1',
                  'url': 'https://subs5.strem.io/en/file/s1',
                  'lang': 'eng',
                  'SubEncoding': 'UTF-8',
                  'subtitleFileName': 'Special.srt',
                }
              ],
            }),
            200,
          );
        });

        final tracks = await SubtitleService.fetchExternalSubtitles(
          imdbId: 'tt0903747',
          isTV: true,
          season: 0,
          episode: 1,
          client: client,
        );

        expect(requestedUris, [
          'https://opensubtitles-v3.strem.io/subtitles/series/tt0903747:0:1.json',
          'https://opensubtitles-v3.strem.io/subtitles/series/tt0903747:1:1.json',
        ]);
        expect(tracks, hasLength(1));
        expect(tracks.first.language, 'eng');
      },
    );
    test('fetchExternalSubtitles queries series episode URL cleanly', () async {
      late Uri requestedUri;
      final client = MockClient((req) async {
        requestedUri = req.url;
        return http.Response(
          jsonEncode({
            'subtitles': [
              {
                'id': '10',
                'url': 'https://subs5.strem.io/en/file/10',
                'lang': 'eng',
                'SubEncoding': 'UTF-8',
                'subtitleFileName': 'Ep.srt',
              }
            ],
          }),
          200,
        );
      });

      final tracks = await SubtitleService.fetchExternalSubtitles(
        imdbId: 'tt0903747',
        isTV: true,
        season: 2,
        episode: 5,
        preferredLanguage: 'English',
        client: client,
      );

      expect(
        requestedUri.toString(),
        'https://opensubtitles-v3.strem.io/subtitles/series/tt0903747:2:5.json',
      );
      expect(tracks.length, 1);
      expect(tracks.first.label, 'English (OpenSubtitles)');
    });
  });

  group('SubtitleService loadSubtitle format & HLS assembly', () {
    test('detects and parses SRT files into SubtitleController', () async {
      const srtBody = '\uFEFF1\r\n'
          '00:00:01,000 --> 00:00:04,500\r\n'
          'Hello from SRT!\r\n\r\n'
          '2\r\n'
          '00:00:05,000 --> 00:00:08,000\r\n'
          'Second cue\r\n';
      final client = MockClient(
        (_) async => http.Response.bytes(utf8.encode(srtBody), 200),
      );

      const track = SubtitleTrack(
        label: 'English (OpenSubtitles)',
        language: 'eng',
        url: 'https://subs5.strem.io/file/123',
      );
      final loaded = await SubtitleService.loadSubtitle(track, client: client);
      expect(loaded, isNotNull);
      expect(loaded!.type, sub_pkg.SubtitleType.srt);

      final ctrl = sub_pkg.SubtitleController(
        provider: sub_pkg.SubtitleProvider.fromString(
          data: loaded.content,
          type: loaded.type,
        ),
      );
      await ctrl.initial();
      expect(ctrl.subtitles.length, 2);
      expect(
        ctrl.durationSearch(const Duration(seconds: 2))?.data,
        'Hello from SRT!',
      );
    });

    test('rejects HTML error pages instead of treating them as captions', () async {
      final client = MockClient(
        (_) async => http.Response('<!DOCTYPE html><html><body>403</body></html>', 200),
      );
      const track = SubtitleTrack(
        label: 'English',
        language: 'en',
        url: 'https://cdn.example/subs/en.vtt',
      );
      final loaded = await SubtitleService.loadSubtitle(track, client: client);
      expect(loaded, isNull);
    });

    test('loads ALL segments (>15) from HLS subtitle playlist in order', () async {
      final segLines = List<String>.generate(
        22,
        (i) => '#EXTINF:6.0,\nseg_$i.vtt',
      ).join('\n');
      final playlist = '#EXTM3U\n#EXT-X-TARGETDURATION:6\n$segLines\n#EXT-X-ENDLIST\n';

      final client = MockClient((req) async {
        final path = req.url.path;
        if (path.endsWith('/sub.m3u8')) {
          return http.Response(playlist, 200);
        }
        final match = RegExp(r'seg_(\d+)\.vtt$').firstMatch(path);
        if (match != null) {
          final idx = int.parse(match.group(1)!);
          final startSec = idx * 6 + 1;
          final endSec = startSec + 3;
          String fmt(int s) =>
              '00:${(s ~/ 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}.000';
          return http.Response(
            'WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000\n\n'
            '${fmt(startSec)} --> ${fmt(endSec)}\nCue #$idx\n',
            200,
          );
        }
        return http.Response('Not found', 404);
      });

      const track = SubtitleTrack(
        label: 'English',
        language: 'en',
        url: 'https://cdn.example/hls/sub.m3u8',
      );
      final loaded = await SubtitleService.loadSubtitle(track, client: client);
      expect(loaded, isNotNull);
      expect(loaded!.type, sub_pkg.SubtitleType.vtt);

      final ctrl = sub_pkg.SubtitleController(
        provider: sub_pkg.SubtitleProvider.fromString(
          data: loaded.content,
          type: loaded.type,
        ),
      );
      await ctrl.initial();
      expect(ctrl.subtitles.length, 22);
      // Specifically check segment #21 (well beyond the old 15-segment cutoff!)
      expect(
        ctrl.durationSearch(const Duration(seconds: 21 * 6 + 2))?.data,
        'Cue #21',
      );
    });

    test('decodes obfuscated BingeAPI .txt subtitle playlists via obfHosts', () async {
      const obfPlaylist =
          '#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10.0,\nchunk.vtt\n#EXT-X-ENDLIST\n';
      final encodedBytes = _xorEncodeBingeBytes(obfPlaylist);
      late Uri requestedPlaylistUri;

      final client = MockClient((req) async {
        if (req.url.path.endsWith('/sub.txt')) {
          requestedPlaylistUri = req.url;
          return http.Response.bytes(encodedBytes, 200);
        }
        if (req.url.path.endsWith('/chunk.vtt')) {
          return http.Response(
            'WEBVTT\n\n00:00:02.000 --> 00:00:05.000\nDecoded cue\n',
            200,
          );
        }
        return http.Response('Not found', 404);
      });

      const track = SubtitleTrack(
        label: 'English',
        language: 'en',
        url: 'https://9199c425.uda7w02y.workers.dev/subs/sub.m3u8?t=1',
      );
      final loaded = await SubtitleService.loadSubtitle(
        track,
        obfHosts: const ['9199c425.uda7w02y.workers.dev'],
        client: client,
      );

      expect(requestedPlaylistUri.path, '/subs/sub.txt');
      expect(loaded, isNotNull);
      expect(loaded!.content, contains('Decoded cue'));
    });
  });
}
