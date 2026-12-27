import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/movie.dart';
import '../models/profile.dart';
import 'trakt_service.dart';
import 'tmdb_service.dart';

/// Manages user's personal library: watchlist, favorites, and watch history.
/// Storage is scoped per local profile so each profile in the app has its
/// own independent lists.
class LibraryService extends ChangeNotifier {
  SharedPreferences? _prefs;
  String _profileId = 'default';

  // ── Watchlist ─────────────────────────────────────────────────────────────
  List<Movie> _watchlist = [];
  List<Movie> get watchlist => _watchlist;
  bool get hasWatchlist => _watchlist.isNotEmpty;

  // ── Favorites ─────────────────────────────────────────────────────────────
  List<Movie> _favorites = [];
  List<Movie> get favorites => _favorites;
  bool get hasFavorites => _favorites.isNotEmpty;

  // ── Watch History ─────────────────────────────────────────────────────────
  List<Movie> _history = [];
  List<Movie> get history => _history;
  bool get hasHistory => _history.isNotEmpty;

  static const double watchedThreshold = 0.90;

  // ── Continue Watching (with progress) ───────────────────────────────────────
  List<Movie> _continueWatching = [];
  List<Movie> get continueWatching => _continueWatching;
  bool get hasContinueWatching => _continueWatching.isNotEmpty;
  final Map<String, int> _traktPlaybackIds = {};

  // ── Per-item Watched & Episode Progress ─────────────────────────────────────
  Set<String> _watchedKeys = {};
  Map<String, double> _episodeProgress = {};

  // Playback checkpoints update memory immediately, but persistence is
  // coalesced so the player timer never serializes both library collections
  // on every checkpoint. A forced flush is used on player exit/source change.
  Timer? _progressSaveTimer;
  Future<void> _progressSaveQueue = Future<void>.value();
  bool _progressSavePending = false;
  bool _episodeProgressDirty = false;
  static const Duration _progressSaveDebounce = Duration(seconds: 2);

  String _key(String suffix) => 'library_${_profileId}_$suffix';

  /// Mirrors local watchlist mutations to Trakt. Installed by `main` so this
  /// service stays free of auth/settings dependencies.
  Future<void> Function(Movie movie, {required bool added})? onWatchlistChanged;

  /// Removes a paused Trakt playback item when the user dismisses it from
  /// Continue Watching. Installed by `main`.
  Future<void> Function(int playbackId)? onPlaybackRemoved;

  /// Mirrors a local history removal to Trakt when watch-history sync is on.
  Future<void> Function(Movie movie)? onHistoryRemoved;

  Future<void> _mirrorWatchlistChange(Movie movie, bool added) async {
    try {
      await onWatchlistChanged?.call(movie, added: added);
    } catch (_) {
      // Trakt mirroring is best-effort; the local list is the source of truth.
    }
  }

  Future<void> initialize({String profileId = 'default'}) async {
    _prefs = await SharedPreferences.getInstance();
    _profileId = profileId;
    await _loadAll();
  }

  /// Rebind the service to a different profile and reload its lists.
  /// Called when the user switches profiles.
  Future<void> bindToProfile(String profileId) async {
    if (_profileId == profileId) return;
    _profileId = profileId;
    _watchlist = [];
    _favorites = [];
    _history = [];
    _continueWatching = [];
    _traktPlaybackIds.clear();
    _watchedKeys = {};
    _episodeProgress = {};
    await _loadAll();
  }

  Future<void> _loadAll() async {
    final p = _prefs;
    if (p == null) return;

    _watchlist = _readList(p.getString(_key('watchlist')));
    _favorites = _readList(p.getString(_key('favorites')));
    _history = _readList(p.getString(_key('history')));
    _continueWatching = _readList(p.getString(_key('continue_watching')));
    _watchedKeys =
        (p.getStringList(_key('watched_items')) ?? const <String>[]).toSet();
    _episodeProgress = _readProgressMap(p.getString(_key('episode_progress')));

    // Collapse any legacy per-episode duplicates so Continue Watching holds
    // at most one card per series (keeping the most recent entry).
    if (_dedupeContinueWatching()) {
      await _saveContinueWatching();
    }

    notifyListeners();
  }

  Map<String, double> _readProgressMap(String? raw) {
    if (raw == null || raw.trim().isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final out = <String, double>{};
      decoded.forEach((k, v) {
        if (k is String && v is num) {
          out[k] = v.toDouble().clamp(0.0, 1.0);
        }
      });
      return out;
    } catch (_) {
      return {};
    }
  }

  bool _dedupeContinueWatching() {
    if (_continueWatching.length <= 1) return false;
    final deduped = <Movie>[];
    for (final item in _continueWatching) {
      if (!deduped.any((existing) => _sameShowIdentity(existing, item))) {
        deduped.add(item);
      }
    }
    if (deduped.length == _continueWatching.length) return false;
    _continueWatching = deduped;
    return true;
  }

  static bool _sameTitle(Movie a, Movie b) {
    if (a.isTV != b.isTV) return false;
    if (a.id.isNotEmpty && a.id == b.id) return true;
    if (a.tmdbId > 0 && a.tmdbId == b.tmdbId) return true;
    if (a.imdbId != null && a.imdbId!.isNotEmpty && a.imdbId == b.imdbId) {
      return true;
    }
    final ta = a.title.trim().toLowerCase();
    final tb = b.title.trim().toLowerCase();
    if (ta.isNotEmpty && ta == tb && (a.tmdbId == 0 || b.tmdbId == 0)) {
      return true;
    }
    return false;
  }

  static String _titleKey(Movie m) {
    final kind = m.isTV ? 'tv' : 'mv';
    if (m.tmdbId > 0) return '$kind:tmdb:${m.tmdbId}';
    if (m.id.isNotEmpty) return '$kind:id:${m.id}';
    final imdb = m.imdbId;
    if (imdb != null && imdb.isNotEmpty) return '$kind:imdb:$imdb';
    return '$kind:title:${m.title.trim().toLowerCase()}';
  }

