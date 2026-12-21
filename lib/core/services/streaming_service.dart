import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../models/movie.dart';
import 'bingeapi_resolver_service.dart';
import 'diagnostic_service.dart';
import 'js_scraper_bridge.dart';
import 'settings_service.dart';
import 'stream_resolver_service.dart';
import 'camera_copy_status_service.dart';
import 'tmdb_service.dart';
import 'vixsrc_resolver_service.dart';

/// Service responsible for resolving remote streaming sources for movies & TV series.
class StreamingService {
  final SettingsService _settings;

  /// Recent resolutions, so reopening the same title (or resuming after a
  /// hiccup) skips the resolver round trips. Signed URLs stay valid well past
  /// this window, and switching servers bypasses the cache entirely.
  static final Map<String, _CachedResolution> _cache = {};
  static const Duration _cacheTtl = Duration(minutes: 10);

  StreamingService(this._settings) {
    // Ensure the JS scraper plugin is linked and ready (fetching omitted)
    JsScraperBridge.loadPlugin();
  }

  static String _cacheKey(
    Movie movie,
    int? season,
    int? episode,
    bool forDownload,
    VideoQuality quality,
  ) =>
      '${movie.tmdbId}|${movie.isTV ? 'tv' : 'movie'}|${season ?? 0}|${episode ?? 0}|${forDownload ? 'dl' : 'play'}|${quality.name}';

  static ResolvedStream _remember(
    bool useCache,
    String key,
    ResolvedStream stream,
    int tmdbId,
  ) {
    if (stream.isCameraCopy && tmdbId > 0) {
      CameraCopyStatusService.instance.markCameraCopy(tmdbId);
    }
    if (useCache) {
      _cache[key] = _CachedResolution(
        stream,
        DateTime.now().add(_cacheTtl),
      );
    }
    return stream;
  }

