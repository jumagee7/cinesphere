import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/live_channel.dart';

/// Result of the lazy stream-health probe shown on channel cards.
enum LiveChannelHealth { unknown, checking, alive, dead }

/// Fetches, parses and serves live TV channels from M3U playlists plus
/// now/next EPG data from each playlist's XMLTV guide.
///
/// Sources are persisted in SharedPreferences; built-in free/legal playlists
/// (iptv-org + Doubo) are seeded on first run and can be disabled but not
/// deleted. Custom M3U URLs can be added and removed freely.
class LiveTvService extends ChangeNotifier {
  LiveTvService({http.Client? client}) : _client = client ?? http.Client();

  static const _sourcesKey = 'live_tv_sources_v1';
  static const _dataSaverKey = 'live_tv_data_saver';
  static const _favoritesKey = 'live_tv_favorites_v1';
  static const _recentKey = 'live_tv_recent_v1';

  /// Channel names embed their quality ("Foo (1080p)", "Bar 4K"). Entries
  /// explicitly tagged 1080p/2160p/4K are the ones most likely to stutter on
  /// TV boxes, since these restreams are usually single-bitrate with no
  /// adaptive fallback.
  static final _highResPattern =
      RegExp(r'(1080p|2160p|4k)', caseSensitive: false);

  static bool isHighResName(String name) => _highResPattern.hasMatch(name);

  /// Built-in free/legal playlists. `isBuiltIn` sources can be disabled but
  /// never deleted, so a user can't accidentally lose them.
  static const List<LiveSource> defaultSources = [
    LiveSource(
      id: 'sports',
      name: 'Sports',
      m3uUrl: 'https://iptv-org.github.io/iptv/categories/sports.m3u',
      isBuiltIn: true,
    ),
    LiveSource(
      id: 'cartoons',
      name: 'Cartoons',
      m3uUrl: 'https://iptv-org.github.io/iptv/categories/kids.m3u',
      isBuiltIn: true,
    ),
    LiveSource(
      id: 'doubo_sports',
      name: 'Doubo Sports',
      m3uUrl:
          'https://cdn.jsdelivr.net/gh/streamline-iptv/iptv-playlists@dist/categories/sports.m3u',
      isBuiltIn: true,
    ),
    LiveSource(
      id: 'doubo_kids',
      name: 'Doubo Cartoons',
      m3uUrl:
          'https://cdn.jsdelivr.net/gh/streamline-iptv/iptv-playlists@dist/categories/kids.m3u',
      isBuiltIn: true,
    ),
    LiveSource(
      id: 'iptvorg_all',
      name: 'iptv-org All',
      m3uUrl: 'https://iptv-org.github.io/iptv/index.m3u',
      isBuiltIn: true,
    ),
  ];

  final http.Client _client;

  /// Health probes update independently from channel/EPG data. Keeping this
  /// notifier separate prevents probe completions from rebuilding the whole
  /// Live TV route and its expensive match/category sections.
  final ValueNotifier<int> healthRevision = ValueNotifier<int>(0);

  /// Exposed so the UI can prefetch manifests (e.g. audio track discovery).
  http.Client get client => _client;

  List<LiveSource> _sources = [];
  List<LiveChannel> _channels = [];
  bool _initialized = false;
  bool _loading = false;
  bool _refreshAgain = false;
  String? _error;
  DateTime? _loadedAt;

  /// guideUrl -> tvgId -> programmes overlapping the fetch window.
  final Map<String, Map<String, List<EpgProgramme>>> _epgByGuide = {};
  final Set<String> _epgRequested = {};
  bool _epgLoading = false;
  int _epgRevision = 0;
  int get epgRevision => _epgRevision;

  /// sourceId -> xmltv guide URL declared by its `#EXTM3U` header.
  final Map<String, String> _guideUrls = {};

  bool _dataSaver = false;
  final Set<String> _favoriteIds = {};
  final List<String> _recentIds = [];
  static const _maxRecentChannels = 30;

