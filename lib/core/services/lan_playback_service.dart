import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider/path_provider.dart';

import 'update_service.dart';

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
  static const String _pendingUpdatePathKey = 'lan_pending_tv_update_path_v1';
  static const String _pendingUpdateVersionKey = 'lan_pending_tv_update_version_v1';

  HttpServer? _server;
  Timer? _pinExpiry;
  String? _pairingPin;
  String? _pairedDeviceName;
  String? _pairedDeviceAddress;
  String? _token;
  bool _starting = false;
  String? _lastError;
  String? _pendingAppUpdatePath;
  String? _pendingAppUpdateVersion;
  int _pairAttempts = 0;

  /// Set by the app shell. The callback must validate the payload and route
  /// the supplied title/episode to the normal stream resolver.
  Future<bool> Function(Map<String, dynamic> command)? onPlayCommand;

  bool get isReceiverRunning => _server != null;
  bool get isPaired => _token != null && _pairedDeviceAddress != null;
  String? get pairingPin => _pairingPin;
  String? get pairedDeviceName => _pairedDeviceName;
  String? get pairedDeviceAddress => _pairedDeviceAddress;
  String? get lastError => _lastError;
  String? get pendingAppUpdatePath => _pendingAppUpdatePath;
  String? get pendingAppUpdateVersion => _pendingAppUpdateVersion;

  Future<void> initialize() async {
    final prefs = await SharedPreferences.getInstance();
    _token = prefs.getString(_tokenKey);
    _pendingAppUpdatePath = prefs.getString(_pendingUpdatePathKey);
    _pendingAppUpdateVersion = prefs.getString(_pendingUpdateVersionKey);
    if (_pendingAppUpdatePath != null && !await File(_pendingAppUpdatePath!).exists()) {
      _pendingAppUpdatePath = null;
      _pendingAppUpdateVersion = null;
      await prefs.remove(_pendingUpdatePathKey);
      await prefs.remove(_pendingUpdateVersionKey);
    }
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

  /// Reads the paired TV's ABI and installed version before selecting a release.
  Future<Map<String, dynamic>> pairedDeviceInfo() async {
    final host = _pairedDeviceAddress;
    final token = _token;
    if (host == null || token == null) throw StateError('Pair this phone with your TV first.');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client.getUrl(Uri(scheme: 'http', host: host, port: _port, path: '/device-info'));
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      final response = await request.close().timeout(const Duration(seconds: 8));
      final body = jsonDecode(await response.transform(utf8.decoder).join());
      if (response.statusCode != HttpStatus.ok || body is! Map<String, dynamic>) {
        throw StateError('Could not read the paired TV details.');
      }
      return body;
    } finally { client.close(force: true); }
  }

  /// Sends a downloaded, TV-compatible APK to the paired receiver over LAN.
  Future<void> sendAppUpdate(String apkPath, String version, {void Function(double)? onProgress}) async {
    final host = _pairedDeviceAddress;
    final token = _token;
    if (host == null || token == null) throw StateError('Pair this phone with your TV first.');
    final file = File(apkPath);
    if (!await file.exists() || await file.length() == 0) throw StateError('The downloaded APK is missing or empty.');
    final length = await file.length();
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final request = await client.postUrl(Uri(scheme: 'http', host: host, port: _port, path: '/app-update'));
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $token')
        ..contentType = ContentType('application', 'vnd.android.package-archive')
        ..contentLength = length
        ..set('X-App-Version', version);
      var sent = 0;
      await for (final chunk in file.openRead()) {
        request.add(chunk);
        sent += chunk.length;
        onProgress?.call(sent / length);
      }
      final response = await request.close().timeout(const Duration(minutes: 3));
      final body = jsonDecode(await response.transform(utf8.decoder).join());
      if (response.statusCode != HttpStatus.accepted || body is! Map || body['received'] != true) {
        throw StateError(body is Map ? (body['error']?.toString() ?? 'TV rejected the APK transfer.') : 'TV rejected the APK transfer.');
      }
    } finally { client.close(force: true); }
  }

  Future<void> clearPendingAppUpdate({bool deleteFile = true}) async {
    final path = _pendingAppUpdatePath;
    _pendingAppUpdatePath = null;
    _pendingAppUpdateVersion = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_pendingUpdatePathKey);
    await prefs.remove(_pendingUpdateVersionKey);
    if (deleteFile && path != null) { try { await File(path).delete(); } catch (_) {} }
    notifyListeners();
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
      ..set('Access-Control-Allow-Methods', 'POST, OPTIONS');
    if (request.method == 'OPTIONS') {
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
      return;
    }
    try {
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
      final supplied = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
      if (request.uri.path == '/device-info') {
        if (_token == null || supplied != 'Bearer $_token') {
          request.response.statusCode = HttpStatus.unauthorized;
          request.response.write(jsonEncode({'error': 'unauthorized'}));
        } else {
          request.response.statusCode = HttpStatus.ok;
          request.response.write(jsonEncode({
            'deviceAbis': await UpdateService.deviceAbis(),
            'version': await UpdateService.currentVersion(),
          }));
        }
      } else if (request.uri.path == '/app-update') {
        if (_token == null || supplied != 'Bearer $_token') {
          request.response.statusCode = HttpStatus.unauthorized;
          request.response.write(jsonEncode({'error': 'unauthorized'}));
        } else if (request.contentLength <= 0 || request.contentLength > 300 * 1024 * 1024) {
          request.response.statusCode = HttpStatus.badRequest;
          request.response.write(jsonEncode({'error': 'invalid_apk_size'}));
        } else {
          final version = request.headers.value('X-App-Version')?.trim() ?? '';
          if (version.isEmpty || !RegExp(r'^\\d+(?:\\.\\d+){1,3}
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
).hasMatch(version)) {
            request.response.statusCode = HttpStatus.badRequest;
            request.response.write(jsonEncode({'error': 'invalid_version'}));
          } else {
            final dir = await getTemporaryDirectory();
            final file = File('${dir.path}/vyro_tv_update.apk');
            if (await file.exists()) await file.delete();
            final sink = file.openWrite();
            var received = 0;
            try {
              await for (final chunk in request) { received += chunk.length; if (received > request.contentLength || received > 300 * 1024 * 1024) throw StateError('APK exceeded its declared size.'); sink.add(chunk); }
              await sink.flush();
              await sink.close();
              if (received != request.contentLength || received == 0) throw StateError('APK transfer was incomplete.');
              _pendingAppUpdatePath = file.path;
              _pendingAppUpdateVersion = version;
              final prefs = await SharedPreferences.getInstance();
              await prefs.setString(_pendingUpdatePathKey, file.path);
              await prefs.setString(_pendingUpdateVersionKey, version);
              request.response.statusCode = HttpStatus.accepted;
              request.response.write(jsonEncode({'received': true, 'version': version}));
              notifyListeners();
            } catch (_) {
              await sink.close();
              try { await file.delete(); } catch (_) {}
              rethrow;
            }
          }
        }
      } else {
        final payload = jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>;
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
