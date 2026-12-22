import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/models/movie.dart';
import '../../core/services/library_service.dart';
import 'stream_loading_screen.dart';
import 'video_player_screen.dart';

/// Single entry point for "play this title" across all screens.
///
/// Immediately pushes [StreamLoadingScreen] which:
///   1. Shows a full-screen loading UI with the movie poster while
///      [StreamResolverService] intercepts the real stream URL from VidSrc.
///   2. Replaces itself with [VideoPlayerScreen] on success.
///   3. Shows a retry/back error state if resolution fails.
///
/// Every card, button, and row that starts playback should call this.
Future<void> launchPlayer(
  BuildContext context,
  Movie movie, {
  int? season,
  int? episode,
  bool isTrailer = false,
  Duration? initialPosition,
}) async {
  // For a TVShow the season/episode can live on the model itself.
  var s = season ?? (movie is TVShow ? movie.season : null);
  var e = episode ?? (movie is TVShow ? movie.episode : null);

  // A series opened without an explicit episode — the common case being a
  // show tapped straight from a home row, where the model is a plain
  // `Movie(isTV: true)` — resumes the last episode the viewer started. Without
  // this the loader resolves the pilot while the player believes no episode is
  // set, so the show gets recorded (and scrobbled to Trakt) as a film.
  if (s == null && e == null && !isTrailer && movie.isTV) {
    final last = context.read<LibraryService>().lastWatchedEpisodeFor(movie);
    if (last != null) {
      s = last.season;
      e = last.episode;
    } else {
      // Every resolver defaults a series with no episode to S1E1, so record
      // the same thing — otherwise progress lands on a plain Movie(isTV) and
      // the Continue Watching card can't say which episode is playing.
      s = 1;
      e = 1;
    }
  }

  HapticFeedback.lightImpact();

  final navigator = Navigator.of(context);
  // A LAN Play on TV command (or another launch action) can arrive while a
  // player route is already active. Pop that route first so its controller is
  // disposed before the new stream starts; otherwise both videos keep audio
  // and decoding alive underneath each other.
  var popAttempts = 0;
  while (VideoPlayerScreen.hasActivePlayback && popAttempts < 4) {
    final handled = await navigator.maybePop();
    if (!handled) return;
    popAttempts++;
    await Future<void>.delayed(const Duration(milliseconds: 260));
  }
  // PopScope may consume Back to dismiss an overlay without removing the
  // player route. Never start another stream unless the previous controllers
  // have actually left the widget tree.
  if (VideoPlayerScreen.hasActivePlayback) return;

  await navigator.push(
    PageRouteBuilder(
      pageBuilder: (_, __, ___) => StreamLoadingScreen(
        movie: movie,
        season: s,
        episode: e,
        isTrailer: isTrailer,
        initialPosition: initialPosition,
      ),
      transitionDuration: const Duration(milliseconds: 220),
      transitionsBuilder: (_, anim, __, child) =>
          FadeTransition(opacity: anim, child: child),
    ),
  );
}
