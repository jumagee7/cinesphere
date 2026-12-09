import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'diagnostic_service.dart';
import 'stream_resolver_service.dart';

/// Direct HTTP extractor for BingeAPI (`bingeapi.st`).
///
/// BingeAPI exposes 10+ multi-CDN servers (up to 4K UHD & 1080p Full HD) with
/// built-in multi-language VTT subtitles and audio tracks, keyed by TMDB ID.
class BingeApiResolverService {
  BingeApiResolverService._();

  static const String _baseUrl = 'https://bingeapi.st';
  static const String _cryptoSecret = '8d0332232640f6e6a422f2603be4be29';
  static const String _userAgent =
      'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';

  static const List<int> _rawObfSeed = [
    86, 82, 132, 178, 234, 93, 156, 216, 222, 68, 110, 37, 115, 52, 99, 18,
    159, 22, 49, 115, 77, 91, 187, 73, 74, 71, 15, 77, 48, 204, 58, 69,
  ];

  // Remember timed-out/dead BingeAPI CDN labels briefly so consecutive loads
  // don't pay the same dead-server timeout penalty on every playback attempt.
  static final Map<String, DateTime> _serverCooldownUntil = {};
  static const Duration _serverCooldownDuration = Duration(seconds: 90);

  static final List<int> _obfXorKey = List<int>.generate(
    _rawObfSeed.length,
    (t) => (_rawObfSeed[t] ^ (t * 37 + 11)) & 0xFF,
    growable: false,
  );

  static final RegExp _m3u8ExtPattern =
      RegExp(r'\.m3u8(?=\?|#|$)', caseSensitive: false);

  /// Returns true when [url]'s host is in [obfHosts].
  static bool isObfuscatedHost(String url, Iterable<String> obfHosts) {
    final host = Uri.tryParse(url)?.host.toLowerCase();
    if (host == null || host.isEmpty) return false;
    for (final h in obfHosts) {
      if (h.toLowerCase() == host) return true;
    }
    return false;
  }

  /// Returns true when [url] is an `.m3u8` manifest hosted on an obfuscated
  /// BingeAPI worker host (which serves XOR-encoded manifests at `.txt`).
  static bool isObfuscatedManifestUrl(String url, Iterable<String> obfHosts) {
    return isObfuscatedHost(url, obfHosts) && _m3u8ExtPattern.hasMatch(url);
  }

  /// Rewrites `.m3u8` to `.txt` for an obfuscated BingeAPI manifest URL.
  static String rewriteObfuscatedManifestUrl(String url) =>
      url.replaceFirst(_m3u8ExtPattern, '.txt');

  /// XOR-decodes an obfuscated `.txt` manifest payload back to `#EXTM3U` text.
  static String decodeObfuscatedManifestBytes(List<int> bytes) {
    final out = Uint8List(bytes.length);
    final keyLen = _obfXorKey.length;
    for (var i = 0; i < bytes.length; i++) {
      out[i] = bytes[i] ^ _obfXorKey[i % keyLen];
    }
    return utf8.decode(out, allowMalformed: true);
  }

  /// Derives the per-ticket 32-byte key (`sha256(secret + ticket)`).
  static List<int> deriveKey(String ticket, {String secret = _cryptoSecret}) {
    return sha256.convert(utf8.encode('$secret$ticket')).bytes;
  }

