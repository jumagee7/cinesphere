import 'dart:convert';

import 'package:cinesphere/core/models/movie.dart';
import 'package:cinesphere/core/services/library_service.dart';
import 'package:cinesphere/core/services/media_delivery_service.dart';
import 'package:cinesphere/core/services/settings_service.dart';
import 'package:cinesphere/features/downloads/downloads_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

TVShow _episode(int season, int episode, {double? progress}) => TVShow(
      id: '1396',
      tmdbId: 1396,
      title: 'Breaking Bad',
      description: '',
      imageUrl: '',
      backdropUrl: '',
      rating: 9.5,
      duration: '47m',
      genres: const ['Drama'],
      badges: const [],
      year: 2008,
      ageRating: 'TV-MA',
      season: season,
      episode: episode,
      episodeTitle: 'Episode $episode',
      watchProgress: progress,
    );

const _movie = Movie(
  id: '550',
  tmdbId: 550,
  title: 'Fight Club',
  description: '',
  imageUrl: '',
  backdropUrl: '',
  rating: 8.4,
  duration: '139m',
  genres: ['Drama'],
  badges: [],
  year: 1999,
  ageRating: 'R',
);

void main() {
  test('Continue Watching keeps only one card per TV series while saving per-episode progress',
      () async {
    SharedPreferences.setMockInitialValues({});
    final library = LibraryService();
    await library.initialize();

    await library.updateWatchProgress(_episode(1, 1), 0.45);
    await library.updateWatchProgress(_episode(1, 2), 0.30);

    expect(library.continueWatching, hasLength(1));
    final cw = library.continueWatching.first as TVShow;
    expect(cw.season, 1);
    expect(cw.episode, 2);
    expect(cw.watchProgress, closeTo(0.30, 0.001));

    // Per-episode progress remains available for both episodes.
    expect(library.getWatchProgress(_episode(1, 1), season: 1, episode: 1),
        closeTo(0.45, 0.001));
    expect(library.getWatchProgress(_episode(1, 2), season: 1, episode: 2),
        closeTo(0.30, 0.001));
  });

  test('LibraryService deduplicates legacy duplicate series cards on load',
      () async {
    SharedPreferences.setMockInitialValues({
      'library_default_continue_watching': jsonEncode([
        _episode(1, 3, progress: 0.25).toJson(),
        _episode(1, 2, progress: 0.50).toJson(),
        _movie.withProgress(0.40).toJson(),
      ]),
    });
    final library = LibraryService();
    await library.initialize();

    expect(library.continueWatching, hasLength(2));
    expect((library.continueWatching.first as TVShow).episode, 3);
    expect(library.continueWatching.last.id, '550');
  });

  test('markWatched persists fully watched state per movie and per TV episode',
      () async {
    SharedPreferences.setMockInitialValues({});
    final library = LibraryService();
    await library.initialize();

    await library.updateWatchProgress(_movie, 0.5);
    await library.markWatched(_movie);

    expect(library.isWatched(_movie), isTrue);
    expect(library.getWatchProgress(_movie), 1.0);
    expect(library.continueWatching, isEmpty);

    await library.markWatched(_episode(1, 1), season: 1, episode: 1);
    expect(library.isWatched(_episode(1, 1), season: 1, episode: 1), isTrue);
    expect(library.isWatched(_episode(1, 2), season: 1, episode: 2), isFalse);
    // Series-level isWatched must stay false when only one episode is watched.
    expect(library.isWatched(_episode(1, 1)), isFalse);

    // Survives re-initialization from device storage.
    final reloaded = LibraryService();
    await reloaded.initialize();
    expect(reloaded.isWatched(_movie), isTrue);
    expect(reloaded.isWatched(_episode(1, 1), season: 1, episode: 1), isTrue);
    expect(reloaded.isWatched(_episode(1, 2), season: 1, episode: 2), isFalse);
  });

  testWidgets('Downloads screen shows Watched for completed downloads and % for partial',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'media_delivery_queue_v1': jsonEncode([
        const DownloadItem(
          id: '550',
          movieId: '550',
          title: 'Fight Club',
          imageUrl: '',
          genre: 'Drama',
          duration: '139m',
          badge: '1080p',
          status: DownloadStatus.completed,
          progress: 1.0,
          size: '1.4 GB',
          sizeMb: 1400,
          watchProgress: 1.0,
        ).toJson(),
        const DownloadItem(
          id: '27205',
          movieId: '27205',
          title: 'Inception',
          imageUrl: '',
          genre: 'Sci-Fi',
          duration: '148m',
          badge: '1080p',
          status: DownloadStatus.completed,
          progress: 1.0,
          size: '1.6 GB',
          sizeMb: 1600,
          watchProgress: 0.42,
        ).toJson(),
      ]),
    });

    final settings = SettingsService();
    final delivery = MediaDeliveryService(settings);
    final library = LibraryService();
    await delivery.initialize();
    await library.initialize();

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: settings),
          ChangeNotifierProvider.value(value: delivery),
          ChangeNotifierProvider.value(value: library),
        ],
        child: const MaterialApp(home: DownloadsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    // Open Movies folder in DownloadsScreen.
    await tester.tap(find.text('Movies'));
    await tester.pumpAndSettle();

    expect(find.text('Watched  •  Tap to rewatch'), findsOneWidget);
    expect(find.text('42% watched  •  Resumes here'), findsOneWidget);
    // Flush DiagnosticService's 1.5s debounce timer triggered during init.
    await tester.pump(const Duration(seconds: 2));
  });
}
