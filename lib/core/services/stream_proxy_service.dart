import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'bingeapi_resolver_service.dart';
import 'diagnostic_service.dart';
import 'download_engine.dart';
import 'settings_service.dart';
import 'stream_resolver_service.dart';

import 'playback_buffer_config.dart';

class ProxyRequestStats {
  final int totalRequests;
  final int successfulRequests;
  final int failedRequests;
  final int slowRequests;
  final int totalDurationMs;
  final int maxDurationMs;

  const ProxyRequestStats({
    required this.totalRequests,
    required this.successfulRequests,
    required this.failedRequests,
    required this.slowRequests,
    required this.totalDurationMs,
    required this.maxDurationMs,
  });
}

/// A local HTTP reverse-proxy that injects the required HTTP headers
/// (Referer, Origin, Cookie, User-Agent) on every request on behalf of
/// the native video player.
///
/// ExoPlayer (video_player) does NOT forward custom headers to HLS segment
/// requests — only to the manifest.  By routing ALL traffic through this proxy
/// (127.0.0.1) every request gets the correct headers, so the CDN never sees
/// a bare/unauthorised request.
///
/// Usage:
///   final proxyUrl = await StreamProxyService.instance.start(realUrl, headers);
///   // pass proxyUrl to VideoPlayerController instead of realUrl
///   ...
///   await StreamProxyService.instance.stop(); // in dispose()
class StreamProxyService {
  StreamProxyService._();
  static final StreamProxyService instance = StreamProxyService._();

  HttpServer? _server;
  String? _targetUrl;
  Map<String, String> _headers = {};
  int _port = 0;
  int _startRequestId = 0;
  final http.Client _client = http.Client();
  VideoQuality _qualityTarget = VideoQuality.auto;
  int? _qualityTargetHeightOverride;
  String? _audioTargetLanguage;
  String? _initialManifest;
  List<String> _obfHosts = const [];
  String? _activeSessionId;
  int _relayedBytes = 0;
  int _requestCount = 0;
  int _successfulRequestCount = 0;
  int _failedRequestCount = 0;
  int _slowRequestCount = 0;
  int _totalRequestDurationMs = 0;
  int _maxRequestDurationMs = 0;
  bool _hasLoggedRequestSummary = false;
  Duration _slowRequestThreshold = const Duration(seconds: 2);

  // ── Pre-buffering / throughput ──────────────────────────────────────────
  int _prefetchDepth = 2;
  int _prefetchCacheLimit = 32 * 1024 * 1024;
  final Map<String, _CachedSegment> _prefetchCache = {};
  int _prefetchCacheBytes = 0;
  final Set<String> _prefetchInFlight = {};

  /// True when the player pinned a concrete quality. The variant can no longer
  /// be stepped down to fit a slow link, so prefetch switches from an
  /// opportunistic lookahead to a sustained read-ahead chain in that variant.
  bool _qualityPinned = false;

  /// How many seconds of media the read-ahead chain keeps ahead of the
  /// playhead while [_qualityPinned].
  double _readAheadTargetSeconds = 45;

  /// Guards against overlapping read-ahead chains.
  bool _readAheadRunning = false;

  /// Guards against overlapping low-memory sequential prefetch passes.
  bool _sequentialPrefetchRunning = false;

  /// True on low-RAM devices (TV boxes). Prefetch then pulls one segment at a
  /// time and drops the hi-res lookahead: several concurrent segment downloads
  /// starve the decoder and surface as a freeze every few seconds.
  bool _lowMemoryPrefetch = false;

  /// Media segments currently being relayed to the player. Read-ahead yields
  /// while this is non-zero so it never competes with the segment the player
  /// is waiting on right now.
  int _activeMediaRelays = 0;

  /// playlistUrl -> ordered segment URLs, learned from media playlists the
  /// proxy has rewritten. Used to know which segments follow the playhead.
  final Map<String, List<String>> _playlistSegments = {};

  /// playlistUrl -> average segment duration in seconds (from #EXTINF). Lets
  /// read-ahead aim at a time budget instead of a fixed segment count.
  final Map<String, double> _playlistSegmentDuration = {};

  /// Upstream media-playlist URLs confirmed VOD (have #EXT-X-ENDLIST) —
  /// hi-res lookahead prefetch only runs for these.
  final Set<String> _vodPlaylists = {};

  /// Variant renditions from the last master playlist, sorted best-first.
  /// Used by hi-res lookahead to know which playlist to warm.
  List<_VariantEntry> _knownVariants = const [];

  /// Variant playlists currently being fetched for hi-res lookahead.
  final Set<String> _playlistFetchInFlight = {};

  /// Last media segment URL relayed to the player — lets an external trigger
  /// (e.g. stall recovery) warm the low-quality variant around the playhead.
  String? _lastMediaSegmentUrl;

  /// Rolling per-request throughput samples (bytes/sec), newest last.
  final List<int> _throughputSamples = [];
  File? _localEntryFile;
  Directory? _localRootDir;
  Set<String> _localEncryptedTsPaths = const {};

  bool get isRunning => _server != null;
  bool get isLocalMode => _localEntryFile != null;

  /// Exact variant heights discovered in the active HLS master playlist.
  /// Empty until the proxy has parsed the current stream manifest.
  List<int> get availableResolutions => _knownVariants
      .map((variant) => variant.height)
      .where((height) => height > 0)
      .toSet()
      .toList()
    ..sort((a, b) => b.compareTo(a));
  Duration get slowRequestThreshold => _slowRequestThreshold;
  ProxyRequestStats get requestStats => ProxyRequestStats(
        totalRequests: _requestCount,
        successfulRequests: _successfulRequestCount,
        failedRequests: _failedRequestCount,
        slowRequests: _slowRequestCount,
        totalDurationMs: _totalRequestDurationMs,
        maxDurationMs: _maxRequestDurationMs,
      );

  void configureSlowRequestThreshold(Duration threshold) {
    if (threshold.isNegative) {
      throw ArgumentError.value(
        threshold,
        'threshold',
        'Must not be negative.',
      );
    }
    _slowRequestThreshold = threshold;
  }

  /// Applies a [PlaybackBufferConfig]: how far ahead the proxy prefetches
  /// HLS segments and how much memory the prefetch cache may use.
  void configureBuffer(PlaybackBufferConfig config) {
    _prefetchDepth = config.prefetchSegments.clamp(0, 6);
    _prefetchCacheLimit = config.prefetchCacheBytes;
    _readAheadTargetSeconds = config.readAheadSeconds.toDouble();
  }

  /// Estimated upstream throughput in bytes/sec, averaged over the most
  /// recent relayed requests. Zero until enough samples exist.
  double get estimatedThroughputBytesPerSec {
    if (_throughputSamples.isEmpty) return 0;
    var sum = 0;
    for (final s in _throughputSamples) {
      sum += s;
    }
    return sum / _throughputSamples.length;
  }

  // ─── Public API ─────────────────────────────────────────────────────────────

  /// Configures target quality for HLS streams (e.g. 1080p, 720p, 480p, auto).
  void setQualityTarget(VideoQuality quality) {
    _qualityTargetHeightOverride = null;
    _qualityTarget = quality;
    _log('StreamProxy quality target set to: ${quality.name}');
  }

  /// Pins an exact height discovered in the active master playlist.
  void setQualityTargetHeight(int height) {
    _qualityTargetHeightOverride = height > 0 ? height : null;
    _qualityTarget = VideoQuality.sd480;
    _log('StreamProxy exact quality target set to: ${height}p');
  }

  /// Marks whether the player pinned a concrete quality. This only changes the
  /// *prefetch* strategy — the manifest rewrite still follows [setQualityTarget].
  void setQualityPinned(bool pinned) {
    if (_qualityPinned == pinned) return;
    _qualityPinned = pinned;
    _log('StreamProxy quality pinned: $pinned');
  }

  /// Toggles the low-memory prefetch strategy. On a TV box the set-top SoC is
  /// usually the bottleneck, so a burst of parallel segment downloads keeps
  /// the decoder waiting on the link — the picture freezes for a beat as the
  /// buffer drains, then resumes. Low-memory mode pulls the same segments one
  /// at a time and skips the hi-res lookahead instead.
  void setLowMemoryMode(bool lowMemory) {
    if (_lowMemoryPrefetch == lowMemory) return;
    _lowMemoryPrefetch = lowMemory;
    _log('StreamProxy low-memory prefetch: $lowMemory');
  }

