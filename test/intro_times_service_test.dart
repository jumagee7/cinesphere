import 'dart:convert';

import 'package:cinesphere/core/services/intro_times_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('IntroTimesService', () {
    test('parses intro and outro segments from the segments endpoint',
        () async {
      final client = MockClient((req) async {
        expect(req.url.path, '/segments');
        expect(req.url.queryParameters['imdb_id'], 'tt0903747');
        expect(req.url.queryParameters['season'], '1');
        expect(req.url.queryParameters['episode'], '1');
        return http.Response(
          jsonEncode({
            'imdb_id': 'tt0903747',
            'media_type': 'tv',
            'season': 1,
            'episode': 1,
            'intro': {
              'start_sec': 2.5,
              'end_sec': 58,
              'start_ms': 2500,
              'end_ms': 58000,
              'confidence': 0.92,
              'submission_count': 14,
            },
            'recap': null,
            'outro': {
              'start_ms': 2700000,
              'end_ms': 2820000,
              'confidence': 0.8,
              'submission_count': 5,
            },
            'post_credits': null,
            'no_intro': false,
            'no_recap': true,
            'no_outro': false,
          }),
          200,
        );
      });

      final segments = await IntroTimesService.fetchForTest(
          'tt0903747', 1, 1, client);

      expect(segments, isNotNull);
      expect(segments!.intro!.startMs, 2500);
      expect(segments.intro!.endMs, 58000);
      expect(segments.intro!.confidence, 0.92);
      expect(segments.outro!.startMs, 2700000);
      expect(segments.recap, isNull);
      expect(segments.postCredits, isNull);
    });

    test('falls back to start_sec/end_sec when ms fields are absent',
        () async {
      final client = MockClient((req) async {
        return http.Response(
          jsonEncode({
            'intro': {'start_sec': 10.0, 'end_sec': 95.5},
          }),
          200,
        );
      });

      final segments =
          await IntroTimesService.fetchForTest('tt0111161', 2, 3, client);

      expect(segments!.intro!.startMs, 10000);
      expect(segments.intro!.endMs, 95500);
    });

    test('returns null when every segment is missing or implausible',
        () async {
      final client = MockClient((req) async {
        return http.Response(
          jsonEncode({
            'intro': null,
            'recap': null,
            'outro': {'start_ms': 5000, 'end_ms': 5000},
            'post_credits': null,
          }),
          200,
        );
      });

      expect(
          await IntroTimesService.fetchForTest('tt0111161', 1, 1, client),
          isNull);
    });

    test('returns null for non-200 and invalid payloads', () async {
      final failing = MockClient((req) async => http.Response('nope', 500));
      expect(
          await IntroTimesService.fetchForTest('tt0111161', 1, 1, failing),
          isNull);

      final garbage = MockClient((req) async => http.Response('not json', 200));
      await expectLater(
          IntroTimesService.fetchForTest('tt0111161', 1, 1, garbage),
          throwsA(isA<FormatException>()));
    });

    test('segmentsFor rejects missing identifiers without a request',
        () async {
      var requested = false;
      final client = MockClient((req) async {
        requested = true;
        return http.Response('{}', 200);
      });

      expect(await IntroTimesService.segmentsFor(imdbId: null), isNull);
      expect(await IntroTimesService.segmentsFor(imdbId: 'tt123', season: 0, episode: 1), isNull);
      expect(await IntroTimesService.segmentsFor(imdbId: 'notanid', season: 1, episode: 1), isNull);
      expect(requested, isFalse);
    });
  });
}
