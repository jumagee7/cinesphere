import 'dart:async';
import 'package:flutter_chrome_cast/flutter_chrome_cast.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:media_kit/media_kit.dart';
import 'package:video_player_media_kit/video_player_media_kit.dart';
import 'app.dart';
import 'core/services/device_form.dart';
import 'core/services/settings_service.dart';
import 'core/services/auth_service.dart';
import 'core/services/trakt_service.dart';
import 'core/services/profile_service.dart';
import 'core/services/library_service.dart';
import 'core/services/media_delivery_service.dart';
import 'core/services/media_orchestrator_service.dart';
import 'core/models/movie.dart';
import 'core/services/lan_playback_service.dart';
import 'features/player/play_launcher.dart';
import 'core/services/notification_service.dart';
import 'core/services/os_notifications.dart';
import 'core/services/stream_resolver_service.dart';
import 'core/services/live_tv_service.dart';
import 'core/services/diagnostic_service.dart';
import 'core/providers/movie_provider.dart';
import 'shared/widgets/update_dialog.dart';

/// Root navigator key — required by [StreamResolverService] to insert
/// the hidden InAppWebView overlay without a BuildContext.
final _navigatorKey = GlobalKey<NavigatorState>();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Keep Android navigation available on startup and on non-player screens.
  // The fullscreen player opts into immersive mode only while it is active.
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  MediaKit.ensureInitialized();
  // video_player has no built-in Windows implementation. Keep the same
  // VideoPlayerController API and custom in-app controls by routing Windows
  // playback through media_kit. Its FFmpeg backend also handles HLS and the
  // authenticated loopback proxy used by our stream resolver.
  VideoPlayerMediaKit.ensureInitialized(windows: true);

  // Google Cast discovery is independent of the authenticated Cinesphere LAN
  // handoff service initialized below.
  try {
    GoogleCastContext.instance.setSharedInstanceWithOptions(
      GoogleCastOptionsAndroid(
        appId: GoogleCastDiscoveryCriteria.kDefaultApplicationId,
        stopCastingOnAppTerminated: false,
      ),
    );
    GoogleCastDiscoveryManager.instance.startDiscovery();
  } catch (error) {
    debugPrint('[GoogleCast] Initialization failed: $error');
  }

  // Initialize diagnostic telemetry hub early
  await DiagnosticService.instance.initialize();

  // Give the stream resolver access to the root overlay.
  StreamResolverService.navigatorKey = _navigatorKey;

  // Android says whether it is a TV; the answer gates the couch layout prompt
  // and D-pad shortcuts, so it has to be known before the first frame.
  await probeNativeTv();

  final settingsService = SettingsService();
  await settingsService.initialize();

  final authService = AuthService();
  await authService.initialize();

  _installCrashHandlers(settingsService);

  final profileService = ProfileService();
  await profileService.initialize();

  final libraryService = LibraryService();
  await libraryService.initialize(profileId: profileService.currentId);

  // The library stays offline-first; mirroring is a fire-and-forget side
  // effect that follows the Sync Watchlist switch.
  libraryService.onWatchlistChanged = (movie, {required added}) async {
    final token = await authService.ensureTraktAccessToken();
    if (!settingsService.syncWatchlist ||
        !authService.isLoggedIn ||
        token == null) {
      return;
    }
    final type = movie.isTV ? 'shows' : 'movies';
    final accepted = added
        ? await TraktService.addToWatchlist(
            token,
            imdbId: movie.imdbId,
            title: movie.title,
            type: type,
          )
        : await TraktService.removeFromWatchlist(
            token,
            imdbId: movie.imdbId,
            title: movie.title,
            type: type,
          );
    if (!accepted) {
      throw StateError('Trakt rejected the watchlist update for "${movie.title}".');
    }
  };
  libraryService.onHistoryRemoved = (movie) async {
    final token = await authService.ensureTraktAccessToken();
    if (!settingsService.syncWatchHistory ||
        !authService.isLoggedIn ||
        token == null) {
      return;
    }
    final removed = await TraktService.removeFromWatchHistory(
      token,
      tmdbId: movie.tmdbId > 0 ? movie.tmdbId : int.tryParse(movie.id),
      imdbId: movie.imdbId,
      title: movie.title,
      isTv: movie.isTV,
    );
    if (!removed) {
      throw StateError('Trakt did not accept the watch-history removal.');
    }
  };
  libraryService.onPlaybackRemoved = (playbackId) async {
    final token = await authService.ensureTraktAccessToken();
    if (!settingsService.syncWatchHistory ||
        !authService.isLoggedIn ||
        token == null) {
      return;
    }
    final removed = await TraktService.removePlaybackItem(token, playbackId);
    if (!removed) {
      throw StateError('Trakt rejected playback removal for ID $playbackId.');
    }
  };

  // Same-LAN receiver: the TV resolves the requested title locally, using
  // its own provider configuration and stream credentials.
  final lanPlayback = LanPlaybackService.instance;
  await lanPlayback.initialize();
  lanPlayback.onUpdateReceived = (apkPath, fileName) async {
    final navContext = _navigatorKey.currentContext;
    if (navContext == null) return;
    await showLanUpdateInstallDialog(
      navContext,
      apkPath: apkPath,
      fileName: fileName,
    );
  };

  lanPlayback.onPlayCommand = (payload) async {
    final rawMovie = payload['movie'];
    if (rawMovie is! Map) return false;
    final movie = Movie.fromJson(Map<String, dynamic>.from(rawMovie));
    final navContext = _navigatorKey.currentContext;
    if (navContext == null) return false;
    final positionMs = (payload['positionMs'] as num?)?.toInt() ?? 0;
    final season = (payload['season'] as num?)?.toInt();
    final episode = (payload['episode'] as num?)?.toInt();
    unawaited(launchPlayer(
      navContext,
      movie,
      season: season,
      episode: episode,
      initialPosition: Duration(milliseconds: positionMs),
    ));
    return true;
  };

  // Single service responsible for BOTH streaming and downloads.
  final deliveryService = MediaDeliveryService(settingsService);
  await deliveryService.initialize();

  settingsService.addListener(deliveryService.applySettings);

  if (settingsService.traktClientId.isNotEmpty) {
    TraktService.customClientId = settingsService.traktClientId;
  }

  // Orchestrator takes both settings and delivery service.
  final orchestrator =
      MediaOrchestratorService(settingsService, deliveryService);

  // Set up the OS notification channel + runtime permission (Android only;
  // no-op on web) before the service can start raising notifications. A box
  // with an unusable notification manager still has to reach its first frame,
  // so this stays off the critical startup path.
  try {
    await OsNotifications.initialize();
  } catch (error) {
    debugPrint('[Notifications] OS channel unavailable: $error');
  }

  final notificationService = NotificationService(settingsService);
  await notificationService.initialize();
  deliveryService.addOnCompleteCallback(notificationService.onDownloadComplete);

  final liveTvService = LiveTvService();

  final movieProvider = MovieProvider(orchestrator);
  notificationService.attach(
    provider: movieProvider,
    library: libraryService,
    orchestrator: orchestrator,
  );
  movieProvider.loadHome();

  profileService.addListener(() {
    libraryService.bindToProfile(profileService.currentId);
  });

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: settingsService),
        ChangeNotifierProvider.value(value: authService),
        ChangeNotifierProvider.value(value: profileService),
        ChangeNotifierProvider.value(value: libraryService),
        ChangeNotifierProvider.value(value: deliveryService),
        ChangeNotifierProvider.value(value: liveTvService),
        ChangeNotifierProvider.value(value: notificationService),
        Provider<MediaOrchestratorService>.value(value: orchestrator),
        ChangeNotifierProvider.value(value: movieProvider),
      ],
      child: VyroApp(navigatorKey: _navigatorKey),
    ),
  );

  // Keep Trakt's cloud library aligned after sign-in, on startup, and when
  // the app returns to the foreground. The coordinator serializes requests
  // and throttles repeated auth/settings notifications.
  final traktSync = _TraktSyncLifecycle(
    auth: authService,
    settings: settingsService,
    library: libraryService,
  )..start();
  traktSync.syncNow();
}