  /// Restricts audio renditions to [language] (e.g. "en"). Pass null/'' to
  /// fall back to the built-in English-preference heuristics.
  void setAudioTarget(String? language) {
    _audioTargetLanguage =
        (language == null || language.trim().isEmpty) ? null : language.trim();
    _log('StreamProxy audio target: ${_audioTargetLanguage ?? "auto"}');
  }

  /// Bytes relayed to the player since the previous call. Lets the player
  /// measure real media throughput without counting other apps' traffic.
  int takeRelayedBytes() {
    final bytes = _relayedBytes;
    _relayedBytes = 0;
    return bytes;
  }

  /// Starts (or restarts) the proxy for [url] with [headers].
  /// Returns the localhost URL to hand to the video player.
  ///
  /// [initialManifest] lets the caller hand over an already-fetched master
  /// playlist body so the player's first request doesn't pay for another
  /// network round trip.
  Future<String> start(
    String url,
    Map<String, String> headers, {
    String? sessionId,
    String? initialManifest,
    List<String> obfHosts = const [],
  }) async {
    final startupTimer = Stopwatch()..start();
    await stop();
    final requestId = ++_startRequestId;
    _activeSessionId = sessionId;
    _localEntryFile = null;
    _localRootDir = null;
    _localEncryptedTsPaths = const {};
    _targetUrl = url;
    _headers = Map.unmodifiable(headers);
    _initialManifest = initialManifest;
    _obfHosts = List.unmodifiable(obfHosts);
    _relayedBytes = 0;
    _resetRequestStats();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (requestId != _startRequestId) {
      await server.close(force: true);
      throw StateError('Stream proxy start was superseded.');
    }
    _server = server;
    _port = server.port;
    startupTimer.stop();
    _log(
      'Proxy started on port $_port in ${startupTimer.elapsedMilliseconds}ms '
      '(session=$sessionId)',
    );
    _serve(server);

    // ExoPlayer needs the .m3u8 extension to pick the HLS extractor.
    final lower = url.toLowerCase();
    final ext =
        lower.contains('.mp4') ? '.mp4' : '.m3u8'; // Default to HLS manifest
    return 'http://127.0.0.1:$_port/stream$ext';
  }

  /// Serves a downloaded local `.m3u8` HLS directory or standalone video file
  /// (`.mp4`, `.ts`, etc.) over `127.0.0.1` with proper MIME headers, fake-PNG
  /// sync-byte stripping on `.ts` chunks, and HTTP `206` byte-range seeking.
  Future<String> startLocalMedia(
    String localPath, {
    String? sessionId,
  }) async {
    final resolvedPath = localPath.startsWith('file://')
        ? Uri.parse(localPath).toFilePath()
        : localPath;
    final file = File(resolvedPath);
    if (!file.existsSync()) {
      throw FileSystemException(
          'Offline media file does not exist', resolvedPath);
    }

    await stop();
    final requestId = ++_startRequestId;
    _activeSessionId = sessionId;
    _localEntryFile = file;
    _localRootDir = file.parent;
    _localEncryptedTsPaths = file.path.toLowerCase().endsWith('.m3u8')
        ? await _encryptedLocalTsPaths(file.parent)
        : const {};
    if (requestId != _startRequestId) {
      throw StateError('Local media proxy start was superseded.');
    }
    _targetUrl = null;
    _headers = const {};
    _initialManifest = null;
    _obfHosts = const [];
    _relayedBytes = 0;
    _resetRequestStats();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (requestId != _startRequestId) {
      await server.close(force: true);
      throw StateError('Local media proxy start was superseded.');
    }
    _server = server;
    _port = server.port;
    _log('Local media proxy started on port $_port (session=$sessionId)');
    _serve(server);

    final lower = resolvedPath.toLowerCase();
    final name = file.uri.pathSegments.isNotEmpty
        ? file.uri.pathSegments.last
        : 'stream.mp4';
    final dotIdx = name.lastIndexOf('.');
    final ext = lower.endsWith('.m3u8')
        ? '.m3u8'
        : (dotIdx >= 0 ? name.substring(dotIdx) : '.mp4');
    return 'http://127.0.0.1:$_port/stream$ext';
  }

  Future<void> stop({String? sessionId}) async {
    // If a specific session is stopping, don't stop if a newer session took over
    if (sessionId != null &&
        _activeSessionId != null &&
        sessionId != _activeSessionId) {
      _log(
          'Proxy stop ignored for superseded session $sessionId (active: $_activeSessionId)');
      return;
    }
    _startRequestId++;
    _logRequestSummary();
    final s = _server;
    _server = null;
    _activeSessionId = null;
    _localEntryFile = null;
    _localRootDir = null;
    _localEncryptedTsPaths = const {};
    _initialManifest = null;
    _obfHosts = const [];
    _prefetchCache.clear();
    _prefetchCacheBytes = 0;
    _prefetchInFlight.clear();
    _playlistSegments.clear();
    _playlistSegmentDuration.clear();
    _vodPlaylists.clear();
    _knownVariants = const [];
    _playlistFetchInFlight.clear();
    _lastMediaSegmentUrl = null;
    _throughputSamples.clear();
    try {
      await s?.close(force: true);
    } catch (_) {}
    _log('Proxy stopped');
  }

  // ─── Internal ───────────────────────────────────────────────────────────────

  void _serve(HttpServer server) {
    server.listen((req) async {
      try {
        await _handle(req);
      } catch (e) {
        _log('Proxy handler failed (${e.runtimeType})', level: LogLevel.error);
        try {
          req.response.statusCode = HttpStatus.internalServerError;
          await req.response.close();
        } catch (_) {}
      }
    });
  }

