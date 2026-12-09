import 'package:cinesphere/core/models/movie.dart';
import 'package:cinesphere/core/providers/movie_provider.dart';
import 'package:cinesphere/core/services/media_delivery_service.dart';
import 'package:cinesphere/core/services/media_orchestrator_service.dart';
import 'package:cinesphere/core/services/settings_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _PagedMockOrchestrator extends MediaOrchestratorService {
  _PagedMockOrchestrator(super.settings, super.delivery);

  final List<int> genrePagesRequested = [];
  final List<(String, int)> explorePagesRequested = [];
  final List<(String, int)> searchPagesRequested = [];

  static Movie _movie(int id, {bool isTv = false}) => Movie(
        id: '$id',
        tmdbId: id,
        title: 'Title $id',
        description: '',
        imageUrl: '',
        backdropUrl: '',
        rating: 7.5,
        duration: '',
        genres: const ['Action'],
        badges: const [],
        year: 2025,
        ageRating: 'PG-13',
        isTV: isTv,
      );

  @override
  Future<List<Movie>> fetchByGenre(
    String genreName, {
    int limit = 40,
    int page = 1,
  }) async {
    genrePagesRequested.add(page);
    if (page == 1) return [_movie(1), _movie(2)];
    if (page == 2) return [_movie(2), _movie(3), _movie(4)];
    return const [];
  }

  @override
  Future<List<Movie>> fetchExplorePage({
    required String category,
    int page = 1,
  }) async {
    explorePagesRequested.add((category, page));
    if (page == 2) return [_movie(101), _movie(102, isTv: true)];
    if (page == 3) return [_movie(103), _movie(104, isTv: true)];
    return const [];
  }

  @override
  Future<List<Movie>> search(
    String query, {
    int limit = 20,
    int page = 1,
  }) async {
    searchPagesRequested.add((query, page));
    if (page == 1) return [_movie(201), _movie(202)];
    if (page == 2) return [_movie(202), _movie(203)];
    return const [];
  }
}

void main() {
  test('MovieProvider paginates genres, explore catalog, and search cleanly without duplicates',
      () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const connChannel = MethodChannel('dev.fluttercommunity.plus/connectivity');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(connChannel, (call) async => <String>['wifi']);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
      const EventChannel('dev.fluttercommunity.plus/connectivity_status'),
      MockStreamHandler.inline(onListen: (_, __) {}),
    );
    SharedPreferences.setMockInitialValues({});
    final settings = SettingsService();
    final delivery = MediaDeliveryService(settings);
    final orchestrator = _PagedMockOrchestrator(settings, delivery);
    final provider = MovieProvider(orchestrator);

    // 1. Genre pagination
    await provider.loadGenre('Action');
    expect(provider.genreResults.map((m) => m.id), ['1', '2']);
    expect(provider.hasMoreGenre, isTrue);

    await provider.loadMoreGenre();
    expect(provider.genreResults.map((m) => m.id), ['1', '2', '3', '4']);
    await provider.loadMoreGenre();
    expect(provider.hasMoreGenre, isFalse);
    expect(orchestrator.genrePagesRequested, [1, 2, 3]);

    // 2. Explore catalog pagination
    await provider.loadMoreExplore('All');
    await provider.loadMoreExplore('All');
    expect(
      provider.exploreExtrasFor('All').map((m) => m.id),
      ['101', '102', '103', '104'],
    );
    expect(orchestrator.explorePagesRequested, [
      ('All', 2),
      ('All', 3),
    ]);

    // 3. Search pagination
    provider.search('dune');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(provider.searchResults.map((m) => m.id), ['201', '202']);

    await provider.loadMoreSearch();
    expect(provider.searchResults.map((m) => m.id), ['201', '202', '203']);
    expect(orchestrator.searchPagesRequested, [
      ('dune', 1),
      ('dune', 2),
    ]);

    provider.dispose();
  });
}
