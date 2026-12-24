import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../core/models/movie.dart';
import '../../core/services/lan_playback_service.dart';
import '../../core/services/library_service.dart';
import '../../core/services/settings_service.dart';
import '../player/trailer_screen.dart';
import '../../core/services/media_delivery_service.dart';
import '../../core/services/camera_copy_status_service.dart';
import '../../core/services/media_orchestrator_service.dart';
import '../../shared/widgets/app_widgets.dart';
import '../../shared/widgets/cine_artwork.dart';
import '../../shared/widgets/tv_focus.dart';
import '../home/widgets/media_cards.dart';
import '../player/play_launcher.dart';

typedef _DownloadSelection = ({VideoQuality quality, bool exportMp4, bool deleteAfterExport});
typedef _DownloadQualityOption = ({VideoQuality quality, String label, String tag, IconData icon, int? bandwidth});

class MovieDetailScreen extends StatefulWidget {
  final Movie movie;
  const MovieDetailScreen({super.key, required this.movie});

  @override
  State<MovieDetailScreen> createState() => _MovieDetailScreenState();
}

class _MovieDetailScreenState extends State<MovieDetailScreen> {
  List<SeasonItem> _seasons = [];
  int _selectedSeasonNumber = 1;
  List<EpisodeItem> _episodes = [];
  bool _loadingSeasons = true;
  bool _loadingEpisodes = false;
  List<Movie> _moreLikeThis = [];

  static const double _backdropHeight = 340;
  static const double _barHeight = 60;
  static const double _titleStripHeight = 44;

  /// True once the backdrop has scrolled up behind the buttons, which is when
  /// the pinned title strip takes over from the hero artwork.
  bool _chromeCollapsed = false;

  @override
  void initState() {
    super.initState();
    if (widget.movie.isTV) {
      _loadSeasons();
    }
    _loadMoreLikeThis();
  }

  Future<void> _loadMoreLikeThis() async {
    final movie = widget.movie;
    if (movie.tmdbId <= 0) return;
    final orchestrator = context.read<MediaOrchestratorService>();
    try {
      final results = await Future.wait([
        orchestrator.fetchSimilar(movie.tmdbId, limit: 20, isTv: movie.isTV),
        orchestrator.fetchRecommendations(movie.tmdbId,
            limit: 20, isTv: movie.isTV),
      ]);
      final seen = <String>{movie.id};
      final out = <Movie>[];
      for (final m in [...results[0], ...results[1]]) {
        if (seen.add(m.id)) out.add(m);
      }
      if (!mounted) return;
      setState(() => _moreLikeThis = out.take(20).toList());
    } catch (_) {
      // Leave the section hidden on failure.
    }
  }

  Future<void> _loadSeasons() async {
    final orchestrator = context.read<MediaOrchestratorService>();
    final seasons = await orchestrator.fetchSeasons(widget.movie);
    if (!mounted) return;
    setState(() {
      _seasons = seasons;
      _loadingSeasons = false;
      if (seasons.isNotEmpty) {
        final initialSeason = widget.movie is TVShow
            ? (widget.movie as TVShow).season
            : seasons.first.seasonNumber;
        _selectedSeasonNumber =
            seasons.any((s) => s.seasonNumber == initialSeason)
                ? initialSeason
                : seasons.first.seasonNumber;
      }
    });
    if (seasons.isNotEmpty) {
      _loadEpisodes(_selectedSeasonNumber);
    }
  }

  Future<void> _loadEpisodes(int seasonNumber) async {
    setState(() {
      _selectedSeasonNumber = seasonNumber;
      _loadingEpisodes = true;
    });
    final orchestrator = context.read<MediaOrchestratorService>();
    final eps =
        await orchestrator.fetchSeasonEpisodes(widget.movie, seasonNumber);
    if (!mounted) return;
    setState(() {
      _episodes = eps;
      _loadingEpisodes = false;
    });
  }

  void _playEpisode(Movie movie, EpisodeItem ep) {
    final tvShow = TVShow(
      id: movie.id,
      tmdbId: movie.tmdbId,
      imdbId: movie.imdbId,
      title: movie.title,
      description: ep.overview.isNotEmpty ? ep.overview : movie.description,
      imageUrl: ep.stillUrl.isNotEmpty ? ep.stillUrl : movie.imageUrl,
      backdropUrl: ep.stillUrl.isNotEmpty ? ep.stillUrl : movie.backdropUrl,
      rating: ep.rating > 0 ? ep.rating : movie.rating,
      duration: ep.duration,
      genres: movie.genres,
      badges: movie.badges,
      year: movie.year,
      ageRating: movie.ageRating,
      isExclusive: movie.isExclusive,
      isTrending: movie.isTrending,
      season: ep.seasonNumber,
      episode: ep.episodeNumber,
      episodeTitle: ep.name,
    );
    context.read<LibraryService>().addToHistory(tvShow);
    launchPlayer(context, tvShow,
        season: ep.seasonNumber, episode: ep.episodeNumber);
  }

  /// Inspect the resolved source before offering download qualities.
  Future<_DownloadSelection?> _resolveDownloadOptions({
    required String title, required String subtitle, required Movie movie,
    int episodeCount = 1, int? season, int? episode, String? duration,
  }) async {
    final options = <_DownloadQualityOption>[];
    try {
      final source = await context.read<MediaDeliveryService>().resolveDownloadSource(
        movie,
        quality: VideoQuality.highest,
        season: season,
        episode: episode,
      );
      final master = source?.masterPlaylist;
      if (master != null && master.trim().isNotEmpty) {
        for (final raw in master.split(RegExp(r'\r?\n'))) {
          final line = raw.trim();
          if (!line.startsWith('#EXT-X-STREAM-INF:')) continue;
          final resolution = RegExp(r'RESOLUTION=\d+x(\d+)').firstMatch(line);
          final bandwidthMatch = RegExp(r'(?:AVERAGE-)?BANDWIDTH=(\d+)').firstMatch(line);
          final height = resolution == null ? 0 : int.tryParse(resolution.group(1)!) ?? 0;
          final bandwidth = bandwidthMatch == null ? null : int.tryParse(bandwidthMatch.group(1)!);
          if (height <= 0) continue;
          final quality = height >= 1800 ? VideoQuality.uhd4k : height >= 900 ? VideoQuality.fullHd1080 : height >= 600 ? VideoQuality.hd720 : VideoQuality.sd480;
          if (options.any((option) => option.quality == quality)) continue;
          options.add((quality: quality, label: '${height}p', tag: 'Available from this source',
            icon: height >= 1080 ? Icons.hd_rounded : Icons.video_settings_rounded, bandwidth: bandwidth));
        }
        options.sort((a, b) {
          final ah = int.tryParse(a.label.replaceAll('p', '')) ?? 0;
          final bh = int.tryParse(b.label.replaceAll('p', '')) ?? 0;
          return bh.compareTo(ah);
        });
      }
    } catch (_) {
      // Providers may not expose a master playlist until the download begins.
    }
    if (options.isEmpty) {
      options.add((quality: VideoQuality.highest, label: 'Highest available',
        tag: 'The provider does not expose selectable resolutions',
        icon: Icons.auto_awesome_rounded, bandwidth: null));
    } else {
      final highest = options.first;
      options.insert(0, (quality: VideoQuality.highest, label: 'Highest available (${highest.label})',
        tag: 'Use the highest rendition offered by this source',
        icon: Icons.auto_awesome_rounded, bandwidth: highest.bandwidth));
    }
    return _showQualityPickerDialog(context: context, title: title, subtitle: subtitle,
      options: options, durationSeconds: _durationSeconds(duration), episodeCount: episodeCount);
  }