  Future<void> _handle(HttpRequest req) async {
    if (req.method == 'OPTIONS') {
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.set('access-control-allow-origin', '*')
        ..headers.set('access-control-allow-methods', 'GET, HEAD, OPTIONS')
        ..headers.set('access-control-allow-headers', '*');
      await req.response.close();
      return;
    }

    if (_localEntryFile != null) {
      await _handleLocalRequest(req);
      return;
    }

    final targetUrl = _targetUrl;
    if (targetUrl == null) {
      req.response.statusCode = HttpStatus.serviceUnavailable;
      await req.response.close();
      return;
    }

    final fetchUrl = _resolveUrl(req.uri, targetUrl);
    var requestBytes = 0;

    // Pre-buffering hit: a prefetched segment is served straight from memory,
    // skipping the upstream round trip entirely.
    final cachedSegment = _prefetchCache.remove(fetchUrl);
    if (cachedSegment != null) {
      _prefetchCacheBytes -= cachedSegment.bytes.length;
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.set('access-control-allow-origin', '*')
        ..headers.set('content-type', cachedSegment.contentType)
        ..headers.set('content-length', '${cachedSegment.bytes.length}');
      req.response.add(cachedSegment.bytes);
      await req.response.close();
      // Served from cache: the playhead still advanced, so keep the read-ahead
      // chain fed even though no upstream relay happened this time.
      if (_qualityPinned) {
        _lastMediaSegmentUrl = fetchUrl;
        unawaited(_pumpReadAhead());
      }
      return;
    }

    final stopwatch = Stopwatch()..start();
    final requestKind = _requestKind(fetchUrl);
    var requestFailed = false;
    try {
      // Serve the pre-fetched master playlist for the entry request so the
      // player starts without waiting on another upstream round trip.
      final cached = _initialManifest;
      if (cached != null &&
          StreamManifestUtils.isValidHlsManifest(cached) &&
          _isEntryPath(req.uri.path) &&
          !req.uri.path.endsWith('.mp4')) {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.set('access-control-allow-origin', '*')
          ..headers.set('content-type', 'application/vnd.apple.mpegurl');
        req.response.write(_rewriteM3u8(cached, fetchUrl));
        await req.response.close();
        return;
      }

      final isObfManifest =
          BingeApiResolverService.isObfuscatedManifestUrl(fetchUrl, _obfHosts);
      final upstreamUrl = isObfManifest
          ? BingeApiResolverService.rewriteObfuscatedManifestUrl(fetchUrl)
          : fetchUrl;

      // Build the upstream request (preserving Range for MP4 seeks).
      final upstreamReq = http.Request('GET', Uri.parse(upstreamUrl))
        ..headers.addAll(_headers)
        ..followRedirects = true
        ..maxRedirects = 5;

      final rangeHeader = req.headers.value('range');
      if (rangeHeader != null && !isObfManifest) {
        upstreamReq.headers['Range'] = rangeHeader;
      }

      // Dead restream endpoints accept the connection then never answer —
      // fail fast with a clean 504 so the player's retry path engages
      // instead of hanging on a socket that will never produce bytes.
      final http.StreamedResponse streamed;
      try {
        streamed = await _client
            .send(upstreamReq)
            .timeout(const Duration(seconds: 15));
      } on TimeoutException {
        req.response.statusCode = HttpStatus.gatewayTimeout;
        await req.response.close();
        return;
      }

      final contentType = streamed.headers['content-type'] ?? '';
      final fetchUriPath =
          (Uri.tryParse(fetchUrl)?.path ?? fetchUrl).toLowerCase();
      final fetchUrlLower = fetchUrl.toLowerCase();
      final pathLower = req.uri.path.toLowerCase();
      final isKey =
          fetchUriPath.endsWith('.key') || fetchUrlLower.contains('enc.key');
      final isSub =
          fetchUriPath.endsWith('.vtt') || fetchUriPath.endsWith('.srt');
      final isKnownMediaExt = fetchUriPath.endsWith('.ts') ||
          fetchUriPath.endsWith('.m4s') ||
          fetchUriPath.endsWith('.mp4') ||
          fetchUriPath.endsWith('.m4v') ||
          fetchUriPath.endsWith('.m4a') ||
          fetchUriPath.endsWith('.aac') ||
          fetchUriPath.endsWith('.mp3') ||
          fetchUriPath.endsWith('.html');
      final isM3u8 = !isKey &&
          !isSub &&
          !isKnownMediaExt &&
          (isObfManifest ||
              fetchUriPath.endsWith('.m3u8') ||
              pathLower.endsWith('.m3u8') ||
              fetchUrlLower.contains('.m3u8') ||
              contentType.toLowerCase().contains('mpegurl') ||
              fetchUrlLower.contains('/playlist') ||
              fetchUrl.endsWith('/stream.m3u8'));

      if (isM3u8) {
        final List<int> rawBytes;
        try {
          // The send timeout only covers response headers — the body can
          // still stall forever on a half-dead endpoint, so bound it too.
          rawBytes = await _collectBytes(streamed.stream)
              .timeout(const Duration(seconds: 10));
        } on TimeoutException {
          req.response.statusCode = HttpStatus.gatewayTimeout;
          await req.response.close();
          return;
        }
        final body = isObfManifest
            ? BingeApiResolverService.decodeObfuscatedManifestBytes(rawBytes)
            : utf8.decode(rawBytes, allowMalformed: true);

        if (streamed.statusCode < 200 ||
            streamed.statusCode >= 300 ||
            !StreamManifestUtils.isValidHlsManifest(body)) {
          _log(
            'Upstream manifest rejected (HTTP ${streamed.statusCode}, '
            'html=${StreamManifestUtils.looksLikeHtml(body)})',
            level: LogLevel.error,
          );
          req.response.statusCode = streamed.statusCode >= 400
              ? streamed.statusCode
              : HttpStatus.badGateway;
          await req.response.close();
          return;
        }

        req.response
          ..statusCode = HttpStatus.ok
          ..headers.set('access-control-allow-origin', '*')
          ..headers.set('content-type', 'application/vnd.apple.mpegurl');
        req.response.write(_rewriteM3u8(body, fetchUrl));
        await req.response.close();
        // Media playlists (not masters) reveal the upcoming segment list —
        // remember it so segment requests can prefetch their successors.
        if (!body.contains('#EXT-X-STREAM-INF')) {
          _learnPlaylistSegments(fetchUrl, body);
        }
        return;
      }

      if (streamed.statusCode >= 400) {
        _log('Upstream $requestKind error HTTP ${streamed.statusCode}',
            level: LogLevel.warning);
        req.response.statusCode = streamed.statusCode;
        await req.response.close();
        return;
      }

      final lowerType = contentType.toLowerCase();
      final suspiciousType = lowerType.isEmpty ||
          lowerType.contains('text/html') ||
          lowerType.contains('text/plain') ||
          lowerType.contains('image/') ||
          lowerType.contains('javascript') ||
          lowerType.contains('json');

      List<int>? headChunk;
      Stream<List<int>> relayStream = streamed.stream;
      if (suspiciousType && !isKey && !isSub) {
        final iter = StreamIterator(streamed.stream);
        if (await iter.moveNext()) {
          headChunk = iter.current;
          if (StreamManifestUtils.bytesLookLikeHtml(headChunk)) {
            await iter.cancel();
            _log('Blocked disguised HTML page returned as $requestKind',
                level: LogLevel.error);
            req.response.statusCode = HttpStatus.badGateway;
            await req.response.close();
            return;
          }
          relayStream = _prependChunk(headChunk, iter);
        } else {
          await iter.cancel();
        }
      }

      req.response.statusCode = streamed.statusCode;
      req.response.headers
        ..set('access-control-allow-origin', '*')
        ..set('accept-ranges', 'bytes');

      final effectiveContentType = _normalizeSegmentContentType(
        fetchUrl,
        contentType,
        headBytes: headChunk,
      );
      req.response.headers.set('content-type', effectiveContentType);

      final cl = streamed.headers['content-length'];
      if (cl != null) {
        req.response.headers.set('content-length', cl);
      }

      if (streamed.statusCode == HttpStatus.partialContent) {
        final cr = streamed.headers['content-range'];
        if (cr != null) req.response.headers.set('content-range', cr);
      }

      // Stream bytes directly — avoids buffering large segments in memory.
      // Track the relay so read-ahead can yield while the player waits on it.
      _activeMediaRelays++;
      try {
        await req.response.addStream(relayStream.map((chunk) {
          _relayedBytes += chunk.length;
          requestBytes += chunk.length;
          return chunk;
        }));
      } finally {
        _activeMediaRelays--;
      }

      await req.response.close();
      // A completed media segment means the playhead advanced — warm the
      // cache with the segments that come right after it.
      if (requestKind == 'media' && requestBytes > 0) {
        _lastMediaSegmentUrl = fetchUrl;
        unawaited(_prefetchNeighbors(fetchUrl));
      }
    } catch (_) {
      requestFailed = true;
      rethrow;
    } finally {
      stopwatch.stop();
      _recordRequest(
        requestKind: requestKind,
        durationMs: stopwatch.elapsedMilliseconds,
        statusCode: req.response.statusCode,
        failed: requestFailed,
        bytes: requestBytes,
      );
    }
  }

  void _resetRequestStats() {
    _requestCount = 0;
    _successfulRequestCount = 0;
    _failedRequestCount = 0;
    _slowRequestCount = 0;
    _totalRequestDurationMs = 0;
    _maxRequestDurationMs = 0;
    _hasLoggedRequestSummary = false;
  }

  String _requestKind(String url) {
    final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    if (path.endsWith('.key') || path.contains('enc.key')) return 'key';
    if (path.endsWith('.vtt') || path.endsWith('.srt')) return 'subtitle';
    if (path.endsWith('.m3u8') ||
        path.endsWith('.txt') ||
        path.contains('/playlist') ||
        BingeApiResolverService.isObfuscatedManifestUrl(url, _obfHosts)) {
      return 'manifest';
    }
    return 'media';
  }

  void _recordRequest({
    required String requestKind,
    required int durationMs,
    required int statusCode,
    required bool failed,
    int bytes = 0,
  }) {
    _requestCount++;
    _totalRequestDurationMs += durationMs;
    // Rolling throughput estimate from bytes actually relayed per request —
    // this is the same measurement the player's quality sampler consumes.
    if (bytes > 0 && durationMs > 0) {
      _throughputSamples.add((bytes * 1000) ~/ durationMs);
      if (_throughputSamples.length > 20) {
        _throughputSamples.removeAt(0);
      }
    }
    if (durationMs > _maxRequestDurationMs) {
      _maxRequestDurationMs = durationMs;
    }
    if (failed || statusCode < 200 || statusCode >= 400) {
      _failedRequestCount++;
    } else {
      _successfulRequestCount++;
    }
    if (durationMs > _slowRequestThreshold.inMilliseconds) {
      _slowRequestCount++;
      _log(
        'Slow $requestKind request: ${durationMs}ms '
        '(HTTP $statusCode, session=$_activeSessionId)',
        level: LogLevel.warning,
      );
    }
  }