  /// Identity match that ignores the TV/film flag. Guards the legacy case
  /// where a show was recorded — and scrobbled to Trakt — as a movie, so the
  /// series card still replaces it and the viewer keeps one card per series.
  ///
  /// When the kinds differ it also requires the titles to agree, because a
  /// film and an unrelated show can share the same numeric TMDB id.
  static bool _sameShowIdentity(Movie a, Movie b) {
    if (a.isTV == b.isTV) return _sameTitle(a, b);
    final ta = a.title.trim().toLowerCase();
    final tb = b.title.trim().toLowerCase();
    if (ta.isEmpty || ta != tb) return false;
    if (a.id.isNotEmpty && a.id == b.id) return true;
    if (a.tmdbId > 0 && a.tmdbId == b.tmdbId) return true;
    if (a.imdbId != null && a.imdbId!.isNotEmpty && a.imdbId == b.imdbId) {
      return true;
    }
    return false;
  }

  static bool _sameEpisode(Movie a, Movie b) {
    if (!_sameTitle(a, b)) return false;
    if (a is TVShow && b is TVShow) {
      return a.season == b.season && a.episode == b.episode;
    }
    return true;
  }

  List<Movie> _readList(String? raw) {
    if (raw == null || raw.trim().isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      final result = <Movie>[];
      for (final j in decoded) {
        if (j is Map<String, dynamic>) {
          try {
            result.add(Movie.fromJson(j));
          } catch (e) {
            debugPrint('[LibraryService] Corrupt item skipped: $e');
          }
        }
      }
      return result;
    } catch (_) {
      return [];
    }
  }

  Future<void> _saveWatchlist() async {
    await _prefs?.setString(
      _key('watchlist'),
      jsonEncode(_watchlist.map((m) => m.toJson()).toList()),
    );
  }

  Future<void> _saveFavorites() async {
    await _prefs?.setString(
      _key('favorites'),
      jsonEncode(_favorites.map((m) => m.toJson()).toList()),
    );
  }

  Future<void> _saveHistory() async {
    await _prefs?.setString(
      _key('history'),
      jsonEncode(_history.map((m) => m.toJson()).toList()),
    );
  }

  Future<void> _saveContinueWatching() async {
    await _prefs?.setString(
      _key('continue_watching'),
      jsonEncode(_continueWatching.map((m) => m.toJson()).toList()),
    );
  }

  Future<void> _saveWatchedKeys() async {
    await _prefs?.setStringList(_key('watched_items'), _watchedKeys.toList());
  }

  Future<void> _saveEpisodeProgress() async {
    await _prefs?.setString(
      _key('episode_progress'),
      jsonEncode(_episodeProgress),
    );
  }

  List<String> _identityTokens(Movie movie) {
    final tokens = <String>[];
    if (movie.id.isNotEmpty && movie.id != '0') tokens.add(movie.id);
    if (movie.tmdbId > 0) {
      final t = '${movie.tmdbId}';
      if (!tokens.contains(t)) tokens.add(t);
    }
    return tokens;
  }

  List<String> _watchedTokensFor(Movie movie, {int? season, int? episode}) {
    final ids = _identityTokens(movie);
    if (season != null && episode != null) {
      return [for (final id in ids) 'tv:$id:s${season}e$episode'];
    }
    if (!movie.isTV) {
      return [for (final id in ids) 'm:$id'];
    }
    return const [];
  }

  /// The most recent episode of [movie]'s series the viewer has started, or
  /// null when nothing is in progress. Lets a series launched without an
  /// explicit episode resume where it was left instead of playing the pilot
  /// while the player records the show as if it were a film.
  TVShow? lastWatchedEpisodeFor(Movie movie) {
    bool sameShow(Movie m) =>
        (movie.id.isNotEmpty && m.id == movie.id) ||
        (movie.tmdbId > 0 && m.tmdbId == movie.tmdbId) ||
        (movie.title.isNotEmpty && m.title == movie.title);
    for (final m in [..._continueWatching, ..._history]) {
      if (m is TVShow && sameShow(m) && m.episode > 0) return m;
    }
    return null;
  }

  // ── Watchlist methods ───────────────────────────────────────────────────────

  bool isInWatchlist(Movie movie) {
    return _watchlist.any((m) => m.id == movie.id);
  }

  Future<void> addToWatchlist(Movie movie) async {
    if (!isInWatchlist(movie)) {
      _watchlist.add(movie);
      await _saveWatchlist();
      notifyListeners();
      unawaited(_mirrorWatchlistChange(movie, true));
    }
  }

  Future<void> removeFromWatchlist(Movie movie) async {
    final wasListed = isInWatchlist(movie);
    _watchlist.removeWhere((m) => m.id == movie.id);
    await _saveWatchlist();
    notifyListeners();
    if (wasListed) unawaited(_mirrorWatchlistChange(movie, false));
  }

  Future<void> toggleWatchlist(Movie movie) async {
    if (isInWatchlist(movie)) {
      await removeFromWatchlist(movie);
    } else {
      await addToWatchlist(movie);
    }
  }

  // ── Favorites methods ───────────────────────────────────────────────────────

  bool isFavorite(Movie movie) {
    return _favorites.any((m) => m.id == movie.id);
  }

  Future<void> addToFavorites(Movie movie) async {
    if (!isFavorite(movie)) {
      _favorites.add(movie);
      await _saveFavorites();
      notifyListeners();
    }
  }

  Future<void> removeFromFavorites(Movie movie) async {
    _favorites.removeWhere((m) => m.id == movie.id);
    await _saveFavorites();
    notifyListeners();
  }

  Future<void> toggleFavorite(Movie movie) async {
    if (isFavorite(movie)) {
      await removeFromFavorites(movie);
    } else {
      await addToFavorites(movie);
    }
  }

  // ── History methods ──────────────────────────────────────────────────────────

