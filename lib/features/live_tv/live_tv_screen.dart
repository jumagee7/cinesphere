import 'dart:async';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/models/live_channel.dart';
import '../../core/services/live_tv_service.dart';
import '../../core/services/device_form.dart';
import '../../core/services/settings_service.dart';
import '../../core/services/sports_score_service.dart';
import '../../core/services/stream_resolver_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../core/theme/screen_metrics.dart';
import '../../shared/widgets/tv_focus.dart';
import '../../shared/widgets/tv_keyboard.dart';
import '../player/video_player_screen.dart';
import 'live_tv_sources_dialog.dart';
import 'live_tv_guide_screen.dart';

/// Live linear TV: pick a channel, it plays. Channels come from M3U
/// playlists (sports + cartoons built in, custom sources addable) with
/// now/next info from each playlist's XMLTV guide when available.
class LiveTvScreen extends StatefulWidget {
  const LiveTvScreen({super.key});

  @override
  State<LiveTvScreen> createState() => _LiveTvScreenState();
}

class _LiveTvScreenState extends State<LiveTvScreen> {
  final _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode(debugLabel: 'Live TV search');
  bool _isEditingSearch = false;
  bool _remoteTextEntry = false;
  bool get _tvKeyboardOpen => _isEditingSearch && _remoteTextEntry;
  final _scores = SportsScoreService();
  String _query = '';
  String? _group;
  String? _quickView;
  SoccerMatch? _matchFilter;
  String? _watchCacheKey;
  final Map<String, List<String>> _watchCache = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      context.read<LiveTvService>().init();
      _scores.fetch();
    });
  }

  Future<void> _refreshAll(LiveTvService svc) async {
    await Future.wait([svc.refresh(), _scores.fetch(force: true)]);
  }

  // ── Match → channel suggestions ──────────────────────────────────────────
  //
  // No API publishes "match X airs on channel Y", so we fuzzy-match team
  // names against each channel's current EPG title. Heuristic by design:
  // broadcasters write titles differently per region, so this is a hint,
  // not a guarantee.

  static const _genericLastWords = {
    'united', 'city', 'town', 'county', 'athletic', 'wanderers', 'rovers',
    'albion', 'forest', 'villa', 'palace',
  };

  /// Well-known nicknames/abbreviations that EPG titles actually use.
  static const _teamAliases = {
    'arsenal': ['arsenal', 'gunners'],
    'chelsea': ['chelsea', 'blues', 'pensioners'],
    'liverpool': ['liverpool', 'reds'],
    'manchester united': ['manchester united', 'man utd', 'man united'],
    'manchester city': ['manchester city', 'man city', 'citizens'],
    'tottenham': ['tottenham', 'spurs', 'hotspur'],
    'newcastle': ['newcastle', 'magpies', 'toon'],
    'wolverhampton': ['wolverhampton', 'wolves'],
    'west ham': ['west ham', 'hammers', 'west ham united'],
    'aston villa': ['aston villa', 'villa'],
    'brighton': ['brighton', 'seagulls'],
    'brentford': ['brentford', 'bees'],
    'everton': ['everton', 'toffees'],
    'fulham': ['fulham', 'cottagers'],
    'crystal palace': ['crystal palace', 'palace', 'eagles'],
    'nottingham forest': ['nottingham forest', 'forest', 'tricky trees'],
    'bournemouth': ['bournemouth', 'cherries'],
    'leeds': ['leeds', 'whites'],
    'leicester': ['leicester', 'foxes'],
    'southampton': ['southampton', 'saints', 'southampton fc'],
    'ipswich': ['ipswich', 'tractor boys'],
  };

  /// Lowercase match keys for a team name: full name, de-suffixed name
  /// ("Arsenal FC" → "arsenal"), distinctive last word, and known aliases.
  static Set<String> _teamKeys(String team) {
    final keys = <String>{};
    var name = team.toLowerCase().trim();
    keys.add(name);
    final alias = _teamAliases[name];
    if (alias != null) keys.addAll(alias);
    // Strip common club suffixes.
    final stripped = name
        .replaceAll(
            RegExp(r'\b(fc|afc|cf|sc|ud|as|ss|ac|cd|ud|rcd|sv|vfl|tsg)\.?\b'),
            '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (stripped.isNotEmpty) {
      keys.add(stripped);
      final last = stripped.split(' ').last;
      if (last.length >= 4 && !_genericLastWords.contains(last)) {
        keys.add(last);
      }
    }
    keys.removeWhere((k) => k.length < 3);
    return keys;
  }

  /// EPG title (now or next) that looks like this fixture, or null.
  String? _fixtureMatchTitle(
      LiveChannel ch, SoccerMatch match, LiveTvService svc) {
    final homeKeys = _teamKeys(match.homeTeam);
    final awayKeys = _teamKeys(match.awayTeam);
    final epg = svc.nowNext(ch);
    // Check what's on now and what's up next — a 3pm kickoff won't be the
    // current programme at noon but will be the next one on the carrier.
    for (final programme in [epg.now, epg.next]) {
      final title = programme?.title;
      if (title == null) continue;
      final t = title.toLowerCase();
      if (homeKeys.any(t.contains) && awayKeys.any(t.contains)) {
        return title;
      }
    }
    return null;
  }

  /// Channel name whose current programme looks like this fixture, or null.
  String? _suggestChannel(SoccerMatch match, LiveTvService svc) {
    String? best;
    for (final ch in svc.channels) {
      final title = _fixtureMatchTitle(ch, match, svc);
      if (title == null) continue;
      best ??= ch.name;
      // Prefer channels whose EPG title also mentions the league.
      final leagueWord = match.leagueName.toLowerCase().split(' ').first;
      if (title.toLowerCase().contains(leagueWord)) return ch.name;
    }
    return best;
  }

  static final _genericNameWords = {
    'tv', 'hd', 'sd', 'uhd', 'the', 'and', 'network', 'net', 'channel',
    'channels', 'plus', 'extra',
  };

  /// Lowercase name tokens minus filler words. "beIN SPORTS" → {bein}.
  static Set<String> _nameKeys(String name) => name
      .toLowerCase()
      .split(RegExp(r'[^a-z0-9]+'))
      .where((t) => t.length >= 3 && !_genericNameWords.contains(t))
      .toSet();

  /// True when the channel's name matches any of the match's ESPN
  /// broadcasters ("beIN SPORTS" → beIN Sports 1/2/…).
  bool _channelMatchesBroadcasters(LiveChannel ch, SoccerMatch match) {
    final cn = ch.name.toLowerCase();
    for (final b in match.broadcasters) {
      final keys = _nameKeys(b);
      if (keys.isNotEmpty && keys.every(cn.contains)) return true;
    }
    return false;
  }

  /// ESPN broadcaster names ("beIN SPORTS", "USA Net") fuzzy-matched to
  /// channels we actually carry — returns our channel names, shortest first.
  /// A broadcaster only counts when every one of its distinctive tokens
  /// appears in the channel name, so "Peacock" (a service, not a channel)
  /// simply yields nothing.
  List<String> _channelsForBroadcasters(
      SoccerMatch match, LiveTvService svc) {
    final found = <String>{};
    for (final ch in svc.channels) {
      if (_channelMatchesBroadcasters(ch, match)) found.add(ch.name);
    }
    final list = found.toList()
      ..sort((a, b) => a.length.compareTo(b.length));
    return list.take(4).toList();
  }

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  void _openTvKeyboard() {
    if (_isEditingSearch) return;
    setState(() => _isEditingSearch = true);
  }

  void _closeTvKeyboard() {
    if (!_isEditingSearch) return;
    setState(() => _isEditingSearch = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocusNode.requestFocus();
    });
  }

  void _setSearchText(String value) {
    _searchController.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
    setState(() => _query = value);
  }

  void _appendSearchCharacter(String value) =>
      _setSearchText(_searchController.text + value);

  void _backspaceSearch() {
    final value = _searchController.text;
    if (value.isEmpty) return;
    _setSearchText(value.substring(0, value.length - 1));
  }

  void _submitTvSearch() {
    setState(() => _isEditingSearch = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocusNode.requestFocus();
    });
  }

  Widget _tvIconButton({
    required String tooltip,
    required Icon icon,
    required VoidCallback? onPressed,
  }) {
    return TvButton(
      onSelect: onPressed,
      enabled: onPressed != null,
      semanticLabel: tooltip,
      child: IconButton(
        tooltip: tooltip,
        icon: icon,
        onPressed: onPressed,
      ),
    );
  }

  List<LiveChannel> _visible(LiveTvService svc) {
    // '' means "all channels" (explicit pick from the overview); null means
    // the overview itself is showing.
    var list = _quickView == 'favorites'
        ? svc.favoriteChannels
        : _quickView == 'recent'
            ? svc.recentChannels
            : svc.channelsForGroup(
                _group == null || _group!.isEmpty ? null : _group);
    if (svc.dataSaver) {
      list = list.where((c) => !LiveTvService.isHighResName(c.name)).toList();
    }
    final mf = _matchFilter;
    if (mf != null) {
      // A channel qualifies if its EPG shows the fixture OR its name matches
      // a broadcaster carrying it. EPG-confirmed channels sort first.
      final scored = <({LiveChannel ch, bool exact})>[];
      for (final c in list) {
        final exact = _fixtureMatchTitle(c, mf, svc) != null;
        if (exact || _channelMatchesBroadcasters(c, mf)) {
          scored.add((ch: c, exact: exact));
        }
      }
      scored.sort((a, b) {
        if (a.exact != b.exact) return a.exact ? -1 : 1;
        return a.ch.name
            .toLowerCase()
            .compareTo(b.ch.name.toLowerCase());
      });
      list = scored.map((m) => m.ch).toList();
    }
    final q = _query.trim().toLowerCase();
    if (q.isNotEmpty) {
      list = list
          .where((c) =>
              c.name.toLowerCase().contains(q) ||
              c.groups.any((g) => g.toLowerCase().contains(q)))
          .toList();
    }
    return list;
  }

  Future<void> _play(LiveChannel channel) async {
    HapticFeedback.selectionClick();
    unawaited(context.read<LiveTvService>().recordRecent(channel));
    // For HLS streams, grab the master playlist once: it yields the audio
    // language list (sports feeds often carry several) and seeds the local
    // proxy so playback starts a round trip sooner.
    List<AudioTrackOption> audioTracks = const [];
    String? masterPlaylist;
    final url = channel.streamUrl;
    final requestHeaders = <String, String>{
      'User-Agent': 'Vyro/1.0',
      ...channel.headers,
    };
    if (LiveTvService.isHlsUrl(url)) {
      try {
        final res = await context
            .read<LiveTvService>()
            .client
            .get(Uri.parse(url), headers: requestHeaders)
            .timeout(const Duration(seconds: 6));
        if (res.statusCode == 200 && res.body.contains('#EXTM3U')) {
          final tracks = StreamManifestUtils.parseMasterTracks(
            res.body,
            url,
          );
          audioTracks = tracks.audioTracks;
          if (res.body.contains('#EXT-X-STREAM-INF') ||
              res.body.contains('#EXT-X-MEDIA')) {
            masterPlaylist = res.body;
          }
        }
      } catch (_) {
        // Playback still works without the prefetch — the player fetches the
        // manifest itself; we just lose the early audio-track list.
      }
    }
    if (!mounted) return;
    final settings = context.read<SettingsService>();
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => VideoPlayerScreen.fromUrl(
          url: url,
          title: context.read<LiveTvService>().nowNext(channel).now == null
              ? channel.name
              : '${channel.name} · ${context.read<LiveTvService>().nowNext(channel).now!.title}',
          headers: requestHeaders,
          audioTracks: audioTracks,
          masterPlaylist: masterPlaylist,
          isLive: true,
          onPlayNext: _adjacentChannelCallback(channel, 1),
          onPlayPrevious: _adjacentChannelCallback(channel, -1),
          theme: CinePlayerTheme(
            autoPlay: settings.autoPlay,
            defaultSpeed: settings.playbackSpeed,
            subtitlesOn: false,
          ),
        ),
      ),
    );
  }

  VoidCallback? _adjacentChannelCallback(LiveChannel current, int direction) {
    final channels = context.read<LiveTvService>().channels;
    final index = channels.indexWhere((item) => item.id == current.id);
    final target = index + direction;
    if (index < 0 || target < 0 || target >= channels.length) return null;
    return () {
      Navigator.of(context).pop();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _play(channels[target]);
      });
    };
  }

  bool get _showOverview =>
      _group == null && _quickView == null && _matchFilter == null && _query.trim().isEmpty;

  void _exitBrowse() {
    setState(() {
      _group = null;
      _quickView = null;
      _matchFilter = null;
      _query = '';
      _searchController.clear();
    });
  }

  /// Tap a fixture → show only channels whose EPG carries that match.
  void _openMatch(SoccerMatch match) {
    HapticFeedback.selectionClick();
    setState(() {
      _matchFilter = match;
      _group = null;
      _query = '';
      _searchController.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<LiveTvService>(
      builder: (context, svc, _) {
        svc.init();
        final groups = svc.groups;
        final visible = _visible(svc);
        _remoteTextEntry = ScreenMetrics.of(context).couch || nativeTvDetected;
        final keyboardOpen = _tvKeyboardOpen;
        return PopScope(
          canPop: !keyboardOpen,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && keyboardOpen) _closeTvKeyboard();
          },
          child: Scaffold(
            backgroundColor: AppColors.background,
            body: SafeArea(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: ExcludeFocusTraversal(
                      excluding: keyboardOpen,
                      child: Column(
                        children: [
                          _buildHeader(svc, visible.length),
                          _buildSearch(),
                          Expanded(
                            child: _showOverview
                                ? _buildOverview(svc, groups)
                                : _buildBody(svc, visible),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (keyboardOpen)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: TvKeyboard(
                        text: _searchController.text,
                        onCharacter: _appendSearchCharacter,
                        onBackspace: _backspaceSearch,
                        onClear: () => _setSearchText(''),
                        onSubmit: _submitTvSearch,
                        onDismiss: _closeTvKeyboard,
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeader(LiveTvService svc, int count) {
    final drilled = !_showOverview;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 16, 12, 4),
      child: Row(
        children: [
          if (drilled)
            _tvIconButton(
              tooltip: 'Back to categories',
              icon: const Icon(Icons.arrow_back_rounded,
                  color: AppColors.onSurfaceVariant),
              onPressed: _exitBrowse,
            )
          else
            const Padding(
              padding: EdgeInsets.only(left: 8),
              child: Icon(Icons.live_tv_rounded,
                  color: AppColors.emerald, size: 26),
            ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _matchFilter != null
                      ? '${_matchFilter!.homeTeam} v ${_matchFilter!.awayTeam}'
                      : _quickView == 'favorites'
                          ? 'Favorite channels'
                          : _quickView == 'recent'
                              ? 'Recently watched'
                              : _group == null
                          ? (_query.trim().isEmpty
                              ? 'Live TV'
                              : 'Search results')
                          : _group!.isEmpty
                              ? 'All channels'
                              : _group!,
                  style: AppTheme.sectionTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  svc.isLoading
                      ? 'Loading channels…'
                      : drilled
                          ? '$count channel${count == 1 ? '' : 's'}'
                          : '${svc.channels.length} channels · pick a category',
                  style: AppTheme.metadata.copyWith(
                    color: AppColors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          _tvIconButton(
            tooltip: svc.dataSaver
                ? 'Data saver on — showing 720p and below'
                : 'Data saver off — all qualities',
            icon: Icon(
              svc.dataSaver
                  ? Icons.data_saver_on_rounded
                  : Icons.data_saver_off_rounded,
              color: svc.dataSaver
                  ? AppColors.emerald
                  : AppColors.onSurfaceVariant,
            ),
            onPressed: () =>
                svc.setDataSaver(!svc.dataSaver),
          ),
          _tvIconButton(
            tooltip: 'TV Guide',
            icon: const Icon(Icons.calendar_view_week_rounded,
                color: AppColors.onSurfaceVariant),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const LiveTvGuideScreen(),
              ),
            ),
          ),
          _tvIconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh_rounded,
                color: AppColors.onSurfaceVariant),
            onPressed: svc.isLoading ? null : () => _refreshAll(svc),
          ),
          _tvIconButton(
            tooltip: 'Manage playlists',
            icon: const Icon(Icons.playlist_add_rounded,
                color: AppColors.onSurfaceVariant),
            onPressed: () => showLiveTvSourcesDialog(context),
          ),
        ],
      ),
    );
  }

  Widget _buildSearch() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
      child: _remoteTextEntry
          ? TvFocusable(
              focusNode: _searchFocusNode,
              semanticLabel: 'Search channels or sports',
              borderRadius: 12,
              onSelect: _openTvKeyboard,
              child: Material(
                color: AppColors.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(12),
                child: InkWell(
                  onTap: _openTvKeyboard,
                  borderRadius: BorderRadius.circular(12),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
                    child: Row(
                      children: [
                        const Icon(Icons.search_rounded,
                            color: AppColors.onSurfaceVariant, size: 20),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            _query.isEmpty ? 'Search channels or sports…' : _query,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTheme.cardTitle.copyWith(
                              fontSize: 15,
                              color: _query.isEmpty
                                  ? AppColors.onSurfaceDisabled
                                  : AppColors.white,
                            ),
                          ),
                        ),
                        if (_query.isNotEmpty)
                          IconButton(
                            tooltip: 'Clear search',
                            onPressed: () => _setSearchText(''),
                            icon: const Icon(Icons.close_rounded, size: 18),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            )
          : TextField(
              controller: _searchController,
              style: AppTheme.cardTitle.copyWith(fontSize: 15),
              decoration: InputDecoration(
                hintText: 'Search channels or sports…',
                hintStyle: AppTheme.metadata
                    .copyWith(color: AppColors.onSurfaceDisabled),
                prefixIcon: const Icon(Icons.search_rounded,
                    color: AppColors.onSurfaceVariant, size: 20),
                filled: true,
                fillColor: AppColors.surfaceContainerHigh,
                isDense: true,
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
              onChanged: (v) => setState(() => _query = v),
            ),
    );
  }

  /// Category landing view: one card per playlist group plus an "All"
  /// entry. Drilling in shows that category's channel grid.
  Widget _buildOverview(LiveTvService svc, List<String> groups) {
    if (svc.channels.isEmpty) {
      if (svc.isLoading) {
        return const Center(
          child: CircularProgressIndicator(color: AppColors.emerald),
        );
      }
      return _emptyState(
        icon: Icons.live_tv_rounded,
        title: 'No channels yet',
        message: svc.error ??
            'Add a playlist or check your connection, then pull to refresh.',
        actionLabel: 'Manage playlists',
        onAction: () => showLiveTvSourcesDialog(context),
      );
    }
    final counts = svc.groupCounts;
    return RefreshIndicator(
      color: AppColors.emerald,
      onRefresh: () => _refreshAll(svc),
      child: Column(
        children: [
          _buildQuickAccess(svc),
          _buildMatchesStrip(svc),
          Expanded(
            child: GridView.builder(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
              gridDelegate:
                  const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: 1.9,
              ),
              itemCount: groups.length + 1,
              itemBuilder: (_, i) {
                if (i == 0) {
                  return _CategoryCard(
                    icon: Icons.grid_view_rounded,
                    label: 'All channels',
                    count: svc.channels.length,
                    onTap: () => setState(() => _group = ''),
                  );
                }
                final g = groups[i - 1];
                return _CategoryCard(
                  icon: _iconForGroup(g),
                  label: g,
                  count: counts[g] ?? 0,
                  onTap: () => setState(() => _group = g),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildQuickAccess(LiveTvService svc) {
    return SizedBox(
      height: 54,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
        children: [
          _QuickAccessChip(
            icon: Icons.calendar_view_week_rounded,
            label: 'TV Guide',
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const LiveTvGuideScreen()),
            ),
          ),
          _QuickAccessChip(
            icon: Icons.favorite_rounded,
            label: 'Favorites',
            count: svc.favoriteChannels.length,
            onTap: () => setState(() { _quickView = 'favorites'; _group = null; }),
          ),
          _QuickAccessChip(
            icon: Icons.history_rounded,
            label: 'Recently watched',
            count: svc.recentChannels.length,
            onTap: () => setState(() { _quickView = 'recent'; _group = null; }),
          ),
        ],
      ),
    );
  }

  List<String> _watchOnForMatch(SoccerMatch match, LiveTvService svc) {
    final key = '${match.homeTeam}|${match.awayTeam}|${match.startTime?.millisecondsSinceEpoch ?? 0}|${match.leagueName}|${match.broadcasters.join(',')}';
    final cached = _watchCache[key];
    if (cached != null) return cached;
    var found = _channelsForBroadcasters(match, svc);
    if (found.isEmpty) {
      final hint = _suggestChannel(match, svc);
      if (hint != null) found = [hint];
    }
    final result = List<String>.unmodifiable(found);
    _watchCache[key] = result;
    return result;
  }

  void _syncWatchCache(LiveTvService svc) {
    final key = '${svc.loadedAt?.millisecondsSinceEpoch ?? 0}:${svc.epgRevision}:${svc.channels.length}';
    if (_watchCacheKey != key) {
      _watchCacheKey = key;
      _watchCache.clear();
    }
  }

  /// Horizontal strip of today's football fixtures — answers "which games
  /// are on" without opening every sports channel's EPG line.
  Widget _buildMatchesStrip(LiveTvService svc) {
    return ListenableBuilder(
      listenable: _scores,
      builder: (context, _) {
        _syncWatchCache(svc);
        final matches = _scores.ordered;
        if (matches.isEmpty) {
          if (_scores.isLoading) {
            return const SizedBox(
              height: 74,
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                      color: AppColors.emerald, strokeWidth: 2),
                ),
              ),
            );
          }
          return const SizedBox.shrink();
        }
        return TvRowGroup(
          child: SizedBox(
            height: 140,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
              itemCount: matches.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (_, i) {
                final match = matches[i];
                // Resolve broadcaster/EPG matching once per fixture and
                // reuse it until the channel list or guide data changes.
                final watchOn = _watchOnForMatch(match, svc);
                return _MatchCard(
                  match: match,
                  watchOn: watchOn,
                  onTap: () => _openMatch(match),
                );
              },
            ),
          ),
        );
      },
    );
  }

  static IconData _iconForGroup(String group) {
    final g = group.toLowerCase();
    if (g.contains('sport')) return Icons.sports_soccer_rounded;
    if (g.contains('kid') || g.contains('cartoon') || g.contains('animation')) {
      return Icons.child_care_rounded;
    }
    if (g.contains('movie') || g.contains('cinema')) {
      return Icons.movie_rounded;
    }
    if (g.contains('news')) return Icons.newspaper_rounded;
    if (g.contains('music')) return Icons.music_note_rounded;
    if (g.contains('docu')) return Icons.travel_explore_rounded;
    if (g.contains('relig')) return Icons.diversity_1_rounded;
    return Icons.live_tv_rounded;
  }

  Widget _buildBody(LiveTvService svc, List<LiveChannel> visible) {
    if (svc.channels.isEmpty) {
      if (svc.isLoading) {
        return const Center(
          child: CircularProgressIndicator(color: AppColors.emerald),
        );
      }
      return _emptyState(
        icon: Icons.live_tv_rounded,
        title: 'No channels yet',
        message: svc.error ??
            'Add a playlist or check your connection, then pull to refresh.',
        actionLabel: 'Manage playlists',
        onAction: () => showLiveTvSourcesDialog(context),
      );
    }
    if (visible.isEmpty) {
      final mf = _matchFilter;
      final isFavorites = _quickView == 'favorites';
      final isRecent = _quickView == 'recent';
      return _emptyState(
        icon: mf != null
            ? Icons.sports_soccer_rounded
            : isFavorites
                ? Icons.favorite_border_rounded
                : isRecent
                    ? Icons.history_rounded
                    : Icons.search_off_rounded,
        title: mf != null
            ? 'Not on your playlists'
            : isFavorites
                ? 'No favorite channels yet'
                : isRecent
                    ? 'Nothing watched yet'
                    : 'No matches',
        message: mf != null
            ? 'No channel in your playlists is showing ${mf.homeTeam} v ${mf.awayTeam} right now. Try the broadcaster named on the match card, or add a playlist.'
            : isFavorites
                ? 'Tap the heart on any channel to keep it here for quick access.'
                : isRecent
                    ? 'Channels you play will appear here automatically.'
                    : 'Try a different search or category.',
      );
    }
    return RefreshIndicator(
      color: AppColors.emerald,
      onRefresh: () => _refreshAll(svc),
      child: ListView.builder(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        itemCount: visible.length,
        itemBuilder: (_, i) => Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _ChannelCard(
            probeHealth: i < 8,
            channel: visible[i],
            epg: svc.nowNext(visible[i]),
            isFavorite: svc.isFavorite(visible[i]),
            onFavorite: () => svc.toggleFavorite(visible[i]),
            onTap: () => _play(visible[i]),
          ),
        ),
      ),
    );
  }

  Widget _emptyState({
    required IconData icon,
    required String title,
    required String message,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 56, color: AppColors.onSurfaceDisabled),
            const SizedBox(height: 16),
            Text(title, style: AppTheme.cardTitle),
            const SizedBox(height: 8),
            Text(
              message,
              textAlign: TextAlign.center,
              style: AppTheme.metadata
                  .copyWith(color: AppColors.onSurfaceVariant),
            ),
            if (actionLabel != null) ...[
              const SizedBox(height: 20),
              TvFocusable(
                onSelect: onAction,
                child: FilledButton.icon(
                  onPressed: onAction,
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.emerald,
                    foregroundColor: AppColors.onPrimary,
                  ),
                  icon: const Icon(Icons.settings_input_antenna_rounded,
                      size: 18),
                  label: Text(actionLabel),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ChannelCard extends StatefulWidget {
  final bool probeHealth;
  final LiveChannel channel;
  final ({EpgProgramme? now, EpgProgramme? next}) epg;
  final bool isFavorite;
  final VoidCallback onFavorite;
  final VoidCallback onTap;

  const _ChannelCard({
    this.probeHealth = false,
    required this.channel,
    required this.epg,
    required this.isFavorite,
    required this.onFavorite,
    required this.onTap,
  });

  @override
  State<_ChannelCard> createState() => _ChannelCardState();
}

class _ChannelCardState extends State<_ChannelCard> {
  @override
  void initState() {
    super.initState();
    // Limit health checks to the first small batch. Scrolling through a
    // large playlist must not enqueue hundreds of background requests.
    if (widget.probeHealth) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          context.read<LiveTvService>().probeChannel(widget.channel);
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final service = context.read<LiveTvService>();
    return ValueListenableBuilder<int>(
      valueListenable: service.healthRevision,
      builder: (context, _, __) =>
          _buildCard(context, service.healthOf(widget.channel)),
    );
  }

  Widget _buildCard(BuildContext context, LiveChannelHealth health) {
    final channel = widget.channel;
    final dead = health == LiveChannelHealth.dead;
    return TvFocusable(
      borderRadius: 14,
      semanticLabel:
          'Play ${channel.name}${dead ? ' (offline)' : ''}',
      onSelect: widget.onTap,
      child: Material(
        color: AppColors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.onTap,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Opacity(
              opacity: dead ? 0.55 : 1,
              child: Row(
                children: [
                  _logo(),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 5, vertical: 1),
                              decoration: BoxDecoration(
                                color: AppColors.error.withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                'LIVE',
                                style: AppTheme.badge.copyWith(
                                  color: AppColors.error,
                                  fontSize: 9,
                                  letterSpacing: 0.5,
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: widget.isFavorite ? 'Remove from favorites' : 'Add to favorites',
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints.tightFor(width: 34, height: 34),
                              padding: EdgeInsets.zero,
                              onPressed: widget.onFavorite,
                              icon: Icon(
                                widget.isFavorite ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                                color: widget.isFavorite ? AppColors.emerald : AppColors.onSurfaceDisabled,
                                size: 19,
                              ),
                            ),
                            if (dead) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 5, vertical: 1),
                                decoration: BoxDecoration(
                                  color: AppColors.error,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  'OFFLINE',
                                  style: AppTheme.badge.copyWith(
                                    color: AppColors.onPrimary,
                                    fontSize: 9,
                                    letterSpacing: 0.5,
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                channel.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppTheme.cardTitle.copyWith(fontSize: 14),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        _epgLine(),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _logo() {
    final url = widget.channel.logoUrl;
    return Container(
      width: 56,
      height: 56,
      decoration: BoxDecoration(
        color: AppColors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      clipBehavior: Clip.antiAlias,
      child: url == null
          ? const Icon(Icons.live_tv_rounded,
              color: AppColors.onSurfaceDisabled, size: 26)
          : CachedNetworkImage(
              imageUrl: url,
              fit: BoxFit.contain,
              placeholder: (_, __) => const SizedBox.shrink(),
              errorWidget: (_, __, ___) => const Icon(
                  Icons.live_tv_rounded,
                  color: AppColors.onSurfaceDisabled,
                  size: 26),
            ),
    );
  }

  Widget _epgLine() {
    final channel = widget.channel;
    final epg = widget.epg;
    final now = epg.now;
    if (now == null) {
      return Text(
        channel.groups.isEmpty ? channel.sourceName : channel.groups.first,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: AppTheme.metadata.copyWith(
          color: AppColors.onSurfaceDisabled,
          fontSize: 11,
        ),
      );
    }
    final next = epg.next;
    final buffer = StringBuffer(now.title);
    if (next != null) {
      buffer.write('  ·  Next: ${next.title}');
    }
    return Text(
      buffer.toString(),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: AppTheme.metadata.copyWith(
        color: AppColors.onSurfaceVariant,
        fontSize: 11,
      ),
    );
  }
}

class _QuickAccessChip extends StatelessWidget {
  const _QuickAccessChip({
    required this.icon,
    required this.label,
    required this.onTap,
    this.count,
  });

  final IconData icon;
  final String label;
  final int? count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: TvFocusable(
        borderRadius: 999,
        onSelect: onTap,
        child: Material(
          color: AppColors.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(999),
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(999),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 17, color: AppColors.emerald),
                  const SizedBox(width: 7),
                  Text(label, style: AppTheme.badge.copyWith(fontSize: 12)),
                  if (count != null) ...[
                    const SizedBox(width: 6),
                    Text('$count', style: AppTheme.metadata.copyWith(
                      color: AppColors.onSurfaceVariant, fontSize: 11,
                    )),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CategoryCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final int count;
  final VoidCallback onTap;

  const _CategoryCard({
    required this.icon,
    required this.label,
    required this.count,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return TvFocusable(
      borderRadius: 14,
      semanticLabel: '$label, $count channels',
      onSelect: onTap,
      child: Material(
        color: AppColors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: AppColors.emerald.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(icon, color: AppColors.emerald, size: 24),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTheme.cardTitle.copyWith(fontSize: 15),
                      ),
                      Text(
                        '$count channel${count == 1 ? '' : 's'}',
                        style: AppTheme.metadata.copyWith(
                          color: AppColors.onSurfaceVariant,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                const Icon(Icons.chevron_right_rounded,
                    color: AppColors.onSurfaceDisabled),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MatchCard extends StatelessWidget {
  final SoccerMatch match;

  /// Channels from our playlists that carry this fixture — resolved from
  /// ESPN broadcaster names first, then EPG title matching.
  final List<String> watchOn;
  final VoidCallback? onTap;

  const _MatchCard({
    required this.match,
    required this.watchOn,
    this.onTap,
  });

  /// "On beIN Sports 1 · NBC" — our channel names when we carry the game;
  /// otherwise the official broadcaster names as a fallback hint.
  String? get _whereText {
    if (watchOn.isNotEmpty) return 'On ${watchOn.join(' · ')}';
    if (match.broadcasters.isNotEmpty) {
      return 'On ${match.broadcasters.join(' / ')}';
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final live = match.isLive;
    final canTap = onTap != null;
    
    final card = Container(
      width: 220,
      height: 124,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: live
            ? AppColors.emerald.withValues(alpha: 0.08)
            : AppColors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: live ? AppColors.emerald.withValues(alpha: 0.4) : AppColors.outlineVariant,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  match.leagueName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTheme.metadata.copyWith(
                    color: AppColors.onSurfaceVariant,
                    fontSize: 11,
                    letterSpacing: 0.4,
                  ),
                ),
              ),
              if (live)
                Text(
                  match.detail.isEmpty ? 'LIVE' : match.detail,
                  style: AppTheme.badge.copyWith(
                    color: AppColors.emerald,
                    fontSize: 11,
                  ),
                )
              else
                Text(
                  match.isFinished
                      ? 'FT'
                      : _kickoffLabel(match.startTime),
                  style: AppTheme.metadata.copyWith(
                    color: AppColors.onSurfaceDisabled,
                    fontSize: 11,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
              children: [
                Expanded(
                  child: Text(
                    match.homeTeam,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: AppTheme.cardTitle.copyWith(fontSize: 13),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Text(
                    match.homeScore == null
                        ? 'vs'
                        : '${match.homeScore} - ${match.awayScore}',
                    style: AppTheme.badge.copyWith(
                      color: live ? AppColors.emerald : AppColors.onSurface,
                      fontSize: 12,
                    ),
                  ),
                ),
                Expanded(
                  child: Text(
                    match.awayTeam,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTheme.cardTitle.copyWith(fontSize: 13),
                  ),
                ),
              ],
          ),
          if (_whereText != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                children: [
                  const Icon(Icons.live_tv_rounded,
                      size: 11, color: AppColors.emerald),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      _whereText!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTheme.metadata.copyWith(
                        color: AppColors.emerald,
                        fontSize: 11,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );

    if (!canTap) return card;

    return TvFocusable(
      borderRadius: 12,
      scale: 1.03,
      semanticLabel:
          'Channels for ${match.homeTeam} vs ${match.awayTeam}',
      onSelect: onTap,
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          splashColor: AppColors.emerald.withValues(alpha: 0.2),
          highlightColor: AppColors.emerald.withValues(alpha: 0.1),
          child: card,
        ),
      ),
    );
  }

  static String _kickoffLabel(DateTime? t) {
    if (t == null) return "";
    final local = t.toLocal();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final matchDay = DateTime(local.year, local.month, local.day);
    final diff = matchDay.difference(today).inDays;

    final hh = local.hour.toString().padLeft(2, "0");
    final mm = local.minute.toString().padLeft(2, "0");
    final time = "$hh:$mm";

    if (diff == 0) return "Today $time";
    if (diff == 1) return "Tomorrow $time";
    final day = local.day.toString();
    final month = ["", "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][local.month];
    return "$day $month $time";
  }
}