  void _logRequestSummary() {
    if (_requestCount == 0 || _hasLoggedRequestSummary) return;
    _hasLoggedRequestSummary = true;
    final averageMs = _totalRequestDurationMs ~/ _requestCount;
    _log(
      'Proxy request summary (session=$_activeSessionId): '
      '$_requestCount total, $_successfulRequestCount successful, '
      '$_failedRequestCount failed, $_slowRequestCount slow, '
      'avg=${averageMs}ms max=${_maxRequestDurationMs}ms',
    );
  }

  Future<void> _handleLocalRequest(HttpRequest req) async {
    final entry = _localEntryFile;
    final root = _localRootDir;
    if (entry == null || root == null) {
      req.response.statusCode = HttpStatus.serviceUnavailable;
      await req.response.close();
      return;
    }

    File? targetFile;
    if (_isEntryPath(req.uri.path)) {
      targetFile = entry;
    } else {
      final rootAbs = root.absolute.path;
      final relPath = req.uri.pathSegments
          .map(Uri.decodeComponent)
          .where((s) => s.isNotEmpty)
          .join(Platform.pathSeparator);
      if (relPath.isNotEmpty) {
        final candidate = File(
          '$rootAbs${Platform.pathSeparator}$relPath',
        );
        final candNorm =
            Uri.file(candidate.absolute.path).normalizePath().toFilePath();
        final rootNorm = Uri.directory(rootAbs).normalizePath().toFilePath();
        if (candNorm.startsWith(rootNorm)) {
          targetFile = File(candNorm);
        } else {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }
      }
    }

    if (targetFile == null || !await targetFile.exists()) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }

    final lower = targetFile.path.toLowerCase();
    if (lower.endsWith('.m3u8')) {
      final raw =
          utf8.decode(await targetFile.readAsBytes(), allowMalformed: true);
      final rewritten = _rewriteLocalM3u8(raw, root);
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.set('access-control-allow-origin', '*')
        ..headers.set('content-type', 'application/vnd.apple.mpegurl');
      if (req.method != 'HEAD') {
        req.response.write(rewritten);
      }
      await req.response.close();
      return;
    }

    if (lower.endsWith('.ts')) {
      // Stream from disk instead of buffering the whole segment: ExoPlayer
      // prefetches several segments at once and readAsBytes() per request
      // spikes memory enough to stall the UI on low-end devices. Only the
      // small head is read to locate the MPEG-TS sync offset.
      final stripOffset = _localEncryptedTsPaths
              .contains(targetFile.absolute.path.toLowerCase())
          ? 0
          : await _localTsStripOffset(targetFile);
      await _serveFileWithRange(req, targetFile, 'video/mp2t',
          startOffset: stripOffset);
      return;
    }

