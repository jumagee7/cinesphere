import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'diagnostic_service.dart';

/// A single skippable segment (intro, recap, outro, post-credits) with
/// millisecond timestamps crowdsourced via IntroDB.
class IntroSegment {
  const IntroSegment({
    required this.startMs,
    required this.endMs,
    this.confidence = 0,
    this.submissionCount = 0,
  });

  final int startMs;
  final int endMs;
  final double confidence;
  final int submissionCount;

  bool get isPlausible => endMs > startMs && startMs >= 0;
}

/// All known segment timestamps for one episode.
class EpisodeSegments {
  const EpisodeSegments({
    this.intro,
    this.recap,
    this.outro,
    this.postCredits,
  });

  final IntroSegment? intro;
  final IntroSegment? recap;
  final IntroSegment? outro;
  final IntroSegment? postCredits;
}

/// Fetches crowdsourced intro/recap/outro timestamps from IntroDB
/// (https://api.introdb.app) — the same open dataset the Jellyfin Intro
/// Skipper plugin uses. Reads need no API key. Results are cached in memory
/// for the session; misses are not cached so a later play can retry.
class IntroTimesService {
  IntroTimesService._();

  static const String _base = 'https://api.introdb.app';
  static const Duration _timeout = Duration(seconds: 6);

  static final Map<String, Future<EpisodeSegments?>> _cache = {};

  /// Returns segment timestamps for a TV episode, or null when IMDb id /
  /// season / episode are missing, the episode is unknown, or the request
  /// fails. Never throws.
  static Future<EpisodeSegments?> segmentsFor({
    required String? imdbId,
    int? season,
    int? episode,
    http.Client? client,
  }) {
    final id = imdbId?.trim() ?? '';
    if (!id.startsWith('tt') ||
        season == null ||
        episode == null ||
        season < 1 ||
        episode < 1) {
      return Future.value(null);
    }
    // Injected clients (tests) bypass the session cache.
    if (client != null) return _fetch(id, season, episode, client);
    final key = '$id|$season|$episode';
    return _cache.putIfAbsent(
      key,
      () => _fetch(id, season, episode).then((segments) {
        if (segments == null) _cache.remove(key);
        return segments;
      }).catchError((Object e) {
        _cache.remove(key);
        DiagnosticService.instance.warning(
            'IntroTimes', 'Segment lookup failed for $key', '$e');
        return null;
      }),
    );
  }

  @visibleForTesting
  static Future<EpisodeSegments?> fetchForTest(
    String imdbId,
    int season,
    int episode,
    http.Client client,
  ) =>
      _fetch(imdbId, season, episode, client);

  static Future<EpisodeSegments?> _fetch(
    String imdbId,
    int season,
    int episode, [
    http.Client? client,
  ]) async {
    final ownsClient = client == null;
    final httpClient = client ?? http.Client();
    try {
      final uri = Uri.parse('$_base/segments').replace(queryParameters: {
        'imdb_id': imdbId,
        'season': '$season',
        'episode': '$episode',
      });
      final res = await httpClient.get(uri).timeout(_timeout);
      if (res.statusCode != 200) return null;
      final decoded = jsonDecode(res.body);
      if (decoded is! Map) return null;
      final body = decoded.cast<String, dynamic>();

      IntroSegment? segment(String key) {
        final raw = body[key];
        if (raw is! Map) return null;
        final m = raw.cast<String, dynamic>();
        var startMs = (m['start_ms'] as num?)?.toInt();
        var endMs = (m['end_ms'] as num?)?.toInt();
        startMs ??=
            (((m['start_sec'] as num?)?.toDouble() ?? -1) * 1000).round();
        endMs ??= (((m['end_sec'] as num?)?.toDouble() ?? -1) * 1000).round();
        final seg = IntroSegment(
          startMs: startMs,
          endMs: endMs,
          confidence: (m['confidence'] as num?)?.toDouble() ?? 0,
          submissionCount: (m['submission_count'] as num?)?.toInt() ?? 0,
        );
        return seg.isPlausible ? seg : null;
      }

      final segments = EpisodeSegments(
        intro: segment('intro'),
        recap: segment('recap'),
        outro: segment('outro'),
        postCredits: segment('post_credits'),
      );
      if (segments.intro == null &&
          segments.recap == null &&
          segments.outro == null &&
          segments.postCredits == null) {
        return null;
      }
      DiagnosticService.instance.info('IntroTimes',
          'Segments for $imdbId S$season E$episode',
          'intro=${segments.intro?.startMs}-${segments.intro?.endMs} '
              'outro=${segments.outro?.startMs}');
      return segments;
    } finally {
      if (ownsClient) httpClient.close();
    }
  }
}
