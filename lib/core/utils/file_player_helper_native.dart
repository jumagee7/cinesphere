import 'dart:io';
import 'package:video_player/video_player.dart';

String normalizeLocalFilePath(String path) {
  if (path.startsWith('file://')) {
    try {
      return Uri.parse(path).toFilePath();
    } catch (_) {}
  }
  return path;
}

bool isLocalMediaReadable(String path) {
  try {
    if (path.startsWith('content://')) return true;
    return File(normalizeLocalFilePath(path)).existsSync();
  } catch (_) {
    return false;
  }
}

VideoPlayerController? createLocalFilePlayerController(String path) {
  try {
    if (path.startsWith('content://')) {
      return VideoPlayerController.contentUri(Uri.parse(path));
    }
    final normalized = normalizeLocalFilePath(path);
    // Segmented HLS playlists (.m3u8) need HTTP + VideoFormat.hls via
    // StreamProxyService.startLocalMedia rather than raw VideoPlayerController.file.
    if (normalized.toLowerCase().endsWith('.m3u8')) {
      return null;
    }
    final file = File(normalized);
    if (file.existsSync()) {
      return VideoPlayerController.file(file);
    }
  } catch (_) {}
  return null;
}
