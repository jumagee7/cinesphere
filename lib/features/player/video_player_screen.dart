import 'dart:async';
import 'dart:ui' show FontFeature, FrameTiming, ImageFilter;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_chrome_cast/flutter_chrome_cast.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:subtitle/subtitle.dart' as sub_pkg;
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../core/models/movie.dart';
import '../../core/services/auth_service.dart';
import '../../core/services/device_volume.dart';
import '../../core/services/library_service.dart';
import '../../core/services/settings_service.dart';
import '../../core/services/media_delivery_service.dart';
import '../../core/services/camera_copy_status_service.dart';
import '../../core/services/platform_media_channel.dart';
import '../../core/services/stream_resolver_service.dart'
    show AudioTrackOption, SubtitleTrack;
import '../../core/services/subtitle_service.dart';
import '../../core/services/tmdb_service.dart';
import '../../core/services/trakt_service.dart';
import '../../core/services/video_service.dart';
import '../../core/services/stream_proxy_service.dart';
import '../../core/services/cast_bridge_service.dart';
import '../../core/services/playback_buffer_config.dart';
import '../../core/services/diagnostic_service.dart' as diagnostics;
import '../../core/services/intro_times_service.dart';
import '../../core/services/lan_playback_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../shared/widgets/tv_focus.dart';
import '../../shared/widgets/cine_spinner.dart';
import '../settings/diagnostics_screen.dart';
import '../../core/utils/file_player_helper_native.dart'
    if (dart.library.html) '../../core/utils/file_player_helper_web.dart'
    as file_player;
import '../../core/utils/web_fullscreen_stub.dart'
    if (dart.library.js_interop) '../../core/utils/web_fullscreen_web.dart'
    as web_fullscreen;

/// Parses subtitle text on a worker isolate. This callback must remain top-level:
/// passing an instance-method closure here can capture the player State (and
/// its Timer/controllers), which are not sendable across isolate boundaries.
Future<List<sub_pkg.Subtitle>> _parseSubtitleContent(
  ({String content, sub_pkg.SubtitleType type}) input,
) async {
  final controller = sub_pkg.SubtitleController(
    provider: sub_pkg.SubtitleProvider.fromString(
      data: input.content,
      type: input.type,
    ),
  );
  await controller.initial();
  return controller.subtitles;
}

typedef _PlaybackProgress = ({
  Duration position,
  Duration duration,
  Duration buffered,
});

/// Theming / behaviour knobs for [VideoPlayerScreen]. Everything has a
/// sensible default, so callers can pass a partially-configured instance.
class CinePlayerTheme {
  final Color accent;
  final Color trackColor;
  final Color bufferedColor;
  final Color controlsBackground;
  final Color iconColor;
  final double iconSize;
  final double seekBarHeight;
  final double seekBarThumb;
  final Duration controlsAutoHide;
  final Duration controlsAnimDuration;
  final Curve controlsAnimCurve;
  final Duration skipStep;
  final List<double> playbackSpeeds;
  final bool showSkipButtons;
  final bool showSpeedButton;
  final bool showVolumeButton;
  final bool showFullscreenButton;
  final bool showFitButton;
  final bool showCastButton;
  final bool showSubtitleButton;
  final bool showRotationLockButton;
  final bool showMoreButton;
  final bool enableDoubleTapSkip;
  final bool enableLongPressBoost;
  final double longPressBoostSpeed;
  final bool autoPlay;
  final bool loop;

  /// Default playback speed applied on first play. Mirrors [SettingsService.playbackSpeed].
  final double defaultSpeed;

  /// Whether subtitles start enabled. Mirrors [SettingsService.subtitlesEnabled].
  final bool subtitlesOn;

  const CinePlayerTheme({
    this.accent = AppColors.secondary,
    this.trackColor = const Color(0x55FFFFFF),
    this.bufferedColor = const Color(0x88FFFFFF),
    this.controlsBackground = const Color(0xB3000000),
    this.iconColor = Colors.white,
    this.iconSize = 26,
    this.seekBarHeight = 4,
    this.seekBarThumb = 14,
    this.controlsAutoHide = const Duration(seconds: 3),
    this.controlsAnimDuration = const Duration(milliseconds: 260),
    this.controlsAnimCurve = Curves.easeOutCubic,
    this.skipStep = const Duration(seconds: 10),
    this.playbackSpeeds = const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0],
    this.showSkipButtons = true,
    this.showSpeedButton = true,
    this.showVolumeButton = true,
    this.showFullscreenButton = true,
    this.showFitButton = true,
    this.showCastButton = true,
    this.showSubtitleButton = true,
    this.showRotationLockButton = true,
    this.showMoreButton = true,
    this.enableDoubleTapSkip = true,
    this.enableLongPressBoost = true,
    this.longPressBoostSpeed = 2.0,
    this.autoPlay = true,
    this.loop = false,
    this.defaultSpeed = 1.0,
    this.subtitlesOn = false,
  });

  static const CinePlayerTheme defaults = CinePlayerTheme();
}

/// Fully custom in-app video player. Plays the bundled demo asset by default
/// so every card in the catalog has something to show; pass [videoUrl] or
/// [assetPath] to override.
class VideoPlayerScreen extends StatefulWidget {
  static int _activePlaybackInstances = 0;
  static bool get hasActivePlayback => _activePlaybackInstances > 0;

  final Movie movie;
  final String? videoUrl;
  final String? assetPath;
  final bool isTrailer;
  final CinePlayerTheme theme;
  final Map<String, String>? headers;
  final String? cdn;
  final bool isCameraCopy;
  final int? season;
  final int? episode;
  final List<SubtitleTrack> subtitles;
  final List<AudioTrackOption> audioTracks;

  /// Master playlist body already fetched during resolution; the local proxy
  /// serves it for the first manifest request to shave a round trip.
  final String? masterPlaylist;

  /// Upstream CDN hostnames whose `.m3u8` manifests are XOR-obfuscated at `.txt`.
  final List<String> obfHosts;

  /// Offline playlist playback (downloads): prev/next stay inside the caller's
  /// list and never fall back to resolving a network stream.
  final bool downloadPlayback;

  /// Linear live TV: no watch history, progress, scrobbling, intro detection
  /// or episode navigation — the stream has no beginning or end to track.
  final bool isLive;
  final Duration? initialPosition;

  final VoidCallback? onPlayNext;
  final VoidCallback? onPlayPrevious;
  final ValueChanged<EpisodeItem>? onSelectDownloadedEpisode;

  const VideoPlayerScreen({
    super.key,
    required this.movie,
    this.videoUrl,
    this.assetPath,
    this.isTrailer = false,
    this.theme = CinePlayerTheme.defaults,
    this.headers,
    this.cdn,
    this.isCameraCopy = false,
    this.season,
    this.episode,
    this.subtitles = const [],
    this.audioTracks = const [],
    this.masterPlaylist,
    this.obfHosts = const [],
    this.downloadPlayback = false,
    this.isLive = false,
    this.initialPosition,
    this.onPlayNext,
    this.onPlayPrevious,
    this.onSelectDownloadedEpisode,
  });

  /// Convenience constructor for playing a raw HTTP/HTTPS URL (e.g. a licensed
  /// stream resolved by [MediaDeliveryService]) without a full [Movie] object.
  /// Creates a minimal stub Movie unless [movie] is supplied.
  factory VideoPlayerScreen.fromUrl({
    required String url,
    required String title,
    Movie? movie,
    CinePlayerTheme theme = CinePlayerTheme.defaults,
    Map<String, String>? headers,
    String? cdn,
    bool isCameraCopy = false,
    int? season,
    int? episode,
    List<AudioTrackOption> audioTracks = const [],
    String? masterPlaylist,
    bool downloadPlayback = false,
    bool isLive = false,
    Duration? initialPosition,
    VoidCallback? onPlayNext,
    VoidCallback? onPlayPrevious,
    ValueChanged<EpisodeItem>? onSelectDownloadedEpisode,
  }) {
    final target = movie ??
        Movie(
          id: '__standalone__',
          tmdbId: 0,
          title: title,
          description: '',
          imageUrl: '',
          backdropUrl: '',
          rating: 0,
          duration: '',
          genres: [],
          badges: [],
          year: 0,
          ageRating: '',
        );
    return VideoPlayerScreen(
      movie: target,
      videoUrl: url,
      theme: theme,
      headers: headers,
      cdn: cdn,
      isCameraCopy: isCameraCopy,
      season: season,
      episode: episode,
      audioTracks: audioTracks,
      masterPlaylist: masterPlaylist,
      downloadPlayback: downloadPlayback,
      isLive: isLive,
      initialPosition: initialPosition,
      onPlayNext: onPlayNext,
      onPlayPrevious: onPlayPrevious,
      onSelectDownloadedEpisode: onSelectDownloadedEpisode,
    );
  }

  @override
  State<VideoPlayerScreen> createState() => _VideoPlayerScreenState();
}