    await _serveFileWithRange(req, targetFile, _localMimeType(lower));
  }

  /// Byte offset where the MPEG-TS stream effectively starts — mirrors
  /// [DownloadEngine.stripLeadingNonTsSync] but reads only the head of the
  /// file. Scans at most 64 KiB + one TS packet, matching the strip window.
  Future<int> _localTsStripOffset(File file) async {
    final length = await file.length();
    if (length < 8) return 0;
    const headSize = 65536 + 188 + 8;
    final want = length < headSize ? length : headSize;
    final raf = await file.open();
    try {
      final head = BytesBuilder(copy: false);
      var read = 0;
      while (read < want) {
        final chunk = await raf.read(want - read);
        if (chunk.isEmpty) break;
        head.add(chunk);
        read += chunk.length;
      }
      final bytes = head.takeBytes();
      final available = bytes.length;
      if (available < 8 || bytes[0] == 0x47) return 0;
      // Preserve ISO BMFF (fMP4) boxes such as ftyp / styp / moof / sidx
      final box = String.fromCharCodes(bytes.sublist(4, 8));
      if (box == 'ftyp' || box == 'styp' || box == 'moof' || box == 'sidx') {
        return 0;
      }
      // Only trust the scan window when the whole file fit in the head read;
      // otherwise bound it the same way stripLeadingNonTsSync does.
      final scanEnd = available < length
          ? 65536
          : (available - 1 < 65536 ? available - 1 : 65536);
      for (var i = 1; i < scanEnd; i++) {
        if (bytes[i] == 0x47 &&
            (i + 188 >= available || bytes[i + 188] == 0x47)) {
          return i;
        }
      }
      return 0;
    } finally {
      await raf.close();
    }
  }

  Future<Set<String>> _encryptedLocalTsPaths(Directory root) async {
    final paths = <String>{};
    await for (final entity in root.list()) {
      if (entity is! File || !entity.path.toLowerCase().endsWith('.m3u8')) {
        continue;
      }

      var isEncrypted = false;
      final playlist = await entity.readAsLines();
      for (final rawLine in playlist) {
        final line = rawLine.trim();
        if (line.startsWith('#EXT-X-KEY:')) {
          isEncrypted = line.contains('METHOD=AES-128');
        } else if (isEncrypted &&
            line.isNotEmpty &&
            !line.startsWith('#') &&
            line.toLowerCase().endsWith('.ts')) {
          final segment = File('${root.path}${Platform.pathSeparator}$line');
          paths.add(segment.absolute.path.toLowerCase());
        }
      }
    }
    return paths;
  }

  String _rewriteLocalM3u8(String m3u8, Directory rootDir) {
    final pinned = _applyAudioTarget(m3u8);
    final manifest = pinned ?? m3u8;
    final rootPrefix =
        Uri.directory(rootDir.absolute.path).normalizePath().toFilePath();

    String mapUri(String rawUri) {
      var u = rawUri.trim();
      if (u.startsWith('file://')) {
        try {
          u = Uri.parse(u).toFilePath();
        } catch (_) {}
      }
      if (u.startsWith(rootPrefix)) {
        final rel = u.substring(rootPrefix.length).replaceAll('\\', '/');
        final clean = rel.startsWith('/') ? rel.substring(1) : rel;
        return 'http://127.0.0.1:$_port/$clean';
      }
      if (u.startsWith('/') || u.contains(':\\')) {
        // Fallback if playlist points to another directory outside parent: use basename inside root
        final name = u.split(RegExp(r'[/\\]')).last;
        return 'http://127.0.0.1:$_port/$name';
      }
      return u;
    }

    final sb = StringBuffer();
    for (final raw in manifest.split('\n')) {
      final line = raw.trimRight();
      if (line.isEmpty) {
        sb.writeln();
        continue;
      }
      if (line.startsWith('#')) {
        var rewritten = line;
        if (pinned == null && line.startsWith('#EXT-X-MEDIA:TYPE=AUDIO')) {
          rewritten = _normalizeAudioTrackLine(rewritten);
        }
        rewritten = rewritten.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (m) {
          return 'URI="${mapUri(m.group(1)!)}"';
        });
        sb.writeln(rewritten);
      } else {
        sb.writeln(mapUri(line));
      }
    }
    return sb.toString();
  }

  String _localMimeType(String lowerPath) {
    if (lowerPath.endsWith('.mp4') || lowerPath.endsWith('.m4v')) {
      return 'video/mp4';
    }
    if (lowerPath.endsWith('.m4s')) return 'video/iso.segment';
    if (lowerPath.endsWith('.m4a') || lowerPath.endsWith('.aac')) {
      return 'audio/mp4';
    }
    if (lowerPath.endsWith('.mkv')) return 'video/x-matroska';
    if (lowerPath.endsWith('.webm')) return 'video/webm';
    if (lowerPath.endsWith('.vtt')) return 'text/vtt';
    if (lowerPath.endsWith('.srt')) return 'application/x-subrip';
    return 'application/octet-stream';
  }

  ({int start, int end})? _parseRange(String? header, int total) {
    if (header == null || !header.toLowerCase().startsWith('bytes=')) {
      return null;
    }
    final spec = header.substring(6).split(',').first.trim();
    final dash = spec.indexOf('-');
    if (dash < 0) return null;
    final startStr = spec.substring(0, dash).trim();
    final endStr = spec.substring(dash + 1).trim();
    int start;
    int end;
    if (startStr.isEmpty) {
      final suffix = int.tryParse(endStr);
      if (suffix == null || suffix <= 0) return null;
      start = total > suffix ? total - suffix : 0;
      end = total - 1;
    } else {
      start = int.tryParse(startStr) ?? -1;
      end = endStr.isEmpty ? total - 1 : (int.tryParse(endStr) ?? total - 1);
      if (end >= total) end = total - 1;
    }
    if (start < 0 || start >= total || end < start) return null;
    return (start: start, end: end);
  }

  Future<void> _serveFileWithRange(
    HttpRequest req,
    File file,
    String mimeType, {
    int startOffset = 0,
  }) async {
    final fileLength = await file.length();
    final total = fileLength - startOffset;
    if (total <= 0) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final rangeHeader = req.headers.value('range');
    req.response.headers
      ..set('access-control-allow-origin', '*')
      ..set('accept-ranges', 'bytes')
      ..set('content-type', mimeType);

    if (rangeHeader != null) {
      final range = _parseRange(rangeHeader, total);
      if (range == null) {
        req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        req.response.headers.set('content-range', 'bytes */$total');
        await req.response.close();
        return;
      }
      final len = range.end - range.start + 1;
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers
        ..set('content-range', 'bytes ${range.start}-${range.end}/$total')
        ..set('content-length', len.toString());
      if (req.method != 'HEAD') {
        await req.response.addStream(file.openRead(
          startOffset + range.start,
          startOffset + range.end + 1,
        ));
      }
      await req.response.close();
      return;
    }

    req.response.statusCode = HttpStatus.ok;
    req.response.headers.set('content-length', total.toString());
    if (req.method != 'HEAD') {
      await req.response.addStream(file.openRead(startOffset));
    }
    await req.response.close();
  }

  Future<List<int>> _collectBytes(Stream<List<int>> stream) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Stream<List<int>> _prependChunk(
    List<int> first,
    StreamIterator<List<int>> rest,
  ) async* {
    yield first;
    try {
      while (await rest.moveNext()) {
        yield rest.current;
      }
    } finally {
      await rest.cancel();
    }
  }

  /// Determines the real CDN URL for an incoming proxy request.
  String _resolveUrl(Uri proxyUri, String originalUrl) {
    final path = proxyUri.path;

    // The entry-point path (/stream, /stream.m3u8, /stream.mp4) → original URL.
    if (_isEntryPath(path)) {
      return originalUrl;
    }

    // All other paths are segment / sub-manifest requests that were rewritten
    // from the original manifest.  Reconstruct against the CDN base.
    final base = Uri.parse(originalUrl);
    final query = proxyUri.query.isNotEmpty ? '?${proxyUri.query}' : '';
    // If the path starts with /http or /https it was originally an absolute URL
    // that we stripped the scheme+host from.
    if (path.startsWith('/https/') || path.startsWith('/http/')) {
      final scheme = path.startsWith('/https/') ? 'https' : 'http';
      final remainder = path.substring(scheme == 'https' ? 7 : 6);
      return '$scheme://$remainder$query';
    }
    return base.resolve('$path$query').toString();
  }

  bool _isEntryPath(String path) =>
      path == '/stream' || path == '/stream.m3u8' || path == '/stream.mp4';

  // ─── HLS manifest rewriting ─────────────────────────────────────────────────

  /// Rewrites every URL in an HLS manifest so that segment and sub-manifest
  /// requests go through the local proxy (preserving all original parameters).
  String _rewriteM3u8(String m3u8, String baseUrl) {
    final base = Uri.parse(baseUrl);
    final pinned = _applyAudioTarget(m3u8);
    final manifest = pinned ?? m3u8;

    // When master playlist has multiple variants:
    // - In Auto mode: keep ALL variants (putting ~720p first for snappy startup
    //   when 4K/1080p high-bitrate variants are present) so ExoPlayer native ABR
    //   adapts seamlessly on segment boundaries without controller teardown.
    // - In fixed quality mode: emit only the best matching variant so ExoPlayer
    //   stays locked to the chosen resolution.
    if (manifest.contains('#EXT-X-STREAM-INF')) {
      return _rewriteMasterPlaylistWithQuality(
        manifest,
        base,
        audioPinned: pinned != null,
        keepAllForAuto: _qualityTarget == VideoQuality.auto,
      );
    }

    final sb = StringBuffer();
    for (final raw in manifest.split('\n')) {
      final line = raw.trimRight(); // keep leading spaces, strip trailing \r
      if (line.isEmpty) {
        sb.writeln();
        continue;
      }
      if (line.startsWith('#')) {
        // Handle audio tracks: prioritize English as default and autoselect.
        // Skipped when the user pinned a specific track — that line is already
        // marked DEFAULT=YES by _applyAudioTarget.
        String rewritten = line;
        if (pinned == null && line.startsWith('#EXT-X-MEDIA:TYPE=AUDIO')) {
          rewritten = _normalizeAudioTrackLine(rewritten);
        }
        // Rewrite URI="…" attributes inside tags (#EXT-X-KEY, #EXT-X-MAP, #EXT-X-MEDIA, etc.)
        sb.writeln(_rewriteTagUris(rewritten, base));
      } else {
        // Segment or sub-manifest URL (relative or absolute).
        sb.writeln(_proxyUrl(line.trim(), base));
      }
    }
    return sb.toString();
  }

  /// Keeps only the audio rendition matching the user's chosen language and
  /// marks it as the default. Returns null when nothing was pinned (target
  /// unset, no renditions, no match) so callers keep the default heuristics.
  String? _applyAudioTarget(String m3u8) {
    final target = _audioTargetLanguage;
    if (target == null || !m3u8.contains('#EXT-X-MEDIA:TYPE=AUDIO')) {
      return null;
    }

    final audioLines = <String>[];
    for (final raw in m3u8.split('\n')) {
      final line = raw.trimRight();
      if (line.startsWith('#EXT-X-MEDIA:TYPE=AUDIO')) audioLines.add(line);
    }
    if (audioLines.isEmpty) return null;

    int picked = audioLines.indexWhere((l) => _audioLineMatches(l, target));
    if (picked < 0) {
      // No exact match — accept any rendition whose language starts with the
      // target code (e.g. "en" ↔ "en-US").
      final t = target.toLowerCase();
      picked = audioLines.indexWhere((l) {
        final lang = _attr(l, 'LANGUAGE').toLowerCase();
        return lang.isNotEmpty && (lang.startsWith(t) || t.startsWith(lang));
      });
    }
    if (picked < 0) {
      // A lone rendition is the only choice regardless of its language tag;
      // with several, fall back to the English-preference heuristics.
      if (audioLines.length > 1) {
        _log('Audio target "$target" not found; using default track',
            level: LogLevel.warning);
        return null;
      }
      picked = 0;
    }

    final chosen = audioLines[picked];
    final sb = StringBuffer();
    var audioIndex = 0;
    for (final raw in m3u8.split('\n')) {
      final line = raw.trimRight();
      if (line.startsWith('#EXT-X-MEDIA:TYPE=AUDIO')) {
        if (audioIndex++ == picked) sb.writeln(_forceDefault(chosen));
        continue;
      }
      sb.writeln(line);
    }
    return sb.toString();
  }

  String _normalizeSegmentContentType(
    String fetchUrl,
    String upstream, {
    List<int>? headBytes,
  }) {
    final lowerUrl = fetchUrl.toLowerCase();
    final lowerType = upstream.toLowerCase();

    // Subtitles
    if (lowerUrl.contains('.vtt') || lowerType.contains('vtt')) {
      return 'text/vtt; charset=utf-8';
    }
    // Encryption key
    if (lowerUrl.endsWith('.key') || lowerUrl.contains('enc.key')) {
      return 'application/octet-stream';
    }
    // MP4 / fMP4 video
    if (lowerUrl.contains('.mp4') ||
        lowerUrl.contains('.m4s') ||
        lowerUrl.contains('.m4v') ||
        _looksLikeFmp4(headBytes)) {
      return 'video/mp4';
    }
    // Audio
    if (lowerUrl.contains('.m4a') || lowerUrl.contains('.aac')) {
      return 'audio/mp4';
    }
    if (lowerUrl.contains('.mp3')) {
      return 'audio/mpeg';
    }

    // Keep upstream content-type only when it's an actual media type.
    if (upstream.isNotEmpty &&
        (lowerType.startsWith('video/') ||
            lowerType.startsWith('audio/') ||
            lowerType.contains('octet-stream'))) {
      return upstream;
    }

    // Default for disguised HLS video segments (e.g. .html / image/* chunks from CDNs)
    return 'video/mp2t';
  }

  bool _looksLikeFmp4(List<int>? bytes) {
    if (bytes == null || bytes.length < 8) return false;
    final boxType = String.fromCharCodes(bytes.sublist(4, 8));
    return boxType == 'ftyp' ||
        boxType == 'styp' ||
        boxType == 'moof' ||
        boxType == 'sidx' ||
        boxType == 'moov';
  }

  bool _audioLineMatches(String line, String target) {
    final t = target.toLowerCase();
    final lang = _attr(line, 'LANGUAGE').toLowerCase();
    final name = _attr(line, 'NAME').toLowerCase();
    if (lang == t || name == t) return true;
    const codes = {
      'en': ['en', 'eng', 'english'],
      'es': ['es', 'spa', 'spanish'],
      'fr': ['fr', 'fra', 'fre', 'french'],
      'de': ['de', 'deu', 'ger', 'german'],
      'it': ['it', 'ita', 'italian'],
      'pt': ['pt', 'por', 'portuguese'],
      'hi': ['hi', 'hin', 'hindi'],
      'ja': ['ja', 'jpn', 'japanese'],
      'ko': ['ko', 'kor', 'korean'],
      'ar': ['ar', 'ara', 'arabic'],
      'ru': ['ru', 'rus', 'russian'],
    };
    for (final entry in codes.entries) {
      final family = entry.value;
      if (family.contains(t) &&
          (family.contains(lang) || family.contains(name))) {
        return true;
      }
    }
    return false;
  }

  String _attr(String line, String name) =>
      RegExp('$name="([^"]*)"', caseSensitive: false)
          .firstMatch(line)
          ?.group(1) ??
      '';

  String _forceDefault(String line) {
    var modified = line;
    if (modified.contains('DEFAULT=NO')) {
      modified = modified.replaceFirst('DEFAULT=NO', 'DEFAULT=YES');
    } else if (!modified.contains('DEFAULT=')) {
      modified += ',DEFAULT=YES';
    }
    if (modified.contains('AUTOSELECT=NO')) {
      modified = modified.replaceFirst('AUTOSELECT=NO', 'AUTOSELECT=YES');
    } else if (!modified.contains('AUTOSELECT=')) {
      modified += ',AUTOSELECT=YES';
    }
    return modified;
  }

  /// Ensures English audio tracks are marked as DEFAULT=YES and AUTOSELECT=YES,
  /// while non-English tracks with DEFAULT=YES have it cleared so ExoPlayer
  /// defaults to English audio instead of foreign language dubs.
  String _normalizeAudioTrackLine(String line) {
    final lower = line.toLowerCase();
    final isEnglish = lower.contains('language="eng"') ||
        lower.contains('language="en"') ||
        lower.contains('name="english"');

    if (isEnglish) {
      String modified = line;
      if (modified.contains('DEFAULT=NO')) {
        modified = modified.replaceFirst('DEFAULT=NO', 'DEFAULT=YES');
      } else if (!modified.contains('DEFAULT=')) {
        modified += ',DEFAULT=YES';
      }
      if (modified.contains('AUTOSELECT=NO')) {
        modified = modified.replaceFirst('AUTOSELECT=NO', 'AUTOSELECT=YES');
      } else if (!modified.contains('AUTOSELECT=')) {
        modified += ',AUTOSELECT=YES';
      }
      return modified;
    } else {
      // Non-English track: remove DEFAULT=YES and AUTOSELECT=YES
      String modified = line;
      if (modified.contains('DEFAULT=YES')) {
        modified = modified.replaceFirst('DEFAULT=YES', 'DEFAULT=NO');
      }
      if (modified.contains('AUTOSELECT=YES')) {
        modified = modified.replaceFirst('AUTOSELECT=YES', 'AUTOSELECT=NO');
      }
      return modified;
    }
  }

  String _rewriteMasterPlaylistWithQuality(
    String m3u8,
    Uri base, {
    bool audioPinned = false,
    bool keepAllForAuto = false,
  }) {
    final lines = m3u8.split('\n');
    final headerLines = <String>[];
    final mediaLines = <String>[];
    final variants = <_VariantEntry>[];

    for (int i = 0; i < lines.length; i++) {
      final line = lines[i].trimRight();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT-X-STREAM-INF:')) {
        int height = 0;
        int bandwidth = 0;
        final resMatch = RegExp(r'RESOLUTION=\d+x(\d+)').firstMatch(line);
        if (resMatch != null) height = int.tryParse(resMatch.group(1)!) ?? 0;
        final bandwidthMatch = RegExp(r'BANDWIDTH=(\d+)').firstMatch(line);
        if (bandwidthMatch != null) {
          bandwidth = int.tryParse(bandwidthMatch.group(1)!) ?? 0;
        }

        String? streamUrl;
        for (int j = i + 1; j < lines.length; j++) {
          final next = lines[j].trim();
          if (next.isNotEmpty && !next.startsWith('#')) {
            streamUrl = next;
            i = j;
            break;
          }
        }
        if (streamUrl != null) {
          variants.add(_VariantEntry(
            tag: _rewriteTagUris(line, base),
            url: _proxyUrl(streamUrl, base),
            sourceUrl: streamUrl.startsWith('http://') ||
                    streamUrl.startsWith('https://')
                ? streamUrl
                : base.resolve(streamUrl).toString(),
            height: height,
            bandwidth: bandwidth,
          ));
        }
      } else if (line.startsWith('#EXT-X-MEDIA:')) {
        String mediaLine = line;
        if (!audioPinned && line.startsWith('#EXT-X-MEDIA:TYPE=AUDIO')) {
          mediaLine = _normalizeAudioTrackLine(mediaLine);
        }
        mediaLines.add(_rewriteTagUris(mediaLine, base));
      } else if (line.startsWith('#EXTM3U') ||
          line.startsWith('#EXT-X-VERSION')) {
        headerLines.add(_rewriteTagUris(line, base));
      } else if (variants.isEmpty) {
        headerLines.add(_rewriteTagUris(line, base));
      }
    }

    if (variants.isEmpty) {
      return m3u8;
    }

    // Best-first copy for quality lookahead: bandwidth is the truest quality
    // signal (RESOLUTION is often missing), height breaks ties.
    _knownVariants = List<_VariantEntry>.of(variants)
      ..sort((a, b) {
        final byBandwidth = b.bandwidth.compareTo(a.bandwidth);
        if (byBandwidth != 0) return byBandwidth;
        return (b.height > 0 ? b.height : 0)
            .compareTo(a.height > 0 ? a.height : 0);
      });
    final variantSummary = _knownVariants
        .map((variant) => '${variant.height}p/${variant.bandwidth}bps')
        .join(', ');
    _log('HLS variants discovered: $variantSummary');

    if (keepAllForAuto) {
      // Put a balanced 720p variant first so frame 1 starts quickly without
      // initial 4K buffering stall, then retain every variant so ExoPlayer's
      // native HLS ABR steps smoothly between resolutions mid-playback.
      variants.sort((a, b) {
        final diffA = ((a.height > 0 ? a.height : 720) - 720).abs();
        final diffB = ((b.height > 0 ? b.height : 720) - 720).abs();
        return diffA.compareTo(diffB);
      });
    } else if (_qualityTarget == VideoQuality.highest) {
      variants.sort((a, b) => b.height.compareTo(a.height));
    } else {
      int targetHeight = _qualityTargetHeightOverride ?? 1080;
      if (_qualityTargetHeightOverride == null) switch (_qualityTarget) {
        case VideoQuality.uhd4k:
          targetHeight = 2160;
          break;
        case VideoQuality.fullHd1080:
        case VideoQuality.highest:
          targetHeight = 1080;
          break;
        case VideoQuality.hd720:
          targetHeight = 720;
          break;
        case VideoQuality.sd480:
          targetHeight = 480;
          break;
        case VideoQuality.auto:
          targetHeight = 720;
          break;
      }

      int heightOf(_VariantEntry variant) =>
          variant.height > 0 ? variant.height : 720;
      // A fixed preference is a target, not a minimum or a promise. Choose
      // the available rendition with the smallest resolution distance so a
      // missing 720p rung can fall back either up or down (e.g. 1080p when it
      // is closer than the next lower option). On an exact tie prefer the
      // lower resolution to reduce bandwidth and startup risk.
      variants.sort((a, b) {
        final distanceA = (heightOf(a) - targetHeight).abs();
        final distanceB = (heightOf(b) - targetHeight).abs();
        final byDistance = distanceA.compareTo(distanceB);
        if (byDistance != 0) return byDistance;
        final byLowerHeight = heightOf(a).compareTo(heightOf(b));
        if (byLowerHeight != 0) return byLowerHeight;
        return b.bandwidth.compareTo(a.bandwidth);
      });
    }

    final sb = StringBuffer();
    for (final h in headerLines) {
      sb.writeln(h);
    }
    for (final m in mediaLines) {
      sb.writeln(m);
    }
    if (keepAllForAuto) {
      for (final v in variants) {
        sb.writeln(v.tag);
        sb.writeln(v.url);
      }
    } else {
      // Emit only the selected variant when a fixed quality target is requested
      // so ExoPlayer stays locked to the chosen resolution.
      final best = variants.first;
      _log(
        'HLS rendition selected: ${best.height}p/${best.bandwidth}bps '
        '(target=${_qualityTargetHeightOverride ?? _qualityTarget.name})',
      );
      sb.writeln(best.tag);
      sb.writeln(best.url);
    }
    return sb.toString();
  }

  String _rewriteTagUris(String tag, Uri base) {
    return tag.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (m) {
      return 'URI="${_proxyUrl(m.group(1)!, base)}"';
    });
  }

  /// Converts a CDN URL (absolute or relative) to a proxy URL.
  String _proxyUrl(String url, Uri base) {
    final Uri resolved;
    if (url.startsWith('http://') || url.startsWith('https://')) {
      resolved = Uri.parse(url);
    } else {
      resolved = base.resolve(url);
    }

    // Encode scheme + host[:port] into the path so the proxy reconstructs it cleanly.
    final scheme = resolved.scheme; // http or https
    final hostPort =
        resolved.hasPort ? '${resolved.host}:${resolved.port}' : resolved.host;
    final encodedPath = '/$scheme/$hostPort${resolved.path}';
    final query = resolved.query.isNotEmpty ? '?${resolved.query}' : '';
    return 'http://127.0.0.1:$_port$encodedPath$query';
  }

  static void _log(String msg, {LogLevel level = LogLevel.info}) =>
      DiagnosticService.instance.log('StreamProxy', msg, level: level);

  // ─── Pre-buffering ────────────────────────────────────────────────────────

  /// Remembers the segment list of a media playlist so a completed segment
  /// request can locate its successors. Only non-master playlists qualify —
  /// their URI lines are the media segments themselves.
  void _learnPlaylistSegments(String playlistUrl, String body) {
    final lines = body.split('\n');
    final segments = <String>[];
    final base = Uri.tryParse(playlistUrl);
    if (base == null) return;
    var durationSum = 0.0;
    var durationCount = 0;
    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXTINF:')) {
        // #EXTINF:<duration>,<title> — read-ahead aims at a time budget, so it
        // needs to know how many seconds a segment is worth.
        final comma = line.indexOf(',');
        final value = double.tryParse(
          line.substring(8, comma < 0 ? line.length : comma).trim(),
        );
        if (value != null && value > 0) {
          durationSum += value;
          durationCount++;
        }
        continue;
      }
      if (line.startsWith('#')) continue;
      try {
        segments.add(base.resolve(line).toString());
      } catch (_) {}
      if (segments.length > 20000) break;
    }
    if (segments.length < 2) return;
    // Keep the map small — live playlists refresh constantly and old variant
    // playlists are dead weight.
    if (_playlistSegments.length >= 8) {
      final oldest = _playlistSegments.keys.first;
      _playlistSegments.remove(oldest);
      _playlistSegmentDuration.remove(oldest);
    }
    _playlistSegments[playlistUrl] = segments;
    if (durationCount > 0) {
      _playlistSegmentDuration[playlistUrl] = durationSum / durationCount;
    }
    if (body.contains('#EXT-X-ENDLIST')) {
      _vodPlaylists.add(playlistUrl);
    }
  }

  /// Locates [segmentUrl] in a learned playlist.
  ({String key, List<String> segments, int index})? _locateSegment(
      String segmentUrl) {
    for (final entry in _playlistSegments.entries) {
      final i = entry.value.indexOf(segmentUrl);
      if (i >= 0) return (key: entry.key, segments: entry.value, index: i);
    }
    return null;
  }

  /// After a segment finishes relaying, find it in a known playlist and
  /// prefetch the next [_prefetchDepth] segments into memory. When the player
  /// asks for them moments later the proxy answers instantly instead of
  /// waiting on the upstream CDN — this is the pre-buffering strategy.
  ///
  /// Also keeps quality lookahead warm: the top variant on fast links (so an
  /// upgrade is instant) and the lowest variant always (so a downgrade never
  /// rebuffers — its segments are small enough to get through degraded links).
  Future<void> _prefetchNeighbors(String segmentUrl) async {
    // A pinned quality can't be relaxed to fit a slow link, so the fixed-depth
    // neighbour burst below — which shrinks, even to zero, as throughput drops
    // — is the wrong tool: it gives up exactly when the buffer is needed most.
    // Keep the same variant pulled further ahead instead.
    if (_qualityPinned) {
      unawaited(_pumpReadAhead());
      return;
    }
    if (_prefetchDepth <= 0) return;
    // On a measured-slow link, prefetching several segments at once steals
    // bandwidth from the segment the player actually needs next — shrink the
    // depth (or skip entirely) until throughput recovers.
    final bps = estimatedThroughputBytesPerSec;
    var depth = _prefetchDepth;
    if (bps > 0 && bps < 400000) {
      depth = 0;
    } else if (bps > 0 && bps < 1500000) {
      depth = depth.clamp(0, 1);
    }
    final loc = _locateSegment(segmentUrl);
    if (loc == null) return;
    if (depth > 0) {
      final upcoming = <String>[];
      for (var i = loc.index + 1;
          i < loc.segments.length && i <= loc.index + depth;
          i++) {
        upcoming.add(loc.segments[i]);
      }
      if (_lowMemoryPrefetch) {
        unawaited(_prefetchSequentially(upcoming));
      } else {
        for (final url in upcoming) {
          unawaited(_prefetchSegment(url));
        }
      }
    }
    // The hi-res lookahead is the heaviest fetch in the burst. On a TV box it
    // would monopolise the link the decoder needs, so it is dropped there.
    if (!_lowMemoryPrefetch) {
      unawaited(_prefetchHiResLookahead(loc.key, loc.index));
    }
    unawaited(_prefetchLowResLookahead(loc.key, loc.index));
  }

  /// Low-memory sibling of the neighbour burst: pulls the upcoming segments
  /// one at a time, standing down whenever the player is mid-download so the
  /// segment it is actually waiting on always gets the link first. A relay
  /// that never clears must not wedge prefetch, so the wait is bounded.
  Future<void> _prefetchSequentially(List<String> urls) async {
    if (_sequentialPrefetchRunning) return;
    _sequentialPrefetchRunning = true;
    try {
      for (final url in urls) {
        if (!_lowMemoryPrefetch) return;
        var waited = 0;
        while (_activeMediaRelays > 0 && waited < 10) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          waited++;
        }
        if (!_lowMemoryPrefetch) return;
        await _prefetchSegment(url);
      }
    } finally {
      _sequentialPrefetchRunning = false;
    }
  }

  /// Warms the lowest-quality variant around the current playhead. Called by
  /// the player when a stall suggests the link can't sustain the current
  /// quality — the subsequent downgrade then lands on cached segments
  /// instead of rebuffering. Safe to call repeatedly; the prefetch cache
  /// dedupes.
  void warmLowQualityVariant() {
    // Pointless when the quality is pinned: the low variant will never be
    // switched to, and fetching it would just steal bandwidth from the
    // read-ahead chain.
    if (_qualityPinned) return;
    final seg = _lastMediaSegmentUrl;
    if (seg == null) return;
    final loc = _locateSegment(seg);
    if (loc == null) return;
    unawaited(_prefetchLowResLookahead(loc.key, loc.index, ahead: 3));
  }

  /// Sustained read-ahead for a pinned quality.
  ///
  /// With the variant locked the player can no longer dodge a slow link by
  /// stepping down, so the only way to avoid buffering is to have the next
  /// segment already local before playback reaches it. This keeps a time-based
  /// cushion ([_readAheadTargetSeconds]) topped up ahead of the playhead,
  /// fetching one segment at a time, and yields the moment the player starts
  /// downloading a segment of its own — so it fills the gaps *between* the
  /// player's requests instead of competing with them.
  Future<void> _pumpReadAhead() async {
    if (!_qualityPinned || _readAheadRunning) return;
    _readAheadRunning = true;
    final failed = <String>{};
    try {
      while (_qualityPinned) {
        if (_prefetchCacheBytes >= _prefetchCacheLimit) return;
        // Yield while the player is mid-download — its segment comes first.
        if (_activeMediaRelays > 0) return;
        final loc = _locateSegment(_lastMediaSegmentUrl ?? '');
        if (loc == null) return;
        final duration = _playlistSegmentDuration[loc.key] ?? 6.0;
        final target =
            (_readAheadTargetSeconds / (duration > 0 ? duration : 6.0))
                .ceil()
                .clamp(1, 60);
        String? next;
        for (var i = loc.index + 1;
            i < loc.segments.length && i <= loc.index + target;
            i++) {
          final url = loc.segments[i];
          if (_prefetchCache.containsKey(url) || failed.contains(url)) {
            continue;
          }
          next = url;
          break;
        }
        if (next == null) return; // cushion full to target
        await _prefetchSegment(next);
        if (!_prefetchCache.containsKey(next)) failed.add(next);
      }
    } finally {
      _readAheadRunning = false;
    }
  }

  /// Keeps the next [ahead] segments of the *lowest* quality variant warm.
  /// Unlike hi-res lookahead this runs on every link — 480p segments are a
  /// fraction of the size, so they still download when the connection is
  /// too weak for the current quality.
  Future<void> _prefetchLowResLookahead(String playlistKey, int index,
      {int ahead = 2}) async {
    if (_knownVariants.length < 2) return;
    if (!_vodPlaylists.contains(playlistKey)) return;
    final low = _knownVariants.last;
    if (low.sourceUrl == playlistKey) return; // already on the lowest rung

    var segments = _playlistSegments[low.sourceUrl];
    if (segments == null) {
      segments = await _fetchPlaylistSegments(low.sourceUrl);
      if (segments == null || segments.isEmpty) return;
    }
    final urls = <String>[];
    for (var i = index + 1; i < segments.length && i <= index + ahead; i++) {
      urls.add(segments[i]);
    }
    if (_lowMemoryPrefetch) {
      unawaited(_prefetchSequentially(urls));
    } else {
      for (final url in urls) {
        unawaited(_prefetchSegment(url));
      }
    }
  }

  /// Netflix-style lookahead: when the measured link is fast enough, keep the
  /// next couple of segments of the *top* quality variant warm in the prefetch
  /// cache. If ABR/quality selection upgrades mid-movie those segments are
  /// already local — the switch is instant instead of rebuffering.
  Future<void> _prefetchHiResLookahead(String playlistKey, int index) async {
    // Only meaningful when the player can actually switch variants.
    if (_qualityTarget != VideoQuality.auto &&
        _qualityTarget != VideoQuality.highest) {
      return;
    }
    // VOD only — live windows shift and hi-res edge segments may not exist.
    if (!_vodPlaylists.contains(playlistKey)) return;
    // ~24 Mbps sustained: genuinely fast link, worth spending on lookahead.
    final bps = estimatedThroughputBytesPerSec;
    if (bps <= 0 || bps < 3000000) return;
    if (_knownVariants.length < 2) return;

    final top = _knownVariants.first;
    if (top.sourceUrl == playlistKey) return; // already on the best variant

    var segments = _playlistSegments[top.sourceUrl];
    if (segments == null) {
      segments = await _fetchPlaylistSegments(top.sourceUrl);
      if (segments == null || segments.isEmpty) return;
    }
    // Variant playlists describe the same content in the same order, so the
    // playhead index in the current playlist maps onto the top variant.
    for (var i = index + 1; i < segments.length && i <= index + 2; i++) {
      unawaited(_prefetchSegment(segments[i]));
    }
  }

  /// Fetches a variant's media playlist upstream and learns its segment list.
  /// Returns null on any failure — lookahead is best-effort.
  Future<List<String>?> _fetchPlaylistSegments(String playlistUrl) async {
    if (_playlistFetchInFlight.contains(playlistUrl)) return null;
    _playlistFetchInFlight.add(playlistUrl);
    try {
      final req = http.Request('GET', Uri.parse(playlistUrl))
        ..headers.addAll(_headers)
        ..followRedirects = true
        ..maxRedirects = 5;
      final res = await _client.send(req).timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) return null;
      final bytes =
          await _collectBytes(res.stream).timeout(const Duration(seconds: 15));
      final body = utf8.decode(bytes, allowMalformed: true);
      if (!body.contains('#EXTM3U')) return null;
      _learnPlaylistSegments(playlistUrl, body);
      return _playlistSegments[playlistUrl];
    } catch (_) {
      return null;
    } finally {
      _playlistFetchInFlight.remove(playlistUrl);
    }
  }

  Future<void> _prefetchSegment(String url) async {
    if (_prefetchCache.containsKey(url) || _prefetchInFlight.contains(url)) {
      return;
    }
    _prefetchInFlight.add(url);
    try {
      final req = http.Request('GET', Uri.parse(url))
        ..headers.addAll(_headers)
        ..followRedirects = true
        ..maxRedirects = 5;
      final res = await _client.send(req).timeout(const Duration(seconds: 20));
      if (res.statusCode != 200) return;
      final declared = int.tryParse(res.headers['content-length'] ?? '');
      if (declared != null && declared > _prefetchCacheLimit ~/ 2) return;
      final bytes = await _collectBytes(res.stream);
      if (bytes.length > _prefetchCacheLimit ~/ 2) return;
      _storePrefetched(
        url,
        bytes,
        res.headers['content-type'] ?? 'video/mp2t',
      );
    } catch (_) {
      // Prefetch is best-effort — the real request path is untouched.
    } finally {
      _prefetchInFlight.remove(url);
    }
  }

  void _storePrefetched(String url, List<int> bytes, String contentType) {
    if (_prefetchCache.containsKey(url)) return;
    _prefetchCache[url] = _CachedSegment(bytes, contentType);
    _prefetchCacheBytes += bytes.length;
    // Evict oldest entries until back under the byte budget.
    while (_prefetchCacheBytes > _prefetchCacheLimit &&
        _prefetchCache.isNotEmpty) {
      final oldest = _prefetchCache.keys.first;
      _prefetchCacheBytes -= _prefetchCache[oldest]!.bytes.length;
      _prefetchCache.remove(oldest);
    }
  }
}

class _VariantEntry {
  final String tag;
  final String url;

  /// Upstream (non-proxy) media-playlist URL — used to match the variant the
  /// player is actually on and to fetch sibling variant playlists for
  /// hi-res lookahead prefetch.
  final String sourceUrl;
  final int height;
  final int bandwidth;

  const _VariantEntry({
    required this.tag,
    required this.url,
    required this.sourceUrl,
    required this.height,
    required this.bandwidth,
  });
}

class _CachedSegment {
  final List<int> bytes;
  final String contentType;
  const _CachedSegment(this.bytes, this.contentType);
}
