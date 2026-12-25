import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:flutter_chrome_cast/flutter_chrome_cast.dart';

import 'diagnostic_service.dart';

import 'platform_media_channel.dart';
import 'bingeapi_resolver_service.dart';

/// Short-lived, token-protected HTTP bridge for Google Cast receivers.
///
/// A Chromecast cannot read the sender phone's loopback proxy or local files,
/// and its standard media request does not inherit provider headers. This bridge
/// exposes only the currently selected media over the local network and keeps
/// provider headers on the phone.
class CastBridgeService {
  CastBridgeService._();

  static final CastBridgeService instance = CastBridgeService._();

  HttpServer? _server;
  http.Client? _client;
  String? _token;
  String? _lanAddress;
  String? _sourceUrl;
  String? _localPath;
  String? _localRoot;
  String? _temporaryLocalCopy;
  Set<String> _encryptedLocalTsPaths = const {};
  Map<String, String> _headers = const {};
  String? _initialManifest;
  List<String> _obfHosts = const [];
  // Hosts explicitly referenced by media URIs in the active HLS playlists.
  // Some providers serve manifests and segments from different CDN hosts and
  // require the same authorization/cookie headers on both.
  final Set<String> _manifestResourceHosts = <String>{};

  bool get isRunning => _server != null;

  static const String _logTag = 'CastBridge';

  void _logInfo(String message, [String? details]) =>
      DiagnosticService.instance.info(_logTag, message, details);

  void _logWarn(String message, [String? details]) =>
      DiagnosticService.instance.warn(_logTag, message, details);

  void _logError(String message, Object error, StackTrace stack) =>
      DiagnosticService.instance.error(_logTag, message, error, stack);