  /// Resolves a playable stream for [movie], optionally scoped to [season] and [episode].
  Future<ResolvedStream?> resolveLicensedStream(
    Movie movie, {
    required VideoQuality quality,
    int? season,
    int? episode,
    List<String> excludeUrls = const [],
    int startProviderIndex = 0,
    bool forDownload = false,
  }) async {
    final tmdbId =
        movie.tmdbId > 0 ? movie.tmdbId : (int.tryParse(movie.id) ?? 0);
    if (tmdbId <= 0) {
      _dlog('⚠️ tmdbId is 0 for "${movie.title}"');
      return null;
    }

    final useCache = excludeUrls.isEmpty && startProviderIndex == 0;
    final cacheKey = _cacheKey(movie, season, episode, forDownload, quality);
    if (useCache) {
      final hit = _cache[cacheKey];
      if (hit != null && DateTime.now().isBefore(hit.expiresAt)) {
        _dlog('♻️ Reusing cached stream resolution: ${hit.stream.url}',
            level: LogLevel.success);
        return hit.stream;
      }
      _cache.remove(cacheKey);
    }

    Future<ResolvedStream?> resolveBingeApi() async {
      final timer = Stopwatch()..start();
      try {
        return await BingeApiResolverService.resolve(
          tmdbId: tmdbId,
          isTV: movie.isTV,
          season: season ?? 1,
          episode: episode ?? 1,
          expectedTitle: movie.title,
          expectedImdbId: movie.imdbId,
          excludeUrls: excludeUrls,
          startProviderIndex: startProviderIndex,
          forDownload: forDownload,
          quality: quality,
        );
      } catch (error) {
        _dlog('BingeAPI resolver failed: $error', level: LogLevel.warning);
        return null;
      } finally {
        timer.stop();
        _dlog('BingeAPI resolver completed in ${timer.elapsedMilliseconds}ms');
      }
    }

    Future<ResolvedStream?> resolveVixSrc() async {
      final timer = Stopwatch()..start();
      try {
        return await VixsrcResolverService.resolve(
          tmdbId: tmdbId,
          isTV: movie.isTV,
          season: season ?? 1,
          episode: episode ?? 1,
        );
      } catch (error) {
        _dlog('VixSrc direct resolver failed: $error', level: LogLevel.warning);
        return null;
      } finally {
        timer.stop();
        _dlog(
            'VixSrc direct resolver completed in ${timer.elapsedMilliseconds}ms');
      }
    }

    if (shouldRaceDirectResolvers(
      quickPlay: _settings.quickPlay,
      parallelSourceCount: _settings.parallelSourceCount,
      forDownload: forDownload,
    )) {
      final directStream = await firstUsableDirectResolver(
        [resolveBingeApi, resolveVixSrc],
        excludeUrls: excludeUrls,
      );
      if (directStream != null && _isUsableStream(directStream, excludeUrls)) {
        _dlog('Stream resolved by fastest direct resolver');
        return _remember(useCache, cacheKey, directStream, tmdbId);
      }
    } else {
      final bingeStream = await resolveBingeApi();
      if (bingeStream != null && _isUsableStream(bingeStream, excludeUrls)) {
        _dlog('Stream resolved via BingeAPI');
        return _remember(useCache, cacheKey, bingeStream, tmdbId);
      }

      final directStream = await resolveVixSrc();
      if (directStream != null && _isUsableStream(directStream, excludeUrls)) {
        _dlog('Stream resolved via VixSrc direct resolver');
        return _remember(useCache, cacheKey, directStream, tmdbId);
      }
    }

    // Resolve the IMDb id only for the WebView fallback — direct resolvers key
    // off the TMDB id, so the extra details round trip is skipped on the fast path.
    String? imdbId = movie.imdbId;
    if (imdbId == null || imdbId.isEmpty) {
      try {
        final details = movie.isTV
            ? await TmdbService.getTVDetails(tmdbId)
            : await TmdbService.getMovieDetails(tmdbId);
        imdbId = (details?['imdb_id'] ?? details?['external_ids']?['imdb_id'])
            as String?;
      } catch (_) {}
    }

    // 3. WebView interceptor — fallback for titles not in BingeAPI/VixSrc.
    _dlog(
        'Calling StreamResolverService for tmdbId=$tmdbId imdbId=$imdbId startIdx=$startProviderIndex');
    final stream = await StreamResolverService.resolve(
      tmdbId: tmdbId,
      imdbId: imdbId,
      isTV: movie.isTV,
      season: season ?? 1,
      episode: episode ?? 1,
      quickPlay: _settings.quickPlay,
      parallelCount: _settings.parallelSourceCount,
      excludeUrls: excludeUrls,
      startProviderIndex: startProviderIndex,
    );
    if (stream != null && stream.url.isNotEmpty) {
      _dlog('⚡ Stream resolved via WebView interceptor: ${stream.url}',
          level: LogLevel.success);
      return _remember(useCache, cacheKey, stream, tmdbId);
    }

    // 4. JS Scraper fallback — used when WebView finds nothing (web platform,
    //    region-blocked providers, or all providers timed out).
    try {
      final scraperStreams = await JsScraperBridge.getStreams(
        tmdbId,
        title: movie.title,
        isTV: movie.isTV,
        season: season ?? 1,
        episode: episode ?? 1,
      );
      for (final s in scraperStreams) {
        if (s.url.isNotEmpty && !excludeUrls.contains(s.url)) {
          _dlog('⚡ Stream resolved via JS Scraper fallback: ${s.url}',
              level: LogLevel.success);
          return _remember(useCache, cacheKey, s, tmdbId);
        }
      }
    } catch (e) {
      _dlog('JS Scraper fallback skipped: $e');
    }

    return null;
  }

  static bool _isUsableStream(
    ResolvedStream? stream,
    List<String> excludeUrls,
  ) =>
      stream != null &&
      stream.url.isNotEmpty &&
      !excludeUrls.contains(stream.url);

  @visibleForTesting
  static bool shouldRaceDirectResolvers({
    required bool quickPlay,
    required int parallelSourceCount,
    required bool forDownload,
  }) =>
      quickPlay && parallelSourceCount > 1 && !forDownload;

  @visibleForTesting
  static Future<ResolvedStream?> firstUsableDirectResolver(
    List<Future<ResolvedStream?> Function()> resolvers, {
    List<String> excludeUrls = const [],
  }) {
    if (resolvers.isEmpty) return Future.value(null);

    final completer = Completer<ResolvedStream?>();
    var pending = resolvers.length;

    void markUnavailable() {
      pending--;
      if (pending == 0 && !completer.isCompleted) {
        completer.complete(null);
      }
    }

    for (final resolver in resolvers) {
      Future<ResolvedStream?>.sync(resolver).then(
        (stream) {
          if (_isUsableStream(stream, excludeUrls)) {
            if (!completer.isCompleted) completer.complete(stream);
          } else {
            markUnavailable();
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          _dlog('A direct stream resolver failed: $error',
              level: LogLevel.warning);
          markUnavailable();
        },
      );
    }
    return completer.future;
  }

  static void _dlog(String msg, {LogLevel level = LogLevel.info}) {
    DiagnosticService.instance.log('StreamingService', msg, level: level);
  }
}

class _CachedResolution {
  final ResolvedStream stream;
  final DateTime expiresAt;

  const _CachedResolution(this.stream, this.expiresAt);
}