  int? _durationSeconds(String? duration) {
    if (duration == null || duration.trim().isEmpty) return null;
    final value = duration.toLowerCase();
    final h = int.tryParse(RegExp(r'(\d+)\s*h').firstMatch(value)?.group(1) ?? '') ?? 0;
    final m = int.tryParse(RegExp(r'(\d+)\s*m').firstMatch(value)?.group(1) ?? '') ?? 0;
    final sec = int.tryParse(RegExp(r'(\d+)\s*s').firstMatch(value)?.group(1) ?? '') ?? 0;
    final total = h * 3600 + m * 60 + sec;
    return total > 0 ? total : null;
  }

  Future<_DownloadSelection?> _showQualityPickerDialog({
    required BuildContext context, required String title, required String subtitle,
    required List<_DownloadQualityOption> options, required int? durationSeconds,
    required int episodeCount,
  }) async {
    HapticFeedback.lightImpact();
    var exportAfterDownload = false;
    var deleteAfterExport = false;
    String formatBytes(int bytes) {
      if (bytes >= 1024 * 1024 * 1024) return '~${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
      if (bytes >= 1024 * 1024) return '~${(bytes / (1024 * 1024)).toStringAsFixed(0)} MB';
      return 'Size unavailable';
    }
    return showModalBottomSheet<_DownloadSelection>(
      context: context, backgroundColor: AppColors.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) => StatefulBuilder(builder: (ctx, setDialogState) => SafeArea(
        child: Padding(padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: AppTheme.sectionTitle.copyWith(fontSize: 18)),
              const SizedBox(height: 3),
              Text(subtitle, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: AppTheme.metadata.copyWith(color: AppColors.onSurfaceVariant)),
              const SizedBox(height: 16),
              const Text('Available source resolutions', style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              ...options.map((opt) {
                final bytes = opt.bandwidth != null && durationSeconds != null
                    ? (opt.bandwidth! * durationSeconds * episodeCount / 8).round() : null;
                return Padding(padding: const EdgeInsets.only(bottom: 8),
                  child: Material(color: AppColors.surfaceContainerHighest, borderRadius: BorderRadius.circular(14),
                    clipBehavior: Clip.antiAlias, child: InkWell(
                      onTap: () => Navigator.of(ctx).pop((quality: opt.quality, exportMp4: exportAfterDownload,
                        deleteAfterExport: exportAfterDownload && deleteAfterExport)),
                      child: Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        child: Row(children: [
                          Icon(opt.icon, color: AppColors.secondary, size: 24),
                          const SizedBox(width: 14),
                          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text(opt.label, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 14)),
                            Text(opt.tag, style: const TextStyle(color: Colors.white60, fontSize: 11)),
                          ])),
                          Text(bytes == null ? 'Size unavailable' : formatBytes(bytes),
                            style: const TextStyle(color: AppColors.secondary, fontSize: 12, fontWeight: FontWeight.w700)),
                        ]),
                      ),
                    ),
                  ),
                );
              }),
              const SizedBox(height: 4),
              const Text('Sizes are estimates from source bitrate and runtime. Actual size can differ; the final size is measured after download.',
                style: TextStyle(color: Colors.white54, fontSize: 11)),
              CheckboxListTile(contentPadding: EdgeInsets.zero, controlAffinity: ListTileControlAffinity.leading,
                value: exportAfterDownload, title: const Text('Download & Export MP4'),
                subtitle: const Text('Also save an MP4 in Downloads/Vyro when it finishes'),
                onChanged: (v) => setDialogState(() => exportAfterDownload = v ?? false)),
              if (exportAfterDownload)
                CheckboxListTile(contentPadding: EdgeInsets.zero, controlAffinity: ListTileControlAffinity.leading,
                  value: deleteAfterExport, title: const Text('Delete the in-app copy after successful export'),
                  subtitle: const Text('Frees storage, but you will no longer be able to watch it here'),
                  onChanged: (v) => setDialogState(() => deleteAfterExport = v ?? false)),
            ]),
          ),
        ),
      )),
    );
  }

  Future<void> _downloadCurrentSeason(MediaDeliveryService delivery) async {
    if (_episodes.isEmpty) return;
    HapticFeedback.selectionClick();
    final selection = await _resolveDownloadOptions(
      title: 'Download Season $_selectedSeasonNumber',
      subtitle: '${widget.movie.title} • ${_episodes.length} episodes',
      movie: widget.movie,
      episodeCount: _episodes.length,
      season: _selectedSeasonNumber,
      episode: _episodes.first.episodeNumber,
      duration: _episodes.first.duration,
    );
    if (selection == null || !mounted) return;

    final count = await delivery.downloadSeason(
      movie: widget.movie,
      seasonNumber: _selectedSeasonNumber,
      episodes: _episodes,
      quality: selection.quality,
      exportAfterDownload: selection.exportMp4,
      deleteAfterExport: selection.deleteAfterExport,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          count > 0
              ? 'Queued $count episodes for Season $_selectedSeasonNumber (${selection.quality.label})'
              : 'All episodes for Season $_selectedSeasonNumber are already in downloads',
          style: AppTheme.badge.copyWith(color: AppColors.white, fontSize: 13),
        ),
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.surfaceContainerHigh,
      ),
    );
  }

  Future<void> _downloadFullSeries(MediaDeliveryService delivery) async {
    HapticFeedback.selectionClick();
    final orchestrator = context.read<MediaOrchestratorService>();
    final scaffold = ScaffoldMessenger.of(context);
    scaffold.showSnackBar(
      SnackBar(
        content: Text(
          'Checking episodes for ${widget.movie.title}…',
          style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w500),
        ),
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.surfaceContainerHigh,
        duration: const Duration(seconds: 2),
      ),
    );

    // Resolve each season before estimating the series size. This avoids the
    // old fixed assumption of eight episodes per season.
    final seasonEpisodes = <int, List<EpisodeItem>>{};
    for (final season in _seasons) {
      var episodes = season.episodes;
      if (episodes.isEmpty) {
        episodes = await orchestrator.fetchSeasonEpisodes(widget.movie, season.seasonNumber);
      }
      seasonEpisodes[season.seasonNumber] = episodes;
    }
    if (!mounted) return;
    final totalEpisodes = seasonEpisodes.values.fold<int>(0, (total, episodes) => total + episodes.length);
    final firstSeason = _seasons.isEmpty ? 1 : _seasons.first.seasonNumber;
    final firstEpisode = seasonEpisodes[firstSeason]?.isNotEmpty == true
        ? seasonEpisodes[firstSeason]!.first
        : null;

    final selection = await _resolveDownloadOptions(
      title: 'Download Full Series',
      subtitle: '${widget.movie.title} • ${_seasons.length} seasons • $totalEpisodes episodes',
      movie: widget.movie,
      episodeCount: totalEpisodes > 0 ? totalEpisodes : 1,
      season: firstSeason,
      episode: firstEpisode?.episodeNumber ?? 1,
      duration: firstEpisode?.duration,
    );
    if (selection == null || !mounted) return;

    scaffold.showSnackBar(
      SnackBar(
        content: Text(
          'Starting full series download (${selection.quality.label})…',
          style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w500),
        ),
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.surfaceContainerHigh,
        duration: const Duration(seconds: 1),
      ),
    );

    final totalQueued = await delivery.downloadSeries(
      movie: widget.movie,
      seasons: _seasons,
      seasonEpisodes: seasonEpisodes,
      quality: selection.quality,
      exportAfterDownload: selection.exportMp4,
      deleteAfterExport: selection.deleteAfterExport,
    );

    if (!mounted) return;
    scaffold.showSnackBar(
      SnackBar(
        content: Text(
          totalQueued > 0
              ? 'Queued $totalQueued episodes from ${_seasons.length} seasons'
              : 'All episodes for this series are already in downloads',
          style: AppTheme.badge.copyWith(color: AppColors.white, fontSize: 13),
        ),
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.surfaceContainerHigh,
      ),
    );
  }

  void _showTvDownloadOptionsSheet(Movie movie, MediaDeliveryService delivery) {
    HapticFeedback.lightImpact();
    showModalBottomSheet(
      context: context,
      backgroundColor: AppColors.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        void downloadSeason() {
          Navigator.pop(ctx);
          _downloadCurrentSeason(delivery);
        }

        void downloadSeries() {
          Navigator.pop(ctx);
          _downloadFullSeries(delivery);
        }

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: 16),
                      decoration: BoxDecoration(
                        color: AppColors.outlineVariant,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  Text(
                    'Download Options',
                    style: AppTheme.sectionTitle.copyWith(fontSize: 18),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    movie.title,
                    style: AppTheme.metadata
                        .copyWith(color: AppColors.primaryLight),
                  ),
                  const SizedBox(height: 16),
                  TvButton(
                    autofocus: true,
                    onSelect: downloadSeason,
                    semanticLabel: 'Download season $_selectedSeasonNumber',
                    borderRadius: 12,
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: AppColors.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: const Icon(Icons.download_rounded,
                            color: AppColors.primaryLight),
                      ),
                      title: Text('Download Season $_selectedSeasonNumber',
                          style: AppTheme.badge.copyWith(fontSize: 15)),
                      subtitle: Text(
                        '${_episodes.length} episodes ready to download',
                        style: AppTheme.metadata
                            .copyWith(color: AppColors.onSurfaceVariant),
                      ),
                      onTap: downloadSeason,
                    ),
                  ),
                  const Divider(color: AppColors.outlineVariant, height: 20),
                  TvButton(
                    onSelect: downloadSeries,
                    semanticLabel: 'Download full series',
                    borderRadius: 12,
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: AppColors.secondary.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: const Icon(Icons.video_library_rounded,
                            color: AppColors.secondary),
                      ),
                      title: const Text('Download Full Series',
                          style: TextStyle(
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                              fontSize: 15)),
                      subtitle: Text(
                        'All ${_seasons.length} seasons for offline viewing',
                        style: AppTheme.metadata
                            .copyWith(color: AppColors.onSurfaceVariant),
                      ),
                      onTap: downloadSeries,
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final movie = widget.movie;
    final library = context.watch<LibraryService>();
    final isBookmarked = library.isInWatchlist(movie);
    final isFavorited = library.isFavorite(movie);
    final useTvLayout = context.select((SettingsService s) => s.useTvLayout);

    return Scaffold(
      backgroundColor: AppColors.background,
      body: NotificationListener<ScrollUpdateNotification>(
        // depth 0 is this page's own scroll view; the cast and episode rows
        // nested inside it report their own offsets.
        onNotification: (n) {
          if (n.depth != 0) return false;
          final collapsed = n.metrics.pixels >= _backdropHeight - _barHeight;
          if (collapsed != _chromeCollapsed) {
            setState(() => _chromeCollapsed = collapsed);
          }
          return false;
        },
        child: LayoutBuilder(
          builder: (context, constraints) {
            final tabletWidth = !useTvLayout && constraints.maxWidth >= 700;
            return Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: tabletWidth ? 1180 : double.infinity,
                ),
                child: CustomScrollView(
          // Directional focus can only move to children that are already
          // built, so TV layout keeps the rows further down alive.
          scrollCacheExtent: ScrollCacheExtent.pixels(
            context.select((SettingsService s) => s.useTvLayout) ? 2000 : 250,
          ),
          slivers: [
            if (useTvLayout)
              SliverToBoxAdapter(
                child: _buildTvHero(movie, isBookmarked, isFavorited, library),
              )
            else ...[
              _buildBackdrop(movie, isBookmarked, isFavorited, library),
              SliverPersistentHeader(
                pinned: true,
                delegate: _TitleStripDelegate(
                  title: movie.title,
                  height: _titleStripHeight,
                  visible: _chromeCollapsed,
                ),
              ),
              SliverToBoxAdapter(child: _buildDetails(movie)),
              SliverToBoxAdapter(child: _buildActions(movie, library)),
            ],
            if (movie.isTV) ..._buildSeasonsAndEpisodeSlivers(movie),
            SliverToBoxAdapter(child: _buildCast()),
            SliverToBoxAdapter(child: _buildMoreLikeThis()),
            const SliverToBoxAdapter(child: SizedBox(height: 100)),
                ],
              ),
            ),
          );
          },
        ),
      ),
    );
  }

  /// Full-width TV hero. Artwork fills the screen, while the summary and
  /// two-row action grid sit over its lower half. Content below the hero
  /// remains in the existing scrollable detail page.
  Widget _buildTvHero(
    Movie movie,
    bool isBookmarked,
    bool isFavorited,
    LibraryService library,
  ) {
    final size = MediaQuery.sizeOf(context);
    final compactTv = size.height < 600;
    final safePadding = MediaQuery.paddingOf(context);
    final horizontalPadding = size.width < 900 ? 28.0 : 64.0;

    return SizedBox(
      height: size.height,
      width: double.infinity,
      child: Stack(
        fit: StackFit.expand,
        children: [
          CineArtwork(
            imageUrl: movie.backdropUrl.isNotEmpty
                ? movie.backdropUrl
                : movie.imageUrl,
            fallbackUrl: movie.imageUrl,
            fit: BoxFit.cover,
            title: movie.title,
          ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Color(0x66000000),
                  Colors.transparent,
                  Color(0x18000000),
                  Color(0xF5000000),
                ],
                stops: [0.0, 0.28, 0.52, 1.0],
              ),
            ),
          ),
          Positioned(
            top: safePadding.top + 16,
            left: safePadding.left + 28,
            child: TvFocusable(
              onSelect: () => Navigator.of(context).pop(),
              semanticLabel: 'Back',
              borderRadius: 18,
              child: IconButton(
                onPressed: () => Navigator.of(context).pop(),
                tooltip: 'Back',
                style: IconButton.styleFrom(
                  backgroundColor: Colors.black.withValues(alpha: 0.62),
                  foregroundColor: Colors.white,
                ),
                icon: const Icon(Icons.arrow_back_rounded),
              ),
            ),
          ),
          Positioned(
            top: safePadding.top + 16,
            right: safePadding.right + 28,
            child: Row(
              children: [
                TvFocusable(
                  onSelect: () => library.toggleFavorite(movie),
                  semanticLabel: 'Favourite',
                  borderRadius: 18,
                  child: IconButton(
                    onPressed: () => library.toggleFavorite(movie),
                    tooltip: 'Favourite',
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.black.withValues(alpha: 0.62),
                      foregroundColor:
                          isFavorited ? AppColors.secondary : Colors.white,
                    ),
                    icon: Icon(isFavorited
                        ? Icons.favorite_rounded
                        : Icons.favorite_border_rounded),
                  ),
                ),
                const SizedBox(width: 8),
                TvFocusable(
                  onSelect: () => library.toggleWatchlist(movie),
                  semanticLabel: 'Watchlist',
                  borderRadius: 18,
                  child: IconButton(
                    onPressed: () => library.toggleWatchlist(movie),
                    tooltip: 'Watchlist',
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.black.withValues(alpha: 0.62),
                      foregroundColor:
                          isBookmarked ? AppColors.primaryLight : Colors.white,
                    ),
                    icon: Icon(isBookmarked
                        ? Icons.bookmark_rounded
                        : Icons.bookmark_border_rounded),
                  ),
                ),
              ],
            ),
          ),
          Positioned(
            left: horizontalPadding,
            right: horizontalPadding,
            bottom: compactTv ? 22 : 38,
            child: SafeArea(
              top: false,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1120),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 7,
                        runSpacing: 7,
                        children: [
                          ...movie.badges.map((b) => TechBadge(label: b)),
                          TechBadge(
                            label: movie.ageRating,
                            bgColor: AppColors.outlineVariant,
                          ),
                        ],
                      ),
                      SizedBox(height: compactTv ? 5 : 9),
                      Text(
                        movie.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: AppTheme.heroTitle.copyWith(
                          fontSize: compactTv ? 25 : 36,
                          height: 1.08,
                        ),
                      ),
                      SizedBox(height: compactTv ? 5 : 8),
                      Row(
                        children: [
                          StarRating(rating: movie.rating),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              '${movie.year}  •  ${movie.genreString}  •  ${movie.duration}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTheme.metadata.copyWith(
                                color: Colors.white.withValues(alpha: 0.88),
                              ),
                            ),
                          ),
                        ],
                      ),
                      SizedBox(height: compactTv ? 5 : 8),
                      Text(
                        movie.description,
                        maxLines: compactTv ? 2 : 3,
                        overflow: TextOverflow.ellipsis,
                        style: AppTheme.metadata.copyWith(
                          color: Colors.white.withValues(alpha: 0.88),
                          height: 1.4,
                        ),
                      ),
                      SizedBox(height: compactTv ? 10 : 16),
                      _buildActions(movie, library),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBackdrop(Movie movie, bool isBookmarked, bool isFavorited,
      LibraryService library) {
    return SliverAppBar(
      pinned: true,
      floating: false,
      snap: false,
      primary: true,
      backgroundColor: AppColors.background.withValues(alpha: 0.94),
      surfaceTintColor: AppColors.surfaceContainerHigh,
      scrolledUnderElevation: 8,
      shadowColor: Colors.black.withValues(alpha: 0.6),
      expandedHeight: _backdropHeight,
      collapsedHeight: _barHeight,
      toolbarHeight: _barHeight,
      automaticallyImplyLeading: false,
      leadingWidth: 56,
      actions: [
        TvChrome(
          child: Padding(
            padding: const EdgeInsets.only(right: 16),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TvFocusable(
                  onSelect: () => library.toggleFavorite(movie),
                  semanticLabel: 'Favourite',
                  scale: 1.1,
                  borderRadius: 18,
                  child: GestureDetector(
                    onTap: () => library.toggleFavorite(movie),
                    child: Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: AppColors.surfaceContainerHigh
                            .withValues(alpha: 0.85),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        isFavorited
                            ? Icons.favorite_rounded
                            : Icons.favorite_border_rounded,
                        color:
                            isFavorited ? AppColors.secondary : AppColors.white,
                        size: 18,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                TvFocusable(
                  onSelect: () => library.toggleWatchlist(movie),
                  semanticLabel: 'Watchlist',
                  scale: 1.1,
                  borderRadius: 18,
                  child: GestureDetector(
                    onTap: () => library.toggleWatchlist(movie),
                    child: Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: AppColors.surfaceContainerHigh
                            .withValues(alpha: 0.85),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        isBookmarked
                            ? Icons.bookmark_rounded
                            : Icons.bookmark_border_rounded,
                        color: isBookmarked
                            ? AppColors.primaryLight
                            : AppColors.white,
                        size: 18,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
      leading: TvChrome(
        child: Padding(
          padding: const EdgeInsets.only(left: 16),
          child: TvFocusable(
            onSelect: () => Navigator.of(context).pop(),
            semanticLabel: 'Back',
            // No autofocus here on TV: the hero play control now claims the
            // initial ring (it is the primary action and always on screen). Up
            // from it still reaches this button, so Back stays one press away.
            scale: 1.1,
            borderRadius: 18,
            child: GestureDetector(
              onTap: () => Navigator.of(context).pop(),
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: AppColors.surfaceContainerHigh.withValues(alpha: 0.85),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.arrow_back_ios_new_rounded,
                    color: AppColors.white, size: 18),
              ),
            ),
          ),
        ),
      ),
      flexibleSpace: FlexibleSpaceBar(
        // No title here: FlexibleSpaceBar parks one at the bottom of the
        // collapsed bar, which is exactly where the back / favourite /
        // watchlist buttons sit. The title gets its own pinned strip below.
        background: Stack(
          fit: StackFit.expand,
          children: [
            CineArtwork(
              imageUrl: movie.backdropUrl.isNotEmpty
                  ? movie.backdropUrl
                  : movie.imageUrl,
              fallbackUrl: movie.imageUrl,
              fit: BoxFit.cover,
              title: movie.title,
            ),
            Container(
              decoration: const BoxDecoration(gradient: AppColors.heroGradient),
            ),
            // Play button overlay (only visible in expanded state via flexibleSpace)
            Center(
              child: TvFocusable(
                semanticLabel: 'Play',
                borderRadius: 32,
                // Start the 10-foot ring on the hero play control: it is the
                // primary action and sits above the fold, so the viewer never
                // has to scroll past the synopsis to find how to start the film.
                autofocus: context.select((SettingsService s) => s.useTvLayout),
                scale: 1.12,
                onSelect: () {
                  if (movie.isTV && _episodes.isNotEmpty) {
                    _playEpisode(movie, _episodes.first);
                  } else {
                    launchPlayer(context, movie);
                  }
                },
                child: GestureDetector(
                  onTap: () {
                    if (movie.isTV && _episodes.isNotEmpty) {
                      _playEpisode(movie, _episodes.first);
                    } else {
                      launchPlayer(context, movie);
                    }
                  },
                  child: Container(
                    width: 64,
                    height: 64,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.15),
                      shape: BoxShape.circle,
                      border: Border.all(
                          color: Colors.white.withValues(alpha: 0.4), width: 2),
                    ),
                    child: const Icon(Icons.play_arrow_rounded,
                        color: Colors.white, size: 40),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDetails(Movie movie) {
    final library = context.watch<LibraryService>();
    final delivery = context.watch<MediaDeliveryService>();
    final dlProgress = !movie.isTV
        ? delivery.getMovieDownload(movie.id)?.watchProgress
        : null;
    final libProgress = !movie.isTV ? library.getWatchProgress(movie) : null;
    final progress = libProgress ?? dlProgress;
    final isWatched = !movie.isTV &&
        (library.isWatched(movie) ||
            (progress != null && progress >= LibraryService.watchedThreshold));

    return Padding(
      // The pinned title strip already sits between the hero and this block,
      // so the old 20px gap would double up.
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Badges row reacts to provider detections made during playback.
          AnimatedBuilder(
            animation: CameraCopyStatusService.instance,
            builder: (context, _) {
              final hasCamBadge =
                  movie.badges.any((b) => b.toUpperCase() == 'CAM') ||
                  CameraCopyStatusService.instance.isCameraCopy(movie.tmdbId);
              return Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  ...movie.badges
                      .where((b) => b.toUpperCase() != 'CAM' || hasCamBadge)
                      .map((b) => TechBadge(label: b)),
                  if (hasCamBadge &&
                      !movie.badges.any((b) => b.toUpperCase() == 'CAM'))
                    const TechBadge(
                      label: 'CAM',
                      bgColor: Color(0xFF7F1D1D),
                      textColor: Color(0xFFFFD6D6),
                    ),
                  TechBadge(
                    label: movie.ageRating,
                    bgColor: AppColors.outlineVariant,
                  ),
                  if (isWatched)
                    const TechBadge(
                      label: 'Watched',
                      bgColor: Color(0xFF166534),
                      textColor: Color(0xFF4ADE80),
                    )
                  else if (progress != null && progress > 0.01)
                    TechBadge(
                      label: '${(progress * 100).round()}% Watched',
                      bgColor: AppColors.secondary.withValues(alpha: 0.2),
                      textColor: AppColors.secondary,
                    ),
                ],
              );
            },
          ),
          const SizedBox(height: 12),
          // Title
          Text(movie.title, style: AppTheme.heroTitle),
          const SizedBox(height: 8),
          // Metadata row
          Row(
            children: [
              StarRating(rating: movie.rating),
              const SizedBox(width: 12),
              Flexible(
                child: Text(
                  '${movie.year}  •  ${movie.genreString}  •  ${movie.duration}',
                  style: AppTheme.metadata,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          // Description
          Text(
            movie.description,
            style: AppTheme.metadata.copyWith(
              color: AppColors.onSurfaceVariant,
              height: 1.6,
            ),
          ),
        ],
      ),
    ).animate().fadeIn(duration: 400.ms).slideY(begin: 0.05, end: 0);
  }

  Widget _buildActions(Movie movie, LibraryService library) {
    final delivery = context.watch<MediaDeliveryService>();

    final bool isDownloading = movie.isTV
        ? delivery.getDownloadingEpisodesCount(
                movie.id, _selectedSeasonNumber) >
            0
        : delivery.isMovieDownloading(movie.id);
    final bool isDownloaded =
        !movie.isTV && delivery.isMovieDownloaded(movie.id);
    final dlProgress = !movie.isTV
        ? delivery.getMovieDownload(movie.id)?.watchProgress
        : null;
    final libProgress = !movie.isTV ? library.getWatchProgress(movie) : null;
    final movieProgress = libProgress ?? dlProgress;
    final movieWatched = !movie.isTV &&
        (library.isWatched(movie) ||
            (movieProgress != null &&
                movieProgress >= LibraryService.watchedThreshold));
    final watchLabel = movie.isTV && _episodes.isNotEmpty
        ? 'Watch S$_selectedSeasonNumber E${_episodes.first.episodeNumber}'
        : movieWatched
            ? 'Watch Again'
            : (movieProgress != null && movieProgress > 0.01)
                ? 'Resume (${(movieProgress * 100).round()}%)'
                : 'Watch Now';

    void watchNow() {
      if (movie.isTV && _episodes.isNotEmpty) {
        _playEpisode(movie, _episodes.first);
      } else {
        launchPlayer(context, movie);
      }
    }

    Future<void> playOnTv() async {
      final lan = LanPlaybackService.instance;
      if (!lan.isPaired) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text(
            'Pair your phone with the TV first using the Cast button in the player, or show a PIN in TV Settings → Play on TV.',
          )),
        );
        return;
      }
      Movie target = movie;
      int? season;
      int? episode;
      double? progress = movieProgress;
      if (movie.isTV && _episodes.isNotEmpty) {
        final ep = _episodes.first;
        target = TVShow(
          id: movie.id,
          tmdbId: movie.tmdbId,
          imdbId: movie.imdbId,
          title: movie.title,
          description: ep.overview.isNotEmpty ? ep.overview : movie.description,
          imageUrl: ep.stillUrl.isNotEmpty ? ep.stillUrl : movie.imageUrl,
          backdropUrl: ep.stillUrl.isNotEmpty ? ep.stillUrl : movie.backdropUrl,
          rating: ep.rating > 0 ? ep.rating : movie.rating,
          duration: ep.duration,
          genres: movie.genres,
          badges: movie.badges,
          year: movie.year,
          ageRating: movie.ageRating,
          isExclusive: movie.isExclusive,
          isTrending: movie.isTrending,
          season: ep.seasonNumber,
          episode: ep.episodeNumber,
          episodeTitle: ep.name,
        );
        season = ep.seasonNumber;
        episode = ep.episodeNumber;
        progress = library.getWatchProgress(
          target, season: season, episode: episode,
        );
      }
      final durationText = target.duration;
      final durationMinutes =
          int.tryParse(RegExp(r'\d+').firstMatch(durationText)?.group(0) ?? '');
      final position = progress != null &&
              progress > 0 &&
              durationMinutes != null
          ? Duration(milliseconds:
              (durationMinutes * 60000 * progress).round())
          : Duration.zero;
      try {
        final accepted = await lan.sendPlayback(
          tmdbId: target.tmdbId,
          title: target.title,
          isTv: target.isTV,
          season: season,
          episode: episode,
          position: position,
          movie: target.toJson(),
        );
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(accepted
              ? 'Playback sent to ${lan.pairedDeviceName ?? 'TV'}'
              : 'TV did not accept playback. Open Cinesphere on the TV.')),
        );
      } catch (error) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not send to TV: $error')),
        );
      }
    }

    Future<void> showTrailer() async {
      HapticFeedback.lightImpact();
      final scaffold = ScaffoldMessenger.of(context);
      final navigator = Navigator.of(context);
      scaffold.showSnackBar(
        const SnackBar(
          content: Text(
            'Finding official trailer…',
            style: TextStyle(
                color: Colors.white, fontSize: 13, fontWeight: FontWeight.w500),
          ),
          duration: Duration(seconds: 1),
          behavior: SnackBarBehavior.floating,
          backgroundColor: AppColors.surfaceContainerHigh,
        ),
      );

      final orchestrator = context.read<MediaOrchestratorService>();
      final trailerKey =
          await orchestrator.fetchTrailer(movie.tmdbId, isTv: movie.isTV);

      if (trailerKey != null && trailerKey.isNotEmpty) {
        // In-app player covers mobile + web; other platforms
        // (desktop) fall back to the system browser.
        final supportsEmbed = kIsWeb ||
            defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS;
        if (supportsEmbed) {
          navigator.push(
            MaterialPageRoute(
              builder: (_) => TrailerScreen(
                videoId: trailerKey,
                title: movie.title,
                backdropUrl: movie.backdropUrl,
              ),
            ),
          );
        } else {
          final uri = Uri.parse('https://www.youtube.com/watch?v=$trailerKey');
          final launched =
              await launchUrl(uri, mode: LaunchMode.externalApplication);
          if (!launched) {
            await launchUrl(uri, mode: LaunchMode.platformDefault);
          }
        }
      } else {
        scaffold.showSnackBar(
          SnackBar(
            content: Text(
              'No trailer available for "${movie.title}"',
              style:
                  AppTheme.badge.copyWith(color: AppColors.white, fontSize: 13),
            ),
            behavior: SnackBarBehavior.floating,
            backgroundColor: AppColors.surfaceContainerHigh,
          ),
        );
      }
    }

    final inHistoryOrProgress =
        library.isInHistory(movie) || library.isInContinueWatching(movie);

    Future<void> removeFromHistory() async {
      HapticFeedback.selectionClick();
      final scaffold = ScaffoldMessenger.of(context);
      await library.removeFromHistory(movie);
      if (!mounted) return;
      scaffold.showSnackBar(
        SnackBar(
          content: Text(
            'Removed "${movie.title}" from watch history',
            style:
                AppTheme.badge.copyWith(color: AppColors.white, fontSize: 13),
          ),
          behavior: SnackBarBehavior.floating,
          backgroundColor: AppColors.surfaceContainerHigh,
        ),
      );
    }

    Future<void> download() async {
      HapticFeedback.selectionClick();
      final scaffold = ScaffoldMessenger.of(context);
      if (movie.isTV) {
        _showTvDownloadOptionsSheet(movie, delivery);
        return;
      }
      if (isDownloading) return;
      final selection = await _resolveDownloadOptions(
        title: 'Download Movie',
        subtitle: movie.title,
        movie: movie,
        duration: movie.duration,
      );
      if (selection == null || !mounted) return;

      final res = await delivery.downloadMovie(
        movie,
        quality: selection.quality,
        exportAfterDownload: selection.exportMp4,
        deleteAfterExport: selection.deleteAfterExport,
      );
      if (!mounted) return;
      String msg;
      switch (res.reason) {
        case DownloadRejectReason.storageFull:
          msg = 'Not enough storage — raise the cap in Settings';
          break;
        case DownloadRejectReason.wifiRequired:
          msg = 'Downloads are Wi-Fi only — connect to Wi-Fi';
          break;
        case DownloadRejectReason.duplicate:
          msg = '"${movie.title}" is already in downloads';
          break;
        default:
          msg =
              'Downloading "${movie.title}" (${selection.quality.label}) for offline viewing';
      }
      scaffold.showSnackBar(
        SnackBar(
          content: Text(
            msg,
            style:
                AppTheme.badge.copyWith(color: AppColors.white, fontSize: 13),
          ),
          behavior: SnackBarBehavior.floating,
          backgroundColor: AppColors.surfaceContainerHigh,
        ),
      );
    }

    if (context.read<SettingsService>().useTvLayout) {
      final compactTv = MediaQuery.sizeOf(context).height < 600;
      final actionGap = compactTv ? 8.0 : 12.0;
      Widget actionButton({
        required String label,
        required IconData icon,
        required VoidCallback onPressed,
        bool highlighted = false,
        bool busy = false,
        bool autofocus = false,
      }) {
        return SizedBox(
          height: compactTv ? 40 : 48,
          child: TvButton(
            onSelect: onPressed,
            semanticLabel: label,
            autofocus: autofocus,
            borderRadius: 999,
            child: highlighted
                ? FilledButton.icon(
                    onPressed: onPressed,
                    icon: Icon(icon, size: 19),
                    label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.secondary,
                      foregroundColor: AppColors.onSecondary,
                      textStyle: AppTheme.badge.copyWith(
                        fontSize: compactTv ? 12 : 14,
                        color: AppColors.onSecondary,
                      ),
                      shape: const StadiumBorder(),
                    ),
                  )
                : OutlinedButton.icon(
                    onPressed: onPressed,
                    icon: busy
                        ? const SizedBox(
                            width: 17,
                            height: 17,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(icon, size: 18),
                    label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      backgroundColor: Colors.black.withValues(alpha: 0.28),
                      side: BorderSide(
                        color: Colors.white.withValues(alpha: 0.58),
                      ),
                      textStyle: AppTheme.badge.copyWith(
                        fontSize: compactTv ? 12 : 14,
                      ),
                      shape: const StadiumBorder(),
                    ),
                  ),
          ),
        );
      }

      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: actionButton(
                  label: watchLabel,
                  icon: movieWatched
                      ? Icons.replay_rounded
                      : Icons.play_arrow_rounded,
                  onPressed: watchNow,
                  highlighted: true,
                  autofocus: true,
                ),
              ),
              SizedBox(width: actionGap),
              Expanded(
                child: actionButton(
                  label: 'Play on TV',
                  icon: Icons.cast_rounded,
                  onPressed: playOnTv,
                ),
              ),
            ],
          ),
          SizedBox(height: actionGap),
          Row(
            children: [
              Expanded(
                child: actionButton(
                  label: 'Trailer',
                  icon: Icons.play_circle_outline_rounded,
                  onPressed: showTrailer,
                ),
              ),
              SizedBox(width: actionGap),
              Expanded(
                child: actionButton(
                  label: isDownloading
                      ? 'Downloading…'
                      : isDownloaded
                          ? 'Downloaded'
                          : 'Download',
                  icon: Icons.download_rounded,
                  onPressed: download,
                  busy: isDownloading,
                ),
              ),
            ],
          ),
        ],
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
      child: Column(
        children: [
          // Watch Now button
          SizedBox(
            width: double.infinity,
            child: TvButton(
              onSelect: watchNow,
              semanticLabel: 'Watch now',
              child: FilledButton.icon(
                onPressed: watchNow,
                icon: Icon(
                  movieWatched
                      ? Icons.replay_rounded
                      : Icons.play_arrow_rounded,
                  size: 18,
                ),
                label: Text(watchLabel),
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.secondary,
                  foregroundColor: AppColors.onSecondary,
                  padding: const EdgeInsets.symmetric(vertical: 11),
                  textStyle: AppTheme.badge
                      .copyWith(fontSize: 14, color: AppColors.onSecondary),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: playOnTv,
              icon: const Icon(Icons.cast_rounded, size: 18),
              label: const Text('Play on TV'),
              style: OutlinedButton.styleFrom(
                foregroundColor: AppColors.primaryLight,
                side: const BorderSide(color: AppColors.outlineVariant),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
              ),
            ),
          ),
          const SizedBox(height: 10),
          // Trailer + Download buttons
          Row(
            children: [
              Expanded(
                child: TvButton(
                  onSelect: showTrailer,
                  semanticLabel: 'Trailer',
                  child: OutlinedButton.icon(
                    onPressed: showTrailer,
                    icon:
                        const Icon(Icons.play_circle_outline_rounded, size: 18),
                    label: const Text('Trailer'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.primaryLight,
                      side: const BorderSide(color: AppColors.outlineVariant),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: TvButton(
                  onSelect: download,
                  semanticLabel: 'Download',
                  child: OutlinedButton.icon(
                    onPressed: download,
                    icon: isDownloading
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.download_rounded, size: 18),
                    label: Text(movie.isTV
                        ? (isDownloading ? 'Downloading…' : 'Download')
                        : (isDownloading
                            ? 'Downloading…'
                            : isDownloaded
                                ? 'Downloaded'
                                : 'Download')),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.primaryLight,
                      side: BorderSide(
                          color: isDownloaded
                              ? AppColors.primary
                              : AppColors.outlineVariant),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (inHistoryOrProgress) ...[
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: TvButton(
                onSelect: removeFromHistory,
                semanticLabel: 'Remove from watch history',
                child: TextButton.icon(
                  onPressed: removeFromHistory,
                  icon: const Icon(Icons.history_toggle_off_rounded,
                      size: 16, color: AppColors.onSurfaceVariant),
                  label: Text(
                    'Remove from watch history',
                    style: AppTheme.badge.copyWith(
                      fontSize: 12,
                      color: AppColors.onSurfaceVariant,
                    ),
                  ),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSeasonsAndEpisodesHeader(Movie movie) {
    final delivery = context.watch<MediaDeliveryService>();

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 28, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Section header with quick action download buttons
          Row(
            children: [
              Text('Seasons & Episodes',
                  style: AppTheme.sectionTitle.copyWith(fontSize: 18)),
              const Spacer(),
              if (!_loadingSeasons && _seasons.isNotEmpty) ...[
                // Season download pill
                TvButton(
                  onSelect: () => _downloadCurrentSeason(delivery),
                  semanticLabel: 'Download season $_selectedSeasonNumber',
                  borderRadius: 20,
                  child: InkWell(
                    onTap: () => _downloadCurrentSeason(delivery),
                    borderRadius: BorderRadius.circular(20),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: AppColors.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(color: AppColors.outlineVariant),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.download_rounded,
                              size: 14, color: AppColors.primaryLight),
                          const SizedBox(width: 4),
                          Text(
                            'Season $_selectedSeasonNumber',
                            style: AppTheme.badge.copyWith(
                                fontSize: 11, color: AppColors.primaryLight),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                // Full series download pill
                TvButton(
                  onSelect: () => _downloadFullSeries(delivery),
                  semanticLabel: 'Download full series',
                  borderRadius: 20,
                  child: InkWell(
                    onTap: () => _downloadFullSeries(delivery),
                    borderRadius: BorderRadius.circular(20),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: AppColors.secondary.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                            color: AppColors.secondary.withValues(alpha: 0.4)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.download_for_offline_rounded,
                              size: 14, color: AppColors.secondary),
                          const SizedBox(width: 4),
                          Text(
                            'Full Series',
                            style: AppTheme.badge.copyWith(
                                fontSize: 11, color: AppColors.secondary),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 14),

          // Season Chips Horizontal Row
          if (_loadingSeasons)
            const Center(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 20),
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          else if (_seasons.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Text(
                'No season data found for this title.',
                style: AppTheme.metadata
                    .copyWith(color: AppColors.onSurfaceVariant),
              ),
            )
          else ...[
            SizedBox(
              height: 40,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: _seasons.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (context, i) {
                  final season = _seasons[i];
                  final isSelected =
                      season.seasonNumber == _selectedSeasonNumber;
                  final downloadedInSeason =
                      delivery.getDownloadedEpisodesCount(
                          movie.id, season.seasonNumber);
                  return TvFocusable(
                    onSelect: () {
                      if (!isSelected) {
                        HapticFeedback.selectionClick();
                        _loadEpisodes(season.seasonNumber);
                      }
                    },
                    semanticLabel: season.name,
                    scale: 1.05,
                    borderRadius: 20,
                    child: GestureDetector(
                      onTap: () {
                        if (!isSelected) {
                          HapticFeedback.selectionClick();
                          _loadEpisodes(season.seasonNumber);
                        }
                      },
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 8),
                        decoration: BoxDecoration(
                          color: isSelected
                              ? AppColors.secondary
                              : AppColors.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(
                            color: isSelected
                                ? AppColors.secondary
                                : AppColors.outlineVariant,
                            width: 1,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              season.name,
                              style: AppTheme.badge.copyWith(
                                color: isSelected
                                    ? Colors.white
                                    : AppColors.onSurfaceVariant,
                                fontWeight: isSelected
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                            if (downloadedInSeason > 0) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 5, vertical: 1),
                                decoration: BoxDecoration(
                                  color: isSelected
                                      ? Colors.black.withValues(alpha: 0.25)
                                      : AppColors.primaryLight
                                          .withValues(alpha: 0.2),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Text(
                                  '$downloadedInSeason dl',
                                  style: TextStyle(
                                    fontSize: 9,
                                    color: isSelected
                                        ? Colors.white
                                        : AppColors.primaryLight,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 16),

          ],
        ],
      ),
    );
  }

  List<Widget> _buildSeasonsAndEpisodeSlivers(Movie movie) {
    final slivers = <Widget>[
      SliverToBoxAdapter(child: _buildSeasonsAndEpisodesHeader(movie)),
    ];
    if (_loadingSeasons || _seasons.isEmpty || _loadingEpisodes || _episodes.isEmpty) {
      Widget? message;
      if (_loadingSeasons || _loadingEpisodes) {
        message = const Center(
          child: Padding(
            padding: EdgeInsets.symmetric(vertical: 30),
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        );
      } else if (_seasons.isNotEmpty) {
        message = Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
          child: Text(
            'No episodes found for Season $_selectedSeasonNumber',
            style: AppTheme.metadata.copyWith(color: AppColors.onSurfaceVariant),
          ),
        );
      }
      if (message != null) {
        slivers.add(SliverToBoxAdapter(child: message));
      }
      return slivers;
    }

    final delivery = context.watch<MediaDeliveryService>();
    slivers.add(
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        sliver: SliverList(
          delegate: SliverChildBuilderDelegate(
            (context, index) {
              if (index.isOdd) return const SizedBox(height: 14);
              final episodeIndex = index ~/ 2;
              return _episodeTile(movie, _episodes[episodeIndex], delivery);
            },
            childCount: _episodes.length * 2 - 1,
            addAutomaticKeepAlives: false,
            addRepaintBoundaries: true,
          ),
        ),
      ),
    );
    return slivers;
  }

  Widget _episodeTile(
      Movie movie, EpisodeItem ep, MediaDeliveryService delivery) {
    final library = context.watch<LibraryService>();
    final isDownloaded = delivery.isEpisodeDownloaded(
        movie.id, ep.seasonNumber, ep.episodeNumber);
    final isDownloading = delivery.isEpisodeDownloading(
        movie.id, ep.seasonNumber, ep.episodeNumber);
    final downloadItem = delivery.getEpisodeDownload(
        movie.id, ep.seasonNumber, ep.episodeNumber);

    final libProgress = library.getWatchProgress(
      movie,
      season: ep.seasonNumber,
      episode: ep.episodeNumber,
    );
    final epProgress = libProgress ?? downloadItem?.watchProgress;
    final epWatched = library.isWatched(
          movie,
          season: ep.seasonNumber,
          episode: ep.episodeNumber,
        ) ||
        (epProgress != null && epProgress >= LibraryService.watchedThreshold);
    const watchedGreen = Color(0xFF4ADE80);

    // One handler for the icon's tap and for the D-pad ring wrapped around it.
    final download = isDownloading
        ? null
        : () async {
            HapticFeedback.selectionClick();
            final scaffold = ScaffoldMessenger.of(context);
            if (isDownloaded) {
              scaffold.showSnackBar(
                SnackBar(
                  content: Text(
                    'S${ep.seasonNumber} E${ep.episodeNumber} is already downloaded',
                    style: AppTheme.badge
                        .copyWith(color: AppColors.white, fontSize: 13),
                  ),
                  behavior: SnackBarBehavior.floating,
                  backgroundColor: AppColors.surfaceContainerHigh,
                ),
              );
            } else {
              final selection = await _resolveDownloadOptions(
                title: 'Download S${ep.seasonNumber} E${ep.episodeNumber}',
                subtitle: ep.name,
                movie: movie,
                season: ep.seasonNumber,
                episode: ep.episodeNumber,
                duration: ep.duration,
              );
              if (selection == null || !mounted) return;
              await delivery.downloadEpisode(
                movie: movie,
                season: ep.seasonNumber,
                episode: ep.episodeNumber,
                episodeTitle: ep.name,
                stillUrl: ep.stillUrl,
                duration: ep.duration,
                quality: selection.quality,
                exportAfterDownload: selection.exportMp4,
                deleteAfterExport: selection.deleteAfterExport,
              );
              if (!mounted) return;
              scaffold.showSnackBar(
                SnackBar(
                  content: Text(
                    'Downloading S${ep.seasonNumber} E${ep.episodeNumber}: ${ep.name} (${selection.quality.label})',
                    style: AppTheme.badge
                        .copyWith(color: AppColors.white, fontSize: 13),
                  ),
                  behavior: SnackBarBehavior.floating,
                  backgroundColor: AppColors.surfaceContainerHigh,
                ),
              );
            }
          };

    return Row(
      children: [
        Expanded(
          child: TvFocusable(
            onSelect: () => _playEpisode(movie, ep),
            semanticLabel: 'E${ep.episodeNumber} ${ep.name}',
            scale: 1.02,
            borderRadius: 16,
            child: Container(
              decoration: BoxDecoration(
                color: AppColors.surfaceContainerHigh.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: AppColors.outlineVariant.withValues(alpha: 0.5),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                // The ink response builds its own focus node above its
                // child, which would take the traversal stop away from
                // the ring wrapping the row.
                canRequestFocus: false,
                onTap: () => _playEpisode(movie, ep),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Episode Thumbnail (16:9)
                      Stack(
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: SizedBox(
                              width: 120,
                              height: 70,
                              child: CineArtwork(
                                imageUrl: ep.stillUrl.isNotEmpty
                                    ? ep.stillUrl
                                    : (movie.backdropUrl.isNotEmpty
                                        ? movie.backdropUrl
                                        : movie.imageUrl),
                                fallbackUrl: movie.imageUrl,
                                fit: BoxFit.cover,
                                title: ep.name,
                              ),
                            ),
                          ),
                          // Play icon badge
                          Positioned.fill(
                            child: Center(
                              child: Container(
                                width: 32,
                                height: 32,
                                decoration: BoxDecoration(
                                  color: Colors.black.withValues(alpha: 0.6),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                      color:
                                          Colors.white.withValues(alpha: 0.8),
                                      width: 1.5),
                                ),
                                child: const Icon(Icons.play_arrow_rounded,
                                    color: Colors.white, size: 20),
                              ),
                            ),
                          ),
                          // Duration badge
                          Positioned(
                            bottom: 4,
                            right: 4,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 4, vertical: 2),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.75),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                ep.duration,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 9,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                          // Watched / partial watch progress bar at bottom of thumbnail
                          if (epWatched ||
                              (epProgress != null && epProgress > 0.01))
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              child: ClipRRect(
                                borderRadius: const BorderRadius.vertical(
                                  bottom: Radius.circular(10),
                                ),
                                child: LinearProgressIndicator(
                                  value: epWatched ? 1.0 : epProgress,
                                  minHeight: 3,
                                  backgroundColor:
                                      Colors.black.withValues(alpha: 0.45),
                                  valueColor: AlwaysStoppedAnimation(
                                    epWatched
                                        ? watchedGreen
                                        : AppColors.secondary,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(width: 12),

                      // Episode Info
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Text(
                                  'E${ep.episodeNumber}',
                                  style: AppTheme.badge.copyWith(
                                    color: AppColors.primaryLight,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    ep.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: AppTheme.cardTitle
                                        .copyWith(fontSize: 14),
                                  ),
                                ),
                                if (epWatched) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: watchedGreen.withValues(alpha: 0.16),
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: const Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.check_circle_rounded,
                                          size: 11,
                                          color: watchedGreen,
                                        ),
                                        SizedBox(width: 3),
                                        Text(
                                          'Watched',
                                          style: TextStyle(
                                            color: watchedGreen,
                                            fontSize: 10,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ] else if (epProgress != null &&
                                    epProgress > 0.01) ...[
                                  const SizedBox(width: 6),
                                  Text(
                                    '${(epProgress * 100).round()}%',
                                    style: AppTheme.metadata.copyWith(
                                      fontSize: 10,
                                      color: AppColors.secondary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            if (ep.rating > 0 || ep.airDate.isNotEmpty) ...[
                              const SizedBox(height: 2),
                              Row(
                                children: [
                                  if (ep.rating > 0) ...[
                                    const Icon(Icons.star_rounded,
                                        size: 12, color: AppColors.secondary),
                                    const SizedBox(width: 2),
                                    Text(
                                      ep.rating.toStringAsFixed(1),
                                      style: AppTheme.metadata.copyWith(
                                          fontSize: 10,
                                          color: AppColors.secondary),
                                    ),
                                    const SizedBox(width: 8),
                                  ],
                                  if (ep.airDate.isNotEmpty)
                                    Text(
                                      ep.airDate,
                                      style: AppTheme.metadata
                                          .copyWith(fontSize: 10),
                                    ),
                                ],
                              ),
                            ],
                            const SizedBox(height: 4),
                            Text(
                              ep.overview.isNotEmpty
                                  ? ep.overview
                                  : 'No overview available.',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: AppTheme.metadata.copyWith(
                                fontSize: 11,
                                height: 1.3,
                                color: AppColors.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),

        // A sibling of the row rather than a child of it. Directional traversal is
        // purely geometric: an icon inside the row's own band wins every Down
        // press, so the walk never gets past the first row. Beside the row the
        // ladder is the episodes, and Right steps across to the icon.
        TvButton(
          onSelect: download,
          semanticLabel: 'Download episode',
          borderRadius: 12,
          child: IconButton(
            onPressed: download,
            icon: isDownloaded
                ? const Icon(Icons.check_circle_rounded,
                    color: AppColors.primaryLight, size: 22)
                : isDownloading
                    ? SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          value: downloadItem?.progress,
                          color: AppColors.secondary,
                        ),
                      )
                    : const Icon(Icons.download_rounded,
                        color: AppColors.onSurfaceVariant, size: 22),
            tooltip: isDownloaded
                ? 'Downloaded'
                : isDownloading
                    ? 'Downloading…'
                    : 'Download episode',
          ),
        ),
      ],
    );
  }

  Widget _buildCast() {
    final cast = [
      {
        'name': 'Elena Vasquez',
        'role': 'Dr. Aria Kwan',
        'img':
            'https://images.unsplash.com/photo-1494790108377-be9c29b29330?w=100&q=80'
      },
      {
        'name': 'Marcus Thorne',
        'role': 'Commander Rex',
        'img':
            'https://images.unsplash.com/photo-1507003211169-0a1dd7228f2d?w=100&q=80'
      },
      {
        'name': 'Sofia Delacroix',
        'role': 'Agent Vale',
        'img':
            'https://images.unsplash.com/photo-1438761681033-6461ffad8d80?w=100&q=80'
      },
      {
        'name': 'Jake Oduya',
        'role': 'Chief Morrow',
        'img':
            'https://images.unsplash.com/photo-1506794778202-cad84cf45f1d?w=100&q=80'
      },
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 28),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 16),
          child: SectionHeader(title: 'Cast'),
        ),
        const SizedBox(height: 14),
        SizedBox(
          height: 100,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: cast.length,
            separatorBuilder: (_, __) => const SizedBox(width: 14),
            itemBuilder: (_, i) {
              final c = cast[i];
              return Column(
                children: [
                  Container(
                    width: 60,
                    height: 60,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                          color: AppColors.outlineVariant, width: 1.5),
                      image: DecorationImage(
                        image: NetworkImage(c['img']!),
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  SizedBox(
                    width: 65,
                    child: Text(
                      c['name']!,
                      style: AppTheme.badge.copyWith(fontSize: 10),
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    c['role']!,
                    style: AppTheme.metadata.copyWith(fontSize: 9),
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildMoreLikeThis() {
    if (_moreLikeThis.isEmpty) return const SizedBox.shrink();
    final tv = context.select((SettingsService s) => s.useTvLayout);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 28),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 16),
          child: SectionHeader(title: 'More Like This'),
        ),
        const SizedBox(height: 14),
        SizedBox(
          height: 260,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: _moreLikeThis.length,
            // A remote walking right can only land on built cards.
            scrollCacheExtent: ScrollCacheExtent.pixels(tv ? 900 : 250),
            separatorBuilder: (_, __) => const SizedBox(width: 12),
            itemBuilder: (_, i) => PosterCard(
              movie: _moreLikeThis[i],
              width: 140,
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => MovieDetailScreen(movie: _moreLikeThis[i]),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

// ─── Pinned title strip ───────────────────────────────────────────────────────

/// The movie title parked *below* the app bar's buttons rather than sharing
/// their row, which is where FlexibleSpaceBar puts it. Transparent while the
/// hero is open, so it only takes over as the backdrop scrolls away.
class _TitleStripDelegate extends SliverPersistentHeaderDelegate {
  _TitleStripDelegate({
    required this.title,
    required this.height,
    required this.visible,
  });

  final String title;
  final double height;
  final bool visible;

  static const _fade = Duration(milliseconds: 160);

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    return AnimatedContainer(
      duration: _fade,
      color: visible ? AppColors.background : Colors.transparent,
      alignment: Alignment.centerLeft,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: AnimatedOpacity(
        duration: _fade,
        opacity: visible ? 1 : 0,
        child: Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style:
              AppTheme.sectionTitle.copyWith(fontSize: 16, letterSpacing: -0.2),
        ),
      ),
    );
  }

  @override
  double get maxExtent => height;

  @override
  double get minExtent => height;

  @override
  bool shouldRebuild(covariant _TitleStripDelegate oldDelegate) =>
      oldDelegate.visible != visible ||
      oldDelegate.title != title ||
      oldDelegate.height != height;
}