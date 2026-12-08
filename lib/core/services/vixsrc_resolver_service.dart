import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'stream_resolver_service.dart';
import 'diagnostic_service.dart';

/// Direct HTTP extractor for VixSrc.to
///
/// VixSrc provides direct high-speed HLS (.m3u8) streams with multi-language
/// audio and subtitle tracks for movies and TV series by TMDB ID.
/// Does not depend on WebView rendering, bypasses Cloudflare challenges,
/// and returns in ~500ms.
class VixsrcResolverService {
  static const String _baseUrl = 'https://vixsrc.to';

  static const Map<String, String> _headers = {
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
    'Accept': 'application/json, text/javascript, */*; q=0.01',
    'Referer': '$_baseUrl/',
    'Origin': _baseUrl,
  };

  /// Resolves a playable HLS master playlist URL for [tmdbId].
  ///
  /// Retries up to 2 times to absorb cold-start DNS, TCP handshake latency,
  /// or transient socket resets commonly encountered on Android TV hardware.
  static Future<ResolvedStream?> resolve({
    required int tmdbId,
    bool isTV = false,
    int season = 1,
    int episode = 1,
  }) async {
    for (int attempt = 1; attempt <= 2; attempt++) {
      final client = http.Client();
      try {
        final apiUrl = isTV
            ? '$_baseUrl/api/tv/$tmdbId/$season/$episode'
            : '$_baseUrl/api/movie/$tmdbId';

        _log('Resolving VixSrc (attempt $attempt/2): $apiUrl');

        // Step 1: Call API endpoint to get the embed sub-path
        final res1 = await client
            .get(Uri.parse(apiUrl), headers: _headers)
            .timeout(const Duration(seconds: 10));

        if (res1.statusCode != 200) {
          _log('VixSrc API returned HTTP ${res1.statusCode} (attempt $attempt/2)',
              level: LogLevel.warning);
          if (attempt < 2) {
            await Future<void>.delayed(const Duration(milliseconds: 600));
            continue;
          }
          return null;
        }

        final Map<String, dynamic> data =
            jsonDecode(res1.body) as Map<String, dynamic>;
        final src = data['src'] as String?;
        if (src == null || src.isEmpty) {
          _log('VixSrc API returned no src attribute', level: LogLevel.warning);
          if (attempt < 2) {
            await Future<void>.delayed(const Duration(milliseconds: 600));
            continue;
          }
          return null;
        }

        // Step 2: Fetch embed page to extract session token, expires, and playlist base
        final embedUrl = '$_baseUrl$src';
        final res2 = await client.get(
          Uri.parse(embedUrl),
          headers: {
            ..._headers,
            'Accept': 'text/html,application/xhtml+xml,*/*',
          },
        ).timeout(const Duration(seconds: 10));

        if (res2.statusCode != 200) {
          _log(
              'VixSrc embed page returned HTTP ${res2.statusCode} (attempt $attempt/2)',
              level: LogLevel.warning);
          if (attempt < 2) {
            await Future<void>.delayed(const Duration(milliseconds: 600));
            continue;
          }
          return null;
        }

        final html = res2.body;
        final token =
            RegExp(r'''token["']\s*:\s*["']([^"']+)''').firstMatch(html)?.group(1);
        final expires =
            RegExp(r'''expires["']\s*:\s*["']([^"']+)''').firstMatch(html)?.group(1);
        final asn =
            RegExp(r'''asn["']\s*:\s*["']([^"']*)''').firstMatch(html)?.group(1);
        final playlist =
            RegExp(r'''url\s*:\s*["']([^"']+)''').firstMatch(html)?.group(1);
        final canPlayFHD =
            RegExp(r'window\.canPlayFHD\s*=\s*true').hasMatch(html);

        if (token == null || expires == null || playlist == null) {
          _log('VixSrc failed to parse token/expires/playlist tokens',
              level: LogLevel.warning);
          if (attempt < 2) {
            await Future<void>.delayed(const Duration(milliseconds: 600));
            continue;
          }
          return null;
        }

        String buildMasterUrl({required bool includeFhd}) {
          final uri = Uri.parse(playlist);
          final params = <String, String>{
            ...uri.queryParameters,
            'token': token,
            'expires': expires,
            if (asn != null && asn.isNotEmpty) 'asn': asn,
            if (includeFhd) 'h': '1',
          };
          return uri.replace(queryParameters: params).toString();
        }

        // Only append h=1 when VixSrc explicitly sets window.canPlayFHD = true;
        // sending h=1 unconditionally causes VixSrc to return HTTP 403 HTML.
        String masterUrl = buildMasterUrl(includeFhd: canPlayFHD);
        _log('VixSrc resolved master stream: $masterUrl (canPlayFHD=$canPlayFHD)');

        // Step 3: Fetch and verify the master playlist is actually #EXTM3U (never HTML)
        Future<http.Response> fetchManifest(String url) => client.get(
              Uri.parse(url),
              headers: {
                'User-Agent': _headers['User-Agent']!,
                'Accept': '*/*',
                'Referer': embedUrl,
                'Origin': _baseUrl,
              },
            ).timeout(const Duration(seconds: 10));

        var res3 = await fetchManifest(masterUrl);
        if ((res3.statusCode != 200 ||
                !StreamManifestUtils.isValidHlsManifest(res3.body)) &&
            canPlayFHD) {
          _log(
              'VixSrc h=1 manifest returned HTTP ${res3.statusCode}; retrying without h=1',
              level: LogLevel.warning);
          masterUrl = buildMasterUrl(includeFhd: false);
          res3 = await fetchManifest(masterUrl);
        }

        if (res3.statusCode != 200 ||
            !StreamManifestUtils.isValidHlsManifest(res3.body)) {
          _log(
              'VixSrc returned non-HLS response (HTTP ${res3.statusCode}, html=${StreamManifestUtils.looksLikeHtml(res3.body)})',
              level: LogLevel.warning);
          if (attempt < 2) {
            await Future<void>.delayed(const Duration(milliseconds: 600));
            continue;
          }
          return null;
        }

        final masterPlaylist = res3.body;
        final tracks =
            StreamManifestUtils.parseMasterTracks(masterPlaylist, masterUrl);
        if (tracks.subtitles.isNotEmpty) {
          _log('Discovered ${tracks.subtitles.length} subtitle tracks from VixSrc');
        }
        if (tracks.audioTracks.length > 1) {
          _log('Discovered ${tracks.audioTracks.length} audio tracks from VixSrc');
        }

        return ResolvedStream(
          url: masterUrl,
          referer: embedUrl,
          origin: _baseUrl,
          subtitles: tracks.subtitles,
          audioTracks: tracks.audioTracks,
          masterPlaylist: masterPlaylist,
        );
      } catch (e) {
        _log('VixSrc resolver error (attempt $attempt/2): $e',
            level: LogLevel.warning);
        if (attempt < 2) {
          await Future<void>.delayed(const Duration(milliseconds: 600));
          continue;
        }
        return null;
      } finally {
        client.close();
      }
    }
    return null;
  }

  static void _log(String msg, {LogLevel level = LogLevel.info}) {
    DiagnosticService.instance.log('VixSrc', msg, level: level);
  }
}