  Future<void> addToHistory(Movie movie) async {
    _history.removeWhere((m) {
      if (movie is TVShow && m is TVShow) {
        final sameId = (m.id.isNotEmpty && m.id == movie.id) ||
            (movie.tmdbId > 0 && m.tmdbId == movie.tmdbId);
        return sameId && m.season == movie.season && m.episode == movie.episode;
      }
      return (m.id.isNotEmpty && m.id == movie.id) ||
          (movie.tmdbId > 0 && m.tmdbId == movie.tmdbId);
    });
    _history.insert(0, movie);
    if (_history.length > 50) {
      _history = _history.sublist(0, 50);
    }
    await _saveHistory();
    notifyListeners();
  }

  Future<void> clearHistory() async {
    _history.clear();
    await _saveHistory();
    notifyListeners();
  }

  bool isInHistory(Movie movie) =>
      _history.any((m) => _sameTitle(m, movie));

  bool isInContinueWatching(Movie movie) =>
      _continueWatching.any((m) => _sameTitle(m, movie));

  /// Removes a title locally and mirrors the removal to Trakt. For a show,
  /// Trakt removes the show's watched-history entries; Continue Watching is
  /// also cleared so a subsequent sync cannot immediately restore its card.
  Future<void> removeFromHistory(Movie movie) async {
    final before = _history.length;
    _history.removeWhere((m) => _sameTitle(m, movie));
    if (_history.length != before) {
      await _saveHistory();
    }
    await removeFromContinueWatching(movie);
    try {
      await onHistoryRemoved?.call(movie);
    } catch (_) {
      // Keep the local library responsive if Trakt is temporarily unavailable.
    }
    notifyListeners();
  }

  // ── Continue Watching & Watched methods ────────────────────────────────────

  bool isWatched(Movie movie, {int? season, int? episode}) {
    final tokens = _watchedTokensFor(movie, season: season, episode: episode);
    for (final k in tokens) {
      if (_watchedKeys.contains(k)) return true;
    }
    if (season != null && episode != null) {
      for (final k in tokens) {
        if ((_episodeProgress[k] ?? 0.0) >= watchedThreshold) return true;
      }
    }
    if (movie.watchProgress != null &&
        movie.watchProgress! >= watchedThreshold &&
        (season == null ||
            !movie.isTV ||
            (movie is TVShow &&
                movie.season == season &&
                movie.episode == episode))) {
      return true;
    }
    return false;
  }

  Future<void> markWatched(
    Movie movie, {
    int? season,
    int? episode,
  }) async {
    final effSeason = season ?? (movie is TVShow ? movie.season : null);
    final effEpisode = episode ?? (movie is TVShow ? movie.episode : null);
    final tokens =
        _watchedTokensFor(movie, season: effSeason, episode: effEpisode);
    for (final k in tokens) {
      _watchedKeys.add(k);
      if (effSeason != null && effEpisode != null) {
        _episodeProgress[k] = 1.0;
      }
    }

    _continueWatching.removeWhere((m) => _sameEpisode(m, movie));

    await Future.wait([
      _saveWatchedKeys(),
      if (effSeason != null && effEpisode != null) _saveEpisodeProgress(),
      _saveContinueWatching(),
    ]);
    notifyListeners();
  }

  Future<void> updateWatchProgress(
    Movie movie,
    double progress, {
    bool flush = false,
  }) async {
    final clamped = progress.clamp(0.0, 1.0);
    // Keep at most one Continue Watching card per series (latest episode wins)
    // and one card per movie.
    _continueWatching.removeWhere((m) => _sameTitle(m, movie));
    if (movie.isTV) {
      // A show once recorded as a film must not leave a second card behind.
      _continueWatching.removeWhere((m) => _sameShowIdentity(m, movie));
    }
    final updated = movie.withProgress(clamped);
    _continueWatching.insert(0, updated);
    if (_continueWatching.length > 20) {
      _continueWatching = _continueWatching.sublist(0, 20);
    }

    if (movie is TVShow) {
      final tokens = _watchedTokensFor(
        movie,
        season: movie.season,
        episode: movie.episode,
      );
      for (final k in tokens) {
        _episodeProgress[k] = clamped;
      }
      _episodeProgressDirty = true;
    }

    _scheduleProgressPersistence();
    notifyListeners();
    if (flush) await flushWatchProgress();
  }

  void _scheduleProgressPersistence() {
    _progressSavePending = true;
    _progressSaveTimer?.cancel();
    _progressSaveTimer = Timer(_progressSaveDebounce, () {
      unawaited(flushWatchProgress());
    });
  }

  Future<void> flushWatchProgress() {
    _progressSaveTimer?.cancel();
    _progressSaveTimer = null;
    if (!_progressSavePending) return _progressSaveQueue;
    _progressSavePending = false;
    // Serialize one consistent snapshot, then write both keys together.
    final continueWatchingJson =
        jsonEncode(_continueWatching.map((m) => m.toJson()).toList());
    final saveEpisodeProgress = _episodeProgressDirty;
    _episodeProgressDirty = false;
    final episodeProgressJson =
        saveEpisodeProgress ? jsonEncode(_episodeProgress) : null;
    _progressSaveQueue = _progressSaveQueue.then((_) async {
      final prefs = _prefs;
      if (prefs == null) return;
      await prefs.setString(_key('continue_watching'), continueWatchingJson);
      if (saveEpisodeProgress && episodeProgressJson != null) {
        await prefs.setString(_key('episode_progress'), episodeProgressJson);
      }
    });
    return _progressSaveQueue;
  }

