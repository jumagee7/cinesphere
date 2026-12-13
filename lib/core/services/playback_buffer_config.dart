/// Centralised playback resilience knobs.
///
/// ExoPlayer's native LoadControl isn't reachable through the video_player
/// plugin, so the effective buffer is shaped from three places this config
/// drives:
///   1. Proxy segment prefetch depth (pre-buffering strategy)
///   2. Stall → quality-downgrade thresholds in the player
///   3. Throughput sampling cadence used for upgrade/downgrade decisions
///
/// Live streams get tighter values: the live edge has no seek-back cushion,
/// so reacting to a stall quickly matters more than holding a deep buffer.
class PlaybackBufferConfig {
  /// How many upcoming HLS segments the proxy prefetches ahead of the
  /// playhead. Deeper = smoother on jittery links, costlier upstream.
  final int prefetchSegments;

  /// How long the player must sit in buffering state before a stall counts
  /// toward a quality downgrade.
  final Duration stallDowngradeThreshold;

  /// Minimum gap between quality switches triggered by stalls.
  final Duration stallQualityCooldown;

  /// Consecutive slow throughput samples needed before stepping down a rung.
  final int slowSamplesToDowngrade;

  /// How often throughput is sampled (proxy-relayed bytes per interval).
  final Duration throughputSampleInterval;

  /// Bytes of segment cache the proxy may hold for prefetched segments.
  final int prefetchCacheBytes;

  /// When the user pins a concrete quality the variant can no longer be stepped
  /// down to fit a slow link, so the proxy keeps this many seconds of media read
  /// ahead of the playhead instead — jitter is absorbed by having the next
  /// segment already local rather than by changing the picture.
  final int readAheadSeconds;

  const PlaybackBufferConfig({
    this.prefetchSegments = 2,
    this.stallDowngradeThreshold = const Duration(milliseconds: 2500),
    this.stallQualityCooldown = const Duration(seconds: 20),
    this.slowSamplesToDowngrade = 3,
    this.throughputSampleInterval = const Duration(seconds: 3),
    this.prefetchCacheBytes = 32 * 1024 * 1024,
    this.readAheadSeconds = 45,
  });

  /// Tighter reaction for live TV: shorter stall fuse, faster sampling,
  /// deeper prefetch since there's no way to seek back into buffer.
  static const PlaybackBufferConfig live = PlaybackBufferConfig(
    prefetchSegments: 3,
    stallDowngradeThreshold: Duration(milliseconds: 1200),
    stallQualityCooldown: Duration(seconds: 8),
    slowSamplesToDowngrade: 2,
    throughputSampleInterval: Duration(seconds: 2),
    // The live window is short and the edge shifts, so a modest cushion.
    readAheadSeconds: 15,
  );

  /// Movies/episodes get the same resilience as live, tuned for VOD: the
  /// playhead can seek back into buffer so the stall fuse is a touch more
  /// forgiving, but prefetch runs deeper since there's no live edge racing
  /// the downloader.
  static const PlaybackBufferConfig vod = PlaybackBufferConfig(
    prefetchSegments: 4,
    stallDowngradeThreshold: Duration(milliseconds: 1500),
    stallQualityCooldown: Duration(seconds: 10),
    slowSamplesToDowngrade: 2,
    throughputSampleInterval: Duration(seconds: 2),
    // No live edge racing the downloader, so a pinned quality can bank a
    // generous cushion ahead of the playhead.
    readAheadSeconds: 45,
  );
}
