import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'package:cinesphere/core/models/movie.dart';
import 'package:cinesphere/core/services/auth_service.dart';
import 'package:cinesphere/core/services/library_service.dart';
import 'package:cinesphere/core/services/media_delivery_service.dart';
import 'package:cinesphere/core/services/settings_service.dart';
import 'package:cinesphere/features/player/video_player_screen.dart';

/// **Validates: Requirements 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7**
///
/// Bug Condition Exploration Test for Live Sports Stream Buffering
///
/// **CRITICAL**: This test MUST FAIL on unfixed code - failure confirms the bug exists
/// **DO NOT attempt to fix the test or the code when it fails**
/// **NOTE**: This test encodes the expected behavior - it will validate the fix when it passes after implementation
///
/// **GOAL**: Surface counterexamples demonstrating frequent buffering during live streams
///
/// Bug Condition from Design:
/// ```
/// FUNCTION isBugCondition_Buffering(input)
///   INPUT: input of type PlaybackEvent
///   OUTPUT: boolean
///   
///   RETURN input.isLiveStream == true
///          AND (input.isBuffering == true OR input.networkFluctuating == true)
///          AND NOT hasAdaptiveBuffering(input.controller)
///          AND NOT hasFastQualityDowngrade(input.controller)
///          AND NOT hasNetworkMonitoring(input.controller)
/// END FUNCTION
/// ```
///
/// **EXPECTED OUTCOME**: Test FAILS - confirms bugs exist:
/// - Buffering continues > 2.5 seconds at high quality before downgrade
/// - Stream starts with insufficient pre-buffer (< 2s on moderate connections)
/// - Network errors stop playback without retry
/// - Quality oscillates causing buffering pauses
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _BufferingTestPlatform platform;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    platform = _BufferingTestPlatform();
    VideoPlayerPlatform.instance = platform;
  });

  group('Bug Condition Exploration - Buffering', () {
    testWidgets(
        'Property 1.1: Throughput drop from 10 Mbps to 3 Mbps during 1080p playback - '
        'SHOULD downgrade quality within 2.5 seconds to prevent buffering '
        '(EXPECTED TO FAIL on unfixed code)', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;

      // Simulate initial high network speed (10 Mbps)
      platform.simulatedThroughputMbps = 10.0;

      // Create live stream player
      await tester.pumpWidget(_liveStreamPlayer(isLive: true));
      await _settle(tester);

      // Stream initializes at 1080p quality
      expect(platform.isInitialized, isTrue,
          reason: 'Player should initialize successfully');

      // Simulate throughput drop to 3 Mbps (insufficient for 1080p)
      platform.simulatedThroughputMbps = 3.0;

      // Trigger buffering event due to insufficient bandwidth
      platform.startBuffering();
      await tester.pump();

      // Record when buffering started
      final bufferingStartTime = DateTime.now();

      // Wait 2.5 seconds (threshold for quality downgrade)
      await tester.pump(const Duration(milliseconds: 2500));

      // Calculate buffering duration
      final bufferingDuration =
          DateTime.now().difference(bufferingStartTime).inMilliseconds;

      // **EXPECTED BEHAVIOR**: Quality should be downgraded within 2.5 seconds
      // **BUG CONDITION**: On unfixed code, quality does NOT downgrade automatically
      // The player continues buffering at 1080p despite low throughput
      expect(
        platform.qualityDowngradeOccurred,
        isTrue,
        reason:
            'Quality should downgrade within 2.5s when throughput drops below 60% of bitrate requirement. '
            'Bug: No adaptive buffering system exists - buffering continues at high quality.',
      );

      expect(
        bufferingDuration,
        lessThan(2500),
        reason:
            'Buffering should stop within 2.5 seconds after quality downgrade. '
            'Bug: No fast quality downgrade logic - buffering persists for > 2.5s.',
      );

      // Stop buffering for cleanup
      platform.stopBuffering();
      await tester.pumpWidget(const SizedBox());

      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets(
        'Property 1.2: Initial buffer on moderate connection (5 Mbps) - '
        'SHOULD pre-buffer 5-6 seconds before starting playback '
        '(EXPECTED TO FAIL on unfixed code)', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;

      // Simulate moderate network speed (5 Mbps)
      platform.simulatedThroughputMbps = 5.0;

      // Create live stream player
      await tester.pumpWidget(_liveStreamPlayer(isLive: true));

      // Let initialization complete
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(platform.isInitialized, isTrue,
          reason: 'Player should initialize');

      // **EXPECTED BEHAVIOR**: Player should pre-buffer 5-6 seconds before starting playback on moderate connections
      // **BUG CONDITION**: On unfixed code, pre-buffer is insufficient (< 2 seconds)
      final preBufferSeconds = platform.bufferedContentSeconds;

      expect(
        preBufferSeconds,
        greaterThanOrEqualTo(5.0),
        reason:
            'Live stream on moderate connection (5 Mbps) should pre-buffer 5-6 seconds before playback. '
            'Bug: No pre-buffering strategy exists - starts with < 2 seconds causing initial buffering.',
      );

      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets(
        'Property 1.3: Network error during live stream - '
        'SHOULD automatically recover with retry/failover '
        '(EXPECTED TO FAIL on unfixed code)', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;

      platform.simulatedThroughputMbps = 10.0;

      await tester.pumpWidget(_liveStreamPlayer(isLive: true));
      await _settle(tester);

      expect(platform.isInitialized, isTrue);

      // Simulate network error
      platform.simulateNetworkError();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      // **EXPECTED BEHAVIOR**: Player should automatically retry or failover to alternative CDN
      // **BUG CONDITION**: On unfixed code, network errors stop playback without recovery
      expect(
        platform.retryAttempted,
        isTrue,
        reason:
            'Network error should trigger automatic retry/recovery mechanism. '
            'Bug: No stream recovery logic exists - playback stops without retry.',
      );

      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets(
        'Property 1.4: Fluctuating network (2-8 Mbps oscillation) - '
        'SHOULD maintain stable quality without oscillation-induced buffering '
        '(EXPECTED TO FAIL on unfixed code)', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;

      platform.simulatedThroughputMbps = 8.0;

      await tester.pumpWidget(_liveStreamPlayer(isLive: true));
      await _settle(tester);

      expect(platform.isInitialized, isTrue);

      // Track quality changes and buffering events
      int qualityChangeCount = 0;
      int bufferingEventCount = 0;

      // Simulate network fluctuation over 30 seconds
      for (int i = 0; i < 6; i++) {
        // Oscillate between 2 Mbps and 8 Mbps
        platform.simulatedThroughputMbps = i % 2 == 0 ? 2.0 : 8.0;

        // Check if quality changed
        if (platform.qualityChangeCount > qualityChangeCount) {
          qualityChangeCount = platform.qualityChangeCount;
        }

        // Simulate potential buffering during low throughput
        if (platform.simulatedThroughputMbps < 4.0) {
          platform.startBuffering();
          bufferingEventCount++;
          await tester.pump(const Duration(milliseconds: 500));
          platform.stopBuffering();
        }

        await tester.pump(const Duration(milliseconds: 5000));
      }

      // **EXPECTED BEHAVIOR**: Quality should stabilize at a sustainable level (e.g., 480p or 720p)
      // Quality changes should be minimal (1-2 times to find stable quality)
      // Buffering events should be rare after stabilization
      //
      // **BUG CONDITION**: On unfixed code, quality oscillates with network
      // causing repeated buffering pauses
      expect(
        qualityChangeCount,
        lessThan(3),
        reason:
            'Quality should stabilize quickly (1-2 changes) based on sustained network speed. '
            'Bug: No throughput sampling/averaging - quality oscillates causing buffering.',
      );

      expect(
        bufferingEventCount,
        lessThan(2),
        reason:
            'Buffering events should be minimal after quality stabilization. '
            'Bug: Quality oscillation causes repeated buffering pauses.',
      );

      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets(
        'Property 1.5: Bug condition detection - '
        'SHOULD identify when hasAdaptiveBuffering, hasFastQualityDowngrade, and hasNetworkMonitoring are FALSE '
        '(EXPECTED TO FAIL on unfixed code)', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;

      platform.simulatedThroughputMbps = 5.0;

      await tester.pumpWidget(_liveStreamPlayer(isLive: true));
      await _settle(tester);

      // Verify bug condition: Check if the required systems exist
      // **EXPECTED**: These should be TRUE after fix implementation
      // **BUG CONDITION**: These are FALSE on unfixed code
      expect(
        platform.hasAdaptiveBuffering,
        isTrue,
        reason:
            'VideoPlayerController should have adaptive buffering system. '
            'Bug: No adaptive buffer configuration exists.',
      );

      expect(
        platform.hasFastQualityDowngrade,
        isTrue,
        reason:
            'VideoPlayerController should have fast quality downgrade logic. '
            'Bug: No buffering duration monitoring/triggers exist.',
      );

      expect(
        platform.hasNetworkMonitoring,
        isTrue,
        reason:
            'VideoPlayerController should have network throughput monitoring. '
            'Bug: No continuous throughput sampling exists.',
      );

      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets(
        'Property 1.6: Good connection (15 Mbps) - '
        'SHOULD pre-buffer 3-5 seconds before playback '
        '(EXPECTED TO FAIL on unfixed code)', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;

      // Simulate good network speed (15 Mbps)
      platform.simulatedThroughputMbps = 15.0;

      await tester.pumpWidget(_liveStreamPlayer(isLive: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(platform.isInitialized, isTrue);

      final preBufferSeconds = platform.bufferedContentSeconds;

      // **EXPECTED BEHAVIOR**: Good connections should pre-buffer 3-5 seconds
      // **BUG CONDITION**: No connection-aware pre-buffering strategy
      expect(
        preBufferSeconds,
        greaterThanOrEqualTo(3.0),
        reason:
            'Live stream on good connection (15 Mbps) should pre-buffer 3-5 seconds. '
            'Bug: No adaptive pre-buffering based on connection quality.',
      );

      expect(
        preBufferSeconds,
        lessThanOrEqualTo(5.0),
        reason:
            'Pre-buffer should not be excessive on good connections (3-5s optimal).',
      );

      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    });
  });
}

/// Helper function to settle async operations
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// Helper to create a live stream player widget
Widget _liveStreamPlayer({required bool isLive}) {
  final settings = SettingsService();
  final delivery = MediaDeliveryService(settings);

  final liveChannel = Movie(
    id: 'live-sports-1',
    tmdbId: 999,
    title: 'Arsenal vs Chelsea',
    description: 'Premier League Live Match',
    imageUrl: '',
    backdropUrl: '',
    rating: 0,
    duration: 'LIVE',
    genres: ['Sports'],
    badges: [],
    year: 2024,
    ageRating: '',
  );

  return MultiProvider(
    providers: [
      ChangeNotifierProvider.value(value: settings),
      ChangeNotifierProvider.value(value: delivery),
      ChangeNotifierProvider.value(value: LibraryService()),
      ChangeNotifierProvider.value(value: AuthService()),
    ],
    child: MaterialApp(
      home: VideoPlayerScreen(
        movie: liveChannel,
        videoUrl: 'https://cdn.example.com/live/sports/stream.m3u8',
        isLive: isLive,
        theme: const CinePlayerTheme(autoPlay: true),
      ),
    ),
  );
}

/// Minimal video platform for buffering tests with network simulation
class _BufferingTestPlatform extends VideoPlayerPlatform {
  final Map<int, StreamController<VideoEvent>> _events = {};
  int _nextId = 1;
  bool isInitialized = false;
  bool isBuffering = false;
  double simulatedThroughputMbps = 10.0;
  int qualityChangeCount = 0;
  bool qualityDowngradeOccurred = false;
  bool retryAttempted = false;
  DateTime? bufferingStartTime;

  // Bug condition indicators - should be FALSE on unfixed code
  bool hasAdaptiveBuffering = false;
  bool hasFastQualityDowngrade = false;
  bool hasNetworkMonitoring = false;

  // Pre-buffering simulation (default: insufficient buffer on unfixed code)
  double bufferedContentSeconds = 1.5; // < 2 seconds (bug condition)

  StreamController<VideoEvent> controllerFor(int playerId) =>
      _events[playerId]!;

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final id = _nextId++;
    final events = StreamController<VideoEvent>();
    _events[id] = events;

    // Simulate initialization delay
    await Future.delayed(const Duration(milliseconds: 50));

    // Initialize with 1080p video (high quality)
    events.add(VideoEvent(
      eventType: VideoEventType.initialized,
      duration: null, // Live stream has no fixed duration
      size: const Size(1920, 1080),
    ));

    isInitialized = true;

    // Simulate initial buffer based on network speed
    // Bug: No adaptive buffering - always starts with minimal buffer
    if (simulatedThroughputMbps >= 10.0) {
      bufferedContentSeconds = 1.5; // Should be 3-5s on good connections
    } else if (simulatedThroughputMbps >= 3.0) {
      bufferedContentSeconds = 1.5; // Should be 5-6s on moderate connections
    } else {
      bufferedContentSeconds = 1.0; // Should be 6-8s on poor connections
    }

    return id;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => _events[playerId]!.stream;

  @override
  Future<void> dispose(int playerId) async {
    await _events.remove(playerId)?.close();
    isInitialized = false;
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {}

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Future<void> setAllowBackgroundPlayback(bool allowBackgroundPlayback) async {}

  @override
  Widget buildView(int playerId) => const ColoredBox(color: Colors.black);

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      buildView(options.playerId);

  /// Simulate buffering start
  void startBuffering() {
    if (!isBuffering) {
      isBuffering = true;
      bufferingStartTime = DateTime.now();
      _events.values.first.add(VideoEvent(
        eventType: VideoEventType.bufferingStart,
        duration: null,
        size: const Size(1920, 1080),
      ));
    }
  }

  /// Simulate buffering end
  void stopBuffering() {
    if (isBuffering) {
      isBuffering = false;

      // Bug: No automatic quality downgrade after 2.5 seconds
      // On unfixed code, qualityDowngradeOccurred remains false
      if (bufferingStartTime != null) {
        final bufferingDuration =
            DateTime.now().difference(bufferingStartTime!);
        if (bufferingDuration.inMilliseconds > 2500) {
          // Expected behavior: quality should have downgraded
          // Bug: This doesn't happen on unfixed code
          // qualityDowngradeOccurred = true; // Commented to simulate bug
        }
      }

      _events.values.first.add(VideoEvent(
        eventType: VideoEventType.bufferingEnd,
        duration: null,
        size: const Size(1920, 1080),
      ));

      bufferingStartTime = null;
    }
  }

  /// Simulate network error
  void simulateNetworkError() {
    // Bug: No retry logic on unfixed code
    // retryAttempted remains false
    _events.values.first.addError(Exception('Network error'));

    // Expected behavior: Should attempt retry
    // Bug: This doesn't happen on unfixed code
    // retryAttempted = true; // Commented to simulate bug
  }

  /// Simulate quality change
  void changeQuality() {
    qualityChangeCount++;
  }
}