  /// Decrypts a BingeAPI `{"enc": ...}` response payload.
  static Map<String, dynamic>? decryptPayload(String enc, List<int> key) {
    try {
      final padded = enc.padRight((enc.length + 3) ~/ 4 * 4, '=');
      final raw = base64Url.decode(padded);
      if (raw.length <= 16) return null;

      final iv = raw.sublist(0, 16);
      final cipher = raw.sublist(16);
      final plain = Uint8List(cipher.length);

      var counter = 0;
      for (var offset = 0; offset < cipher.length; offset += 32) {
        final input = Uint8List(key.length + iv.length + 4);
        input.setAll(0, key);
        input.setAll(key.length, iv);
        final ctrOffset = key.length + iv.length;
        input[ctrOffset] = (counter >> 24) & 0xFF;
        input[ctrOffset + 1] = (counter >> 16) & 0xFF;
        input[ctrOffset + 2] = (counter >> 8) & 0xFF;
        input[ctrOffset + 3] = counter & 0xFF;

        final pad = sha256.convert(input).bytes;
        final chunkLen = (cipher.length - offset) > 32
            ? 32
            : (cipher.length - offset);
        for (var j = 0; j < chunkLen; j++) {
          plain[offset + j] = cipher[offset + j] ^ pad[j];
        }
        counter++;
      }

      final text = utf8.decode(plain);
      final decoded = jsonDecode(text);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// Returns true when the BingeAPI embed page's metadata matches the
  /// requested movie/show (`expectedTitle` / `expectedImdbId`). BingeAPI
  /// occasionally maps a TMDB ID to a different movie inside `window.__BB_PLAYER__`.
  @visibleForTesting
  static bool matchesExpectedMetadata({
    String? expectedTitle,
    String? expectedImdbId,
    String? actualTitle,
    String? actualImdbId,
  }) {
    final expImdb = expectedImdbId?.trim().toLowerCase() ?? '';
    final actImdb = actualImdbId?.trim().toLowerCase() ?? '';
    if (expImdb.isNotEmpty && actImdb.isNotEmpty && expImdb != actImdb) {
      return false;
    }

    final expTitle = expectedTitle?.trim() ?? '';
    final actTitle = actualTitle?.trim() ?? '';
    if (expTitle.isNotEmpty && actTitle.isNotEmpty) {
      Set<String> tokens(String s) => RegExp(r'[a-z0-9]+')
          .allMatches(s.toLowerCase())
          .map((m) => m.group(0)!)
          .where((t) => t.length > 1)
          .toSet();
      final tExp = tokens(expTitle);
      final tAct = tokens(actTitle);
      if (tExp.isNotEmpty &&
          tAct.isNotEmpty &&
          tExp.intersection(tAct).isEmpty) {
        return false;
      }
    }
    return true;
  }

  /// Resolves a playable HLS stream from BingeAPI for [tmdbId].
  static Future<ResolvedStream?> resolve({
    required int tmdbId,
    bool isTV = false,
    int season = 1,
    int episode = 1,
    String? expectedTitle,
    String? expectedImdbId,
    List<String> excludeUrls = const [],
    int startProviderIndex = 0,
    bool forDownload = false,
  }) async {
    final client = http.Client();
    try {
      final embedUrl = isTV
          ? '$_baseUrl/embed/tv/$tmdbId/$season/$episode'
          : '$_baseUrl/embed/movie/$tmdbId';

      _log('Resolving BingeAPI: $embedUrl');

      final embedRes = await client.get(
        Uri.parse(embedUrl),
        headers: const {
          'User-Agent': _userAgent,
          'Accept': 'text/html,application/xhtml+xml,*/*',
          'Referer': '$_baseUrl/',
        },
      ).timeout(const Duration(seconds: 10));

      if (embedRes.statusCode != 200) {
        _log('Embed page returned HTTP ${embedRes.statusCode}',
            level: LogLevel.warning);
        return null;
      }

      final configText = _decodeEmbedConfig(embedRes.body);
      if (configText == null) {
        _log('Failed to decode BingeAPI player config', level: LogLevel.warning);
        return null;
      }

      final ticket =
          RegExp(r'ticket:\s*"([^"]+)"').firstMatch(configText)?.group(1);
      final cfgTitle =
          RegExp(r'title:\s*"([^"]*)"').firstMatch(configText)?.group(1);
      final cfgImdb =
          RegExp(r'imdb:\s*"([^"]*)"').firstMatch(configText)?.group(1);
      final sourcesPath =
          RegExp(r'sourcesUrl:\s*"([^"]+)"').firstMatch(configText)?.group(1) ??
              '/api/player/sources';
      if (ticket == null || ticket.isEmpty) {
        _log('BingeAPI ticket missing in config', level: LogLevel.warning);
        return null;
      }

      if (!matchesExpectedMetadata(
        expectedTitle: expectedTitle,
        expectedImdbId: expectedImdbId,
        actualTitle: cfgTitle,
        actualImdbId: cfgImdb,
      )) {
        _log(
          'BingeAPI metadata mismatch for tmdbId=$tmdbId '
          '(expected="$expectedTitle"/$expectedImdbId, got="$cfgTitle"/$cfgImdb) — skipping',
          level: LogLevel.warning,
        );
        return null;
      }

      final obfHosts = _parseObfHosts(configText);
      final key = deriveKey(ticket);
      final apiHeaders = {
        'User-Agent': _userAgent,
        'Referer': embedUrl,
        'Origin': _baseUrl,
        'X-BB-Player': '1',
        'X-BB-Ticket': ticket,
        'Accept': 'application/json, */*',
      };

      final sourcesUri = Uri.parse(_baseUrl).resolve(sourcesPath);
      final sourcesRes = await client
          .get(sourcesUri, headers: apiHeaders)
          .timeout(const Duration(seconds: 10));

      if (sourcesRes.statusCode != 200) {
        _log('Sources endpoint returned HTTP ${sourcesRes.statusCode}',
            level: LogLevel.warning);
        return null;
      }

      final sourcesJson = _decodeResponse(sourcesRes.body, key);
      final rawServers = sourcesJson?['servers'];
      if (sourcesJson == null ||
          sourcesJson['ok'] != true ||
          rawServers is! List ||
          rawServers.isEmpty) {
        _log('No servers returned (${sourcesJson?['error'] ?? 'empty'})',
            level: LogLevel.warning);
        return null;
      }

      final servers = rawServers.whereType<Map<String, dynamic>>().toList();
      if (startProviderIndex == 0) {
        // Prioritize accurate TMDB/IMDb-indexed HLS servers before loose/regional
        // multi-dub mirrors (Aldebaran/Wezen can occasionally map a different
        // Indian/dubbed film for obscure or similarly-named titles).
        final priority = forDownload
            ? const [
                'Yildun',
                'Nashira',
                'Tarazed',
                'Mira',
                'Fomalhaut',
                'Regulus',
                'Markab',
                'Sirius',
                'Aldebaran',
                'Wezen',
              ]
            : const [
                'Yildun',
                'Regulus',
                'Nashira',
                'Tarazed',
                'Mira',
                'Fomalhaut',
                'Markab',
                'Sirius',
                'Aldebaran',
                'Wezen',
              ];
        servers.sort((a, b) {
          final ia = priority.indexOf((a['label'] as String?) ?? '');
          final ib = priority.indexOf((b['label'] as String?) ?? '');
          final ra = ia < 0 ? 500 : ia;
          final rb = ib < 0 ? 500 : ib;
          return ra.compareTo(rb);
        });
      }

      final shift = servers.isEmpty ? 0 : startProviderIndex % servers.length;
      final shifted = shift > 0
          ? [...servers.sublist(shift), ...servers.sublist(0, shift)]
          : servers;

      // Try healthy servers before any recently cooled-down servers.
      final now = DateTime.now();
      final healthy = <Map<String, dynamic>>[];
      final cooled = <Map<String, dynamic>>[];
      for (final srv in shifted) {
        final label = (srv['label'] as String?) ?? '';
        final until = _serverCooldownUntil[label];
        if (until != null && now.isBefore(until)) {
          cooled.add(srv);
        } else {
          if (until != null) _serverCooldownUntil.remove(label);
          healthy.add(srv);
        }
      }
      final ordered = [...healthy, ...cooled];

      Future<ResolvedStream?> probeServer(Map<String, dynamic> srv) async {
        final label = srv['label'] as String? ?? 'Server';
        final sourceUrl = srv['source_url'] as String?;
        if (sourceUrl == null || sourceUrl.isEmpty) return null;

        try {
          final resolveUri = Uri.parse(
            '$_baseUrl/api/player/resolve?src=${Uri.encodeComponent(sourceUrl)}',
          );
          final res = await client
              .get(resolveUri, headers: apiHeaders)
              .timeout(const Duration(seconds: 5));
          if (res.statusCode != 200) {
            _serverCooldownUntil[label] =
                DateTime.now().add(_serverCooldownDuration);
            return null;
          }

          final resolved = _decodeResponse(res.body, key);
          if (resolved == null || resolved['ok'] != true) {
            _log('Server $label failed resolve: ${resolved?['error']}');
            _serverCooldownUntil[label] =
                DateTime.now().add(_serverCooldownDuration);
            return null;
          }

          final streamUrl = resolved['url'] as String?;
          if (streamUrl == null ||
              streamUrl.isEmpty ||
              excludeUrls.contains(streamUrl)) {
            return null;
          }

          final streamType =
              (resolved['type'] as String? ?? 'hls').toLowerCase();
          String? masterBody;

          if (streamType == 'hls' ||
              streamUrl.toLowerCase().contains('.m3u8') ||
              isObfuscatedManifestUrl(streamUrl, obfHosts)) {
            masterBody = await _fetchVerifiedManifest(
              client,
              streamUrl,
              obfHosts: obfHosts,
            );
            if (masterBody == null) {
              _log('Server $label returned non-HLS / HTML — skipping',
                  level: LogLevel.warning);
              _serverCooldownUntil[label] =
                  DateTime.now().add(_serverCooldownDuration);
              return null;
            }
          } else {
            // Progressive MP4 check: verify it does not serve HTML.
            final ok = await _verifyNonHtmlMedia(client, streamUrl);
            if (!ok) {
              _log('Server $label progressive URL returned HTML — skipping',
                  level: LogLevel.warning);
              _serverCooldownUntil[label] =
                  DateTime.now().add(_serverCooldownDuration);
              return null;
            }
          }

          final tracks = masterBody != null
              ? StreamManifestUtils.parseMasterTracks(masterBody, streamUrl)
              : (subtitles: <SubtitleTrack>[], audioTracks: <AudioTrackOption>[]);

          final mergedSubs = _mergeSubtitles(
            resolved['subtitles'],
            tracks.subtitles,
          );

          _serverCooldownUntil.remove(label);
          _log(
            'Resolved "$label" (${srv['quality'] ?? ''}): $streamUrl '
            '(subs=${mergedSubs.length}, audio=${tracks.audioTracks.length}, obf=${isObfuscatedHost(streamUrl, obfHosts)})',
            level: LogLevel.success,
          );

          return ResolvedStream(
            url: streamUrl,
            referer: '$_baseUrl/',
            origin: _baseUrl,
            subtitles: mergedSubs,
            audioTracks: tracks.audioTracks,
            masterPlaylist: masterBody,
            obfHosts: obfHosts,
          );
        } catch (e) {
          _serverCooldownUntil[label] =
              DateTime.now().add(_serverCooldownDuration);
          _log('Server $label error: $e', level: LogLevel.warning);
          return null;
        }
      }

      // Probe servers in concurrent waves of 3 while still returning the
      // highest-priority valid server in each wave — slashes cold-start stalls
      // when top servers hang or time out.
      const batchSize = 3;
      for (var i = 0; i < ordered.length; i += batchSize) {
        final wave = ordered.sublist(i, (i + batchSize).clamp(0, ordered.length));
        final results = await Future.wait(wave.map(probeServer));
        for (final r in results) {
          if (r != null) return r;
        }
      }

      _log('All ${ordered.length} BingeAPI servers failed verification',
          level: LogLevel.warning);
      return null;
    } catch (e) {
      _log('BingeAPI error: $e', level: LogLevel.warning);
      return null;
    } finally {
      client.close();
    }
  }

  static Future<String?> _fetchVerifiedManifest(
    http.Client client,
    String url, {
    required List<String> obfHosts,
  }) async {
    final isObf = isObfuscatedManifestUrl(url, obfHosts);
    final fetchUrl = isObf ? rewriteObfuscatedManifestUrl(url) : url;
    final res = await client.get(
      Uri.parse(fetchUrl),
      headers: const {
        'User-Agent': _userAgent,
        'Referer': '$_baseUrl/',
        'Origin': _baseUrl,
        'Accept': '*/*',
      },
    ).timeout(const Duration(seconds: 5));

    if (res.statusCode != 200) return null;
    final text = isObf
        ? decodeObfuscatedManifestBytes(res.bodyBytes)
        : utf8.decode(res.bodyBytes, allowMalformed: true);
    if (!StreamManifestUtils.isValidHlsManifest(text)) return null;
    return text;
  }

  static Future<bool> _verifyNonHtmlMedia(http.Client client, String url) async {
    try {
      final req = http.Request('GET', Uri.parse(url))
        ..headers.addAll(const {
          'User-Agent': _userAgent,
          'Referer': '$_baseUrl/',
          'Origin': _baseUrl,
          'Range': 'bytes=0-255',
        });
      final streamed =
          await client.send(req).timeout(const Duration(seconds: 4));
      if (streamed.statusCode < 200 || streamed.statusCode >= 400) return false;
      final ctype = (streamed.headers['content-type'] ?? '').toLowerCase();
      if (ctype.contains('text/html')) return false;
      final sample = <int>[];
      await for (final chunk in streamed.stream) {
        sample.addAll(chunk);
        if (sample.length >= 64) break;
      }
      return !StreamManifestUtils.bytesLookLikeHtml(sample);
    } catch (_) {
      return false;
    }
  }

  static String? _decodeEmbedConfig(String html) {
    final match =
        RegExp(r'var\s+k=\[([^\]]+)\],d=\[([^\]]+)\]').firstMatch(html);
    if (match == null) return null;
    final k = match
        .group(1)!
        .split(',')
        .map((s) => int.tryParse(s.trim()) ?? 0)
        .toList();
    final d = match
        .group(2)!
        .split(',')
        .map((s) => int.tryParse(s.trim()) ?? 0)
        .toList();
    if (k.isEmpty || d.isEmpty) return null;

    final chars = List<int>.generate(
      d.length,
      (i) => d[i] ^ k[i % k.length],
      growable: false,
    );
    return utf8.decode(chars, allowMalformed: true);
  }

  static List<String> _parseObfHosts(String configText) {
    final match = RegExp(r'obfHosts:\s*(\[[^\]]*\])').firstMatch(configText);
    if (match == null) return const [];
    try {
      final list = jsonDecode(match.group(1)!);
      if (list is List) {
        return list.whereType<String>().where((s) => s.isNotEmpty).toList();
      }
    } catch (_) {}
    return const [];
  }

  static Map<String, dynamic>? _decodeResponse(String body, List<int> key) {
    try {
      final raw = jsonDecode(body);
      if (raw is! Map<String, dynamic>) return null;
      final enc = raw['enc'];
      if (enc is String && enc.isNotEmpty) {
        return decryptPayload(enc, key);
      }
      return raw;
    } catch (_) {
      return null;
    }
  }

  static List<SubtitleTrack> _mergeSubtitles(
    dynamic jsonSubs,
    List<SubtitleTrack> manifestSubs,
  ) {
    final out = <SubtitleTrack>[];
    final seenUrls = <String>{};

    if (jsonSubs is List) {
      for (final raw in jsonSubs) {
        if (raw is! Map) continue;
        final url = (raw['url'] as String?)?.trim() ?? '';
        if (url.isEmpty || !seenUrls.add(url)) continue;
        final label = (raw['label'] as String?)?.trim();
        final lang = (raw['lang'] as String?)?.trim() ?? 'en';
        out.add(SubtitleTrack(
          label: (label != null && label.isNotEmpty) ? label : lang,
          language: lang,
          url: url,
        ));
      }
    }
    for (final s in manifestSubs) {
      if (seenUrls.add(s.url)) out.add(s);
    }
    return out;
  }

  static void _log(String msg, {LogLevel level = LogLevel.info}) {
    DiagnosticService.instance.log('BingeAPI', msg, level: level);
  }
}
