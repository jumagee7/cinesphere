import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:subtitle/subtitle.dart' as sub_pkg;

import 'bingeapi_resolver_service.dart';
import 'diagnostic_service.dart';
import 'stream_resolver_service.dart';
import 'tmdb_service.dart';

/// Reliable subtitle discovery, language matching, loading, and format
/// normalization service.
///
/// Combines:
/// - Embedded/stream tracks (`.vtt`, `.srt`, HLS `.m3u8` VTT playlists, and
///   XOR-obfuscated BingeAPI `.txt` subtitle playlists)
/// - OpenSubtitles v3 (`opensubtitles-v3.strem.io`) external fallback keyed by
///   IMDb ID (resolved automatically from TMDB ID when needed), requiring no
///   API key.
class SubtitleService {
  SubtitleService._();

  static const String _openSubtitlesBase = 'https://opensubtitles-v3.strem.io';
  static const FlutterSecureStorage _secureStorage = FlutterSecureStorage();
  static const String _wyzieKeyName = 'wyzie_subtitles_api_key';

  static Future<String?> getWyzieApiKey() =>
      _secureStorage.read(key: _wyzieKeyName);

  static Future<void> saveWyzieApiKey(String key) async {
    final value = key.trim();
    if (value.isEmpty) {
      await _secureStorage.delete(key: _wyzieKeyName);
    } else {
      await _secureStorage.write(key: _wyzieKeyName, value: value);
    }
  }

