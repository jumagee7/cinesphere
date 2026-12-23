import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:flutter_chrome_cast/flutter_chrome_cast.dart';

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

  bool get isRunning => _server != null;

  /// Starts a Cast session and waits until the receiver is actually connected.
  /// The plugin's startSessionWithDevice result only confirms that the request
  /// was accepted; loading media before ConnectionStateConnected is a race.
  Future<void> connectToDevice(GoogleCastDevice device) async {
    final manager = GoogleCastSessionManager.instance;
    var current = manager.currentSession;
    if (current?.device?.friendlyName != device.friendlyName) {
      if (current != null) {
        await manager.endSessionAndStopCasting();
      }
      final started = await manager.startSessionWithDevice(device);
      if (!started && manager.currentSession == null) {
        throw StateError('Could not start a Cast session with ${device.friendlyName}.');
      }
    }
    if (manager.hasConnectedSession &&
        manager.currentSession?.device?.friendlyName == device.friendlyName) {
      return;
    }
    await manager.currentSessionStream
        .firstWhere((session) =>
            session?.connectionState ==
                GoogleCastConnectState.connected &&
            session?.device?.friendlyName == device.friendlyName)
        .timeout(const Duration(seconds: 25));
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
      throw ArgumentError('The stream URL is not an HTTP or HTTPS address.');
    }
    await _start();
    _sourceUrl = url;
    _headers = Map.unmodifiable(headers);
    _initialManifest = initialManifest;
    _obfHosts = List.unmodifiable(obfHosts);
    _localPath = null;
    _localRoot = null;
    return _entryUri(_isHls(url, initialManifest)
        ? 'application/x-mpegURL'
        : _mimeFor(url));
  }

  Future<Uri> startLocalMedia(String path) async {
    final resolved = path.startsWith('file://')
        ? Uri.parse(path).toFilePath()
        : path;
    final materialized = resolved.startsWith('content://')
        ? await PlatformMediaChannel.copyContentUriToCache(resolved)
        : resolved;
    if (materialized == null || materialized.isEmpty) {
      throw UnsupportedError('Cinesphere could not read this downloaded file for Cast.');
    }
    final file = File(materialized);
    if (!await file.exists()) {
      throw FileSystemException('Downloaded media file was not found.', resolved);
    }
    await _start();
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
    return _entryUri(file.path.toLowerCase().endsWith('.m3u8')
        ? 'application/x-mpegURL'
        : _mimeFor(file.path));
  }

  Future<void> _start() async {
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
      throw StateError('Connect the phone and Chromecast to the same Wi-Fi network.');
    }

    final random = Random.secure();
    final tokenBytes = List<int>.generate(24, (_) => random.nextInt(256));
    _token = base64Url.encode(tokenBytes).replaceAll('=', '');
    _lanAddress = address;
    _client = http.Client();
    _server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    _server!.listen(_handle, onError: (_) {});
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
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      final segments = request.uri.pathSegments;
      if (segments.length < 2 || segments.first != _token) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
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
        await _serveUpstream(request, url, isHead: isHead);
        return;
      }

      if (segments.length != 3) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      final decoded = utf8.decode(base64Url.decode(segments[2]));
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
    } catch (error) {
      try {
        request.response.statusCode = HttpStatus.badGateway;
        request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<void> _serveUpstream(
    HttpRequest request,
    String url, {
    required bool isHead,
  }) async {
    final client = _client;
    if (client == null) throw StateError('Cast bridge is not running.');
    final isObfuscatedManifest =
        BingeApiResolverService.isObfuscatedManifestUrl(url, _obfHosts);
    final upstreamUrl = isObfuscatedManifest
        ? BingeApiResolverService.rewriteObfuscatedManifestUrl(url)
        : url;
    var upstream = http.Request('GET', Uri.parse(upstreamUrl))
      ..headers.addAll(_headers)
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
    final response = await client.send(upstream).timeout(
          const Duration(seconds: 20),
        );
    final contentType = response.headers['content-type'] ?? _mimeFor(url);
    final isManifest = _isHls(url, null) ||
        contentType.toLowerCase().contains('mpegurl');
    if (isManifest && !isHead && response.statusCode >= 200 &&
        response.statusCode < 300) {
      final bytes = await response.stream.toBytes();
      final body = isObfuscatedManifest
          ? BingeApiResolverService.decodeObfuscatedManifestBytes(bytes)
          : utf8.decode(bytes, allowMalformed: true);
      if (!body.trimLeft().startsWith('#EXTM3U')) {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
        return;
      }
      await _serveManifest(request, body, response.request?.url ?? Uri.parse(url));
      return;
    }

    request.response.statusCode = response.statusCode == HttpStatus.partialContent &&
            isHead
        ? HttpStatus.ok
        : response.statusCode;
    _copyHeader(response, request, HttpHeaders.contentTypeHeader);
    if (isHead && range == null) {
      final contentRange = response.headers['content-range'];
      final totalLength = contentRange == null
          ? response.headers['content-length']
          : RegExp(r'/([0-9]+)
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
        return raw.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (match) {
          final value = match.group(1)!;
          final resolved = _resolveMediaUri(value, base);
          return resolved == null ? match.group(0)! : 'URI="${_urlRoute(resolved)}"';
        });
      }
      final resolved = _resolveMediaUri(line, base);
      return resolved == null ? raw : _urlRoute(resolved);
    }).join('\n');

    final manifestBytes = utf8.encode(rewritten);
    request.response
      ..statusCode = HttpStatus.ok
      ..headers.set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl')
      ..headers.set(HttpHeaders.contentLengthHeader, '${manifestBytes.length}')
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..headers.set('access-control-allow-origin', '*');
    if (!isHead) request.response.add(manifestBytes);
    await request.response.close();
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
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    if (normalized.toLowerCase().endsWith('.m3u8')) {
      if (isHead) {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl')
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
        ..headers.set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl')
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

  bool _isHls(String url, String? manifest) {
    if (manifest != null) return true;
    final lower = url.toLowerCase();
    final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    if (path.endsWith('.mpd')) return false;
    const progressive = [
      '.mp4', '.m4v', '.webm', '.mkv', '.mov', '.avi', '.ts',
    ];
    if (progressive.any(lower.contains)) return false;
    // Cinesphere providers frequently expose HLS manifests at extensionless
    // /stream or /playlist endpoints. Treat unknown stream URLs as HLS, just
    // as the player does, instead of incorrectly labelling them MP4.
    return true;
  }

  String _mimeFor(String path) {
    final lower = path.toLowerCase().split('?').first;
    if (lower.endsWith('.m3u8')) return 'application/vnd.apple.mpegurl';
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
).firstMatch(contentRange)?.group(1);
      if (totalLength != null) {
        request.response.headers.set(
            HttpHeaders.contentLengthHeader, totalLength);
      }
    } else {
      _copyHeader(response, request, HttpHeaders.contentLengthHeader);
      _copyHeader(response, request, HttpHeaders.contentRangeHeader);
    }
    _copyHeader(response, request, HttpHeaders.acceptRangesHeader);
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    if (!isHead) {
      await response.stream.pipe(request.response);
    } else {
      await response.stream.listen((_) {}).cancel();
      await request.response.close();
    }
  }

  Future<void> _serveManifest(
    HttpRequest request,
    String body,
    Uri base,
  ) async {
    final rewritten = body.split(RegExp(r'\r?\n')).map((raw) {
      final line = raw.trim();
      if (line.isEmpty) return raw;
      if (line.startsWith('#')) {
        return raw.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (match) {
          final value = match.group(1)!;
          final resolved = _resolveMediaUri(value, base);
          return resolved == null ? match.group(0)! : 'URI="${_urlRoute(resolved)}"';
        });
      }
      final resolved = _resolveMediaUri(line, base);
      return resolved == null ? raw : _urlRoute(resolved);
    }).join('\n');

    request.response
      ..statusCode = HttpStatus.ok
      ..headers.set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl')
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..headers.set('access-control-allow-origin', '*')
      ..write(rewritten);
    await request.response.close();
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
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    if (normalized.toLowerCase().endsWith('.m3u8')) {
      if (isHead) {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl')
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
        ..headers.set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl')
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

  bool _isHls(String url, String? manifest) {
    if (manifest != null) return true;
    final lower = url.toLowerCase();
    final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    if (path.endsWith('.mpd')) return false;
    const progressive = [
      '.mp4', '.m4v', '.webm', '.mkv', '.mov', '.avi', '.ts',
    ];
    if (progressive.any(lower.contains)) return false;
    // Cinesphere providers frequently expose HLS manifests at extensionless
    // /stream or /playlist endpoints. Treat unknown stream URLs as HLS, just
    // as the player does, instead of incorrectly labelling them MP4.
    return true;
  }

  String _mimeFor(String path) {
    final lower = path.toLowerCase().split('?').first;
    if (lower.endsWith('.m3u8')) return 'application/vnd.apple.mpegurl';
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
