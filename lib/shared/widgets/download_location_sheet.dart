import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/services/download_engine.dart';
import '../../core/services/platform_media_channel.dart';
import '../../core/services/settings_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';

/// Opens a bottom sheet letting the user choose between:
/// - App's Folder (private app storage)
/// - Device Downloads (`/Download/Vyro`)
/// - Specified Folder (Android folder picker / custom writable path)
Future<void> showDownloadLocationSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: AppColors.surfaceContainerLow,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
    ),
    isScrollControlled: true,
    builder: (ctx) => const _DownloadLocationSheet(),
  );
}

class _DownloadLocationSheet extends StatefulWidget {
  const _DownloadLocationSheet();

  @override
  State<_DownloadLocationSheet> createState() => _DownloadLocationSheetState();
}

class _DownloadLocationSheetState extends State<_DownloadLocationSheet> {
  bool _picking = false;
  String? _statusMessage;

  Future<void> _pickCustomFolder(BuildContext context) async {
    final settings = context.read<SettingsService>();
    setState(() {
      _picking = true;
      _statusMessage = null;
    });

    try {
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        final picked = await PlatformMediaChannel.pickDownloadFolder();
        if (!context.mounted) return;
        if (picked != null) {
          settings.setCustomDownloadLocation(
            path: picked.writablePath,
            treeUri: picked.treeUri,
            label: picked.displayPath,
          );
          Navigator.pop(context);
          return;
        }
      }
      if (!context.mounted) return;
      await _promptManualPath(context, settings);
    } finally {
      if (mounted) {
        setState(() => _picking = false);
      }
    }
  }

  Future<void> _promptManualPath(
    BuildContext context,
    SettingsService settings,
  ) async {
    final controller = TextEditingController(
      text: settings.customDownloadPath.isNotEmpty
          ? settings.customDownloadPath
          : '',
    );
    final entered = await showDialog<String>(
      context: context,
      builder: (dlgCtx) => AlertDialog(
        backgroundColor: AppColors.surfaceContainerHigh,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: Text('Specified Folder Path', style: AppTheme.cardTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Enter a writable folder path where finished MP4 downloads will be saved.',
              style:
                  AppTheme.metadata.copyWith(color: AppColors.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              style: const TextStyle(color: Colors.white, fontSize: 13),
              decoration: InputDecoration(
                hintText: Platform.isWindows
                    ? r'C:\Users\Name\Videos\Vyro'
                    : '/storage/emulated/0/Movies/Vyro',
                hintStyle: TextStyle(
                  color: Colors.white.withValues(alpha: 0.35),
                  fontSize: 12,
                ),
                filled: true,
                fillColor: AppColors.surfaceContainerLow,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dlgCtx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dlgCtx, controller.text.trim()),
            child: const Text('Use Folder'),
          ),
        ],
      ),
    );
    controller.dispose();

    if (entered == null || entered.isEmpty || !mounted) return;
    final resolved = await DownloadEngine.resolveStorageTarget(
      DownloadStorageTarget(
        mode: DownloadStorageMode.customFolder,
        customPath: entered,
      ),
    );
    if (!mounted) return;
    if (resolved.baseDir == entered) {
      settings.setCustomDownloadLocation(
        path: entered,
        treeUri: null,
        label: entered,
      );
      if (context.mounted) Navigator.pop(context);
    } else {
      setState(() {
        _statusMessage =
            'Folder is not directly writable ($entered). Try picking via the system folder picker.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsService>();
    final mode = settings.downloadStorageMode;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                margin: const EdgeInsets.only(bottom: 14),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Row(
              children: [
                const Icon(Icons.folder_copy_rounded,
                    color: AppColors.primaryLight, size: 20),
                const SizedBox(width: 10),
                Text(
                  'Download Save Location',
                  style: AppTheme.cardTitle.copyWith(fontSize: 17),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Choose whether offline MP4 videos save inside the app’s private folder or a specified folder on your device.',
              style: AppTheme.metadata.copyWith(
                fontSize: 12,
                color: AppColors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            _LocationOptionTile(
              icon: Icons.folder_special_rounded,
              title: "App's Folder",
              subtitle: 'Private app storage (no storage permissions required)',
              selected: mode == DownloadStorageMode.appFolder,
              onTap: () {
                settings.setDownloadStorageMode(DownloadStorageMode.appFolder);
                Navigator.pop(context);
              },
            ),
            const SizedBox(height: 8),
            _LocationOptionTile(
              icon: Icons.download_for_offline_rounded,
              title: 'Downloads Folder',
              subtitle: 'Public /Download/Vyro folder (visible in Files app)',
              selected: mode == DownloadStorageMode.downloadsFolder,
              onTap: () {
                settings.setDownloadStorageMode(
                    DownloadStorageMode.downloadsFolder);
                Navigator.pop(context);
              },
            ),
            const SizedBox(height: 8),
            _LocationOptionTile(
              icon: Icons.create_new_folder_rounded,
              title: 'Specified Folder',
              subtitle: settings.customDownloadLabel.isNotEmpty
                  ? settings.customDownloadLabel
                  : 'Pick any custom folder or SD card directory',
              selected: mode == DownloadStorageMode.customFolder,
              trailing: _picking
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : TextButton(
                      onPressed: () => _pickCustomFolder(context),
                      child: Text(
                        mode == DownloadStorageMode.customFolder
                            ? 'Change'
                            : 'Choose',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
              onTap: () => _pickCustomFolder(context),
            ),
            if (_statusMessage != null) ...[
              const SizedBox(height: 12),
              Text(
                _statusMessage!,
                style: AppTheme.metadata.copyWith(
                  color: AppColors.error,
                  fontSize: 11.5,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _LocationOptionTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final Widget? trailing;
  final VoidCallback onTap;

  const _LocationOptionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    this.trailing,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: selected
              ? AppColors.primary.withValues(alpha: 0.14)
              : AppColors.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected
                ? AppColors.primaryLight.withValues(alpha: 0.65)
                : Colors.white.withValues(alpha: 0.06),
          ),
        ),
        child: Row(
          children: [
            Icon(
              icon,
              size: 20,
              color:
                  selected ? AppColors.primaryLight : AppColors.onSurfaceVariant,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: AppTheme.cardTitle.copyWith(fontSize: 14),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTheme.metadata.copyWith(
                      fontSize: 11.5,
                      color: AppColors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            if (trailing != null)
              trailing!
            else
              Icon(
                selected
                    ? Icons.check_circle_rounded
                    : Icons.circle_outlined,
                size: 20,
                color: selected
                    ? AppColors.primaryLight
                    : AppColors.onSurfaceVariant,
              ),
          ],
        ),
      ),
    );
  }
}