  double? getWatchProgress(Movie movie, {int? season, int? episode}) {
    if (season != null && episode != null) {
      final tokens = _watchedTokensFor(movie, season: season, episode: episode);
      for (final k in tokens) {
        final p = _episodeProgress[k];
        if (p != null && p > 0) return p;
      }
      final cwMatch = _continueWatching.where((m) {
        return _sameTitle(m, movie) &&
            m is TVShow &&
            m.season == season &&
            m.episode == episode;
      }).firstOrNull;
      if (cwMatch?.watchProgress != null && cwMatch!.watchProgress! > 0) {
        return cwMatch.watchProgress;
      }
      if (isWatched(movie, season: season, episode: episode)) return 1.0;
      return (movie is TVShow &&
              movie.season == season &&
              movie.episode == episode)
          ? movie.watchProgress
          : null;
    }

    if (movie.watchProgress != null && movie.watchProgress! > 0) {
      return movie.watchProgress;
    }
    final match =
        _continueWatching.where((m) => _sameTitle(m, movie)).firstOrNull;
    if (match?.watchProgress != null && match!.watchProgress! > 0) {
      return match.watchProgress;
    }
    if (!movie.isTV && isWatched(movie)) return 1.0;
    return null;
  }

  Future<void> removeFromContinueWatching(Movie movie) async {
    _continueWatching.removeWhere((m) => _sameTitle(m, movie));
    final playbackId = _traktPlaybackIds.remove(_titleKey(movie));
    await _saveContinueWatching();
    notifyListeners();
    if (playbackId != null) {
      try {
        await onPlaybackRemoved?.call(playbackId);
      } catch (_) {}
    }
  }

  Future<void> clearContinueWatching() async {
    _continueWatching.clear();
    await _saveContinueWatching();
    notifyListeners();
  }

  // ── Sync from Trakt ─────────────────────────────────────────────────────────