/// Crash Reporting writes uncaught errors into the Diagnostics log, which the
/// Diagnostics screen can copy out. Off means the default console handling.
void _installCrashHandlers(SettingsService settings) {
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    if (settings.crashReportingEnabled) {
      DiagnosticService.instance.error(
        'Crash',
        details.exceptionAsString(),
        details.exception,
        details.stack,
      );
    }
  };
  WidgetsBinding.instance.platformDispatcher.onError = (error, stack) {
    if (settings.crashReportingEnabled) {
      DiagnosticService.instance.error(
        'Crash',
        'Uncaught platform error',
        error,
        stack,
      );
    }
    return false;
  };
}


/// Performs a guarded two-way Trakt sync at useful lifecycle boundaries.
class _TraktSyncLifecycle with WidgetsBindingObserver {
  _TraktSyncLifecycle({
    required this.auth,
    required this.settings,
    required this.library,
  });

  final AuthService auth;
  final SettingsService settings;
  final LibraryService library;
  bool _syncing = false;
  DateTime? _lastAttempt;

  void start() {
    WidgetsBinding.instance.addObserver(this);
    auth.addListener(syncNow);
    settings.addListener(syncNow);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) syncNow();
  }

  Future<void> syncNow() async {
    if (_syncing || !auth.isLoggedIn ||
        (!settings.syncWatchHistory && !settings.syncWatchlist)) {
      return;
    }
    final now = DateTime.now();
    if (_lastAttempt != null &&
        now.difference(_lastAttempt!) < const Duration(seconds: 45)) {
      return;
    }
    _syncing = true;
    _lastAttempt = now;
    try {
      final token = await auth.ensureTraktAccessToken();
      if (token == null || !auth.isLoggedIn) return;
      final ok = await library.syncFromTrakt(
        token,
        history: settings.syncWatchHistory,
        watchlist: settings.syncWatchlist,
      );
      if (ok) {
        DiagnosticService.instance.success(
          'TraktSync',
          'Trakt library sync completed.',
        );
      } else {
        DiagnosticService.instance.warning(
          'TraktSync',
          'Trakt library sync did not complete; it will retry at the next sync opportunity.',
        );
      }
    } catch (error, stackTrace) {
      DiagnosticService.instance.error(
        'TraktSync',
        'Automatic Trakt library sync failed.',
        error,
        stackTrace,
      );
    } finally {
      _syncing = false;
    }
  }
}
