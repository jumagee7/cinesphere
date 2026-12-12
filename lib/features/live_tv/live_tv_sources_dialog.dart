import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/models/live_channel.dart';
import '../../core/services/live_tv_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../shared/widgets/tv_focus.dart';

/// Manage live TV playlists: built-in sources can be toggled, custom M3U
/// URLs can be added and removed.
Future<void> showLiveTvSourcesDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (_) => const _LiveTvSourcesDialog(),
  );
}

class _LiveTvSourcesDialog extends StatefulWidget {
  const _LiveTvSourcesDialog();

  @override
  State<_LiveTvSourcesDialog> createState() => _LiveTvSourcesDialogState();
}

class _LiveTvSourcesDialogState extends State<_LiveTvSourcesDialog> {
  final _nameController = TextEditingController();
  final _urlController = TextEditingController();
  bool _adding = false;

  @override
  void dispose() {
    _nameController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<LiveTvService>(
      builder: (context, svc, _) {
        return AlertDialog(
          backgroundColor: AppColors.surfaceContainerLow,
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20)),
          title: Row(
            children: [
              const Icon(Icons.playlist_play_rounded,
                  color: AppColors.emerald),
              const SizedBox(width: 10),
              Text('TV Playlists', style: AppTheme.cardTitle),
            ],
          ),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ...svc.sources.map((s) => _sourceTile(svc, s)),
                  const SizedBox(height: 12),
                  if (_adding) _addForm(svc) else _addButton(),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Done'),
            ),
          ],
        );
      },
    );
  }

  Widget _sourceTile(LiveTvService svc, LiveSource source) {
    final count = svc.channels.where((c) => c.sourceId == source.id).length;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: AppColors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(source.name, style: AppTheme.cardTitle),
                Text(
                  source.isBuiltIn
                      ? '${count == 0 ? 'Loading…' : '$count channels'} · built-in'
                      : count == 0
                          ? 'No channels'
                          : '$count channels',
                  style: AppTheme.metadata.copyWith(
                    color: AppColors.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          if (!source.isBuiltIn)
            IconButton(
              tooltip: 'Remove',
              icon: const Icon(Icons.delete_outline_rounded,
                  color: AppColors.onSurfaceVariant, size: 20),
              onPressed: () => svc.removeSource(source.id),
            ),
          Switch(
            value: source.enabled,
            activeThumbColor: AppColors.emerald,
            onChanged: (v) => svc.setSourceEnabled(source.id, v),
          ),
        ],
      ),
    );
  }

  Widget _addButton() {
    return TvFocusable(
      onSelect: () => setState(() => _adding = true),
      child: OutlinedButton.icon(
        onPressed: () => setState(() => _adding = true),
        icon: const Icon(Icons.add_rounded, size: 18),
        label: const Text('Add M3U playlist'),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.emerald,
          side: const BorderSide(color: AppColors.emerald),
        ),
      ),
    );
  }

  Widget _addForm(LiveTvService svc) {
    final valid = _urlController.text.trim().startsWith('http');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _nameController,
          decoration: const InputDecoration(
            labelText: 'Name (optional)',
            isDense: true,
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _urlController,
          decoration: const InputDecoration(
            labelText: 'M3U playlist URL',
            hintText: 'https://example.com/playlist.m3u',
            isDense: true,
          ),
          keyboardType: TextInputType.url,
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            TvFocusable(
              onSelect: valid
                  ? () async {
                      HapticFeedback.selectionClick();
                      await svc.addSource(
                        _nameController.text,
                        _urlController.text,
                      );
                      if (mounted) {
                        setState(() {
                          _adding = false;
                          _nameController.clear();
                          _urlController.clear();
                        });
                      }
                    }
                  : null,
              enabled: valid,
              child: FilledButton(
                onPressed: valid
                    ? () async {
                        await svc.addSource(
                          _nameController.text,
                          _urlController.text,
                        );
                        if (mounted) {
                          setState(() {
                            _adding = false;
                            _nameController.clear();
                            _urlController.clear();
                          });
                        }
                      }
                    : null,
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.emerald,
                  foregroundColor: AppColors.onPrimary,
                ),
                child: const Text('Add'),
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: () => setState(() => _adding = false),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ],
    );
  }
}