  /// Fetches the user's paused watches (`/sync/playback`) and recently watched
  /// shows' next unwatched episodes (`/shows/{id}/progress/watched`) from
  /// Trakt, deduplicates strictly to at most one card per series/movie (newest
  /// activity wins), enriches artwork from local cache or TMDB, and updates
  /// `continueWatching` + history.
  Future<bool> syncFromTrakt(
    String token, {
    bool history = true,
    bool watchlist = false,
    @visibleForTesting
    Future<List<dynamic>> Function(String token)? fetchPlaybackOverride,
    @visibleForTesting
    Future<List<dynamic>> Function(String token)? fetchShowHistoryOverride,
    @visibleForTesting
    Future<List<dynamic>> Function(String token)? fetchMovieHistoryOverride,
    @visibleForTesting
    Future<List<dynamic>> Function(String token)? fetchWatchedMoviesOverride,
    @visibleForTesting
    Future<List<dynamic>> Function(String token)? fetchWatchedShowsOverride,
    @visibleForTesting
    Future<Map<String, dynamic>?> Function(String token, Object showId)?
        fetchShowProgressOverride,
    @visibleForTesting
    Future<Map<String, dynamic>?> Function(int tmdbId, {required bool isTv})?
        fetchTmdbDetailsOverride,
  }) async {
    try {
      if (history) {
        final fetchPlayback = fetchPlaybackOverride ??
            ((t) => TraktService.getPlaybackProgress(t, limit: 40));
        final fetchShowHistory = fetchShowHistoryOverride ??
            ((t) => TraktService.getWatchHistoryShows(t, limit: 100));
        final fetchMovieHistory = fetchMovieHistoryOverride ??
            ((t) => TraktService.getWatchHistory(t, limit: 100));
        final fetchWatchedMovies =
            fetchWatchedMoviesOverride ?? TraktService.getWatchedMovies;
        final fetchWatchedShows =
            fetchWatchedShowsOverride ?? TraktService.getWatchedShows;
        final fetchShowProgress = fetchShowProgressOverride ??
            ((t, id) => TraktService.getShowWatchedProgress(t, id));
        final fetchTmdb = fetchTmdbDetailsOverride ??
            ((id, {required bool isTv}) => isTv
                ? TmdbService.getTVDetails(id)
                : TmdbService.getMovieDetails(id));

        final results = await Future.wait<List<dynamic>>([
          fetchPlayback(token),
          fetchShowHistory(token),
          fetchMovieHistory(token),
          fetchWatchedMovies(token),
          fetchWatchedShows(token),
        ]);
        final playback = results[0];
        final showHistory = results[1];

        final cachedByKey = <String, Movie>{
          for (final m in [..._history, ..._continueWatching])
            if (m.imageUrl.isNotEmpty || m.backdropUrl.isNotEmpty)
              _titleKey(m): m,
        };

        final candidates = <_TraktCwCandidate>[];
        var seq = 0;

        for (final raw in playback) {
          if (raw is! Map) continue;
          final item = raw.cast<String, dynamic>();
          final double prog =
              (((item['progress'] as num?)?.toDouble() ?? 0.0) / 100.0)
                  .clamp(0.0, 1.0);
          if (prog <= 0.0 || prog >= watchedThreshold) continue;

          final type = item['type'] as String?;
          final playbackId = (item['id'] as num?)?.toInt();
          final activityAt =
              DateTime.tryParse(item['paused_at']?.toString() ?? '');

          if (type == 'movie' && item['movie'] is Map) {
            final m = (item['movie'] as Map).cast<String, dynamic>();
            final ids = (m['ids'] as Map?)?.cast<String, dynamic>() ?? const {};
            final tmdbId = (ids['tmdb'] as num?)?.toInt() ?? 0;
            final imdb = ids['imdb']?.toString();
            final title = m['title']?.toString() ?? 'Untitled';
            final year = (m['year'] as num?)?.toInt() ?? 0;
            final id = tmdbId > 0 ? '$tmdbId' : (imdb ?? title);

            final movie = Movie(
              id: id,
              tmdbId: tmdbId,
              imdbId: imdb,
              title: title,
              description: m['overview']?.toString() ?? '',
              imageUrl: '',
              backdropUrl: '',
              rating: (m['rating'] as num?)?.toDouble() ?? 0.0,
              duration: '',
              genres:
                  (m['genres'] as List?)?.map((e) => e.toString()).toList() ??
                      const [],
              badges: const ['Trakt'],
              year: year,
              ageRating: '',
              watchProgress: prog,
            );
            candidates.add(_TraktCwCandidate(
              movie: movie,
              activityAt: activityAt,
              order: seq++,
              playbackId: playbackId,
            ));
          } else if (type == 'episode' && item['show'] is Map) {
            final show = (item['show'] as Map).cast<String, dynamic>();
            final ep = (item['episode'] as Map?)?.cast<String, dynamic>();
            final int seasonNum = (ep?['season'] as num?)?.toInt() ?? 1;
            final int epNum = (ep?['number'] as num?)?.toInt() ?? 1;
            if (seasonNum <= 0 || epNum <= 0) continue;

            final String epTitle = ep?['title']?.toString() ?? 'Episode $epNum';
            final ids =
                (show['ids'] as Map?)?.cast<String, dynamic>() ?? const {};
            final tmdbId = (ids['tmdb'] as num?)?.toInt() ?? 0;
            final imdb = ids['imdb']?.toString();
            final title = show['title']?.toString() ?? 'Untitled Show';
            final year = (show['year'] as num?)?.toInt() ?? 0;
            final id = tmdbId > 0 ? '$tmdbId' : (imdb ?? title);

            final tvShow = TVShow(
              id: id,
              tmdbId: tmdbId,
              imdbId: imdb,
              title: title,
              description: show['overview']?.toString() ?? '',
              imageUrl: '',
              backdropUrl: '',
              rating: (show['rating'] as num?)?.toDouble() ?? 0.0,
              duration: '',
              genres: (show['genres'] as List?)
                      ?.map((e) => e.toString())
                      .toList() ??
                  const [],
              badges: ['Trakt', 'TV', 'S$seasonNum:E$epNum'],
              year: year,
              ageRating: '',
              watchProgress: prog,
              season: seasonNum,
              episode: epNum,
              episodeTitle: epTitle,
            );
            candidates.add(_TraktCwCandidate(
              movie: tvShow,
              activityAt: activityAt,
              order: seq++,
              playbackId: playbackId,
            ));
          }
        }

        // Deduplicate paused playback keys first so Up Next only queries shows
        // that do not already have an active paused episode on Trakt.
        final playbackTitleKeys = {
          for (final c in candidates) _titleKey(c.movie),
        };
        final seenHistoryShows = <String>{};
        final upNextJobs = <Future<_TraktCwCandidate?>>[];

        for (final raw in showHistory) {
          if (upNextJobs.length >= 8) break;
          if (raw is! Map) continue;
          final item = raw.cast<String, dynamic>();
          final show = (item['show'] as Map?)?.cast<String, dynamic>();
          if (show == null) continue;
          final ids =
              (show['ids'] as Map?)?.cast<String, dynamic>() ?? const {};
          final tmdbId = (ids['tmdb'] as num?)?.toInt() ?? 0;
          final imdb = ids['imdb']?.toString();
          final traktId = ids['trakt'];
          final slug = ids['slug']?.toString();
          final title = show['title']?.toString() ?? 'Untitled Show';
          final id = tmdbId > 0 ? '$tmdbId' : (imdb ?? title);

          final probeShow = TVShow(
            id: id,
            tmdbId: tmdbId,
            imdbId: imdb,
            title: title,
            description: show['overview']?.toString() ?? '',
            imageUrl: '',
            backdropUrl: '',
            rating: (show['rating'] as num?)?.toDouble() ?? 0.0,
            duration: '',
            genres:
                (show['genres'] as List?)?.map((e) => e.toString()).toList() ??
                    const [],
            badges: const ['Trakt', 'TV', 'Up Next'],
            year: (show['year'] as num?)?.toInt() ?? 0,
            ageRating: '',
            season: 1,
            episode: 1,
            episodeTitle: '',
          );

          final key = _titleKey(probeShow);
          if (playbackTitleKeys.contains(key) || !seenHistoryShows.add(key)) {
            continue;
          }

          final Object? lookupId = traktId ??
              ((slug != null && slug.isNotEmpty) ? slug : null) ??
              ((imdb != null && imdb.isNotEmpty) ? imdb : null);
          if (lookupId == null) continue;

          final activityAt =
              DateTime.tryParse(item['watched_at']?.toString() ?? '');
          final jobOrder = seq++;
          upNextJobs.add(() async {
            try {
              final progressResp = await fetchShowProgress(token, lookupId);
              final nextEp = (progressResp?['next_episode'] as Map?)
                  ?.cast<String, dynamic>();
              if (nextEp == null) return null;
              final nextSeason = (nextEp['season'] as num?)?.toInt() ?? 0;
              final nextEpNum = (nextEp['number'] as num?)?.toInt() ?? 0;
              if (nextSeason <= 0 || nextEpNum <= 0) return null;

              final firstAiredStr = nextEp['first_aired']?.toString();
              if (firstAiredStr != null && firstAiredStr.isNotEmpty) {
                final firstAired = DateTime.tryParse(firstAiredStr);
                if (firstAired != null &&
                    firstAired.toUtc().isAfter(DateTime.now().toUtc())) {
                  return null;
                }
              }

              if (isWatched(probeShow,
                  season: nextSeason, episode: nextEpNum)) {
                return null;
              }

              final nextTitle =
                  nextEp['title']?.toString() ?? 'Episode $nextEpNum';
              return _TraktCwCandidate(
                movie: TVShow(
                  id: probeShow.id,
                  tmdbId: probeShow.tmdbId,
                  imdbId: probeShow.imdbId,
                  title: probeShow.title,
                  description: probeShow.description,
                  imageUrl: '',
                  backdropUrl: '',
                  rating: probeShow.rating,
                  duration: '',
                  genres: probeShow.genres,
                  badges: const ['Trakt', 'TV', 'Up Next'],
                  year: probeShow.year,
                  ageRating: '',
                  watchProgress: 0.0,
                  season: nextSeason,
                  episode: nextEpNum,
                  episodeTitle: nextTitle,
                ),
                activityAt: activityAt,
                order: jobOrder,
              );
            } catch (_) {
              return null;
            }
          }());
        }

        if (upNextJobs.isNotEmpty) {
          final resolvedUpNext = await Future.wait(upNextJobs);
          for (final entry in resolvedUpNext) {
            if (entry != null) candidates.add(entry);
          }
        }

        // Order newest activity first; keep original Trakt order on ties.
        candidates.sort((a, b) {
          final atA = a.activityAt;
          final atB = b.activityAt;
          if (atA != null && atB != null) {
            final cmp = atB.compareTo(atA);
            if (cmp != 0) return cmp;
          } else if (atA != null) {
            return -1;
          } else if (atB != null) {
            return 1;
          }
          return a.order.compareTo(b.order);
        });

        // Strict deduplication: keep at most one card per series / movie. A
        // series entry always wins over a film entry sharing its identity —
        // that heals shows Trakt once recorded as movies.
        final deduped = <_TraktCwCandidate>[];
        for (final c in candidates) {
          final idx = deduped.indexWhere(
            (kept) => _sameShowIdentity(kept.movie, c.movie),
          );
          if (idx >= 0) {
            // Same identity: prefer the series entry, else keep the newer one.
            if (deduped[idx].movie.isTV || !c.movie.isTV) continue;
            deduped[idx] = c;
            continue;
          }
          deduped.add(c);
          if (deduped.length >= 20) break;
        }

        _traktPlaybackIds.clear();
        final finalList = <Movie>[];
        var enrichBudget = 20;

        for (final entry in deduped) {
          var movie = entry.movie;
          final key = _titleKey(movie);
          if (entry.playbackId != null) {
            _traktPlaybackIds[key] = entry.playbackId!;
          }

          final cached = cachedByKey[key];
          if (cached != null) {
            movie = movie.withArtwork(
              imageUrl: cached.imageUrl,
              backdropUrl: cached.backdropUrl,
            );
          } else if (movie.tmdbId > 0 && enrichBudget > 0) {
            enrichBudget--;
            try {
              final details = await fetchTmdb(movie.tmdbId, isTv: movie.isTV);
              if (details != null) {
                movie = movie.withArtwork(
                  imageUrl:
                      TmdbService.poster(details['poster_path'] as String?),
                  backdropUrl:
                      TmdbService.backdrop(details['backdrop_path'] as String?),
                );
              }
            } catch (_) {}
          }
          finalList.add(movie);

          if (movie is TVShow && (movie.watchProgress ?? 0) > 0) {
            for (final k in _watchedTokensFor(
              movie,
              season: movie.season,
              episode: movie.episode,
            )) {
              _episodeProgress[k] = movie.watchProgress!;
            }
          }
        }

        // Trakt is the cross-device source of truth, but a just-started
        // local session can be ahead of its next /scrobble/pause checkpoint.
        // Do not discard that locally persisted progress when a sync races it.
        // Prefer Trakt's active progress; replace an "Up Next" placeholder
        // with a locally progressing item for the same show.
        for (final local in _continueWatching) {
          final progress = local.watchProgress ?? 0.0;
          if (progress <= 0 || progress >= watchedThreshold) continue;
          final existingIndex = finalList.indexWhere(
            (remote) => _sameShowIdentity(remote, local),
          );
          if (existingIndex < 0) {
            finalList.add(local);
          } else {
            final remote = finalList[existingIndex];
            final localIsLaterEpisode = local is TVShow &&
                remote is TVShow &&
                (local.season > remote.season ||
                    (local.season == remote.season &&
                        local.episode > remote.episode));
            // A locally watched newer episode must beat an older Trakt
            // playback entry for the same show. This happens when playback
            // moves from an online episode to a downloaded episode: Trakt may
            // still report the previous episode until its next checkpoint.
            if ((remote.watchProgress ?? 0.0) <= 0 || localIsLaterEpisode) {
              finalList[existingIndex] = local;
            }
          }
        }
        _continueWatching = finalList.take(20).toList();
        await Future.wait([
          _saveContinueWatching(),
          _saveEpisodeProgress(),
        ]);
        notifyListeners();

        await _pullTraktHistory(
          preFetchedShows: showHistory,
          preFetchedMovies: results[2],
          watchedMovies: results[3],
          watchedShows: results[4],
          fetchTmdbDetailsOverride: fetchTmdbDetailsOverride,
        );
      }
      if (watchlist) await _pullTraktWatchlist(token);
      return true;
    } catch (e) {
      debugPrint('Error syncing Trakt playback: $e');
      return false;
    }
  }