  /// Wyzie fans out across multiple subtitle providers. Each user supplies
  /// their own key; no shared key is embedded in the app.
  static Future<List<SubtitleTrack>> fetchWyzieSubtitles({
    int tmdbId = 0,
    String? imdbId,
    bool isTV = false,
    int? season,
    int? episode,
    String preferredLanguage = 'English',
    http.Client? client,
  }) async {
    final key = await getWyzieApiKey();
    final id = (imdbId?.trim().isNotEmpty ?? false)
        ? imdbId!.trim()
        : (tmdbId > 0 ? '$tmdbId' : '');
    if (key == null || key.isEmpty || id.isEmpty) return const [];

    final language = canonicalLanguage(preferredLanguage);
    final query = <String, String>{
      'id': id,
      'language': language.isEmpty ? 'en' : language,
      'key': key,
      'format': 'srt,vtt',
      if (isTV && season != null && episode != null) ...{
        'season': '$season',
        'episode': '$episode',
      },
    };
    final ownsClient = client == null;
    final httpClient = client ?? http.Client();
    try {
      final uri = Uri.https('sub.wyzie.io', '/search', query);
      final response = await httpClient.get(uri, headers: const {
        'Accept': 'application/json',
        'User-Agent': _userAgent,
      }).timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        DiagnosticService.instance.warning(
          'Subtitles',
          'Wyzie returned HTTP ${response.statusCode}',
        );
        return const [];
      }
      final decoded = jsonDecode(response.body);
      final raw = decoded is List
          ? decoded
          : decoded is Map
              ? (decoded['subtitles'] ?? decoded['results'] ?? const [])
              : const [];
      if (raw is! List) return const [];
      final tracks = <SubtitleTrack>[];
      final seen = <String>{};
      for (final item in raw) {
        if (item is! Map) continue;
        final url = (item['url'] as String?)?.trim() ?? '';
        if (!url.startsWith('https://') || !seen.add(url)) continue;
        final format = (item['format'] as String?)?.toLowerCase() ?? '';
        if (!{'srt', 'vtt'}.contains(format)) continue;
        final languageCode = (item['language'] as String?) ??
            (item['display'] as String?) ??
            'en';
        final display = (item['display'] as String?) ??
            displayLanguageName(languageCode);
        tracks.add(SubtitleTrack(
          label: '$display (Wyzie)',
          language: languageCode,
          url: url,
        ));
      }
      tracks.sort((a, b) {
        final am = languageMatches(a, preferredLanguage) ? 0 : 1;
        final bm = languageMatches(b, preferredLanguage) ? 0 : 1;
        return am.compareTo(bm);
      });
      DiagnosticService.instance.info(
        'Subtitles',
        'Wyzie returned ${tracks.length} usable subtitle tracks',
      );
      return tracks;
    } catch (e) {
      DiagnosticService.instance.warning('Subtitles', 'Wyzie lookup failed: $e');
      return const [];
    } finally {
      if (ownsClient) httpClient.close();
    }
  }
  static const String _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static final RegExp _srtTimingRe = RegExp(
    r'\d{2}:\d{2}:\d{2},\d{3}\s*-->\s*\d{2}:\d{2}:\d{2},\d{3}',
  );
  static final RegExp _vttTimingRe = RegExp(
    r'(?:\d{2}:)?\d{2}:\d{2}\.\d{3}\s*-->\s*(?:\d{2}:)?\d{2}:\d{2}\.\d{3}',
  );

  /// Canonical language families mapping common ISO-639-1, ISO-639-2/B/T,
  /// and English/native names to a normalized canonical code + display name.
  static const List<({String canonical, String display, List<String> aliases})>
      _languageFamilies = [
    (
      canonical: 'en',
      display: 'English',
      aliases: ['en', 'eng', 'en-us', 'en-gb', 'english']
    ),
    (
      canonical: 'es',
      display: 'Spanish',
      aliases: ['es', 'spa', 'es-la', 'es-es', 'spanish', 'espanol', 'español']
    ),
    (
      canonical: 'fr',
      display: 'French',
      aliases: ['fr', 'fre', 'fra', 'french', 'francais', 'français']
    ),
    (
      canonical: 'ar',
      display: 'Arabic',
      aliases: ['ar', 'ara', 'arabic', 'عربي', 'العربية']
    ),
    (
      canonical: 'pt',
      display: 'Portuguese',
      aliases: [
        'pt',
        'por',
        'pob',
        'pt-br',
        'pt-pt',
        'portuguese',
        'portugues',
        'português',
        'brazilian'
      ]
    ),
    (
      canonical: 'de',
      display: 'German',
      aliases: ['de', 'deu', 'ger', 'german', 'deutsch']
    ),
    (
      canonical: 'it',
      display: 'Italian',
      aliases: ['it', 'ita', 'italian', 'italiano']
    ),
    (
      canonical: 'hi',
      display: 'Hindi',
      aliases: ['hi', 'hin', 'hindi']
    ),
    (
      canonical: 'ja',
      display: 'Japanese',
      aliases: ['ja', 'jpn', 'japanese']
    ),
    (
      canonical: 'ko',
      display: 'Korean',
      aliases: ['ko', 'kor', 'korean']
    ),
    (
      canonical: 'zh',
      display: 'Chinese',
      aliases: [
        'zh',
        'zho',
        'chi',
        'zh-cn',
        'zh-tw',
        'zht',
        'zhs',
        'chinese',
        'mandarin'
      ]
    ),
    (
      canonical: 'ru',
      display: 'Russian',
      aliases: ['ru', 'rus', 'russian']
    ),
    (
      canonical: 'nl',
      display: 'Dutch',
      aliases: ['nl', 'nld', 'dut', 'dutch', 'nederlands']
    ),
    (
      canonical: 'tr',
      display: 'Turkish',
      aliases: ['tr', 'tur', 'turkish', 'turkce', 'türkçe']
    ),
    (
      canonical: 'pl',
      display: 'Polish',
      aliases: ['pl', 'pol', 'polish', 'polski']
    ),
    (
      canonical: 'sv',
      display: 'Swedish',
      aliases: ['sv', 'swe', 'swedish', 'svenska']
    ),
    (
      canonical: 'no',
      display: 'Norwegian',
      aliases: ['no', 'nor', 'nob', 'nno', 'norwegian', 'norsk']
    ),
    (
      canonical: 'da',
      display: 'Danish',
      aliases: ['da', 'dan', 'danish', 'dansk']
    ),
    (
      canonical: 'fi',
      display: 'Finnish',
      aliases: ['fi', 'fin', 'finnish', 'suomi']
    ),
    (
      canonical: 'el',
      display: 'Greek',
      aliases: ['el', 'ell', 'gre', 'greek']
    ),
    (
      canonical: 'he',
      display: 'Hebrew',
      aliases: ['he', 'heb', 'hebrew']
    ),
    (
      canonical: 'id',
      display: 'Indonesian',
      aliases: ['id', 'ind', 'indonesian', 'bahasa']
    ),
    (
      canonical: 'ms',
      display: 'Malay',
      aliases: ['ms', 'msa', 'may', 'malay']
    ),
    (
      canonical: 'th',
      display: 'Thai',
      aliases: ['th', 'tha', 'thai']
    ),
    (
      canonical: 'vi',
      display: 'Vietnamese',
      aliases: ['vi', 'vie', 'vietnamese']
    ),
    (
      canonical: 'uk',
      display: 'Ukrainian',
      aliases: ['uk', 'ukr', 'ukrainian']
    ),
    (
      canonical: 'ro',
      display: 'Romanian',
      aliases: ['ro', 'ron', 'rum', 'romanian']
    ),
    (
      canonical: 'cs',
      display: 'Czech',
      aliases: ['cs', 'ces', 'cze', 'czech']
    ),
    (
      canonical: 'hu',
      display: 'Hungarian',
      aliases: ['hu', 'hun', 'hungarian']
    ),
    (
      canonical: 'fa',
      display: 'Persian',
      aliases: ['fa', 'fas', 'per', 'persian', 'farsi']
    ),
    (
      canonical: 'ur',
      display: 'Urdu',
      aliases: ['ur', 'urd', 'urdu']
    ),
    (
      canonical: 'bn',
      display: 'Bengali',
      aliases: ['bn', 'ben', 'bengali']
    ),
    (
      canonical: 'ta',
      display: 'Tamil',
      aliases: ['ta', 'tam', 'tamil']
    ),
    (
      canonical: 'te',
      display: 'Telugu',
      aliases: ['te', 'tel', 'telugu']
    ),
  ];

  static final Map<String, ({String canonical, String display})> _aliasIndex =
      () {
    final map = <String, ({String canonical, String display})>{};
    for (final fam in _languageFamilies) {
      for (final alias in fam.aliases) {
        map[alias] = (canonical: fam.canonical, display: fam.display);
      }
    }
    return map;
  }();

  /// Resolves a raw language code or name (`eng`, `pt-BR`, `Spanish`) to its
  /// canonical ISO-639-1 code (`en`, `pt`, `es`), or trimmed lowercase input.
  static String canonicalLanguage(String raw) {
    final clean = raw.trim().toLowerCase();
    if (clean.isEmpty) return '';
    final direct = _aliasIndex[clean];
    if (direct != null) return direct.canonical;
    final prefix = clean.split(RegExp(r'[-_\s(•]+')).first;
    final byPrefix = _aliasIndex[prefix];
    if (byPrefix != null) return byPrefix.canonical;
    return clean;
  }

  /// Human-readable display name for a language tag (e.g. `eng` -> `English`).
  static String displayLanguageName(String raw) {
    final clean = raw.trim().toLowerCase();
    if (clean.isEmpty) return 'Unknown';
    final direct = _aliasIndex[clean];
    if (direct != null) return direct.display;
    final prefix = clean.split(RegExp(r'[-_\s(•]+')).first;
    final byPrefix = _aliasIndex[prefix];
    if (byPrefix != null) return byPrefix.display;
    return raw.trim().toUpperCase();
  }

  /// True when [track] matches [preferredLanguage], handling ISO-639-1/2 codes
  /// (`en`/`eng`), display names (`English`), and locale tags (`en-US`).
  static bool languageMatches(SubtitleTrack track, String preferredLanguage) {
    final pref = preferredLanguage.trim().toLowerCase();
    if (pref.isEmpty) return false;
    final canonicalPref = canonicalLanguage(pref);
    final trackLang = canonicalLanguage(track.language);
    if (trackLang.isNotEmpty && trackLang == canonicalPref) return true;

    final rawLang = track.language.trim().toLowerCase();
    final rawLabel = track.label.trim().toLowerCase();
    if (rawLang == pref || rawLabel.contains(pref)) return true;

    final prefDisplay = displayLanguageName(pref).toLowerCase();
    if (prefDisplay != 'unknown' &&
        (rawLabel.contains(prefDisplay) || rawLang == prefDisplay)) {
      return true;
    }
    return false;
  }

  /// Selects the best [SubtitleTrack] from [tracks] for [preferredLanguage],
  /// skipping any URL in [excludeUrls]. Falls back to English, then first track.
  static SubtitleTrack? pickBestTrack(
    List<SubtitleTrack> tracks,
    String preferredLanguage, {
    Set<String> excludeUrls = const {},
  }) {
    final candidates =
        tracks.where((t) => !excludeUrls.contains(t.url)).toList();
    if (candidates.isEmpty) return null;

    for (final t in candidates) {
      if (languageMatches(t, preferredLanguage)) return t;
    }
    if (canonicalLanguage(preferredLanguage) != 'en') {
      for (final t in candidates) {
        if (languageMatches(t, 'English')) return t;
      }
    }
    return candidates.first;
  }

  /// Fetches external subtitle tracks from OpenSubtitles v3 (`opensubtitles-v3.strem.io`).
  ///
  /// Resolves [imdbId] from [tmdbId] via TMDB when missing. Returns tracks
  /// prioritized by [preferredLanguage], filtering out binary `.sub`/`.idx`.
  static Future<List<SubtitleTrack>> fetchExternalSubtitles({
    int tmdbId = 0,
    String? imdbId,
    bool isTV = false,
    int? season,
    int? episode,
    String preferredLanguage = 'English',
    http.Client? client,
  }) async {
    // Ignore malformed metadata IDs. Some catalog entries carry an empty or
    // non-IMDb external ID; resolve the IMDb ID from TMDB instead.
    final lookupStarted = DateTime.now();
    final suppliedImdb = imdbId?.trim();
    var resolvedImdb = suppliedImdb;
    DiagnosticService.instance.info(
      'OpenSubtitles',
      'LOOKUP START type=${isTV ? 'TV' : 'movie'} tmdbId=$tmdbId '
      'suppliedImdb=${suppliedImdb?.isNotEmpty == true ? suppliedImdb : '(none)'} '
      'season=${season ?? '-'} episode=${episode ?? '-'} '
      'language=$preferredLanguage',
    );
    if (resolvedImdb == null ||
        !RegExp(r'^tt[0-9]+

    final ownsClient = client == null;
    final httpClient = client ?? http.Client();
    try {
      // Some specials are indexed as S01E## even when the catalogue labels
      // them S00E##. Retry S00 as S01 only when the exact lookup is empty.
      final seasons = isTV
          ? <int>{season ?? 1, if ((season ?? 1) == 0) 1}.toList()
          : <int>[];
      final endpoints = isTV
          ? seasons
              .map((s) => Uri.parse(
                    '$_openSubtitlesBase/subtitles/series/$resolvedImdb:$s:${episode ?? 1}.json',
                  ))
              .toList()
          : [
              Uri.parse('$_openSubtitlesBase/subtitles/movie/$resolvedImdb.json')
            ];

      DiagnosticService.instance.info(
        'OpenSubtitles',
        'Prepared ${endpoints.length} endpoint(s): ${endpoints.join(' ; ')}',
      );
      for (var endpointIndex = 0; endpointIndex < endpoints.length; endpointIndex++) {
        final endpoint = endpoints[endpointIndex];
        final requestStarted = DateTime.now();
        DiagnosticService.instance.info(
          'OpenSubtitles',
          'REQUEST ${endpointIndex + 1}/${endpoints.length}: GET $endpoint',
        );
        final res = await httpClient.get(
          endpoint,
          headers: const {
            'User-Agent': _userAgent,
            'Accept': 'application/json',
          },
        ).timeout(const Duration(seconds: 10));
        final elapsedMs = DateTime.now().difference(requestStarted).inMilliseconds;
        final contentType = res.headers['content-type'] ?? '(missing)';
        DiagnosticService.instance.info(
          'OpenSubtitles',
          'RESPONSE status=${res.statusCode} elapsedMs=$elapsedMs '
          'contentType=$contentType bytes=${res.bodyBytes.length} '
          'finalUrl=${res.request?.url ?? endpoint}',
        );
        if (res.statusCode != 200) {
          final preview = res.body.length > 600 ? res.body.substring(0, 600) : res.body;
          DiagnosticService.instance.warning(
            'OpenSubtitles',
            'HTTP FAILURE status=${res.statusCode}; bodyPreview=$preview',
          );
          continue;
        }

        List<SubtitleTrack> tracks;
        try {
          final decoded = jsonDecode(res.body);
          final rootType = decoded.runtimeType;
          final subtitleValue = decoded is Map ? decoded['subtitles'] : null;
          final entryCount = subtitleValue is List ? subtitleValue.length : -1;
          DiagnosticService.instance.info(
            'OpenSubtitles',
            'JSON SHAPE root=$rootType subtitlesType=${subtitleValue.runtimeType} '
            'rawEntryCount=$entryCount',
          );
          tracks = parseOpenSubtitlesJson(
            res.body,
            preferredLanguage: preferredLanguage,
          );
          DiagnosticService.instance.info(
            'OpenSubtitles',
            'PARSE RESULT usableTracks=${tracks.length} '
            'preferredLanguage=$preferredLanguage',
          );
          if (tracks.isEmpty) {
            final preview = res.body.length > 600 ? res.body.substring(0, 600) : res.body;
            DiagnosticService.instance.warning(
              'OpenSubtitles',
              'EMPTY PARSE: no usable tracks after filtering. '
              'Response preview=$preview',
            );
          }
        } catch (e, stack) {
          DiagnosticService.instance.error(
            'OpenSubtitles',
            'JSON/PARSER FAILURE for $endpoint',
            e,
            stack,
          );
          continue;
        }

        if (tracks.isNotEmpty) {
          DiagnosticService.instance.success(
            'OpenSubtitles',
            'LOOKUP SUCCESS: ${tracks.length} tracks for $resolvedImdb '
            'after ${DateTime.now().difference(lookupStarted).inMilliseconds}ms',
          );
          return tracks;
        }
      }

      DiagnosticService.instance.warning(
        'OpenSubtitles',
        'LOOKUP EMPTY: no usable subtitle tracks for imdb=$resolvedImdb '
        'type=${isTV ? 'TV' : 'movie'} season=${season ?? '-'} '
        'episode=${episode ?? '-'} totalMs=${DateTime.now().difference(lookupStarted).inMilliseconds}',
      );
      return const [];
    } on TimeoutException catch (e, stack) {
      DiagnosticService.instance.error(
        'OpenSubtitles',
        'NETWORK TIMEOUT after 10 seconds for imdb=$resolvedImdb',
        e,
        stack,
      );
      return const [];
    } catch (e, stack) {
      DiagnosticService.instance.error(
        'OpenSubtitles',
        'NETWORK/LOOKUP EXCEPTION for imdb=$resolvedImdb',
        e,
        stack,
      );
      return const [];
    } finally {
      if (ownsClient) httpClient.close();
    }
  }
  /// Parses an OpenSubtitles v3 JSON response into prioritized [SubtitleTrack]s.
  static List<SubtitleTrack> parseOpenSubtitlesJson(
    String body, {
    String preferredLanguage = 'English',
    int maxPreferred = 6,
    int maxOtherPerLanguage = 2,
  }) {
    final decoded = jsonDecode(body);
    if (decoded is! Map) return const [];
    final rawList = decoded['subtitles'];
    if (rawList is! List || rawList.isEmpty) return const [];

    final entries = <({
      SubtitleTrack track,
      String canonicalLang,
      bool isPreferred,
      bool isEnglish,
      bool isUtf8,
    })>[];
    final seenUrls = <String>{};

    for (final item in rawList) {
      if (item is! Map) continue;
      final url = (item['url'] as String?)?.trim() ?? '';
      if (!url.startsWith('http') || !seenUrls.add(url)) continue;

      final fileName =
          ((item['subtitleFileName'] ?? item['movieReleaseName']) as String?)
                  ?.trim() ??
              '';
      final lowerName = fileName.toLowerCase();
      final lowerUrl = url.toLowerCase();
      if (lowerName.endsWith('.sub') ||
          lowerName.endsWith('.idx') ||
          lowerUrl.endsWith('.sub') ||
          lowerUrl.endsWith('.idx')) {
        continue;
      }

      final rawLang = (item['lang'] as String?)?.trim() ?? 'eng';
      final display = displayLanguageName(rawLang);
      final canonical = canonicalLanguage(rawLang);
      final encoding = (item['SubEncoding'] as String?)?.trim() ?? '';
      final isUtf8 = encoding.toUpperCase() == 'UTF-8' ||
          url.contains('subencoding-stremio-utf8');

      final track = SubtitleTrack(
        label: '$display (OpenSubtitles)',
        language: rawLang,
        url: url,
      );

      entries.add((
        track: track,
        canonicalLang: canonical,
        isPreferred: languageMatches(track, preferredLanguage),
        isEnglish: canonical == 'en',
        isUtf8: isUtf8,
      ));
    }

    entries.sort((a, b) {
      if (a.isPreferred != b.isPreferred) return a.isPreferred ? -1 : 1;
      if (a.isEnglish != b.isEnglish) return a.isEnglish ? -1 : 1;
      if (a.isUtf8 != b.isUtf8) return a.isUtf8 ? -1 : 1;
      return a.track.label.compareTo(b.track.label);
    });

    final perLangCounts = <String, int>{};
    final result = <SubtitleTrack>[];
    for (final e in entries) {
      final cap = e.isPreferred ? maxPreferred : maxOtherPerLanguage;
      final cur = perLangCounts[e.canonicalLang] ?? 0;
      if (cur >= cap) continue;
      perLangCounts[e.canonicalLang] = cur + 1;
      result.add(e.track);
    }
    return result;
  }

  /// Downloads and parses a [SubtitleTrack] into normalized cue text + type.
  ///
  /// Handles:
  /// - Direct `.vtt` and `.srt` files
  /// - Multi-segment HLS `.m3u8` VTT playlists (loads **all** segments in
  ///   concurrent batches, rather than truncating after the first few)
  /// - BingeAPI XOR-obfuscated `.txt` subtitle playlists when [obfHosts] matches
  /// - HTML error-page detection (returns `null` rather than broken text)
  static Future<({String content, sub_pkg.SubtitleType type})?> loadSubtitle(
    SubtitleTrack track, {
    Map<String, String>? headers,
    List<String> obfHosts = const [],
    http.Client? client,
  }) async {
    final rawUrl = track.url.trim();
    if (rawUrl.isEmpty) return null;

    final ownsClient = client == null;
    final httpClient = client ?? http.Client();
    final reqHeaders = <String, String>{
      'User-Agent': _userAgent,
      if (headers != null) ...headers,
    };

    try {
      final fetched = await _fetchSubtitleText(
        httpClient,
        Uri.parse(rawUrl),
        reqHeaders,
        obfHosts: obfHosts,
        timeout: const Duration(seconds: 10),
      );
      if (fetched == null || StreamManifestUtils.looksLikeHtml(fetched.body)) {
        return null;
      }

      var content = _stripBom(fetched.body);
      var effectiveUri = fetched.uri;

      // Resolve HLS subtitle playlists (and single-level variant playlists).
      if (StreamManifestUtils.isValidHlsManifest(content)) {
        final nestedUri = _firstVariantUri(content, effectiveUri);
        if (nestedUri != null) {
          final nested = await _fetchSubtitleText(
            httpClient,
            nestedUri,
            reqHeaders,
            obfHosts: obfHosts,
            timeout: const Duration(seconds: 10),
          );
          if (nested == null || StreamManifestUtils.looksLikeHtml(nested.body)) {
            return null;
          }
          content = _stripBom(nested.body);
          effectiveUri = nested.uri;
        }

        final segmentLines = content
            .split('\n')
            .map((l) => l.trim())
            .where((l) => l.isNotEmpty && !l.startsWith('#'))
            .toList();
        if (segmentLines.isEmpty) return null;

        final chunks = await _fetchAllVttSegments(
          httpClient,
          effectiveUri,
          segmentLines,
          reqHeaders,
          obfHosts: obfHosts,
        );
        final assembled = assembleHlsVttChunks(chunks);
        if (assembled == null) return null;
        return (content: assembled, type: sub_pkg.SubtitleType.vtt);
      }

      final detected = detectSubtitleType(content, rawUrl);
      if (detected == null) return null;

      // If VTT cues were detected without a `WEBVTT` header, prepend one so
      // `package:subtitle` parses them reliably.
      if (detected == sub_pkg.SubtitleType.vtt &&
          !content.trimLeft().startsWith('WEBVTT')) {
        content = 'WEBVTT\n\n$content';
      }

      return (content: content, type: detected);
    } catch (e) {
      DiagnosticService.instance.warning(
        'Subtitles',
        'Error loading track "${track.label}": $e',
      );
      return null;
    } finally {
      if (ownsClient) httpClient.close();
    }
  }

  /// Combines raw WebVTT segment payloads into a single valid WebVTT document.
  static String? assembleHlsVttChunks(List<String> chunks) {
    final buffer = StringBuffer('WEBVTT\n\n');
    var hasCues = false;

    for (final raw in chunks) {
      final clean = _stripVttSegmentHeader(_stripBom(raw));
      if (clean.isEmpty) continue;
      buffer.writeln(clean);
      buffer.writeln();
      hasCues = true;
    }

    return hasCues ? buffer.toString() : null;
  }

  /// Infers whether [content] is WebVTT or SRT, returning `null` if HTML or
  /// unrecognizable garbage.
  static sub_pkg.SubtitleType? detectSubtitleType(
    String content,
    String url,
  ) {
    final trimmed = _stripBom(content).trimLeft();
    if (trimmed.isEmpty || StreamManifestUtils.looksLikeHtml(trimmed)) {
      return null;
    }
    if (trimmed.startsWith('WEBVTT')) {
      return sub_pkg.SubtitleType.vtt;
    }
    if (_srtTimingRe.hasMatch(trimmed)) {
      return sub_pkg.SubtitleType.srt;
    }
    if (_vttTimingRe.hasMatch(trimmed)) {
      return sub_pkg.SubtitleType.vtt;
    }
    final lowerUrl = url.toLowerCase();
    if (lowerUrl.contains('.srt')) return sub_pkg.SubtitleType.srt;
    if (lowerUrl.contains('.vtt')) return sub_pkg.SubtitleType.vtt;
    return null;
  }

  static Future<({String body, Uri uri})?> _fetchSubtitleText(
    http.Client client,
    Uri uri,
    Map<String, String> headers, {
    required List<String> obfHosts,
    required Duration timeout,
  }) async {
    final useObf = BingeApiResolverService.isObfuscatedManifestUrl(
      uri.toString(),
      obfHosts,
    );
    final fetchUri = useObf
        ? Uri.parse(BingeApiResolverService.rewriteObfuscatedManifestUrl(
            uri.toString()))
        : uri;

    final res = await client.get(fetchUri, headers: headers).timeout(timeout);
    if (res.statusCode != 200) return null;

    if (useObf) {
      final decoded =
          BingeApiResolverService.decodeObfuscatedManifestBytes(res.bodyBytes);
      return (body: decoded, uri: uri);
    }

    return (
      body: utf8.decode(res.bodyBytes, allowMalformed: true),
      uri: fetchUri,
    );
  }

  static Uri? _firstVariantUri(String playlistBody, Uri baseUri) {
    final lines = playlistBody.split('\n').map((l) => l.trim()).toList();
    for (var i = 0; i < lines.length; i++) {
      if (!lines[i].startsWith('#EXT-X-STREAM-INF')) continue;
      for (var j = i + 1; j < lines.length; j++) {
        final next = lines[j];
        if (next.isEmpty || next.startsWith('#')) continue;
        return baseUri.resolve(next);
      }
    }
    return null;
  }

  static Future<List<String>> _fetchAllVttSegments(
    http.Client client,
    Uri playlistUri,
    List<String> segmentLines,
    Map<String, String> headers, {
    required List<String> obfHosts,
  }) async {
    final results = List<String?>.filled(segmentLines.length, null);
    const batchSize = 8;

    for (var start = 0; start < segmentLines.length; start += batchSize) {
      final end = (start + batchSize) > segmentLines.length
          ? segmentLines.length
          : start + batchSize;
      await Future.wait([
        for (var idx = start; idx < end; idx++)
          () async {
            try {
              final segUri = playlistUri.resolve(segmentLines[idx]);
              final fetched = await _fetchSubtitleText(
                client,
                segUri,
                headers,
                obfHosts: obfHosts,
                timeout: const Duration(seconds: 8),
              );
              if (fetched != null &&
                  !StreamManifestUtils.looksLikeHtml(fetched.body)) {
                results[idx] = fetched.body;
              }
            } catch (_) {}
          }(),
      ]);
    }

    return results.whereType<String>().toList();
  }

  static String _stripBom(String input) =>
      input.startsWith('\uFEFF') ? input.substring(1) : input;

  static String _stripVttSegmentHeader(String segment) {
    final normalized = segment.replaceAll('\r\n', '\n').trim();
    if (!normalized.startsWith('WEBVTT')) return normalized;

    final firstBlank = normalized.indexOf('\n\n');
    if (firstBlank != -1) {
      final headerBlock = normalized.substring(0, firstBlank);
      // Only treat the leading block as metadata if it has no cue timing line.
      if (!headerBlock.contains('-->')) {
        return normalized.substring(firstBlank + 2).trim();
      }
    }

    // Fallback: strip only the first WEBVTT / X-TIMESTAMP-MAP lines.
    return normalized
        .replaceFirst(
          RegExp(r'^WEBVTT[^\n]*\n(?:(?:X-TIMESTAMP-MAP|Kind|Language):[^\n]*\n)*\n*'),
          '',
        )
        .trim();
  }
}
).hasMatch(resolvedImdb)) {
      DiagnosticService.instance.info(
        'OpenSubtitles',
        'IMDb ID missing/invalid; resolving from TMDB id=$tmdbId isTV=$isTV',
      );
      resolvedImdb =
          tmdbId > 0 ? await TmdbService.getImdbId(tmdbId, isTV: isTV) : null;
    }
    if (resolvedImdb == null ||
        !RegExp(r'^tt[0-9]+

    final ownsClient = client == null;
    final httpClient = client ?? http.Client();
    try {
      // Some specials are indexed as S01E## even when the catalogue labels
      // them S00E##. Retry S00 as S01 only when the exact lookup is empty.
      final seasons = isTV
          ? <int>{season ?? 1, if ((season ?? 1) == 0) 1}.toList()
          : <int>[];
      final endpoints = isTV
          ? seasons
              .map((s) => Uri.parse(
                    '$_openSubtitlesBase/subtitles/series/$resolvedImdb:$s:${episode ?? 1}.json',
                  ))
              .toList()
          : [
              Uri.parse('$_openSubtitlesBase/subtitles/movie/$resolvedImdb.json')
            ];

      for (final endpoint in endpoints) {
        final res = await httpClient.get(
          endpoint,
          headers: const {
            'User-Agent': _userAgent,
            'Accept': 'application/json',
          },
        ).timeout(const Duration(seconds: 10));

        if (res.statusCode != 200) {
          DiagnosticService.instance.warning(
            'Subtitles',
            'OpenSubtitles returned HTTP ${res.statusCode} for $endpoint',
          );
          continue;
        }

        List<SubtitleTrack> tracks;
        try {
          tracks = parseOpenSubtitlesJson(
            res.body,
            preferredLanguage: preferredLanguage,
          );
        } catch (e) {
          DiagnosticService.instance.warning(
            'Subtitles',
            'Could not parse OpenSubtitles response for $endpoint: $e',
          );
          continue;
        }

        if (tracks.isNotEmpty) {
          DiagnosticService.instance.info(
            'Subtitles',
            'OpenSubtitles returned ${tracks.length} usable tracks for $endpoint',
          );
          return tracks;
        }
      }

      DiagnosticService.instance.warning(
        'Subtitles',
        'No subtitle tracks returned for $resolvedImdb',
      );
      return const [];
    } catch (e) {
      DiagnosticService.instance.warning(
        'Subtitles',
        'OpenSubtitles lookup failed: $e',
      );
      return const [];
    } finally {
      if (ownsClient) httpClient.close();
    }
  }
  /// Parses an OpenSubtitles v3 JSON response into prioritized [SubtitleTrack]s.
  static List<SubtitleTrack> parseOpenSubtitlesJson(
    String body, {
    String preferredLanguage = 'English',
    int maxPreferred = 6,
    int maxOtherPerLanguage = 2,
  }) {
    final decoded = jsonDecode(body);
    if (decoded is! Map) return const [];
    final rawList = decoded['subtitles'];
    if (rawList is! List || rawList.isEmpty) return const [];

    final entries = <({
      SubtitleTrack track,
      String canonicalLang,
      bool isPreferred,
      bool isEnglish,
      bool isUtf8,
    })>[];
    final seenUrls = <String>{};

    for (final item in rawList) {
      if (item is! Map) continue;
      final url = (item['url'] as String?)?.trim() ?? '';
      if (!url.startsWith('http') || !seenUrls.add(url)) continue;

      final fileName =
          ((item['subtitleFileName'] ?? item['movieReleaseName']) as String?)
                  ?.trim() ??
              '';
      final lowerName = fileName.toLowerCase();
      final lowerUrl = url.toLowerCase();
      if (lowerName.endsWith('.sub') ||
          lowerName.endsWith('.idx') ||
          lowerUrl.endsWith('.sub') ||
          lowerUrl.endsWith('.idx')) {
        continue;
      }

      final rawLang = (item['lang'] as String?)?.trim() ?? 'eng';
      final display = displayLanguageName(rawLang);
      final canonical = canonicalLanguage(rawLang);
      final encoding = (item['SubEncoding'] as String?)?.trim() ?? '';
      final isUtf8 = encoding.toUpperCase() == 'UTF-8' ||
          url.contains('subencoding-stremio-utf8');

      final track = SubtitleTrack(
        label: '$display (OpenSubtitles)',
        language: rawLang,
        url: url,
      );

      entries.add((
        track: track,
        canonicalLang: canonical,
        isPreferred: languageMatches(track, preferredLanguage),
        isEnglish: canonical == 'en',
        isUtf8: isUtf8,
      ));
    }

    entries.sort((a, b) {
      if (a.isPreferred != b.isPreferred) return a.isPreferred ? -1 : 1;
      if (a.isEnglish != b.isEnglish) return a.isEnglish ? -1 : 1;
      if (a.isUtf8 != b.isUtf8) return a.isUtf8 ? -1 : 1;
      return a.track.label.compareTo(b.track.label);
    });

    final perLangCounts = <String, int>{};
    final result = <SubtitleTrack>[];
    for (final e in entries) {
      final cap = e.isPreferred ? maxPreferred : maxOtherPerLanguage;
      final cur = perLangCounts[e.canonicalLang] ?? 0;
      if (cur >= cap) continue;
      perLangCounts[e.canonicalLang] = cur + 1;
      result.add(e.track);
    }
    return result;
  }

  /// Downloads and parses a [SubtitleTrack] into normalized cue text + type.
  ///
  /// Handles:
  /// - Direct `.vtt` and `.srt` files
  /// - Multi-segment HLS `.m3u8` VTT playlists (loads **all** segments in
  ///   concurrent batches, rather than truncating after the first few)
  /// - BingeAPI XOR-obfuscated `.txt` subtitle playlists when [obfHosts] matches
  /// - HTML error-page detection (returns `null` rather than broken text)
  static Future<({String content, sub_pkg.SubtitleType type})?> loadSubtitle(
    SubtitleTrack track, {
    Map<String, String>? headers,
    List<String> obfHosts = const [],
    http.Client? client,
  }) async {
    final rawUrl = track.url.trim();
    if (rawUrl.isEmpty) return null;

    final ownsClient = client == null;
    final httpClient = client ?? http.Client();
    final reqHeaders = <String, String>{
      'User-Agent': _userAgent,
      if (headers != null) ...headers,
    };

    try {
      final fetched = await _fetchSubtitleText(
        httpClient,
        Uri.parse(rawUrl),
        reqHeaders,
        obfHosts: obfHosts,
        timeout: const Duration(seconds: 10),
      );
      if (fetched == null || StreamManifestUtils.looksLikeHtml(fetched.body)) {
        return null;
      }

      var content = _stripBom(fetched.body);
      var effectiveUri = fetched.uri;

      // Resolve HLS subtitle playlists (and single-level variant playlists).
      if (StreamManifestUtils.isValidHlsManifest(content)) {
        final nestedUri = _firstVariantUri(content, effectiveUri);
        if (nestedUri != null) {
          final nested = await _fetchSubtitleText(
            httpClient,
            nestedUri,
            reqHeaders,
            obfHosts: obfHosts,
            timeout: const Duration(seconds: 10),
          );
          if (nested == null || StreamManifestUtils.looksLikeHtml(nested.body)) {
            return null;
          }
          content = _stripBom(nested.body);
          effectiveUri = nested.uri;
        }

        final segmentLines = content
            .split('\n')
            .map((l) => l.trim())
            .where((l) => l.isNotEmpty && !l.startsWith('#'))
            .toList();
        if (segmentLines.isEmpty) return null;

        final chunks = await _fetchAllVttSegments(
          httpClient,
          effectiveUri,
          segmentLines,
          reqHeaders,
          obfHosts: obfHosts,
        );
        final assembled = assembleHlsVttChunks(chunks);
        if (assembled == null) return null;
        return (content: assembled, type: sub_pkg.SubtitleType.vtt);
      }

      final detected = detectSubtitleType(content, rawUrl);
      if (detected == null) return null;

      // If VTT cues were detected without a `WEBVTT` header, prepend one so
      // `package:subtitle` parses them reliably.
      if (detected == sub_pkg.SubtitleType.vtt &&
          !content.trimLeft().startsWith('WEBVTT')) {
        content = 'WEBVTT\n\n$content';
      }

      return (content: content, type: detected);
    } catch (e) {
      DiagnosticService.instance.warning(
        'Subtitles',
        'Error loading track "${track.label}": $e',
      );
      return null;
    } finally {
      if (ownsClient) httpClient.close();
    }
  }

  /// Combines raw WebVTT segment payloads into a single valid WebVTT document.
  static String? assembleHlsVttChunks(List<String> chunks) {
    final buffer = StringBuffer('WEBVTT\n\n');
    var hasCues = false;

    for (final raw in chunks) {
      final clean = _stripVttSegmentHeader(_stripBom(raw));
      if (clean.isEmpty) continue;
      buffer.writeln(clean);
      buffer.writeln();
      hasCues = true;
    }

    return hasCues ? buffer.toString() : null;
  }

  /// Infers whether [content] is WebVTT or SRT, returning `null` if HTML or
  /// unrecognizable garbage.
  static sub_pkg.SubtitleType? detectSubtitleType(
    String content,
    String url,
  ) {
    final trimmed = _stripBom(content).trimLeft();
    if (trimmed.isEmpty || StreamManifestUtils.looksLikeHtml(trimmed)) {
      return null;
    }
    if (trimmed.startsWith('WEBVTT')) {
      return sub_pkg.SubtitleType.vtt;
    }
    if (_srtTimingRe.hasMatch(trimmed)) {
      return sub_pkg.SubtitleType.srt;
    }
    if (_vttTimingRe.hasMatch(trimmed)) {
      return sub_pkg.SubtitleType.vtt;
    }
    final lowerUrl = url.toLowerCase();
    if (lowerUrl.contains('.srt')) return sub_pkg.SubtitleType.srt;
    if (lowerUrl.contains('.vtt')) return sub_pkg.SubtitleType.vtt;
    return null;
  }

  static Future<({String body, Uri uri})?> _fetchSubtitleText(
    http.Client client,
    Uri uri,
    Map<String, String> headers, {
    required List<String> obfHosts,
    required Duration timeout,
  }) async {
    final useObf = BingeApiResolverService.isObfuscatedManifestUrl(
      uri.toString(),
      obfHosts,
    );
    final fetchUri = useObf
        ? Uri.parse(BingeApiResolverService.rewriteObfuscatedManifestUrl(
            uri.toString()))
        : uri;

    final res = await client.get(fetchUri, headers: headers).timeout(timeout);
    if (res.statusCode != 200) return null;

    if (useObf) {
      final decoded =
          BingeApiResolverService.decodeObfuscatedManifestBytes(res.bodyBytes);
      return (body: decoded, uri: uri);
    }

    return (
      body: utf8.decode(res.bodyBytes, allowMalformed: true),
      uri: fetchUri,
    );
  }

  static Uri? _firstVariantUri(String playlistBody, Uri baseUri) {
    final lines = playlistBody.split('\n').map((l) => l.trim()).toList();
    for (var i = 0; i < lines.length; i++) {
      if (!lines[i].startsWith('#EXT-X-STREAM-INF')) continue;
      for (var j = i + 1; j < lines.length; j++) {
        final next = lines[j];
        if (next.isEmpty || next.startsWith('#')) continue;
        return baseUri.resolve(next);
      }
    }
    return null;
  }

  static Future<List<String>> _fetchAllVttSegments(
    http.Client client,
    Uri playlistUri,
    List<String> segmentLines,
    Map<String, String> headers, {
    required List<String> obfHosts,
  }) async {
    final results = List<String?>.filled(segmentLines.length, null);
    const batchSize = 8;

    for (var start = 0; start < segmentLines.length; start += batchSize) {
      final end = (start + batchSize) > segmentLines.length
          ? segmentLines.length
          : start + batchSize;
      await Future.wait([
        for (var idx = start; idx < end; idx++)
          () async {
            try {
              final segUri = playlistUri.resolve(segmentLines[idx]);
              final fetched = await _fetchSubtitleText(
                client,
                segUri,
                headers,
                obfHosts: obfHosts,
                timeout: const Duration(seconds: 8),
              );
              if (fetched != null &&
                  !StreamManifestUtils.looksLikeHtml(fetched.body)) {
                results[idx] = fetched.body;
              }
            } catch (_) {}
          }(),
      ]);
    }

    return results.whereType<String>().toList();
  }

  static String _stripBom(String input) =>
      input.startsWith('\uFEFF') ? input.substring(1) : input;

  static String _stripVttSegmentHeader(String segment) {
    final normalized = segment.replaceAll('\r\n', '\n').trim();
    if (!normalized.startsWith('WEBVTT')) return normalized;

    final firstBlank = normalized.indexOf('\n\n');
    if (firstBlank != -1) {
      final headerBlock = normalized.substring(0, firstBlank);
      // Only treat the leading block as metadata if it has no cue timing line.
      if (!headerBlock.contains('-->')) {
        return normalized.substring(firstBlank + 2).trim();
      }
    }

    // Fallback: strip only the first WEBVTT / X-TIMESTAMP-MAP lines.
    return normalized
        .replaceFirst(
          RegExp(r'^WEBVTT[^\n]*\n(?:(?:X-TIMESTAMP-MAP|Kind|Language):[^\n]*\n)*\n*'),
          '',
        )
        .trim();
  }
}
).hasMatch(resolvedImdb)) {
      DiagnosticService.instance.warning(
        'OpenSubtitles',
        'LOOKUP ABORTED: no valid IMDb ID. tmdbId=$tmdbId isTV=$isTV '
        'suppliedImdb=${suppliedImdb ?? '(null)'} resolvedImdb=${resolvedImdb ?? '(null)'}',
      );
      return const [];
    }
    DiagnosticService.instance.info(
      'OpenSubtitles',
      'IMDb ID ready: $resolvedImdb (source=${suppliedImdb == resolvedImdb ? 'catalogue' : 'TMDB lookup'})',
    );

    final ownsClient = client == null;
    final httpClient = client ?? http.Client();
    try {
      // Some specials are indexed as S01E## even when the catalogue labels
      // them S00E##. Retry S00 as S01 only when the exact lookup is empty.
      final seasons = isTV
          ? <int>{season ?? 1, if ((season ?? 1) == 0) 1}.toList()
          : <int>[];
      final endpoints = isTV
          ? seasons
              .map((s) => Uri.parse(
                    '$_openSubtitlesBase/subtitles/series/$resolvedImdb:$s:${episode ?? 1}.json',
                  ))
              .toList()
          : [
              Uri.parse('$_openSubtitlesBase/subtitles/movie/$resolvedImdb.json')
            ];

      for (final endpoint in endpoints) {
        final res = await httpClient.get(
          endpoint,
          headers: const {
            'User-Agent': _userAgent,
            'Accept': 'application/json',
          },
        ).timeout(const Duration(seconds: 10));

        if (res.statusCode != 200) {
          DiagnosticService.instance.warning(
            'Subtitles',
            'OpenSubtitles returned HTTP ${res.statusCode} for $endpoint',
          );
          continue;
        }

        List<SubtitleTrack> tracks;
        try {
          tracks = parseOpenSubtitlesJson(
            res.body,
            preferredLanguage: preferredLanguage,
          );
        } catch (e) {
          DiagnosticService.instance.warning(
            'Subtitles',
            'Could not parse OpenSubtitles response for $endpoint: $e',
          );
          continue;
        }

        if (tracks.isNotEmpty) {
          DiagnosticService.instance.info(
            'Subtitles',
            'OpenSubtitles returned ${tracks.length} usable tracks for $endpoint',
          );
          return tracks;
        }
      }

      DiagnosticService.instance.warning(
        'Subtitles',
        'No subtitle tracks returned for $resolvedImdb',
      );
      return const [];
    } catch (e) {
      DiagnosticService.instance.warning(
        'Subtitles',
        'OpenSubtitles lookup failed: $e',
      );
      return const [];
    } finally {
      if (ownsClient) httpClient.close();
    }
  }
  /// Parses an OpenSubtitles v3 JSON response into prioritized [SubtitleTrack]s.
  static List<SubtitleTrack> parseOpenSubtitlesJson(
    String body, {
    String preferredLanguage = 'English',
    int maxPreferred = 6,
    int maxOtherPerLanguage = 2,
  }) {
    final decoded = jsonDecode(body);
    if (decoded is! Map) return const [];
    final rawList = decoded['subtitles'];
    if (rawList is! List || rawList.isEmpty) return const [];

    final entries = <({
      SubtitleTrack track,
      String canonicalLang,
      bool isPreferred,
      bool isEnglish,
      bool isUtf8,
    })>[];
    final seenUrls = <String>{};

    for (final item in rawList) {
      if (item is! Map) continue;
      final url = (item['url'] as String?)?.trim() ?? '';
      if (!url.startsWith('http') || !seenUrls.add(url)) continue;

      final fileName =
          ((item['subtitleFileName'] ?? item['movieReleaseName']) as String?)
                  ?.trim() ??
              '';
      final lowerName = fileName.toLowerCase();
      final lowerUrl = url.toLowerCase();
      if (lowerName.endsWith('.sub') ||
          lowerName.endsWith('.idx') ||
          lowerUrl.endsWith('.sub') ||
          lowerUrl.endsWith('.idx')) {
        continue;
      }

      final rawLang = (item['lang'] as String?)?.trim() ?? 'eng';
      final display = displayLanguageName(rawLang);
      final canonical = canonicalLanguage(rawLang);
      final encoding = (item['SubEncoding'] as String?)?.trim() ?? '';
      final isUtf8 = encoding.toUpperCase() == 'UTF-8' ||
          url.contains('subencoding-stremio-utf8');

      final track = SubtitleTrack(
        label: '$display (OpenSubtitles)',
        language: rawLang,
        url: url,
      );

      entries.add((
        track: track,
        canonicalLang: canonical,
        isPreferred: languageMatches(track, preferredLanguage),
        isEnglish: canonical == 'en',
        isUtf8: isUtf8,
      ));
    }

    entries.sort((a, b) {
      if (a.isPreferred != b.isPreferred) return a.isPreferred ? -1 : 1;
      if (a.isEnglish != b.isEnglish) return a.isEnglish ? -1 : 1;
      if (a.isUtf8 != b.isUtf8) return a.isUtf8 ? -1 : 1;
      return a.track.label.compareTo(b.track.label);
    });

    final perLangCounts = <String, int>{};
    final result = <SubtitleTrack>[];
    for (final e in entries) {
      final cap = e.isPreferred ? maxPreferred : maxOtherPerLanguage;
      final cur = perLangCounts[e.canonicalLang] ?? 0;
      if (cur >= cap) continue;
      perLangCounts[e.canonicalLang] = cur + 1;
      result.add(e.track);
    }
    return result;
  }

  /// Downloads and parses a [SubtitleTrack] into normalized cue text + type.
  ///
  /// Handles:
  /// - Direct `.vtt` and `.srt` files
  /// - Multi-segment HLS `.m3u8` VTT playlists (loads **all** segments in
  ///   concurrent batches, rather than truncating after the first few)
  /// - BingeAPI XOR-obfuscated `.txt` subtitle playlists when [obfHosts] matches
  /// - HTML error-page detection (returns `null` rather than broken text)
  static Future<({String content, sub_pkg.SubtitleType type})?> loadSubtitle(
    SubtitleTrack track, {
    Map<String, String>? headers,
    List<String> obfHosts = const [],
    http.Client? client,
  }) async {
    final rawUrl = track.url.trim();
    if (rawUrl.isEmpty) return null;

    final ownsClient = client == null;
    final httpClient = client ?? http.Client();
    final reqHeaders = <String, String>{
      'User-Agent': _userAgent,
      if (headers != null) ...headers,
    };

    try {
      final fetched = await _fetchSubtitleText(
        httpClient,
        Uri.parse(rawUrl),
        reqHeaders,
        obfHosts: obfHosts,
        timeout: const Duration(seconds: 10),
      );
      if (fetched == null || StreamManifestUtils.looksLikeHtml(fetched.body)) {
        return null;
      }

      var content = _stripBom(fetched.body);
      var effectiveUri = fetched.uri;

      // Resolve HLS subtitle playlists (and single-level variant playlists).
      if (StreamManifestUtils.isValidHlsManifest(content)) {
        final nestedUri = _firstVariantUri(content, effectiveUri);
        if (nestedUri != null) {
          final nested = await _fetchSubtitleText(
            httpClient,
            nestedUri,
            reqHeaders,
            obfHosts: obfHosts,
            timeout: const Duration(seconds: 10),
          );
          if (nested == null || StreamManifestUtils.looksLikeHtml(nested.body)) {
            return null;
          }
          content = _stripBom(nested.body);
          effectiveUri = nested.uri;
        }

        final segmentLines = content
            .split('\n')
            .map((l) => l.trim())
            .where((l) => l.isNotEmpty && !l.startsWith('#'))
            .toList();
        if (segmentLines.isEmpty) return null;

        final chunks = await _fetchAllVttSegments(
          httpClient,
          effectiveUri,
          segmentLines,
          reqHeaders,
          obfHosts: obfHosts,
        );
        final assembled = assembleHlsVttChunks(chunks);
        if (assembled == null) return null;
        return (content: assembled, type: sub_pkg.SubtitleType.vtt);
      }

      final detected = detectSubtitleType(content, rawUrl);
      if (detected == null) return null;

      // If VTT cues were detected without a `WEBVTT` header, prepend one so
      // `package:subtitle` parses them reliably.
      if (detected == sub_pkg.SubtitleType.vtt &&
          !content.trimLeft().startsWith('WEBVTT')) {
        content = 'WEBVTT\n\n$content';
      }

      return (content: content, type: detected);
    } catch (e) {
      DiagnosticService.instance.warning(
        'Subtitles',
        'Error loading track "${track.label}": $e',
      );
      return null;
    } finally {
      if (ownsClient) httpClient.close();
    }
  }

  /// Combines raw WebVTT segment payloads into a single valid WebVTT document.
  static String? assembleHlsVttChunks(List<String> chunks) {
    final buffer = StringBuffer('WEBVTT\n\n');
    var hasCues = false;

    for (final raw in chunks) {
      final clean = _stripVttSegmentHeader(_stripBom(raw));
      if (clean.isEmpty) continue;
      buffer.writeln(clean);
      buffer.writeln();
      hasCues = true;
    }

    return hasCues ? buffer.toString() : null;
  }

  /// Infers whether [content] is WebVTT or SRT, returning `null` if HTML or
  /// unrecognizable garbage.
  static sub_pkg.SubtitleType? detectSubtitleType(
    String content,
    String url,
  ) {
    final trimmed = _stripBom(content).trimLeft();
    if (trimmed.isEmpty || StreamManifestUtils.looksLikeHtml(trimmed)) {
      return null;
    }
    if (trimmed.startsWith('WEBVTT')) {
      return sub_pkg.SubtitleType.vtt;
    }
    if (_srtTimingRe.hasMatch(trimmed)) {
      return sub_pkg.SubtitleType.srt;
    }
    if (_vttTimingRe.hasMatch(trimmed)) {
      return sub_pkg.SubtitleType.vtt;
    }
    final lowerUrl = url.toLowerCase();
    if (lowerUrl.contains('.srt')) return sub_pkg.SubtitleType.srt;
    if (lowerUrl.contains('.vtt')) return sub_pkg.SubtitleType.vtt;
    return null;
  }

  static Future<({String body, Uri uri})?> _fetchSubtitleText(
    http.Client client,
    Uri uri,
    Map<String, String> headers, {
    required List<String> obfHosts,
    required Duration timeout,
  }) async {
    final useObf = BingeApiResolverService.isObfuscatedManifestUrl(
      uri.toString(),
      obfHosts,
    );
    final fetchUri = useObf
        ? Uri.parse(BingeApiResolverService.rewriteObfuscatedManifestUrl(
            uri.toString()))
        : uri;

    final res = await client.get(fetchUri, headers: headers).timeout(timeout);
    if (res.statusCode != 200) return null;

    if (useObf) {
      final decoded =
          BingeApiResolverService.decodeObfuscatedManifestBytes(res.bodyBytes);
      return (body: decoded, uri: uri);
    }

    return (
      body: utf8.decode(res.bodyBytes, allowMalformed: true),
      uri: fetchUri,
    );
  }

  static Uri? _firstVariantUri(String playlistBody, Uri baseUri) {
    final lines = playlistBody.split('\n').map((l) => l.trim()).toList();
    for (var i = 0; i < lines.length; i++) {
      if (!lines[i].startsWith('#EXT-X-STREAM-INF')) continue;
      for (var j = i + 1; j < lines.length; j++) {
        final next = lines[j];
        if (next.isEmpty || next.startsWith('#')) continue;
        return baseUri.resolve(next);
      }
    }
    return null;
  }

  static Future<List<String>> _fetchAllVttSegments(
    http.Client client,
    Uri playlistUri,
    List<String> segmentLines,
    Map<String, String> headers, {
    required List<String> obfHosts,
  }) async {
    final results = List<String?>.filled(segmentLines.length, null);
    const batchSize = 8;

    for (var start = 0; start < segmentLines.length; start += batchSize) {
      final end = (start + batchSize) > segmentLines.length
          ? segmentLines.length
          : start + batchSize;
      await Future.wait([
        for (var idx = start; idx < end; idx++)
          () async {
            try {
              final segUri = playlistUri.resolve(segmentLines[idx]);
              final fetched = await _fetchSubtitleText(
                client,
                segUri,
                headers,
                obfHosts: obfHosts,
                timeout: const Duration(seconds: 8),
              );
              if (fetched != null &&
                  !StreamManifestUtils.looksLikeHtml(fetched.body)) {
                results[idx] = fetched.body;
              }
            } catch (_) {}
          }(),
      ]);
    }

    return results.whereType<String>().toList();
  }

  static String _stripBom(String input) =>
      input.startsWith('\uFEFF') ? input.substring(1) : input;

  static String _stripVttSegmentHeader(String segment) {
    final normalized = segment.replaceAll('\r\n', '\n').trim();
    if (!normalized.startsWith('WEBVTT')) return normalized;

    final firstBlank = normalized.indexOf('\n\n');
    if (firstBlank != -1) {
      final headerBlock = normalized.substring(0, firstBlank);
      // Only treat the leading block as metadata if it has no cue timing line.
      if (!headerBlock.contains('-->')) {
        return normalized.substring(firstBlank + 2).trim();
      }
    }

    // Fallback: strip only the first WEBVTT / X-TIMESTAMP-MAP lines.
    return normalized
        .replaceFirst(
          RegExp(r'^WEBVTT[^\n]*\n(?:(?:X-TIMESTAMP-MAP|Kind|Language):[^\n]*\n)*\n*'),
          '',
        )
        .trim();
  }
}
