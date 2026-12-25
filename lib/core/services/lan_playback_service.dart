import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider/path_provider.dart';

/// Same-Wi-Fi playback handoff transport.
///
/// The TV hosts this receiver while Cinesphere is running. Pairing is
/// authenticated with a short-lived TV PIN; the resulting bearer token is
/// stored locally and survives app restarts. No stream URL or provider
/// credentials ever leave the receiving device.
class LanPlaybackService extends ChangeNotifier {
  LanPlaybackService._();

  static final LanPlaybackService instance = LanPlaybackService._();

  static const int _port = 43821;
  static const String _tokenKey = 'lan_playback_pairing_token_v1';
  static const String _peerKey = 'lan_playback_paired_device_v1';
  static const String _pinKey = 'lan_playback_pairing_pin_v1';

  HttpServer? _server;
  Timer? _pinExpiry;
  String? _pairingPin;
  String? _pairedDeviceName;
  String? _pairedDeviceAddress;
  String? _token;
  bool _starting = false;
  String? _lastError;
  int _pairAttempts = 0;

  /// Set by the app shell. The callback must validate the payload and route
  /// the supplied title/episode to the normal stream resolver.
  Future<bool> Function(Map<String, dynamic> command)? onPlayCommand;

  /// Called on the TV after a complete, validated APK has arrived over Wi-Fi.
  Future<void> Function(String apkPath, String fileName)? onUpdateReceived;

  bool get isReceiverRunning => _server != null;
  bool get isPaired => _token != null && _pairedDeviceAddress != null;
  String? get pairingPin => _pairingPin;
  String? get pairedDeviceName => _pairedDeviceName;
  String? get pairedDeviceAddress => _pairedDeviceAddress;
  String? get lastError => _lastError;

  Future<void> initialize() async {
    final prefs = await SharedPreferences.getInstance();
    _token = prefs.getString(_tokenKey);
    final peer = prefs.getString(_peerKey);
    if (peer != null) {
      try {
        final decoded = jsonDecode(peer) as Map<String, dynamic>;
        _pairedDeviceName = decoded['name'] as String?;
        _pairedDeviceAddress = decoded['address'] as String?;
      } catch (_) {
        await prefs.remove(_peerKey);
        await prefs.remove(_tokenKey);
        _token = null;
      }
    }
    await startReceiver();
  }