  /// Imports Trakt's watched history into the local History tab. Entries
  /// already on this device keep their place and their artwork; only new ones
  /// are enriched through TMDB, so repeat syncs cost nothing.
  Future<void> _pullTraktHistory({
    required List<dynamic> preFetchedMovies,
    required List<dynamic> preFetchedShows,
    required List<dynamic> watchedMovies,
    required List<dynamic> watchedShows,
    Future<Map<String, dynamic>?> Function(int tmdbId, {required bool isTv})?
        fetchTmdbDetailsOverride,
  }) async {
    final remote = <Movie>[];
    var enrichBudget = 20;
    final fetchTmdb = fetchTmdbDetailsOverride ??
        ((id, {required bool isTv}) => isTv
            ? TmdbService.getTVDetails(id)
            : TmdbService.getMovieDetails(id));

    Future<void> collect(Map<String, dynamic> item, bool isShow) async {
      final data =
          (isShow ? item['show'] : item['movie']) as Map<String, dynamic>?;
      if (data == null) return;
      final ids = (data['ids'] as Map?)?.cast<String, dynamic>() ?? const {};
      final tmdbId = (ids['tmdb'] as num?)?.toInt() ?? 0;
      final imdbId = ids['imdb'] as String?;
      final title = data['title'] as String? ?? 'Untitled';
      final id = tmdbId > 0 ? '$tmdbId' : title;
      final episode = item['episode'] as Map<String, dynamic>?;
      final seasonNum = (episode?['season'] as num?)?.toInt() ?? 1;
      final epNum = (episode?['number'] as num?)?.toInt() ?? 1;
      final alreadyCollected = isShow
          ? remote.whereType<TVShow>().any(
              (m) => m.id == id && m.season == seasonNum && m.episode == epNum)
          : remote.any((m) => !m.isTV && m.id == id);
      if (alreadyCollected) return;

      final local = _history.where((m) => m.id == id).firstOrNull ??
          remote.where((m) => m.id == id).firstOrNull;
      var posterUrl = local?.imageUrl ?? '';
      var backdropUrl = local?.backdropUrl ?? '';
      if (local == null && tmdbId > 0 && enrichBudget > 0) {
        enrichBudget--;
        try {
          final details = await fetchTmdb(tmdbId, isTv: isShow);
          if (details != null) {
            posterUrl = TmdbService.poster(details['poster_path'] as String?);
            backdropUrl =
                TmdbService.backdrop(details['backdrop_path'] as String?);
          }
        } catch (_) {}
      }

      final genres =
          (data['genres'] as List?)?.map((e) => e.toString()).toList() ??
              const <String>[];
      final year = (data['year'] as num?)?.toInt() ?? 0;
      final rating = (data['rating'] as num?)?.toDouble() ?? 0.0;
      if (isShow) {
        remote.add(TVShow(
          id: id,
          tmdbId: tmdbId,
          imdbId: imdbId,
          title: title,
          description: data['overview'] as String? ?? '',
          imageUrl: posterUrl,
          backdropUrl: backdropUrl,
          rating: rating,
          duration: '',
          genres: genres,
          badges: const ['Trakt'],
          year: year,
          ageRating: '',
          season: seasonNum,
          episode: epNum,
          episodeTitle: episode?['title'] as String? ?? '',
        ));
      } else {
        remote.add(Movie(
          id: id,
          tmdbId: tmdbId,
          imdbId: imdbId,
          title: title,
          description: data['overview'] as String? ?? '',
          imageUrl: posterUrl,
          backdropUrl: backdropUrl,
          rating: rating,
          duration: '',
          genres: genres,
          badges: const ['Trakt'],
          year: year,
          ageRating: '',
        ));
      }
    }

    for (final raw in preFetchedMovies) {
      if (raw is Map) await collect(raw.cast<String, dynamic>(), false);
    }
    for (final raw in preFetchedShows) {
      if (raw is Map) await collect(raw.cast<String, dynamic>(), true);
    }

    var watchedChanged = false;
    for (final item in remote) {
      final tokens = item is TVShow
          ? _watchedTokensFor(item, season: item.season, episode: item.episode)
          : _watchedTokensFor(item);
      for (final k in tokens) {
        if (_watchedKeys.add(k)) watchedChanged = true;
        if (item is TVShow) _episodeProgress[k] = 1.0;
      }
    }

    for (final raw in watchedMovies) {
      if (raw is! Map) continue;
      final item = raw.cast<String, dynamic>();
      final data = (item['movie'] as Map?)?.cast<String, dynamic>();
      if (data == null) continue;
      final ids = (data['ids'] as Map?)?.cast<String, dynamic>() ?? const {};
      final tmdbId = (ids['tmdb'] as num?)?.toInt() ?? 0;
      final id = tmdbId > 0
          ? '$tmdbId'
          : (ids['imdb']?.toString() ?? data['title']?.toString() ?? '');
      if (id.isEmpty) continue;
      final movie = Movie(
        id: id,
        tmdbId: tmdbId,
        imdbId: ids['imdb']?.toString(),
        title: data['title']?.toString() ?? 'Untitled',
        description: '',
        imageUrl: '',
        backdropUrl: '',
        rating: 0,
        duration: '',
        genres: const [],
        badges: const [],
        year: 0,
        ageRating: '',
      );
      for (final key in _watchedTokensFor(movie)) {
        if (_watchedKeys.add(key)) watchedChanged = true;
      }
    }

    for (final raw in watchedShows) {
      if (raw is! Map) continue;
      final item = raw.cast<String, dynamic>();
      final show = (item['show'] as Map?)?.cast<String, dynamic>();
      if (show == null) continue;
      final ids = (show['ids'] as Map?)?.cast<String, dynamic>() ?? const {};
      final tmdbId = (ids['tmdb'] as num?)?.toInt() ?? 0;
      final id = tmdbId > 0
          ? '$tmdbId'
          : (ids['imdb']?.toString() ?? show['title']?.toString() ?? '');
      if (id.isEmpty) continue;
      final showIdentity = TVShow(
        id: id,
        tmdbId: tmdbId,
        imdbId: ids['imdb']?.toString(),
        title: show['title']?.toString() ?? 'Untitled',
        description: '',
        imageUrl: '',
        backdropUrl: '',
        rating: 0,
        duration: '',
        genres: const [],
        badges: const [],
        year: 0,
        ageRating: '',
        season: 1,
        episode: 1,
        episodeTitle: '',
      );
      final seasons = item['seasons'] as List? ?? const [];
      for (final rawSeason in seasons) {
        if (rawSeason is! Map) continue;
        final seasonData = rawSeason.cast<String, dynamic>();
        final season = (seasonData['number'] as num?)?.toInt() ?? 0;
        if (season <= 0) continue;
        final episodes = seasonData['episodes'] as List? ?? const [];
        for (final rawEpisode in episodes) {
          if (rawEpisode is! Map) continue;
          final episode = rawEpisode.cast<String, dynamic>();
          final episodeNumber = (episode['number'] as num?)?.toInt() ?? 0;
          final plays = (episode['plays'] as num?)?.toInt();
          if (episodeNumber <= 0 || (plays != null && plays <= 0)) continue;
          for (final key in _watchedTokensFor(
            showIdentity,
            season: season,
            episode: episodeNumber,
          )) {
            if (_watchedKeys.add(key)) watchedChanged = true;
            _episodeProgress[key] = 1.0;
          }
        }
      }
    }

    if (watchedChanged) {
      await _saveWatchedKeys();
      await _saveEpisodeProgress();
    }

    final incoming = remote
        .where(
            (item) => !_history.any((existing) => _sameEpisode(existing, item)))
        .toList();
    if (incoming.isEmpty) {
      if (watchedChanged) notifyListeners();
      return;
    }
    _history = [..._history, ...incoming];
    if (_history.length > 50) _history = _history.sublist(0, 50);
    await _saveHistory();
    notifyListeners();
  }