  /// When on, channels explicitly tagged 1080p/4K are hidden — they are the
  /// most common cause of mid-stream buffering on TV hardware.
  bool get dataSaver => _dataSaver;
  bool isFavorite(LiveChannel channel) => _favoriteIds.contains(channel.id);
  List<LiveChannel> get favoriteChannels => _channels
      .where((channel) => _favoriteIds.contains(channel.id)).toList();
  List<LiveChannel> get recentChannels => _recentIds
      .map((id) => _channels.where((channel) => channel.id == id).firstOrNull)
      .whereType<LiveChannel>().toList();

  List<LiveSource> get sources => List.unmodifiable(_sources);
  List<LiveChannel> get channels => List.unmodifiable(_channels);
  bool get isLoading => _loading;
  bool get epgLoading => _epgLoading;
  String? get error => _error;
  DateTime? get loadedAt => _loadedAt;

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_sourcesKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw) as List<dynamic>;
        _sources = decoded
            .map((e) => LiveSource.fromJson(e as Map<String, dynamic>))
            .toList();
      }
    } catch (_) {}
    try {
      final prefs = await SharedPreferences.getInstance();
      _dataSaver = prefs.getBool(_dataSaverKey) ?? false;
      _favoriteIds
        ..clear()
        ..addAll(prefs.getStringList(_favoritesKey) ?? const []);
      _recentIds
        ..clear()
        ..addAll(prefs.getStringList(_recentKey) ?? const []);
    } catch (_) {}
    // Re-seed any built-in source the user somehow lost (e.g. older schema).
    for (final def in defaultSources) {
      if (!_sources.any((s) => s.id == def.id)) {
        _sources.add(def);
      }
    }
    if (_sources.isEmpty) _sources = List.of(defaultSources);
    unawaited(refresh());
  }

  // ── Source management ────────────────────────────────────────────────────

  Future<void> _persistSources() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _sourcesKey,
        jsonEncode(_sources.map((s) => s.toJson()).toList()),
      );
    } catch (_) {}
  }

  Future<void> addSource(String name, String m3uUrl) async {
    final url = m3uUrl.trim();
    if (url.isEmpty ||
        !_sources.every((s) => s.m3uUrl != url)) {
      return;
    }
    _sources.add(LiveSource(
      id: 'custom_${DateTime.now().millisecondsSinceEpoch}',
      name: name.trim().isEmpty ? Uri.tryParse(url)?.host ?? 'Playlist' : name.trim(),
      m3uUrl: url,
    ));
    await _persistSources();
    notifyListeners();
    await refresh();
  }

  Future<void> removeSource(String id) async {
    final src = _sources.where((s) => s.id == id).firstOrNull;
    if (src == null || src.isBuiltIn) return;
    _sources.removeWhere((s) => s.id == id);
    _channels.removeWhere((c) => c.sourceId == id);
    _guideUrls.remove(id);
    await _persistSources();
    notifyListeners();
  }

  Future<void> setSourceEnabled(String id, bool enabled) async {
    final i = _sources.indexWhere((s) => s.id == id);
    if (i < 0) return;
    _sources[i] = LiveSource(
      id: _sources[i].id,
      name: _sources[i].name,
      m3uUrl: _sources[i].m3uUrl,
      enabled: enabled,
      isBuiltIn: _sources[i].isBuiltIn,
    );
    await _persistSources();
    notifyListeners();
    await refresh();
  }

  // ── Channel loading ──────────────────────────────────────────────────────

  Future<void> refresh() async {
    if (_loading) {
      _refreshAgain = true;
      return;
    }
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final enabled = _sources.where((s) => s.enabled).toList();
      final results = await Future.wait(
        enabled.map((s) => _fetchSource(s)),
        eagerError: false,
      );
      final merged = <String, LiveChannel>{};
      final guideUrls = <String, String>{};
      final errors = <String>[];
      for (var i = 0; i < enabled.length; i++) {
        final src = enabled[i];
        final res = results[i];
        if (res.error != null) {
          errors.add('${src.name}: ${res.error}');
          continue;
        }
        if (res.guideUrl != null) guideUrls[src.id] = res.guideUrl!;
        for (final ch in res.channels) {
          // Dedupe across sources by stream URL — the same channel offered by
          // two playlists only needs to appear once.
          merged.putIfAbsent(ch.streamUrl, () => ch);
        }
      }
      _channels = merged.values.toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      // Stream endpoints churn constantly — drop stale probe results so
      // cards re-check against the fresh playlist.
      _health.clear();
      _deadSince.clear();
      _probeQueue.clear();
      _guideUrls
        ..clear()
        ..addAll(guideUrls);
      _loadedAt = DateTime.now();
      _error = errors.isEmpty ? null : errors.join('\n');
      unawaited(_loadEpg());
    } catch (e) {
      _error = 'Failed to load channels: $e';
    } finally {
      _loading = false;
      notifyListeners();
      if (_refreshAgain) {
        _refreshAgain = false;
        unawaited(refresh());
      }
    }
  }

  Future<({List<LiveChannel> channels, String? guideUrl, String? error})>
      _fetchSource(LiveSource source) async {
    try {
      final res = await _client.get(
        Uri.parse(source.m3uUrl),
        headers: {'User-Agent': 'Vyro/1.0'},
      ).timeout(const Duration(seconds: 30));
      if (res.statusCode != 200) {
        return (
          channels: const <LiveChannel>[],
          guideUrl: null,
          error: 'HTTP ${res.statusCode}'
        );
      }
      final parsed = parseM3u(res.body, source);
      return (channels: parsed.channels, guideUrl: parsed.guideUrl, error: null);
    } catch (e) {
      return (channels: const <LiveChannel>[], guideUrl: null, error: '$e');
    }
  }

  /// Parses an M3U/M3U8 playlist body into channels. Static and pure so it
  /// can be unit-tested without HTTP.
  static ({List<LiveChannel> channels, String? guideUrl}) parseM3u(
    String body,
    LiveSource source,
  ) {
    String? guideUrl;
    final channels = <LiveChannel>[];
    final lines = body.split('\n');
    String? pendingName;
    String? pendingTvgId;
    String? pendingLogo;
    List<String> pendingGroups = const [];
    final pendingHeaders = <String, String>{};

    void flush() {
      // The URL is the line after EXTINF; handled in the loop below — this
      // helper only resets per-entry state.
      pendingName = null;
      pendingTvgId = null;
      pendingLogo = null;
      pendingGroups = const [];
      pendingHeaders.clear();
    }

    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXTM3U')) {
        guideUrl ??= _firstAttr(line, 'x-tvg-url') ?? _firstAttr(line, 'url-tvg');
        continue;
      }
      if (line.startsWith('#EXTINF')) {
        flush();
        final attrs = _parseAttrs(line);
        pendingTvgId = attrs['tvg-id'] ?? '';
        pendingLogo = attrs['tvg-logo'];
        final gt = attrs['group-title'] ?? '';
        pendingGroups = gt
            .split(';')
            .map((g) => g.trim())
            .where((g) => g.isNotEmpty)
            .toList();
        // Display name is everything after the last comma.
        final comma = line.lastIndexOf(',');
        pendingName = comma >= 0 ? line.substring(comma + 1).trim() : '';
        if (pendingName!.isEmpty) pendingName = null;
        continue;
      }
      if (line.startsWith('#EXTVLCOPT:')) {
        _readPlaylistOption(line.substring('#EXTVLCOPT:'.length), pendingHeaders);
        continue;
      }
      if (line.startsWith('#KODIPROP:')) {
        final option = line.substring('#KODIPROP:'.length);
        final split = option.indexOf('=');
        if (split >= 0 &&
            option.substring(0, split).toLowerCase().contains('stream_headers')) {
          for (final header in option.substring(split + 1).split('|')) {
            _readPlaylistOption(header, pendingHeaders);
          }
        }
        continue;
      }
      if (line.startsWith('#')) continue;
      // Non-# line: stream URL for the pending EXTINF entry.
      if (pendingName != null) {
        final url = line;
        final id = '${source.id}|$url';
        channels.add(LiveChannel(
          id: id,
          name: pendingName!,
          logoUrl: (pendingLogo == null || pendingLogo!.isEmpty)
              ? null
              : pendingLogo,
          streamUrl: url,
          tvgId: pendingTvgId ?? '',
          groups: pendingGroups,
          sourceId: source.id,
          sourceName: source.name,
          headers: Map.unmodifiable(pendingHeaders),
        ));
      }
      flush();
    }
    return (channels: channels, guideUrl: guideUrl);
  }

  static void _readPlaylistOption(String raw, Map<String, String> headers) {
    final split = raw.indexOf('=');
    if (split <= 0) return;
    final key = raw.substring(0, split).trim().toLowerCase();
    final value = raw.substring(split + 1).trim();
    if (value.isEmpty) return;
    switch (key) {
      case 'http-user-agent':
      case 'user-agent':
        headers['User-Agent'] = value;
        break;
      case 'http-referrer':
      case 'http-referer':
      case 'referer':
      case 'referrer':
        headers['Referer'] = value;
        break;
      case 'http-cookie':
      case 'cookie':
        headers['Cookie'] = value;
        break;
    }
  }

  @visibleForTesting
  static bool isHlsUrl(String url, {String? contentType}) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
    final type = (contentType ?? '').toLowerCase();
    return path.endsWith('.m3u8') ||
        type.contains('mpegurl') ||
        type.contains('vnd.apple.mpegurl');
  }

  static Map<String, String> _parseAttrs(String line) {
    final map = <String, String>{};
    final re = RegExp(r'''([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s,]+))''');
    for (final m in re.allMatches(line)) {
      map[m.group(1)!] = m.group(2) ?? m.group(3) ?? m.group(4) ?? '';
    }
    return map;
  }

  static String? _firstAttr(String line, String key) =>
      _parseAttrs(line)[key];

  // ── Filtering helpers ────────────────────────────────────────────────────

  /// Channel count per group title, sorted by count descending.
  Map<String, int> get groupCounts {
    final counts = <String, int>{};
    for (final ch in _channels) {
      for (final g in ch.groups) {
        counts[g] = (counts[g] ?? 0) + 1;
      }
    }
    final sorted = Map.fromEntries(
      counts.entries.toList()
        ..sort((a, b) {
          final c = b.value.compareTo(a.value);
          return c != 0 ? c : a.key.compareTo(b.key);
        }),
    );
    return sorted;
  }

  /// All distinct group titles across loaded channels, sorted with the
  /// biggest categories first.
  List<String> get groups => groupCounts.keys.toList();

  List<LiveChannel> channelsForGroup(String? group) {
    if (group == null) return _channels;
    return _channels.where((c) => c.groups.contains(group)).toList();
  }

  List<LiveChannel> search(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return _channels;
    return _channels
        .where((c) =>
            c.name.toLowerCase().contains(q) ||
            c.groups.any((g) => g.toLowerCase().contains(q)))
        .toList();
  }

  // ── EPG ──────────────────────────────────────────────────────────────────

  /// Kick off guide fetches for every source that declared one. Safe to call
  /// repeatedly — already-requested guides are skipped.
  Future<void> _loadEpg() async {
    if (_epgLoading) return;
    final wanted = _channels.map((c) => c.tvgId).where((id) => id.isNotEmpty).toSet();
    if (wanted.isEmpty) return;
    final todo = _guideUrls.values
        .toSet()
        .where((u) => !_epgRequested.contains(u) && !_epgByGuide.containsKey(u));
    if (todo.isEmpty) return;
    _epgLoading = true;
    notifyListeners();
    try {
      await Future.wait(todo.map((u) async {
        final programmes = await _fetchGuide(u, wanted);
        if (programmes != null) {
          _epgByGuide[u] = programmes;
          _epgRequested.add(u);
        }
      }));
    } finally {
      _epgLoading = false;
      _epgRevision++;
      notifyListeners();
    }
  }

  /// Public trigger so the UI can retry EPG after channels load.
  Future<void> ensureEpg() => _loadEpg();

  /// Toggle a channel in the user's persistent Live TV favorites.
  Future<void> toggleFavorite(LiveChannel channel) async {
    if (!_favoriteIds.add(channel.id)) _favoriteIds.remove(channel.id);
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_favoritesKey, _favoriteIds.toList());
    } catch (_) {}
  }

  /// Record a channel when playback is requested; newest channels appear first.
  Future<void> recordRecent(LiveChannel channel) async {
    _recentIds.remove(channel.id);
    _recentIds.insert(0, channel.id);
    if (_recentIds.length > _maxRecentChannels) {
      _recentIds.removeRange(_maxRecentChannels, _recentIds.length);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_recentKey, _recentIds);
    } catch (_) {}
    notifyListeners();
  }

  /// Programmes in chronological order for a channel, including future slots.
  List<EpgProgramme> programmesFor(LiveChannel channel) {
    final programmes = _epgByGuide.values
        .map((guide) => guide[channel.tvgId])
        .firstWhere((list) => list != null && list.isNotEmpty, orElse: () => null);
    return programmes == null ? const [] : List.unmodifiable(programmes);
  }

  Future<void> setDataSaver(bool value) async {
    if (_dataSaver == value) return;
    _dataSaver = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_dataSaverKey, value);
    } catch (_) {}
  }

  Future<Map<String, List<EpgProgramme>>?> _fetchGuide(
    String guideUrl,
    Set<String> wantedChannels,
  ) async {
    try {
      final res = await _client
          .get(Uri.parse(guideUrl), headers: {'User-Agent': 'Vyro/1.0'})
          .timeout(const Duration(seconds: 60));
      if (res.statusCode != 200) return null;
      var bytes = res.bodyBytes;
      // .xml.gz guides are served as a gzip *file*, not Content-Encoding.
      if (bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
        bytes = Uint8List.fromList(gzip.decode(bytes));
      }
      final xml = utf8.decode(bytes, allowMalformed: true);
      // Parsing tens of MB of XMLTV on the UI isolate would jank; run it on a
      // worker and only bring back the filtered programme map.
      return await Isolate.run(
        () => _parseXmltvIsolate(xml, wantedChannels),
      );
    } catch (_) {
      return null;
    }
  }

  /// Top-level (isolate-safe) XMLTV parser. Keeps only programmes for
  /// [wantedChannels] overlapping [now-2h, now+48h].
  static Map<String, List<EpgProgramme>> _parseXmltvIsolate(
    String xml,
    Set<String> wantedChannels,
  ) {
    final now = DateTime.now().toUtc();
    final windowStart = now.subtract(const Duration(hours: 2));
    final windowEnd = now.add(const Duration(hours: 48));
    final result = <String, List<EpgProgramme>>{};

    // XMLTV guides are machine-generated with one <programme> per line, but
    // accumulate until </programme> anyway so pretty-printed guides work too.
    final progRe = RegExp(r'<programme\b[^>]*>');
    final chanRe = RegExp(r'channel="([^"]+)"');
    final startRe = RegExp(r'start="([^"]+)"');
    final stopRe = RegExp(r'stop="([^"]+)"');
    final titleRe = RegExp(r'<title[^>]*>(.*?)</title>', dotAll: true);
    final descRe = RegExp(r'<desc[^>]*>(.*?)</desc>', dotAll: true);

    var pos = 0;
    while (true) {
      final m = progRe.allMatches(xml, pos).firstOrNull;
      if (m == null) break;
      final tag = m.group(0)!;
      final chan = chanRe.firstMatch(tag)?.group(1);
      pos = m.end;
      // Skip channels we don't carry — cheap string test before scanning the
      // element body.
      if (chan == null || !wantedChannels.contains(chan)) {
        final close = xml.indexOf('</programme>', pos);
        pos = close < 0 ? xml.length : close + 12;
        continue;
      }
      final close = xml.indexOf('</programme>', pos);
      if (close < 0) break;
      final body = xml.substring(pos, close);
      pos = close + 12;

      final start = parseXmltvTime(startRe.firstMatch(tag)?.group(1));
      final stop = parseXmltvTime(stopRe.firstMatch(tag)?.group(1));
      if (start == null || stop == null) continue;
      if (stop.isBefore(windowStart) || start.isAfter(windowEnd)) continue;

      final title = _xmlText(titleRe.firstMatch(body)?.group(1));
      if (title.isEmpty) continue;
      final desc = _xmlText(descRe.firstMatch(body)?.group(1));
      (result[chan] ??= []).add(EpgProgramme(
        start: start,
        stop: stop,
        title: title,
        description: desc.isEmpty ? null : desc,
      ));
    }

    for (final list in result.values) {
      list.sort((a, b) => a.start.compareTo(b.start));
    }
    return result;
  }

  /// `20240101 200000 +0300` → UTC DateTime. Exposed for tests.
  @visibleForTesting
  static DateTime? parseXmltvTime(String? raw) {
    if (raw == null) return null;
    // XMLTV writes `YYYYMMDD HHMMSS +ZZZZ` — the date/time separator is
    // usually a space but some guides omit it.
    final m = RegExp(r'(\d{8})\s*(\d{6})\s*([+-])(\d{2})(\d{2})')
        .firstMatch(raw.trim());
    if (m == null) return null;
    final digits = m.group(1)! + m.group(2)!;
    final base = DateTime.utc(
      int.parse(digits.substring(0, 4)),
      int.parse(digits.substring(4, 6)),
      int.parse(digits.substring(6, 8)),
      int.parse(digits.substring(8, 10)),
      int.parse(digits.substring(10, 12)),
      int.parse(digits.substring(12, 14)),
    );
    var offsetMin = int.parse(m.group(4)!) * 60 + int.parse(m.group(5)!);
    if (m.group(3) == '-') offsetMin = -offsetMin;
    return base.subtract(Duration(minutes: offsetMin));
  }

  static String _xmlText(String? raw) {
    if (raw == null) return '';
    return raw
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&#39;', "'")
        .replaceAll('&amp;', '&')
        .trim();
  }

  /// Now/next EPG for a channel, or nulls when the guide has no data.
  ({EpgProgramme? now, EpgProgramme? next}) nowNext(LiveChannel channel) {
    final programmes = _epgByGuide.values
        .map((m) => m[channel.tvgId])
        .firstWhere((l) => l != null && l.isNotEmpty, orElse: () => null);
    if (programmes == null) return (now: null, next: null);
    final now = DateTime.now().toUtc();
    EpgProgramme? current;
    EpgProgramme? following;
    for (final p in programmes) {
      if (!p.start.isAfter(now) && p.stop.isAfter(now)) {
        current = p;
      } else if (p.start.isAfter(now)) {
        following ??= p;
        if (current != null) break;
      }
    }
    return (now: current, next: following);
  }

  // ── Stream health probing ────────────────────────────────────────────────

  /// Channel cards call [probeChannel] as they scroll into view. A probe is
  /// a short GET that only reads the first few KB — dead restream endpoints
  /// fail fast so the card can show an OFFLINE badge instead of letting the
  /// user tap into a long spinner. Results are session-scoped; dead entries
  /// are re-tried after 10 minutes since restreams come and go.
  static const _maxConcurrentProbes = 1;
  static const _probeQueueLimit = 8;
  static const _deadRetestAfter = Duration(minutes: 10);

  final Map<String, LiveChannelHealth> _health = {};
  final Map<String, DateTime> _deadSince = {};
  final List<String> _probeQueue = [];
  int _activeProbes = 0;
  Timer? _healthNotifyTimer;
  bool _healthDirty = false;

  LiveChannelHealth healthOf(LiveChannel ch) =>
      _health[ch.streamUrl] ?? LiveChannelHealth.unknown;

  void probeChannel(LiveChannel ch) {
    final url = ch.streamUrl;
    if (url.isEmpty) return;
    final h = _health[url];
    if (h == LiveChannelHealth.checking ||
        h == LiveChannelHealth.alive ||
        _probeQueue.contains(url)) {
      return;
    }
    if (h == LiveChannelHealth.dead) {
      final at = _deadSince[url];
      if (at != null &&
          DateTime.now().difference(at) < _deadRetestAfter) {
        return;
      }
    }
    if (_probeQueue.length >= _probeQueueLimit) return;
    _probeQueue.add(url);
    _drainProbes();
  }

  void _drainProbes() {
    while (_activeProbes < _maxConcurrentProbes &&
        _probeQueue.isNotEmpty) {
      final url = _probeQueue.removeAt(0);
      _health[url] = LiveChannelHealth.checking;
      _activeProbes++;
      unawaited(_probe(url).whenComplete(() {
        _activeProbes--;
        _drainProbes();
      }));
    }
    _markHealthDirty();
  }

  /// Probe results arrive in bursts — batch notifications so a scrolling
  /// list doesn't rebuild on every completion.
  void _markHealthDirty() {
    _healthDirty = true;
    _healthNotifyTimer ??= Timer(const Duration(milliseconds: 500), () {
      _healthNotifyTimer = null;
      if (_healthDirty) {
        _healthDirty = false;
        healthRevision.value++;
      }
    });
  }

  Future<void> _probe(String url) async {
    var alive = false;
    try {
      final channel = _channels.where((c) => c.streamUrl == url).firstOrNull;
      final req = http.Request('GET', Uri.parse(url))
        ..headers.addAll(channel?.headers ?? const {'User-Agent': 'Vyro/1.0'});
      req.headers.putIfAbsent('User-Agent', () => 'Vyro/1.0');
      final res = await _client.send(req).timeout(const Duration(seconds: 7));
      if (res.statusCode >= 200 && res.statusCode < 400) {
        final isManifest = isHlsUrl(url, contentType: res.headers['content-type']);
        // Read only the first few KB: enough to confirm bytes flow and, for
        // manifests, that the body is really an HLS playlist (#EXTM3U) rather
        // than an HTML error page.
        final iter = StreamIterator<List<int>>(res.stream);
        final buf = BytesBuilder(copy: false);
        var total = 0;
        final deadline = DateTime.now().add(const Duration(seconds: 4));
        try {
          while (total < 8192 && DateTime.now().isBefore(deadline)) {
            final remaining = deadline.difference(DateTime.now());
            if (remaining <= Duration.zero) break;
            if (!await iter.moveNext().timeout(remaining)) break;
            buf.add(iter.current);
            total += iter.current.length;
          }
        } catch (_) {}
        try {
          await iter.cancel();
        } catch (_) {}
        if (total > 0) {
          final head =
              utf8.decode(buf.takeBytes(), allowMalformed: true);
          alive = isManifest ? head.contains('#EXTM3U') : true;
        }
      }
    } catch (_) {}
    _health[url] = alive ? LiveChannelHealth.alive : LiveChannelHealth.dead;
    if (!alive) _deadSince[url] = DateTime.now();
    _markHealthDirty();
  }

  @override
  void dispose() {
    _healthNotifyTimer?.cancel();
    healthRevision.dispose();
    super.dispose();
  }
}
