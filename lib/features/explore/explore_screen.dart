import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:provider/provider.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../core/theme/screen_metrics.dart';

import '../../core/models/movie.dart';
import '../../core/providers/movie_provider.dart';
import '../../core/services/device_form.dart';
import '../../core/services/library_service.dart';
import '../../core/services/search_history_service.dart';
import '../../core/services/settings_service.dart';
import '../../shared/widgets/app_widgets.dart';
import '../../shared/widgets/cine_artwork.dart';
import '../../shared/widgets/tv_focus.dart';
import '../../shared/widgets/tv_keyboard.dart';
import '../detail/movie_detail_screen.dart';

class ExploreScreen extends StatefulWidget {
  final bool autoFocusSearch;
  final String initialCategory;
  const ExploreScreen({
    super.key,
    this.autoFocusSearch = false,
    this.initialCategory = 'All',
  });

  @override
  State<ExploreScreen> createState() => _ExploreScreenState();
}

class _ExploreScreenState extends State<ExploreScreen>
    with WidgetsBindingObserver {
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  late final FocusNode _searchFocusNode;

  /// Where the ring lands after a remote commits a search. Leaving it on the
  /// field strands the D-pad: a focused text field swallows the arrows for
  /// caret movement, so the results below are unreachable.
  final FocusNode _firstResultNode = FocusNode(debugLabel: 'First result');

  /// Waits for the first result card to mount after a remote search. The search
  /// is debounced and then goes to the network, so the grid is never rebuilt
  /// with the new results on the next frame — a single post-frame focus request
  /// lands on the field and leaves the ring there instead of on the results.
  Timer? _resultFocusWait;

  String _query = '';
  List<String> _recentSearches = const [];
  late String _activeCategory;
  bool _isEditing = false;

  /// When the in-app keyboard was last dismissed, used to swallow the second
  /// half of a Back press that both the keyboard and PopScope claim.
  DateTime? _keyboardDismissedAt;

  /// True when text entry has to be served by the in-app [TvKeyboard] rather
  /// than the platform IME — a remote has no other way to reach the keys, and
  /// Android TV delivers the D-pad to the app even while the IME is up.
  bool _remoteTextEntry = false;

  /// Whether the in-app keyboard is on screen.
  bool get _tvEntryActive => _isEditing && _remoteTextEntry;

  // Every name here must exist in TmdbService.genreNameToId, otherwise
  // MovieProvider.loadGenre resolves to no TMDB genre id and shows an empty
  // grid.
  final List<String> _categories = [
    'All',
    'Movies',
    'TV Shows',
    'Action',
    'Adventure',
    'Animation',
    'Sci-Fi',
    'Drama',
    'Thriller',
    'Mystery',
    'Horror',
    'Fantasy',
    'Comedy',
    'Family',
    'Romance',
    'Crime',
    'Documentary',
  ];

  final List<Map<String, dynamic>> _genres = [
    {
      'name': 'Action',
      'icon': Icons.bolt_rounded,
      'color': const Color(0xFFFF6E6C)
    },
    {
      'name': 'Adventure',
      'icon': Icons.explore_rounded,
      'color': const Color(0xFF039BE5)
    },
    {
      'name': 'Animation',
      'icon': Icons.animation_rounded,
      'color': const Color(0xFFF57C00)
    },
    {
      'name': 'Sci-Fi',
      'icon': Icons.rocket_launch_rounded,
      'color': const Color(0xFF7C4DFF)
    },
    {
      'name': 'Drama',
      'icon': Icons.theater_comedy_rounded,
      'color': const Color(0xFFFFB300)
    },
    {
      'name': 'Thriller',
      'icon': Icons.warning_amber_rounded,
      'color': const Color(0xFF26C6DA)
    },
    {
      'name': 'Mystery',
      'icon': Icons.help_outline_rounded,
      'color': const Color(0xFF9C27B0)
    },
    {
      'name': 'Horror',
      'icon': Icons.local_fire_department_rounded,
      'color': const Color(0xFFE53935)
    },
    {
      'name': 'Fantasy',
      'icon': Icons.auto_awesome_rounded,
      'color': const Color(0xFF43A047)
    },
    {
      'name': 'Comedy',
      'icon': Icons.sentiment_very_satisfied_rounded,
      'color': const Color(0xFF546E7A)
    },
    {
      'name': 'Family',
      'icon': Icons.family_restroom_rounded,
      'color': const Color(0xFF9E9D24)
    },
    {
      'name': 'Romance',
      'icon': Icons.favorite_rounded,
      'color': const Color(0xFFC2185B)
    },
    {
      'name': 'Crime',
      'icon': Icons.gavel_rounded,
      'color': const Color(0xFF795548)
    },
    {
      'name': 'Documentary',
      'icon': Icons.video_library_rounded,
      'color': const Color(0xFF00897B)
    },
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _activeCategory = widget.initialCategory;
    _scrollController.addListener(_onScroll);
    _searchFocusNode = FocusNode()
      ..onKeyEvent = _onSearchArrow
      ..addListener(_onSearchFocusChanged);
    unawaited(_loadRecentSearches());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.autoFocusSearch) _searchFocusNode.requestFocus();
      if (!_specialCategories.contains(_activeCategory)) {
        context.read<MovieProvider>().loadGenre(_activeCategory);
      }
    });
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    // The in-app keyboard is a plain footer, not an IME, so an inset change is
    // never a reason to close it.
    if (_remoteTextEntry) return;
    final bottomInset = MediaQuery.maybeOf(context)?.viewInsets.bottom ?? 0;
    if (bottomInset == 0 && _isEditing) {
      setState(() => _isEditing = false);
    }
  }

  /// The search bar is a text field, not a card, so it has no focus ring of its
  /// own — on a TV the caret alone is invisible and the D-pad looks like it lost
  /// its way. Rebuild so the outline below can light up with it.
  ///
  /// Focus alone is not text entry: on a TV the ring travels onto the field
  /// like any other stop and pressing OK is what opens the keyboard, so merely
  /// arriving must not push a keyboard over the page. On a phone there is no
  /// D-pad to press, so arriving is the only signal there is and the platform
  /// keyboard comes up as before.
  void _onSearchFocusChanged() {
    if (!mounted) return;
    if (!_searchFocusNode.hasFocus) {
      // While the in-app keyboard is up the ring lives inside it, so the field
      // reads as unfocused — that is not a reason to close anything.
      if (_isEditing && !_remoteTextEntry) _isEditing = false;
    } else if (!_remoteTextEntry && !_isEditing) {
      _isEditing = true;
      _showSystemKeyboard();
    }
    setState(() {});
  }

  Future<void> _loadRecentSearches() async {
    final searches = await SearchHistoryService.load();
    if (mounted) setState(() => _recentSearches = searches);
  }

  Future<void> _rememberSearch(String query) async {
    final searches = await SearchHistoryService.remember(query);
    if (mounted) setState(() => _recentSearches = searches);
  }

  void _searchRecent(String query) {
    _searchController.value = TextEditingValue(
      text: query,
      selection: TextSelection.collapsed(offset: query.length),
    );
    setState(() {
      _query = query;
      _isEditing = false;
    });
    context.read<MovieProvider>().search(query);
    _hideSystemKeyboard();
    unawaited(_rememberSearch(query));
  }

  Widget _buildRecentSearches() {
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Recent searches',
              style:
                  AppTheme.metadata.copyWith(color: AppColors.onSurfaceVariant),
            ),
            const SizedBox(height: 8),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final query in _recentSearches)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: TvFocusable(
                        semanticLabel: 'Search $query again',
                        borderRadius: 999,
                        onSelect: () => _searchRecent(query),
                        child: GestureDetector(
                          onTap: () => _searchRecent(query),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.surfaceContainerLow,
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: AppColors.outlineVariant,
                              ),
                            ),
                            child: Text(
                              query,
                              style: AppTheme.metadata
                                  .copyWith(color: AppColors.white),
                            ),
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
    );
  }

  /// Ask the platform IME to appear. Only used off TV: a remote has no IME to
  /// press, so there the [TvKeyboard] below serves instead.
  void _showSystemKeyboard() {
    if (!mounted) return;
    unawaited(
      SystemChannels.textInput.invokeMethod<void>('TextInput.show').catchError(
            (_) {},
          ),
    );
  }

  void _hideSystemKeyboard() {
    if (!mounted) return;
    unawaited(
      SystemChannels.textInput.invokeMethod<void>('TextInput.hide').catchError(
            (_) {},
          ),
    );
  }

  /// Opens the in-app D-pad keyboard. The overlay takes the ring itself once it
  /// mounts, which is what releases the field: with the field no longer the
  /// primary focus, the app's direction bindings stop steering the page and the
  /// remote's keys land on the keyboard instead.
  void _openTvKeyboard() {
    if (_isEditing) return;
    _cancelResultFocus();
    setState(() => _isEditing = true);
  }

  /// Remote Back / Escape, or the overlay's own dismiss: close and hand the
  /// ring back to the field so the next press reopens the keyboard.
  void _closeTvKeyboard() {
    if (!_isEditing) return;
    // One Back press reaches us twice on Android TV: the keyboard's own key
    // handler AND the route's PopScope both fire for the same press. Stamp the
    // dismissal so the PopScope pass — which rebuilds with the keyboard already
    // gone — doesn't follow through and clear the query the user was typing.
    _keyboardDismissedAt = DateTime.now();
    _cancelResultFocus();
    // The keyboard owns a nested FocusScope. Removing it and requesting
    // focus on the TextField in the same frame can race scope teardown: the
    // request is accepted before the old scope has finished handing focus
    // back, leaving the page with no visible focus target.
    final keyboardFocus = FocusManager.instance.primaryFocus;
    setState(() => _isEditing = false);

    // First let the page rebuild and lift ExcludeFocusTraversal; then wait
    // another frame for the keyboard FocusScope and its focused key to detach.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _isEditing || _searchFocusNode.context == null) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _isEditing || _searchFocusNode.context == null) return;

        final current = FocusManager.instance.primaryFocus;
        final focusWasLostWithKeyboard = current == null ||
            identical(current, FocusManager.instance.rootScope) ||
            current.context == null ||
            identical(current, keyboardFocus);

        // Do not steal focus if the user has already moved to another live
        // control while the keyboard was closing.
        if (focusWasLostWithKeyboard) {
          _searchFocusNode.requestFocus();
        }
      });
    });
  }

  /// The overlay's Search key: commit and close.
  void _submitTvSearch() {
    final query = _searchController.text.trim();
    setState(() => _isEditing = false);
    context.read<MovieProvider>().search(query);
    if (query.isNotEmpty) unawaited(_rememberSearch(query));
    _focusFirstResult();
  }

  /// Hands the ring to the first result once the grid holds the new search.
  ///
  /// [MovieProvider.search] debounces (~400ms) and then hits the network, so the
  /// results are not on screen the frame after the keyboard closes. Poll for
  /// the first card to mount and take the ring then, with a deadline as the
  /// backstop; if nothing arrives (an empty result set) the field keeps it so
  /// the remote is never left with nothing focused.
  void _focusFirstResult() {
    _resultFocusWait?.cancel();
    var waited = Duration.zero;
    const step = Duration(milliseconds: 100);
    const deadline = Duration(seconds: 3);
    _resultFocusWait = Timer.periodic(step, (timer) {
      waited += step;
      if (!mounted) {
        timer.cancel();
        return;
      }
      // Only move the ring if it is still where the submit left it — on the
      // field or nowhere. If the user already walked off, leave them alone.
      final current = FocusManager.instance.primaryFocus;
      final stillOurs = current == null ||
          identical(current, _searchFocusNode) ||
          identical(current, _firstResultNode);
      if (_firstResultNode.context != null && stillOurs) {
        timer.cancel();
        _firstResultNode.requestFocus();
        return;
      }
      if (waited >= deadline) {
        timer.cancel();
        if (stillOurs) _searchFocusNode.requestFocus();
      }
    });
  }

  /// Abandons a pending result-focus wait — the ring is being placed elsewhere
  /// (the keyboard reopened, or the remote chose where to go).
  void _cancelResultFocus() {
    _resultFocusWait?.cancel();
    _resultFocusWait = null;
  }

  /// Back-with-active-query: drop the search and return to the catalogue
  /// rather than leaving the screen entirely.
  void _clearSearch() {
    _cancelResultFocus();
    setState(() {
      _query = '';
      _searchController.clear();
    });
    context.read<MovieProvider>().search('');
  }

  /// Replaces the query and re-runs the search. The controller is driven by
  /// hand (the field is read-only on TV), so this is the one place a keystroke
  /// turns into a search.
  void _setQuery(String value) {
    _searchController.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
    setState(() => _query = value);
    context.read<MovieProvider>().search(value);
  }

  void _appendCharacter(String char) =>
      _setQuery(_searchController.text + char);

  void _backspace() {
    final text = _searchController.text;
    if (text.isEmpty) return;
    _setQuery(text.substring(0, text.length - 1));
  }

  /// Keys that stand in for a remote's OK button.
  static bool _isActivate(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.select ||
      key == LogicalKeyboardKey.enter ||
      key == LogicalKeyboardKey.numpadEnter ||
      key == LogicalKeyboardKey.gameButtonA;

  static bool _isDirection(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.arrowUp ||
      key == LogicalKeyboardKey.arrowDown ||
      key == LogicalKeyboardKey.arrowLeft ||
      key == LogicalKeyboardKey.arrowRight;

  /// Keeps the field reachable with a remote without stealing the D-pad from
  /// the in-app keyboard.
  KeyEventResult _onSearchArrow(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }

    // ── Text entry is active ────────────────────────────────────────────────
    // On TV the in-app keyboard owns the ring here, so this only runs on a
    // phone or desktop, where the platform IME is up and the D-pad must not
    // walk the page out from under the caret.
    if (_isEditing) {
      if (event.logicalKey == LogicalKeyboardKey.escape ||
          event.logicalKey == LogicalKeyboardKey.goBack) {
        setState(() => _isEditing = false);
        _hideSystemKeyboard();
        return KeyEventResult.handled;
      }
      if (_isDirection(event.logicalKey)) return KeyEventResult.handled;
      // Enter commits the IME key or submits the search; leave it for the
      // text field / platform.
      if (_isActivate(event.logicalKey)) {
        return KeyEventResult.skipRemainingHandlers;
      }
      return KeyEventResult.ignored;
    }

    // ── Browsing with the D-pad ─────────────────────────────────────────────
    // Pressing OK opens text entry.
    if (_isActivate(event.logicalKey)) {
      if (_remoteTextEntry) {
        _openTvKeyboard();
      } else {
        setState(() => _isEditing = true);
        _showSystemKeyboard();
      }
      return KeyEventResult.handled;
    }

    // A TV box with a keyboard attached: the field is read-only on TV (so no
    // IME opens over the D-pad), so printable keys are typed in from here.
    if (_remoteTextEntry && event is KeyDownEvent) {
      final char = event.character;
      if (char != null &&
          char.length == 1 &&
          char.codeUnitAt(0) >= 0x20 &&
          char.codeUnitAt(0) != 0x7f) {
        _appendCharacter(char);
        return KeyEventResult.handled;
      }
    }

    final direction = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => TraversalDirection.up,
      LogicalKeyboardKey.arrowDown => TraversalDirection.down,
      LogicalKeyboardKey.arrowLeft => TraversalDirection.left,
      LogicalKeyboardKey.arrowRight => TraversalDirection.right,
      _ => null,
    };
    if (direction == null) return KeyEventResult.ignored;

    // A focused text field swallows the arrows for caret movement: the
    // framework's text-editing shortcuts sit closer to the field than the app's
    // directional bindings, so the global DirectionalFocusIntent never sees the
    // press and the ring is stranded on the field. On TV the field is a plain
    // stop on the ladder exactly like a card, so drive the traversal ourselves.
    if (!_remoteTextEntry &&
        (direction == TraversalDirection.left ||
            direction == TraversalDirection.right)) {
      // Off a TV, left/right stay with the caret while there is text to walk
      // through.
      final text = _searchController.text;
      final selection = _searchController.selection;
      final atEdge = text.isEmpty ||
          (direction == TraversalDirection.left
              ? !selection.isValid || selection.baseOffset <= 0
              : !selection.isValid || selection.baseOffset >= text.length);
      if (!atEdge) return KeyEventResult.ignored;
    }

    final policy =
        FocusTraversalGroup.maybeOf(context) ?? ReadingOrderTraversalPolicy();
    policy.inDirection(node, direction);
    return KeyEventResult.handled;
  }

  static const Set<String> _specialCategories = {'All', 'Movies', 'TV Shows'};
  bool get _isGenreCategory => !_specialCategories.contains(_activeCategory);

  final Map<String, FocusNode> _categoryNodes = {};

  FocusNode _categoryNode(String category) => _categoryNodes.putIfAbsent(
      category, () => FocusNode(debugLabel: 'Category $category'));

  /// [fromGrid] means the ring is currently on a genre card that this very
  /// selection unmounts. Focus that dies with its widget leaves the remote with
  /// no highlight at all, so hand it to the chip that took the grid's place.
  void _selectCategory(String category, {bool fromGrid = false}) {
    setState(() {
      _activeCategory = category;
      _query = '';
      _searchController.clear();
    });
    final provider = context.read<MovieProvider>();
    provider.search('');
    if (_specialCategories.contains(category)) {
      provider.clearGenre();
    } else {
      provider.loadGenre(category);
    }
    if (!fromGrid) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _categoryNode(category).requestFocus();
    });
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    if (pos.pixels >= pos.maxScrollExtent - 500) {
      _maybeLoadMore();
    }
  }

  void _maybeLoadMore() {
    if (!mounted) return;
    final provider = context.read<MovieProvider>();
    if (_query.trim().isNotEmpty) {
      provider.loadMoreSearch();
    } else if (_isGenreCategory) {
      provider.loadMoreGenre();
    } else {
      provider.loadMoreExplore(_activeCategory);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _resultFocusWait?.cancel();
    _searchFocusNode.dispose();
    _firstResultNode.dispose();
    _searchController.dispose();
    for (final node in _categoryNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  List<Movie> get _filteredMovies {
    final provider = context.watch<MovieProvider>();

    // Genre categories use the live TMDB discover feed, which works
    // without Trakt auth. The client-filtered catalog below is the
    // fallback while discover is loading or empty.
    if (_query.isEmpty &&
        _isGenreCategory &&
        provider.genreResults.isNotEmpty) {
      return provider.genreResults;
    }

    List<Movie> base;
    if (_query.isNotEmpty && provider.searchResults.isNotEmpty) {
      base = provider.searchResults;
    } else {
      // Gather the catalogue from the home feeds, deduplicated by ID. When
      // offline these are the cached rows, so browse keeps working.
      final Set<String> seenIds = {};
      final List<Movie> combined = [];
      void addAll(Iterable<Movie> list) {
        for (final m in list) {
          if (seenIds.add(m.id)) {
            combined.add(m);
          }
        }
      }

      addAll(provider.trending);
      addAll(provider.popular);
      addAll(provider.topRated);
      addAll(provider.nowPlaying);
      addAll(provider.featured);
      addAll(provider.popularTV);
      addAll(provider.trendingTV);
      if (_specialCategories.contains(_activeCategory)) {
        addAll(provider.exploreExtrasFor(_activeCategory));
      }

      if (_query.trim().isEmpty) {
        base = combined;
      } else {
        final q = _query.toLowerCase().trim();
        base = combined.where((m) {
          return m.title.toLowerCase().contains(q) ||
              m.genres.any((g) => g.toLowerCase().contains(q));
        }).toList();
      }
    }

    // Apply category filter
    if (_activeCategory == 'All') {
      return base;
    } else if (_activeCategory == 'Movies') {
      return base.where((m) => !m.isTV).toList();
    } else if (_activeCategory == 'TV Shows') {
      return base.where((m) => m.isTV).toList();
    } else {
      return base
          .where((m) => m.genres
              .any((g) => g.toLowerCase() == _activeCategory.toLowerCase()))
          .toList();
    }
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<MovieProvider>();
    final metrics = ScreenMetrics.of(context);
    // A remote's OK arrives as a key press no IME can be handed, so anywhere
    // the D-pad is the input — the couch layout, or any hardware the platform
    // calls a TV even under the phone layout — text entry is served in-tree.
    _remoteTextEntry = metrics.couch || nativeTvDetected;
    final tvKeyboardOpen = _isEditing && _remoteTextEntry;
    final hasQuery = _query.trim().isNotEmpty;
    final movies = _filteredMovies;
    final showGenreGrid = _query.isEmpty && _activeCategory == 'All';
    final isLoadingGenre = provider.isLoadingGenre && movies.isEmpty;
    final isLoadingMore = _query.trim().isNotEmpty
        ? provider.isLoadingMoreSearch
        : (_isGenreCategory
            ? provider.isLoadingMoreGenre
            : provider.isLoadingMoreExplore);

    return PopScope(
      // Back steps down one level at a time instead of jumping straight out:
      // first it closes the in-app keyboard, then it clears an active search,
      // and only a third press leaves the screen. Without this a remote's
      // Back arrives as a platform pop the keyboard can't claim and the whole
      // route pops home in one press.
      canPop: !tvKeyboardOpen && !hasQuery,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (tvKeyboardOpen) {
          _closeTvKeyboard();
        } else if (hasQuery) {
          // The keyboard's key handler may already have consumed this same
          // Back press (see _keyboardDismissedAt) — don't clear the query on
          // the second helping.
          final dismissedAt = _keyboardDismissedAt;
          final justDismissed = dismissedAt != null &&
              DateTime.now().difference(dismissedAt) <
                  const Duration(milliseconds: 600);
          if (!justDismissed) _clearSearch();
        }
      },
      child: Scaffold(
        backgroundColor: AppColors.background,
        body: Stack(
          children: [
            // While the in-app keyboard is up the page is out of the D-pad's
            // reach, so no arrow can walk the ring out from under the keys.
            ExcludeFocusTraversal(
              excluding: tvKeyboardOpen,
              child: CustomScrollView(
                controller: _scrollController,
                // Directional focus only reaches children that are already built,
                // so TV layout keeps the rows further down the page alive.
                scrollCacheExtent: ScrollCacheExtent.pixels(
                  context.select((SettingsService s) => s.useTvLayout)
                      ? 1500
                      : 250,
                ),
                slivers: [
                  _buildSearchHeader(),
                  if (_query.trim().isEmpty && _recentSearches.isNotEmpty)
                    _buildRecentSearches(),
                  SliverPersistentHeader(
                    pinned: true,
                    delegate: StickyFilterHeaderDelegate(
                      child: TvChrome(child: _buildCategories()),
                    ),
                  ),
                  if (showGenreGrid && !metrics.couch) ..._genreGridSlivers(),
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
                      child: Row(
                        children: [
                          Text(
                            _query.isNotEmpty
                                ? 'Search Results'
                                : (_activeCategory != 'All'
                                    ? _activeCategory
                                    : 'Explore Catalog'),
                            style: AppTheme.sectionTitle.copyWith(fontSize: 18),
                          ),
                          const Spacer(),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: AppColors.surfaceContainerHigh,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              '${movies.length} titles',
                              style: AppTheme.metadata.copyWith(
                                color: AppColors.primaryLight,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (movies.isEmpty)
                    SliverToBoxAdapter(
                      child: isLoadingGenre
                          ? const Padding(
                              padding: EdgeInsets.symmetric(vertical: 64),
                              child: Center(
                                child: CircularProgressIndicator(
                                    color: AppColors.primary),
                              ),
                            )
                          : Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 24, vertical: 48),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(Icons.movie_filter_rounded,
                                      size: 56,
                                      color: AppColors.outlineVariant),
                                  const SizedBox(height: 16),
                                  Text(
                                    'No matching titles found',
                                    style: AppTheme.cardTitle
                                        .copyWith(color: Colors.white70),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    'Try adjusting your search query or choosing another category.',
                                    textAlign: TextAlign.center,
                                    style: AppTheme.metadata.copyWith(
                                        color: AppColors.onSurfaceVariant),
                                  ),
                                ],
                              ),
                            ),
                    )
                  else
                    SliverPadding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      sliver: SliverGrid(
                        delegate: SliverChildBuilderDelegate(
                          (_, i) {
                            if (i >= movies.length - 6) {
                              WidgetsBinding.instance.addPostFrameCallback(
                                (_) => _maybeLoadMore(),
                              );
                            }
                            return _SearchResultCard(
                              movie: movies[i],
                              focusNode: i == 0 ? _firstResultNode : null,
                              onOpen: () {
                                final q = _query.trim();
                                if (q.isNotEmpty) unawaited(_rememberSearch(q));
                              },
                            );
                          },
                          childCount: movies.length,
                        ),
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: metrics.posterColumns,
                          childAspectRatio: metrics.posterAspectRatio,
                          crossAxisSpacing: 12,
                          mainAxisSpacing: 12,
                        ),
                      ),
                    ),
                  if (showGenreGrid && metrics.couch) ..._genreGridSlivers(),
                  if (isLoadingMore)
                    const SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.symmetric(vertical: 24),
                        child: Center(
                          child: SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.5,
                              color: AppColors.primaryLight,
                            ),
                          ),
                        ),
                      ),
                    ),
                  const SliverToBoxAdapter(child: SizedBox(height: 100)),
                ],
              ),
            ),
            if (tvKeyboardOpen)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: TvKeyboard(
                  text: _searchController.text,
                  onCharacter: _appendCharacter,
                  onBackspace: _backspace,
                  onClear: () => _setQuery(''),
                  onSubmit: _submitTvSearch,
                  onDismiss: _closeTvKeyboard,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildSearchHeader() {
    // The ring is inside the in-app keyboard while it is open, so the field
    // reads as unfocused; keep it lit so the query it is building is obvious.
    final fieldActive = _searchFocusNode.hasFocus || _tvEntryActive;
    return SliverAppBar(
      pinned: true,
      floating: false,
      snap: false,
      primary: true,
      // The circle button in [title] is the only one. Leaving the implied
      // leading on stacks a second chevron next to it.
      automaticallyImplyLeading: false,
      backgroundColor: AppColors.background.withValues(alpha: 0.94),
      surfaceTintColor: AppColors.surfaceContainerHigh,
      scrolledUnderElevation: 8,
      shadowColor: Colors.black.withValues(alpha: 0.6),
      toolbarHeight: 76,
      titleSpacing: 0,
      title: TvChrome(
        // This app bar is pinned, so the search field must remain in the
        // traversal tree even after the Explore list scrolls.
        excludeWhenScrolled: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Row(
            children: [
              if (Navigator.canPop(context)) ...[
                TvFocusable(
                  onSelect: () => Navigator.pop(context),
                  semanticLabel: 'Back',
                  scale: 1.1,
                  borderRadius: 16,
                  child: GestureDetector(
                    onTap: () => Navigator.pop(context),
                    child: Container(
                      width: 32,
                      height: 32,
                      margin: const EdgeInsets.only(right: 10),
                      decoration: const BoxDecoration(
                        color: AppColors.surfaceContainerLow,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.arrow_back_rounded,
                          color: AppColors.white, size: 18),
                    ),
                  ),
                ),
              ],
              Expanded(
                child: Container(
                  height: 44,
                  decoration: BoxDecoration(
                    color: AppColors.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: fieldActive
                          ? (_isEditing ? AppColors.secondary : AppColors.white)
                          : _query.isNotEmpty
                              ? AppColors.primary
                              : Colors.transparent,
                      width: fieldActive ? 3 : 2,
                    ),
                  ),
                  child: Row(
                    children: [
                      const SizedBox(width: 16),
                      const Icon(Icons.search_rounded,
                          color: AppColors.onSurfaceVariant, size: 20),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: _searchController,
                          focusNode: _searchFocusNode,
                          textInputAction: TextInputAction.search,
                          // On TV the in-app keyboard types for the field, and
                          // a read-only field is what keeps the platform IME
                          // from opening over it and eating the D-pad.
                          readOnly: _remoteTextEntry,
                          onTap: () {
                            if (_remoteTextEntry) {
                              _openTvKeyboard();
                            } else {
                              if (!_isEditing) {
                                setState(() => _isEditing = true);
                              }
                              _showSystemKeyboard();
                            }
                          },
                          onSubmitted: (v) {
                            setState(() => _isEditing = false);
                            _hideSystemKeyboard();
                            context.read<MovieProvider>().search(v);
                            unawaited(_rememberSearch(v));
                          },
                          onChanged: (v) {
                            setState(() => _query = v);
                            context.read<MovieProvider>().search(v);
                          },
                          style: AppTheme.metadata
                              .copyWith(color: AppColors.white),
                          decoration: InputDecoration(
                            hintText: 'Search movies, shows, genres...',
                            hintStyle: AppTheme.metadata,
                            border: InputBorder.none,
                            isDense: true,
                          ),
                        ),
                      ),
                      if (_query.isNotEmpty)
                        TvFocusable(
                          semanticLabel: 'Clear search',
                          borderRadius: 999,
                          onSelect: () {
                            _searchController.clear();
                            setState(() => _query = '');
                            context.read<MovieProvider>().search('');
                          },
                          child: GestureDetector(
                            onTap: () {
                              _searchController.clear();
                              setState(() => _query = '');
                              context.read<MovieProvider>().search('');
                            },
                            child: Padding(
                              padding: const EdgeInsets.only(right: 12),
                              child: Container(
                                width: 20,
                                height: 20,
                                decoration: const BoxDecoration(
                                  color: AppColors.outlineVariant,
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(Icons.close,
                                    size: 12, color: AppColors.white),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCategories() {
    return SizedBox(
      height: 40,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        // Directional traversal only reaches built children, and a genre card
        // hands the ring to a chip that may be far off to the right — so keep
        // the whole short list alive.
        scrollCacheExtent: const ScrollCacheExtent.pixels(2000),
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: _categories.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (_, i) => TvFocusable(
          focusNode: _categoryNode(_categories[i]),
          onSelect: () => _selectCategory(_categories[i]),
          semanticLabel: _categories[i],
          scale: 1.06,
          borderRadius: 20,
          child: FilterChipWidget(
            label: _categories[i],
            isActive: _activeCategory == _categories[i],
            onTap: () => _selectCategory(_categories[i]),
          ),
        ),
      ),
    );
  }

  /// Genre cards as slivers of the page, not as a nested GridView: directional
  /// focus only hops between nodes that share the focused node's vertical
  /// Scrollable, so a second scrollable here hides the whole grid from the
  /// remote.
  List<Widget> _genreGridSlivers() {
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
          child: Text('Browse by Genre', style: AppTheme.sectionTitle),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
        sliver: SliverGrid(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: ScreenMetrics.of(context).genreColumns,
            childAspectRatio: 2.5,
            crossAxisSpacing: 12,
            mainAxisSpacing: 12,
          ),
          delegate: SliverChildBuilderDelegate(
            (_, i) {
              final g = _genres[i];
              return TvFocusable(
                onSelect: () =>
                    _selectCategory(g['name'] as String, fromGrid: true),
                semanticLabel: g['name'] as String,
                child: _GenreCard(
                  name: g['name'] as String,
                  icon: g['icon'] as IconData,
                  color: g['color'] as Color,
                  onTap: () => _selectCategory(g['name'] as String),
                ),
              );
            },
            childCount: _genres.length,
          ),
        ),
      ),
    ];
  }
}

class _GenreCard extends StatelessWidget {
  final String name;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;

  const _GenreCard({
    required this.name,
    required this.icon,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [
              color.withValues(alpha: 0.3),
              color.withValues(alpha: 0.1)
            ],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: color.withValues(alpha: 0.3), width: 1),
        ),
        child: Row(
          children: [
            const SizedBox(width: 16),
            Icon(icon, color: color, size: 20),
            const SizedBox(width: 8),
            Text(
              name,
              style: AppTheme.cardTitle.copyWith(color: AppColors.white),
            ),
          ],
        ),
      ),
    )
        .animate()
        .fadeIn(delay: const Duration(milliseconds: 50 * 0))
        .slideY(begin: 0.1, end: 0);
  }
}

class _SearchResultCard extends StatelessWidget {
  final Movie movie;
  final VoidCallback? onOpen;

  /// Caller-owned node so the screen can drop the ring on the first result the
  /// moment a remote commits a search.
  final FocusNode? focusNode;

  const _SearchResultCard({required this.movie, this.onOpen, this.focusNode});

  @override
  Widget build(BuildContext context) {
    void open() {
      HapticFeedback.selectionClick();
      onOpen?.call();
      context.read<LibraryService>().addToHistory(movie);
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => MovieDetailScreen(movie: movie),
        ),
      );
    }

    return TvFocusable(
      onSelect: open,
      semanticLabel: movie.title,
      focusNode: focusNode,
      scale: 1.04,
      showFocusRing: false,
      child: Container(
        decoration: BoxDecoration(
          color: AppColors.surfaceContainerLow,
          borderRadius: BorderRadius.circular(16),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            canRequestFocus: false,
            borderRadius: BorderRadius.circular(16),
            onTap: open,
            child: Stack(
              fit: StackFit.expand,
              children: [
                CineArtwork(
                  imageUrl: movie.imageUrl,
                  fallbackUrl: movie.backdropUrl,
                  fit: BoxFit.cover,
                  title: movie.title,
                ),
                // Gradient overlay
                Container(
                  decoration: const BoxDecoration(
                    gradient: AppColors.posterGradient,
                  ),
                ),
                // TV Series badge
                if (movie.isTV)
                  Positioned(
                    top: 8,
                    left: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 3),
                      decoration: BoxDecoration(
                        color: AppColors.secondary,
                        borderRadius: BorderRadius.circular(6),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.4),
                            blurRadius: 4,
                          ),
                        ],
                      ),
                      child: const Text(
                        'TV SERIES',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 9,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ),
                  ),
                // Metadata overlay
                Positioned(
                  bottom: 10,
                  left: 10,
                  right: 10,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        movie.title,
                        style: AppTheme.cardTitle.copyWith(fontSize: 13),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${movie.genreString}${movie.duration.isNotEmpty ? ' • ${movie.duration}' : ''}',
                        style: AppTheme.metadata.copyWith(fontSize: 10),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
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
