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

  // ── Per-item Watched & Episode Progress ─────────────────────────────────────
  Set<String> _watchedKeys = {};
  Map<String, double> _episodeProgress = {};

  String _key(String suffix) => 'library_${_profileId}_$suffix';

  /// Mirrors local watchlist mutations to Trakt. Installed by `main` so this
  /// service stays free of auth/settings dependencies.
  Future<void> Function(Movie movie, {required bool added})? onWatchlistChanged;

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
      if (!deduped.any((existing) => _sameTitle(existing, item))) {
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
        (season == null || !movie.isTV || (movie is TVShow && movie.season == season && movie.episode == episode))) {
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

  Future<void> updateWatchProgress(Movie movie, double progress) async {
    final clamped = progress.clamp(0.0, 1.0);
    // Keep at most one Continue Watching card per series (latest episode wins)
    // and one card per movie.
    _continueWatching.removeWhere((m) => _sameTitle(m, movie));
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
      await _saveEpisodeProgress();
    }

    await _saveContinueWatching();
    notifyListeners();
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
    final match = _continueWatching
        .where((m) => _sameTitle(m, movie))
        .firstOrNull;
    if (match?.watchProgress != null && match!.watchProgress! > 0) {
      return match.watchProgress;
    }
    if (!movie.isTV && isWatched(movie)) return 1.0;
    return null;
  }

  Future<void> removeFromContinueWatching(Movie movie) async {
    _continueWatching.removeWhere((m) => _sameEpisode(m, movie));
    await _saveContinueWatching();
    notifyListeners();
  }

  Future<void> clearContinueWatching() async {
    _continueWatching.clear();
    await _saveContinueWatching();
    notifyListeners();
  }

  // ── Sync from Trakt ─────────────────────────────────────────────────────────

  /// Fetches the user's paused / in-progress watches from Trakt and merges them
  /// into the local continueWatching list, enriched with TMDB posters/backdrops.
  /// Each half of the merge is opt-in so the Sync Watch History and Sync
  /// Watchlist switches control their own data.
  Future<void> syncFromTrakt(
    String token, {
    bool history = true,
    bool watchlist = false,
  }) async {
    try {
      if (history) {
        final playback = await TraktService.getPlaybackProgress(token);
        final traktActiveIds = <String>{};

        for (final item in playback) {
          final double prog =
              (((item['progress'] as num?)?.toDouble() ?? 0.0) / 100.0)
                  .clamp(0.0, 1.0);
          final type = item['type'] as String?;

          if (type == 'movie' && item['movie'] != null) {
            final m = item['movie'] as Map<String, dynamic>;
            final tmdbId = m['ids']?['tmdb'] as int? ?? 0;
            final imdb = m['ids']?['imdb'] as String?;
            final title = m['title'] as String? ?? 'Untitled';
            final year = m['year'] as int? ?? 0;
            final id = tmdbId > 0 ? '$tmdbId' : title;
            traktActiveIds.add(id);

            final existing =
                _continueWatching.where((x) => x.id == id).firstOrNull;
            if (existing != null) {
              await updateWatchProgress(existing, prog);
            } else {
              String posterUrl = '';
              String backdropUrl = '';
              if (tmdbId > 0) {
                try {
                  final details = await TmdbService.getMovieDetails(tmdbId);
                  if (details != null) {
                    posterUrl =
                        TmdbService.poster(details['poster_path'] as String?);
                    backdropUrl = TmdbService.backdrop(
                        details['backdrop_path'] as String?);
                  }
                } catch (_) {}
              }
              final movie = Movie(
                id: id,
                tmdbId: tmdbId,
                imdbId: imdb,
                title: title,
                description: m['overview'] as String? ?? '',
                imageUrl: posterUrl,
                backdropUrl: backdropUrl,
                rating: (m['rating'] as num?)?.toDouble() ?? 0.0,
                duration: '',
                genres:
                    (m['genres'] as List?)?.map((e) => e.toString()).toList() ??
                        [],
                badges: ['Trakt'],
                year: year,
                ageRating: '',
                watchProgress: prog,
              );
              await updateWatchProgress(movie, prog);
            }
          } else if (type == 'episode' && item['show'] != null) {
            final show = item['show'] as Map<String, dynamic>;
            final ep = item['episode'] as Map<String, dynamic>?;
            final int seasonNum = ep?['season'] as int? ?? 1;
            final int epNum = ep?['number'] as int? ?? 1;
            final String epTitle = ep?['title'] as String? ?? 'Episode $epNum';
            final tmdbId = show['ids']?['tmdb'] as int? ?? 0;
            final imdb = show['ids']?['imdb'] as String?;
            final title = show['title'] as String? ?? 'Untitled Show';
            final year = show['year'] as int? ?? 0;
            final id = tmdbId > 0 ? '$tmdbId' : title;
            traktActiveIds.add(id);

            final existing = _continueWatching.where((x) {
              if (x.id != id) return false;
              if (x is TVShow) {
                return x.season == seasonNum && x.episode == epNum;
              }
              return true;
            }).firstOrNull;

            if (existing != null) {
              await updateWatchProgress(existing, prog);
            } else {
              String posterUrl = '';
              String backdropUrl = '';
              if (tmdbId > 0) {
                try {
                  final details = await TmdbService.getTVDetails(tmdbId);
                  if (details != null) {
                    posterUrl =
                        TmdbService.poster(details['poster_path'] as String?);
                    backdropUrl = TmdbService.backdrop(
                        details['backdrop_path'] as String?);
                  }
                } catch (_) {}
              }
              final tvShow = TVShow(
                id: id,
                tmdbId: tmdbId,
                imdbId: imdb,
                title: title,
                description: show['overview'] as String? ?? '',
                imageUrl: posterUrl,
                backdropUrl: backdropUrl,
                rating: (show['rating'] as num?)?.toDouble() ?? 0.0,
                duration: '',
                genres: (show['genres'] as List?)
                        ?.map((e) => e.toString())
                        .toList() ??
                    [],
                badges: ['Trakt', 'TV', 'S$seasonNum:E$epNum'],
                year: year,
                ageRating: '',
                watchProgress: prog,
                season: seasonNum,
                episode: epNum,
                episodeTitle: epTitle,
              );
              await updateWatchProgress(tvShow, prog);
            }
          }
        }

        // If Trakt has 0 items or some items were finished/cleared on Trakt,
        // prune Trakt-synced continue-watching items that are no longer in active playback:
        _continueWatching.removeWhere((m) =>
            m.badges.contains('Trakt') && !traktActiveIds.contains(m.id));
        await _saveContinueWatching();
        notifyListeners();

        // Continue-watching only covers paused items, so a phone watch that
        // ran to the end exists only in Trakt's history. Pull that too, or the
        // History tab on a second device never sees it.
        await _pullTraktHistory(token);
      }
      if (watchlist) await _pullTraktWatchlist(token);
    } catch (e) {
      debugPrint('Error syncing Trakt playback: $e');
    }
  }

  /// Imports Trakt's watched history into the local History tab. Entries
  /// already on this device keep their place and their artwork; only new ones
  /// are enriched through TMDB, so repeat syncs cost nothing.
  Future<void> _pullTraktHistory(String token) async {
    final remote = <Movie>[];
    var enrichBudget = 20;

    Future<void> collect(Map<String, dynamic> item, bool isShow) async {
      final data =
          (isShow ? item['show'] : item['movie']) as Map<String, dynamic>?;
      if (data == null) return;
      final ids = (data['ids'] as Map?)?.cast<String, dynamic>() ?? const {};
      final tmdbId = (ids['tmdb'] as num?)?.toInt() ?? 0;
      final imdbId = ids['imdb'] as String?;
      final title = data['title'] as String? ?? 'Untitled';
      final id = tmdbId > 0 ? '$tmdbId' : title;
      if (remote.any((m) => m.id == id)) return;

      final local = _history.where((m) => m.id == id).firstOrNull;
      var posterUrl = local?.imageUrl ?? '';
      var backdropUrl = local?.backdropUrl ?? '';
      if (local == null && tmdbId > 0 && enrichBudget > 0) {
        enrichBudget--;
        try {
          final details = isShow
              ? await TmdbService.getTVDetails(tmdbId)
              : await TmdbService.getMovieDetails(tmdbId);
          if (details != null) {
            posterUrl = TmdbService.poster(details['poster_path'] as String?);
            backdropUrl =
                TmdbService.backdrop(details['backdrop_path'] as String?);
          }
        } catch (_) {}
      }

      final episode = (item['episode'] as Map<String, dynamic>?);
      final genres =
          (data['genres'] as List?)?.map((e) => e.toString()).toList() ??
              const <String>[];
      final year = (data['year'] as num?)?.toInt() ?? 0;
      final rating = (data['rating'] as num?)?.toDouble() ?? 0.0;
      if (isShow) {
        final seasonNum = (episode?['season'] as num?)?.toInt() ?? 1;
        final epNum = (episode?['number'] as num?)?.toInt() ?? 1;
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

    for (final raw in await TraktService.getWatchHistory(token, limit: 20)) {
      if (raw is Map) await collect(raw.cast<String, dynamic>(), false);
    }
    for (final raw
        in await TraktService.getWatchHistoryShows(token, limit: 20)) {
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
    if (watchedChanged) {
      await _saveWatchedKeys();
      await _saveEpisodeProgress();
    }

    final known = _history.map((m) => m.id).toSet();
    final incoming = remote.where((m) => !known.contains(m.id)).toList();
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
