import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/models/live_channel.dart';
import '../../core/services/live_tv_service.dart';
import '../../core/services/device_form.dart';
import '../../core/services/settings_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../core/theme/screen_metrics.dart';
import '../../shared/widgets/tv_focus.dart';
import '../../shared/widgets/tv_keyboard.dart';
import '../player/video_player_screen.dart';

/// A compact EPG guide: one row per channel with the current and upcoming
/// programme. It uses the same channel objects and HLS playback path as Live TV.
class LiveTvGuideScreen extends StatefulWidget {
  const LiveTvGuideScreen({super.key});

  @override
  State<LiveTvGuideScreen> createState() => _LiveTvGuideScreenState();
}

class _LiveTvGuideScreenState extends State<LiveTvGuideScreen> {
  String _query = '';
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode(debugLabel: 'TV Guide search');
  bool _isEditingSearch = false;
  bool _remoteTextEntry = false;
  bool get _tvKeyboardOpen => _isEditingSearch && _remoteTextEntry;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) context.read<LiveTvService>().ensureEpg();
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  void _openTvKeyboard() {
    if (_isEditingSearch) return;
    setState(() => _isEditingSearch = true);
  }

  void _closeTvKeyboard() {
    if (!_isEditingSearch) return;
    setState(() => _isEditingSearch = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocusNode.requestFocus();
    });
  }

  void _setSearchText(String value) {
    _searchController.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
    setState(() => _query = value);
  }

  void _submitTvSearch() {
    setState(() => _isEditingSearch = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocusNode.requestFocus();
    });
  }

  Future<void> _play(LiveChannel channel) async {
    final service = context.read<LiveTvService>();
    await service.recordRecent(channel);
    if (!mounted) return;
    _pushPlayer(channel);
  }

  void _pushPlayer(LiveChannel channel) {
    final service = context.read<LiveTvService>();
    final settings = context.read<SettingsService>();
    final channels = service.channels;
    final index = channels.indexWhere((item) => item.id == channel.id);
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => VideoPlayerScreen.fromUrl(
        url: channel.streamUrl,
        title: service.nowNext(channel).now == null
            ? channel.name
            : '${channel.name} · ${service.nowNext(channel).now!.title}',
        headers: {'User-Agent': 'Vyro/1.0', ...channel.headers},
        isLive: true,
        onPlayNext: index >= 0 && index < channels.length - 1
            ? () => _switchChannel(channels[index + 1])
            : null,
        onPlayPrevious: index > 0
            ? () => _switchChannel(channels[index - 1])
            : null,
        theme: CinePlayerTheme(
          autoPlay: settings.autoPlay,
          defaultSpeed: settings.playbackSpeed,
          subtitlesOn: false,
        ),
      ),
    ));
  }

  void _switchChannel(LiveChannel channel) {
    Navigator.of(context).pop();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _play(channel);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<LiveTvService>(
      builder: (context, service, _) {
        final channels = service.channels.where((channel) {
          if (_query.trim().isEmpty) return true;
          final q = _query.trim().toLowerCase();
          return channel.name.toLowerCase().contains(q) ||
              channel.groups.any((group) => group.toLowerCase().contains(q));
        }).toList();
        _remoteTextEntry = ScreenMetrics.of(context).couch || nativeTvDetected;
        final keyboardOpen = _tvKeyboardOpen;
        return PopScope(
          canPop: !keyboardOpen,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && keyboardOpen) _closeTvKeyboard();
          },
          child: Scaffold(
            backgroundColor: AppColors.background,
            appBar: AppBar(
              backgroundColor: AppColors.background,
              title: const Text('TV Guide'),
              actions: [
                TvButton(
                  onSelect: service.epgLoading ? null : service.ensureEpg,
                  enabled: !service.epgLoading,
                  semanticLabel: 'Refresh programme guide',
                  child: IconButton(
                    tooltip: 'Refresh programme guide',
                    onPressed: service.epgLoading ? null : service.ensureEpg,
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                ),
              ],
            ),
            body: Stack(
              children: [
                Positioned.fill(
                  child: ExcludeFocusTraversal(
                    excluding: keyboardOpen,
                    child: Column(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                          child: _remoteTextEntry
                              ? TvFocusable(
                                  focusNode: _searchFocusNode,
                                  semanticLabel: 'Find a channel',
                                  borderRadius: 12,
                                  onSelect: _openTvKeyboard,
                                  child: Material(
                                    color: AppColors.surfaceContainerHigh,
                                    borderRadius: BorderRadius.circular(12),
                                    child: InkWell(
                                      onTap: _openTvKeyboard,
                                      borderRadius: BorderRadius.circular(12),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 13,
                                        ),
                                        child: Row(
                                          children: [
                                            const Icon(
                                              Icons.search_rounded,
                                              color: AppColors.onSurfaceVariant,
                                            ),
                                            const SizedBox(width: 10),
                                            Expanded(
                                              child: Text(
                                                _query.isEmpty
                                                    ? 'Find a channel'
                                                    : _query,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: AppTheme.cardTitle.copyWith(
                                                  fontSize: 14,
                                                  color: _query.isEmpty
                                                      ? AppColors.onSurfaceDisabled
                                                      : AppColors.white,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                )
                              : TextField(
                                  controller: _searchController,
                                  onChanged: (value) =>
                                      setState(() => _query = value),
                                  style: AppTheme.cardTitle.copyWith(fontSize: 14),
                                  decoration: InputDecoration(
                                    hintText: 'Find a channel',
                                    prefixIcon:
                                        const Icon(Icons.search_rounded),
                                    filled: true,
                                    fillColor: AppColors.surfaceContainerHigh,
                                    isDense: true,
                                    border: OutlineInputBorder(
                                      borderRadius: BorderRadius.circular(12),
                                      borderSide: BorderSide.none,
                                    ),
                                  ),
                                ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(18, 0, 18, 10),
                          child: Row(
                            children: [
                              const SizedBox(
                                width: 116,
                                child: Text(
                                  'CHANNEL',
                                  style: TextStyle(
                                    color: AppColors.onSurfaceVariant,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 1.1,
                                  ),
                                ),
                              ),
                              const Expanded(
                                child: Text(
                                  'NOW',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: AppColors.emerald,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 1.1,
                                  ),
                                ),
                              ),
                              const Expanded(
                                child: Text(
                                  'UP NEXT',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: AppColors.onSurfaceVariant,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 1.1,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Expanded(
                          child: channels.isEmpty
                              ? Center(
                                  child: Text(
                                    service.isLoading
                                        ? 'Loading channels…'
                                        : 'No channels found.',
                                    style: AppTheme.metadata.copyWith(
                                      color: AppColors.onSurfaceVariant,
                                    ),
                                  ),
                                )
                              : ListView.separated(
                                  padding: const EdgeInsets.fromLTRB(
                                    16, 0, 16, 24,
                                  ),
                                  itemCount: channels.length,
                                  separatorBuilder: (_, __) =>
                                      const SizedBox(height: 8),
                                  itemBuilder: (_, index) {
                                    final channel = channels[index];
                                    final epg = service.nowNext(channel);
                                    return _GuideChannelRow(
                                      channel: channel,
                                      now: epg.now,
                                      next: epg.next,
                                      onTap: () => _play(channel),
                                    );
                                  },
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (keyboardOpen)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: TvKeyboard(
                      text: _searchController.text,
                      onCharacter: (value) =>
                          _setSearchText(_searchController.text + value),
                      onBackspace: () {
                        final value = _searchController.text;
                        if (value.isNotEmpty) {
                          _setSearchText(value.substring(0, value.length - 1));
                        }
                      },
                      onClear: () => _setSearchText(''),
                      onSubmit: _submitTvSearch,
                      onDismiss: _closeTvKeyboard,
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _GuideChannelRow extends StatelessWidget {
  const _GuideChannelRow({
    required this.channel,
    required this.now,
    required this.next,
    required this.onTap,
  });

  final LiveChannel channel;
  final EpgProgramme? now;
  final EpgProgramme? next;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final progress = now == null
        ? 0.0
        : DateTime.now().toUtc().difference(now!.start).inMilliseconds /
            now!.stop.difference(now!.start).inMilliseconds;
    final safeProgress = progress.isFinite ? progress.clamp(0.0, 1.0).toDouble() : 0.0;
    return TvFocusable(
      borderRadius: 12,
      semanticLabel: 'Play ${channel.name}',
      onSelect: onTap,
      child: Material(
        color: AppColors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            height: 104,
            child: Row(
              children: [
                SizedBox(
                  width: 116,
                  child: Padding(
                    padding: const EdgeInsets.all(10),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Expanded(
                          child: channel.logoUrl == null
                              ? const Icon(Icons.live_tv_rounded,
                                  color: AppColors.onSurfaceDisabled, size: 28)
                              : CachedNetworkImage(
                                  imageUrl: channel.logoUrl!,
                                  fit: BoxFit.contain,
                                  errorWidget: (_, __, ___) =>
                                      const Icon(Icons.live_tv_rounded,
                                          color: AppColors.onSurfaceDisabled),
                                ),
                        ),
                        const SizedBox(height: 4),
                        Text(channel.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTheme.badge),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: _ProgrammeTile(
                    programme: now,
                    emptyLabel: channel.groups.isEmpty
                        ? 'No programme information'
                        : channel.groups.first,
                    current: true,
                    progress: safeProgress,
                  ),
                ),
                Expanded(
                  child: _ProgrammeTile(
                    programme: next,
                    emptyLabel: 'No upcoming programme',
                    current: false,
                    progress: 0,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ProgrammeTile extends StatelessWidget {
  const _ProgrammeTile({
    required this.programme,
    required this.emptyLabel,
    required this.current,
    required this.progress,
  });

  final EpgProgramme? programme;
  final String emptyLabel;
  final bool current;
  final double progress;

  @override
  Widget build(BuildContext context) {
    final p = programme;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 8, horizontal: 3),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: current
            ? AppColors.emerald.withValues(alpha: 0.09)
            : AppColors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(9),
        border: current
            ? Border.all(color: AppColors.emerald.withValues(alpha: 0.3))
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            p == null ? emptyLabel : '${_time(p.start)} – ${_time(p.stop)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTheme.metadata.copyWith(
              color: current ? AppColors.emerald : AppColors.onSurfaceDisabled,
              fontSize: 10,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            p?.title ?? emptyLabel,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: AppTheme.cardTitle.copyWith(fontSize: 12),
          ),
          if (current && p != null) ...[
            const SizedBox(height: 7),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: progress,
                minHeight: 3,
                backgroundColor: AppColors.outlineVariant,
                color: AppColors.emerald,
              ),
            ),
          ],
        ],
      ),
    );
  }

  static String _time(DateTime date) {
    final local = date.toLocal();
    return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  }
}
