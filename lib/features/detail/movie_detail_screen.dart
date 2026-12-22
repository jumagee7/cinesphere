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

typedef _DownloadSelection = ({
  VideoQuality quality,
  bool exportMp4,
  bool deleteAfterExport
});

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

  /// `null` means the user dismissed the download options.
  Future<_DownloadSelection?> _resolveDownloadOptions({
    required String title,
    required String subtitle,
    bool isTv = false,
    int episodeCount = 1,
  }) async {
    final pinned = context.read<SettingsService>().downloadQuality;
    if (!pinned.asksFirst) {
      return _showDownloadExportChoice(
        title: title,
        subtitle: subtitle,
        quality: pinned.videoQuality,
      );
    }
    return _showQualityPickerDialog(
      context: context,
      title: title,
      subtitle: subtitle,
      isTv: isTv,
      episodeCount: episodeCount,
    );
  }

  Future<_DownloadSelection?> _showDownloadExportChoice({
    required String title,
    required String subtitle,
    required VideoQuality quality,
  }) {
    var deleteAfterExport = false;
    return showModalBottomSheet<_DownloadSelection>(
      context: context,
      backgroundColor: AppColors.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: AppTheme.sectionTitle.copyWith(fontSize: 18)),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  style: AppTheme.metadata
                      .copyWith(color: AppColors.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                ListTile(
                  leading: const Icon(Icons.download_rounded,
                      color: AppColors.secondary),
                  title: const Text('Download for in-app playback'),
                  subtitle:
                      const Text('Keep the download in private app storage'),
                  onTap: () => Navigator.of(ctx).pop((
                    quality: quality,
                    exportMp4: false,
                    deleteAfterExport: false,
                  )),
                ),
                ListTile(
                  leading: const Icon(Icons.file_upload_outlined,
                      color: AppColors.primaryLight),
                  title: const Text('Download & Export MP4'),
                  subtitle: const Text(
                    'Also save an MP4 in Downloads/Vyro when it finishes',
                  ),
                  onTap: () => Navigator.of(ctx).pop((
                    quality: quality,
                    exportMp4: true,
                    deleteAfterExport: deleteAfterExport,
                  )),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: deleteAfterExport,
                  title: const Text(
                      'Delete the in-app copy after successful export'),
                  subtitle: const Text(
                    'Frees storage, but you will no longer be able to watch it here',
                  ),
                  onChanged: (value) => setDialogState(
                    () => deleteAfterExport = value ?? false,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<_DownloadSelection?> _showQualityPickerDialog({
    required BuildContext context,
    required String title,
    required String subtitle,
    bool isTv = false,
    int episodeCount = 1,
  }) async {
    HapticFeedback.lightImpact();
    var exportAfterDownload = false;
    var deleteAfterExport = false;
    return showModalBottomSheet<_DownloadSelection>(
      context: context,
      backgroundColor: AppColors.surfaceContainerHigh,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        final options = [
          (
            quality: VideoQuality.fullHd1080,
            label: '1080p Full HD',
            tag: 'Crisp image, best for tablets & big screens',
            icon: Icons.hd_rounded,
          ),
          (
            quality: VideoQuality.hd720,
            label: '720p HD',
            tag: 'Balanced quality & fast download',
            icon: Icons.video_settings_rounded,
          ),
          (
            quality: VideoQuality.sd480,
            label: '480p SD',
            tag: 'Saves storage, quicker transfer',
            icon: Icons.sd_rounded,
          ),
          (
            quality: VideoQuality.highest,
            label: 'Highest available',
            tag: 'Best rendition the source offers',
            icon: Icons.auto_awesome_rounded,
          ),
        ];

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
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
                  Row(
                    children: [
                      const Icon(Icons.download_for_offline_rounded,
                          color: AppColors.secondary, size: 24),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title,
                              style:
                                  AppTheme.sectionTitle.copyWith(fontSize: 18),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTheme.metadata
                                  .copyWith(color: AppColors.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    'Select Download Quality',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.5,
                    ),
                  ),
                  const SizedBox(height: 8),
                  ...options.map((opt) {
                    final sizeMb = MediaDeliveryService.estimateSizeMb(
                          opt.quality,
                          isTv: isTv,
                        ) *
                        episodeCount;
                    final sizeStr = sizeMb >= 1024
                        ? '${(sizeMb / 1024).toStringAsFixed(1)} GB'
                        : '$sizeMb MB';

                    return Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Material(
                        color: AppColors.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(14),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: () => Navigator.of(ctx).pop((
                            quality: opt.quality,
                            exportMp4: exportAfterDownload,
                            deleteAfterExport:
                                exportAfterDownload && deleteAfterExport,
                          )),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 16, vertical: 12),
                            child: Row(
                              children: [
                                Container(
                                  width: 40,
                                  height: 40,
                                  decoration: BoxDecoration(
                                    color: AppColors.surfaceContainer,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Icon(opt.icon,
                                      color: AppColors.secondary, size: 20),
                                ),
                                const SizedBox(width: 14),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        opt.label,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.w600,
                                          fontSize: 14,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        opt.tag,
                                        style: TextStyle(
                                          color: Colors.white
                                              .withValues(alpha: 0.6),
                                          fontSize: 11,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 8, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: AppColors.secondary
                                        .withValues(alpha: 0.15),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    '~$sizeStr',
                                    style: const TextStyle(
                                      color: AppColors.secondary,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
                  const SizedBox(height: 8),
                  StatefulBuilder(
                    builder: (context, setDialogState) => Column(
                      children: [
                        CheckboxListTile(
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          value: exportAfterDownload,
                          title: const Text('Download & Export MP4'),
                          subtitle: const Text(
                            'Also save an MP4 in Downloads/Vyro when it finishes',
                          ),
                          onChanged: (value) => setDialogState(
                            () => exportAfterDownload = value ?? false,
                          ),
                        ),
                        if (exportAfterDownload)
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            controlAffinity: ListTileControlAffinity.leading,
                            value: deleteAfterExport,
                            title: const Text(
                              'Delete the in-app copy after successful export',
                            ),
                            subtitle: const Text(
                              'Frees storage, but you will no longer be able to watch it here',
                            ),
                            onChanged: (value) => setDialogState(
                              () => deleteAfterExport = value ?? false,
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
      },
    );
  }

  Future<void> _downloadCurrentSeason(MediaDeliveryService delivery) async {
    if (_episodes.isEmpty) return;
    HapticFeedback.selectionClick();
    final selection = await _resolveDownloadOptions(
      title: 'Download Season $_selectedSeasonNumber',
      subtitle: '${widget.movie.title} • ${_episodes.length} episodes',
      isTv: true,
      episodeCount: _episodes.length,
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
    final selection = await _resolveDownloadOptions(
      title: 'Download Full Series',
      subtitle: '${widget.movie.title} • ${_seasons.length} seasons',
      isTv: true,
      episodeCount: _seasons.length * 8,
    );
    if (selection == null || !mounted) return;

    final orchestrator = context.read<MediaOrchestratorService>();
    final scaffold = ScaffoldMessenger.of(context);
    scaffold.showSnackBar(
      SnackBar(
        content: Text(
          'Starting full series download (${selection.quality.label})…',
          style: const TextStyle(
              color: Colors.white, fontSize: 13, fontWeight: FontWeight.w500),
        ),
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.surfaceContainerHigh,
        duration: const Duration(seconds: 1),
      ),
    );

    // Load any seasons whose episodes aren't cached yet, then queue them all
    // in order so a sequential queue downloads S1E1 → S1E2 → … naturally.
    final seasonEpisodes = <int, List<EpisodeItem>>{};
    for (final s in _seasons) {
      List<EpisodeItem> eps = s.episodes;
      if (eps.isEmpty) {
        eps = await orchestrator.fetchSeasonEpisodes(
            widget.movie, s.seasonNumber);
      }
      seasonEpisodes[s.seasonNumber] = eps;
    }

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
            if (movie.isTV)
              SliverToBoxAdapter(child: _buildSeasonsAndEpisodes(movie)),
            SliverToBoxAdapter(child: _buildCast()),
            SliverToBoxAdapter(child: _buildMoreLikeThis()),
            const SliverToBoxAdapter(child: SizedBox(height: 100)),
          ],
        ),
      ),
    );
  }

  /// Full-screen 10-foot layout: a portrait poster fills the left side,
  /// while the complete movie summary and action stack stay visible on the
  /// right. Only the content below this hero participates in page scrolling.
  Widget _buildTvHero(
    Movie movie,
    bool isBookmarked,
    bool isFavorited,
    LibraryService library,
  ) {
    final size = MediaQuery.sizeOf(context);
    final compactTv = size.height < 600;
    final posterWidth =
        (size.height * 0.62).clamp(300.0, size.width * 0.43).toDouble();
    return SizedBox(
      height: size.height,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(32, 20, 40, 20),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: posterWidth,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    CineArtwork(
                      imageUrl: movie.imageUrl,
                      fallbackUrl: movie.backdropUrl,
                      fit: BoxFit.cover,
                      title: movie.title,
                    ),
                    const DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Color(0x55000000), Colors.transparent],
                          stops: [0, 0.28],
                        ),
                      ),
                    ),
                    Positioned(
                      top: 16,
                      left: 16,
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
                      top: 16,
                      right: 16,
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
                                foregroundColor: isFavorited
                                    ? AppColors.secondary
                                    : Colors.white,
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
                                foregroundColor: isBookmarked
                                    ? AppColors.primaryLight
                                    : Colors.white,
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
                      left: 18,
                      right: 18,
                      bottom: 18,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.black.withValues(alpha: 0.0),
                              Colors.black.withValues(alpha: 0.88),
                            ],
                          ),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(10, 28, 10, 10),
                          child: _buildActions(movie, library),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 44),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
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
                    SizedBox(height: compactTv ? 8 : 14),
                    Text(
                      movie.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: AppTheme.heroTitle.copyWith(
                        fontSize: compactTv ? 24 : 30,
                        height: 1.08,
                      ),
                    ),
                    SizedBox(height: compactTv ? 6 : 10),
                    Row(
                      children: [
                        StarRating(rating: movie.rating),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            '${movie.year}  •  ${movie.genreString}  •  ${movie.duration}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTheme.metadata,
                          ),
                        ),
                      ],
                    ),
                    SizedBox(height: compactTv ? 8 : 14),
                    Text(
                      movie.description,
                      maxLines: compactTv ? 2 : 4,
                      overflow: TextOverflow.ellipsis,
                      style: AppTheme.metadata.copyWith(
                        color: AppColors.onSurfaceVariant,
                        height: 1.45,
                      ),
                    ),

                  ],
                ),
              ),
            ),
          ],
        ),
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
        isTv: false,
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
      final actionGap = compactTv ? 5.0 : 8.0;
      Widget actionButton({
        required String label,
        required IconData icon,
        required VoidCallback onPressed,
        bool highlighted = false,
        bool busy = false,
        bool autofocus = false,
      }) {
        return SizedBox(
          width: double.infinity,
          height: compactTv ? 40 : 46,
          child: TvButton(
            onSelect: onPressed,
            semanticLabel: label,
            autofocus: autofocus,
            borderRadius: 999,
            child: highlighted
                ? FilledButton.icon(
                    onPressed: onPressed,
                    icon: Icon(icon, size: 19),
                    label: Text(label),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.secondary,
                      foregroundColor: AppColors.onSecondary,
                      textStyle: AppTheme.badge.copyWith(
                        fontSize: 14,
                        color: AppColors.onSecondary,
                      ),
                      shape: const StadiumBorder(),
                    ),
                  )
                : OutlinedButton.icon(
                    onPressed: onPressed,
                    icon: busy
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(icon, size: 18),
                    label: Text(label),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.primaryLight,
                      side: const BorderSide(color: AppColors.outlineVariant),
                      shape: const StadiumBorder(),
                    ),
                  ),
          ),
        );
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          actionButton(
            label: watchLabel,
            icon: movieWatched ? Icons.replay_rounded : Icons.play_arrow_rounded,
            onPressed: watchNow,
            highlighted: true,
            autofocus: true,
          ),
          SizedBox(height: actionGap),
          actionButton(
            label: 'Play on TV',
            icon: Icons.cast_rounded,
            onPressed: playOnTv,
          ),
          SizedBox(height: actionGap),
          actionButton(
            label: 'Watch Trailer',
            icon: Icons.play_circle_outline_rounded,
            onPressed: showTrailer,
          ),
          if (inHistoryOrProgress) ...[
            const SizedBox(height: 8),
            actionButton(
              label: 'Remove from watch history',
              icon: Icons.history_toggle_off_rounded,
              onPressed: removeFromHistory,
            ),
          ],
          SizedBox(height: actionGap),
          actionButton(
            label: isDownloading
                ? 'Downloading…'
                : isDownloaded
                    ? 'Downloaded'
                    : 'Download',
            icon: Icons.download_rounded,
            onPressed: download,
            busy: isDownloading,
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

  Widget _buildSeasonsAndEpisodes(Movie movie) {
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

            // Episodes list
            if (_loadingEpisodes)
              const Center(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 30),
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              )
            else if (_episodes.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 20),
                child: Text(
                  'No episodes found for Season $_selectedSeasonNumber',
                  style: AppTheme.metadata
                      .copyWith(color: AppColors.onSurfaceVariant),
                ),
              )
            else
              // Not a nested ListView: directional focus traversal only hops
              // between nodes that share the page's vertical Scrollable, so a
              // second scrollable hides every episode row from the remote.
              Column(
                children: [
                  for (final ep in _episodes) ...[
                    _episodeTile(movie, ep, delivery),
                    if (ep != _episodes.last) const SizedBox(height: 14),
                  ],
                ],
              )
          ],
        ],
      ),
    );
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
                isTv: true,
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