class _VideoPlayerScreenState extends State<VideoPlayerScreen>
    with WidgetsBindingObserver {
  VideoPlayerController? _controller;
  final ValueNotifier<_PlaybackProgress> _playbackProgressNotifier =
      ValueNotifier((
    position: Duration.zero,
    duration: Duration.zero,
    buffered: Duration.zero,
  ));
  final ValueNotifier<bool> _playingNotifier = ValueNotifier(false);
  final ValueNotifier<bool> _bufferingNotifier = ValueNotifier(false);
  String? _error;

  MediaDeliveryService? _delivery;
  bool _castStarting = false;
  bool _pipEnabled = false;
  bool _pipSupported = false;
  bool _inPip = false;
  bool? _lastReportedPlaying;

  String? get _resolvedCdn {
    if (_activeCdn != null && _activeCdn!.isNotEmpty) return _activeCdn;
    if (_activeUrl != null && _activeUrl!.isNotEmpty) {
      final uri = Uri.tryParse(_activeUrl!);
      if (uri != null && uri.host.isNotEmpty) {
        if (uri.host == '127.0.0.1' || uri.host == 'localhost') {
          final orig =
              _activeHeaders?['X-Original-Host'] ?? _activeHeaders?['Referer'];
          if (orig != null) {
            final origUri = Uri.tryParse(orig);
            if (origUri != null && origUri.host.isNotEmpty) return origUri.host;
          }
        } else {
          return uri.host;
        }
      }
    }
    if (_activeAsset != null && _activeAsset!.isNotEmpty) {
      return 'Bundled Asset';
    }
    return null;
  }

  bool _controlsVisible = true;
  final GlobalKey _controlsKey = GlobalKey();
  Timer? _hideTimer;

  /// Resting focus for the player surface. A remote never taps to dismiss the
  /// chrome, so the auto-hide moves the ring here instead of leaving it on a
  /// control that is about to fade out; the next D-pad press wakes the chrome
  /// from this node.
  final FocusNode _playerFocusNode =
      FocusNode(debugLabel: 'CinePlayerSurface', skipTraversal: true);

  /// The big play/pause control, so the ring can be restored to the obvious
  /// starting point when the chrome comes back.
  final FocusNode _playFocusNode = FocusNode(debugLabel: 'CinePlayerPlay');

  /// "Play next" on the auto-next HUD. That overlay is added to the tree without
  /// owning the ring, so a remote with the chrome hidden had nothing to press
  /// and the focus went dead the moment the episode ended.
  final FocusNode _nextUpFocusNode = FocusNode(debugLabel: 'CinePlayerNextUp');

  /// Retry on the error card; the surface has no traversal candidates, so a
  /// remote needs the ring parked here when playback fails.
  final FocusNode _errorRetryFocusNode =
      FocusNode(debugLabel: 'CinePlayerRetry');

  bool _isFullscreen = false;
  bool _isScrubbing = false;
  double _dragPositionSeconds = 0;
  double _volume = 1.0;
  bool _muted = false;
  double _speed = 1.0;

  /// While true the player follows the system volume: the gesture writes the
  /// device level and the stream itself stays at full scale.
  bool _deviceVolumeMode = false;

  /// Level the device had when the player opened, restored on exit.
  double? _volumeOnEnter;
  StreamSubscription<double>? _deviceVolumeSubscription;

  PlayerFitMode _fitMode = PlayerFitMode.contain;
  final double _customZoomScale = 1.0;
  bool _rotationLocked = false;
  bool _subtitlesOn = false;
  int _subtitleDelayMs = 0;
  String _currentSubtitleText = '';
  final ValueNotifier<String> _displaySubtitleNotifier = ValueNotifier('');
  List<sub_pkg.Subtitle>? _subtitleCues;
  SubtitleTrack? _selectedSubtitleTrack;
  int _subtitleLoadSeq = 0;
  bool _loadingExternalSubs = false;
  bool _externalSubsFetched = false;
  final ValueNotifier<int> _subtitleSheetVersion = ValueNotifier<int>(0);
  final FocusNode _subtitleSheetInitialFocusNode =
      FocusNode(debugLabel: 'Subtitle sheet initial option');
  bool _boostActive = false;
  double? _lastNonBoostSpeed;
  bool _tvLayout = false;

  int _rippleId = 0;
  _RippleSide? _rippleSide;

  Timer? _scrobbleTimer;
  DateTime? _lastLocalProgressPersistAt;
  bool _progressFlushInFlight = false;
  bool _traktStopSent = false;
  bool _traktScrobbleInFlight = false;
  DateTime? _lastTraktScrobbleAt;
  double _lastTraktScrobbleProgress = -1;
  bool _traktExitSyncScheduled = false;
  Timer? _tapDebounceTimer;
  static const int _kDebounceMs = 220;

  // ── Skip Intro / Auto-next state ────────────────────────────────────────
  static const int _kNextEpisodeCountdownSeconds = 8;
  bool _showSkipIntro = false;
  final ValueNotifier<bool> _skipIntroVisibilityNotifier = ValueNotifier(false);
  bool _skipIntroDismissed = false;
  EpisodeSegments? _introSegments;
  String? _introSegmentsKey;
  bool _autoIntroSkipped = false;
  bool _showNextEpisode = false;
  int _nextEpisodeCountdown = _kNextEpisodeCountdownSeconds;
  final ValueNotifier<bool> _nextEpisodeVisibilityNotifier =
      ValueNotifier(false);
  final ValueNotifier<int> _nextEpisodeCountdownNotifier =
      ValueNotifier(_kNextEpisodeCountdownSeconds);
  Timer? _nextEpisodeTimer;
  bool _preloadedNextEpisode = false;
  bool _nextEpisodeDismissed = false;
  PlayableSource? _preloadedNextSource;
  int? _seasonEpisodeMax;
  Future<int?>? _seasonEpisodeMaxFuture;
  final Map<int, String> _seasonEpisodeTitles = {};

  /// Ring target for the Skip Intro HUD, which is added to the tree without
  /// owning focus — mirrors [_nextUpFocusNode] so a remote can press it.
  final FocusNode _skipIntroFocusNode =
      FocusNode(debugLabel: 'CinePlayerSkipIntro');

  // ── Episodes side panel ─────────────────────────────────────────────────
  bool _showEpisodesPanel = false;
  bool _isOffline = false;
  final ScrollController _episodesScrollController = ScrollController();
  final FocusNode _episodesCloseFocusNode =
      FocusNode(debugLabel: 'CinePlayerEpisodesClose');
  final FocusScopeNode _episodesListFocusScope = FocusScopeNode(
    debugLabel: 'CinePlayerEpisodesList',
    directionalTraversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final Map<int, FocusNode> _episodeCardFocusNodes = {};
  List<EpisodeItem>? _seasonEpisodes;
  Future<List<EpisodeItem>>? _seasonEpisodesFuture;
  int? _episodesSeason;

  /// Bumped whenever the panel opens/closes so an in-flight camera-copy probe
  /// stops touching state for a panel that is no longer on screen.
  int _episodeProbeSeq = 0;

  /// Per-episode camera-copy status, learned by probing each episode's source.
  /// Only episodes confirmed to be camera recordings get a badge.
  final Map<int, bool> _episodeCamFlags = {};

  // ── In-place source switching ───────────────────────────────────────────
  // The source and episode currently loaded. Starting from the widget values,
  // they move when next/previous or a server change swaps the media, so the
  // route (and its landscape/fullscreen state) is never rebuilt.
  String? _activeUrl;
  String? _activeAsset;
  Map<String, String>? _activeHeaders;
  String? _activeCdn;
  bool _activeIsCameraCopy = false;
  List<SubtitleTrack> _activeSubtitles = const [];
  List<String> _activeObfHosts = const [];
  int? _seasonOverride;
  int? _episodeOverride;
  String? _episodeTitleOverride;
  bool _swappingSource = false;

  int _currentProviderIndex = 0;
  final List<String> _triedStreamUrls = [];
  bool _isSwitchingStream = false;
  bool _isPlayingOfflineSource = false;
  Duration? _pendingSeekPosition;
  int? _lastReportedVideoHeight;

  // ── Gesture Controls (Brightness & Volume) ──────────────────────────────
  double _brightness = 1.0;
  final ValueNotifier<double> _brightnessNotifier = ValueNotifier<double>(1.0);
  final ValueNotifier<({bool visible, _GestureKind kind, double value})>
      _gestureHudNotifier = ValueNotifier(
    (visible: false, kind: _GestureKind.brightness, value: 1.0),
  );
  Timer? _gestureHudTimer;
  _GestureKind _activeGestureKind = _GestureKind.brightness;
  bool _isDraggingGesture = false;
  DateTime _ignoreDeviceVolumeUntil = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastDeviceVolumeWriteAt = DateTime.fromMillisecondsSinceEpoch(0);
  double _lastWrittenDeviceVolume = -1.0;
  DateTime _lastBrightnessWriteAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool? _lastAppliedControllerMute;
  double? _lastAppliedControllerVol;

  /// Last playback flag seen by [_onTick]; used to arm the chrome auto-hide
  /// once the decoder actually starts (play() is asynchronous).
  bool _wasPlaying = false;

  // ── Quality Selection & Network Adaptation ──────────────────────────────
  // The ladder is used by the adaptive engine and must only contain concrete,
  // selectable variants — not the sentinel values auto/highest, which have no
  // fixed bitrate and no place in the rung arithmetic.
  static const List<VideoQuality> _qualityLadder = [
    VideoQuality.sd480, // rung 0
    VideoQuality.hd720, // rung 1
    VideoQuality.fullHd1080, // rung 2
    VideoQuality.uhd4k, // rung 3
  ];

  VideoQuality _quality = VideoQuality.auto; // user preference
  int? _manualResolutionHeight;
  // Connectivity establishes the non-TV starting ceiling shortly after init.
  // TV Auto has its own explicit 1080p start target below.
  VideoQuality _linkQuality = VideoQuality.hd720; // ceiling from link type
  VideoQuality _servedQuality = VideoQuality.hd720; // variant served now
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  Timer? _qualitySampleTimer;
  DateTime? _lastQualitySampleAt;
  DateTime? _bufferingSince;
  DateTime _qualityGraceUntil = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _seekQualityGraceUntil = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastQualitySwitch = DateTime.fromMillisecondsSinceEpoch(0);
  int _slowSamples = 0;
  int _fastSamples = 0;
  bool _qualityReloadScheduled = false;
  bool _controllerReplacementInProgress = false;
  int _controllerReplacementCount = 0;
  bool _nativeVideoTrackSelectionUnavailable = false;
  int _controllerInitRequestId = 0;
  bool _currentControllerUsesProxy = false;
  bool _forceNetworkProxyFallback = false;
  DateTime? _controllerInitStartedAt;
  DateTime? _controllerInitializedAt;
  bool _firstPlaybackProgressLogged = false;
  int _uiFrameCount = 0;
  int _slowUiFrameCount = 0;
  int _maxUiBuildFrameMs = 0;
  int _maxUiRasterFrameMs = 0;
  DateTime _lastUiFrameSummaryAt = DateTime.now();

  // ── Audio track selection ────────────────────────────────────────────────
  List<AudioTrackOption> _audioTracks = const [];

  /// Language code of the chosen audio rendition; '' = automatic.
  String _audioLanguage = '';

  // ── Playback intent & stall recovery ─────────────────────────────────────
  /// What the user asked for, independent of ExoPlayer's buffering state.
  bool _wantsPlayback = false;
  Timer? _stallWatchdogTimer;
  Duration _lastStallPosition = Duration.zero;
  DateTime _lastStallProgressAt = DateTime.now();
  int _stallNudges = 0;
  DateTime _lastStallReload = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime? _bufferingDiagnosticStartedAt;

  // ── Decode-bound stall detection ──────────────────────────────────────────
  // A decoder that can't keep up (weak TV SoC, software-decoded HEVC/Hi10)
  // produces a different signature than a network stall: ExoPlayer keeps
  // reporting isPlaying, isBuffering stays false, and the buffered-ahead
  // window stays healthy — only the position clock stops advancing while
  // frames drop. The watchdog below watches for exactly that.
  Duration _lastProgressPosition = Duration.zero;
  DateTime? _playbackFreezeSince;
  DateTime _lastDecodeStallAction = DateTime.fromMillisecondsSinceEpoch(0);

  /// Master playlist handed over by the resolver, consumed by the first proxy
  /// start only — reloads fetch fresh so a rotated playlist is picked up.
  String? _pendingManifest;

  VideoQuality get _preferredQuality {
    if (_quality == VideoQuality.auto) {
      // Auto has no TV-specific ceiling: a TV box climbs the same ladder a
      // phone does, so the sampler can promote all the way to 1080p (and the
      // native ABR can reach the top variant) instead of stalling at 720p.
      return VideoQuality.fullHd1080;
    }
    // highest means "use the best the link allows" — treat it as the top rung.
    if (_quality == VideoQuality.highest) return VideoQuality.uhd4k;
    return _quality;
  }

  /// True when the user pinned a concrete resolution.
  ///
  /// Only [VideoQuality.auto] (and [VideoQuality.highest], "best the link
  /// allows") are adaptive. A concrete pick is a promise the picture won't
  /// change, so the throughput sampler and the stall detector must leave it
  /// alone — the proxy's sustained read-ahead absorbs link jitter instead of a
  /// silent step down.
  bool get _qualityLocked {
    switch (_quality) {
      case VideoQuality.auto:
      case VideoQuality.highest:
        return false;
      case VideoQuality.sd480:
      case VideoQuality.hd720:
      case VideoQuality.fullHd1080:
      case VideoQuality.uhd4k:
        return true;
    }
  }

  /// Quality adaptation only applies to network streams — local files and
  /// bundled assets can't be re-fetched at a lower bitrate.
  bool get _isNetworkPlayback {
    final url = _activeUrl;
    return url != null &&
        (url.startsWith('http://') || url.startsWith('https://'));
  }

  bool get _supportsQualitySelection {
    final url = _activeUrl?.toLowerCase();
    return _isNetworkPlayback &&
        url != null &&
        (!url.contains('.mp4') ||
            url.contains('.m3u8') ||
            url.contains('/hls') ||
            url.contains('/playlist') ||
            widget.masterPlaylist != null ||
            _pendingManifest != null);
  }

  // Native track selection is only reliable when ExoPlayer receives the
  // provider's original multi-variant manifest. The proxy deliberately
  // publishes one selected rendition, so proxy-backed Auto must switch by
  // rewriting the manifest and reloading at the current playhead.
  bool get _usesNativeVideoTrackSelection =>
      !kIsWeb &&
      !_currentControllerUsesProxy &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS) &&
      _supportsQualitySelection &&
      !_nativeVideoTrackSelectionUnavailable;

  // The proxy always receives a concrete rendition for adaptive playback;
  // direct streams may still use ExoPlayer's native Auto/Highest selection.
  VideoQuality get _proxyQualityTarget {
    if (_quality == VideoQuality.auto || _quality == VideoQuality.highest) {
      // The proxy measures upstream throughput itself. Give it one concrete
      // rendition at a time; leaving all variants in the manifest lets
      // ExoPlayer's loopback bandwidth meter choose a misleading quality.
      return _currentControllerUsesProxy ? _servedQuality : VideoQuality.auto;
    }
    return _servedQuality;
  }

  /// Proxied Auto starts at 720p, then promotes only after sustained upstream
  /// throughput and buffer headroom prove that 1080p is safe. Starting at the
  /// connectivity ceiling made Auto begin above the link's real capacity.
  VideoQuality get _autoStartQuality => VideoQuality.hd720;

  /// True when current playback is served from local offline storage or downloaded media.
  bool get _isCurrentSourceOffline =>
      _isPlayingOfflineSource ||
      !_isNetworkPlayback ||
      (_activeAsset != null && _activeAsset!.isNotEmpty);

  /// True when HLS Auto mode can rely on ExoPlayer's native multi-variant ABR
  /// without tearing down and recreating [VideoPlayerController] mid-playback.
  ///
  /// Never true while playing through the local stream proxy: ExoPlayer's
  /// bandwidth meter would measure loopback throughput instead of the real
  /// upstream link and pin the top variant, causing endless rebuffering on
  /// slower connections. Through the proxy our own ladder takes over — it
  /// samples actual relayed upstream bytes (same path TV layout already uses).
  bool get _usesNativeAutoAbr =>
      _quality == VideoQuality.auto &&
      !_tvLayout &&
      !_currentControllerUsesProxy &&
      !_isCurrentSourceOffline &&
      _supportsQualitySelection &&
      _usesNativeVideoTrackSelection;

  static int _rungOf(VideoQuality q) {
    switch (q) {
      case VideoQuality.sd480:
        return 0;
      case VideoQuality.hd720:
        return 1;
      case VideoQuality.fullHd1080:
        return 2;
      case VideoQuality.uhd4k:
      // highest is treated as the ceiling rung so the sampler can climb all
      // the way to 4K when the link allows it.
      case VideoQuality.highest:
        return 3;
      // auto is not a concrete rung — callers should resolve it to
      // _preferredQuality before calling _rungOf.
      case VideoQuality.auto:
        return 2; // safe fallback: 1080p
    }
  }

  static VideoQuality _qualityAtRung(int rung) =>
      _qualityLadder[rung.clamp(0, _qualityLadder.length - 1)];

  /// Sustained throughput (bytes/sec) a variant needs to play without
  /// stalling. These are deliberately conservative: real-world encodes run
  /// well above the nominal rung bitrate, and underestimating here is what
  /// let the ladder promote onto a rung the link couldn't actually hold —
  /// the promote-then-stall-then-demote cycle users saw as periodic stutter.
  static int _bitrateOf(VideoQuality q) {
    switch (_rungOf(q)) {
      case 0:
        return 300000;   // ~480p: 2.4 Mbps
      case 1:
        return 700000;   // ~720p: 5.6 Mbps
      case 3:
        return 4500000;  // ~4K: 36 Mbps
      default:
        return 1500000;  // ~1080p: 12 Mbps
    }
  }

  /// Pushes the current quality policy to the proxy: which variant to target
  /// for the manifest, and whether the user pinned it so prefetch runs its
  /// sustained read-ahead instead of the adaptive lookahead.
  void _applyProxyQuality() {
    final proxy = StreamProxyService.instance;
    if (_manualResolutionHeight case final height?) {
      proxy.setQualityTargetHeight(height);
      proxy.setQualityPinned(true);
      return;
    }
    proxy
      ..setQualityTarget(_proxyQualityTarget)
      ..setQualityPinned(_qualityLocked);
  }

  /// Applies a quality rung. Direct streams use native track selection;
  /// proxy-backed streams rewrite the master manifest and reload at the playhead.
  void _setServedQuality(VideoQuality next, {String? note}) {
    if (!_supportsQualitySelection) return;
    // `auto` is only meaningful where native ABR can honour it. Through the
    // proxy it would re-serve every variant and hand rendition choice back to
    // ExoPlayer's loopback-speed ABR — resolve it to the ladder's start rung.
    if (next == VideoQuality.auto && _currentControllerUsesProxy) {
      next = _autoStartQuality;
    }
    final sameFixed = next != VideoQuality.auto &&
        _servedQuality != VideoQuality.auto &&
        _rungOf(next) == _rungOf(_servedQuality);
    if (next == _servedQuality || sameFixed) return;
    setState(() => _servedQuality = next);
    _applyProxyQuality();
    _slowSamples = 0;
    _fastSamples = 0;
    _lastQualitySwitch = DateTime.now();
    _qualityGraceUntil = DateTime.now().add(const Duration(seconds: 8));
    diagnostics.DiagnosticService.instance.info(
      'VideoPlayer',
      'Quality switched to ${next.name}${note != null ? ' ($note)' : ''}',
    );
    if (_usesNativeVideoTrackSelection) {
      final controller = _controller;
      if (controller != null && controller.value.isInitialized) {
        unawaited(_selectNativeVideoQuality(controller, next));
      }
      // The requested rung is not the decoded output yet. The quality pill
      // remains tied to controller.value.size and will update only after the
      // decoder confirms the new rendition; do not announce a downgrade early.
      return;
    }

    // Deferred: this can be reached from the controller's own listener.
    if (!_qualityReloadScheduled && !_controllerReplacementInProgress) {
      _qualityReloadScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _qualityReloadScheduled = false;
        if (mounted) {
          unawaited(
            _reloadAtCurrentPosition(reason: 'quality switch to ${next.name}'),
          );
        }
      });
    }
  }

  Future<void> _selectNativeVideoQuality(
    VideoPlayerController controller,
    VideoQuality quality,
  ) async {
    try {
      // `auto` means "let ABR choose" — but through the proxy every segment
      // download measures as loopback speed, so ABR would pin the top variant
      // regardless of the real link. Proxied Auto is driven by our throughput
      // ladder instead: resolve it to the concrete rung being served.
      if (quality == VideoQuality.auto && _currentControllerUsesProxy) {
        quality = _servedQuality == VideoQuality.auto
            ? _autoStartQuality
            : _servedQuality;
      }
      if (!controller.isVideoTrackSupportAvailable()) {
        throw UnsupportedError('Native video track selection is unavailable.');
      }
      final tracks = await controller.getVideoTracks();
      if (!mounted || controller != _controller) return;
      if (tracks.isEmpty) {
        throw StateError('The stream did not expose selectable video tracks.');
      }

      if (quality == VideoQuality.auto) {
        await controller.selectVideoTrack(null);
        diagnostics.DiagnosticService.instance.info(
          'VideoPlayer',
          'Native adaptive video track selection enabled '
              '(session=$_sessionId)',
        );
        return;
      }

      final targetHeight = switch (quality) {
        VideoQuality.sd480 => 480,
        VideoQuality.hd720 => 720,
        VideoQuality.fullHd1080 => 1080,
        VideoQuality.uhd4k || VideoQuality.highest => 2160,
        VideoQuality.auto => 0,
      };
      final candidates = tracks
          .map((track) => (track: track, height: _videoTrackHeight(track)))
          .where((entry) => entry.height != null)
          .toList()
        ..sort((a, b) => a.height!.compareTo(b.height!));
      if (candidates.isEmpty) {
        throw StateError('The stream did not report video track resolutions.');
      }
      final atOrBelow = candidates.where((entry) {
        return entry.height! <= targetHeight;
      });
      final selected = atOrBelow.isEmpty ? candidates.first : atOrBelow.last;
      await controller.selectVideoTrack(selected.track);
      diagnostics.DiagnosticService.instance.info(
        'VideoPlayer',
        'Native video track selected: ${selected.height}p '
            '(requested=${quality.name}, session=$_sessionId)',
      );
    } catch (error) {
      if (!mounted || controller != _controller) return;
      _nativeVideoTrackSelectionUnavailable = true;
      _applyProxyQuality();
      diagnostics.DiagnosticService.instance.warning(
        'VideoPlayer',
        'Native video track selection failed; falling back to proxy quality '
            'switching: $error',
      );
      unawaited(
        _reloadAtCurrentPosition(
          reason: 'native video track selection fallback',
        ),
      );
    }
  }

  int? _videoTrackHeight(VideoTrack track) {
    final height = track.height;
    if (height != null && height > 0) return height;
    final label = track.label;
    if (label == null) return null;
    final match = RegExp(r'(\d{3,4})p', caseSensitive: false).firstMatch(label);
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  EdgeInsets _playerSnackBarMargin() {
    final media = MediaQuery.of(context);
    final side = ((media.size.width - 420) / 2).clamp(16.0, 10000.0).toDouble();
    final bottom = (media.size.height - media.padding.top - 96)
        .clamp(0.0, 10000.0)
        .toDouble();
    return EdgeInsets.fromLTRB(side, media.padding.top + 8, side, bottom);
  }

  void _showQualityNote(String text) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
        content: Text(text,
            style: const TextStyle(color: Colors.white, fontSize: 13)),
        duration: const Duration(seconds: 3),
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.surfaceContainerHigh,
      ),
    );
  }

  void _showCameraCopyWarning() {
    if (!mounted || !_activeIsCameraCopy) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
        content: const Text(
          'Provider labels this as a camera recording; picture or audio may be poor.',
        ),
        duration: const Duration(seconds: 7),
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.surfaceContainerHigh,
        action: SnackBarAction(
          label: 'Switch source',
          onPressed: _switchStream,
        ),
      ),
    );
  }

  void _recordControllerReplacement(String reason, Duration position) {
    _controllerReplacementCount++;
    diagnostics.DiagnosticService.instance.info(
      'VideoPlayer',
      'Replacing controller #$_controllerReplacementCount '
          '(reason=$reason, session=$_sessionId, '
          'position=${position.inSeconds}s, requested=${_quality.name}, '
          'served=${_servedQuality.name})',
    );
  }

  Future<void> _reloadAtCurrentPosition({required String reason}) async {
    final c = _controller;
    if (!_isNetworkPlayback || _controllerReplacementInProgress) return;
    // Not ready yet: the proxy already has the new target, and the manifest
    // fetch during startup will honor it — no need to force a restart.
    if (c == null || !c.value.isInitialized) return;
    final currentPos = c.value.position;
    final isLive = widget.isLive;
    final wasPlaying = _wantsPlayback;
    _controllerReplacementInProgress = true;
    _controllerInitRequestId++;
    final replacementRequestId = _controllerInitRequestId;
    _recordControllerReplacement(reason, currentPos);
    // Live HLS is a moving window: never restore an expired timestamp.
    _pendingSeekPosition = isLive ? null : currentPos;
    if (isLive) {
      diagnostics.DiagnosticService.instance.info(
        'VideoPlayer',
        'Live stream replacement will resume at live edge '
            '(reason=$reason, previousPosition=${currentPos.inSeconds}s, '
            'session=$_sessionId)',
      );
    }
    _bufferingDiagnosticStartedAt = null;
    c.removeListener(_onTick);
    _controller = null;
    try {
      await c.pause();
    } catch (error) {
      diagnostics.DiagnosticService.instance.warning(
        'VideoPlayer',
        'Could not pause controller before replacement: $error',
      );
    }
    try {
      await c.dispose();
    } catch (error) {
      diagnostics.DiagnosticService.instance.warning(
        'VideoPlayer',
        'Could not dispose controller before replacement: $error',
      );
    }
    if (!mounted || replacementRequestId != _controllerInitRequestId) return;
    _resetPlaybackNotifiers();
    _lastStallPosition = currentPos;
    _lastStallProgressAt = DateTime.now();
    _initController();
    unawaited(
      _restoreAfterReload(
        currentPos,
        wasPlaying,
        _controllerInitRequestId,
      ),
    );
  }

  /// Reapplies position/play state once the replacement controller for a
  /// quality switch has finished initializing (avoids a fixed-delay race).
  Future<void> _restoreAfterReload(
    Duration position,
    bool wasPlaying,
    int requestId,
  ) async {
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (mounted &&
        requestId == _controllerInitRequestId &&
        DateTime.now().isBefore(deadline)) {
      final c = _controller;
      if (c != null && c.value.isInitialized) {
        try {
          if (!widget.isLive) {
            await c.seekTo(position);
          } else {
            diagnostics.DiagnosticService.instance.info(
              'VideoPlayer',
              'Live HLS replacement initialized at live edge '
                  '(session=$_sessionId)',
            );
          }
          if (wasPlaying) await c.play();
        } catch (error) {
          diagnostics.DiagnosticService.instance.warning(
            'VideoPlayer',
            'Could not restore playback after controller replacement: $error',
          );
        }
        return;
      }
      await Future.delayed(const Duration(milliseconds: 150));
    }
    if (mounted && requestId == _controllerInitRequestId) {
      diagnostics.DiagnosticService.instance.warning(
        'VideoPlayer',
        'Controller replacement did not initialize before restore timeout '
            '(session=$_sessionId)',
      );
    }
  }

  void _onConnectivityChanged(List<ConnectivityResult> results) {
    if (!mounted) return;
    final offline =
        results.isEmpty || results.every((r) => r == ConnectivityResult.none);
    if (offline != _isOffline) {
      _isOffline = offline;
      setState(() {});
    }
    VideoQuality linkQuality;
    if (results.contains(ConnectivityResult.wifi) ||
        results.contains(ConnectivityResult.ethernet)) {
      // Same ceiling for every device shape — TV Auto is no longer pinned to
      // 720p, it follows the link up to 1080p like a phone does.
      linkQuality = VideoQuality.fullHd1080;
    } else if (results.contains(ConnectivityResult.mobile)) {
      linkQuality = VideoQuality.hd720;
    } else {
      linkQuality = VideoQuality.sd480;
    }
    if (linkQuality == _linkQuality) return;
    setState(() => _linkQuality = linkQuality);
    _slowSamples = 0;
    _fastSamples = 0;
    // 'none' is usually a momentary drop-out: don't yank quality mid-playback,
    // the stall detector will react if playback actually breaks.
    // In native Auto HLS ABR mode, ExoPlayer adapts bitrate smoothly at
    // segment boundaries — do not tear down and recreate the controller.
    // TV is excluded because it uses the proxy-controlled quality ladder and
    // starts at its explicit 1080p target; the sampler handles later downgrades.
    if (_quality == VideoQuality.auto &&
        _isNetworkPlayback &&
        _supportsQualitySelection &&
        !_usesNativeAutoAbr &&
        !_tvLayout &&
        linkQuality != VideoQuality.sd480) {
      _setServedQuality(linkQuality);
    }
  }

  /// A seek causes temporary buffering and an atypical throughput sample.
  /// Treat it as a position change, not evidence of a weak connection.
  void _suppressQualityForSeek() {
    final until = DateTime.now().add(const Duration(seconds: 12));
    if (until.isAfter(_seekQualityGraceUntil)) _seekQualityGraceUntil = until;
    if (until.isAfter(_qualityGraceUntil)) _qualityGraceUntil = until;
    _slowSamples = 0;
    _fastSamples = 0;
    _bufferingSince = null;
    // Discard bytes accumulated before/during the seek. The next sample must
    // represent steady playback at the new position.
    StreamProxyService.instance.takeRelayedBytes();
    _lastQualitySampleAt = DateTime.now();
  }

  void _startQualitySampling() {
    _qualitySampleTimer?.cancel();
    if (!_supportsQualitySelection) return;
    StreamProxyService.instance.takeRelayedBytes();
    _lastQualitySampleAt = null;
    _qualitySampleTimer = Timer.periodic(
        _bufferConfig.throughputSampleInterval, (_) => _sampleThroughput());
  }

  /// Samples real media throughput and walks the quality ladder down when the
  /// link can't keep up, back up when it recovers. Downgrades are also driven
  /// by rebuffering stalls (see [_trackPlaybackHealth]) so a link that jitters
  /// around the bitrate still settles on a playable variant.
  Future<void> _sampleThroughput() async {
    if (!_supportsQualitySelection) return;
    final relayed = StreamProxyService.instance.takeRelayedBytes();
    final now = DateTime.now();
    final since = _lastQualitySampleAt;
    _lastQualitySampleAt = now;
    final elapsedSec = since == null
        ? _bufferConfig.throughputSampleInterval.inMilliseconds / 1000.0
        : now.difference(since).inMilliseconds / 1000.0;
    if (!mounted) return;
    if (_usesNativeAutoAbr) return;
    // A pinned resolution is a promise the picture won't change: a throughput
    // dip must not quietly step it down. The proxy reads further ahead instead.
    if (_qualityLocked) return;
    final c = _controller;
    if (c == null ||
        !c.value.isInitialized ||
        !c.value.isPlaying ||
        _controllerReplacementInProgress ||
        _swappingSource ||
        _isSwitchingStream) {
      return;
    }
    if (_isScrubbing ||
        now.isBefore(_seekQualityGraceUntil) ||
        now.isBefore(_qualityGraceUntil) ||
        elapsedSec < 1) {
      return;
    }

    int bytesPerSec;
    if (StreamProxyService.instance.isRunning && relayed > 0) {
      bytesPerSec = (relayed / elapsedSec).round();
    } else {
      // A zero proxy-byte sample can mean the proxy is serving its existing
      // buffer, not that the connection is slow. Use the device network
      // counter in that case so Auto can detect recovery while buffered media
      // is being consumed and avoid getting stuck at a downgraded rung.
      bytesPerSec = await PlatformMediaChannel.getNetworkSpeed();
      if (!mounted || bytesPerSec <= 0) return;
    }

    final rung = _rungOf(_servedQuality);
    final bitrate = _bitrateOf(_servedQuality);
    final nextRung = rung + 1;
    final canClimb = nextRung <= _rungOf(_preferredQuality);
    // Headroom is measured against the rung we'd climb TO, not the one we're
    // on — clearing the current rung's need says nothing about whether the
    // link can hold the next one, and promoting on that margin is what caused
    // the promote→stall→demote stutter cycle.
    final climbNeed =
        canClimb ? _bitrateOf(_qualityAtRung(nextRung)) * 1.2 : double.infinity;
    // Only promote when both the upstream link and the actual playback buffer
    // have enough headroom. This prevents a fast sample taken during a short
    // burst from triggering a resolution switch just before the buffer empties.
    final bufferedEnd = c.value.buffered.isEmpty
        ? Duration.zero
        : c.value.buffered.last.end;
    final bufferedAhead = bufferedEnd > c.value.position
        ? bufferedEnd - c.value.position
        : Duration.zero;
    final upgradeBufferTarget =
        Duration(seconds: _tvLayout ? 15 : 10);
    if (bytesPerSec < bitrate * 0.6) {
      _fastSamples = 0;
      _slowSamples++;
      if (_slowSamples >= _bufferConfig.slowSamplesToDowngrade && rung > 0) {
        StreamProxyService.instance.warmLowQualityVariant();
        _setServedQuality(_qualityAtRung(rung - 1), note: 'Low network');
      }
    } else if (canClimb &&
        bytesPerSec >= climbNeed &&
        bufferedAhead >= upgradeBufferTarget &&
        !c.value.isBuffering) {
      _slowSamples = 0;
      _fastSamples++;
      // TV boxes need a longer proving run before climbing — their decoders,
      // not just the link, have to hold the higher rung.
      final needed = _tvLayout ? 6 : 4;
      if (_fastSamples >= needed) {
        _setServedQuality(_qualityAtRung(nextRung));
      }
    } else {
      _slowSamples = 0;
      _fastSamples = 0;
    }
  }

  void _trackPlaybackHealth(VideoPlayerValue value) {
    final now = DateTime.now();
    // isPlaying is false while buffering (playWhenReady && state==READY), so
    // the user's intent — not value.isPlaying — decides whether a stall counts.
    if (!_supportsQualitySelection ||
        _usesNativeAutoAbr ||
        // Never trade a pinned resolution away for smoothness — a stall on a
        // locked variant is survivable by the read-ahead chain, a resolution
        // that keeps changing under the user is not.
        _qualityLocked ||
        !_wantsPlayback ||
        !value.isBuffering ||
        _isScrubbing ||
        _controllerReplacementInProgress ||
        _swappingSource ||
        _isSwitchingStream ||
        now.isBefore(_qualityGraceUntil) ||
        now.isBefore(_seekQualityGraceUntil)) {
      _bufferingSince = null;
      return;
    }
    _bufferingSince ??= now;
    if (now.difference(_bufferingSince!) <
        _bufferConfig.stallDowngradeThreshold) {
      return;
    }
    _bufferingSince = null;
    if (now.difference(_lastQualitySwitch) <
        _bufferConfig.stallQualityCooldown) {
      return;
    }
    final rung = _rungOf(_servedQuality);
    if (rung == 0) return;
    StreamProxyService.instance.warmLowQualityVariant();
    _setServedQuality(_qualityAtRung(rung - 1), note: 'Slow network');
  }

  // ── Stall watchdog ───────────────────────────────────────────────────────

  /// Some streams keep ExoPlayer in a permanent rebuffer where a manual
  /// pause/play is the only way to un-stick it. Watch the position while the
  /// user wants playback and nudge (then reload) when it stops advancing.
  void _startStallWatchdog() {
    _stallWatchdogTimer?.cancel();
    if (!_isNetworkPlayback) return;
    _lastStallPosition = Duration.zero;
    _lastStallProgressAt = DateTime.now();
    _stallNudges = 0;
    _stallWatchdogTimer =
        Timer.periodic(const Duration(seconds: 2), (_) => _checkForStall());
  }

  void _checkForStall() {
    if (!mounted) return;
    // Note: no _usesNativeAutoAbr early-return here. Native ABR manages
    // quality, but it cannot recover a permanently hung load — the pause/play
    // nudge and manifest reload below are safe under native ABR too.
    if (_controllerReplacementInProgress ||
        _swappingSource ||
        _isSwitchingStream) {
      return;
    }
    final c = _controller;
    if (c == null || !c.value.isInitialized) {
      _lastStallProgressAt = DateTime.now();
      return;
    }
    final v = c.value;
    final now = DateTime.now();
    if (_wantsPlayback && v.isPlaying && !v.isBuffering && !_isScrubbing) {
      _noteDecodeStall(v, now);
    } else {
      _playbackFreezeSince = null;
    }
    if (!_wantsPlayback || v.isPlaying || _isScrubbing || v.hasError) {
      _lastStallPosition = v.position;
      _lastStallProgressAt = now;
      return;
    }
    if (v.position != _lastStallPosition) {
      _lastStallPosition = v.position;
      _lastStallProgressAt = now;
      return;
    }
    final stalledFor = now.difference(_lastStallProgressAt);
    if (stalledFor < const Duration(seconds: 6)) return;
    if (now.difference(_lastStallReload) < const Duration(seconds: 20)) return;

    _lastStallProgressAt = now;
    _stallNudges++;
    // The link may not sustain the current quality — warm the lowest variant
    // around the playhead so a downgrade lands on cached segments.
    StreamProxyService.instance.warmLowQualityVariant();
    if (_stallNudges.isOdd) {
      diagnostics.DiagnosticService.instance.warning(
        'VideoPlayer',
        'Playback stalled ${stalledFor.inSeconds}s while buffering — nudging pause/play',
      );
      c.pause();
      Future.delayed(const Duration(milliseconds: 250), () {
        if (!mounted || _controller != c || !_wantsPlayback) return;
        c.play();
      });
      return;
    }

    _stallNudges = 0;
    _lastStallReload = now;
    // Fetch a fresh manifest on explicit stall recovery in case CDN rotated tokens.
    _pendingManifest = null;
    diagnostics.DiagnosticService.instance.warning(
      'VideoPlayer',
      'Playback stuck ${stalledFor.inSeconds}s — reloading stream at current position',
    );
    unawaited(_reloadAtCurrentPosition(reason: 'stall watchdog recovery'));
  }

  /// Watches for a decoder-bound stall: the user wants playback, ExoPlayer
  /// reports playing, nothing is rebuffering, and the buffer ahead is deep —
  /// yet the position clock has not advanced for several watchdog ticks.
  /// That combination means frames are being dropped faster than they're
  /// rendered (overloaded decoder), which no amount of network tuning fixes.
  /// The only lever left is a lower rung, so step down once per cooldown.
  void _noteDecodeStall(VideoPlayerValue v, DateTime now) {
    if (widget.isLive) return;
    final initializedAt = _controllerInitializedAt;
    if (initializedAt == null ||
        now.difference(initializedAt) < const Duration(seconds: 10)) {
      _playbackFreezeSince = null;
      return;
    }
    // Position must have actually started — startup sits at zero while the
    // first frames decode, which is not a stall.
    if (v.position < const Duration(seconds: 3)) {
      _playbackFreezeSince = null;
      return;
    }
    final bufferedAhead = v.buffered.isEmpty
        ? Duration.zero
        : v.buffered.last.end - v.position;
    if (bufferedAhead < const Duration(seconds: 6)) {
      // Shallow buffer: this is a network problem, the other paths own it.
      _playbackFreezeSince = null;
      return;
    }
    if (v.position != _lastProgressPosition) {
      _lastProgressPosition = v.position;
      _playbackFreezeSince = null;
      return;
    }
    _playbackFreezeSince ??= now;
    final frozenFor = now.difference(_playbackFreezeSince!);
    if (frozenFor < const Duration(seconds: 12)) return;
    _playbackFreezeSince = now; // re-arm so it can fire again after cooldown
    if (now.difference(_lastDecodeStallAction) <
        const Duration(seconds: 45)) {
      return;
    }
    _lastDecodeStallAction = now;
    final rung = _rungOf(_servedQuality);
    diagnostics.DiagnosticService.instance.warning(
      'VideoPlayer',
      'Position frozen ${frozenFor.inSeconds}s with '
          '${bufferedAhead.inSeconds}s buffered ahead — decoder-bound stall '
          '(served=${_servedQuality.name}, rung=$rung)',
    );
    if (rung == 0 || _qualityLocked) return;
    StreamProxyService.instance.warmLowQualityVariant();
    _setServedQuality(
      _qualityAtRung(rung - 1),
      note: 'Decoder overload',
    );
  }

  /// One-shot kick after startup: if the stream initialized but never started
  /// on its own, a pause/play cycle reliably gets ExoPlayer going.
  void _schedulePlaybackKick(VideoPlayerController c) {
    Future.delayed(const Duration(milliseconds: 1500), () async {
      if (!mounted || _controller != c || !_wantsPlayback) return;
      final v = c.value;
      if (!v.isInitialized || v.hasError || v.isPlaying) return;
      diagnostics.DiagnosticService.instance.info(
        'VideoPlayer',
        'Playback did not auto-start — sending pause/play kick',
      );
      try {
        await c.pause();
        await Future.delayed(const Duration(milliseconds: 250));
        if (!mounted || _controller != c || !_wantsPlayback) return;
        await c.play();
      } catch (_) {}
    });
  }

  /// Adopts the system volume as the player's starting level and keeps the
  /// two in sync. Falls back silently to player-only volume where the
  /// platform exposes no system volume (web).
  Future<void> _bindDeviceVolume() async {
    if (!DeviceVolume.supported) return;
    DeviceVolume.configure();
    final entry = await DeviceVolume.read();
    if (!mounted) return;
    if (entry == null) return;
    _volumeOnEnter = entry;
    _deviceVolumeMode = true;
    _deviceVolumeSubscription = DeviceVolume.listen(_onDeviceVolumeChanged);
    setState(() {
      _volume = entry;
      _muted = entry == 0;
    });
    _applyControllerVolume();
  }

  void _onDeviceVolumeChanged(double level) {
    if (!mounted) return;
    // Ignore hardware volume observer callbacks while swiping (or immediately
    // after a swipe write) so quantized hardware volume steps don't fight the
    // finger or make the HUD bounce/stutter.
    if (_isDraggingGesture ||
        DateTime.now().isBefore(_ignoreDeviceVolumeUntil)) {
      return;
    }
    final clamped = level.clamp(0.0, 1.0);
    final hud = _gestureHudNotifier.value;
    if (hud.visible && hud.kind == _GestureKind.volume) {
      _gestureHudNotifier.value =
          (visible: true, kind: _GestureKind.volume, value: clamped);
    }
    if ((clamped - _volume).abs() < 0.005 && _muted == (clamped == 0)) return;
    // A hardware volume-up event must also unmute the video controller.
    // Updating only the UI/player state leaves the controller at zero volume
    // when playback originally started muted.
    if (_controlsVisible) {
      setState(() {
        _volume = clamped;
        _muted = clamped == 0;
      });
    } else {
      _volume = clamped;
      _muted = clamped == 0;
    }
    _applyControllerVolume();
  }

  /// Pushes [_volume]/[_muted] to the stream. In device mode the stream stays
  /// at full scale — the system mixer owns the loudness — so mute is the only
  /// thing that still touches the controller.
  void _applyControllerVolume([VideoPlayerController? target]) {
    final c = target ?? _controller;
    if (c == null) return;
    if (_deviceVolumeMode) {
      if (target == null && _lastAppliedControllerMute == _muted) return;
      _lastAppliedControllerMute = _muted;
      c.setVolume(_muted ? 0 : 1.0);
    } else {
      final targetVol = _muted ? 0.0 : _volume;
      if (target == null &&
          _lastAppliedControllerVol != null &&
          (_lastAppliedControllerVol! - targetVol).abs() < 0.005) {
        return;
      }
      _lastAppliedControllerVol = targetVol;
      c.setVolume(targetVol);
    }
  }

  void _applyBrightness(double value, {bool fromGesture = false}) {
    final clamped = value.clamp(0.05, 1.0);
    _brightness = clamped;
    _brightnessNotifier.value = clamped;
    if (fromGesture) {
      _gestureHudNotifier.value =
          (visible: true, kind: _GestureKind.brightness, value: clamped);
    }
    final now = DateTime.now();
    if (!fromGesture ||
        now.difference(_lastBrightnessWriteAt) >=
            const Duration(milliseconds: 24)) {
      _lastBrightnessWriteAt = now;
      unawaited(ScreenBrightness.instance
          .setApplicationScreenBrightness(clamped)
          .catchError((_) {}));
    }
    if (!fromGesture) {
      _settingsService?.setPlayerBrightness(clamped);
    }
  }

  void _onVerticalDragStart(
    DragStartDetails details,
    double screenWidth,
    double screenHeight,
  ) {
    _gestureHudTimer?.cancel();
    _isDraggingGesture = true;
    final isLeft = details.globalPosition.dx < screenWidth / 2;
    _activeGestureKind = isLeft ? _GestureKind.brightness : _GestureKind.volume;
    _gestureHudNotifier.value = (
      visible: true,
      kind: _activeGestureKind,
      value: isLeft ? _brightness : _volume,
    );
    // PopScope reads this transient GUI state, so rebuild it when the HUD
    // appears even if the controls themselves are hidden.
    if (mounted) setState(() {});
  }

  void _onVerticalDragUpdate(DragUpdateDetails details, double screenHeight) {
    final delta = -(details.primaryDelta ?? 0.0) / (screenHeight * 0.7);
    if (delta == 0.0) return;

    if (_activeGestureKind == _GestureKind.brightness) {
      _applyBrightness(_brightness + delta, fromGesture: true);
    } else {
      _setVolume(_volume + delta, fromGesture: true);
    }
  }

  void _onVerticalDragEnd(DragEndDetails details) {
    _isDraggingGesture = false;
    if (_activeGestureKind == _GestureKind.volume) {
      _ignoreDeviceVolumeUntil =
          DateTime.now().add(const Duration(milliseconds: 350));
      if (_deviceVolumeMode &&
          (_volume - _lastWrittenDeviceVolume).abs() > 0.002) {
        _lastWrittenDeviceVolume = _volume;
        unawaited(DeviceVolume.write(_volume));
      }
      if (mounted && _controlsVisible) {
        setState(() {});
      }
    } else {
      unawaited(ScreenBrightness.instance
          .setApplicationScreenBrightness(_brightness)
          .catchError((_) {}));
      _settingsService?.setPlayerBrightness(_brightness);
    }
    _gestureHudTimer?.cancel();
    _gestureHudTimer = Timer(const Duration(milliseconds: 1000), () {
      if (mounted) {
        final cur = _gestureHudNotifier.value;
        _gestureHudNotifier.value =
            (visible: false, kind: cur.kind, value: cur.value);
        setState(() {});
      }
    });
  }

  /// Actual decoded output size only. A requested/manual resolution is a
  /// target, not proof of the rendition currently being decoded.
  int get _reportedVideoHeight {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return 0;
    final size = controller.value.size;
    final width = size.width.round();
    final height = size.height.round();
    // Portrait video is commonly encoded as 1080x1920 but is still a
    // 1080-class rendition. Use the shorter dimension for the p-label.
    final actual = width > 0 && height > 0
        ? (width < height ? width : height)
        : 0;
    return actual > 0 ? actual : 0;
  }

  String get _qualityPillLabel {
    final height = _reportedVideoHeight;
    if (height > 0) return '${height}p';
    // Never present a requested target as the actual decoded resolution.
    if (_manualResolutionHeight case final target?) return '${target}p target';
    // Native HLS Auto may change renditions without the proxy's served rung
    // tracking those changes. Do not present that rung as the actual output.
    if (_quality == VideoQuality.auto) return 'Auto';
    final targetHeight = switch (_quality) {
      VideoQuality.sd480 => 480,
      VideoQuality.hd720 => 720,
      VideoQuality.fullHd1080 => 1080,
      VideoQuality.uhd4k || VideoQuality.highest => 2160,
      VideoQuality.auto => 0,
    };
    return targetHeight > 0 ? '${targetHeight}p target' : 'Resolution —';
  }

  static String _qualityShortName(VideoQuality q) {
    switch (q) {
      case VideoQuality.uhd4k:
        return '4K';
      case VideoQuality.fullHd1080:
        return '1080p';
      case VideoQuality.highest:
        return 'Best';
      case VideoQuality.hd720:
        return '720p';
      case VideoQuality.sd480:
        return '480p';
      case VideoQuality.auto:
        return 'Auto';
    }
  }

  // ── Audio tracks ─────────────────────────────────────────────────────────

  static String _audioKey(AudioTrackOption track) =>
      (track.language.isNotEmpty ? track.language : track.label).toLowerCase();

  /// Picks the rendition to start with: saved preference → English → the
  /// manifest default → the first track advertised.
  String _initialAudioLanguage(String saved) {
    if (_audioTracks.isEmpty) return '';
    final savedKey = saved.toLowerCase();
    if (savedKey.isNotEmpty) {
      for (final t in _audioTracks) {
        if (_audioKey(t) == savedKey) return _audioKey(t);
      }
    }
    for (final t in _audioTracks) {
      final label = t.label.toLowerCase();
      if ((t.language.isNotEmpty && (t.matches('en') || t.matches('eng'))) ||
          label.contains('english')) {
        return _audioKey(t);
      }
    }
    for (final t in _audioTracks) {
      if (t.isDefault) return _audioKey(t);
    }
    return _audioKey(_audioTracks.first);
  }

  AudioTrackOption? get _selectedAudioTrack {
    if (_audioTracks.isEmpty || _audioLanguage.isEmpty) return null;
    final key = _audioLanguage.toLowerCase();
    for (final t in _audioTracks) {
      if (_audioKey(t) == key) return t;
    }
    return null;
  }

  String? get _proxyAudioLanguage =>
      _audioLanguage.isEmpty ? null : _audioLanguage;

  String get _audioPillLabel {
    final track = _selectedAudioTrack;
    if (track == null) return 'Audio';
    final label = track.label.isNotEmpty ? track.label : track.language;
    if (label.length <= 12) return label;
    return '${label.substring(0, 11)}…';
  }

  bool get _canPickAudio => _isNetworkPlayback && _audioTracks.length > 1;

  /// Restarts the stream with the proxy pinned to [track]'s rendition, then
  /// resumes at the same position (video_player has no track-selection API).
  void _selectAudioTrack(AudioTrackOption track) {
    final key = _audioKey(track);
    if (key == _audioLanguage) return;
    setState(() => _audioLanguage = key);
    context.read<SettingsService>().setAudioLanguage(key);
    StreamProxyService.instance.setAudioTarget(_proxyAudioLanguage);
    _qualityGraceUntil = DateTime.now().add(const Duration(seconds: 8));
    diagnostics.DiagnosticService.instance.info(
      'VideoPlayer',
      'Audio track switched to ${track.label.isEmpty ? key : track.label} ($key)',
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(
            _reloadAtCurrentPosition(reason: 'audio track switch to $key'));
      }
    });
  }

  Future<void> _pickAudio() async {
    if (_audioTracks.isEmpty) return;
    _hideTimer?.cancel();
    final selected = await showModalBottomSheet<AudioTrackOption>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.72,
          ),
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 14),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Row(
                    children: [
                      const Icon(Icons.graphic_eq_rounded,
                          color: AppColors.secondary, size: 22),
                      const SizedBox(width: 10),
                      Text('Audio Track',
                          style: AppTheme.cardTitle
                              .copyWith(color: AppColors.white)),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                ..._audioTracks.map((track) {
                  final isSelected = _audioKey(track) == _audioLanguage;
                  return ListTile(
                    dense: true,
                    leading: Icon(
                      isSelected
                          ? Icons.radio_button_checked_rounded
                          : Icons.radio_button_off_rounded,
                      color: isSelected ? _theme.accent : Colors.white54,
                      size: 20,
                    ),
                    title: Text(
                      track.label.isNotEmpty ? track.label : track.language,
                      style: TextStyle(
                        color: isSelected ? _theme.accent : Colors.white,
                        fontWeight:
                            isSelected ? FontWeight.w700 : FontWeight.w400,
                      ),
                    ),
                    subtitle: track.language.isEmpty
                        ? null
                        : Text(
                            track.language.toUpperCase(),
                            style: TextStyle(
                                color: Colors.white.withValues(alpha: 0.6),
                                fontSize: 11),
                          ),
                    onTap: () => Navigator.pop(ctx, track),
                  );
                }),
                const SizedBox(height: 16),
              ],
            ),
          ),
        ),
      ),
    );

    if (selected != null) _selectAudioTrack(selected);
    _showControls();
  }

  double get _subtitleFontSize {
    try {
      final size = context.read<SettingsService>().subtitleSize;
      switch (size) {
        case SubtitleSize.small:
          return 13.0;
        case SubtitleSize.medium:
          return 16.0;
        case SubtitleSize.large:
          return 20.0;
      }
    } catch (_) {
      return 15.0;
    }
  }

  Future<void> _initPip() async {
    if (!_pipEnabled) return;
    final supported = await _delivery?.isPipSupported() ?? false;
    if (!supported || !mounted) return;
    _pipSupported = true;
    PlatformMediaChannel.listen(
      onAction: _onPipAction,
      onModeChanged: _onPipModeChanged,
    );
    await _delivery?.setAutoPip(enable: true);
    _syncPipState();
  }

  Future<void> _onPipAction(String action) async {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    switch (action) {
      case 'play':
        _wantsPlayback = true;
        await c.play();
      case 'pause':
        _wantsPlayback = false;
        await c.pause();
      case 'rewind':
        _suppressQualityForSeek();
        await c.seekTo(_clampSeek(c.value.position - _theme.skipStep));
      case 'forward':
        _suppressQualityForSeek();
        await c.seekTo(_clampSeek(c.value.position + _theme.skipStep));
    }
    _syncPipState();
  }

  Duration _clampSeek(Duration target) {
    final dur = _controller?.value.duration ?? Duration.zero;
    if (target < Duration.zero) return Duration.zero;
    if (dur > Duration.zero && target > dur) return dur;
    return target;
  }

  void _onPipModeChanged(bool inPip) {
    if (!mounted || _inPip == inPip) return;
    setState(() {
      _inPip = inPip;
      _hideTimer?.cancel();
      _controlsVisible = !inPip;
    });
  }

  void _syncPipState() {
    if (!_pipEnabled || !_pipSupported) return;
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    final playing = c.value.isPlaying;
    if (_lastReportedPlaying == playing) return;
    _lastReportedPlaying = playing;
    _delivery?.updatePipPlayState(isPlaying: playing);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _flushLocalProgress();
      _pauseIfHidden();
    }
  }

  /// Stops audio when the app leaves the screen without a PiP window. When PiP
  /// is available the system has a moment to move the activity into the
  /// floating window first; if it didn't, playback must not continue unseen.
  Future<void> _pauseIfHidden() async {
    final c = _controller;
    if (c == null || (!c.value.isPlaying && !_wantsPlayback)) return;
    if (!_pipSupported) {
      _wantsPlayback = false;
      await c.pause();
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 800));
    if (!mounted) return;
    final inPip = await PlatformMediaChannel.isInPip();
    if (!inPip && mounted) {
      _wantsPlayback = false;
      await _controller?.pause();
    }
  }

  void _exitPlayer() {
    _persistProgress(_controller, forceTrakt: true, refreshAfterTrakt: true);
    _controlsVisible = false;
    _wantsPlayback = false;
    _controller?.pause();
    _delivery?.setAutoPip(enable: false);
    if (!_tvLayout) {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
    }
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    Navigator.of(context).pop();
  }

  Future<void> _switchStream() async {
    if (_isSwitchingStream || _swappingSource) return;
    final curUrl = _activeUrl;
    if (curUrl != null &&
        curUrl.isNotEmpty &&
        !_triedStreamUrls.contains(curUrl)) {
      _triedStreamUrls.add(curUrl);
    }
    setState(() => _isSwitchingStream = true);
    final messenger = ScaffoldMessenger.of(context);

    try {
      final delivery = context.read<MediaDeliveryService>();
      _currentProviderIndex++;
      final nextSource = await delivery.resolveStream(
        widget.movie,
        season: _seasonNumber,
        episode: _episodeNumber,
        excludeUrls: _triedStreamUrls,
        startProviderIndex: _currentProviderIndex,
      );

      if (!mounted) return;
      if (nextSource.url == null || nextSource.url == curUrl) {
        throw Exception('No alternative stream found');
      }

      await _swapToSource(
        nextSource,
        season: _seasonNumber ?? 1,
        episode: _episodeNumber ?? 1,
        providerIndex: _currentProviderIndex,
        resetStreamHistory: false,
      );
      if (!mounted) return;
      setState(() => _isSwitchingStream = false);

      messenger.showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
          content: Text(
            'Switched to ${nextSource.cdn ?? "Next Server"}',
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
          duration: const Duration(seconds: 3),
          behavior: SnackBarBehavior.floating,
          backgroundColor: AppColors.surfaceContainerHigh,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _isSwitchingStream = false);
      messenger.showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
          content: Text(
            'Could not find an alternative stream: $e',
            style: const TextStyle(color: Colors.white, fontSize: 13),
          ),
          duration: const Duration(seconds: 3),
          behavior: SnackBarBehavior.floating,
          backgroundColor: AppColors.surfaceContainerHigh,
        ),
      );
    }
  }

  CinePlayerTheme get _theme => widget.theme;

  String _sessionId = '';
  bool _keepScreenAwake = true;
  LibraryService? _libraryService;
  SettingsService? _settingsService;
  AuthService? _authService;

  @override
  void initState() {
    super.initState();
    VideoPlayerScreen._activePlaybackInstances++;
    _sessionId = DateTime.now().microsecondsSinceEpoch.toString();
    WidgetsBinding.instance.addTimingsCallback(_onFrameTimings);
    final settingsService = context.read<SettingsService>();
    _settingsService = settingsService;
    try {
      _authService = context.read<AuthService>();
    } catch (_) {}
    _keepScreenAwake = settingsService.keepScreenAwake;
    try {
      WakelockPlus.enable();
    } catch (_) {}
    _delivery = context.read<MediaDeliveryService>();
    _libraryService = context.read<LibraryService>();
    _tvLayout = settingsService.useTvLayout;
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      WidgetsBinding.instance.addObserver(this);
      _pipEnabled = settingsService.enablePip;
      _initPip();
    }
    _speed = _theme.defaultSpeed.clamp(0.25, 4.0);
    _subtitlesOn = _theme.subtitlesOn || settingsService.subtitlesEnabled;
    _subtitleDelayMs = settingsService.subtitleDelayMs;
    _quality = settingsService.streamQuality;
    _activeUrl = widget.videoUrl;
    _activeAsset = widget.assetPath;
    _activeHeaders = widget.headers;
    _activeCdn = widget.cdn;
    _activeIsCameraCopy = widget.isCameraCopy;
    if (widget.isCameraCopy && !_isSeriesPlayback) {
      CameraCopyStatusService.instance.markCameraCopy(widget.movie.tmdbId);
    }
    _activeSubtitles = widget.subtitles;
    _activeObfHosts = widget.obfHosts;
    _pendingManifest = widget.masterPlaylist;

    _isPlayingOfflineSource = widget.downloadPlayback ||
        (widget.videoUrl != null &&
            !widget.videoUrl!.startsWith('http://') &&
            !widget.videoUrl!.startsWith('https://')) ||
        (widget.assetPath != null && widget.assetPath!.isNotEmpty);

    final completedDl = _delivery?.findCompletedDownload(
      widget.movie.id,
      season: _seasonNumber,
      episode: _episodeNumber,
    );
    if (_isCurrentSourceOffline && completedDl != null) {
      _servedQuality = completedDl.quality;
      _quality = completedDl.quality;
    } else if (_quality == VideoQuality.auto) {
      // Auto resolves to a concrete starting rung — the proxy serves exactly
      // one variant and the throughput sampler walks it up or down from here.
      _servedQuality = _autoStartQuality;
    } else {
      _servedQuality = _preferredQuality;
    }
    _applyProxyQuality();
    _audioTracks = widget.audioTracks;
    _audioLanguage = _initialAudioLanguage(settingsService.audioLanguage);
    StreamProxyService.instance.setAudioTarget(_proxyAudioLanguage);
    _wantsPlayback = _theme.autoPlay;

    // Start in landscape orientation & fullscreen mode
    _isFullscreen = true;
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);

    // Keep TV playback slightly below maximum brightness to avoid an
    // unnecessarily lifted picture; handheld devices retain their saved value.
    final savedBrightness = _tvLayout ? 0.90 : settingsService.playerBrightness;
    _brightness = savedBrightness;
    _brightnessNotifier.value = savedBrightness;
    _gestureHudNotifier.value = (
      visible: false,
      kind: _GestureKind.brightness,
      value: savedBrightness,
    );
    try {
      ScreenBrightness.instance.setApplicationScreenBrightness(savedBrightness);
    } catch (_) {}

    // Watch connectivity to adapt stream quality dynamically in Auto mode
    try {
      _connectivitySubscription =
          Connectivity().onConnectivityChanged.listen(_onConnectivityChanged);
      Connectivity().checkConnectivity().then(_onConnectivityChanged);
    } catch (_) {}

    _setupInitialSubtitles();
    _ensureIntroSegments();

    _bindDeviceVolume();
    _initController();
    _startQualitySampling();
    _startStallWatchdog();

    if (_isSeriesPlayback && !widget.downloadPlayback) {
      unawaited(_loadSeasonEpisodeMax());
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _showCameraCopyWarning();
      // Log watch history on device for real movie/show objects
      final target = _progressTarget ?? widget.movie;
      if (!widget.isLive &&
          target.id.isNotEmpty &&
          target.id != '__standalone__') {
        _libraryService?.addToHistory(target);
      }
    });
  }

  int _initRetryCount = 0;
  bool _forceLocalProxyFallback = false;

  static Map<String, String> _buildHeadersForUrl(
    String url, [
    Map<String, String>? customHeaders,
  ]) {
    final uri = Uri.tryParse(url);
    if (uri == null) return const {};
    final host = uri.host.toLowerCase();
    if (customHeaders != null && customHeaders.isNotEmpty) {
      return customHeaders;
    }
    String referer = '${uri.scheme}://${uri.host}/';
    String origin = '${uri.scheme}://${uri.host}';
    if (host.contains('conversionfocusedstudio.site') ||
        host.contains('nextgencloudfabric')) {
      referer = 'https://nextgencloudfabric.com/';
      origin = 'https://nextgencloudfabric.com';
    }
    return {
      'User-Agent':
          'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
      'Referer': referer,
      'Origin': origin,
      'Accept': '*/*',
    };
  }

  /// Live streams get tighter stall thresholds and faster sampling — the
  /// live edge offers no seek-back cushion, so reacting quickly beats holding
  /// a deep buffer. VOD gets the same treatment with slightly softer stall
  /// thresholds and a deeper prefetch (see PlaybackBufferConfig.vod).
  late final PlaybackBufferConfig _bufferConfig =
      widget.isLive ? PlaybackBufferConfig.live : PlaybackBufferConfig.vod;

  void _initController() {
    // Shape the proxy's prefetch depth to this session's buffer policy before
    // any manifest/segment traffic flows through it. TV boxes get the
    // low-memory strategy: one segment at a time, no hi-res burst, so the
    // prefetch never competes with the segment the decoder is waiting on.
    StreamProxyService.instance
      ..configureBuffer(_bufferConfig)
      ..setLowMemoryMode(_tvLayout);
    final requestId = ++_controllerInitRequestId;
    _currentControllerUsesProxy = false;
    setState(() => _error = null);

    final String? networkUrl = _activeUrl;
    final String? assetPath = _activeAsset;

    diagnostics.DiagnosticService.instance.info(
      'VideoPlayer',
      'Initializing player (attempt ${_initRetryCount + 1}). '
          'quality=${_quality.name} served=${_servedQuality.name} tv=$_tvLayout '
          'networkUrl=$networkUrl assetPath=$assetPath',
    );

    // ── Local offline file playback check ─────────────────────────────────
    final String? localCandidate = (networkUrl != null &&
            !networkUrl.startsWith('http://') &&
            !networkUrl.startsWith('https://'))
        ? networkUrl
        : (assetPath != null &&
                assetPath.isNotEmpty &&
                !assetPath.startsWith('assets/')
            ? assetPath
            : null);

    if (localCandidate != null) {
      if (!file_player.isLocalMediaReadable(localCandidate)) {
        diagnostics.DiagnosticService.instance.error(
          'VideoPlayer',
          'Offline media file missing or unreadable: $localCandidate',
        );
        _showPlaybackError(
          'Downloaded video could not be found on storage. It may have been moved or deleted.',
        );
        return;
      }

      final lowerLocal = localCandidate.toLowerCase();
      final isLocalHls = lowerLocal.endsWith('.m3u8');
      final useLocalProxy = isLocalHls ||
          (_forceLocalProxyFallback && !lowerLocal.startsWith('content://'));

      if (useLocalProxy) {
        StreamProxyService.instance
            .startLocalMedia(localCandidate, sessionId: _sessionId)
            .then((proxyUrl) {
          if (!mounted || requestId != _controllerInitRequestId) return;
          diagnostics.DiagnosticService.instance.info(
            'VideoPlayer',
            'Playing local offline media via loopback proxy: $localCandidate → $proxyUrl',
          );
          final proxyController = VideoPlayerController.networkUrl(
            Uri.parse(proxyUrl),
            formatHint: isLocalHls ? VideoFormat.hls : null,
          );
          _controller = proxyController;
          _currentControllerUsesProxy = true;
          _applyProxyQuality();
          _attachController(proxyController, null);
        }).catchError((Object e) {
          if (!mounted || requestId != _controllerInitRequestId) return;
          diagnostics.DiagnosticService.instance.error(
            'VideoPlayer',
            'Local proxy failed for offline file ($localCandidate): $e',
            e,
          );
          if (mounted) {
            _showPlaybackError(
              'This downloaded video could not be opened. Try converting or re-downloading it.',
            );
          }
        });
        return;
      }

      final fileController =
          file_player.createLocalFilePlayerController(localCandidate);
      if (fileController != null) {
        diagnostics.DiagnosticService.instance.info(
          'VideoPlayer',
          'Playing local offline media: $localCandidate',
        );
        _controller = fileController;
        _attachController(fileController, localCandidate);
        return;
      }

      _showPlaybackError(
        'Downloaded video file could not be opened on this device.',
      );
      return;
    }

    final VideoPlayerController controller;
    if (networkUrl != null) {
      final lower = networkUrl.toLowerCase();
      final isHls = !lower.contains('.mp4') ||
          lower.contains('.m3u8') ||
          lower.contains('/hls') ||
          lower.contains('/playlist') ||
          widget.masterPlaylist != null ||
          _pendingManifest != null;
      final headers = _buildHeadersForUrl(networkUrl, _activeHeaders);
      final hasExplicitHeaders = _activeHeaders?.isNotEmpty ?? false;
      final requiresProxy = isHls ||
          hasExplicitHeaders ||
          _activeObfHosts.isNotEmpty ||
          _pendingManifest != null ||
          widget.masterPlaylist != null ||
          _forceNetworkProxyFallback;
      diagnostics.DiagnosticService.instance.info(
        'VideoPlayer',
        'Stream delivery selected: mode=${requiresProxy ? "proxy" : "direct"}, '
            'type=${isHls ? "hls" : "progressive"}, '
            'customHeaders=$hasExplicitHeaders, obfuscatedHosts=${_activeObfHosts.length}, '
            'cachedManifest=${_pendingManifest != null || widget.masterPlaylist != null}, '
            'session=$_sessionId',
      );

      // ── Local proxy ──────────────────────────────────────────────────────
      // Route the stream through a local HTTP proxy so that ExoPlayer sends
      // the required headers (Referer, Origin, Cookie, User-Agent) on EVERY
      // request — including HLS segment and key-file fetches, not just the
      // manifest. If proxy fails, falls back to direct playback.
      if (requiresProxy) {
        final cachedManifest = _pendingManifest ?? widget.masterPlaylist;
        StreamProxyService.instance
            .start(
          networkUrl,
          headers,
          sessionId: _sessionId,
          initialManifest: cachedManifest,
          obfHosts: _activeObfHosts,
        )
            .then((proxyUrl) {
          if (!mounted || requestId != _controllerInitRequestId) return;
          diagnostics.DiagnosticService.instance.info(
            'VideoPlayer',
            'Proxy started → $proxyUrl',
          );
          final uri = Uri.parse(proxyUrl);
          final proxyController = VideoPlayerController.networkUrl(
            uri,
            formatHint: isHls ? VideoFormat.hls : null,
          );
          _controller = proxyController;
          _currentControllerUsesProxy = true;
          // _applyProxyQuality ran before the proxy flag was known and may
          // have left Auto's all-variants manifest enabled. Re-apply now,
          // before the controller makes its first manifest request.
          _applyProxyQuality();
          _attachController(proxyController, networkUrl);
        }).catchError((Object e) {
          if (!mounted || requestId != _controllerInitRequestId) return;
          diagnostics.DiagnosticService.instance.warning(
            'VideoPlayer',
            'Proxy start failed ($e) — falling back to direct playback',
          );
          if (!mounted) return;
          final uri =
              Uri.tryParse(networkUrl) ?? Uri.parse(Uri.encodeFull(networkUrl));
          final fallback = VideoPlayerController.networkUrl(
            uri,
            formatHint: isHls ? VideoFormat.hls : null,
            httpHeaders: headers,
          );
          _controller = fallback;
          _currentControllerUsesProxy = false;
          _attachController(fallback, networkUrl);
        });
        return; // async path — _attachController will handle the rest
      }

      // Progressive files can use the native player directly; HLS and streams
      // with provider-specific behavior stay on the proxy.
      final uri =
          Uri.tryParse(networkUrl) ?? Uri.parse(Uri.encodeFull(networkUrl));
      controller = VideoPlayerController.networkUrl(
        uri,
        formatHint: isHls ? VideoFormat.hls : null,
        httpHeaders: headers,
      );
      _currentControllerUsesProxy = false;
    } else {
      controller = VideoPlayerController.asset(
        _activeAsset ?? VideoService.localDemoAsset,
      );
    }

    _controller = controller;
    _attachController(controller, networkUrl);
  }

  void _attachController(VideoPlayerController controller, String? networkUrl) {
    _controllerInitStartedAt = DateTime.now();
    _firstPlaybackProgressLogged = false;
    // Don't treat the initial buffer as a stall.
    final grace = DateTime.now().add(const Duration(seconds: 5));
    if (grace.isAfter(_qualityGraceUntil)) _qualityGraceUntil = grace;
    // A CDN that accepts the connection then never sends a manifest leaves
    // ExoPlayer's prepare pending forever — the spinner would just sit there.
    // Fail into the normal retry/error path instead.
    controller.initialize().timeout(const Duration(seconds: 25)).then((_) {
      // A retry or source swap may already have attached a newer controller;
      // attaching listeners to this stale one would fight it for the surface.
      if (!mounted || _controller != controller) return;
      _initRetryCount = 0;
      _lastReportedVideoHeight = null;
      _forceLocalProxyFallback = false;
      _forceNetworkProxyFallback = false;
      _controllerReplacementInProgress = false;
      _pendingManifest = null;
      final initStartedAt = _controllerInitStartedAt;
      _controllerInitStartedAt = null;
      _controllerInitializedAt = DateTime.now();
      diagnostics.DiagnosticService.instance.success(
        'VideoPlayer',
        'Player initialized successfully. Duration: ${controller.value.duration}, '
            'size=${controller.value.size}, requested=${_quality.name}, '
            'served=${_servedQuality.name}, tv=$_tvLayout',
      );
      if (initStartedAt != null) {
        diagnostics.DiagnosticService.instance.info(
          'VideoPlayer',
          'Controller initialized in '
              '${DateTime.now().difference(initStartedAt).inMilliseconds}ms '
              '(session=$_sessionId)',
        );
      }
      controller.setLooping(_theme.loop);
      _applyControllerVolume(controller);
      controller.setPlaybackSpeed(_speed);
      controller.addListener(_onTick);
      _publishControllerState(controller);
      setState(() {});

      // A LAN handoff position takes precedence over locally saved progress.
      if (widget.initialPosition != null && widget.initialPosition! > Duration.zero) {
        final requested = widget.initialPosition!;
        final duration = controller.value.duration;
        final safePosition = duration > Duration.zero && requested >= duration
            ? duration - const Duration(seconds: 2)
            : requested;
        controller.seekTo(safePosition);
        diagnostics.DiagnosticService.instance.info(
          'LANPlayback', 'Resuming TV handoff at ${safePosition.inSeconds}s');
      } else {
      // Resume from requested position (e.g. source/resolution switch) or saved
      // position if available (from Trakt or local watch history).
      if (_pendingSeekPosition != null) {
        final seekPos = _pendingSeekPosition!;
        _pendingSeekPosition = null;
        controller.seekTo(seekPos);
        diagnostics.DiagnosticService.instance.info(
          'VideoPlayer',
          'Sought to requested position: ${seekPos.inMinutes}m ${seekPos.inSeconds % 60}s',
        );
      } else {
        final modelMatchesActive =
            (widget.season == null || widget.season == _seasonNumber) &&
                (widget.episode == null || widget.episode == _episodeNumber);
        final savedProgress =
            (modelMatchesActive ? widget.movie.watchProgress : null) ??
                _libraryService?.getWatchProgress(
                  widget.movie,
                  season: _seasonNumber,
                  episode: _episodeNumber,
                ) ??
                _delivery
                    ?.findCompletedDownload(
                      widget.movie.id,
                      season: _seasonNumber,
                      episode: _episodeNumber,
                    )
                    ?.watchProgress;
        if (savedProgress != null &&
            savedProgress > 0.02 &&
            savedProgress < LibraryService.watchedThreshold) {
          final totalMs = controller.value.duration.inMilliseconds;
          if (totalMs > 10000) {
            final seekMs = (totalMs * savedProgress).round();
            final seekPos = Duration(milliseconds: seekMs);
            controller.seekTo(seekPos);
            diagnostics.DiagnosticService.instance.info(
              'VideoPlayer',
              'Resumed playback from ${(savedProgress * 100).toStringAsFixed(0)}% (${seekPos.inMinutes}m ${seekPos.inSeconds % 60}s)',
            );
          }
        }
      }

      }

      if (_wantsPlayback) {
        controller.play();
        _schedulePlaybackKick(controller);
      }
      // Start the TV ring on play so the remote has an obvious first action;
      // the auto-hide then moves it to the surface once the film is running.
      if (_tvLayout) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _error == null) _playFocusNode.requestFocus();
        });
      }
      _scheduleHide();
      if (!widget.isLive) _startScrobbling();
      if (_usesNativeVideoTrackSelection) {
        // In native Auto mode, explicitly release any initial fixed track.
        // Selecting _servedQuality here pinned the link-ceiling rung (often
        // 1080p) while the adaptive engine was disabled, so Auto could buffer
        // indefinitely instead of allowing ExoPlayer to adapt at segment
        // boundaries.
        final initialTrack = _quality == VideoQuality.auto &&
                !_currentControllerUsesProxy
            ? VideoQuality.auto
            : _servedQuality;
        unawaited(_selectNativeVideoQuality(controller, initialTrack));
      }
    }).catchError((Object err) {
      if (!mounted || _controller != controller) return;
      _controllerInitStartedAt = null;
      diagnostics.DiagnosticService.instance.error(
        'VideoPlayer',
        'VideoPlayer initialization error (attempt ${_initRetryCount + 1}, '
            'requested=${_quality.name}, served=${_servedQuality.name}, '
            'tv=$_tvLayout): $err',
        err,
      );
      debugPrint('VideoPlayer error: $err');

      if (networkUrl != null &&
          (networkUrl.startsWith('http://') ||
              networkUrl.startsWith('https://')) &&
          !_currentControllerUsesProxy &&
          !_forceNetworkProxyFallback) {
        _forceNetworkProxyFallback = true;
        _controllerReplacementInProgress = true;
        _recordControllerReplacement(
          'direct playback failed; retry via proxy',
          _pendingSeekPosition ?? Duration.zero,
        );
        diagnostics.DiagnosticService.instance.warning(
          'VideoPlayer',
          'Direct playback failed; retrying through the stream proxy',
        );
        Future.delayed(const Duration(milliseconds: 250), () {
          if (mounted && _controller == controller) {
            _controller?.dispose();
            _controller = null;
            _initController();
          }
        });
        return;
      }

      // Retry automatically up to 2 times with a 1.2s delay before giving up.
      if (networkUrl != null &&
          !networkUrl.startsWith('http://') &&
          !networkUrl.startsWith('https://') &&
          !networkUrl.startsWith('content://') &&
          !_forceLocalProxyFallback) {
        _forceLocalProxyFallback = true;
        _controllerReplacementInProgress = true;
        _recordControllerReplacement(
          'local-file proxy fallback',
          _pendingSeekPosition ?? Duration.zero,
        );
        diagnostics.DiagnosticService.instance.warning(
          'VideoPlayer',
          'Direct file playback failed — retrying via local loopback proxy…',
        );
        Future.delayed(const Duration(milliseconds: 250), () {
          if (mounted && _controller == controller) {
            _controller?.dispose();
            _controller = null;
            _initController();
          }
        });
        return;
      }

      if (_initRetryCount < 2 &&
          networkUrl != null &&
          (networkUrl.startsWith('http://') ||
              networkUrl.startsWith('https://'))) {
        _initRetryCount++;
        _controllerReplacementInProgress = true;
        _recordControllerReplacement(
          'initialization retry $_initRetryCount',
          _pendingSeekPosition ?? Duration.zero,
        );
        // A TV box fails a too-heavy variant the same way twice: its decoder
        // gives up in prepare(). Drop a rung per retry so the next attempt
        // asks the proxy for something the SoC can actually decode.
        if (_tvLayout &&
            (_servedQuality == VideoQuality.auto ||
                _rungOf(_servedQuality) > 0)) {
          final next = _servedQuality == VideoQuality.auto
              ? VideoQuality.hd720
              : _qualityAtRung(_rungOf(_servedQuality) - 1);
          _servedQuality = next;
          _applyProxyQuality();
          diagnostics.DiagnosticService.instance.warning(
            'VideoPlayer',
            'TV retry at a lower quality: ${_qualityShortName(next)}',
          );
        }
        diagnostics.DiagnosticService.instance.warning(
          'VideoPlayer',
          'Source error — retrying in 1.2s (attempt $_initRetryCount/2)…',
        );
        Future.delayed(const Duration(milliseconds: 1200), () {
          if (mounted && _controller == controller) {
            _controller?.dispose();
            _controller = null;
            StreamProxyService.instance.stop();
            _initController();
          }
        });
        return;
      }

      // Readable for a 10-foot screen; the raw exception is in the logs.
      _controllerReplacementInProgress = false;
      _showPlaybackError(
          'This stream could not start on this device. Retry, or pick another source.');
    });
  }

  void _showPlaybackError(String message) {
    setState(() => _error = message);
    // Park the remote / keyboard focus directly on Retry.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _error != null) _errorRetryFocusNode.requestFocus();
    });
  }

  void _publishControllerState(VideoPlayerController controller) {
    final value = controller.value;
    if (value.position > Duration.zero &&
        value.isPlaying &&
        !_firstPlaybackProgressLogged) {
      _firstPlaybackProgressLogged = true;
      final initializedAt = _controllerInitializedAt;
      diagnostics.DiagnosticService.instance.info(
        'VideoPlayer',
        'First playback position update at '
            '${initializedAt == null ? 0 : DateTime.now().difference(initializedAt).inMilliseconds}ms '
            'after controller initialization (session=$_sessionId)',
      );
    }

    if (value.isBuffering && _bufferingDiagnosticStartedAt == null) {
      _bufferingDiagnosticStartedAt = DateTime.now();
      diagnostics.DiagnosticService.instance.info(
        'VideoPlayer',
        'Buffering started (session=$_sessionId, '
            'position=${value.position.inSeconds}s)',
      );
    } else if (!value.isBuffering && _bufferingDiagnosticStartedAt != null) {
      final bufferingDuration =
          DateTime.now().difference(_bufferingDiagnosticStartedAt!);
      _bufferingDiagnosticStartedAt = null;
      diagnostics.DiagnosticService.instance.info(
        'VideoPlayer',
        'Buffering ended after ${bufferingDuration.inMilliseconds}ms '
            '(session=$_sessionId, position=${value.position.inSeconds}s)',
      );
    }
    final progress = (
      position: value.position,
      duration: value.duration,
      buffered:
          value.buffered.isEmpty ? Duration.zero : value.buffered.last.end,
    );
    if (_playbackProgressNotifier.value != progress) {
      _playbackProgressNotifier.value = progress;
    }
    if (_playingNotifier.value != value.isPlaying) {
      _playingNotifier.value = value.isPlaying;
    }
    if (_bufferingNotifier.value != value.isBuffering) {
      _bufferingNotifier.value = value.isBuffering;
    }

    final subtitleText = !_subtitlesOn
        ? ''
        : (_currentSubtitleText.isNotEmpty
            ? _currentSubtitleText
            : value.caption.text);
    if (_displaySubtitleNotifier.value != subtitleText) {
      _displaySubtitleNotifier.value = subtitleText;
    }
  }

  void _setCurrentSubtitleText(String text) {
    _currentSubtitleText = text;
    final nativeCaption = _controller?.value.caption.text ?? '';
    final displayedText =
        !_subtitlesOn ? '' : (text.isNotEmpty ? text : nativeCaption);
    if (_displaySubtitleNotifier.value != displayedText) {
      _displaySubtitleNotifier.value = displayedText;
    }
  }

  /// External subtitle files commonly start a fraction late relative to
  /// the decoded audio/video clock. A small early bias makes cues appear on
  /// time; the same playhead-based lookup keeps the offset correct after seeks.
  static const Duration _defaultSubtitleAdvance = Duration(milliseconds: 300);

  /// Binary search over the sorted cue list — same semantics as
  /// `SubtitleController.durationSearch` from package:subtitle.
  sub_pkg.Subtitle? _subtitleCueAt(Duration position) {
    position += _defaultSubtitleAdvance;
    final cues = _subtitleCues;
    if (cues == null || cues.isEmpty) return null;
    // Positive delay moves subtitles later; negative delay brings them earlier.
    position -= Duration(milliseconds: _subtitleDelayMs);
    var lo = 0;
    var hi = cues.length - 1;
    while (lo <= hi) {
      final mid = lo + (hi - lo) ~/ 2;
      final cue = cues[mid];
      if (position >= cue.start && position <= cue.end) return cue;
      if (position > cue.end) {
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return null;
  }

  void _setSkipIntroVisible(bool visible) {
    // Read before the rebuild: once the notifier flips, the HUD's node is torn
    // out of the focus tree and [hasFocus] is already false again.
    final hadHudFocus = _skipIntroFocusNode.hasFocus;
    _showSkipIntro = visible;
    if (_skipIntroVisibilityNotifier.value != visible) {
      _skipIntroVisibilityNotifier.value = visible;
    }
    // The Skip Intro pill is a transient overlay, so its button comes and goes
    // from the focus tree. A remote with the chrome hidden has nothing to press
    // while the intro plays, so hand the ring to it when it lands and hand it
    // back when it leaves — same contract as the auto-next HUD.
    if (!_tvLayout) {
      if (!visible) _scheduleHide();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_showSkipIntro) {
        _skipIntroFocusNode.requestFocus();
      } else if (hadHudFocus) {
        _restorePlayerFocus();
      }
    });
    if (!visible) _scheduleHide();
  }

  void _setNextEpisodeVisible(bool visible) {
    // Read before the rebuild: once the notifier flips, the HUD's node is torn
    // out of the focus tree and [hasFocus] is already false again.
    final hadHudFocus = _nextUpFocusNode.hasFocus;
    _showNextEpisode = visible;
    if (_nextEpisodeVisibilityNotifier.value != visible) {
      _nextEpisodeVisibilityNotifier.value = visible;
    }
    // The HUD is a transient overlay, so its buttons come and go from the focus
    // tree. A remote with the chrome hidden has nothing to press once it does —
    // hand the ring to "Play next" when it lands and hand it back when it
    // leaves, otherwise the D-pad goes dead at the end of an episode.
    if (!_tvLayout) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_showNextEpisode) {
        _nextUpFocusNode.requestFocus();
      } else if (hadHudFocus) {
        _restorePlayerFocus();
      }
    });
  }

  /// Puts the ring on whichever player control is actually on screen.
  ///
  /// Focus is only ever parked on a node that is still mounted, so a remote
  /// never ends up with the ring on a widget that was removed (a dismissed HUD,
  /// a cleared error card, folded chrome).
  void _restorePlayerFocus() {
    if (!_tvLayout) return;
    if (_showNextEpisode) {
      _nextUpFocusNode.requestFocus();
    } else if (_error != null) {
      _errorRetryFocusNode.requestFocus();
    } else if (_showSkipIntro) {
      _skipIntroFocusNode.requestFocus();
    } else if (_controlsVisible) {
      _playFocusNode.requestFocus();
    } else {
      _playerFocusNode.requestFocus();
    }
  }

  void _resetPlaybackNotifiers() {
    _playbackProgressNotifier.value = (
      position: Duration.zero,
      duration: Duration.zero,
      buffered: Duration.zero,
    );
    _playingNotifier.value = false;
    _bufferingNotifier.value = false;
    _currentSubtitleText = '';
    _displaySubtitleNotifier.value = '';
  }

  void _onTick() {
    if (!mounted) return;
    final c = _controller;
    if (c != null && c.value.isInitialized) {
      // play() only *requests* playback, so the hide timer armed at init found
      // isPlaying == false and bailed. Arm it on the real transition instead,
      // otherwise TV users (who never tap) keep the chrome forever.
      final playingHeight = _reportedVideoHeight;
      if (playingHeight > 0 && playingHeight != _lastReportedVideoHeight) {
        final previousHeight = _lastReportedVideoHeight;
        _lastReportedVideoHeight = playingHeight;
        diagnostics.DiagnosticService.instance.info(
          'VideoPlayer',
          'Decoded resolution ${playingHeight}p'
              '${previousHeight == null ? '' : ' (previous=${previousHeight}p)'}, '
              'requested=${_quality.name}, served=${_servedQuality.name}, '
              'live=${widget.isLive}, session=$_sessionId',
        );
        setState(() {});
      }
      final playing = c.value.isPlaying;
      if (playing != _wasPlaying) {
        _wasPlaying = playing;
        if (playing && _controlsVisible) _scheduleHide();
      }
      // A decoder/native failure after prepare (unsupported codec, corrupt
      // segment) leaves the last frame frozen with no way forward. Surface it
      // as the normal error card instead of a dead spinner.
      final fatal = c.value.errorDescription;
      if (fatal != null && fatal.isNotEmpty && _error == null) {
        diagnostics.DiagnosticService.instance.error(
          'VideoPlayer',
          'Playback failed after start (size=${c.value.size}, '
              'requested=${_quality.name}, served=${_servedQuality.name}, '
              'tv=$_tvLayout): $fatal',
        );
        _wantsPlayback = false;
        _publishControllerState(c);
        _showPlaybackError(
            'This stream could not be decoded on this device. Retry, or go back and pick another source.');
        return;
      }
      _syncPipState();
      _trackPlaybackHealth(c.value);
      final settings = context.read<SettingsService>();
      final pos = c.value.position;
      final dur = c.value.duration;
      final posMs = pos.inMilliseconds;
      final durMs = dur.inMilliseconds;

      // ── Skip Intro ──────────────────────────────────────────────────────
      // Prefers crowdsourced IntroDB timestamps; falls back to the first
      // 90 s of TV episode content when no data exists for the episode.
      final isTvShow = widget.movie.isTV || widget.season != null;
      if (isTvShow && !widget.isTrailer) {
        final intro = _introSegments?.intro;
        final introUsable = intro != null &&
            intro.endMs > intro.startMs &&
            intro.endMs <= durMs;
        final inIntroWindow = introUsable
            ? posMs >= intro.startMs - 1500 && posMs < intro.endMs
            : posMs >= 5000 && posMs < 90000 && durMs > 180000;
        final introPassed = introUsable ? posMs >= intro.startMs : true;
        if (inIntroWindow &&
            settings.skipIntro &&
            !_autoIntroSkipped &&
            !_skipIntroDismissed &&
            introPassed) {
          _autoIntroSkipped = true;
          c.seekTo(Duration(milliseconds: introUsable ? intro.endMs : 90000));
        }
        final showButton =
            inIntroWindow && !_skipIntroDismissed && !_autoIntroSkipped;
        if (showButton != _showSkipIntro) _setSkipIntroVisible(showButton);
      } else if (_showSkipIntro) {
        _setSkipIntroVisible(false);
      }

      // ── Auto-next episode countdown ─────────────────────────────────────
      // With IntroDB data the popup appears just before the outro/credits;
      // otherwise fall back to the last 35 s (or final 1.5% of long videos).
      final remainingMs = durMs - posMs;
      final outroStartMs = _introSegments?.outro?.startMs;
      final outroUsable =
          outroStartMs != null && outroStartMs > 0 && outroStartMs < durMs;
      final isEnding = outroUsable
          ? (posMs >= outroStartMs - 4000 || remainingMs <= 10000)
          : (remainingMs <= 35000 && remainingMs > 0) ||
              (durMs > 600000 && posMs >= (durMs * 0.985));

      // ── Background Preload & Auto-Download Next Episode at 60% mark ─────────
      if (settings.preloadNextEpisode &&
          !widget.downloadPlayback &&
          isTvShow &&
          !widget.isTrailer &&
          !_preloadedNextEpisode &&
          posMs >= (durMs * 0.60)) {
        _preloadedNextEpisode = true;
        unawaited(_prepareNextEpisode());
      }

      if (settings.autoNextEpisode &&
          isTvShow &&
          !widget.isTrailer &&
          _canGoNext &&
          !_nextEpisodeDismissed &&
          durMs > 30000 &&
          posMs > 0 &&
          isEnding &&
          !c.value.isBuffering) {
        if (!_showNextEpisode) {
          _setNextEpisodeVisible(true);
          _nextEpisodeCountdown = _kNextEpisodeCountdownSeconds;
          _nextEpisodeCountdownNotifier.value = _nextEpisodeCountdown;
          _nextEpisodeTimer?.cancel();
          _nextEpisodeTimer = Timer.periodic(const Duration(seconds: 1), (t) {
            if (!mounted) {
              t.cancel();
              return;
            }
            _nextEpisodeCountdown--;
            _nextEpisodeCountdownNotifier.value = _nextEpisodeCountdown;
            if (_nextEpisodeCountdown <= 0) {
              t.cancel();
              _setNextEpisodeVisible(false);
              _playNextEpisode();
            }
          });
        }
      } else if (_showNextEpisode && (!isEnding || !c.value.isPlaying)) {
        _nextEpisodeTimer?.cancel();
        _setNextEpisodeVisible(false);
      }

      // ── Subtitle Synchronization ─────────────────────────────────────────
      if (_subtitlesOn && _subtitleCues != null) {
        try {
          final sub = _subtitleCueAt(pos);
          final rawText = sub?.data ?? '';
          final text = rawText
              .replaceAll(RegExp(r'<[^>]*>'), '')
              .replaceAll('&nbsp;', ' ')
              .trim();
          if (text != _currentSubtitleText) {
            _setCurrentSubtitleText(text);
          }
        } catch (_) {}
      } else if (!_subtitlesOn && _currentSubtitleText.isNotEmpty) {
        _setCurrentSubtitleText('');
      }
      _publishControllerState(c);
    }
  }

  Future<void> _prepareNextEpisode() async {
    final movie = widget.movie;
    final curSeason = _seasonNumber ?? 1;
    final curEpisode = _episodeNumber ?? 1;
    final nextEp = curEpisode + 1;

    final maxEpisode = await _loadSeasonEpisodeMax();
    if (!mounted) return;
    // Without the season's episode list there is no way to tell a real next
    // episode from one past the finale, so don't queue anything at all.
    if (maxEpisode == null) {
      diagnostics.DiagnosticService.instance.warning(
        'VideoPlayer',
        'Next episode skipped: S$curSeason episode list unavailable',
      );
      return;
    }
    if (nextEp > maxEpisode) {
      diagnostics.DiagnosticService.instance.info(
        'VideoPlayer',
        'No next episode: S$curSeason ends at E$maxEpisode',
      );
      return;
    }

    final settings = context.read<SettingsService>();
    final delivery = context.read<MediaDeliveryService>();

    // 1. Auto-download next episode if user setting enabled
    if (settings.autoDownloadNextEpisode) {
      if (!delivery.isEpisodeDownloaded(movie.id, curSeason, nextEp) &&
          !delivery.isEpisodeDownloading(movie.id, curSeason, nextEp)) {
        delivery.downloadEpisode(
          movie: movie,
          season: curSeason,
          episode: nextEp,
          episodeTitle: 'Episode $nextEp',
        );
        diagnostics.DiagnosticService.instance.info(
          'VideoPlayer',
          'Auto-download queued for next episode: S$curSeason E$nextEp',
        );
      }
    }

    // 2. Preload next episode stream ahead of time for instant playback
    delivery
        .resolveStream(
      movie,
      season: curSeason,
      episode: nextEp,
    )
        .then((source) {
      if (mounted) {
        _preloadedNextSource = source;
        diagnostics.DiagnosticService.instance.success(
          'VideoPlayer',
          'Preloaded next episode stream (${source.cdn ?? "CDN"})',
        );
      }
    }).catchError((e) {
      diagnostics.DiagnosticService.instance.warning(
        'VideoPlayer',
        'Preload next episode stream failed (will resolve on demand): $e',
      );
    });
  }

  void _startScrobbling() {
    _scrobbleTimer?.cancel();
    _lastLocalProgressPersistAt = null;
    _scrobbleTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      final c = _controller;
      if (c == null || !c.value.isInitialized || !c.value.isPlaying) return;
      final dur = c.value.duration.inMilliseconds;
      if (dur <= 0) return;
      final progress = (c.value.position.inMilliseconds / dur).clamp(0.0, 1.0);

      // Keep Trakt's 10-second playback heartbeat, but don't rewrite local
      // SharedPreferences records at the same frequency. Local progress is
      // checkpointed every 30 seconds; exit/source-switch paths still force
      // their own final checkpoint.
      final now = DateTime.now();
      final lastPersist = _lastLocalProgressPersistAt;
      if (lastPersist == null ||
          now.difference(lastPersist) >= const Duration(seconds: 30)) {
        _lastLocalProgressPersistAt = now;
        _persistProgress(c);
      }
      unawaited(_scrobble(progress));
    });
  }

  /// The title to record progress against: the model itself, or the model's
  /// show re-tagged with whichever episode is actually loaded. An in-place
  /// episode switch keeps the original widget, so `widget.movie` alone would
  /// keep reporting the episode it was launched with.
  Movie? get _progressTarget {
    final movie = widget.movie;
    if (movie.id == '__standalone__') return null;
    // A series always plays a concrete episode — the resolvers default to
    // S1E1 — so record that episode even when the launch carried no numbers.
    final season = _seasonNumber ?? (_looksLikeSeries ? 1 : null);
    final episode = _episodeNumber ?? (_looksLikeSeries ? 1 : null);
    if (season == null || episode == null) return movie;
    if (movie is TVShow && movie.season == season && movie.episode == episode) {
      return movie;
    }
    return TVShow(
      id: movie.id,
      tmdbId: movie.tmdbId,
      imdbId: movie.imdbId,
      title: movie.title,
      description: movie.description,
      imageUrl: movie.imageUrl,
      backdropUrl: movie.backdropUrl,
      rating: movie.rating,
      duration: movie.duration,
      genres: movie.genres,
      badges: movie.badges,
      year: movie.year,
      ageRating: movie.ageRating,
      season: season,
      episode: episode,
      episodeTitle: _episodeTitle ?? 'S$season E$episode',
    );
  }

  void _persistProgress(
    VideoPlayerController? c, {
    bool forceTrakt = false,
    bool refreshAfterTrakt = false,
  }) {
    try {
      if (c == null || !c.value.isInitialized) return;
      final dur = c.value.duration.inMilliseconds;
      if (dur <= 0) return;
      final progress = (c.value.position.inMilliseconds / dur).clamp(0.0, 1.0);
      if (progress <= 0.02) return;
      final target = _progressTarget;
      if (target == null) return;
      final lib =
          _libraryService ?? (mounted ? context.read<LibraryService>() : null);
      if (progress >= LibraryService.watchedThreshold) {
        final alreadyWatched = lib?.isWatched(
              target,
              season: _seasonNumber,
              episode: _episodeNumber,
            ) ??
            false;
        if (!alreadyWatched) {
          lib?.markWatched(
            target,
            season: _seasonNumber,
            episode: _episodeNumber,
          );
        }
      } else {
        lib?.updateWatchProgress(target, progress);
      }
      final completedDl = _delivery?.findCompletedDownload(
        widget.movie.id,
        season: _seasonNumber,
        episode: _episodeNumber,
      );
      if (completedDl != null) {
        _delivery?.updateDownloadWatchProgress(
          completedDl.id,
          progress >= LibraryService.watchedThreshold ? 1.0 : progress,
        );
      }
      if (forceTrakt) {
        _flushLocalProgress();
        unawaited(_sendTraktProgress(
          target,
          progress,
          force: true,
          refreshOnComplete: refreshAfterTrakt,
        ));
      }
    } catch (_) {
      // Progress persistence must never prevent a source swap or teardown.
    }
  }

  void _flushLocalProgress() {
    if (_progressFlushInFlight) return;
    _progressFlushInFlight = true;
    final library = _libraryService;
    final delivery = _delivery;
    unawaited(Future.wait([
      if (library != null) library.flushPendingProgress(),
      if (delivery != null) delivery.flushWatchProgress(),
    ]).catchError((_) {}).whenComplete(() => _progressFlushInFlight = false));
  }

  Future<void> _scrobble(double progress) async {
    if (!mounted || _traktScrobbleInFlight) return;
    final targetMovie = _progressTarget;
    if (targetMovie == null) return;
    // Local library/download progress is persisted by _persistProgress().
    // Keeping this method Trakt-only avoids duplicate local writes every tick.
    // Never let a slow Trakt request overlap the next 10-second heartbeat.
    _traktScrobbleInFlight = true;
    try {
      await _sendTraktProgress(targetMovie, progress);
    } finally {
      _traktScrobbleInFlight = false;
    }
  }

  Future<void> _sendTraktProgress(
    Movie targetMovie,
    double progress, {
    bool force = false,
    bool refreshOnComplete = false,
  }) async {
    final settings =
        _settingsService ?? (mounted ? context.read<SettingsService>() : null);
    final auth = _authService ?? (mounted ? context.read<AuthService>() : null);
    if (settings == null || !settings.scrobbleAutomatically || auth == null) {
      return;
    }
    final token = await auth.ensureTraktAccessToken();
    if (!auth.isLoggedIn || token == null) {
      return;
    }
    final isWatchedProgress = progress >= LibraryService.watchedThreshold;
    final now = DateTime.now();
    if (!force &&
        !isWatchedProgress &&
        _lastTraktScrobbleAt != null &&
        now.difference(_lastTraktScrobbleAt!) < const Duration(seconds: 4) &&
        (progress - _lastTraktScrobbleProgress).abs() < 0.005) {
      return;
    }

    final season = targetMovie is TVShow ? targetMovie.season : null;
    final episode = targetMovie is TVShow ? targetMovie.episode : null;
    try {
      if (isWatchedProgress) {
        if (!_traktStopSent) {
          final accepted = await TraktService.scrobbleStop(
            token,
            title: targetMovie.title,
            imdbId: targetMovie.imdbId,
            tmdbId: targetMovie.tmdbId,
            year: targetMovie.year,
            season: season,
            episode: episode,
            progress: (progress * 100).clamp(80.0, 100.0),
          );
          if (!accepted) {
            diagnostics.DiagnosticService.instance.error(
              'Trakt',
              'Trakt rejected the completion scrobble for "${targetMovie.title}".',
            );
            return;
          }
          // Only suppress future stop calls after Trakt confirms acceptance.
          _traktStopSent = true;
          _lastTraktScrobbleAt = DateTime.now();
          _lastTraktScrobbleProgress = progress;
          diagnostics.DiagnosticService.instance.success(
            'Trakt',
            'Completion scrobble accepted for "${targetMovie.title}".',
          );
        }
      } else {
        final accepted = await TraktService.pausePlayback(
          token,
          title: targetMovie.title,
          imdbId: targetMovie.imdbId,
          tmdbId: targetMovie.tmdbId,
          year: targetMovie.year,
          season: season,
          episode: episode,
          progress: (progress * 100).clamp(0.0, 99.9),
        );
        if (!accepted) {
          diagnostics.DiagnosticService.instance.warning(
            'Trakt',
            'Progress checkpoint was not accepted for "${targetMovie.title}".',
          );
          return;
        }
        _lastTraktScrobbleAt = DateTime.now();
        _lastTraktScrobbleProgress = progress;
      }
      if (refreshOnComplete &&
          !_traktExitSyncScheduled &&
          settings.syncWatchHistory) {
        final synced =
            await _libraryService?.syncFromTrakt(token, history: true) ?? false;
        if (synced) {
          _traktExitSyncScheduled = true;
        } else {
          diagnostics.DiagnosticService.instance.warning(
            'TraktSync',
            'Post-playback watch-history refresh failed; a later sync will retry.',
          );
        }
      }
    } catch (error, stackTrace) {
      diagnostics.DiagnosticService.instance.error(
        'Trakt',
        'Scrobble request failed for "${targetMovie.title}".',
        error,
        stackTrace,
      );
    }
  }

  /// True while a remote / keyboard ring sits on one of the player controls.
  /// Auto-hiding then would leave the ring on an invisible button.
  bool _focusInControls() {
    final focused = FocusManager.instance.primaryFocus?.context;
    final root = _controlsKey.currentContext;
    if (focused == null || root == null) return false;
    if (identical(focused, root)) return true;
    var inside = false;
    focused.visitAncestorElements((element) {
      if (identical(element, root)) {
        inside = true;
        return false;
      }
      return true;
    });
    return inside;
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    // The Skip Intro pill and the episodes panel own the ring while they are
    // up: folding the chrome away here would yank focus off them onto the
    // surface, which is exactly the dead-remote problem they exist to fix.
    if (_showSkipIntro || _showEpisodesPanel) return;
    if (_controller?.value.isPlaying != true) return;
    _hideTimer = Timer(_theme.controlsAutoHide, () {
      if (!mounted ||
          _controller?.value.isPlaying != true ||
          _isScrubbing ||
          _boostActive) {
        return;
      }
      if (_tvLayout) {
        // A remote never taps to dismiss: fold the chrome away even while the
        // ring sits on a control, and park the ring on the surface so it is
        // not left on an invisible button.
        _playerFocusNode.requestFocus();
      } else if (_focusInControls()) {
        return;
      }
      setState(() => _controlsVisible = false);
    });
  }

  /// Whether Back has something on screen to peel away before it is allowed to
  /// leave the player: the episodes panel, a transient HUD, or the chrome. The
  /// error card is excluded — Back should still escape a dead player.
  bool get _hasDismissibleOverlay =>
      _error == null &&
      (_showEpisodesPanel ||
          _showNextEpisode ||
          _showSkipIntro ||
          _controlsVisible ||
          _boostActive ||
          _isScrubbing ||
          _gestureHudNotifier.value.visible ||
          _swappingSource ||
          _isSwitchingStream);

  /// Peels the top-most visible overlay, in the order a viewer expects them to
  /// stack: episodes panel, next-episode HUD, skip-intro pill, then the chrome.
  /// Returns true when the press was consumed, so the caller can stop it from
  /// popping the route.
  bool _dismissTopOverlay() {
    if (_gestureHudNotifier.value.visible) {
      _gestureHudTimer?.cancel();
      final current = _gestureHudNotifier.value;
      _gestureHudNotifier.value =
          (visible: false, kind: current.kind, value: current.value);
      setState(() {});
      return true;
    }
    if (_boostActive) {
      _onLongPressEnd();
      return true;
    }
    if (_isScrubbing) {
      _suppressQualityForSeek();
      setState(() => _isScrubbing = false);
      return true;
    }
    // A source/stream transition is transient UI. Consume Back rather than
    // allowing it to pop the player while the transition is still visible.
    if (_swappingSource || _isSwitchingStream) return true;
    if (_showEpisodesPanel) {
      _closeEpisodesPanel();
      return true;
    }
    if (_showNextEpisode) {
      _nextEpisodeDismissed = true;
      _nextEpisodeTimer?.cancel();
      _setNextEpisodeVisible(false);
      return true;
    }
    if (_showSkipIntro) {
      // Mark it dismissed so the next playback tick doesn't immediately put the
      // pill back — same latch the skip action sets.
      _skipIntroDismissed = true;
      _setSkipIntroVisible(false);
      return true;
    }
    if (_controlsVisible) {
      _hideTimer?.cancel();
      setState(() => _controlsVisible = false);
      if (_tvLayout) _playerFocusNode.requestFocus();
      return true;
    }
    return false;
  }

  /// With the chrome hidden the surface owns the remote: the first D-pad press
  /// brings the controls back (and puts the ring on play), instead of moving
  /// an invisible ring around. A select press on the surface toggles playback.
  KeyEventResult _onPlayerKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    // Back / Escape first peels whatever GUI is up — the episodes panel, a HUD,
    // or the chrome — and only falls through to the route pop once nothing is
    // showing. Returning `ignored` hands the press to the DismissIntent
    // shortcut (see tvShortcuts), which is what leaves the player.
    if (event.logicalKey == LogicalKeyboardKey.escape ||
        event.logicalKey == LogicalKeyboardKey.goBack) {
      if (_error == null && _dismissTopOverlay()) {
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    // The episodes panel takes the ring and the keys while it is up: every
    // other key is left for the panel's own traversal so the surface's "bring
    // the chrome back" shortcut doesn't fight it.
    if (_showEpisodesPanel) {
      return KeyEventResult.ignored;
    }
    if (_error != null) return KeyEventResult.ignored;
    final isActivate = event.logicalKey == LogicalKeyboardKey.select ||
        event.logicalKey == LogicalKeyboardKey.gameButtonA ||
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (!_controlsVisible) {
      final navKeys = <LogicalKeyboardKey>{
        LogicalKeyboardKey.arrowUp,
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.arrowRight,
        LogicalKeyboardKey.select,
        LogicalKeyboardKey.gameButtonA,
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.numpadEnter,
        LogicalKeyboardKey.mediaPlayPause,
      };
      if (!navKeys.contains(event.logicalKey)) return KeyEventResult.ignored;
      _showControls();
      // The controls are still excluded from traversal on this frame; wait for
      // the rebuild before handing the ring back to play.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _controlsVisible) _playFocusNode.requestFocus();
      });
      return KeyEventResult.handled;
    }
    if (isActivate && node.hasPrimaryFocus) {
      _togglePlay();
      return KeyEventResult.handled;
    }
    // Remote activity restarts the fade clock, so the chrome only disappears
    // once the viewer has actually stopped pressing keys.
    if (_controlsVisible) _scheduleHide();
    return KeyEventResult.ignored;
  }

  void _showControls() {
    setState(() => _controlsVisible = true);
    _scheduleHide();
    if (!_tvLayout) return;
    // Wake the ring onto the play control when the chrome returns. Without this
    // a programmatic show (after a source swap or a quality change) leaves the
    // ring parked on the surface node, so the next D-pad press lands on nothing.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_controlsVisible) return;
      if (FocusManager.instance.primaryFocus == _playerFocusNode) {
        _playFocusNode.requestFocus();
      }
    });
  }

  void _toggleControls() {
    if (_controlsVisible) {
      _hideTimer?.cancel();
      setState(() => _controlsVisible = false);
    } else {
      _showControls();
    }
  }

  void _debouncedToggleControls() {
    _cancelDebouncedToggle();
    _tapDebounceTimer = Timer(const Duration(milliseconds: _kDebounceMs), () {
      if (mounted) _toggleControls();
    });
  }

  void _cancelDebouncedToggle() {
    _tapDebounceTimer?.cancel();
    _tapDebounceTimer = null;
  }

  void _togglePlay() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    HapticFeedback.selectionClick();
    if (_wantsPlayback) {
      _wantsPlayback = false;
      _playingNotifier.value = false;
      c.pause();
      _persistProgress(c, forceTrakt: true);
      _hideTimer?.cancel();
      setState(() => _controlsVisible = true);
    } else {
      _wantsPlayback = true;
      _playingNotifier.value = true;
      c.play();
      _showControls();
    }
  }

  void _skip(Duration delta) {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    HapticFeedback.selectionClick();
    final target = c.value.position + delta;
    final clamped = target < Duration.zero
        ? Duration.zero
        : (target > c.value.duration ? c.value.duration : target);
    _suppressQualityForSeek();
    c.seekTo(clamped);
    _persistProgress(c);
    _showControls();
  }

  void _seekTo(Duration position) {
    _suppressQualityForSeek();
    _controller?.seekTo(position);
    _persistProgress(_controller);
    _showControls();
  }

  /// Loads crowdsourced intro/outro timestamps (IntroDB) for the episode
  /// currently loaded. Keyed on imdbId + season + episode so a source swap to
  /// a different episode refetches while same-episode quality switches reuse
  /// the cache. Falls back to the built-in heuristics when unavailable.
  void _ensureIntroSegments() {
    final isTv = widget.movie.isTV || widget.season != null;
    if (widget.isLive || !isTv || widget.isTrailer) {
      _introSegmentsKey = null;
      _introSegments = null;
      return;
    }
    final imdbId = widget.movie.imdbId;
    final season = _seasonNumber;
    final episode = _episodeNumber;
    final key = (imdbId == null || season == null || episode == null)
        ? null
        : '$imdbId|$season|$episode';
    if (key == _introSegmentsKey) return;
    _introSegmentsKey = key;
    _introSegments = null;
    if (key == null) return;
    unawaited(IntroTimesService.segmentsFor(
      imdbId: imdbId,
      season: season,
      episode: episode,
    ).then((segments) {
      if (!mounted || _introSegmentsKey != key) return;
      _introSegments = segments;
    }));
  }

  void _skipIntro() {
    HapticFeedback.selectionClick();
    _suppressQualityForSeek();
    final introEnd = _introSegments?.intro?.endMs;
    final durationMs = _controller?.value.duration.inMilliseconds ?? 0;
    final safeEnd =
        introEnd != null && introEnd <= durationMs ? introEnd : null;
    _controller?.seekTo(safeEnd != null
        ? Duration(milliseconds: safeEnd)
        : const Duration(seconds: 90));
    _setSkipIntroVisible(false);
    _skipIntroDismissed = true;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
        content: Text('Intro skipped',
            style: TextStyle(color: Colors.white, fontSize: 13)),
        duration: Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.surfaceContainerHigh,
      ),
    );
  }

  void _setVolume(double v, {bool fromGesture = false}) {
    final level = v.clamp(0.0, 1.0);
    _volume = level;
    _muted = level == 0;
    if (fromGesture) {
      _gestureHudNotifier.value =
          (visible: true, kind: _GestureKind.volume, value: level);
      final now = DateTime.now();
      // Throttle Android AudioManager IPC writes (~20fps / >=2% change) so
      // binder calls never stall the UI or video decoder thread mid-swipe.
      if (_deviceVolumeMode &&
          ((level - _lastWrittenDeviceVolume).abs() >= 0.025 ||
              level == 0.0 ||
              level == 1.0) &&
          now.difference(_lastDeviceVolumeWriteAt) >=
              const Duration(milliseconds: 32)) {
        _lastDeviceVolumeWriteAt = now;
        _lastWrittenDeviceVolume = level;
        _ignoreDeviceVolumeUntil = now.add(const Duration(milliseconds: 250));
        unawaited(DeviceVolume.write(level));
      }
      _applyControllerVolume();
      return;
    }

    setState(() {});
    if (_deviceVolumeMode) {
      _lastWrittenDeviceVolume = level;
      _ignoreDeviceVolumeUntil =
          DateTime.now().add(const Duration(milliseconds: 250));
      unawaited(DeviceVolume.write(level));
    }
    _applyControllerVolume();
    _showControls();
  }

  void _toggleMute() {
    final unmuting = _muted;
    final restoreVolume = _volume > 0 ? _volume : 0.5;
    setState(() {
      _muted = !_muted;
      // Unmuting from silence needs a usable level to come back to.
      if (unmuting) _volume = restoreVolume;
    });

    if (unmuting && _deviceVolumeMode) {
      // The volume listener can deliver the previous zero-volume state after
      // setVolume() has been requested. Ignore that stale callback so it
      // cannot immediately put the player back into its muted state.
      _lastWrittenDeviceVolume = restoreVolume;
      _lastDeviceVolumeWriteAt = DateTime.now();
      _ignoreDeviceVolumeUntil =
          DateTime.now().add(const Duration(milliseconds: 800));
      unawaited(DeviceVolume.write(restoreVolume));
    }

    _applyControllerVolume();
    HapticFeedback.selectionClick();
    _showControls();
  }

  IconData get _fitModeIcon {
    switch (_fitMode) {
      case PlayerFitMode.contain:
        return Icons.aspect_ratio_rounded;
      case PlayerFitMode.cover:
        return Icons.crop_original_rounded;
      case PlayerFitMode.zoom:
        return Icons.zoom_in_map_rounded;
      case PlayerFitMode.stretch16x9:
        return Icons.fit_screen_rounded;
      case PlayerFitMode.stretch4x3:
        return Icons.crop_3_2_rounded;
      case PlayerFitMode.fitWidth:
        return Icons.unfold_less_rounded;
      case PlayerFitMode.fitHeight:
        return Icons.unfold_more_rounded;
      case PlayerFitMode.original:
        return Icons.crop_free_rounded;
      case PlayerFitMode.zoom150:
        return Icons.zoom_in_rounded;
      case PlayerFitMode.zoom200:
        return Icons.zoom_out_map_rounded;
      case PlayerFitMode.customZoom:
        return Icons.tune_rounded;
    }
  }

  String get _fitModeLabel {
    switch (_fitMode) {
      case PlayerFitMode.contain:
        return 'Fit';
      case PlayerFitMode.cover:
        return 'Fill';
      case PlayerFitMode.zoom:
        return 'Zoom 120%';
      case PlayerFitMode.stretch16x9:
        return 'Stretch 16:9';
      case PlayerFitMode.stretch4x3:
        return 'Stretch 4:3';
      case PlayerFitMode.fitWidth:
        return 'Fit Width';
      case PlayerFitMode.fitHeight:
        return 'Fit Height';
      case PlayerFitMode.original:
        return '1:1 Original';
      case PlayerFitMode.zoom150:
        return 'Zoom 150%';
      case PlayerFitMode.zoom200:
        return 'Zoom 200%';
      case PlayerFitMode.customZoom:
        return 'Custom ${(_customZoomScale * 100).toStringAsFixed(0)}%';
    }
  }

  static const List<PlayerFitMode> _fitCycle = [
    PlayerFitMode.contain,
    PlayerFitMode.cover,
    PlayerFitMode.zoom,
    PlayerFitMode.stretch16x9,
    PlayerFitMode.stretch4x3,
    PlayerFitMode.fitWidth,
    PlayerFitMode.fitHeight,
    PlayerFitMode.original,
    PlayerFitMode.zoom150,
    PlayerFitMode.zoom200,
  ];

  void _toggleFit() {
    HapticFeedback.selectionClick();
    final idx = _fitCycle.indexOf(_fitMode);
    final next = _fitCycle[(idx + 1) % _fitCycle.length];
    setState(() => _fitMode = next);
    _showFitToast();
    _showControls();
  }

  void _showFitToast() {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
          content: Text(
            _fitModeLabel,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          duration: const Duration(milliseconds: 900),
          behavior: SnackBarBehavior.floating,
          backgroundColor: AppColors.surfaceContainerHighest,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      );
  }

  void _toggleRotationLock() {
    HapticFeedback.selectionClick();
    final wasLocked = _rotationLocked;
    setState(() => _rotationLocked = !wasLocked);
    if (_rotationLocked) {
      final size = MediaQuery.of(context).size;
      SystemChrome.setPreferredOrientations([
        size.width > size.height
            ? DeviceOrientation.landscapeLeft
            : DeviceOrientation.portraitUp,
      ]);
    } else {
      SystemChrome.setPreferredOrientations(_isFullscreen
          ? [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]
          : DeviceOrientation.values);
    }
    _showControls();
  }

  void _setupInitialSubtitles() {
    final settings = context.read<SettingsService>();
    final prefLang = settings.subtitleLanguage;
    if (_activeSubtitles.isNotEmpty) {
      final savedUrl = settings.selectedSubtitleTrackUrl;
      SubtitleTrack? savedTrack;
      if (savedUrl.isNotEmpty) {
        for (final candidate in _activeSubtitles) {
          if (candidate.url == savedUrl) {
            savedTrack = candidate;
            break;
          }
        }
      }
      final track = savedTrack ?? SubtitleService.pickBestTrack(_activeSubtitles, prefLang);
      if (track != null) {
        unawaited(_loadSubtitleTrack(track, allowFallback: true));
      }
    }
    if (!widget.isTrailer &&
        (widget.movie.tmdbId > 0 ||
            (widget.movie.imdbId?.trim().isNotEmpty ?? false))) {
      unawaited(_fetchAndMergeExternalSubtitles());
    }
  }

  Future<void> _fetchAndMergeExternalSubtitles({bool force = false}) async {
    if (_loadingExternalSubs) return;
    if (_externalSubsFetched && !force) return;

    final movie = widget.movie;
    final hasIds =
        movie.tmdbId > 0 || (movie.imdbId?.trim().isNotEmpty ?? false);
    if (!hasIds || widget.isTrailer) return;

    final season = _seasonNumber;
    final episode = _episodeNumber;
    final prefLang =
        mounted ? context.read<SettingsService>().subtitleLanguage : 'English';

    _loadingExternalSubs = true;
    _subtitleSheetVersion.value++;

    try {
      var external = await SubtitleService.fetchExternalSubtitles(
        tmdbId: movie.tmdbId,
        imdbId: movie.imdbId,
        isTV: movie.isTV,
        season: season,
        episode: episode,
        preferredLanguage: prefLang,
      );
      // OpenSubtitles v3 remains the first source. If it has no match, widen
      // the search across Wyzie's currently available subtitle providers.
      if (external.isEmpty) {
        external = await SubtitleService.fetchWyzieSubtitles(
          tmdbId: movie.tmdbId,
          imdbId: movie.imdbId,
          isTV: movie.isTV,
          season: season,
          episode: episode,
          preferredLanguage: prefLang,
        );
      }
      if (!mounted) return;
      // Discard stale results if user navigated to another episode mid-flight.
      if (season != _seasonNumber || episode != _episodeNumber) return;

      _externalSubsFetched = true;
      if (external.isNotEmpty) {
        final seen = _activeSubtitles.map((t) => t.url).toSet();
        final merged = [
          ..._activeSubtitles,
          for (final t in external)
            if (seen.add(t.url)) t,
        ];
        _activeSubtitles = merged;

        if (_subtitleCues == null) {
          final savedUrl = context.read<SettingsService>().selectedSubtitleTrackUrl;
          SubtitleTrack? savedTrack;
          if (savedUrl.isNotEmpty) {
            for (final candidate in merged) {
              if (candidate.url == savedUrl) {
                savedTrack = candidate;
                break;
              }
            }
          }
          final best = savedTrack ?? SubtitleService.pickBestTrack(merged, prefLang);
          if (best != null) {
            unawaited(_loadSubtitleTrack(best, allowFallback: true));
          }
        }
        if (mounted) setState(() {});
      }
    } finally {
      _loadingExternalSubs = false;
      if (mounted) {
        _subtitleSheetVersion.value++;
      }
    }
  }

  Future<void> _loadSubtitleTrack(
    SubtitleTrack track, {
    Set<String>? triedUrls,
    bool allowFallback = false,
  }) async {
    final seq = ++_subtitleLoadSeq;
    final prefLang =
        mounted ? context.read<SettingsService>().subtitleLanguage : 'English';
    final attempted = <String>{...?triedUrls, track.url};

    setState(() => _selectedSubtitleTrack = track);
    context.read<SettingsService>().setSelectedSubtitleTrackUrl(track.url);
    _subtitleSheetVersion.value++;

    final loaded = await SubtitleService.loadSubtitle(
      track,
      headers: _activeHeaders,
      obfHosts: _activeObfHosts,
    );

    if (!mounted || seq != _subtitleLoadSeq) return;

    if (loaded != null) {
      try {
        // Parsing thousands of cues with regexes on the UI isolate freezes the
        // whole app for seconds on TV boxes — run it on a worker isolate and
        // keep only the sorted cue list (plain sendable data).
        final type = loaded.type;
        // Use a top-level callback with an explicit sendable payload. Never
        // pass a closure created in this State method to compute/Isolate.run.
        final cues = await compute(
          _parseSubtitleContent,
          (content: loaded.content, type: type),
          debugLabel: 'subtitle-parser',
        );
        if (!mounted || seq != _subtitleLoadSeq) return;

        if (cues.isNotEmpty) {
          setState(() {
            _subtitleCues = cues;
            _selectedSubtitleTrack = track;
            // Apply the cue at the current playback position immediately.
            // This avoids waiting for the next subtitle-sync tick when a track
            // finishes loading after playback has already started.
            final position = _controller?.value.position ?? Duration.zero;
            final currentCue = _subtitleCueAt(position);
            final rawText = currentCue?.data ?? '';
            final initialText = rawText
                .replaceAll(RegExp(r'<[^>]*>'), '')
                .replaceAll('&nbsp;', ' ')
                .trim();
            _setCurrentSubtitleText(initialText);
          });
          _subtitleSheetVersion.value++;
          diagnostics.DiagnosticService.instance.success(
            'Subtitles',
            'Loaded ${type.name.toUpperCase()} track: '
                '${track.label} (${cues.length} cues)',
          );
          return;
        }
      } catch (e) {
        diagnostics.DiagnosticService.instance.warning(
          'Subtitles',
          'Parse failed for ${track.label}: $e',
        );
      }
    }

    diagnostics.DiagnosticService.instance.warning(
      'Subtitles',
      'Track unavailable or empty: ${track.label} (${track.language})',
    );

    // Prevent endless fallback chains; try at most 4 tracks total.
    if (attempted.length < 4) {
      final fallback = SubtitleService.pickBestTrack(
        _activeSubtitles,
        prefLang,
        excludeUrls: attempted,
      );
      if (fallback != null &&
          (allowFallback ||
              SubtitleService.languageMatches(fallback, track.language))) {
        await _loadSubtitleTrack(
          fallback,
          triedUrls: attempted,
          allowFallback: allowFallback,
        );
        return;
      }
    }

    if (!_externalSubsFetched && !_loadingExternalSubs) {
      unawaited(_fetchAndMergeExternalSubtitles());
    } else if (_subtitlesOn && mounted) {
      _showQualityNote('Subtitle track unavailable — try another track');
    }
  }

  Future<void> _configureWyzieKey() async {
    final controller = TextEditingController(
      text: await SubtitleService.getWyzieApiKey() ?? '',
    );
    if (!mounted) {
      controller.dispose();
      return;
    }
    final key = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surfaceContainerHigh,
        title: const Text('Wyzie subtitle key',
            style: TextStyle(color: Colors.white)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Get a free personal key at sub.wyzie.io/redeem (1,000 requests/day). Your key is stored securely on this device and is not included in the app build.',
              style: TextStyle(color: AppColors.onSurfaceVariant, fontSize: 13),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              obscureText: true,
              autofocus: true,
              style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(
                labelText: 'Wyzie API key',
                hintText: 'wyzie-…',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('Save key'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (key == null || !mounted) return;
    await SubtitleService.saveWyzieApiKey(key);
    _externalSubsFetched = false;
    _activeSubtitles = _activeSubtitles
        .where((track) => !track.label.endsWith('(Wyzie)'))
        .toList();
    _subtitleSheetVersion.value++;
    if (key.trim().isNotEmpty) {
      await _fetchAndMergeExternalSubtitles(force: true);
    }
  }

  Future<void> _showSubtitleSheet() async {
    HapticFeedback.selectionClick();
    _hideTimer?.cancel();
    if (!_externalSubsFetched && !_loadingExternalSubs) {
      unawaited(_fetchAndMergeExternalSubtitles());
    }
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: FocusScope(
          autofocus: true,
          child: SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.82,
          child: ValueListenableBuilder<int>(
            valueListenable: _subtitleSheetVersion,
            builder: (_, __, ___) => Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                  child: Row(
                    children: [
                      IconButton(
                        tooltip: 'Set up Wyzie subtitles',
                        onPressed: _configureWyzieKey,
                        icon: const Icon(Icons.vpn_key_rounded,
                            color: AppColors.onSurfaceVariant, size: 18),
                      ),
                      const Icon(Icons.subtitles_rounded,
                          color: Colors.white, size: 20),
                      const SizedBox(width: 10),
                      Text(
                        'Subtitles / Captions',
                        style: AppTheme.cardTitle
                            .copyWith(color: Colors.white, fontSize: 16),
                      ),
                      const Spacer(),
                      if (_loadingExternalSubs)
                        const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white70,
                          ),
                        )
                      else
                        TextButton.icon(
                          onPressed: () =>
                              _fetchAndMergeExternalSubtitles(force: true),
                          icon: const Icon(Icons.refresh_rounded, size: 15),
                          label: const Text('Search again',
                              style: TextStyle(fontSize: 12)),
                          style: TextButton.styleFrom(
                            foregroundColor: _theme.accent,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 4),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                        ),
                    ],
                  ),
                ),
                const Divider(color: Colors.white10),
                ListTile(
                  focusNode: _subtitleSheetInitialFocusNode,
                  autofocus: true,
                  leading: Icon(
                    !_subtitlesOn
                        ? Icons.check_circle_rounded
                        : Icons.circle_outlined,
                    color: !_subtitlesOn
                        ? _theme.accent
                        : AppColors.onSurfaceVariant,
                  ),
                  title:
                      const Text('Off', style: TextStyle(color: Colors.white)),
                  onTap: () {
                    setState(() => _subtitlesOn = false);
                    context.read<SettingsService>().setSubtitlesEnabled(false);
                    Navigator.pop(ctx);
                  },
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                  child: Row(
                    children: [
                      const Icon(Icons.sync_alt_rounded, color: AppColors.onSurfaceVariant, size: 18),
                      const SizedBox(width: 10),
                      const Expanded(child: Text('Subtitle delay', style: TextStyle(color: Colors.white))),
                      IconButton(
                        tooltip: 'Earlier by 0.5 seconds',
                        onPressed: () => _changeSubtitleDelay(-500),
                        icon: const Icon(Icons.remove_circle_outline_rounded, color: Colors.white70),
                      ),
                      Text('${_subtitleDelayMs > 0 ? '+' : ''}${(_subtitleDelayMs / 1000).toStringAsFixed(1)}s', style: const TextStyle(color: Colors.white)),
                      IconButton(
                        tooltip: 'Later by 0.5 seconds',
                        onPressed: () => _changeSubtitleDelay(500),
                        icon: const Icon(Icons.add_circle_outline_rounded, color: Colors.white70),
                      ),
                    ],
                  ),
                ),
                if (_activeSubtitles.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 20, vertical: 12),
                    child: Text(
                      _loadingExternalSubs
                          ? 'Searching OpenSubtitles and Wyzie for matching captions…'
                          : 'No subtitle tracks found for this title.',
                      style: const TextStyle(
                          color: AppColors.onSurfaceVariant, fontSize: 13),
                    ),
                  )
                else
                  Expanded(
                    child: ListView.builder(
                      itemCount: _activeSubtitles.length,
                      itemBuilder: (_, index) {
                        final track = _activeSubtitles[index];
                        final isSelected = _subtitlesOn &&
                            _selectedSubtitleTrack?.url == track.url;
                        final label = track.label.isNotEmpty
                            ? track.label
                            : SubtitleService.displayLanguageName(
                                track.language);
                        final subLabel = track.language.isNotEmpty
                            ? SubtitleService.displayLanguageName(
                                track.language)
                            : '';
                        return ListTile(
                          leading: Icon(
                            isSelected
                                ? Icons.check_circle_rounded
                                : Icons.circle_outlined,
                            color: isSelected
                                ? _theme.accent
                                : AppColors.onSurfaceVariant,
                          ),
                          title: Text(label,
                              style: const TextStyle(color: Colors.white)),
                          subtitle: subLabel.isNotEmpty &&
                                  !label.contains(subLabel)
                              ? Text(subLabel,
                                  style: const TextStyle(
                                      color: AppColors.onSurfaceVariant,
                                      fontSize: 12))
                              : null,
                          onTap: () {
                            Navigator.pop(ctx);
                            setState(() => _subtitlesOn = true);
                            context.read<SettingsService>().setSubtitlesEnabled(true);
                            unawaited(_loadSubtitleTrack(track));
                          },
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
          ),
        ),
      ),
    );
    if (!mounted) return;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    if (_controlsVisible) {
      _playFocusNode.requestFocus();
    } else {
      _playerFocusNode.requestFocus();
    }
  }

  void _changeSubtitleDelay(int deltaMs) {
    final next = (_subtitleDelayMs + deltaMs).clamp(-10000, 10000).toInt();
    setState(() => _subtitleDelayMs = next);
    context.read<SettingsService>().setSubtitleDelayMs(next);
    _subtitleSheetVersion.value++;
    _setCurrentSubtitleText('');
  }

  void _toggleSubtitles() {
    HapticFeedback.selectionClick();
    final next = !_subtitlesOn;
    setState(() => _subtitlesOn = next);
    context.read<SettingsService>().setSubtitlesEnabled(next);
    _setCurrentSubtitleText(_currentSubtitleText);
    if (next && _subtitleCues == null) {
      final prefLang = context.read<SettingsService>().subtitleLanguage;
      final best = SubtitleService.pickBestTrack(_activeSubtitles, prefLang);
      if (best != null) {
        unawaited(_loadSubtitleTrack(best, allowFallback: true));
      } else {
        unawaited(_fetchAndMergeExternalSubtitles(force: true));
      }
    }
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
        content: Text(
          next
              ? 'Subtitles enabled (${_selectedSubtitleTrack?.label ?? context.read<SettingsService>().subtitleLanguage})'
              : 'Subtitles disabled',
          style: const TextStyle(color: Colors.white, fontSize: 13),
        ),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.surfaceContainerHigh,
      ),
    );
    _showControls();
  }

  Future<void> _showCastSheet() async {
    if (_castStarting || !mounted) return;
    _castStarting = true;
    var selectedDevice = false;
    HapticFeedback.selectionClick();
    _hideTimer?.cancel();
    final castMessenger = ScaffoldMessenger.of(context);

    final url = _activeUrl;
    final uri = url == null ? null : Uri.tryParse(url);
    final isNetworkSource = uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https');
    // The active source can change from an offline file back to a network
    // stream while this player route remains mounted; inspect the current URL
    // rather than the route's original downloadPlayback flag.
    final isLocalDownload = url != null && !isNetworkSource;
    if (url == null || url.isEmpty || _activeAsset != null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('This media source cannot be shared with a Cast receiver.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      _showControls();
      _castStarting = false;
      return;
    }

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
              Text('Cast to device',
                  style: AppTheme.cardTitle.copyWith(color: Colors.white)),
              const SizedBox(height: 6),
              Text(
                isLocalDownload
                    ? 'Cast this downloaded video over your local Wi-Fi.'
                    : 'Cinesphere will relay this stream from your phone so provider headers remain private.',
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
                    constraints: const BoxConstraints(maxHeight: 300),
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
                            if (selectedDevice) return;
                            selectedDevice = true;
                            Navigator.of(sheetContext).pop();
                            final bridge = CastBridgeService.instance;
                            try {
                              await CastBridgeService.instance.connectToDevice(device);

                              final castUri = isLocalDownload
                                  ? await bridge.startLocalMedia(url)
                                  : await bridge.startStream(
                                      url: url,
                                      headers: _buildHeadersForUrl(url, _activeHeaders),
                                      initialManifest:
                                          _pendingManifest ?? widget.masterPlaylist,
                                      obfHosts: _activeObfHosts,
                                    );
                              final isHls = castUri.path.toLowerCase().endsWith('.m3u8') ||
                                  castUri.queryParameters['mime'] ==
                                      'application/x-mpegURL';
                              final mime = castUri.queryParameters['mime'] ??
                                  (isHls ? 'application/x-mpegURL' : 'video/mp4');
                              final mediaInformation = GoogleCastMediaInformation(
                                contentId: castUri.toString(),
                                contentUrl: castUri,
                                contentType: mime,
                                streamType: widget.isLive
                                    ? CastMediaStreamType.live
                                    : CastMediaStreamType.buffered,
                                metadata: GoogleCastMovieMediaMetadata(
                                  title: widget.movie.title,
                                  images: widget.movie.imageUrl.isEmpty
                                      ? const []
                                      : [
                                          GoogleCastImage(
                                            url: Uri.parse(widget.movie.imageUrl),
                                            height: 480,
                                            width: 320,
                                          ),
                                        ],
                                ),
                              );
                              // This is a single video, not a queue. Use the
                              // receiver's standard LOAD command; some TV
                              // implementations show only the Default Media
                              // Receiver screen when a queue-load is rejected.
                              await GoogleCastRemoteMediaClient.instance.loadMedia(
                                mediaInformation,
                                autoPlay: true,
                                playPosition:
                                    _controller?.value.position ?? Duration.zero,
                              );
                              if (!mounted) return;
                              await _controller?.pause();
                              castMessenger.showSnackBar(
                                SnackBar(
                                  content: Text('Casting ${widget.movie.title} to ${device.friendlyName}'),
                                  behavior: SnackBarBehavior.floating,
                                ),
                              );
                            } catch (error) {
                              await bridge.stop();
                              if (!mounted) return;
                              castMessenger.showSnackBar(
                                SnackBar(
                                  content: Text('Could not start Cast: $error'),
                                  behavior: SnackBarBehavior.floating,
                                ),
                              );
                            } finally {
                              _castStarting = false;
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
                label: const Text('Stop casting'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!selectedDevice) _castStarting = false;
    _showControls();
  }

  Future<void> _showPlayOnTvSheet() async {
    HapticFeedback.selectionClick();
    _hideTimer?.cancel();
    final lan = LanPlaybackService.instance;
    final addressController = TextEditingController(
      text: lan.pairedDeviceAddress ?? '',
    );
    final pinController = TextEditingController();
    var busy = false;
    var message = '';
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => StatefulBuilder(
        builder: (ctx, setSheetState) => SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              20, 20, 20, 20 + MediaQuery.viewInsetsOf(ctx).bottom,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Play on TV',
                    style: AppTheme.cardTitle.copyWith(color: Colors.white)),
                const SizedBox(height: 8),
                Text(
                  lan.isPaired
                      ? 'Paired with ${lan.pairedDeviceName ?? 'your TV'}. Pairing is saved on this phone.'
                      : 'Connect to the same Wi-Fi as your TV. On the TV, open Settings → Play on TV to show its IP address and pairing PIN.',
                  style: AppTheme.metadata.copyWith(
                    color: AppColors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 14),
                if (!lan.isPaired || message == 'change') ...[
                  TextField(
                    controller: addressController,
                    keyboardType: TextInputType.number,
                    style: const TextStyle(color: Colors.white),
                    decoration: const InputDecoration(
                      labelText: 'TV IP address',
                      hintText: '192.168.1.25',
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: pinController,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    style: const TextStyle(color: Colors.white),
                    decoration: const InputDecoration(
                      labelText: '6-digit TV pairing PIN',
                      counterText: '',
                    ),
                  ),
                ],
                if (message.isNotEmpty && message != 'change')
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text(message,
                      style: const TextStyle(color: AppColors.secondary)),
                  ),
                const SizedBox(height: 18),
                Row(
                  children: [
                    if (lan.isPaired)
                      TextButton(
                        onPressed: busy ? null : () async {
                          await lan.unpair();
                          setSheetState(() => message = 'change');
                        },
                        child: const Text('Change TV'),
                      ),
                    const Spacer(),
                    FilledButton.icon(
                      onPressed: busy ? null : () async {
                        setSheetState(() { busy = true; message = ''; });
                        try {
                          if (!lan.isPaired || message == 'change') {
                            final ok = await lan.pairWithReceiver(
                              address: addressController.text,
                              pin: pinController.text,
                              deviceName: 'Cinesphere phone',
                            );
                            if (!ok) {
                              setSheetState(() {
                                busy = false;
                                message = 'Pairing failed. Check the TV PIN and IP address.';
                              });
                              return;
                            }
                          }
                          final current = _controller?.value.position ?? Duration.zero;
                          final sent = await lan.sendPlayback(
                            tmdbId: widget.movie.tmdbId,
                            title: widget.movie.title,
                            isTv: widget.movie.isTV,
                            season: _seasonNumber,
                            episode: _episodeNumber,
                            position: current,
                            movie: widget.movie.toJson(),
                          );
                          if (!mounted) return;
                          if (sent) {
                            await _controller?.pause();
                            if (ctx.mounted) Navigator.of(ctx).pop();
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text(
                                'Playing on ${lan.pairedDeviceName ?? 'TV'} from ${current.inMinutes}:${(current.inSeconds % 60).toString().padLeft(2, '0')}',
                              )),
                            );
                          } else {
                            setSheetState(() {
                              busy = false;
                              message = 'TV did not accept playback. Make sure Cinesphere is open on the TV.';
                            });
                          }
                        } catch (error) {
                          setSheetState(() {
                            busy = false;
                            message = error.toString();
                          });
                        }
                      },
                      icon: busy
                          ? const SizedBox(width: 16, height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.cast_rounded),
                      label: Text(busy ? 'Connecting…' : 'Play on TV'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    addressController.dispose();
    pinController.dispose();
    _showControls();
  }

  Future<void> _pickSpeed() async {
    _hideTimer?.cancel();
    final result = await showModalBottomSheet<double>(
      context: context,
      backgroundColor: AppColors.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 12),
            Text('Playback speed',
                style: AppTheme.cardTitle.copyWith(color: AppColors.white)),
            const SizedBox(height: 8),
            ..._theme.playbackSpeeds.map(
              (s) => ListTile(
                dense: true,
                title: Text(
                  '${s.toStringAsFixed(s.truncateToDouble() == s ? 1 : 2)}x',
                  style: AppTheme.metadata.copyWith(
                    color: s == _speed ? _theme.accent : AppColors.onSurface,
                    fontWeight: s == _speed ? FontWeight.w700 : FontWeight.w400,
                  ),
                ),
                trailing: s == _speed
                    ? Icon(Icons.check_rounded, color: _theme.accent, size: 20)
                    : null,
                onTap: () => Navigator.pop(ctx, s),
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (result != null) {
      setState(() => _speed = result);
      _controller?.setPlaybackSpeed(result);
    }
    _showControls();
  }

  Future<void> _applyExactResolution(int height) async {
    if (height <= 0 || !_isNetworkPlayback) return;
    final controller = _controller;
    if (controller == null) return;
    final settings = context.read<SettingsService>();
    final mapped = height >= 1800
        ? VideoQuality.uhd4k
        : height >= 900
            ? VideoQuality.fullHd1080
            : height >= 650
                ? VideoQuality.hd720
                : VideoQuality.sd480;
    setState(() {
      _manualResolutionHeight = height;
      _quality = mapped;
      _servedQuality = mapped;
    });
    settings.setStreamQuality(mapped);
    _qualityGraceUntil = DateTime.now().add(const Duration(seconds: 8));
    if (controller.value.size.height.round() == height &&
        !controller.isVideoTrackSupportAvailable()) {
      _showQualityNote('Already playing at ${height}p');
      return;
    }
    if (_usesNativeVideoTrackSelection &&
        controller.isVideoTrackSupportAvailable()) {
      try {
        final tracks = await controller.getVideoTracks();
        VideoTrack? match;
        for (final track in tracks) {
          if (_videoTrackHeight(track) == height) {
            match = track;
            break;
          }
        }
        if (match != null) {
          await controller.selectVideoTrack(match);
          _showQualityNote('Resolution set to ${height}p');
          return;
        }
      } catch (error) {
        diagnostics.DiagnosticService.instance.warning(
          'VideoPlayer', 'Could not select native ${height}p track: $error');
      }
    }
    StreamProxyService.instance
      ..setQualityTargetHeight(height)
      ..setQualityPinned(true);
    await _reloadAtCurrentPosition(reason: 'exact resolution $height p');
    _showQualityNote('Resolution set to ${height}p');
  }

  Future<void> _pickQuality() async {
    _hideTimer?.cancel();
    final settingsService = context.read<SettingsService>();
    final delivery = context.read<MediaDeliveryService>();
    final completedDownload = delivery.findCompletedDownload(
      widget.movie.id,
      season: _seasonNumber,
      episode: _episodeNumber,
    );
    final isOffline = _isCurrentSourceOffline;

    final availableHeights = <int>{
      ...StreamProxyService.instance.availableResolutions,
    };
    final activeController = _controller;
    if (activeController != null &&
        activeController.isVideoTrackSupportAvailable()) {
      try {
        final tracks = await activeController.getVideoTracks();
        for (final track in tracks) {
          final height = _videoTrackHeight(track);
          if (height != null && height > 0) availableHeights.add(height);
        }
      } catch (_) {}
    }
    final actualSize =
        activeController != null && activeController.value.isInitialized
            ? activeController.value.size
            : Size.zero;
    final actualCurrentHeight = actualSize.width > 0 && actualSize.height > 0
        ? (actualSize.width < actualSize.height
            ? actualSize.width.round()
            : actualSize.height.round())
        : 0;
    // Keep the list restricted to renditions actually advertised by the
    // manifest/player. Only use the decoder's observed output as a last-resort
    // option when neither source exposes a rendition list.
    if (availableHeights.isEmpty && actualCurrentHeight > 0) {
      availableHeights.add(actualCurrentHeight);
    }
    final selectedHeight =
        actualCurrentHeight > 0 ? actualCurrentHeight : _reportedVideoHeight;
    final sortedHeights = availableHeights.toList()..sort((a, b) => b.compareTo(a));

    final result = await showModalBottomSheet<_QualityOption>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.82,
          ),
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 14),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Row(
                    children: [
                      const Icon(Icons.high_quality_rounded,
                          color: AppColors.secondary, size: 22),
                      const SizedBox(width: 10),
                      Text('Video Quality',
                          style: AppTheme.cardTitle
                              .copyWith(color: AppColors.white)),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                if (completedDownload != null) ...[
                  ListTile(
                    dense: true,
                    leading: Icon(
                      isOffline
                          ? Icons.radio_button_checked_rounded
                          : Icons.download_done_rounded,
                      color: isOffline ? _theme.accent : AppColors.secondary,
                      size: 20,
                    ),
                    title: Text(
                      'Downloaded File (${_qualityShortName(completedDownload.quality)})',
                      style: TextStyle(
                        color: isOffline ? _theme.accent : Colors.white,
                        fontWeight:
                            isOffline ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                    subtitle: Text(
                      isOffline
                          ? 'Currently playing from local storage • Offline'
                          : 'Play from local storage • No internet required',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.6),
                        fontSize: 11,
                      ),
                    ),
                    onTap: () => Navigator.pop(
                        ctx, _QualityOption.offline(completedDownload)),
                  ),
                  const Divider(color: Colors.white12, height: 1),
                ],
                ListTile(
                  dense: true,
                  leading: Icon(
                    (!isOffline && _quality == VideoQuality.auto)
                        ? Icons.radio_button_checked_rounded
                        : Icons.radio_button_off_rounded,
                    color: (!isOffline && _quality == VideoQuality.auto)
                        ? _theme.accent
                        : Colors.white54,
                    size: 20,
                  ),
                  title: Text(
                    'Auto (Network Adaptive)',
                    style: TextStyle(
                      color: (!isOffline && _quality == VideoQuality.auto)
                          ? _theme.accent
                          : Colors.white,
                      fontWeight: (!isOffline && _quality == VideoQuality.auto)
                          ? FontWeight.w700
                          : FontWeight.w400,
                    ),
                  ),
                  subtitle: Text(
                    isOffline
                        ? 'Stream online • Adapts to real network speed'
                        : _servedQuality == VideoQuality.auto
                            ? 'Seamless adaptive streaming across available resolutions'
                            : 'Adapts to real network speed • Currently ${_qualityShortName(_servedQuality)}',
                    style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.6),
                        fontSize: 11),
                  ),
                  onTap: () => Navigator.pop(
                      ctx, const _QualityOption.quality(VideoQuality.auto)),
                ),
                const Divider(color: Colors.white12, height: 1),
                ...sortedHeights.map(
                  (height) {
                    // Auto owns the selected-state indicator; a fixed
                    // resolution can still be labelled "Currently playing"
                    // without implying that the user selected/pinned it.
                    final isSelected = !isOffline &&
                        _quality != VideoQuality.auto &&
                        (_manualResolutionHeight == height ||
                            (_manualResolutionHeight == null && selectedHeight == height));
                    return ListTile(
                      dense: true,
                      leading: Icon(
                        isSelected
                            ? Icons.radio_button_checked_rounded
                            : Icons.radio_button_off_rounded,
                        color: isSelected ? _theme.accent : Colors.white54,
                        size: 20,
                      ),
                      title: Text(
                        height == 1080 ? '1080p Full HD' : '${height}p',
                        style: TextStyle(
                          color: isSelected ? _theme.accent : Colors.white,
                          fontWeight:
                              isSelected ? FontWeight.w700 : FontWeight.w400,
                        ),
                      ),
                      subtitle: Text(
                        '${height == selectedHeight ? 'Currently playing' : 'Available in this stream'}',
                        style: TextStyle(
                            color: Colors.white.withValues(alpha: 0.6),
                            fontSize: 11),
                      ),
                      onTap: () => Navigator.pop(
                          ctx, _QualityOption.resolution(height)),
                    );
                  },
                ),
                const SizedBox(height: 16),
              ],
            ),
          ),
        ),
      ),
    );

    if (result == null) {
      _showControls();
      return;
    }

    if (result.resolutionHeight != null) {
      await _applyExactResolution(result.resolutionHeight!);
      _showControls();
      return;
    }

    if (result.isOffline) {
      final dl = result.downloadItem ?? completedDownload;
      if (isOffline) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
              content: Text(
                'Already playing downloaded ${_qualityShortName(dl?.quality ?? _servedQuality)} file',
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
              duration: const Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
              backgroundColor: AppColors.surfaceContainerHigh,
            ),
          );
        }
      } else if (dl != null) {
        final currentPos = _controller?.value.position ?? Duration.zero;
        final path =
            delivery.offlineLocalPath(dl) ?? VideoService.localDemoAsset;
        final offlineSource = PlayableSource(
          url: path.startsWith('http') ? path : null,
          assetPath: path.startsWith('http') ? null : path,
          title: widget.movie.title,
          quality: dl.quality,
          isOffline: true,
          cdn: 'Local Storage',
        );
        _servedQuality = dl.quality;
        _quality = dl.quality;
        await _swapToSource(
          offlineSource,
          season: _seasonNumber ?? 1,
          episode: _episodeNumber ?? 1,
          initialPosition: currentPos,
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
              content: Text(
                'Switched to offline download (${_qualityShortName(dl.quality)})',
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
              duration: const Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
              backgroundColor: AppColors.surfaceContainerHigh,
            ),
          );
        }
      }
      _showControls();
      return;
    }

    _manualResolutionHeight = null;
    StreamProxyService.instance.setQualityTarget(_proxyQualityTarget);
    final selectedQuality = result.quality;
    if (selectedQuality == null) {
      _showControls();
      return;
    }

    if (isOffline) {
      if (completedDownload != null &&
          completedDownload.quality == selectedQuality) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
              content: Text(
                'Already playing downloaded ${_qualityShortName(selectedQuality)} file (Offline)',
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
              duration: const Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
              backgroundColor: AppColors.surfaceContainerHigh,
            ),
          );
        }
        _showControls();
        return;
      }

      final currentPos = _controller?.value.position ?? Duration.zero;
      setState(() => _isSwitchingStream = true);
      _showQualityNote(
          'Switching to ${selectedQuality.label} (Online Stream)...');

      try {
        final onlineSource = await delivery.resolveStream(
          widget.movie,
          season: _seasonNumber,
          episode: _episodeNumber,
          ignoreOffline: true,
          qualityOverride: selectedQuality,
        );
        if (!mounted) return;
        if (onlineSource.url == null || onlineSource.url!.isEmpty) {
          throw Exception('No stream URL available');
        }

        _isPlayingOfflineSource = false;
        _quality = selectedQuality;
        settingsService.setStreamQuality(selectedQuality);
        _servedQuality = selectedQuality == VideoQuality.auto
            ? _autoStartQuality
            : selectedQuality == VideoQuality.highest
                ? VideoQuality.uhd4k
                : selectedQuality;
        _applyProxyQuality();

        await _swapToSource(
          onlineSource,
          season: _seasonNumber ?? 1,
          episode: _episodeNumber ?? 1,
          initialPosition: currentPos,
        );

        if (mounted) {
          setState(() => _isSwitchingStream = false);
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
              content: Text(
                'Switched to ${selectedQuality.label} (Online Stream)',
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
              duration: const Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
              backgroundColor: AppColors.surfaceContainerHigh,
            ),
          );
        }
      } catch (e) {
        diagnostics.DiagnosticService.instance.warning(
          'VideoPlayer',
          'Could not switch to online stream: $e',
        );
        if (mounted) {
          setState(() => _isSwitchingStream = false);
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
              content: Text(
                'Cannot switch resolution: No internet connection. Continuing offline playback.',
                style: TextStyle(color: Colors.white, fontSize: 13),
              ),
              duration: Duration(seconds: 4),
              behavior: SnackBarBehavior.floating,
              backgroundColor: AppColors.surfaceContainerHigh,
            ),
          );
        }
      }
      _showControls();
      return;
    }

    if (selectedQuality != _quality) {
      setState(() => _quality = selectedQuality);
      settingsService.setStreamQuality(selectedQuality);
      _slowSamples = 0;
      _fastSamples = 0;
      // Auto always resolves to the adaptive sentinel — the proxy serves the
      // whole ladder and lets the player climb. No TV-specific 720p step-down.
      final target = selectedQuality == VideoQuality.auto
          ? VideoQuality.auto
          : _preferredQuality;
      final sameFixed = target != VideoQuality.auto &&
          _servedQuality != VideoQuality.auto &&
          _rungOf(target) == _rungOf(_servedQuality);
      if (target != _servedQuality && !sameFixed) {
        _setServedQuality(target);
      } else {
        _applyProxyQuality();
        if (selectedQuality == VideoQuality.auto &&
            _usesNativeVideoTrackSelection) {
          final controller = _controller;
          if (controller != null && controller.value.isInitialized) {
            unawaited(
              _selectNativeVideoQuality(controller, VideoQuality.auto),
            );
          }
        }
      }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
            content: Text(
              selectedQuality == VideoQuality.auto
                  ? 'Quality set to Auto (Smooth adaptive streaming)'
                  : 'Quality set to ${selectedQuality.label}',
              style: const TextStyle(color: Colors.white, fontSize: 13),
            ),
            duration: const Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
            backgroundColor: AppColors.surfaceContainerHigh,
          ),
        );
      }
    }
    _showControls();
  }

  void _showMoreMenu() {
    HapticFeedback.selectionClick();
    _hideTimer?.cancel();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.85,
          ),
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(height: 12),
                Text('More options',
                    style: AppTheme.cardTitle.copyWith(color: Colors.white)),
                const SizedBox(height: 8),
                if (_resolvedCdn != null) ...[
                  ListTile(
                    leading: const Icon(Icons.cloud_done_rounded,
                        color: AppColors.secondary),
                    title: const Text('Stream Server / CDN',
                        style: TextStyle(color: Colors.white)),
                    subtitle: Text(
                      _resolvedCdn!,
                      style: const TextStyle(
                        color: AppColors.secondary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    trailing: IconButton(
                      icon: const Icon(Icons.copy_rounded,
                          color: Colors.white54, size: 18),
                      tooltip: 'Copy stream URL',
                      onPressed: () {
                        final copyText = _activeUrl ?? _resolvedCdn!;
                        Clipboard.setData(ClipboardData(text: copyText));
                        Navigator.pop(ctx);
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
                            content: Text('Stream URL copied to clipboard'),
                            behavior: SnackBarBehavior.floating,
                          ),
                        );
                      },
                    ),
                  ),
                  const Divider(color: Colors.white12, height: 1),
                ],
                ListTile(
                  leading: const Icon(Icons.live_tv_rounded,
                      color: AppColors.secondary),
                  title: const Text('Play on TV',
                      style: TextStyle(color: Colors.white)),
                  subtitle: const Text(
                    'Open this title in Cinesphere on your paired TV.',
                    style: TextStyle(color: AppColors.onSurfaceVariant),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _showPlayOnTvSheet();
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.swap_horiz_rounded,
                      color: AppColors.secondary),
                  title: const Text('Switch stream / server',
                      style: TextStyle(color: Colors.white)),
                  subtitle: Text(
                    _resolvedCdn != null
                        ? 'Current: $_resolvedCdn • Tap to cycle server'
                        : 'Try alternative stream source',
                    style: const TextStyle(color: AppColors.onSurfaceVariant),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _switchStream();
                  },
                ),
                if (_showEpisodeNav) ...[
                  ListTile(
                    leading: const Icon(Icons.skip_previous_rounded,
                        color: Colors.white),
                    title: Text(
                        _isSeriesPlayback
                            ? 'Previous episode'
                            : widget.isLive
                                ? 'Previous channel'
                                : 'Previous title',
                        style: const TextStyle(color: Colors.white)),
                    subtitle: Text(
                      _isSeriesPlayback
                          ? (_hasPreviousEpisode
                              ? 'Season $_seasonNumber • Episode ${(_episodeNumber ?? 1) - 1}'
                              : 'First episode of this season')
                          : widget.isLive
                              ? 'Switch to the previous channel'
                              : 'Back in this download list',
                      style: const TextStyle(color: AppColors.onSurfaceVariant),
                    ),
                    enabled: _canGoPrevious,
                    onTap: _canGoPrevious
                        ? () {
                            Navigator.pop(ctx);
                            _playPreviousEpisode();
                          }
                        : null,
                  ),
                  ListTile(
                    leading: const Icon(Icons.skip_next_rounded,
                        color: Colors.white),
                    title: Text(
                        _isSeriesPlayback
                            ? 'Next episode'
                            : widget.isLive
                                ? 'Next channel'
                                : 'Next title',
                        style: const TextStyle(color: Colors.white)),
                    subtitle: Text(
                      _isSeriesPlayback
                          ? 'Season $_seasonNumber • Episode ${(_episodeNumber ?? 0) + 1}'
                          : widget.isLive
                              ? 'Switch to the next channel'
                              : 'Forward in this download list',
                      style: const TextStyle(color: AppColors.onSurfaceVariant),
                    ),
                    enabled: _canGoNext,
                    onTap: _canGoNext
                        ? () {
                            Navigator.pop(ctx);
                            _playNextEpisode();
                          }
                        : null,
                  ),
                ],
                ListTile(
                  leading: const Icon(Icons.high_quality_rounded,
                      color: Colors.white),
                  title: const Text('Video Quality',
                      style: TextStyle(color: Colors.white)),
                  subtitle: Text(
                    _qualityPillLabel,
                    style: const TextStyle(color: AppColors.onSurfaceVariant),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _pickQuality();
                  },
                ),
                if (_canPickAudio)
                  ListTile(
                    leading: const Icon(Icons.graphic_eq_rounded,
                        color: Colors.white),
                    title: const Text('Audio Track',
                        style: TextStyle(color: Colors.white)),
                    subtitle: Text(
                      _audioPillLabel,
                      style: const TextStyle(color: AppColors.onSurfaceVariant),
                    ),
                    onTap: () {
                      Navigator.pop(ctx);
                      _pickAudio();
                    },
                  ),
                ListTile(
                  leading: const Icon(Icons.speed_rounded, color: Colors.white),
                  title: const Text('Playback speed',
                      style: TextStyle(color: Colors.white)),
                  subtitle: Text(
                    '${_speed.toStringAsFixed(_speed.truncateToDouble() == _speed ? 1 : 2)}x',
                    style: const TextStyle(color: AppColors.onSurfaceVariant),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _pickSpeed();
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.aspect_ratio_rounded,
                      color: Colors.white),
                  title: const Text('Aspect ratio',
                      style: TextStyle(color: Colors.white)),
                  subtitle: Text(
                    _fitModeLabel,
                    style: const TextStyle(color: AppColors.onSurfaceVariant),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _toggleFit();
                  },
                ),
                ListTile(
                  leading: Icon(
                    _subtitlesOn
                        ? Icons.subtitles_rounded
                        : Icons.subtitles_off_rounded,
                    color: _subtitlesOn ? _theme.accent : Colors.white,
                  ),
                  title: const Text('Subtitles',
                      style: TextStyle(color: Colors.white)),
                  subtitle: Text(
                    _subtitlesOn
                        ? '${_selectedSubtitleTrack?.label ?? context.read<SettingsService>().subtitleLanguage} (On)'
                        : 'Off',
                    style: const TextStyle(color: AppColors.onSurfaceVariant),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _showSubtitleSheet();
                  },
                ),
                ListTile(
                  leading:
                      const Icon(Icons.bedtime_outlined, color: Colors.white),
                  title: const Text('Sleep timer',
                      style: TextStyle(color: Colors.white)),
                  subtitle: const Text('Not configured',
                      style: TextStyle(color: AppColors.onSurfaceVariant)),
                  onTap: () {
                    Navigator.pop(ctx);
                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        margin: _playerSnackBarMargin(),
                        content: Text(
                          'Sleep timer coming soon',
                          style: TextStyle(color: Colors.white, fontSize: 13),
                        ),
                        behavior: SnackBarBehavior.floating,
                        backgroundColor: AppColors.surfaceContainerHigh,
                      ),
                    );
                  },
                ),
                const SizedBox(height: 16),
              ],
            ),
          ),
        ),
      ),
    ).then((_) => _showControls());
  }

  Future<void> _toggleFullscreen() async {
    HapticFeedback.selectionClick();
    final bool next = !_isFullscreen;
    setState(() => _isFullscreen = next);
    try {
      if (kIsWeb) {
        if (next) {
          await web_fullscreen.requestFullscreen();
        } else {
          web_fullscreen.exitFullscreen();
        }
      } else if (!_rotationLocked) {
        if (next) {
          await SystemChrome.setEnabledSystemUIMode(
              SystemUiMode.immersiveSticky);
          await SystemChrome.setPreferredOrientations([
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ]);
        } else {
          await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
          await SystemChrome.setPreferredOrientations(
            _tvLayout
                ? [
                    DeviceOrientation.landscapeLeft,
                    DeviceOrientation.landscapeRight,
                  ]
                : [
                    DeviceOrientation.portraitUp,
                  ],
          );
        }
      }
    } catch (_) {
      // Some platforms don't support programmatic fullscreen.
    }
    _showControls();
  }

  /// Navigates to the next episode. Called automatically by the countdown
  /// or immediately when the user taps "Next Episode".
  void _playNextEpisode() {
    unawaited(_playNextEpisodeAsync());
  }

  Future<void> _playNextEpisodeAsync() async {
    if (!mounted || _swappingSource) return;
    _nextEpisodeTimer?.cancel();
    if (widget.downloadPlayback || widget.isLive) {
      _controller?.pause();
      _wantsPlayback = false;
      widget.onPlayNext?.call();
      return;
    }
    if (_isSeriesPlayback && !_hasNextEpisode) {
      await _loadSeasonEpisodeMax();
      if (!mounted || !_hasNextEpisode) return;
    }
    final currentSeason = _seasonNumber ?? 1;
    final nextEpisode = (_episodeNumber ?? 1) + 1;

    setState(() => _swappingSource = true);
    try {
      final preloaded = _preloadedNextSource;
      final source = (preloaded != null &&
              ((preloaded.url?.isNotEmpty ?? false) ||
                  (preloaded.assetPath?.isNotEmpty ?? false)))
          ? preloaded
          : await context.read<MediaDeliveryService>().resolveStream(
                widget.movie,
                season: currentSeason,
                episode: nextEpisode,
              );
      if (!mounted) return;
      await _swapToSource(
        source,
        season: currentSeason,
        episode: nextEpisode,
      );
    } catch (e) {
      if (!mounted) return;
      diagnostics.DiagnosticService.instance.error(
        'VideoPlayer',
        'Could not load S$currentSeason E$nextEpisode: $e',
      );
      _showQualityNote('Could not load S$currentSeason E$nextEpisode');
    } finally {
      if (mounted) setState(() => _swappingSource = false);
    }
  }

  /// Loads [source] into this player instead of pushing a new route.
  ///
  /// The surface, controls state and landscape/fullscreen orientation all
  /// survive, so moving between episodes or servers never drops back to the
  /// resolver screen or to portrait.
  Future<void> _swapToSource(
    PlayableSource source, {
    required int season,
    required int episode,
    int? providerIndex,
    bool resetStreamHistory = true,
    Duration? initialPosition,
  }) async {
    if (!mounted) return;
    final previousEpisode = _episodeNumber;
    final previousSeason = _seasonNumber;
    final old = _controller;
    final oldPosition = old?.value.position ?? Duration.zero;
    _controllerReplacementInProgress = true;
    _controllerInitRequestId++;
    _forceNetworkProxyFallback = false;
    _recordControllerReplacement(
      'source switch to S$season E$episode',
      oldPosition,
    );
    _bufferingDiagnosticStartedAt = null;
    _persistProgress(old, forceTrakt: true);
    _controller = null;
    old?.removeListener(_onTick);
    try {
      await old?.pause();
    } catch (_) {}
    await old?.dispose();
    if (!mounted) return;

    _seasonOverride = season;
    _episodeOverride = episode;
    if (episode != previousEpisode) _episodeTitleOverride = null;
    _activeUrl = source.url;
    _nativeVideoTrackSelectionUnavailable = false;
    _activeAsset = source.assetPath;
    _activeHeaders = source.headers;
    _activeCdn = source.cdn;
    _activeIsCameraCopy = source.isCameraCopy;
    if (_isSeriesPlayback) {
      _episodeCamFlags[episode] = source.isCameraCopy;
    } else if (source.isCameraCopy) {
      CameraCopyStatusService.instance.markCameraCopy(widget.movie.tmdbId);
    }
    _activeSubtitles = source.subtitles;
    _activeObfHosts = source.obfHosts;
    _pendingManifest = source.masterPlaylist;
    _audioTracks = source.audioTracks;
    _audioLanguage =
        _initialAudioLanguage(context.read<SettingsService>().audioLanguage);
    StreamProxyService.instance.setAudioTarget(_proxyAudioLanguage);

    _isPlayingOfflineSource = source.isOffline ||
        (source.url != null &&
            !source.url!.startsWith('http://') &&
            !source.url!.startsWith('https://')) ||
        (source.assetPath != null && source.assetPath!.isNotEmpty);
    if (initialPosition != null) {
      _pendingSeekPosition = initialPosition;
    }

    if (_isPlayingOfflineSource) {
      _servedQuality = source.quality;
      _quality = source.quality;
    } else if (_quality == VideoQuality.auto) {
      _servedQuality = _autoStartQuality;
    } else {
      _servedQuality = _preferredQuality;
    }
    _applyProxyQuality();
    if (resetStreamHistory) {
      _triedStreamUrls.clear();
      _currentProviderIndex = 0;
    } else if (providerIndex != null) {
      _currentProviderIndex = providerIndex;
    }

    _setSkipIntroVisible(false);
    _skipIntroDismissed = false;
    _autoIntroSkipped = false;
    _ensureIntroSegments();
    _setNextEpisodeVisible(false);
    _nextEpisodeCountdown = _kNextEpisodeCountdownSeconds;
    _nextEpisodeCountdownNotifier.value = _nextEpisodeCountdown;
    _nextEpisodeTimer?.cancel();
    _preloadedNextEpisode = false;
    if (episode != previousEpisode || season != previousSeason) {
      _nextEpisodeDismissed = false;
    }
    _preloadedNextSource = null;
    if (season != previousSeason) {
      // Episode metadata is season-scoped: drop cached episode lists, the
      // season max/titles and camera flags so the next open refetches.
      _seasonEpisodes = null;
      _seasonEpisodesFuture = null;
      _episodesSeason = null;
      _seasonEpisodeMax = null;
      _seasonEpisodeMaxFuture = null;
      _seasonEpisodeTitles.clear();
      _episodeCamFlags.clear();
      for (final node in _episodeCardFocusNodes.values) {
        node.dispose();
      }
      _episodeCardFocusNodes.clear();
    }
    _traktStopSent = false;
    _lastTraktScrobbleAt = null;
    _lastTraktScrobbleProgress = -1;
    _stallNudges = 0;
    _lastStallPosition = Duration.zero;
    _lastStallProgressAt = DateTime.now();
    _bufferingSince = null;
    _initRetryCount = 0;
    _error = null;
    _resetPlaybackNotifiers();
    _selectedSubtitleTrack = null;
    _subtitleCues = null;
    _subtitleLoadSeq++;
    _loadingExternalSubs = false;
    _externalSubsFetched = false;
    _subtitleSheetVersion.value++;

    if (!mounted) return;
    setState(() {});
    _setupInitialSubtitles();
    _initController();
    _startQualitySampling();
    _showControls();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _showCameraCopyWarning();
    });
  }

  int? get _seasonNumber =>
      _seasonOverride ??
      widget.season ??
      (widget.movie is TVShow ? (widget.movie as TVShow).season : null);

  int? get _episodeNumber =>
      _episodeOverride ??
      widget.episode ??
      (widget.movie is TVShow ? (widget.movie as TVShow).episode : null);

  /// True when TMDB/model metadata explicitly identifies the launched item
  /// as a series. A display badge is not media identity: title collisions or
  /// generic "TV" labels must never turn a feature film into an episode.
  bool get _looksLikeSeries => widget.movie.isTV;

  /// Name of the episode being played, when the model describes this exact
  /// season/episode. Placeholder labels ("S1 E2") are skipped because the
  /// metadata line already spells them out.
  String? get _episodeTitle {
    if (_episodeTitleOverride != null) return _episodeTitleOverride;
    final movie = widget.movie;
    if (movie is! TVShow || !_isSeriesPlayback) return null;
    if (movie.season != _seasonNumber) return null;
    if (movie.episode != _episodeNumber) return null;
    final title = movie.episodeTitle.trim();
    if (title.isEmpty) return null;
    if (RegExp(r'^S\d+\s*E\d+$', caseSensitive: false).hasMatch(title)) {
      return null;
    }
    return title;
  }

  /// True when the current item belongs to a season — drives the episode
  /// navigation controls (streaming and downloaded episodes alike).
  bool get _isSeriesPlayback =>
      !widget.isTrailer && _looksLikeSeries && _episodeNumber != null;

  /// Whether the Episodes picker applies at all. Looser than
  /// [_isSeriesPlayback] on purpose: the picker is worth showing for any TV
  /// episode, even one whose exact episode number the caller did not pass, so
  /// the viewer can always reach the rest of the season.
  bool get _canBrowseEpisodes => !widget.isTrailer && _looksLikeSeries;

  bool get _hasPreviousEpisode => (_episodeNumber ?? 1) > 1;

  /// Whether a further episode exists in this season. Unknown until TMDB
  /// answers, so an unresolved max keeps the old optimistic behaviour.
  bool get _hasNextEpisode {
    final episode = _episodeNumber;
    if (episode == null) return true;
    final max = _seasonEpisodeMax;
    return max == null || episode < max;
  }

  Future<int?> _loadSeasonEpisodeMax() {
    final known = _seasonEpisodeMax;
    if (known != null) return Future.value(known);
    return _seasonEpisodeMaxFuture ??= _fetchSeasonEpisodeMax();
  }

  Future<int?> _fetchSeasonEpisodeMax() async {
    final season = _seasonNumber ?? 1;
    final tmdbId = await _episodesTmdbId();
    if (tmdbId <= 0) return null;
    try {
      final data = await TmdbService.getTVSeason(tmdbId, season);
      var max = 0;
      for (final raw in (data?['episodes'] as List?) ?? const []) {
        if (raw is! Map) continue;
        final number = raw['episode_number'];
        if (number is int) {
          if (number > max) max = number;
          final epName = (raw['name'] as String?)?.trim();
          if (epName != null && epName.isNotEmpty) {
            _seasonEpisodeTitles[number] = epName;
          }
        }
      }
      if (max == 0) return null;
      _seasonEpisodeMax = max;
      if (mounted) setState(() {});
      return max;
    } finally {
      if (_seasonEpisodeMax == null) _seasonEpisodeMaxFuture = null;
    }
  }

  bool get _canGoPrevious =>
      widget.onPlayPrevious != null ||
      (!widget.downloadPlayback && _isSeriesPlayback && _hasPreviousEpisode);

  bool get _canGoNext =>
      widget.onPlayNext != null ||
      (!widget.downloadPlayback && _isSeriesPlayback && _hasNextEpisode);

  /// Prev/next controls: a season context, or the caller's own playlist.
  bool get _showEpisodeNav =>
      !widget.isTrailer && (_canGoPrevious || _canGoNext);

  // ── Episodes side panel ─────────────────────────────────────────────────

  /// Opens the side panel, fetching this season's episode list once.
  void _openEpisodesPanel() {
    if (!mounted || !_canBrowseEpisodes || _swappingSource) return;
    HapticFeedback.selectionClick();
    _hideTimer?.cancel();
    setState(() => _showEpisodesPanel = true);
    // Anything from a previous open is stale now.
    _episodeProbeSeq++;
    _loadSeasonEpisodes().then((episodes) {
      if (!mounted || !_showEpisodesPanel) return;
      if (episodes.isNotEmpty && !widget.downloadPlayback) _probeEpisodeCamFlags(_seasonNumber ?? 1);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _focusEpisodesPanel();
        final visible = _visibleEpisodes();
        if (visible != null) _scrollEpisodesToCurrent(visible);
      });
    });
  }

  void _closeEpisodesPanel() {
    if (!_showEpisodesPanel) return;
    // Invalidates any in-flight probe so it stops writing cards that are gone.
    _episodeProbeSeq++;
    setState(() => _showEpisodesPanel = false);
    _showControls();
  }

  void _focusEpisodesPanel() {
    if (!mounted || !_tvLayout || !_showEpisodesPanel) return;
    final current = _episodeNumber;
    final node = (current != null ? _episodeCardFocusNodes[current] : null) ??
        (_episodeCardFocusNodes.isEmpty
            ? _episodesCloseFocusNode
            : _episodeCardFocusNodes.values.first);
    node.requestFocus();
  }

  Future<List<EpisodeItem>> _loadSeasonEpisodes() {
    final season = _seasonNumber ?? 1;
    final cached = _seasonEpisodes;
    if (cached != null && _episodesSeason == season) {
      return Future.value(cached);
    }
    if (_episodesSeason != season) {
      // Season changed (in-place episode swap or first open): the cached list,
      // in-flight future, cam flags and card focus nodes all belong to the old
      // season's episode numbering.
      _episodesSeason = season;
      _seasonEpisodes = null;
      _seasonEpisodesFuture = null;
      _episodeCamFlags.clear();
      for (final node in _episodeCardFocusNodes.values) {
        node.dispose();
      }
      _episodeCardFocusNodes.clear();
    }
    return _seasonEpisodesFuture ??= _fetchSeasonEpisodes();
  }

  /// Episode card width: quarter of the screen, clamped to the panel's inner
  /// width (panel is quarter-screen + 48px clamped to 280–420, minus the
  /// list's 24px padding).
  double _episodeCardWidth() {
    final screenW = MediaQuery.sizeOf(context).width;
    final panelW = (screenW * 0.25 + 48).clamp(280.0, 420.0);
    return (screenW * 0.25).clamp(0.0, panelW - 24).toDouble();
  }

  /// Fixed item height for the episode ListView (16:9 card + 10px gap).
  double get _episodeItemExtent => _episodeCardWidth() * 9 / 16 + 10;

  /// Completed local episodes belonging to the current downloaded series.
  /// Match by series name first (download IDs can differ between providers),
  /// then fall back to the catalogue ID when the stored series name is absent.
  List<DownloadItem> _offlineEpisodesForSeason(int season) {
    final delivery = context.read<MediaDeliveryService>();
    String normalize(String value) =>
        value.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
    final targetName = normalize(widget.movie.title);
    final ids = {widget.movie.id, '${widget.movie.tmdbId}'};
    final matches = delivery.downloads.where((item) {
      if (!item.isComplete ||
          item.season != season ||
          item.episode == null ||
          !delivery.hasReadableOfflineFile(item)) {
        return false;
      }
      final storedName = normalize(item.seriesName ?? '');
      return storedName.isNotEmpty
          ? storedName == targetName
          : ids.contains(item.movieId);
    }).toList()
      ..sort((a, b) => (a.episode ?? 0).compareTo(b.episode ?? 0));
    return matches;
  }

  /// Offline lists are already sourced from completed local downloads; never
  /// hide them based on connectivity state or a separate online catalogue.
  List<EpisodeItem>? _visibleEpisodes() => _seasonEpisodes;

  void _scrollEpisodesToCurrent(List<EpisodeItem> episodes) {
    final current = _episodeNumber;
    if (current == null) return;
    final index = episodes.indexWhere((e) => e.episodeNumber == current);
    if (index < 0) return;
    final controller = _episodesScrollController;
    if (!controller.hasClients) return;
    final target = index * _episodeItemExtent;
    controller.animateTo(
      target.clamp(0.0, controller.position.maxScrollExtent).toDouble(),
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOut,
    );
  }

  /// TMDB id for episode metadata. Stream movies can arrive without one
  /// (Trakt/BingeAPI entries), so fall back to a title search restricted to
  /// TV results.
  Future<int> _episodesTmdbId() async {
    final id = widget.movie.tmdbId;
    if (id > 0) return id;
    try {
      final results = await TmdbService.searchMulti(widget.movie.title);
      for (final raw in results) {
        if (raw is! Map || raw['media_type'] != 'tv') continue;
        final candidate = (raw['id'] as num?)?.toInt() ?? 0;
        if (candidate > 0) return candidate;
      }
    } catch (_) {}
    return 0;
  }

  Future<List<EpisodeItem>> _fetchSeasonEpisodes() async {
    // Offline playback must never ask TMDB for an episode list: downloaded
    // files are the source of truth and remain available without a network.
    final season = _seasonNumber ?? 1;
    if (widget.downloadPlayback) {
      final localEpisodes = _offlineEpisodesForSeason(season).map((item) {
        final number = item.episode!;
        return EpisodeItem(
          id: int.tryParse(item.movieId) ?? 0,
          episodeNumber: number,
          seasonNumber: item.season ?? season,
          name: (item.episodeTitle ?? '').trim().isNotEmpty
              ? item.episodeTitle!.trim()
              : 'Episode $number',
          overview: '',
          stillUrl: item.imageUrl,
          duration: item.duration,
          rating: 0,
          airDate: '',
        );
      }).toList(growable: false);
      final result = List<EpisodeItem>.unmodifiable(localEpisodes);
      if (mounted) setState(() => _seasonEpisodes = result);
      return result;
    }
    // Streams can arrive as a plain Movie with isTV=true and no season on the
    // widget — the panel header already defaults to Season 1.
    final tmdbId = await _episodesTmdbId();
    final episodes = <EpisodeItem>[];
    if (tmdbId > 0) {
      try {
        final data = await TmdbService.getTVSeason(tmdbId, season);
        for (final raw in (data?['episodes'] as List?) ?? const []) {
          if (raw is! Map) continue;
          final ep = EpisodeItem.fromTmdb(raw.cast<String, dynamic>());
          if (ep.episodeNumber > 0) episodes.add(ep);
        }
        episodes.sort((a, b) => a.episodeNumber.compareTo(b.episodeNumber));
      } catch (_) {
        // Fall through with an empty list so the spinner stops instead of
        // spinning forever on a failed TMDB call.
      }
    }
    final result = List<EpisodeItem>.unmodifiable(episodes);
    // Always publish the result — even an empty one — so the panel body stops
    // showing the loading spinner. Previously early-return paths (missing season,
    // invalid tmdb id, network error) left _seasonEpisodes null and the UI
    // got stuck on the spinner.
    if (mounted) setState(() => _seasonEpisodes = result);
    return result;
  }

  /// Resolves each episode's source, one at a time, so the panel can badge the
  /// camera recordings before the viewer commits to one. The resolver caches
  /// its answers, so a later tap on a card is instant.
  Future<void> _probeEpisodeCamFlags(int season) async {
    final episodes = _seasonEpisodes;
    if (widget.downloadPlayback || episodes == null || episodes.isEmpty) return;
    final movie = widget.movie;
    final delivery = context.read<MediaDeliveryService>();
    final seq = _episodeProbeSeq;
    for (final ep in episodes) {
      if (!mounted || seq != _episodeProbeSeq || !_showEpisodesPanel) return;
      final number = ep.episodeNumber;
      if (number == _episodeNumber) {
        if (_activeIsCameraCopy && _episodeCamFlags[number] != true) {
          setState(() => _episodeCamFlags[number] = true);
        }
        continue;
      }
      if (_episodeCamFlags.containsKey(number)) continue;
      try {
        final source = await delivery.resolveStream(
          movie,
          season: season,
          episode: number,
        );
        if (!mounted || seq != _episodeProbeSeq) return;
        setState(() => _episodeCamFlags[number] = source.isCameraCopy);
      } catch (_) {
        // Leave the card unflagged when the episode can't be resolved.
      }
    }
  }

  void _selectEpisodeFromPanel(EpisodeItem ep) {
    final season = _seasonNumber ?? ep.seasonNumber;
    final isCurrent =
        ep.episodeNumber == _episodeNumber && season == _seasonNumber;
    _closeEpisodesPanel();
    if (isCurrent) return;
    if (widget.downloadPlayback) {
      widget.onSelectDownloadedEpisode?.call(ep);
      return;
    }
    unawaited(_playEpisodeInPlace(season, ep.episodeNumber));
  }

  /// Navigates to the previous episode, mirroring [_playNextEpisode].
  void _playPreviousEpisode() {
    if (!mounted || _swappingSource) return;
    _nextEpisodeTimer?.cancel();
    if (widget.downloadPlayback || widget.isLive) {
      _controller?.pause();
      _wantsPlayback = false;
      widget.onPlayPrevious?.call();
      return;
    }
    if (!_hasPreviousEpisode) return;
    final currentSeason = _seasonNumber ?? 1;
    final previousEpisode = (_episodeNumber ?? 1) - 1;
    unawaited(_playEpisodeInPlace(currentSeason, previousEpisode));
  }

  Future<void> _playEpisodeInPlace(int season, int episode) async {
    setState(() => _swappingSource = true);
    try {
      final source = await context.read<MediaDeliveryService>().resolveStream(
            widget.movie,
            season: season,
            episode: episode,
          );
      if (!mounted) return;
      await _swapToSource(source, season: season, episode: episode);
    } catch (e) {
      if (!mounted) return;
      diagnostics.DiagnosticService.instance.error(
        'VideoPlayer',
        'Could not load S$season E$episode: $e',
      );
      _showQualityNote('Could not load S$season E$episode');
    } finally {
      if (mounted) setState(() => _swappingSource = false);
    }
  }

  void _onDoubleTapDown(TapDownDetails details, double screenWidth) {
    if (!_theme.enableDoubleTapSkip) return;
    _cancelDebouncedToggle();
    final side = details.globalPosition.dx < screenWidth / 2
        ? _RippleSide.left
        : _RippleSide.right;
    _skip(side == _RippleSide.left ? -_theme.skipStep : _theme.skipStep);
    HapticFeedback.mediumImpact();
    setState(() {
      _rippleSide = side;
      _rippleId++;
    });
    Future.delayed(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _rippleSide = null);
    });
  }

  void _onLongPressStart() {
    if (!_theme.enableLongPressBoost) return;
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    _hideTimer?.cancel();
    _lastNonBoostSpeed = _speed;
    setState(() => _boostActive = true);
    c.setPlaybackSpeed(_theme.longPressBoostSpeed);
    HapticFeedback.mediumImpact();
  }

  void _onLongPressEnd() {
    if (!_boostActive) return;
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    c.setPlaybackSpeed(_lastNonBoostSpeed ?? _speed);
    setState(() => _boostActive = false);
    _showControls();
  }

  void _onFrameTimings(List<FrameTiming> timings) {
    if (!mounted) return;
    for (final timing in timings) {
      _uiFrameCount++;
      final buildMs = timing.buildDuration.inMilliseconds;
      final rasterMs = timing.rasterDuration.inMilliseconds;
      if (buildMs >= 32 || rasterMs >= 32) {
        _slowUiFrameCount++;
        if (buildMs > _maxUiBuildFrameMs) _maxUiBuildFrameMs = buildMs;
        if (rasterMs > _maxUiRasterFrameMs) _maxUiRasterFrameMs = rasterMs;
      }
    }

    final now = DateTime.now();
    if (now.difference(_lastUiFrameSummaryAt) >= const Duration(seconds: 30)) {
      _logUiFrameSummary();
      _lastUiFrameSummaryAt = now;
    }
  }

  void _logUiFrameSummary() {
    if (_uiFrameCount == 0) return;
    diagnostics.DiagnosticService.instance.info(
      'VideoPlayer',
      'UI frame summary (session=$_sessionId): frames=$_uiFrameCount, '
          'slowFrames=$_slowUiFrameCount (>=32ms), '
          'maxBuild=${_maxUiBuildFrameMs}ms, maxRaster=${_maxUiRasterFrameMs}ms',
    );
    _uiFrameCount = 0;
    _slowUiFrameCount = 0;
    _maxUiBuildFrameMs = 0;
    _maxUiRasterFrameMs = 0;
  }

  @override
  void dispose() {
    if (VideoPlayerScreen._activePlaybackInstances > 0) {
      VideoPlayerScreen._activePlaybackInstances--;
    }
    WidgetsBinding.instance.removeTimingsCallback(_onFrameTimings);
    _logUiFrameSummary();
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      WidgetsBinding.instance.removeObserver(this);
      PlatformMediaChannel.stopListening();
      _delivery?.setAutoPip(enable: false);
    }
    _hideTimer?.cancel();
    _scrobbleTimer?.cancel();
    _tapDebounceTimer?.cancel();
    _nextEpisodeTimer?.cancel();
    _gestureHudTimer?.cancel();
    _qualitySampleTimer?.cancel();
    _stallWatchdogTimer?.cancel();
    _connectivitySubscription?.cancel();
    _playerFocusNode.dispose();
    _playFocusNode.dispose();
    _errorRetryFocusNode.dispose();
    _nextUpFocusNode.dispose();
    _skipIntroFocusNode.dispose();
    _episodesCloseFocusNode.dispose();
    _episodesListFocusScope.dispose();
    _episodesScrollController.dispose();
    for (final node in _episodeCardFocusNodes.values) {
      node.dispose();
    }
    _episodeCardFocusNodes.clear();
    // Stop any in-flight camera-copy probe from writing into a dead state.
    _episodeProbeSeq++;
    _subtitleSheetVersion.dispose();
    _subtitleSheetInitialFocusNode.dispose();
    _brightnessNotifier.dispose();
    _gestureHudNotifier.dispose();
    _playbackProgressNotifier.dispose();
    _playingNotifier.dispose();
    _bufferingNotifier.dispose();
    _displaySubtitleNotifier.dispose();
    _skipIntroVisibilityNotifier.dispose();
    _nextEpisodeVisibilityNotifier.dispose();
    _nextEpisodeCountdownNotifier.dispose();
    try {
      ScreenBrightness.instance.resetApplicationScreenBrightness();
    } catch (_) {}
    if (!_keepScreenAwake) {
      try {
        WakelockPlus.disable();
      } catch (_) {}
    }
    _persistProgress(_controller, forceTrakt: true, refreshAfterTrakt: true);
    _controller?.removeListener(_onTick);
    _controller?.dispose();
    _controller = null;
    _deviceVolumeSubscription?.cancel();
    if (_deviceVolumeMode && _volumeOnEnter != null) {
      DeviceVolume.write(_volumeOnEnter!);
      DeviceVolume.configure(showSystemUI: true);
    }
    StreamProxyService.instance.stop(sessionId: _sessionId);
    // Offline playlists replace this route with another player; resetting the
    // orientation here would flash portrait between two full-screen players.
    // Leaving the player entirely goes through _exitPlayer/PopScope, which
    // always restores portrait.
    if (!widget.downloadPlayback) {
      SystemChrome.setPreferredOrientations(
        _tvLayout
            ? [
                DeviceOrientation.landscapeLeft,
                DeviceOrientation.landscapeRight,
              ]
            : [
                DeviceOrientation.portraitUp,
              ],
      );
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TvScrollBoundaryScope(
        enabled: false,
        child: PopScope(
        // Back on a remote arrives as a platform pop, not a key event, so the
        // player has to keep the route alive while any GUI is on screen — the
        // panel, a HUD, or the chrome — and peel it instead of leaving.
        canPop: !_hasDismissibleOverlay,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) {
            // Back closed the top-most overlay (panel, HUD, or controls); the
            // next Back, with nothing left to peel, is allowed to leave.
            _dismissTopOverlay();
            return;
          }
          _persistProgress(_controller,
              forceTrakt: true, refreshAfterTrakt: true);
          _controller?.pause();
          _delivery?.setAutoPip(enable: false);
          if (!_tvLayout) {
            SystemChrome.setPreferredOrientations([
              DeviceOrientation.portraitUp,
            ]);
          }
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          body: LayoutBuilder(builder: (context, constraints) {
            final screenWidth = constraints.maxWidth;
            final screenHeight = constraints.maxHeight;
            return Focus(
              focusNode: _playerFocusNode,
              autofocus: _tvLayout,
              onKeyEvent: _onPlayerKey,
              // The player's chrome has no focus ring — it grows on focus and
              // darkens its surface instead, so the cue is visible from the
              // couch without drawing an outline over the artwork.
              child: TvFocusRingScope(
                showRing: false,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _buildVideoSurface(),
                    // Software brightness dimmer overlay for uniform cross-platform dimming
                    if (!_inPip)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: ValueListenableBuilder<double>(
                            valueListenable: _brightnessNotifier,
                            builder: (_, brightness, __) => Container(
                              color: Colors.black.withValues(
                                alpha: (1.0 - brightness).clamp(0.0, 0.85),
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (_rippleSide != null)
                      _SkipRipple(
                        key: ValueKey('ripple-$_rippleId'),
                        side: _rippleSide!,
                        seconds: _theme.skipStep.inSeconds,
                        accent: _theme.accent,
                      ),
                    if (_boostActive) _buildBoostIndicator(),
                    if (_error != null) _buildError(),
                    if (_error == null)
                      Positioned.fill(
                        child: GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onTap: _theme.enableDoubleTapSkip
                              ? _toggleControls
                              : _debouncedToggleControls,
                          onDoubleTapDown: _theme.enableDoubleTapSkip
                              ? (d) => _onDoubleTapDown(d, screenWidth)
                              : null,
                          onLongPressStart: _theme.enableLongPressBoost
                              ? (_) => _onLongPressStart()
                              : null,
                          onLongPressEnd: _theme.enableLongPressBoost
                              ? (_) => _onLongPressEnd()
                              : null,
                          onLongPressCancel: _theme.enableLongPressBoost
                              ? _onLongPressEnd
                              : null,
                          onVerticalDragStart: _tvLayout
                              ? null
                              : (d) => _onVerticalDragStart(
                                  d, screenWidth, screenHeight),
                          onVerticalDragUpdate: _tvLayout
                              ? null
                              : (d) => _onVerticalDragUpdate(d, screenHeight),
                          onVerticalDragEnd:
                              _tvLayout ? null : _onVerticalDragEnd,
                          onVerticalDragCancel: _tvLayout
                              ? null
                              : () => _onVerticalDragEnd(DragEndDetails()),
                        ),
                      ),
                    if (_error == null) _buildGestureHud(),
                    if (_error == null)
                      ValueListenableBuilder<bool>(
                        valueListenable: _bufferingNotifier,
                        builder: (_, isBuffering, __) {
                          if (_isSwitchingStream ||
                              _swappingSource ||
                              !isBuffering) {
                            return const SizedBox.shrink();
                          }
                          return _buildBufferingIndicator();
                        },
                      ),
                    if (_error == null && !_inPip) _buildControlsOverlay(),
                    if (_error == null && !_inPip && _subtitlesOn)
                      _buildSubtitleOverlay(),
                    if (_error == null && !_inPip && _canBrowseEpisodes)
                      _buildEpisodesPanel(),
                  ],
                ),
              ),
            );
          }),
        )));
  }

  Widget _buildBufferingIndicator() {
    return const Positioned.fill(
      child: IgnorePointer(
        child: Center(
          child: CineSpinner(
            size: 42,
            strokeWidth: 3.2,
            color: Colors.white,
          ),
        ),
      ),
    );
  }

  Widget _buildVideoSurface() {
    final c = _controller;
    if (c == null || !c.value.isInitialized) {
      return Stack(
        fit: StackFit.expand,
        children: [
          if (widget.movie.backdropUrl.isNotEmpty ||
              widget.movie.imageUrl.isNotEmpty)
            Positioned.fill(
              // Reuse the loading screen's image cache entry so the hand-off
              // doesn't trigger a second full-size download + decode.
              child: CachedNetworkImage(
                imageUrl: widget.movie.backdropUrl.isNotEmpty
                    ? widget.movie.backdropUrl
                    : widget.movie.imageUrl,
                fit: BoxFit.cover,
                memCacheWidth: 1280,
                maxWidthDiskCache: 1280,
                errorWidget: (_, __, ___) => Container(color: Colors.black),
              ),
            ),
          Positioned.fill(
            child: Container(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.black.withValues(alpha: 0.25),
                    Colors.black.withValues(alpha: 0.55),
                  ],
                ),
              ),
            ),
          ),
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CineSpinner(
                  size: 44,
                  strokeWidth: 3.4,
                  color: AppColors.secondary,
                ),
                const SizedBox(height: 14),
                Text(
                  'Loading video…',
                  textAlign: TextAlign.center,
                  style: AppTheme.cardTitle.copyWith(
                    color: Colors.white.withValues(alpha: 0.85),
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    letterSpacing: 0.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }
    final size = c.value.size;
    if (size.width <= 0 || size.height <= 0) {
      return Container(
        color: Colors.black,
        alignment: Alignment.center,
        child: const SizedBox.shrink(),
      );
    }
    final videoWidget = SizedBox(
      width: size.width,
      height: size.height,
      child: VideoPlayer(c),
    );
    return Container(
      color: Colors.black,
      alignment: Alignment.center,
      child: _applyFitMode(videoWidget, size),
    );
  }

  Widget _applyFitMode(Widget videoWidget, Size videoSize) {
    switch (_fitMode) {
      case PlayerFitMode.contain:
        return SizedBox.expand(
          child: FittedBox(
            fit: BoxFit.contain,
            child: videoWidget,
          ),
        );
      case PlayerFitMode.cover:
        return SizedBox.expand(
          child: FittedBox(
            fit: BoxFit.cover,
            child: videoWidget,
          ),
        );
      case PlayerFitMode.zoom:
        return ClipRect(
          child: SizedBox.expand(
            child: Transform.scale(
              scale: 1.2,
              child: FittedBox(
                fit: BoxFit.contain,
                clipBehavior: Clip.hardEdge,
                child: videoWidget,
              ),
            ),
          ),
        );
      case PlayerFitMode.zoom150:
        return ClipRect(
          child: SizedBox.expand(
            child: Transform.scale(
              scale: 1.5,
              child: FittedBox(
                fit: BoxFit.contain,
                clipBehavior: Clip.hardEdge,
                child: videoWidget,
              ),
            ),
          ),
        );
      case PlayerFitMode.zoom200:
        return ClipRect(
          child: SizedBox.expand(
            child: Transform.scale(
              scale: 2.0,
              child: FittedBox(
                fit: BoxFit.contain,
                clipBehavior: Clip.hardEdge,
                child: videoWidget,
              ),
            ),
          ),
        );
      case PlayerFitMode.customZoom:
        return ClipRect(
          child: SizedBox.expand(
            child: Transform.scale(
              scale: _customZoomScale,
              child: FittedBox(
                fit: BoxFit.contain,
                clipBehavior: Clip.hardEdge,
                child: videoWidget,
              ),
            ),
          ),
        );
      case PlayerFitMode.stretch16x9:
        return SizedBox.expand(
          child: FittedBox(
            fit: BoxFit.fill,
            child: SizedBox(
              width: videoSize.width,
              height: videoSize.width * 9 / 16,
              child: videoWidget,
            ),
          ),
        );
      case PlayerFitMode.stretch4x3:
        return SizedBox.expand(
          child: FittedBox(
            fit: BoxFit.fill,
            child: SizedBox(
              width: videoSize.width,
              height: videoSize.width * 3 / 4,
              child: videoWidget,
            ),
          ),
        );
      case PlayerFitMode.fitWidth:
        return SizedBox.expand(
          child: FittedBox(
            fit: BoxFit.fitWidth,
            child: videoWidget,
          ),
        );
      case PlayerFitMode.fitHeight:
        return SizedBox.expand(
          child: FittedBox(
            fit: BoxFit.fitHeight,
            child: videoWidget,
          ),
        );
      case PlayerFitMode.original:
        return SizedBox.expand(
          child: Align(
            alignment: Alignment.center,
            child: SizedBox.fromSize(
              size: videoSize,
              child: videoWidget,
            ),
          ),
        );
    }
  }

  Widget _buildBoostIndicator() {
    return Positioned(
      top: 90,
      left: 0,
      right: 0,
      child: IgnorePointer(
        child: Center(
          child: TweenAnimationBuilder<double>(
            tween: Tween(begin: 0.6, end: 1),
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            builder: (_, v, __) => Opacity(
              opacity: v,
              child: Transform.scale(
                scale: v,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                  decoration: BoxDecoration(
                    color: _theme.accent.withValues(alpha: 0.9),
                    borderRadius: BorderRadius.circular(999),
                    boxShadow: [
                      BoxShadow(
                        color: _theme.accent.withValues(alpha: 0.5),
                        blurRadius: 20,
                      ),
                    ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.fast_forward_rounded,
                          color: Colors.white, size: 18),
                      const SizedBox(width: 8),
                      Text(
                        '${_theme.longPressBoostSpeed.toStringAsFixed(1)}x speed',
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w700,
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildGestureHud() {
    return Positioned.fill(
      child: IgnorePointer(
        child: ValueListenableBuilder<
            ({bool visible, _GestureKind kind, double value})>(
          valueListenable: _gestureHudNotifier,
          builder: (_, hud, __) {
            if (!hud.visible) return const SizedBox.shrink();

            final isBrightness = hud.kind == _GestureKind.brightness;
            final val = hud.value.clamp(0.0, 1.0);
            final pct = (val * 100).round();
            final IconData icon;
            if (isBrightness) {
              icon = val > 0.65
                  ? Icons.brightness_7_rounded
                  : (val > 0.3
                      ? Icons.brightness_6_rounded
                      : Icons.brightness_4_rounded);
            } else {
              icon = _muted || val == 0
                  ? Icons.volume_off_rounded
                  : (val < 0.5
                      ? Icons.volume_down_rounded
                      : Icons.volume_up_rounded);
            }

            return Align(
              alignment:
                  isBrightness ? Alignment.centerLeft : Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Container(
                  width: 48,
                  padding:
                      const EdgeInsets.symmetric(vertical: 14, horizontal: 8),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.42),
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.12),
                      width: 1.0,
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, color: Colors.white70, size: 20),
                      const SizedBox(height: 10),
                      SizedBox(
                        height: 90,
                        width: 5,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(3),
                          child: RotatedBox(
                            quarterTurns: 3,
                            child: LinearProgressIndicator(
                              value: val,
                              backgroundColor: Colors.white24,
                              valueColor:
                                  AlwaysStoppedAnimation<Color>(_theme.accent),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        '$pct%',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// Render captions as a dedicated top-level player layer, after the
  /// controls and gesture layers. This keeps the TV caption surface above the
  /// video texture and prevents control-stack animations from clipping it.
  Widget _buildSubtitleOverlay() {
    final controlsVisible = _controlsVisible ||
        !(_controller?.value.isInitialized ?? false);
    return Positioned(
      left: 24,
      right: 24,
      bottom: controlsVisible ? 96 : 32,
      child: ValueListenableBuilder<String>(
        valueListenable: _displaySubtitleNotifier,
        builder: (_, text, __) {
          if (text.isEmpty) return const SizedBox.shrink();
          return IgnorePointer(
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  // Restore the original black caption surface, but keep it
                  // strongly transparent so the video remains visible.
                  color: Colors.black.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  text,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: _subtitleFontSize,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildControlsOverlay() {
    final c = _controller;
    final isReady = c != null && c.value.isInitialized;

    final visible = _controlsVisible || !isReady;
    final dur = _theme.controlsAnimDuration;
    final curve = _theme.controlsAnimCurve;

    return KeyedSubtree(
      key: _controlsKey,
      child: Stack(
        fit: StackFit.expand,
        children: [
          IgnorePointer(
            child: AnimatedOpacity(
              opacity: visible ? 1 : 0,
              duration: dur,
              curve: curve,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      _theme.controlsBackground.withValues(alpha: 0.85),
                      Colors.transparent,
                      Colors.transparent,
                      _theme.controlsBackground,
                    ],
                    stops: const [0.0, 0.25, 0.65, 1.0],
                  ),
                ),
              ),
            ),
          ),
          SafeArea(
            bottom: false,
            child: Align(
              alignment: Alignment.topCenter,
              child: AnimatedOpacity(
                // Phones keep the title bar ghosted so a tap target stays
                // visible; on a TV a half-lit bar is just UI that never went
                // away, so it fades out completely.
                opacity: visible
                    ? 1.0
                    : (context.read<SettingsService>().fadePlayerTitleBar
                        ? 0.0
                        : 0.45),
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOut,
                // Fully transparent on TV, so it must not stay tappable or
                // focusable while the chrome is away.
                child: ExcludeFocusTraversal(
                  excluding: _tvLayout && !visible,
                  child: IgnorePointer(
                    ignoring: _tvLayout && !visible,
                    child: _buildTopBar(),
                  ),
                ),
              ),
            ),
          ),
          if (isReady) ...[
            Center(
              child: AnimatedScale(
                scale: visible ? 1 : 0.82,
                duration: dur,
                curve: curve,
                child: AnimatedOpacity(
                  opacity: visible ? 1 : 0,
                  duration: dur,
                  curve: curve,
                  child: ExcludeFocusTraversal(
                    excluding: !visible,
                    child: IgnorePointer(
                      ignoring: !visible,
                      child: _buildCenterControls(),
                    ),
                  ),
                ),
              ),
            ),
            SafeArea(
              top: false,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: AnimatedSlide(
                  offset: visible ? Offset.zero : const Offset(0, 1),
                  duration: dur,
                  curve: curve,
                  child: AnimatedOpacity(
                    opacity: visible ? 1 : 0,
                    duration: dur,
                    curve: curve,
                    child: ExcludeFocusTraversal(
                      excluding: !visible,
                      child: IgnorePointer(
                        ignoring: !visible,
                        child: _buildBottomBar(),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
          // ── Skip Intro button ─────────────────────────────────────────────
          ValueListenableBuilder<bool>(
            valueListenable: _skipIntroVisibilityNotifier,
            builder: (_, showSkipIntro, __) {
              if (!showSkipIntro) return const SizedBox.shrink();
              return Positioned(
                bottom: visible ? 120 : 32,
                right: 24,
                child: AnimatedOpacity(
                  opacity: 1.0,
                  duration: const Duration(milliseconds: 250),
                  // Stays in traversal (unlike the rest of the chrome) so a
                  // remote can reach it even with the controls folded away, and
                  // so [_setSkipIntroVisible] can hand it the ring.
                  child: TvButton(
                    focusNode: _skipIntroFocusNode,
                    semanticLabel: 'Skip Intro',
                    borderRadius: 999,
                    scale: 1.2,
                    focusOverlayColor: Colors.black.withValues(alpha: 0.30),
                    onSelect: _skipIntro,
                    child: OutlinedButton.icon(
                      onPressed: _skipIntro,
                      icon: const Icon(Icons.fast_forward_rounded, size: 16),
                      label: const Text('Skip Intro'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        backgroundColor: Colors.black.withValues(alpha: 0.6),
                        side: BorderSide(
                            color: Colors.white.withValues(alpha: 0.6)),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(999)),
                        textStyle: const TextStyle(
                            fontWeight: FontWeight.w600, fontSize: 13),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),

          // ── Auto-next Episode overlay ──────────────────────────────────────
          ValueListenableBuilder<bool>(
            valueListenable: _nextEpisodeVisibilityNotifier,
            builder: (_, showNextEpisode, __) {
              if (!showNextEpisode) return const SizedBox.shrink();
              return Positioned(
                bottom: visible ? 112 : 24,
                right: 20,
                child: ValueListenableBuilder<int>(
                  valueListenable: _nextEpisodeCountdownNotifier,
                  builder: (_, countdownSeconds, __) => NextEpisodeHud(
                    season: _seasonNumber ?? 1,
                    episode: (_episodeNumber ?? 1) + 1,
                    episodeTitle:
                        _seasonEpisodeTitles[(_episodeNumber ?? 1) + 1],
                    countdownSeconds: countdownSeconds,
                    maxCountdownSeconds: _kNextEpisodeCountdownSeconds,
                    accentColor: _theme.accent,
                    playFocusNode: _nextUpFocusNode,
                    onDismiss: () {
                      _nextEpisodeDismissed = true;
                      _nextEpisodeTimer?.cancel();
                      _setNextEpisodeVisible(false);
                    },
                    onPlayNow: () {
                      _nextEpisodeTimer?.cancel();
                      _setNextEpisodeVisible(false);
                      _playNextEpisode();
                    },
                  ),
                ),
              );
            },
          ),
          if (_isSwitchingStream)
            Container(
              color: Colors.black.withValues(alpha: 0.55),
              alignment: Alignment.center,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CineSpinner(
                    size: 44,
                    strokeWidth: 3.4,
                    color: AppColors.secondary,
                  ),
                  const SizedBox(height: 18),
                  Text(
                    'Switching to next server…',
                    style: AppTheme.cardTitle
                        .copyWith(color: Colors.white, fontSize: 16),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Connecting to alternative stream provider',
                    style: AppTheme.metadata.copyWith(color: Colors.white70),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildTopBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
      child: Row(
        children: [
          _CircleIconButton(
            icon: Icons.arrow_back_ios_new_rounded,
            size: _theme.iconSize - 6,
            color: _theme.iconColor,
            semanticLabel: 'Back',
            onTap: _exitPlayer,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  widget.movie.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTheme.cardTitle.copyWith(color: Colors.white),
                ),
                if (_episodeTitle != null) ...[
                  const SizedBox(height: 1),
                  Text(
                    _episodeTitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTheme.metadata.copyWith(
                      color: Colors.white.withValues(alpha: 0.85),
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
                const SizedBox(height: 2),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        [
                          if (_isSeriesPlayback)
                            'S$_seasonNumber  •  E$_episodeNumber',
                          if (widget.movie.year > 0) '${widget.movie.year}',
                          if (widget.movie.genreString.isNotEmpty)
                            widget.movie.genreString,
                        ].join('  •  '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTheme.metadata.copyWith(
                          color: Colors.white.withValues(alpha: 0.7),
                          fontSize: 11,
                        ),
                      ),
                    ),
                    if (_activeIsCameraCopy) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.orange.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: Colors.orangeAccent.withValues(alpha: 0.6),
                            width: 0.8,
                          ),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.videocam_off_rounded,
                              size: 11,
                              color: Colors.orangeAccent,
                            ),
                            SizedBox(width: 4),
                            Text(
                              'CAM COPY',
                              style: TextStyle(
                                color: Colors.orangeAccent,
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (_resolvedCdn != null) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: AppColors.secondary.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: AppColors.secondary.withValues(alpha: 0.45),
                            width: 0.8,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.cloud_done_rounded,
                              size: 11,
                              color: AppColors.secondary,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              _resolvedCdn!,
                              style: const TextStyle(
                                color: AppColors.secondary,
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 0.2,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
          if (_theme.showRotationLockButton)
            _CircleIconButton(
              icon: _rotationLocked
                  ? Icons.screen_lock_rotation_rounded
                  : Icons.screen_rotation_rounded,
              size: _theme.iconSize - 6,
              color: _rotationLocked ? _theme.accent : _theme.iconColor,
              semanticLabel:
                  _rotationLocked ? 'Unlock rotation' : 'Lock rotation',
              onTap: _toggleRotationLock,
            ),
          if (_theme.showCastButton)
            _CircleIconButton(
              icon: Icons.cast_rounded,
              size: _theme.iconSize - 6,
              color: _theme.iconColor,
              semanticLabel: 'Cast',
              onTap: _showCastSheet,
            ),
          if (_theme.showMoreButton)
            _CircleIconButton(
              icon: Icons.more_vert_rounded,
              size: _theme.iconSize - 6,
              color: _theme.iconColor,
              semanticLabel: 'More options',
              onTap: _showMoreMenu,
            ),
        ],
      ),
    );
  }

  Widget _buildCenterControls() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (_theme.showSkipButtons)
          _CircleIconButton(
            icon: Icons.replay_10_rounded,
            size: _theme.iconSize + 4,
            color: _theme.iconColor,
            semanticLabel: 'Rewind',
            onTap: () => _skip(-_theme.skipStep),
          ),
        const SizedBox(width: 28),
        ValueListenableBuilder<bool>(
          valueListenable: _playingNotifier,
          builder: (_, playing, __) => TvFocusable(
            focusNode: _playFocusNode,
            onSelect: _togglePlay,
            semanticLabel: playing ? 'Pause' : 'Play',
            scale: 1.25,
            borderRadius: 36,
            focusOverlayColor: Colors.black.withValues(alpha: 0.25),
            child: GestureDetector(
              onTap: _togglePlay,
              child: Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.45),
                  shape: BoxShape.circle,
                ),
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 180),
                  transitionBuilder: (child, anim) =>
                      ScaleTransition(scale: anim, child: child),
                  child: Icon(
                    playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    key: ValueKey(playing),
                    color: Colors.white,
                    size: 42,
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 28),
        if (_theme.showSkipButtons)
          _CircleIconButton(
            icon: Icons.forward_10_rounded,
            size: _theme.iconSize + 4,
            color: _theme.iconColor,
            semanticLabel: 'Fast forward',
            onTap: () => _skip(_theme.skipStep),
          ),
      ],
    );
  }

  Widget _buildBottomBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ValueListenableBuilder<_PlaybackProgress>(
            valueListenable: _playbackProgressNotifier,
            builder: (_, progress, __) {
              final position = _isScrubbing
                  ? Duration(seconds: _dragPositionSeconds.round())
                  : progress.position;
              return _SeekBar(
                position: position,
                duration: progress.duration,
                buffered: progress.buffered,
                theme: _theme,
                onScrubStart: () {
                  _isScrubbing = true;
                  _dragPositionSeconds = position.inSeconds.toDouble();
                  _hideTimer?.cancel();
                },
                onScrubUpdate: (seconds) {
                  setState(() => _dragPositionSeconds = seconds);
                },
                onScrubEnd: (seconds) {
                  _isScrubbing = false;
                  _seekTo(Duration(seconds: seconds.round()));
                },
                onTogglePlay: _togglePlay,
              );
            },
          ),
          const SizedBox(height: 6),
          LayoutBuilder(builder: (context, constraints) {
            final w = constraints.maxWidth;
            final compact = w < 420;
            final tiny = w < 340;

            final time = Flexible(
              child: ValueListenableBuilder<_PlaybackProgress>(
                valueListenable: _playbackProgressNotifier,
                builder: (_, progress, __) {
                  final position = _isScrubbing
                      ? Duration(seconds: _dragPositionSeconds.round())
                      : progress.position;
                  return Text(
                    '${_fmt(position)} / ${_fmt(progress.duration)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _timeStyle,
                  );
                },
              ),
            );

            final episodeNav = <Widget>[
              if (_showEpisodeNav && !tiny) ...[
                if (_canGoPrevious) ...[
                  _CircleIconButton(
                    icon: Icons.skip_previous_rounded,
                    size: _theme.iconSize - 2,
                    color: _theme.iconColor,
                    semanticLabel: _isSeriesPlayback
                        ? 'Previous episode'
                        : widget.isLive
                            ? 'Previous channel'
                            : 'Previous title',
                    onTap: _playPreviousEpisode,
                  ),
                  const SizedBox(width: 4),
                ],
                if (_canGoNext)
                  _CircleIconButton(
                    icon: Icons.skip_next_rounded,
                    size: _theme.iconSize - 2,
                    color: _theme.iconColor,
                    semanticLabel:
                        _isSeriesPlayback
                            ? 'Next episode'
                            : widget.isLive
                                ? 'Next channel'
                                : 'Next title',
                    onTap: _playNextEpisode,
                  ),
                const SizedBox(width: 6),
              ],
            ];

            final utilities = <Widget>[
              // Deliberately not gated on `tiny`: the picker is the only way
              // back to the rest of a season, so it stays on the bar at every
              // width (the Wrap below folds it onto its own line when narrow).
              if (_canBrowseEpisodes) ...[
                _CircleIconButton(
                  icon: Icons.format_list_bulleted_rounded,
                  size: _theme.iconSize - 6,
                  color: _showEpisodesPanel ? _theme.accent : _theme.iconColor,
                  semanticLabel: 'Episodes',
                  onTap: _openEpisodesPanel,
                ),
                const SizedBox(width: 6),
              ],
              if (_theme.showSubtitleButton && !tiny)
                _CircleIconButton(
                  icon: _subtitlesOn
                      ? Icons.closed_caption_rounded
                      : Icons.closed_caption_off_rounded,
                  size: _theme.iconSize - 6,
                  color: _subtitlesOn ? _theme.accent : _theme.iconColor,
                  semanticLabel: _subtitlesOn
                      ? 'Subtitles on; long press for languages'
                      : 'Subtitles off; long press for languages',
                  onTap: _toggleSubtitles,
                  onLongPress: _showSubtitleSheet,
                ),
              if (_theme.showFitButton && !compact) ...[
                const SizedBox(width: 6),
                _CircleIconButton(
                  icon: _fitModeIcon,
                  size: _theme.iconSize - 6,
                  color: _theme.iconColor,
                  semanticLabel: 'Aspect ratio',
                  onTap: _toggleFit,
                ),
              ],
              if (_theme.showVolumeButton) ...[
                const SizedBox(width: 6),
                _CircleIconButton(
                  icon: _muted || _volume == 0
                      ? Icons.volume_off_rounded
                      : _volume < 0.5
                          ? Icons.volume_down_rounded
                          : Icons.volume_up_rounded,
                  size: _theme.iconSize - 4,
                  color: _theme.iconColor,
                  semanticLabel: _muted || _volume == 0 ? 'Unmute' : 'Mute',
                  onTap: _toggleMute,
                ),
              ],
              if (!tiny) ...[
                const SizedBox(width: 8),
                _PillButton(
                  label: _qualityPillLabel,
                  color: _theme.iconColor,
                  onTap: _pickQuality,
                ),
              ],
              if (_canPickAudio && !compact) ...[
                const SizedBox(width: 8),
                _PillButton(
                  label: _audioPillLabel,
                  color: _theme.iconColor,
                  onTap: _pickAudio,
                ),
              ],
              if (_theme.showSpeedButton && !tiny) ...[
                const SizedBox(width: 8),
                _PillButton(
                  label:
                      '${_speed.toStringAsFixed(_speed.truncateToDouble() == _speed ? 1 : 2)}x',
                  color: _theme.iconColor,
                  onTap: _pickSpeed,
                ),
              ],
            ];

            final fullscreen = <Widget>[
              if (_theme.showFullscreenButton) ...[
                const SizedBox(width: 8),
                _CircleIconButton(
                  icon: _isFullscreen
                      ? Icons.fullscreen_exit_rounded
                      : Icons.fullscreen_rounded,
                  size: _theme.iconSize,
                  color: _theme.iconColor,
                  semanticLabel:
                      _isFullscreen ? 'Exit full screen' : 'Full screen',
                  onTap: _toggleFullscreen,
                ),
              ],
            ];

            // The full strip needs ~660px with every control out; past that it
            // is one row. Below it the utilities move to their own wrapped line
            // so a phone width never overflows — a plain Row cannot shrink
            // fixed-size circles, and the ring/labels are what matters.
            if (w >= 720) {
              return Row(
                children: [
                  time,
                  const Spacer(),
                  ...episodeNav,
                  ...utilities,
                  ...fullscreen,
                ],
              );
            }
            // Narrow: the timer gets its own line and every control sits in the
            // wrapped cluster below it, with prev/next at its trailing edge —
            // beside the clock they read as a stray glyph, not a transport.
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(children: [time]),
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    runSpacing: 6,
                    children: [...utilities, ...episodeNav, ...fullscreen],
                  ),
                ),
              ],
            );
          }),
        ],
      ),
    );
  }

  // ── Episodes side panel ─────────────────────────────────────────────────

  /// A right-docked panel of episode cards, opened from the bottom bar.
  /// Always mounted (translated off-screen + transparent when closed) so the
  /// slide/fade runs in both directions; IgnorePointer keeps it inert shut.
  Widget _buildEpisodesPanel() {
    final season = _seasonNumber ?? 1;
    final open = _showEpisodesPanel;
    return Positioned.fill(
      child: IgnorePointer(
        ignoring: !open,
        child: ExcludeSemantics(
          excluding: !open,
          child: AnimatedSlide(
            offset: open ? Offset.zero : const Offset(1.0, 0),
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
            child: AnimatedOpacity(
              opacity: open ? 1.0 : 0.0,
              duration: const Duration(milliseconds: 220),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  // Sized to the episode cards: quarter-screen card width plus
                  // the list padding and a little breathing room.
                  final panelWidth =
                      (constraints.maxWidth * 0.25 + 48).clamp(280.0, 420.0);
                  return Stack(
                    children: [
                      // Tap-anywhere-else to dismiss.
                      Positioned.fill(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: _closeEpisodesPanel,
                          child: ColoredBox(
                              color: Colors.black.withValues(alpha: 0.5)),
                        ),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: Material(
                          type: MaterialType.transparency,
                          child: SizedBox(
                            width: panelWidth,
                            height: double.infinity,
                            child: SafeArea(
                              left: false,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  _buildEpisodesPanelHeader(season),
                                  Divider(
                                    height: 1,
                                    thickness: 1,
                                    color: Colors.white.withValues(alpha: 0.08),
                                  ),
                                  Expanded(
                                    child: FocusScope(
                      node: _episodesListFocusScope,
                      child: _buildEpisodesPanelBody(_visibleEpisodes()),
                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildEpisodesPanelHeader(int season) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Episodes',
                  style: AppTheme.cardTitle.copyWith(color: Colors.white),
                ),
                const SizedBox(height: 2),
                Text(
                  'Season $season',
                  style: AppTheme.metadata.copyWith(
                    color: Colors.white.withValues(alpha: 0.6),
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          TvButton(
            focusNode: _episodesCloseFocusNode,
            semanticLabel: 'Close episodes',
            borderRadius: 18,
            scale: 1.3,
            focusOverlayColor: Colors.black.withValues(alpha: 0.30),
            onSelect: _closeEpisodesPanel,
            child: IconButton(
              icon: const Icon(Icons.close_rounded,
                  color: Colors.white, size: 20),
              onPressed: _closeEpisodesPanel,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEpisodesPanelBody(List<EpisodeItem>? episodes) {
    if (episodes == null) {
      return const Center(
        child:
            CineSpinner(size: 32, strokeWidth: 3, color: AppColors.secondary),
      );
    }
    if (episodes.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            widget.downloadPlayback && _isOffline
                ? 'No downloaded episodes for this season.'
                : 'No episodes found for this season.',
            textAlign: TextAlign.center,
            style: AppTheme.metadata.copyWith(color: Colors.white70),
          ),
        ),
      );
    }
    final hasCam = _episodeCamFlags.values.any((v) => v);
    return Column(
      children: [
        Expanded(
          child: ListView.builder(
            controller: _episodesScrollController,
            itemExtent: _episodeItemExtent,
            padding: const EdgeInsets.all(12),
            itemCount: episodes.length,
            itemBuilder: (context, i) {
              final cardW = _episodeCardWidth();
              return Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: SizedBox(
                    width: cardW,
                    height: cardW * 9 / 16,
                    child: _buildEpisodeCard(episodes[i]),
                  ),
                ),
              );
            },
          ),
        ),
        if (hasCam)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
            child: Row(
              children: [
                const Icon(Icons.videocam_off_rounded,
                    size: 13, color: Colors.orangeAccent),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'CAM = camera recording · picture and audio may be poor',
                    style: AppTheme.metadata.copyWith(
                      fontSize: 10.5,
                      color: Colors.white.withValues(alpha: 0.6),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  KeyEventResult _handleEpisodeCardKey(
    EpisodeItem episode,
    FocusNode currentNode,
    KeyEvent event,
  ) {
    final episodes = _visibleEpisodes();
    final currentIndex =
        episodes?.indexWhere((item) => item.episodeNumber == episode.episodeNumber) ?? -1;
    if (episodes == null) return KeyEventResult.ignored;

    return TvVerticalFocusTraversal.handle(
      currentNode: currentNode,
      event: event,
      itemIndex: currentIndex,
      itemCount: episodes.length,
      onTopBoundary: _episodesCloseFocusNode.requestFocus,
      // Always reveal the destination episode before moving focus. A
      // previously built card can still have a live FocusNode while it sits
      // outside the viewport; requesting it directly moves the ring but leaves
      // the episode list visually parked, especially when navigating upward.
      onMove: (nextIndex) {
        unawaited(_focusEpisodeAtIndex(episodes, nextIndex));
      },
    );
  }

  Future<void> _focusEpisodeAtIndex(
    List<EpisodeItem> episodes,
    int index,
  ) async {
    if (!_showEpisodesPanel ||
        !_episodesScrollController.hasClients ||
        index < 0 ||
        index >= episodes.length) {
      return;
    }
    final position = _episodesScrollController.position;
    final targetOffset = (index * _episodeItemExtent)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    await _episodesScrollController.animateTo(
      targetOffset,
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOutCubic,
    );
    if (!mounted || !_showEpisodesPanel || index >= episodes.length) return;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_showEpisodesPanel) return;
      _episodeCardFocusNodes[episodes[index].episodeNumber]?.requestFocus();
    });
  }

  Widget _buildEpisodeCard(EpisodeItem ep) {
    final isCurrent = ep.episodeNumber == _episodeNumber;
    final isCam = _episodeCamFlags[ep.episodeNumber] == true;
    final node = _episodeCardFocusNodes.putIfAbsent(
      ep.episodeNumber,
      () => FocusNode(debugLabel: 'CinePlayerEpisode${ep.episodeNumber}'),
    );
    final title =
        ep.name.trim().isEmpty ? 'Episode ${ep.episodeNumber}' : ep.name.trim();
    return TvFocusable(
      focusNode: node,
      borderRadius: 12,
      scale: 1.1,
      focusOverlayColor: Colors.black.withValues(alpha: 0.20),
      semanticLabel: 'Episode ${ep.episodeNumber}'
          '${isCam ? ', camera recording' : ''}: $title',
      onSelect: () => _selectEpisodeFromPanel(ep),
      onKeyEvent: (focusNode, event) =>
          _handleEpisodeCardKey(ep, focusNode, event),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _selectEpisodeFromPanel(ep),
        child: Container(
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: AppColors.surfaceContainer,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: isCurrent
                  ? AppColors.secondary
                  : Colors.white.withValues(alpha: 0.08),
              width: isCurrent ? 2 : 1,
            ),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (ep.stillUrl.isNotEmpty)
                CachedNetworkImage(
                  imageUrl: ep.stillUrl,
                  fit: BoxFit.cover,
                  placeholder: (_, __) =>
                      const ColoredBox(color: AppColors.surfaceContainer),
                  errorWidget: (_, __, ___) => _episodeStillFallback(ep),
                )
              else
                _episodeStillFallback(ep),
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.transparent, Colors.black87],
                    stops: [0.42, 1.0],
                  ),
                ),
              ),
              if (isCam)
                Positioned(
                  top: 6,
                  left: 6,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: Colors.orangeAccent.withValues(alpha: 0.7),
                        width: 0.8,
                      ),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.videocam_off_rounded,
                            size: 10, color: Colors.orangeAccent),
                        SizedBox(width: 3),
                        Text(
                          'CAM',
                          style: TextStyle(
                            color: Colors.orangeAccent,
                            fontSize: 9,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              if (isCurrent)
                Positioned(
                  top: 6,
                  right: 6,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                    decoration: BoxDecoration(
                      color: AppColors.secondary,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: const Text(
                      'NOW',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 9,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              Positioned(
                left: 8,
                right: 8,
                bottom: 6,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'E${ep.episodeNumber}',
                      style: const TextStyle(
                        color: AppColors.secondary,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        height: 1.2,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _episodeStillFallback(EpisodeItem ep) {
    return Container(
      color: AppColors.surfaceContainer,
      alignment: Alignment.center,
      child: Text(
        'E${ep.episodeNumber}',
        style: TextStyle(
          color: Colors.white.withValues(alpha: 0.25),
          fontSize: 34,
          fontWeight: FontWeight.w800,
        ),
      ),
    );
  }

  static const _timeStyle = TextStyle(
    color: Colors.white,
    fontSize: 12,
    fontFeatures: [FontFeature.tabularFigures()],
    fontWeight: FontWeight.w500,
  );

  static String _fmt(Duration d) {
    if (d.inMilliseconds < 0) return '0:00';
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  void _retryPlayback() {
    _initRetryCount = 0;
    final old = _controller;
    final oldPosition = old != null && old.value.isInitialized
        ? old.value.position
        : Duration.zero;
    _controllerReplacementInProgress = true;
    _controllerInitRequestId++;
    _recordControllerReplacement('user retry', oldPosition);
    _bufferingDiagnosticStartedAt = null;
    _controller?.removeListener(_onTick);
    _controller?.dispose();
    _controller = null;
    StreamProxyService.instance.stop();
    setState(() => _error = null);
    _initController();
    // The Retry button that owned the ring is gone with the error card; put the
    // ring back on the player chrome instead of leaving the remote dead.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _restorePlayerFocus();
    });
  }

  Widget _buildError() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.5),
                  blurRadius: 28,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(20),
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                child: Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF0E1118).withValues(alpha: 0.86),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: AppColors.error.withValues(alpha: 0.22),
                    ),
                  ),
                  padding: const EdgeInsets.fromLTRB(28, 30, 28, 24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 64,
                        height: 64,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: AppColors.error.withValues(alpha: 0.12),
                          border: Border.all(
                            color: AppColors.error.withValues(alpha: 0.3),
                          ),
                        ),
                        child: const Icon(
                          Icons.error_outline_rounded,
                          color: AppColors.error,
                          size: 32,
                        ),
                      ),
                      const SizedBox(height: 18),
                      Text(
                        'Playback failed',
                        style: AppTheme.sectionTitle.copyWith(fontSize: 20),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _error ?? 'Unknown error',
                        style: AppTheme.metadata.copyWith(
                          color: AppColors.onSurfaceVariant,
                          fontSize: 13,
                          height: 1.45,
                        ),
                        textAlign: TextAlign.center,
                        maxLines: 4,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 26),
                      Wrap(
                        spacing: 12,
                        runSpacing: 12,
                        alignment: WrapAlignment.center,
                        children: [
                          TvFocusable(
                            onSelect: () => Navigator.of(context).pop(),
                            borderRadius: 999,
                            scale: 1.12,
                            focusOverlayColor:
                                Colors.black.withValues(alpha: 0.28),
                            child: TextButton.icon(
                              onPressed: () => Navigator.of(context).pop(),
                              icon: const Icon(Icons.arrow_back_rounded,
                                  size: 18),
                              label: const Text('Back'),
                              style: TextButton.styleFrom(
                                foregroundColor: AppColors.onSurfaceVariant,
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 20, vertical: 12),
                              ),
                            ),
                          ),
                          TvFocusable(
                            focusNode: _errorRetryFocusNode,
                            autofocus: true,
                            onSelect: _retryPlayback,
                            borderRadius: 999,
                            scale: 1.12,
                            focusOverlayColor:
                                Colors.black.withValues(alpha: 0.28),
                            child: FilledButton.icon(
                              onPressed: _retryPlayback,
                              icon: const Icon(Icons.refresh_rounded, size: 18),
                              label: const Text('Retry'),
                              style: FilledButton.styleFrom(
                                backgroundColor: AppColors.primary,
                                foregroundColor: AppColors.onPrimary,
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 24, vertical: 12),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(999)),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      TvFocusable(
                        onSelect: () {
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => const DiagnosticsScreen(),
                            ),
                          );
                        },
                        borderRadius: 8,
                        scale: 1.08,
                        child: TextButton.icon(
                          onPressed: () {
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => const DiagnosticsScreen(),
                              ),
                            );
                          },
                          icon: const Icon(Icons.bug_report_rounded,
                              size: 15, color: AppColors.onSurfaceMuted),
                          label: const Text(
                            'View diagnostic logs',
                            style: TextStyle(
                              color: AppColors.onSurfaceMuted,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ─── Double-tap skip ripple ─────────────────────────────────────────────────

enum PlayerFitMode {
  contain,
  cover,
  zoom,
  stretch16x9,
  stretch4x3,
  fitWidth,
  fitHeight,
  original,
  zoom150,
  zoom200,
  customZoom,
}

class _QualityOption {
  final VideoQuality? quality;
  final bool isOffline;
  final DownloadItem? downloadItem;
  final int? resolutionHeight;

  const _QualityOption.quality(this.quality)
      : isOffline = false,
        downloadItem = null,
        resolutionHeight = null;

  const _QualityOption.resolution(this.resolutionHeight)
      : isOffline = false,
        downloadItem = null,
        quality = null;

  const _QualityOption.offline(this.downloadItem)
      : isOffline = true,
        quality = null,
        resolutionHeight = null;
}

enum _RippleSide { left, right }

enum _GestureKind { brightness, volume }

class _SkipRipple extends StatefulWidget {
  final _RippleSide side;
  final int seconds;
  final Color accent;

  const _SkipRipple({
    super.key,
    required this.side,
    required this.seconds,
    required this.accent,
  });

  @override
  State<_SkipRipple> createState() => _SkipRippleState();
}

class _SkipRippleState extends State<_SkipRipple>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 650),
  )..forward();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLeft = widget.side == _RippleSide.left;
    return IgnorePointer(
      child: Align(
        alignment: isLeft ? Alignment.centerLeft : Alignment.centerRight,
        child: AnimatedBuilder(
          animation: _c,
          builder: (_, __) {
            final t = Curves.easeOut.transform(_c.value);
            final opacity = (1 - _c.value).clamp(0.0, 1.0);
            return Container(
              width: 140 + t * 40,
              height: double.infinity,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: isLeft ? Alignment.centerLeft : Alignment.centerRight,
                  end: isLeft ? Alignment.centerRight : Alignment.centerLeft,
                  colors: [
                    widget.accent.withValues(alpha: 0.35 * opacity),
                    Colors.transparent,
                  ],
                ),
              ),
              child: Center(
                child: Opacity(
                  opacity: opacity,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        isLeft
                            ? Icons.fast_rewind_rounded
                            : Icons.fast_forward_rounded,
                        color: Colors.white,
                        size: 40,
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '${widget.seconds}s',
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w700,
                          fontSize: 14,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

// ─── Custom seek bar with buffered range ────────────────────────────────────

class _SeekBar extends StatefulWidget {
  final Duration position;
  final Duration duration;
  final Duration buffered;
  final CinePlayerTheme theme;
  final VoidCallback onScrubStart;
  final ValueChanged<double> onScrubUpdate;
  final ValueChanged<double> onScrubEnd;
  final VoidCallback onTogglePlay;

  const _SeekBar({
    required this.position,
    required this.duration,
    required this.buffered,
    required this.theme,
    required this.onScrubStart,
    required this.onScrubUpdate,
    required this.onScrubEnd,
    required this.onTogglePlay,
  });

  @override
  State<_SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<_SeekBar> {
  bool _dragging = false;
  double _dragFraction = 0;
  bool _keyboardScrubbing = false;
  double _keyboardSeekSeconds = 0;
  int _keyboardRepeatCount = 0;

  double get _progressFraction {
    final total = widget.duration.inMilliseconds;
    if (total <= 0) return 0;
    final pos = _dragging
        ? (_dragFraction * total).round()
        : _keyboardScrubbing
            ? (_keyboardSeekSeconds * 1000).round()
            : widget.position.inMilliseconds;
    return (pos / total).clamp(0.0, 1.0);
  }

  double get _bufferFraction {
    final total = widget.duration.inMilliseconds;
    if (total <= 0) return 0;
    return (widget.buffered.inMilliseconds / total).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final width = constraints.maxWidth;
      return TvFocusable(
        semanticLabel: 'Seek',
        scale: 1.08,
        borderRadius: 8,
        focusOverlayColor: Colors.black.withValues(alpha: 0.22),
        onSelect: widget.onTogglePlay,
        // Arrows are otherwise global DirectionalFocusIntent shortcuts; the
        // focused node sees the key first, so the bar can scrub instead of
        // handing the remote's left/right to focus traversal.
        onKeyEvent: (node, event) {
          final isLeft = event.logicalKey == LogicalKeyboardKey.arrowLeft;
          final isRight = event.logicalKey == LogicalKeyboardKey.arrowRight;
          if (!isLeft && !isRight) return KeyEventResult.ignored;
          final direction = isLeft ? -1 : 1;
          if (event is KeyUpEvent) {
            if (_keyboardScrubbing) {
              final target = _keyboardSeekSeconds;
              setState(() => _keyboardScrubbing = false);
              widget.onScrubEnd(target);
            }
            return KeyEventResult.handled;
          }
          if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
            return KeyEventResult.handled;
          }
          final totalSeconds = widget.duration.inMilliseconds / 1000.0;
          if (totalSeconds <= 0) return KeyEventResult.handled;
          if (!_keyboardScrubbing) {
            _keyboardSeekSeconds = widget.position.inMilliseconds / 1000.0;
            _keyboardScrubbing = true;
            _keyboardRepeatCount = 0;
            widget.onScrubStart();
          }

          // A tap jumps by 10 seconds. Holding the remote accelerates through
          // the timeline so long movies do not require hundreds of repeats.
          // Repeat events ramp from fine control to larger jumps.
          final double step;
          if (event is KeyDownEvent) {
            _keyboardRepeatCount = 0;
            step = 10.0;
          } else {
            _keyboardRepeatCount++;
            step = _keyboardRepeatCount <= 2
                ? 5.0
                : _keyboardRepeatCount <= 5
                    ? 10.0
                    : _keyboardRepeatCount <= 10
                        ? 20.0
                        : 30.0;
          }
          final target = (_keyboardSeekSeconds + direction * step)
              .clamp(0.0, totalSeconds)
              .toDouble();
          setState(() => _keyboardSeekSeconds = target);
          widget.onScrubUpdate(target);
          return KeyEventResult.handled;
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragStart: (d) {
            setState(() {
              _dragging = true;
              _dragFraction = (d.localPosition.dx / width).clamp(0.0, 1.0);
            });
            widget.onScrubStart();
          },
          onHorizontalDragUpdate: (d) {
            setState(() {
              _dragFraction = (d.localPosition.dx / width).clamp(0.0, 1.0);
            });
            widget.onScrubUpdate(
              _dragFraction * widget.duration.inSeconds.toDouble(),
            );
          },
          onHorizontalDragEnd: (_) {
            widget.onScrubEnd(
                _dragFraction * widget.duration.inSeconds.toDouble());
            setState(() => _dragging = false);
          },
          onTapDown: (d) {
            final f = (d.localPosition.dx / width).clamp(0.0, 1.0);
            widget.onScrubStart();
            widget.onScrubEnd(f * widget.duration.inSeconds.toDouble());
          },
          child: SizedBox(
            height: 28,
            child: Center(
              child: Stack(
                alignment: Alignment.centerLeft,
                children: [
                  Container(
                    height: widget.theme.seekBarHeight,
                    decoration: BoxDecoration(
                      color: widget.theme.trackColor,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                  FractionallySizedBox(
                    widthFactor: _bufferFraction,
                    child: Container(
                      height: widget.theme.seekBarHeight,
                      decoration: BoxDecoration(
                        color: widget.theme.bufferedColor,
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  ),
                  TweenAnimationBuilder<double>(
                    tween: Tween<double>(end: _progressFraction),
                    duration: _keyboardScrubbing
                        ? const Duration(milliseconds: 90)
                        : Duration.zero,
                    builder: (context, fraction, child) => FractionallySizedBox(
                      widthFactor: fraction,
                      child: Container(
                        height: widget.theme.seekBarHeight + (_dragging ? 2 : 0),
                        decoration: BoxDecoration(
                          color: widget.theme.accent,
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                    ),
                  ),
                  AnimatedPositioned(
                    duration: _keyboardScrubbing
                        ? const Duration(milliseconds: 90)
                        : Duration.zero,
                    curve: Curves.easeOutCubic,
                    left: (width * _progressFraction) -
                        widget.theme.seekBarThumb / 2,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 120),
                      width: widget.theme.seekBarThumb * (_dragging ? 1.4 : 1),
                      height: widget.theme.seekBarThumb * (_dragging ? 1.4 : 1),
                      decoration: BoxDecoration(
                        color: widget.theme.accent,
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: widget.theme.accent.withValues(alpha: 0.5),
                            blurRadius: 8,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    });
  }
}

// ─── Small UI helpers ───────────────────────────────────────────────────────

class _CircleIconButton extends StatelessWidget {
  final IconData icon;
  final double size;
  final Color color;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final String? semanticLabel;

  const _CircleIconButton({
    required this.icon,
    required this.size,
    required this.color,
    required this.onTap,
    this.onLongPress,
    this.semanticLabel,
  });

  @override
  Widget build(BuildContext context) {
    return TvFocusable(
      onSelect: onTap,
      semanticLabel: semanticLabel,
      // No focus ring in the player: the circle grows by a third and its
      // surface darkens — unmistakable from the couch without an outline.
      scale: 1.4,
      borderRadius: (size + 16) / 2,
      focusOverlayColor: Colors.black.withValues(alpha: 0.30),
      child: GestureDetector(
        onTap: onTap,
        onLongPress: onLongPress,
        behavior: HitTestBehavior.opaque,
        child: Container(
          width: size + 16,
          height: size + 16,
          margin: const EdgeInsets.symmetric(horizontal: 2),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.08),
            shape: BoxShape.circle,
          ),
          child: Icon(icon, color: color, size: size),
        ),
      ),
    );
  }
}

class _PillButton extends StatelessWidget {
  final String label;
  final Color color;
  final VoidCallback onTap;

  const _PillButton({
    required this.label,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return TvFocusable(
      onSelect: onTap,
      semanticLabel: label,
      // Same approach as _CircleIconButton: grow + darken, no ring.
      scale: 1.3,
      borderRadius: 999,
      focusOverlayColor: Colors.black.withValues(alpha: 0.30),
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: Colors.white.withValues(alpha: 0.18)),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact glassmorphic HUD shown near the end of an episode with a countdown,
/// concise episode label, primary Play CTA, and dismiss icon button.
class NextEpisodeHud extends StatelessWidget {
  final int season;
  final int episode;
  final String? episodeTitle;
  final int countdownSeconds;
  final int maxCountdownSeconds;
  final Color accentColor;
  final VoidCallback onPlayNow;
  final VoidCallback onDismiss;

  /// Focus node for the primary "Play" CTA so the player can drive the ring
  /// onto the HUD when it appears on a 10-foot screen.
  final FocusNode? playFocusNode;

  const NextEpisodeHud({
    super.key,
    required this.season,
    required this.episode,
    this.episodeTitle,
    required this.countdownSeconds,
    this.maxCountdownSeconds = 8,
    this.accentColor = AppColors.secondary,
    required this.onPlayNow,
    required this.onDismiss,
    this.playFocusNode,
  });

  @override
  Widget build(BuildContext context) {
    final progress = maxCountdownSeconds > 0
        ? (countdownSeconds / maxCountdownSeconds).clamp(0.0, 1.0)
        : 0.0;
    final cleanTitle = episodeTitle?.trim() ?? '';
    final headline = cleanTitle.isNotEmpty
        ? 'S$season E$episode · $cleanTitle'
        : 'Season $season · Episode $episode';

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 304),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.45),
              blurRadius: 18,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xFF0E1118).withValues(alpha: 0.78),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.14),
                ),
              ),
              child: IntrinsicWidth(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      width: 6,
                                      height: 6,
                                      decoration: BoxDecoration(
                                        color: accentColor,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 5),
                                    Flexible(
                                      child: Text(
                                        'UP NEXT · ${countdownSeconds}s',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: Colors.white
                                              .withValues(alpha: 0.7),
                                          fontSize: 10,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: 0.6,
                                          fontFeatures: const [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  headline,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    height: 1.2,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 10),
                          TvFocusable(
                            semanticLabel: 'Play next episode now',
                            borderRadius: 10,
                            scale: 1.15,
                            focusOverlayColor:
                                Colors.black.withValues(alpha: 0.25),
                            focusNode: playFocusNode,
                            onSelect: onPlayNow,
                            child: GestureDetector(
                              onTap: onPlayNow,
                              behavior: HitTestBehavior.opaque,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: accentColor,
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: const Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.play_arrow_rounded,
                                      color: Colors.white,
                                      size: 15,
                                    ),
                                    SizedBox(width: 2),
                                    Text(
                                      'Play',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          TvFocusable(
                            semanticLabel: 'Dismiss next episode',
                            borderRadius: 999,
                            scale: 1.3,
                            focusOverlayColor:
                                Colors.black.withValues(alpha: 0.30),
                            onSelect: onDismiss,
                            child: GestureDetector(
                              onTap: onDismiss,
                              behavior: HitTestBehavior.opaque,
                              child: Container(
                                width: 26,
                                height: 26,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.08),
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(
                                  Icons.close_rounded,
                                  size: 14,
                                  color: Colors.white.withValues(alpha: 0.72),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    SizedBox(
                      height: 2,
                      child: LinearProgressIndicator(
                        value: progress,
                        backgroundColor: Colors.white.withValues(alpha: 0.08),
                        valueColor: AlwaysStoppedAnimation<Color>(accentColor),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
