import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:flutter_chrome_cast/flutter_chrome_cast.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:provider/provider.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../core/theme/screen_metrics.dart';
import '../../core/services/media_orchestrator_service.dart';
import '../../core/services/cast_bridge_service.dart';
import '../../core/services/notification_service.dart';
import '../../core/services/settings_service.dart';
import '../../core/services/library_service.dart';
import '../../core/services/profile_service.dart';
import '../../core/services/auth_service.dart';
import '../../core/services/device_form.dart';
import '../../core/models/movie.dart';
import '../../core/models/profile.dart';
import '../../core/providers/movie_provider.dart' show MovieProvider, LoadState;
import '../../shared/widgets/app_widgets.dart';
import '../../shared/widgets/cine_artwork.dart';
import '../../shared/widgets/profile_widgets.dart';
import '../../shared/widgets/tv_focus.dart';
import '../../shared/widgets/vyro_logo.dart';
import 'widgets/media_cards.dart';
import '../detail/movie_detail_screen.dart';
import '../player/play_launcher.dart';
import '../explore/explore_screen.dart';
import '../notifications/notifications_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, this.onRequestHomeNavFocus});

  final VoidCallback? onRequestHomeNavFocus;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final PageController _heroController = PageController();
  final Map<int, FocusNode> _heroWatchFocusNodes = {};
  Timer? _heroAutoScrollTimer;
  bool _traktSyncing = false;
  bool _heroNavigating = false;
  bool _heroReturningToFilters = false;
  int _heroPageIndex = 0;
  final FocusNode _firstFilterFocusNode =
      FocusNode(debugLabel: 'Home first sticky filter');
  final FocusNode _castFocusNode = FocusNode(debugLabel: 'Home Cast action');
  String? _kidsFeedProfileKey;

  /// Subtree handle for the hero carousel: its `hasFocus` is true whenever a
  /// remote is parked on anything inside, which is what stops auto-rotation.
  final FocusNode _heroFocusNode = FocusNode(
    // The node itself never takes focus; the cards inside it do.
    canRequestFocus: false,
    skipTraversal: true,
  );

  String _activeFilter = 'All';
  final List<String> _filters = [
    'All',
    'Movies',
    'TV Shows',
    'Action',
    'Sci-Fi',
    'Drama',
    'Thriller'
  ];

  static const Set<String> _nonGenreFilters = {'All', 'Movies', 'TV Shows'};
  bool get _isGenreFilter => !_nonGenreFilters.contains(_activeFilter);

  void _selectFilter(String filter) {
    setState(() => _activeFilter = filter);
    final provider = context.read<MovieProvider>();
    if (_nonGenreFilters.contains(filter)) {
      provider.clearGenre();
    } else {
      provider.loadGenre(filter);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startHeroAutoScroll();
    // Load data from provider
    WidgetsBinding.instance.addPostFrameCallback((_) {
      context.read<MovieProvider>().loadHome();
      _syncFromTrakt();
      // Android battery optimisation is the classic cause of mid-playback
      // stutter — ask for the exemption once, on the first home visit.
      unawaited(maybeRequestBatteryExemptionOnce());
    });
  }

  /// Pulls history/watchlist whenever this device comes back to the front —
  /// a TV that is left on otherwise never sees what was watched on a phone.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _syncFromTrakt();
  }

  Future<void> _syncFromTrakt({bool showFeedback = false}) async {
    if (_traktSyncing) {
      if (showFeedback) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Trakt sync is already in progress.')),
        );
      }
      return;
    }
    final auth = context.read<AuthService>();
    final settings = context.read<SettingsService>();
    final library = context.read<LibraryService>();
    final token = await auth.ensureTraktAccessToken();
    if (!mounted) return;
    if (!auth.isLoggedIn ||
        token == null ||
        !(settings.syncWatchHistory || settings.syncWatchlist)) {
      if (showFeedback) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Connect Trakt and enable watch-history sync to refresh Continue Watching.',
            ),
          ),
        );
      }
      return;
    }
    _traktSyncing = true;
    if (showFeedback && mounted) setState(() {});
    try {
      final success = await library.syncFromTrakt(
            token,
            history: settings.syncWatchHistory,
            watchlist: settings.syncWatchlist,
          );
      if (showFeedback && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(success
                ? 'Continue Watching synced from Trakt.'
                : 'Trakt sync failed. Your previous Continue Watching list was kept.'),
          ),
        );
      }
    } finally {
      _traktSyncing = false;
      if (showFeedback && mounted) setState(() {});
    }
  }

  FocusNode _heroWatchFocusNode(int index) => _heroWatchFocusNodes.putIfAbsent(
        index,
        () => FocusNode(debugLabel: 'Hero watch now $index'),
      );

  KeyEventResult _handleHeroKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      // The hero is the final content stop above the pinned filter strip.
      // Consume Up here so geometric traversal cannot escape to the Home rail.
      // If the page is still scrolled, finish returning it to offset zero
      // before making the sticky filters focusable again.
      unawaited(_returnHomeToTopAndFocusFilters(node));
      return KeyEventResult.handled;
    }
    final delta = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowLeft => -1,
      LogicalKeyboardKey.arrowRight => 1,
      _ => 0,
    };
    if (delta == 0) return KeyEventResult.ignored;
    unawaited(_moveHeroPage(delta));
    return KeyEventResult.handled;
  }

  Future<void> _returnHomeToTopAndFocusFilters(FocusNode source) async {
    if (_heroReturningToFilters) return;
    _heroReturningToFilters = true;
    try {
      final sourceContext = source.context;
      final scrollable = sourceContext == null
          ? null
          : Scrollable.maybeOf(sourceContext, axis: Axis.vertical);
      if (scrollable != null && scrollable.position.pixels > 4) {
        await scrollable.position.animateTo(
          0,
          duration: const Duration(milliseconds: 360),
          curve: Curves.easeOutCubic,
        );
        if (!mounted || !scrollable.mounted) return;
        // Do not leave the hero transition a few pixels short of the true
        // top; TvChrome uses this same 4px boundary to re-enter traversal.
        if (scrollable.position.pixels > 4) {
          scrollable.position.jumpTo(0);
        }
      }
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      _firstFilterFocusNode.requestFocus();
    } finally {
      _heroReturningToFilters = false;
    }
  }

  Future<void> _moveHeroPage(int delta) async {
    if (_heroNavigating || !_heroController.hasClients) return;
    final profile = context.read<ProfileService>().current;
    final count = profile.filter(context.read<MovieProvider>().featured).length;
    if (count < 2) return;
    final current = _heroController.page?.round() ?? _heroPageIndex;
    final next = (current + delta).clamp(0, count - 1);
    if (next == current) return;

    _heroNavigating = true;
    try {
      await _heroController.animateToPage(
        next,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
      );
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || _heroPageIndex != next) return;
      final focusNode = _heroWatchFocusNode(next);
      if (focusNode.context != null) focusNode.requestFocus();
    } finally {
      _heroNavigating = false;
    }
  }

  void _startHeroAutoScroll() {
    _heroAutoScrollTimer?.cancel();
    _heroAutoScrollTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!mounted || !_heroController.hasClients) return;
      // The player is pushed on top of a still-mounted Home, so this timer
      // keeps firing while a movie plays. Animating a page nobody can see only
      // spends frame budget the video needs — stand down off-route.
      if (ModalRoute.of(context)?.isCurrent != true) return;
      // Do not auto-scroll while user is actively dragging or interacting
      if (_heroController.position.isScrollingNotifier.value) return;
      // A remote parked on a hero button would otherwise have its target
      // animated away mid-selection.
      if (_heroFocusNode.hasFocus) return;

      final provider = context.read<MovieProvider>();
      final profile = context.watch<ProfileService>().current;
    final movies = profile.filter(provider.featured);
      if (movies.length <= 1) return;

      final currentPage = _heroController.page?.round() ?? 0;
      final nextPage = (currentPage + 1) % movies.length;

      _heroController.animateToPage(
        nextPage,
        duration: const Duration(milliseconds: 700),
        curve: Curves.easeInOutCubic,
      );
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _heroAutoScrollTimer?.cancel();
    _heroController.dispose();
    _heroFocusNode.dispose();
    _firstFilterFocusNode.dispose();
    _castFocusNode.dispose();
    for (final node in _heroWatchFocusNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _navigateToExploreCategory(String category) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ExploreScreen(initialCategory: category),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final density = context.select((SettingsService s) => s.densityLevel);
    final mult = 1 + density * 0.3;
    final profile = context.select((ProfileService s) => s.current);
    final profileName = profile.name;
    final personalize =
        context.select((SettingsService s) => s.personalizedRecommendations);

    final isTVFilter = _activeFilter == 'TV Shows';
    final isMovieFilter = _activeFilter == 'Movies';
    final isGenreFilter = _isGenreFilter;

    final library = context.watch<LibraryService>();
    final canSyncTrakt = context.select((AuthService s) => s.isLoggedIn) &&
        context.select((SettingsService s) => s.syncWatchHistory);
    final provider = context.watch<MovieProvider>();
    final kidsFeedKey = profile.isKids ? '${profile.id}:${profile.isKidsUltra}' : null;
    if (kidsFeedKey != _kidsFeedProfileKey) {
      _kidsFeedProfileKey = kidsFeedKey;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_loadFeedForProfile(provider, profile, kidsFeedKey));
      });
    }
    final continueWatchingList = profile.filter(library.continueWatching);
    final tvContinueWatching =
        continueWatchingList.where((m) => m.isTV).toList();

    // Directional focus can only move to children that are already built, so
    // the page itself must keep more rows alive in TV layout.
    final tvLayout = context.select((SettingsService s) => s.useTvLayout);

    final topRated = profile.filter(personalize
        ? library.personalize(provider.topRated, profile: profile)
        : provider.topRated);
    final trending = profile.filter(_pick(provider.trending, provider.popular));
    final newReleases = profile.filter(provider.nowPlaying);
    final popularTV = profile.filter(_pick(provider.popularTV, provider.trendingTV));
    final trendingTV = profile.filter(_pick(provider.trendingTV, provider.popularTV));
    final genreItems = profile.filter(provider.genreResults.isNotEmpty
        ? provider.genreResults
        : _fallbackGenreMovies(provider));

    return Scaffold(
      backgroundColor: AppColors.background,
      body: CustomScrollView(
        scrollCacheExtent: ScrollCacheExtent.pixels(tvLayout ? 1500 : 250),
        slivers: [
          _buildAppBar(),
          SliverPersistentHeader(
            pinned: true,
            delegate: StickyFilterHeaderDelegate(
              // The filter strip is pinned, so without this gate it remains a
              // geometrically closer Up target than the rows and hero while
              // the page is scrolled. Keep it out of D-pad traversal until
              // the Home scroll view has returned fully to the top.
              child: TvChrome(child: _buildFilterChips()),
            ),
          ),
          // Hero carousel
          SliverToBoxAdapter(child: _buildHeroCarousel()),

          if (isTVFilter) ...[
            // ── TV Shows Filter View ──────────────────────────────
            ..._section(
              title: 'Popular TV Series',
              items: popularTV,
              onAction: () => _navigateToExploreCategory('TV Shows'),
            ),
            ..._section(
              title: 'Trending TV Shows',
              items: trendingTV,
              onAction: () => _navigateToExploreCategory('TV Shows'),
            ),
            if (tvContinueWatching.isNotEmpty || canSyncTrakt) ...[
              SliverToBoxAdapter(child: SizedBox(height: 32 * mult)),
              SliverToBoxAdapter(
                child: SectionHeader(
                  title: 'Continue Watching TV',
                  actionLabel: _traktSyncing ? 'Syncing…' : 'Sync',
                  onAction: () => _syncFromTrakt(showFeedback: true),
                ),
              ),
              if (tvContinueWatching.isNotEmpty) ...[
                SliverToBoxAdapter(child: SizedBox(height: 16 * mult)),
                SliverToBoxAdapter(
                    child: _buildContinueWatching(items: tvContinueWatching)),
              ] else
                SliverToBoxAdapter(child: _continueWatchingEmptyHint()),
            ],
          ] else if (isMovieFilter) ...[
            // ── Movies Filter View ────────────────────────────────
            ..._section(
              title: 'Trending Movies',
              items: trending,
              onAction: () => _navigateToExploreCategory('Movies'),
            ),
            ..._section(
              title: 'Top Rated Movies',
              actionLabel: personalize ? 'Personalized' : 'See All',
              items: topRated,
              onAction: () => _navigateToExploreCategory('Movies'),
            ),
            ..._section(
              title: 'New Movie Releases',
              items: newReleases,
              onAction: () => _navigateToExploreCategory('Movies'),
            ),
          ] else if (isGenreFilter) ...[
            // ── Genre Filter View (live TMDB discover, no Trakt needed) ──
            if (genreItems.isEmpty && provider.isLoadingGenre)
              const SliverToBoxAdapter(child: _GenreLoadingStrip()),
            ..._section(
              title: '$_activeFilter Picks',
              items: genreItems,
              onAction: () => _navigateToExploreCategory(_activeFilter),
            ),
            ..._section(
              title: 'Trending Now',
              items: trending,
              onAction: () => _navigateToExploreCategory('Movies'),
            ),
          ] else ...[
            // ── Full Home View (Includes TV Shows & Movies) ───────
            // Continue Watching (hidden if empty from Trakt / library)
            if (continueWatchingList.isNotEmpty || canSyncTrakt) ...[
              SliverToBoxAdapter(child: SizedBox(height: 32 * mult)),
              SliverToBoxAdapter(
                child: SectionHeader(
                  title: 'Continue Watching',
                  actionLabel: _traktSyncing ? 'Syncing…' : 'Sync',
                  onAction: () => _syncFromTrakt(showFeedback: true),
                ),
              ),
              if (continueWatchingList.isNotEmpty) ...[
                SliverToBoxAdapter(child: SizedBox(height: 16 * mult)),
                SliverToBoxAdapter(
                    child: _buildContinueWatching(items: continueWatchingList)),
              ] else
                SliverToBoxAdapter(child: _continueWatchingEmptyHint()),
            ],

            ..._section(
              title: 'Popular TV Series',
              items: popularTV,
              onAction: () => _navigateToExploreCategory('TV Shows'),
            ),

            // Upcoming premiere promo
            //
            // A section-level focus stop with no section above it reads as a
            // broken D-pad: while the feeds are still arriving the poster rows
            // are absent (an empty `_section` renders nothing), so Up from here
            // has nothing to climb and lands at the top of the page. It appears
            // once the row above it does.
            if (provider.homeState != LoadState.loading) ...[
              SliverToBoxAdapter(child: SizedBox(height: 24 * mult)),
              const SliverToBoxAdapter(child: _PremiereBanner()),
            ],

            ..._section(
              title: personalize ? 'For $profileName' : 'Top Rated',
              actionLabel: personalize ? 'Personalized' : 'See All',
              items: topRated,
              onAction: () => _navigateToExploreCategory('All'),
            ),
            ..._section(
              title: 'Trending Now',
              items: trending,
              onAction: () => _navigateToExploreCategory('Movies'),
            ),
            ..._section(
              title: 'Trending TV Shows',
              items: trendingTV,
              onAction: () => _navigateToExploreCategory('TV Shows'),
            ),
            ..._section(
              title: 'New Releases',
              items: newReleases,
              onAction: () => _navigateToExploreCategory('Movies'),
            ),
          ],
          SliverToBoxAdapter(child: SizedBox(height: 100 * mult)),
        ],
      ),
    );
  }

  Future<void> _loadFeedForProfile(
    MovieProvider provider,
    Profile profile,
    String? requestedKey,
  ) async {
    // Startup's general catalogue request may still be running when the first
    // profile frame is built. Wait for it, then load the correct profile feed.
    while (mounted && provider.homeState == LoadState.loading) {
      await Future<void>.delayed(const Duration(milliseconds: 80));
    }
    if (!mounted || _kidsFeedProfileKey != requestedKey) return;
    if (profile.isKids) {
      await provider.loadKidsHome(ultra: profile.isKidsUltra);
    } else {
      await provider.loadHome();
    }
  }

  /// Falls back to a neighbouring feed when one of the parallel TMDB/Trakt
  /// rows comes back empty, so a partial response doesn't drop a section.
  List<Movie> _pick(List<Movie> primary, List<Movie> secondary) =>
      primary.isNotEmpty ? primary : secondary;

  /// Header + poster row as one unit. A title with nothing under it reads as a
  /// broken app, so an empty section is skipped entirely — offline that leaves
  /// a short, honest page instead of a column of holes.
  List<Widget> _section({
    required String title,
    required List<Movie> items,
    String actionLabel = 'See All',
    VoidCallback? onAction,
  }) {
    if (items.isEmpty) return const [];
    final density = context.select((SettingsService s) => s.densityLevel);
    final mult = 1 + density * 0.3;
    return [
      SliverToBoxAdapter(child: SizedBox(height: 32 * mult)),
      SliverToBoxAdapter(
        child: SectionHeader(
          title: title,
          actionLabel: actionLabel,
          onAction: onAction,
        ),
      ),
      SliverToBoxAdapter(child: SizedBox(height: 16 * mult)),
      SliverToBoxAdapter(child: _posterRow(items)),
    ];
  }

  Future<void> _showHomeCastSheet() async {
    HapticFeedback.selectionClick();
    GoogleCastDiscoveryManager.instance.startDiscovery();
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 18, 18, 22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Connect to Chromecast',
                  style: AppTheme.cardTitle.copyWith(color: Colors.white)),
              const SizedBox(height: 6),
              Text(
                'Choose a Google Cast device on the same Wi-Fi network. Once connected, open a movie or episode and press Cast in the player.',
                style: AppTheme.metadata.copyWith(
                    color: AppColors.onSurfaceVariant),
              ),
              const SizedBox(height: 14),
              StreamBuilder<List<GoogleCastDevice>>(
                stream: GoogleCastDiscoveryManager.instance.devicesStream,
                builder: (context, snapshot) {
                  final devices = snapshot.data ?? const <GoogleCastDevice>[];
                  if (snapshot.hasError) {
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 18),
                      child: Text('Device discovery failed: ${snapshot.error}',
                          style: const TextStyle(color: Colors.white70)),
                    );
                  }
                  if (devices.isEmpty) {
                    return const Padding(
                      padding: EdgeInsets.symmetric(vertical: 22),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          SizedBox(width: 12),
                          Expanded(
                            child: Text('Searching for Cast devices…',
                                style: TextStyle(color: Colors.white70)),
                          ),
                        ],
                      ),
                    );
                  }
                  return ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 280),
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: devices.length,
                      separatorBuilder: (_, __) =>
                          const Divider(color: Colors.white12, height: 1),
                      itemBuilder: (context, index) {
                        final device = devices[index];
                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.cast_rounded,
                              color: AppColors.secondary),
                          title: Text(device.friendlyName,
                              style: const TextStyle(color: Colors.white)),
                          subtitle: device.modelName == null
                              ? null
                              : Text(device.modelName!,
                                  style: const TextStyle(
                                      color: AppColors.onSurfaceVariant)),
                          onTap: () async {
                            try {
                              await CastBridgeService.instance.connectToDevice(device);
                              if (sheetContext.mounted) {
                                Navigator.of(sheetContext).pop();
                              }
                              if (!mounted) return;
                              ScaffoldMessenger.of(this.context).showSnackBar(
                                SnackBar(
                                  content: Text('Connected to ${device.friendlyName}. Open a title and tap Cast to play it.'),
                                  behavior: SnackBarBehavior.floating,
                                ),
                              );
                            } catch (error) {
                              if (!mounted) return;
                              ScaffoldMessenger.of(this.context).showSnackBar(
                                SnackBar(
                                  content: Text('Could not connect to Cast device: $error'),
                                  behavior: SnackBarBehavior.floating,
                                ),
                              );
                            }
                          },
                        );
                      },
                    ),
                  );
                },
              ),
              const SizedBox(height: 8),
              TextButton.icon(
                onPressed: () async {
                  await GoogleCastSessionManager.instance
                      .endSessionAndStopCasting();
                  await CastBridgeService.instance.stop();
                  if (sheetContext.mounted) Navigator.pop(sheetContext);
                },
                icon: const Icon(Icons.stop_circle_outlined),
                label: const Text('Disconnect Cast'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAppBar() {
    return SliverAppBar(
      pinned: true,
      floating: false,
      snap: false,
      primary: true,
      backgroundColor: AppColors.background.withValues(alpha: 0.94),
      surfaceTintColor: AppColors.surfaceContainerHigh,
      scrolledUnderElevation: 8,
      shadowColor: Colors.black.withValues(alpha: 0.6),
      toolbarHeight: 60,
      titleSpacing: 0,
      title: TvChrome(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Focus(
            onKeyEvent: _handleHomeAppBarKey,
            child: Row(
            children: [
              const VyroLogo(size: 34),
              const SizedBox(width: 10),
              Text(
                'VYRO',
                style: AppTheme.sectionTitle.copyWith(
                  fontSize: 20,
                  letterSpacing: 1.6,
                ),
              ),
              const Spacer(),
              _appBarIcon(Icons.cast_rounded, onTap: _showHomeCastSheet, focusNode: _castFocusNode),
              const SizedBox(width: 8),
              _appBarIcon(
                Icons.search_rounded,
                onTap: () {
                  HapticFeedback.lightImpact();
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) =>
                          const ExploreScreen(autoFocusSearch: true),
                    ),
                  );
                },
              ),
              const SizedBox(width: 10),
              const NotificationBell(),
              const SizedBox(width: 10),
              const ProfileAvatarButton(),
            ],
          ),
          ),
        ),
      ),
    );
  }

  KeyEventResult _handleHomeAppBarKey(FocusNode node, KeyEvent event) {
    if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
        event.logicalKey == LogicalKeyboardKey.arrowDown) {
      _firstFilterFocusNode.requestFocus();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _appBarIcon(IconData icon, {VoidCallback? onTap, FocusNode? focusNode}) {
    return TvFocusable(
      focusNode: focusNode,
      onSelect: onTap,
      semanticLabel: 'Vyro action',
      scale: 1.1,
      borderRadius: 18,
      child: GestureDetector(
        onTap: onTap ?? () {},
        child: Container(
          width: 36,
          height: 36,
          decoration: const BoxDecoration(
            color: AppColors.surfaceContainerLow,
            shape: BoxShape.circle,
          ),
          child: Icon(icon, color: AppColors.white, size: 20),
        ),
      ),
    );
  }

  Widget _buildFilterChips() {
    return Focus(
      onKeyEvent: _handleFilterKey,
      child: SizedBox(
      height: 40,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: _filters.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (_, i) => TvFocusable(
          focusNode: i == 0 ? _firstFilterFocusNode : null,
          onSelect: () => _selectFilter(_filters[i]),
          semanticLabel: _filters[i],
          scale: 1.06,
          borderRadius: 20,
          child: FilterChipWidget(
            label: _filters[i],
            isActive: _activeFilter == _filters[i],
            onTap: () => _selectFilter(_filters[i]),
          ),
        ),
      ),
      ),
    );
  }

  KeyEventResult _handleFilterKey(FocusNode node, KeyEvent event) {
    if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
        event.logicalKey == LogicalKeyboardKey.arrowUp) {
      final ctx = node.context;
      final scrollable = ctx == null
          ? null
          : Scrollable.maybeOf(ctx, axis: Axis.vertical);
      if (scrollable != null && scrollable.position.pixels <= 4) {
        _castFocusNode.requestFocus();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  Widget _buildHeroCarousel() {
    final provider = context.watch<MovieProvider>();
    final profile = context.watch<ProfileService>().current;
    final movies = profile.filter(provider.featured);
    final heroHeight = ScreenMetrics.of(context).heroHeight;

    if (provider.homeState == LoadState.loading && movies.isEmpty) {
      return SizedBox(
        height: heroHeight,
        child: const Center(child: CircularProgressIndicator()),
      );
    }

    // Offline with nothing cached: the [OfflineToast] has just said so, and an
    // empty hero would just be a hole in the page.
    if (movies.isEmpty) return const SizedBox.shrink();

    return Column(
      children: [
        const SizedBox(height: 16),
        SizedBox(
          height: heroHeight,
          child: Focus(
            focusNode: _heroFocusNode,
            onKeyEvent: _handleHeroKey,
            child: PageView.builder(
              controller: _heroController,
              itemCount: movies.length,
              onPageChanged: (index) {
                if (_heroPageIndex != index) {
                  setState(() => _heroPageIndex = index);
                }
              },
              itemBuilder: (_, i) => _HeroCard(
                movie: movies[i],
                watchNowFocusNode: _heroWatchFocusNode(i),
                onWatchKeyEvent: _handleHeroKey,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildContinueWatching({List<Movie>? items}) {
    final library = context.watch<LibraryService>();
    final m = ScreenMetrics.of(context);
    final w = m.landscapeWidth;

    final userItems = items ?? library.continueWatching;

    if (userItems.isEmpty) {
      return const SizedBox.shrink();
    }

    final cardWidth = w * 0.94;
    return SizedBox(
      height: _landscapeRowHeight(cardWidth),
      child: TvRowGroup(
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          itemCount: userItems.length,
          // Built-but-offscreen children are what directional focus traversal
          // can move to, so a TV row must keep its neighbours alive.
          scrollCacheExtent: ScrollCacheExtent.pixels(m.scrollCacheExtent),
          separatorBuilder: (_, __) => SizedBox(width: m.rowGap),
          itemBuilder: (_, i) => LandscapeCardFromMovie(
            movie: userItems[i],
            width: cardWidth,
            onLeftBoundary: i == 0 ? widget.onRequestHomeNavFocus : null,
          ),
        ),
      ),
    );
  }

  Widget _continueWatchingEmptyHint() => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Text(
          'No in-progress videos yet. Sync to check your Trakt activity.',
          style: AppTheme.metadata.copyWith(color: AppColors.onSurfaceVariant),
        ),
      );

  /// Landscape card is 16:9 plus progress bar and two text lines (~64px).
  static double _landscapeRowHeight(double cardWidth) =>
      cardWidth * 9 / 16 + 64;

  Widget _posterRow(List<Movie> movies) {
    final m = ScreenMetrics.of(context);
    final cardWidth = m.posterWidth * 0.94;

    return SizedBox(
      height: _posterRowHeight(cardWidth),
      child: TvRowGroup(
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          itemCount: movies.length,
          // Built-but-offscreen children are what directional focus traversal
          // can move to, so a TV row must keep its neighbours alive.
          scrollCacheExtent: ScrollCacheExtent.pixels(m.scrollCacheExtent),
          separatorBuilder: (_, __) => SizedBox(width: m.rowGap),
          itemBuilder: (_, i) => PosterCard(
            movie: movies[i],
            width: cardWidth,
            onLeftBoundary: i == 0 ? widget.onRequestHomeNavFocus : null,
          ),
        ),
      ),
    );
  }

  // Fallback: filter the already-loaded TMDB rows while discover is
  // loading or if it failed.
  List<Movie> _fallbackGenreMovies(MovieProvider provider) {
    final seen = <String>{};
    final genre = _activeFilter.toLowerCase();
    final out = <Movie>[];
    for (final m in [
      ...provider.trending,
      ...provider.popular,
      ...provider.topRated,
      ...provider.nowPlaying,
      ...provider.featured,
    ]) {
      if (!seen.add(m.id)) continue;
      if (m.genres.any((g) => g.toLowerCase() == genre)) out.add(m);
    }
    return out;
  }

  /// Poster card is 2:3 plus ~48px of title/genre text below.
  static double _posterRowHeight(double posterWidth) => posterWidth * 1.5 + 48;
}

class _GenreLoadingStrip extends StatelessWidget {
  const _GenreLoadingStrip();

  @override
  Widget build(BuildContext context) => const SizedBox(
        height: 120,
        child: Center(
          child: CircularProgressIndicator(color: AppColors.primary),
        ),
      );
}

// Hero banner card
class _HeroCard extends StatelessWidget {
  final Movie movie;
  final FocusNode watchNowFocusNode;
  final KeyEventResult Function(FocusNode, KeyEvent) onWatchKeyEvent;

  const _HeroCard({
    required this.movie,
    required this.watchNowFocusNode,
    required this.onWatchKeyEvent,
  });

  @override
  Widget build(BuildContext context) {
    final showBadges = context.select((SettingsService s) => s.showBadges);
    final showRatings = context.select((SettingsService s) => s.showRatings);
    final showRuntime = context.select((SettingsService s) => s.showRuntime);
    final heroHeight = ScreenMetrics.of(context).heroHeight;
    final contentLang =
        context.select((SettingsService s) => s.contentLanguage);
    final library = context.watch<LibraryService>();
    final inWatchlist = library.isInWatchlist(movie);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(24),
        child: Stack(
          children: [
            // Backdrop
            CineArtwork(
              imageUrl: movie.backdropUrl.isNotEmpty
                  ? movie.backdropUrl
                  : movie.imageUrl,
              fallbackUrl: movie.imageUrl,
              width: double.infinity,
              height: heroHeight,
              fit: BoxFit.cover,
              title: movie.title,
            ),
            // Gradient overlay
            Container(
              height: heroHeight,
              decoration: const BoxDecoration(
                gradient: AppColors.heroGradient,
              ),
            ),
            // Video Quality / Tech Badges positioned elegantly at Top Right
            if (showBadges && movie.badges.isNotEmpty)
              Positioned(
                top: 16,
                right: 16,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: movie.badges
                      .take(2)
                      .map((b) => Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 9, vertical: 4),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.65),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.2),
                                  width: 1,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.45),
                                    blurRadius: 8,
                                    offset: const Offset(0, 2),
                                  ),
                                ],
                              ),
                              child: Text(
                                b,
                                style: AppTheme.badge.copyWith(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 0.5,
                                ),
                              ),
                            ),
                          ))
                      .toList(),
                ),
              ),
            // Content
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Trending badge
                    if (movie.isTrending) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 5),
                        decoration: BoxDecoration(
                          color: AppColors.accentTint,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                            color: AppColors.accentBorder,
                            width: 1,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.local_fire_department_rounded,
                                color: AppColors.primaryLight, size: 12),
                            const SizedBox(width: 4),
                            Text(
                              'TRENDING #1 TODAY',
                              style: AppTheme.badge.copyWith(
                                fontSize: 10,
                                color: AppColors.primaryLight,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    // Rating + genres + duration (+ optional Content Language)
                    Row(
                      children: [
                        if (showRatings) ...[
                          StarRating(rating: movie.rating),
                          const SizedBox(width: 10),
                        ],
                        Expanded(
                          child: Text(
                            _buildMetadataLine(movie.genreString,
                                movie.duration, contentLang, showRuntime),
                            style: AppTheme.metadata,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    // Title
                    Text(movie.title, style: AppTheme.heroTitle),
                    const SizedBox(height: 6),
                    // Description
                    Text(
                      movie.description,
                      style: AppTheme.metadata.copyWith(
                        color: AppColors.onSurfaceVariant,
                        height: 1.4,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 16),
                    // Actions
                    Row(
                      children: [
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: _WatchNowButton(
                              movie: movie,
                              focusNode: watchNowFocusNode,
                              onKeyEvent: onWatchKeyEvent,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        TvFocusable(
                          scale: 1.12,
                          borderRadius: 24,
                          semanticLabel: inWatchlist
                              ? 'Remove from watchlist'
                              : 'Add to watchlist',
                          onSelect: () => library.toggleWatchlist(movie),
                          child: _CircleActionButton(
                            icon: inWatchlist
                                ? Icons.check_rounded
                                : Icons.add_rounded,
                            iconColor: inWatchlist
                                ? AppColors.primaryLight
                                : AppColors.white,
                            onTap: () => library.toggleWatchlist(movie),
                          ),
                        ),
                        const SizedBox(width: 10),
                        TvFocusable(
                          scale: 1.12,
                          borderRadius: 24,
                          semanticLabel: 'More info',
                          onSelect: () {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => MovieDetailScreen(movie: movie),
                              ),
                            );
                          },
                          child: _CircleActionButton(
                            icon: Icons.info_outline_rounded,
                            onTap: () {
                              Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (_) =>
                                      MovieDetailScreen(movie: movie),
                                ),
                              );
                            },
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    ).animate().fadeIn(duration: 300.ms);
  }

  static String _buildMetadataLine(
      String genres, String duration, String contentLang, bool showRuntime) {
    final langCode = contentLang.length >= 2
        ? contentLang.substring(0, 2).toUpperCase()
        : contentLang.toUpperCase();
    final parts = <String>[genres];
    if (showRuntime) parts.add(duration);
    parts.add(langCode);
    return parts.join(' • ');
  }
}

class _WatchNowButton extends StatelessWidget {
  final Movie movie;
  final FocusNode focusNode;
  final KeyEventResult Function(FocusNode, KeyEvent) onKeyEvent;

  const _WatchNowButton({
    required this.movie,
    required this.focusNode,
    required this.onKeyEvent,
  });

  @override
  Widget build(BuildContext context) {
    return TvFocusable(
      focusNode: focusNode,
      onKeyEvent: onKeyEvent,
      onSelect: () => launchPlayer(context, movie),
      semanticLabel: 'Watch ${movie.title}',
      borderRadius: 999,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          canRequestFocus: false,
          onTap: () => launchPlayer(context, movie),
          borderRadius: BorderRadius.circular(999),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 9),
            decoration: BoxDecoration(
              color: AppColors.secondary,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.play_arrow_rounded,
                    color: AppColors.onSecondary, size: 18),
                const SizedBox(width: 6),
                Text(
                  'Watch Now',
                  style: AppTheme.badge.copyWith(
                    fontSize: 13,
                    color: AppColors.onSecondary,
                    letterSpacing: 0.2,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CircleActionButton extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final VoidCallback onTap;

  const _CircleActionButton({
    required this.icon,
    this.iconColor = AppColors.white,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: AppColors.surfaceContainerHigh.withValues(alpha: 0.8),
          shape: BoxShape.circle,
          border: Border.all(
            color: AppColors.outlineVariant,
            width: 1,
          ),
        ),
        child: Icon(icon, color: iconColor, size: 20),
      ),
    );
  }
}

/// The home premiere promo: what to come back for next, and when.
///
/// Shows the soonest dated TMDB release rather than a fixed card, so the
/// countdown, artwork, synopsis and title all belong to a real film, and
/// "Remind Me" hands an actual alarm to [NotificationService] instead of being
/// decorative. Renders nothing when nothing is scheduled ahead.
class _PremiereBanner extends StatefulWidget {
  const _PremiereBanner();

  @override
  State<_PremiereBanner> createState() => _PremiereBannerState();
}

class _PremiereBannerState extends State<_PremiereBanner> {
  static const _weekdays = [
    'Monday',
    'Tuesday',
    'Wednesday',
    'Thursday',
    'Friday',
    'Saturday',
    'Sunday'
  ];
  static const _months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec'
  ];

  Movie? _movie;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final orchestrator = context.read<MediaOrchestratorService>();
    Movie? picked;
    try {
      final now = DateTime.now();
      final upcoming = await orchestrator.fetchUpcoming(limit: 12);
      // Undated entries can't carry a countdown, so they can't headline.
      final pending = upcoming
          .where((m) =>
              m.releaseDate != null &&
              m.releaseDate!.isAfter(now) &&
              m.title.isNotEmpty)
          .toList()
        ..sort((a, b) => a.releaseDate!.compareTo(b.releaseDate!));
      picked = pending.isNotEmpty ? pending.first : null;
    } catch (_) {
      picked = null;
    }
    if (!mounted) return;
    setState(() => _movie = picked);
  }

  String _premiereLabel(DateTime date) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(date.year, date.month, date.day);
    final inDays = day.difference(today).inDays;
    if (inDays == 0) return 'Premieres tonight';
    if (inDays == 1) return 'Premieres tomorrow';
    // Under a week out, the weekday is the useful fact; past that it repeats.
    if (inDays < 7) return 'Premieres ${_weekdays[day.weekday - 1]}';
    final stamped = '${_months[day.month - 1]} ${day.day}';
    return day.year == now.year
        ? 'Premieres $stamped'
        : 'Premieres $stamped, ${day.year}';
  }

  void _openDetails(Movie movie) {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => MovieDetailScreen(movie: movie)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final movie = _movie;
    final date = movie?.releaseDate;
    if (movie == null || date == null) return const SizedBox.shrink();

    final tv = context.select((SettingsService s) => s.useTvLayout);
    final notifications = context.watch<NotificationService>();
    final reminded = notifications.hasPremiereReminder(movie);
    final meta = [
      if (movie.year > 0) '${movie.year}',
      if (movie.genreString.isNotEmpty) movie.genreString,
      if (movie.duration.isNotEmpty) movie.duration,
    ].join(' • ');

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: TvFocusable(
        semanticLabel: '${movie.title}, ${_premiereLabel(date)}',
        onSelect: () => _openDetails(movie),
        // TvFocusable only reacts to the D-pad; a finger needs its own tap
        // target. The nested Remind Me button still wins the gesture arena,
        // because hit-testing reaches the innermost recogniser first.
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _openDetails(movie),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(20),
            child: SizedBox(
              height: tv ? 212 : 176,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  CineArtwork(
                    imageUrl: movie.backdropUrl.isNotEmpty
                        ? movie.backdropUrl
                        : movie.imageUrl,
                    fallbackUrl: movie.imageUrl,
                    title: movie.title,
                  ),
                  // Keep the artwork visible while giving the card the app's
                  // near-black base and a restrained emerald accent.
                  DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          AppColors.background.withValues(alpha: 0.26),
                          AppColors.background.withValues(alpha: 0.42),
                          AppColors.deepForest.withValues(alpha: 0.38),
                        ],
                      ),
                    ),
                  ),
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.centerLeft,
                        end: Alignment.centerRight,
                        colors: [
                          Color(0xF0000000),
                          Color(0xB3000000),
                          Color(0x26000000)
                        ],
                        stops: [0, 0.55, 1],
                      ),
                    ),
                  ),
                  Positioned.fill(
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          border: Border.all(
                            color: AppColors.primary.withValues(alpha: 0.28),
                          ),
                          borderRadius: BorderRadius.circular(20),
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(18),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 9, vertical: 5),
                                    decoration: BoxDecoration(
                                      color: AppColors.surfaceContainerHigh
                                          .withValues(alpha: 0.9),
                                      borderRadius: BorderRadius.circular(999),
                                      border: Border.all(
                                        color: AppColors.accentBorder,
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const Icon(
                                          Icons.movie_creation_outlined,
                                          color: AppColors.primaryLight,
                                          size: 12,
                                        ),
                                        const SizedBox(width: 5),
                                        Text(
                                          movie.isExclusive
                                              ? 'EXCLUSIVE'
                                              : 'COMING SOON',
                                          style: AppTheme.badge.copyWith(
                                            color: AppColors.primaryLight,
                                            fontSize: 9,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      _premiereLabel(date),
                                      style: AppTheme.metadata.copyWith(
                                        color: AppColors.primaryLight,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Text(
                                movie.title,
                                style:
                                    AppTheme.heroTitle.copyWith(fontSize: 20),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              if (meta.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Text(
                                  meta,
                                  style: AppTheme.metadata.copyWith(
                                    color: AppColors.onSurfaceVariant,
                                    fontSize: 11.5,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                              if (movie.description.trim().isNotEmpty) ...[
                                const SizedBox(height: 6),
                                Text(
                                  movie.description.trim(),
                                  style: AppTheme.metadata.copyWith(
                                    color: AppColors.onSurface,
                                    fontSize: 12,
                                    height: 1.35,
                                  ),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(width: 12),
                        TvFocusable(
                          scale: 1.06,
                          borderRadius: 22,
                          semanticLabel: reminded
                              ? 'Cancel reminder for ${movie.title}'
                              : 'Remind me when ${movie.title} premieres',
                          onSelect: () =>
                              notifications.togglePremiereReminder(movie),
                          child: FilledButton.icon(
                            onPressed: () =>
                                notifications.togglePremiereReminder(movie),
                            icon: Icon(
                              reminded
                                  ? Icons.notifications_active_rounded
                                  : Icons.notifications_none_rounded,
                              size: 16,
                            ),
                            label:
                                Text(reminded ? 'Reminder set' : 'Remind Me'),
                            style: FilledButton.styleFrom(
                              backgroundColor: reminded
                                  ? AppColors.primaryContainer
                                  : AppColors.primary,
                              foregroundColor: reminded
                                  ? AppColors.primaryLight
                                  : AppColors.onPrimary,
                              side: BorderSide(
                                color: reminded
                                    ? AppColors.accentBorder
                                    : Colors.transparent,
                              ),
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 10),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(999),
                              ),
                            ),
                          ),
                        ),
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
}