  /// Imports the user's Trakt watchlist, skipping anything already saved.
  /// Local entries that Trakt does not know about are left alone — removal is
  /// mirrored as it happens, so absence here is not proof of deletion.
  Future<void> _pullTraktWatchlist(String token) async {
    final remote = <Movie>[];
    for (final type in const ['movies', 'shows']) {
      final entries = await TraktService.getWatchlist(token, type: type);
      for (final raw in entries) {
        if (raw is! Map) continue;
        final item = raw.cast<String, dynamic>();
        final data = (type == 'movies' ? item['movie'] : item['show'])
            as Map<String, dynamic>?;
        if (data == null) continue;

        final ids = (data['ids'] as Map?)?.cast<String, dynamic>() ?? const {};
        final tmdbId = (ids['tmdb'] as num?)?.toInt() ?? 0;
        final imdbId = ids['imdb'] as String?;
        final title = data['title'] as String? ?? 'Untitled';
        final year = (data['year'] as num?)?.toInt() ?? 0;
        final rating = (data['rating'] as num?)?.toDouble() ?? 0.0;
        final genres =
            (data['genres'] as List?)?.map((e) => e.toString()).toList() ??
                const <String>[];
        final id = tmdbId > 0 ? '$tmdbId' : title;

        var posterUrl = '';
        var backdropUrl = '';
        var duration = '';
        if (tmdbId > 0) {
          try {
            final details = type == 'movies'
                ? await TmdbService.getMovieDetails(tmdbId)
                : await TmdbService.getTVDetails(tmdbId);
            if (details != null) {
              posterUrl = TmdbService.poster(details['poster_path'] as String?);
              backdropUrl =
                  TmdbService.backdrop(details['backdrop_path'] as String?);
              final runtime = details['runtime'];
              if (runtime is int && runtime > 0) duration = '${runtime}m';
            }
          } catch (_) {}
        }

        remote.add(type == 'movies'
            ? Movie(
                id: id,
                tmdbId: tmdbId,
                imdbId: imdbId,
                title: title,
                description: data['overview'] as String? ?? '',
                imageUrl: posterUrl,
                backdropUrl: backdropUrl,
                rating: rating,
                duration: duration,
                genres: genres,
                badges: const ['Trakt'],
                year: year,
                ageRating: '',
              )
            : TVShow(
                id: id,
                tmdbId: tmdbId,
                imdbId: imdbId,
                title: title,
                description: data['overview'] as String? ?? '',
                imageUrl: posterUrl,
                backdropUrl: backdropUrl,
                rating: rating,
                duration: duration,
                genres: genres,
                badges: const ['Trakt', 'TV'],
                year: year,
                ageRating: '',
                season: 1,
                episode: 1,
                episodeTitle: '',
              ));
      }
    }

    var changed = false;
    for (final movie in remote) {
      if (!isInWatchlist(movie)) {
        _watchlist.add(movie);
        changed = true;
      }
    }
    if (changed) {
      await _saveWatchlist();
      notifyListeners();
    }
  }