  String _safeUriSummary(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null) return 'uri=invalid';
    final path = uri.path;
    final extension = _resourceKind(path);
    final queryKeys = uri.queryParametersAll.keys.toList()..sort();
    return 'scheme=${uri.scheme.isEmpty ? 'relative' : uri.scheme}, '
        'host=${uri.host.isEmpty ? 'none' : uri.host}, '
        'pathExt=$extension, pathSegments=${uri.pathSegments.length}, '
        'queryKeys=${queryKeys.isEmpty ? 'none' : queryKeys.join(',')}';
  }

  Map<String, int> _manifestResourceSummary(String body, Uri base) {
    final extensions = <String, int>{};
    final hosts = <String>{};
    var uriCount = 0;
    var unresolvedCount = 0;
    for (final raw in body.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final values = <String>[];
      if (line.startsWith('#')) {
        values.addAll(RegExp(r'URI="([^"]+)"')
            .allMatches(line)
            .map((match) => match.group(1)!));
      } else {
        values.add(line);
      }
      for (final value in values) {
        final resolved = _resolveMediaUri(value, base);
        if (resolved == null) {
          unresolvedCount++;
          continue;
        }
        uriCount++;
        hosts.add(resolved.host);
        final extension = _resourceKind(resolved.path);
        extensions[extension] = (extensions[extension] ?? 0) + 1;
      }
    }
    _logInfo(
      'HLS manifest resource map: uriCount=$uriCount, '
      'unresolved=$unresolvedCount, hosts=${hosts.isEmpty ? 'none' : hosts.join(',')}, '
      'extensions=${extensions.entries.map((e) => '${e.key}:${e.value}').join(',')}',
    );
    return extensions;
  }

  String _resourceKind(String value) {
    final uri = Uri.tryParse(value);
    final path = (uri?.path ?? value).toLowerCase();
    final extension = path.contains('.')
        ? path.substring(path.lastIndexOf('.') + 1)
        : 'extensionless';
    return extension.length > 8 ? 'unknown' : extension;
  }

  /// Starts a Cast session and waits until the receiver is actually connected.
  /// The plugin's startSessionWithDevice result only confirms that the request
  /// was accepted; loading media before ConnectionStateConnected is a race.
  Future<void> connectToDevice(GoogleCastDevice device) async {
    final stopwatch = Stopwatch()..start();
    _logInfo('Connecting to Cast receiver.');
    try {
      final manager = GoogleCastSessionManager.instance;
      var current = manager.currentSession;
      if (current?.device?.friendlyName != device.friendlyName) {
        if (current != null) {
          await manager.endSessionAndStopCasting();
        }
        final started = await manager.startSessionWithDevice(device);
        if (!started && manager.currentSession == null) {
          throw StateError('Could not start the requested Cast session.');
        }
      }
      if (manager.hasConnectedSession &&
          manager.currentSession?.device?.friendlyName == device.friendlyName) {
        _logInfo('Cast receiver was already connected.');
        return;
      }
      await manager.currentSessionStream
          .firstWhere((session) =>
              session?.connectionState == GoogleCastConnectState.connected &&
              session?.device?.friendlyName == device.friendlyName)
          .timeout(const Duration(seconds: 25));
      _logInfo('Cast receiver connected in ${stopwatch.elapsedMilliseconds}ms.');
    } catch (error, stack) {
      _logError('Cast receiver connection failed after ${stopwatch.elapsedMilliseconds}ms.', error, stack);
      rethrow;
    }
  }

  Future<Uri> startStream({
    required String url,
    Map<String, String> headers = const {},
    String? initialManifest,
    List<String> obfHosts = const [],
  }) async {
    final parsed = Uri.tryParse(url);
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https')) {
      final error = ArgumentError('The stream URL is not an HTTP or HTTPS address.');
      _logError('Cast rejected an unsupported media URL scheme.', error, StackTrace.current);
      throw error;
    }
    _logInfo('Preparing network media for Cast (resource type: ${_resourceKind(url)}).');
    try {
      await _start();
    } catch (error, stack) {
      _logError('Failed to prepare Cast network bridge.', error, stack);
      rethrow;
    }
    _sourceUrl = url;
    _headers = Map.unmodifiable(headers);
    _initialManifest = initialManifest;
    _obfHosts = List.unmodifiable(obfHosts);
    _localPath = null;
    _localRoot = null;
    final hls = _isHls(url, initialManifest);
    _logInfo('Cast media bridge ready (protocol: ${hls ? 'HLS' : 'progressive'}).');
    return _entryUri(hls ? 'application/x-mpegURL' : _mimeFor(url));
  }

  Future<Uri> startLocalMedia(String path) async {
    try {
      return await _startLocalMedia(path);
    } catch (error, stack) {
      _logError('Local media Cast setup failed.', error, stack);
      rethrow;
    }
  }

  Future<Uri> _startLocalMedia(String path) async {
    _logInfo('Preparing local media for Cast (type: ${_resourceKind(path)}).');
    final resolved = path.startsWith('file://')
        ? Uri.parse(path).toFilePath()
        : path;
    final materialized = resolved.startsWith('content://')
        ? await PlatformMediaChannel.copyContentUriToCache(resolved)
        : resolved;
    if (materialized == null || materialized.isEmpty) {
      final error = UnsupportedError('Could not materialize local media.');
      _logError('Failed to prepare local media for Cast.', error, StackTrace.current);
      throw UnsupportedError('Cinesphere could not read this downloaded file for Cast.');
    }
    final file = File(materialized);
    if (!await file.exists()) {
      final error = FileSystemException('Downloaded media file was not found.', resolved);
      _logError('Local media file is missing for Cast.', error, StackTrace.current);
      throw FileSystemException('Downloaded media file was not found.', resolved);
    }
    try {
      await _start();
    } catch (error, stack) {
      _logError('Failed to start Cast bridge for local media.', error, stack);
      rethrow;
    }
    _localPath = file.absolute.path;
    _localRoot = file.parent.absolute.path;
    _encryptedLocalTsPaths = file.path.toLowerCase().endsWith('.m3u8')
        ? await _findEncryptedLocalTsPaths(file.parent)
        : const {};
    _temporaryLocalCopy =
        materialized != resolved ? file.absolute.path : null;
    _sourceUrl = null;
    _headers = const {};
    _initialManifest = null;
    _logInfo('Cast local media bridge ready.');
    return _entryUri(file.path.toLowerCase().endsWith('.m3u8')
        ? 'application/x-mpegURL'
        : _mimeFor(file.path));
  }

  Future<void> _start() async {
    _logInfo('Starting local Cast media bridge.');
    await stop();
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
      includeLinkLocal: false,
    );
    final preferredInterfaces = interfaces.where((interface) {
      final name = interface.name.toLowerCase();
      return name.contains('wlan') ||
          name.contains('wifi') ||
          name.contains('eth') ||
          name.contains('en');
    });
    final orderedInterfaces = [
      ...preferredInterfaces,
      ...interfaces.where((interface) => !preferredInterfaces.contains(interface)),
    ];
    String? address;
    for (final interface in orderedInterfaces) {
      for (final candidate in interface.addresses) {
        if (!candidate.isLoopback &&
            !candidate.address.startsWith('169.254.')) {
          address = candidate.address;
          break;
        }
      }
      if (address != null) break;
    }
    if (address == null) {
      final error = StateError('No usable LAN IPv4 interface found.');
      _logError('Cast bridge could not find a LAN interface.', error, StackTrace.current);
      throw StateError('Connect the phone and Chromecast to the same Wi-Fi network.');
    }

    final random = Random.secure();
    final tokenBytes = List<int>.generate(24, (_) => random.nextInt(256));
    _token = base64Url.encode(tokenBytes).replaceAll('=', '');
    _lanAddress = address;
    _client = http.Client();
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    } catch (error, stack) {
      _client?.close();
      _client = null;
      _logError('Could not bind the local Cast HTTP server.', error, stack);
      rethrow;
    }
    _server!.listen(_handle, onError: (Object error, StackTrace stack) {
      _logError('Cast bridge HTTP server listener failed.', error, stack);
    });
    _logInfo('Cast bridge listening on a local network interface.');
  }

  Uri _entryUri(String mime) {
    final server = _server!;
    return Uri.parse('http://$_lanAddress:${server.port}/$_token/stream?mime=${Uri.encodeQueryComponent(mime)}');
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    _client?.close();
    _client = null;
    if (server != null) await server.close(force: true);
    final temporary = _temporaryLocalCopy;
    _temporaryLocalCopy = null;
    if (temporary != null) {
      try {
        await File(temporary).delete();
      } catch (_) {}
    }
    _token = null;
    _lanAddress = null;
    _sourceUrl = null;
    _localPath = null;
    _localRoot = null;
    _encryptedLocalTsPaths = const {};
    _headers = const {};
    _initialManifest = null;
    _obfHosts = const [];
    _manifestResourceHosts.clear();
  }

  /// Decode URL-safe route segments generated without Base64 padding.
  /// Android/Chromecast requests can contain path segments whose encoded
  /// length is not divisible by four; normalize before decoding.
  @visibleForTesting
  static String decodeRouteSegment(String segment) =>
      utf8.decode(base64Url.decode(base64Url.normalize(segment)));

  Future<void> _handle(HttpRequest request) async {
    final stopwatch = Stopwatch()..start();
    final route = request.uri.pathSegments.length > 1
        ? request.uri.pathSegments[1]
        : 'invalid';
    try {
      final segments = request.uri.pathSegments;
      if (segments.length < 2 || segments.first != _token) {
        _logWarn('Rejected Cast bridge request with invalid session token.');
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        _logWarn('Rejected unsupported Cast bridge method: ${request.method}.');
        request.response.statusCode = HttpStatus.methodNotAllowed;
        await request.response.close();
        return;
      }

      final isHead = request.method == 'HEAD';
      if (segments[1] == 'stream') {
        final local = _localPath;
        if (local != null) {
          await _serveLocalPath(request, local, isHead: isHead);
          return;
        }
        final url = _sourceUrl;
        if (url == null) {
          request.response.statusCode = HttpStatus.serviceUnavailable;
          await request.response.close();
          return;
        }
        final manifest = _initialManifest;
        if (manifest != null && _isHls(url, manifest)) {
          await _serveManifest(request, manifest, Uri.parse(url),
              isHead: isHead);
          return;
        }
        await _serveUpstream(request, url, isHead: isHead, isRootStream: true);
        return;
      }

      if (segments.length != 3) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      late final String decoded;
      try {
        decoded = decodeRouteSegment(segments[2]);
      } on FormatException {
        _logWarn('Rejected malformed Cast bridge resource path.');
        request.response.statusCode = HttpStatus.badRequest;
        await request.response.close();
        return;
      }
      if (segments[1] == 'u') {
        final uri = Uri.tryParse(decoded);
        if (uri == null ||
            (uri.scheme != 'http' && uri.scheme != 'https')) {
          request.response.statusCode = HttpStatus.badRequest;
          await request.response.close();
          return;
        }
        await _serveUpstream(request, uri.toString(), isHead: isHead);
      } else if (segments[1] == 'f') {
        await _serveLocalPath(request, decoded, isHead: isHead);
      } else {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      }
    } catch (error, stack) {
      _logError('Cast bridge request failed (route: $route, method: ${request.method}, elapsed: ${stopwatch.elapsedMilliseconds}ms).', error, stack);
      try {
        request.response.statusCode = HttpStatus.badGateway;
        request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        await request.response.close();
      } catch (_) {}
    }
  }

  /// Provider credentials are valid for the origin that issued them.
  /// Do not forward cookies or authorization to third-party CDN/ad hosts
  /// referenced by an HLS playlist.
  Map<String, String> _headersForResource(Uri target) {
    final source = Uri.tryParse(_sourceUrl ?? '');
    if (source == null || shouldForwardSensitiveHeaders(
      source: source,
      target: target,
      manifestHosts: _manifestResourceHosts,
    )) {
      return Map<String, String>.from(_headers);
    }
    const sensitive = {
      'authorization',
      'cookie',
      'proxy-authorization',
      'x-api-key',
    };
    return {
      for (final entry in _headers.entries)
        if (!sensitive.contains(entry.key.toLowerCase())) entry.key: entry.value,
    };
  }

  Future<void> _serveUpstream(
    HttpRequest request,
    String url, {
    required bool isHead,
    bool isRootStream = false,
  }) async {
    final stopwatch = Stopwatch()..start();
    final resourceKind = _resourceKind(url);
    final client = _client;
    if (client == null) throw StateError('Cast bridge is not running.');
    final isObfuscatedManifest =
        BingeApiResolverService.isObfuscatedManifestUrl(url, _obfHosts);
    final upstreamUrl = isObfuscatedManifest
        ? BingeApiResolverService.rewriteObfuscatedManifestUrl(url)
        : url;
    final targetUri = Uri.parse(upstreamUrl);
    final upstream = http.Request('GET', targetUri)
      ..headers.addAll(_headersForResource(targetUri))
      ..followRedirects = true
      ..maxRedirects = 8;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    if (range != null) upstream.headers[HttpHeaders.rangeHeader] = range;
    // Some media hosts reject HEAD even though their GET endpoint is playable.
    // Cast receivers may probe with HEAD before requesting media bytes.
    if (isHead && range == null) {
      upstream.headers[HttpHeaders.rangeHeader] = 'bytes=0-0';
    }
    upstream.headers.putIfAbsent(HttpHeaders.acceptHeader, () => '*/*');
    _logInfo(
      'Fetching Cast resource (type: $resourceKind, method: GET, '
      '${_safeUriSummary(url)}, range=${range ?? 'none'}).',
    );
    late http.StreamedResponse response;
    try {
      response = await client.send(upstream).timeout(
        const Duration(seconds: 20),
      );
    } catch (error, stack) {
      _logError('Cast upstream request failed (type: $resourceKind, elapsed: ${stopwatch.elapsedMilliseconds}ms).', error, stack);
      rethrow;
    }
    final finalUrl = response.request?.url.toString() ?? url;
    _logInfo(
      'Cast upstream response received (type: $resourceKind, '
      'status: ${response.statusCode}, content-type: ${response.headers['content-type'] ?? 'unknown'}, '
      'final=${_safeUriSummary(finalUrl)}, '
      'length=${response.headers['content-length'] ?? 'unknown'}, '
      'range=${response.headers['content-range'] ?? 'none'}, '
      'accept-ranges=${response.headers['accept-ranges'] ?? 'none'}, '
      'elapsed: ${stopwatch.elapsedMilliseconds}ms).',
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _logWarn('Cast upstream returned HTTP ${response.statusCode} for resource type $resourceKind.');
    }
    final contentType = response.headers['content-type'] ?? _mimeFor(url);
    if (isHtmlMediaResponse(contentType)) {
      _logWarn(
        'Cast media request returned HTML instead of media '
        '(type: $resourceKind, status: ${response.statusCode}, '
        'requested=${_safeUriSummary(url)}, final=${_safeUriSummary(finalUrl)}, '
        'server=${response.headers['server'] ?? 'unknown'}, '
        'locationHeader=${response.headers.containsKey('location')}, '
        'bodyLength=${response.headers['content-length'] ?? 'unknown'}).',
      );
      await response.stream.listen((_) {}).cancel();
      request.response
        ..statusCode = HttpStatus.badGateway
        ..headers.set(HttpHeaders.contentTypeHeader, 'text/plain; charset=utf-8')
        ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
        ..write('The media provider returned a web page instead of a playable media resource.');
      await request.response.close();
      return;
    }
    // Only the entry URL may use the player's extensionless-HLS fallback.
    // Child resources must be identified by their own playlist URL or MIME;
    // otherwise extensionless keys and fMP4 (.m4s) segments get mistaken for
    // playlists and rejected because their bytes do not begin with #EXTM3U.
    final isManifest = isManifestResource(url: url, contentType: contentType) ||
        isManifestResource(url: finalUrl, contentType: contentType) ||
        isObfuscatedManifest ||
        (isRootStream && _isHls(url, null));
    if (isManifest && !isHead && response.statusCode >= 200 &&
        response.statusCode < 300) {
      final bytes = await response.stream.toBytes();
      final body = isObfuscatedManifest
          ? BingeApiResolverService.decodeObfuscatedManifestBytes(bytes)
          : utf8.decode(bytes, allowMalformed: true);
      if (!body.trimLeft().startsWith('#EXTM3U')) {
        _logError('Cast HLS playlist validation failed (type: $resourceKind, status: ${response.statusCode}, bytes: ${bytes.length}).', FormatException('Expected #EXTM3U at the start of the playlist.'), StackTrace.current);
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
        return;
      }
      _logInfo('Rewriting Cast HLS playlist (bytes: ${bytes.length}).');
      await _serveManifest(
          request, body, response.request?.url ?? Uri.parse(url));
      return;
    }

    request.response.statusCode =
        isHead && response.statusCode == HttpStatus.partialContent
            ? HttpStatus.ok
            : response.statusCode;
    _copyHeader(response, request, HttpHeaders.contentTypeHeader);
    if (isHead && range == null) {
      final contentRange = response.headers['content-range'];
      final totalLength = contentRange == null
          ? response.headers['content-length']
          : RegExp(r'/([0-9]+)$').firstMatch(contentRange)?.group(1);
      if (totalLength != null) {
        request.response.headers
            .set(HttpHeaders.contentLengthHeader, totalLength);
      }
    } else {
      _copyHeader(response, request, HttpHeaders.contentLengthHeader);
      _copyHeader(response, request, HttpHeaders.contentRangeHeader);
    }
    _copyHeader(response, request, HttpHeaders.acceptRangesHeader);
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    if (!isHead) {
      await response.stream.pipe(request.response);
      _logInfo('Cast resource delivered (type: $resourceKind, status: ${request.response.statusCode}, elapsed: ${stopwatch.elapsedMilliseconds}ms).');
    } else {
      await response.stream.listen((_) {}).cancel();
      await request.response.close();
      _logInfo('Cast HEAD probe completed (type: $resourceKind, status: ${request.response.statusCode}).');
    }
  }

  Future<void> _serveManifest(
    HttpRequest request,
    String body,
    Uri base, {
    bool isHead = false,
  }) async {
    final rewritten = body.split(RegExp(r'\r?\n')).map((raw) {
      final line = raw.trim();
      if (line.isEmpty) return raw;
      if (line.startsWith('#')) {
        // URI attributes are not all media. In particular, EXT-X-SESSION-DATA
        // may point to a web document and must not be exposed as a media
        // segment to the Cast receiver. Rewrite only tags whose URI identifies
        // a playlist, segment, key, map, rendition, or low-latency part.
        if (!shouldRewriteHlsUriAttribute(line)) return raw;
        return raw.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (match) {
          final value = match.group(1)!;
          final resolved = _resolveMediaUri(value, base);
          if (resolved == null) return match.group(0)!;
          _manifestResourceHosts.add(resolved.host.toLowerCase());
          _logInfo('Rewriting HLS media URI (${_safeUriSummary(resolved.toString())}).');
          return 'URI="${_urlRoute(resolved)}"';
        });
      }
      final resolved = _resolveMediaUri(line, base);
      if (resolved == null) return raw;
      _manifestResourceHosts.add(resolved.host.toLowerCase());
      _logInfo('Rewriting HLS playlist entry (${_safeUriSummary(resolved.toString())}).');
      return _urlRoute(resolved);
    }).join('\n');

    final manifestBytes = utf8.encode(rewritten);
    request.response
      ..statusCode = HttpStatus.ok
      ..headers.set(HttpHeaders.contentTypeHeader, 'application/x-mpegURL')
      ..headers.set(HttpHeaders.contentLengthHeader, '${manifestBytes.length}')
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..headers.set('access-control-allow-origin', '*');
    if (!isHead) request.response.add(manifestBytes);
    await request.response.close();
    _logInfo('Cast HLS playlist served (bytes: ${manifestBytes.length}, head: $isHead).');
  }

  Uri? _resolveMediaUri(String raw, Uri base) {
    final value = raw.trim();
    if (value.isEmpty || value.startsWith('data:') || value.startsWith('skd:')) {
      return null;
    }
    final uri = Uri.tryParse(value);
    if (uri == null) return null;
    final resolved = uri.hasScheme ? uri : base.resolveUri(uri);
    if (resolved.scheme != 'http' && resolved.scheme != 'https') return null;
    return resolved;
  }

  String _urlRoute(Uri uri) {
    final encoded = base64Url.encode(utf8.encode(uri.toString())).replaceAll('=', '');
    return 'http://$_lanAddress:${_server!.port}/$_token/u/$encoded';
  }

  Future<void> _serveLocalPath(
    HttpRequest request,
    String path, {
    required bool isHead,
  }) async {
    final root = _localRoot;
    if (root == null) throw StateError('No local download is active.');
    final normalized = File(path).absolute.path;
    final rootPrefix = Directory(root).absolute.path.endsWith(Platform.pathSeparator)
        ? Directory(root).absolute.path
        : '${Directory(root).absolute.path}${Platform.pathSeparator}';
    if (normalized != root && !normalized.startsWith(rootPrefix)) {
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close();
      return;
    }
    final file = File(normalized);
    if (!await file.exists()) {
      _logWarn('Cast local media resource not found (type: ${_resourceKind(normalized)}).');
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    if (normalized.toLowerCase().endsWith('.m3u8')) {
      if (isHead) {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.set(HttpHeaders.contentTypeHeader, 'application/x-mpegURL')
          ..headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        await request.response.close();
        return;
      }
      final body = await file.readAsString();
      final base = Uri.file(normalized);
      final rewritten = body.split(RegExp(r'\r?\n')).map((raw) {
        final line = raw.trim();
        if (line.isEmpty) return raw;
        if (line.startsWith('#')) {
          return raw.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (match) {
            final target = _resolveLocalPath(match.group(1)!, base);
            return target == null ? match.group(0)! : 'URI="${_fileRoute(target)}"';
          });
        }
        final target = _resolveLocalPath(line, base);
        return target == null ? raw : _fileRoute(target);
      }).join('\n');
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.set(HttpHeaders.contentTypeHeader, 'application/x-mpegURL')
        ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
        ..write(rewritten);
      await request.response.close();
      return;
    }
    if (normalized.toLowerCase().endsWith('.ts')) {
      final stripOffset = _encryptedLocalTsPaths.contains(normalized.toLowerCase())
          ? 0
          : await _localTsStripOffset(file);
      await _serveFile(
        request,
        file,
        isHead: isHead,
        startOffset: stripOffset,
      );
      return;
    }
    await _serveFile(request, file, isHead: isHead);
  }

  Future<Set<String>> _findEncryptedLocalTsPaths(Directory root) async {
    final paths = <String>{};
    await for (final entity in root.list()) {
      if (entity is! File || !entity.path.toLowerCase().endsWith('.m3u8')) {
        continue;
      }
      var encrypted = false;
      for (final raw in await entity.readAsLines()) {
        final line = raw.trim();
        if (line.startsWith('#EXT-X-KEY:')) {
          encrypted = line.contains('METHOD=AES-128');
        } else if (encrypted &&
            line.isNotEmpty &&
            !line.startsWith('#') &&
            line.toLowerCase().endsWith('.ts')) {
          paths.add(File('${root.path}${Platform.pathSeparator}$line')
              .absolute.path
              .toLowerCase());
        }
      }
    }
    return paths;
  }

  Future<int> _localTsStripOffset(File file) async {
    final length = await file.length();
    if (length < 8) return 0;
    const headSize = 65536 + 188 + 8;
    final wanted = length < headSize ? length : headSize;
    final handle = await file.open();
    try {
      final bytes = await handle.read(wanted);
      if (bytes.length < 8 || bytes[0] == 0x47) return 0;
      final box = String.fromCharCodes(bytes.sublist(4, 8));
      if (box == 'ftyp' || box == 'styp' || box == 'moof' || box == 'sidx') {
        return 0;
      }
      final scanEnd = bytes.length < length
          ? 65536
          : (bytes.length - 1 < 65536 ? bytes.length - 1 : 65536);
      for (var i = 1; i < scanEnd; i++) {
        if (bytes[i] == 0x47 &&
            (i + 188 >= bytes.length || bytes[i + 188] == 0x47)) {
          return i;
        }
      }
      return 0;
    } finally {
      await handle.close();
    }
  }

  File? _resolveLocalPath(String raw, Uri base) {
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.hasScheme) return null;
    final path = base.resolveUri(uri).toFilePath();
    final root = _localRoot!;
    final normalized = File(path).absolute.path;
    final rootPrefix = '${Directory(root).absolute.path}${Platform.pathSeparator}';
    if (!normalized.startsWith(rootPrefix)) return null;
    return File(normalized);
  }

  String _fileRoute(File file) {
    final encoded = base64Url.encode(utf8.encode(file.absolute.path)).replaceAll('=', '');
    return 'http://$_lanAddress:${_server!.port}/$_token/f/$encoded';
  }

  Future<void> _serveFile(
    HttpRequest request,
    File file, {
    required bool isHead,
    int startOffset = 0,
  }) async {
    final fileLength = await file.length();
    final length = fileLength > startOffset ? fileLength - startOffset : 0;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    var end = length - 1;
    var status = HttpStatus.ok;
    if (range != null) {
      final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range.trim());
      if (match == null) {
        request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
        await request.response.close();
        return;
      }
      final a = match.group(1)!;
      final b = match.group(2)!;
      if (a.isEmpty) {
        final suffix = int.tryParse(b) ?? 0;
        if (suffix <= 0) {
          request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          await request.response.close();
          return;
        }
        start = length > suffix ? length - suffix : 0;
      } else {
        start = int.tryParse(a) ?? -1;
        end = b.isEmpty ? length - 1 : (int.tryParse(b) ?? length - 1);
      }
      if (start < 0 || start >= length || end < start) {
        request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
        await request.response.close();
        return;
      }
      end = end > length - 1 ? length - 1 : end;
      status = HttpStatus.partialContent;
    }
    final mime = _mimeFor(file.path);
    request.response
      ..statusCode = status
      ..headers.set(HttpHeaders.contentTypeHeader, mime)
      ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..headers.set(HttpHeaders.contentLengthHeader, '${end - start + 1}');
    if (status == HttpStatus.partialContent) {
      request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$length');
    }
    if (isHead) {
      await request.response.close();
      return;
    }
    await file.openRead(startOffset + start, startOffset + end + 1).pipe(request.response);
  }

  void _copyHeader(http.StreamedResponse source, HttpRequest target, String name) {
    final value = source.headers[name];
    if (value != null) target.response.headers.set(name, value);
  }

  /// True only when an HLS URI attribute points to a resource the media
  /// pipeline must fetch. Session-data URIs are metadata and may be ordinary
  /// web pages; proxying them as media caused Cast to request HTML documents.
  /// Sensitive provider headers may cross origins only when the HLS playlist
  /// explicitly references that host as a media resource. This supports
  /// multi-CDN HLS while avoiding leaking credentials to arbitrary hosts.
  @visibleForTesting
  static bool shouldForwardSensitiveHeaders({
    required Uri source,
    required Uri target,
    required Set<String> manifestHosts,
  }) {
    final sameOrigin = source.scheme == target.scheme &&
        source.host.toLowerCase() == target.host.toLowerCase() &&
        source.port == target.port;
    return sameOrigin || manifestHosts.contains(target.host.toLowerCase());
  }

  @visibleForTesting
  static bool shouldRewriteHlsUriAttribute(String line) {
    const mediaUriTags = {
      '#EXT-X-KEY:',
      '#EXT-X-SESSION-KEY:',
      '#EXT-X-MAP:',
      '#EXT-X-MEDIA:',
      '#EXT-X-I-FRAME-STREAM-INF:',
      '#EXT-X-IMAGE-STREAM-INF:',
      '#EXT-X-PART:',
      '#EXT-X-PRELOAD-HINT:',
      '#EXT-X-RENDITION-REPORT:',
    };
    return mediaUriTags.any((tag) => line.trimLeft().startsWith(tag));
  }

  @visibleForTesting
  static bool isHtmlMediaResponse(String contentType) {
    final mime = contentType.split(';').first.trim().toLowerCase();
    return mime == 'text/html' || mime == 'application/xhtml+xml';
  }

  @visibleForTesting
  static bool isManifestResource({
    required String url,
    String? contentType,
  }) {
    final mime = (contentType ?? '').split(';').first.trim().toLowerCase();
    if (mime == 'application/vnd.apple.mpegurl' ||
        mime == 'application/x-mpegurl' ||
        mime == 'audio/mpegurl' ||
        mime == 'audio/x-mpegurl') {
      return true;
    }
    final path = (Uri.tryParse(url)?.path ?? url.split('?').first).toLowerCase();
    return path.endsWith('.m3u8') || path.endsWith('.m3u');
  }

  bool _isHls(String url, String? manifest) {
    if (manifest != null) return true;
    final lower = url.toLowerCase();
    final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    if (path.endsWith('.mpd')) return false;
    const progressive = [
      '.mp4', '.m4v', '.webm', '.mkv', '.mov', '.avi', '.ts',
      '.m4s', '.m4a', '.aac', '.key', '.bin', '.vtt', '.srt',
    ];
    if (progressive.any(lower.contains)) return false;
    // Cinesphere providers frequently expose HLS manifests at extensionless
    // /stream or /playlist endpoints. Treat unknown stream URLs as HLS, just
    // as the player does, instead of incorrectly labelling them MP4.
    return true;
  }

  String _mimeFor(String path) {
    final lower = path.toLowerCase().split('?').first;
    if (lower.endsWith('.m3u8')) return 'application/x-mpegURL';
    if (lower.endsWith('.mpd')) return 'application/dash+xml';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.ts')) return 'video/mp2t';
    if (lower.endsWith('.m4s')) return 'video/iso.segment';
    if (lower.endsWith('.m4a')) return 'audio/mp4';
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.vtt')) return 'text/vtt';
    if (lower.endsWith('.srt')) return 'application/x-subrip';
    if (lower.endsWith('.key') || lower.endsWith('.bin')) {
      return 'application/octet-stream';
    }
    if (lower.endsWith('.aac')) return 'audio/aac';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    return 'video/mp4';
  }
}
