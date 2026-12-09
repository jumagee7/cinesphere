import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';

import '../models/device_video_file.dart';
import 'media_delivery_service.dart';
import 'platform_media_channel.dart';

class DeviceDownloadsService {
  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<List<DeviceVideoFile>> scanDownloads() async {
    if (!isSupported) {
      throw UnsupportedError(
          'Device Downloads scanning is only available on Android.');
    }

    final sdkInt = await PlatformMediaChannel.getAndroidSdkInt();
    final permission =
        await (sdkInt >= 33 ? Permission.videos : Permission.storage).request();
    if (!permission.isGranted && !permission.isLimited) {
      throw DeviceDownloadsPermissionException(
        permanentlyDenied: permission.isPermanentlyDenied,
      );
    }

    return PlatformMediaChannel.scanDownloadsVideos();
  }

  static String? contentUriForPath(
    String? path,
    Iterable<DeviceVideoFile> files,
  ) {
    if (path == null || path.isEmpty || path.startsWith('content://')) {
      return null;
    }

    final normalized = path
        .replaceAll('\\', '/')
        .replaceFirst(RegExp(r'^file:/+'), '/')
        .toLowerCase();
    if (RegExp(r'/android/(?:data|media|obb)/').hasMatch(normalized)) {
      return null;
    }

    for (final file in files) {
      final relativePath = file.relativePath
          .replaceAll('\\', '/')
          .replaceAll(RegExp(r'^/+'), '')
          .toLowerCase();
      final suffix = '$relativePath${file.displayName.toLowerCase()}';
      if (normalized.endsWith('/$suffix')) return file.uri;
    }
    return null;
  }

  static DownloadItem toDownloadItem(DeviceVideoFile file) {
    final baseName = file.displayName.replaceFirst(RegExp(r'\.[^.]+$'), '');
    final pathParts = file.relativePath
        .split(RegExp(r'[/\\]+'))
        .where((part) => part.isNotEmpty)
        .toList();
    final seriesIndex =
        pathParts.indexWhere((part) => part.toLowerCase() == 'series');
    final seasonFolderIndex = pathParts.indexWhere(
      (part) => RegExp(r'^season\s+\d+$', caseSensitive: false).hasMatch(part),
    );
    final seasonFolder = seasonFolderIndex < 0
        ? null
        : RegExp(r'\d+').firstMatch(pathParts[seasonFolderIndex])?.group(0);
    final filenameEpisode = RegExp(
      r'^(.+?)[\s._-]+S(\d{1,2})E(\d{1,3})(?:[\s._-]+(.*))?$',
      caseSensitive: false,
    ).firstMatch(baseName);

    String? seriesName;
    if (seriesIndex >= 0 && seriesIndex + 1 < pathParts.length) {
      seriesName = pathParts[seriesIndex + 1];
    } else if (seasonFolderIndex > 0) {
      seriesName = pathParts[seasonFolderIndex - 1];
    } else {
      seriesName = filenameEpisode?.group(1);
    }

    final season =
        int.tryParse(seasonFolder ?? filenameEpisode?.group(2) ?? '');
    final episode = int.tryParse(filenameEpisode?.group(3) ?? '');
    final episodeTitle = filenameEpisode?.group(4)?.replaceAll(
          RegExp(r'^[\s._-]+'),
          '',
        );
    final isEpisode = seriesName != null && season != null && episode != null;
    final title = isEpisode
        ? '$seriesName • S${season.toString().padLeft(2, '0')}E${episode.toString().padLeft(2, '0')}${episodeTitle == null || episodeTitle.isEmpty ? '' : ' • $episodeTitle'}'
        : baseName;
    final sizeMb = file.sizeBytes <= 0
        ? 0
        : ((file.sizeBytes + 1024 * 1024 - 1) ~/ (1024 * 1024));

    return DownloadItem(
      id: 'device_${file.id}',
      movieId: 'device_${file.id}',
      title: title,
      imageUrl: '',
      genre: 'Device Downloads',
      duration: _formatDuration(file.durationMs),
      badge: file.displayName.toLowerCase().endsWith('.mp4') ? 'MP4' : 'VIDEO',
      status: DownloadStatus.completed,
      progress: 1,
      size: _formatSize(file.sizeBytes),
      sizeMb: sizeMb,
      season: isEpisode ? season : null,
      episode: isEpisode ? episode : null,
      seriesName: isEpisode ? seriesName : null,
      episodeTitle: isEpisode ? (episodeTitle ?? '') : null,
    );
  }

  static String _formatSize(int bytes) {
    if (bytes <= 0) return 'Size unavailable';
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(0)} MB';
    }
    return '${(bytes / 1024).toStringAsFixed(0)} KB';
  }

  static String _formatDuration(int durationMs) {
    if (durationMs <= 0) return 'Unknown duration';
    final minutes = durationMs ~/ Duration.millisecondsPerMinute;
    final hours = minutes ~/ 60;
    final remainingMinutes = minutes % 60;
    return hours > 0 ? '${hours}h ${remainingMinutes}m' : '${minutes}m';
  }
}

class DeviceDownloadsPermissionException implements Exception {
  final bool permanentlyDenied;

  const DeviceDownloadsPermissionException({required this.permanentlyDenied});

  @override
  String toString() => 'Video library permission was not granted';
}