  // ── Clear all (scoped to the active profile) ─────────────────────────────

  Future<void> clearAll() async {
    _watchlist.clear();
    _favorites.clear();
    _history.clear();
    _continueWatching.clear();
    _watchedKeys.clear();
    _episodeProgress.clear();

    final p = _prefs;
    if (p != null) {
      await p.remove(_key('watchlist'));
      await p.remove(_key('favorites'));
      await p.remove(_key('history'));
      await p.remove(_key('continue_watching'));
      await p.remove(_key('watched_items'));
      await p.remove(_key('episode_progress'));
    }

    notifyListeners();
  }

  // ── Personalization helpers ─────────────────────────────────────────────

  /// Genre frequency for the active profile, most-watched first. Used to
  /// reorder the personalized feed.
  List<String> get topGenres {
    final counts = <String, int>{};
    void bump(Movie m, int weight) {
      for (final g in m.genres) {
        counts[g] = (counts[g] ?? 0) + weight;
      }
    }

    for (final m in _history) {
      bump(m, 1);
    }
    for (final m in _favorites) {
      bump(m, 3);
    }
    for (final m in _watchlist) {
      bump(m, 2);
    }

    final entries = counts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return entries.map((e) => e.key).toList();
  }

  /// Reorders [movies] so titles whose genres overlap this profile's top
  /// genres come first. Ties preserve the input order.
  ///
  /// When [profile] is supplied, the list is first filtered through the
  /// profile's blocked genres / maturity cap, and any explicitly preferred
  /// genres are boosted ahead of the organic top-genre signal.
  List<Movie> personalize(List<Movie> movies, {Profile? profile}) {
    var pool = movies;
    if (profile != null) {
      pool = profile.filter(pool);
      if (pool.isEmpty) return const [];
    }

    // Explicit preferences outrank organic history.
    final preferred = profile?.preferredGenres ?? const <String>[];
    final organic = topGenres;
    final ranked = <String>[
      ...preferred,
      ...organic.where((g) => !preferred.contains(g)),
    ];

    if (ranked.isEmpty) return pool;

    int score(Movie m) {
      var s = 0;
      for (var i = 0; i < m.genres.length; i++) {
        final rank = ranked.indexOf(m.genres[i]);
        if (rank >= 0) s += (ranked.length - rank) * (m.genres.length - i);
      }
      return s;
    }

    final scored = pool.map((m) => MapEntry(m, score(m))).toList();
    scored.sort((a, b) => b.value.compareTo(a.value));
    return scored.map((e) => e.key).toList();
  }
}

class _TraktCwCandidate {
  final Movie movie;
  final DateTime? activityAt;
  final int order;
  final int? playbackId;

  const _TraktCwCandidate({
    required this.movie,
    required this.activityAt,
    required this.order,
    this.playbackId,
  });
}