  /// Starts the TV-side HTTP receiver. Binding to all interfaces makes it
  /// reachable over the current Wi-Fi LAN, but every command is authenticated.
  Future<void> startReceiver() async {
    if (_server != null || _starting || kIsWeb) return;
    _starting = true;
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, _port,
          shared: true);
      _server!.listen(_handleRequest, onError: (Object error) {
        _lastError = error.toString();
        notifyListeners();
      });
      _lastError = null;
    } catch (error) {
      _lastError = 'Could not start TV receiver: $error';
    } finally {
      _starting = false;
      notifyListeners();
    }
  }

  /// Creates a one-time six-digit PIN on the TV. It expires after five
  /// minutes and is replaced whenever a new pairing session is requested.
  String createPairingPin() {
    final random = Random.secure();
    _pairAttempts = 0;
    _pairingPin = List.generate(6, (_) => random.nextInt(10)).join();
    _pinExpiry?.cancel();
    _pinExpiry = Timer(const Duration(minutes: 5), () {
      _pairingPin = null;
      notifyListeners();
    });
    notifyListeners();
    return _pairingPin!;
  }

  Future<bool> pairWithReceiver({
    required String address,
    required String pin,
    required String deviceName,
  }) async {
    final host = address.trim().replaceFirst(RegExp(r'^https?://'), '')
        .replaceAll(RegExp(r'[:/].*$'), '');
    if (host.isEmpty || InternetAddress.tryParse(host) == null) {
      throw ArgumentError('Enter the TV IP address shown in Cinesphere settings.');
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client.postUrl(Uri(scheme: 'http', host: host,
          port: _port, path: '/pair'));
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode({'pin': pin.trim(), 'name': deviceName}));
      final response = await request.close().timeout(const Duration(seconds: 6));
      final body = jsonDecode(await response.transform(utf8.decoder).join())
          as Map<String, dynamic>;
      if (response.statusCode != HttpStatus.ok || body['token'] is! String) {
        return false;
      }
      _token = body['token'] as String;
      _pairedDeviceAddress = host;
      _pairedDeviceName = body['deviceName'] as String? ?? 'Cinesphere TV';
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_tokenKey, _token!);
      await prefs.setString(_peerKey, jsonEncode({
        'name': _pairedDeviceName,
        'address': _pairedDeviceAddress,
      }));
      notifyListeners();
      return true;
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> sendPlayback({
    required int tmdbId,
    required String title,
    required bool isTv,
    int? season,
    int? episode,
    required Duration position,
    required Map<String, dynamic> movie,
  }) async {
    final host = _pairedDeviceAddress;
    final token = _token;
    if (host == null || token == null) {
      throw StateError('Pair this phone with your TV first.');
    }
    if (tmdbId <= 0) throw ArgumentError('This title has no valid TMDB ID.');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client.postUrl(Uri(scheme: 'http', host: host,
          port: _port, path: '/play'));
      request.headers
        ..contentType = ContentType.json
        ..set(HttpHeaders.authorizationHeader, 'Bearer $token');
      request.write(jsonEncode({
        'tmdbId': tmdbId,
        'title': title,
        'isTv': isTv,
        'season': season,
        'episode': episode,
        'positionMs': max(0, position.inMilliseconds),
        'movie': movie,
      }));
      final response = await request.close().timeout(const Duration(seconds: 8));
      final body = jsonDecode(await response.transform(utf8.decoder).join())
          as Map<String, dynamic>;
      return response.statusCode == HttpStatus.accepted && body['accepted'] == true;
    } finally {
      client.close(force: true);
    }
  }

  /// Sends an APK from this paired phone to the TV over the existing LAN link.
  /// The TV stores it in the same app-private external directory used by the
  /// normal updater, then hands it to the existing Android package installer.
  /// Checks the saved TV address before starting a potentially large upload.
  /// A failed check usually means the TV received a new DHCP address or its
  /// receiver is not running; pairing again refreshes the saved address.
  Future<void> _verifyPairedReceiver(HttpClient client, String host) async {
    try {
      final request = await client.getUrl(Uri(
        scheme: 'http', host: host, port: _port, path: '/health',
      ));
      final response = await request.close().timeout(const Duration(seconds: 5));
      final body = jsonDecode(await response.transform(utf8.decoder).join())
          as Map<String, dynamic>;
      if (response.statusCode != HttpStatus.ok || body['ready'] != true) {
        throw StateError(
          'The saved TV address responded, but its update receiver is not ready. '
          'Open VYRO on the TV and try again.',
        );
      }
    } on StateError {
      rethrow;
    } on SocketException {
      throw StateError(
        'The saved TV address ($host) is unreachable. The TV may have received '
        'a new Wi-Fi IP address. Open Play on TV on both devices and pair again.',
      );
    } on TimeoutException {
      throw StateError(
        'The TV did not respond at $host. Its IP may have changed, or VYRO may '
        'not be running. Reopen VYRO on the TV and pair again.',
      );
    } on HttpException catch (error) {
      throw StateError('Could not contact the TV at $host: ${error.message}');
    }
  }

  /// Sends an APK and reports bytes streamed to the HTTP client.
  Future<bool> sendApkUpdate(
    String apkPath, {
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    final host = _pairedDeviceAddress;
    final token = _token;
    if (host == null || token == null) {
      throw StateError('Pair this phone with your TV first.');
    }
    final file = File(apkPath);
    if (!await file.exists() || !apkPath.toLowerCase().endsWith('.apk')) {
      throw ArgumentError('Select a valid APK file.');
    }
    final length = await file.length();
    if (length < 4 || length > 1024 * 1024 * 1024) {
      throw ArgumentError('The APK file is empty or exceeds the 1 GB transfer limit.');
    }

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5)
      ..idleTimeout = const Duration(minutes: 3);
    try {
      await _verifyPairedReceiver(client, host);
      final request = await client.postUrl(Uri(
        scheme: 'http', host: host, port: _port, path: '/update',
      ));
      request.headers
        ..contentType = ContentType('application', 'vnd.android.package-archive')
        ..contentLength = length
        ..set(HttpHeaders.authorizationHeader, 'Bearer $token')
        ..set('X-File-Name', Uri.encodeComponent(file.uri.pathSegments.last));
      var sent = 0;
      onProgress?.call(0, length);
      await request.addStream(() async* {
        await for (final chunk in file.openRead()) {
          sent += chunk.length;
          onProgress?.call(sent.clamp(0, length).toInt(), length);
          yield chunk;
        }
      }());
      final response = await request.close().timeout(const Duration(minutes: 12));
      final body = jsonDecode(await response.transform(utf8.decoder).join())
          as Map<String, dynamic>;
      final accepted =
          response.statusCode == HttpStatus.accepted && body['accepted'] == true;
      if (accepted) onProgress?.call(length, length);
      if (response.statusCode == HttpStatus.unauthorized) {
        throw StateError('TV pairing is no longer valid. Pair the devices again.');
      }
      return accepted;
    } on SocketException {
      throw StateError(
        'The connection to the TV was lost during transfer. The APK was kept '
        'on this phone; check Wi-Fi and retry.',
      );
    } on TimeoutException {
      throw StateError(
        'The transfer timed out. The APK was kept on this phone; check Wi-Fi and retry.',
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> unpair() async {
    _token = null;
    _pairedDeviceAddress = null;
    _pairedDeviceName = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_tokenKey);
    await prefs.remove(_peerKey);
    notifyListeners();
  }

  Future<void> _handleRequest(HttpRequest request) async {
    request.response.headers.contentType = ContentType.json;
    request.response.headers
      ..set(HttpHeaders.cacheControlHeader, 'no-store')
      ..set('Access-Control-Allow-Origin', '*')
      ..set('Access-Control-Allow-Headers', 'Authorization, Content-Type')
      ..set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
    if (request.method == 'OPTIONS') {
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
      return;
    }
    try {
      if (request.method == 'GET' && request.uri.path == '/health') {
        final ready = onUpdateReceived != null;
        request.response.statusCode =
            ready ? HttpStatus.ok : HttpStatus.serviceUnavailable;
        request.response.write(jsonEncode({
          'ready': ready,
          'deviceName': Platform.localHostname,
        }));
        return;
      }
      if (request.method == 'OPTIONS') {
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        return;
      }
      if (request.method != 'POST') {
        request.response.statusCode = HttpStatus.methodNotAllowed;
        request.response.write(jsonEncode({'error': 'method_not_allowed'}));
        return;
      }
      if (request.uri.path == '/update') {
        final supplied = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
        if (_token == null || supplied != 'Bearer $_token') {
          request.response.statusCode = HttpStatus.unauthorized;
          request.response.write(jsonEncode({'error': 'unauthorized'}));
          return;
        }
        final callback = onUpdateReceived;
        if (callback == null) {
          request.response.statusCode = HttpStatus.serviceUnavailable;
          request.response.write(jsonEncode({'error': 'tv_update_handler_not_ready'}));
          return;
        }
        const maxBytes = 1024 * 1024 * 1024;
        if (request.contentLength <= 0 || request.contentLength > maxBytes) {
          request.response.statusCode = HttpStatus.badRequest;
          request.response.write(jsonEncode({'error': 'invalid_apk_size'}));
          return;
        }
        final directory = await getExternalStorageDirectory() ??
            await getApplicationCacheDirectory();
        await directory.create(recursive: true);
        final file = File('${directory.path}/vyro_update.apk');
        if (await file.exists()) await file.delete();
        final sink = file.openWrite();
        var received = 0;
        final header = <int>[];
        try {
          await for (final chunk in request) {
            received += chunk.length;
            if (received > maxBytes || received > request.contentLength) {
              throw const FormatException('APK transfer exceeded the declared size.');
            }
            if (header.length < 4) {
              header.addAll(chunk.take(4 - header.length));
            }
            sink.add(chunk);
          }
          await sink.flush();
          await sink.close();
          if (received != request.contentLength ||
              header.length < 4 ||
              header[0] != 0x50 || header[1] != 0x4b ||
              header[2] != 0x03 || header[3] != 0x04) {
            throw const FormatException('The received file is not a complete APK archive.');
          }
          final rawName = request.headers.value('X-File-Name') ?? 'update.apk';
          final fileName = Uri.decodeComponent(rawName)
              .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')
              .trim();
          unawaited(callback(
            file.path,
            fileName.toLowerCase().endsWith('.apk') ? fileName : 'update.apk',
          ).catchError((Object _) {}));
          request.response.statusCode = HttpStatus.accepted;
          request.response.write(jsonEncode({'accepted': true, 'bytes': received}));
        } catch (_) {
          await sink.close();
          if (await file.exists()) await file.delete();
          rethrow;
        }
        return;
      }
      final payload = jsonDecode(await utf8.decoder.bind(request).join())
          as Map<String, dynamic>;
      if (request.uri.path == '/pair') {
        final pin = payload['pin']?.toString() ?? '';
        if (_pairingPin == null || pin != _pairingPin || _pairAttempts >= 5) {
          _pairAttempts++;
          request.response.statusCode = HttpStatus.forbidden;
          request.response.write(jsonEncode({'error': 'invalid_or_expired_pin'}));
          if (_pairAttempts >= 5) {
            _pairingPin = null;
            _pinExpiry?.cancel();
          }
        } else {
          _pairAttempts = 0;
          _pairingPin = null;
          _pinExpiry?.cancel();
          _token = _randomToken();
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(_tokenKey, _token!);
          _pairedDeviceAddress = request.connectionInfo?.remoteAddress.address;
          _pairedDeviceName = payload['name']?.toString().trim().isNotEmpty == true
              ? payload['name'].toString().trim()
              : 'Paired phone';
          await prefs.setString(_peerKey, jsonEncode({
            'name': _pairedDeviceName,
            'address': _pairedDeviceAddress,
          }));
          request.response.statusCode = HttpStatus.ok;
          request.response.write(jsonEncode({
            'token': _token,
            'deviceName': Platform.localHostname,
          }));
          notifyListeners();
        }
      } else if (request.uri.path == '/play') {
        final supplied = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
        if (_token == null || supplied != 'Bearer $_token') {
          request.response.statusCode = HttpStatus.unauthorized;
          request.response.write(jsonEncode({'error': 'unauthorized'}));
        } else {
          final id = (payload['tmdbId'] as num?)?.toInt() ?? 0;
          final title = payload['title']?.toString().trim() ?? '';
          final position = (payload['positionMs'] as num?)?.toInt() ?? 0;
          if (id <= 0 || title.isEmpty || position < 0 || position > 7 * 24 * 60 * 60 * 1000) {
            request.response.statusCode = HttpStatus.badRequest;
            request.response.write(jsonEncode({'error': 'invalid_playback_request'}));
          } else {
            final accepted = await onPlayCommand?.call(payload) ?? false;
            request.response.statusCode =
                accepted ? HttpStatus.accepted : HttpStatus.serviceUnavailable;
            request.response.write(jsonEncode({'accepted': accepted}));
          }
        }
      } else {
        request.response.statusCode = HttpStatus.notFound;
        request.response.write(jsonEncode({'error': 'not_found'}));
      }
    } catch (error) {
      request.response.statusCode = HttpStatus.badRequest;
      request.response.write(jsonEncode({'error': error.toString()}));
    } finally {
      await request.response.close();
    }
  }

  String _randomToken() {
    final bytes = List<int>.generate(32, (_) => Random.secure().nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  @override
  void dispose() {
    _pinExpiry?.cancel();
    _server?.close(force: true);
    super.dispose();
  }
}
