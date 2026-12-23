import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/device_video_file.dart';
import 'diagnostic_service.dart';

/// Platform channel wrapper for native Android multimedia features (PiP, TrafficStats, Video Preview scrubbing).
class PlatformMediaChannel {
  static const MethodChannel _previewChannel =
      MethodChannel('cinesphere/video_preview');
  static const MethodChannel _statsChannel = MethodChannel('cinesphere/stats');
  static const MethodChannel _pipChannel = MethodChannel('pip_channel');

  /// Fetches a scrubbing preview thumbnail for a given video path and timestamp.
  static Future<Uint8List?> getVideoThumbnail({
    required String videoPath,
    required int timeMs,
    int width = 180,
    int height = 100,
    Map<String, String>? headers,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return null;
    }
    try {
      final res =
          await _previewChannel.invokeMethod<Uint8List>('getVideoThumbnail', {
        'videoPath': videoPath,
        'timeMs': timeMs,
        'width': width,
        'height': height,
        'headers': headers,
      });
      return res;
    } catch (_) {
      return null;
    }
  }

  /// Fetches real-time download/stream bandwidth in bytes per second via Android TrafficStats.
  static Future<int> getNetworkSpeed() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return 0;
    }
    try {
      final res = await _statsChannel.invokeMethod<num>('getNetworkSpeed');
      return res?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// Enters Picture-in-Picture mode on Android (API 26+) with remote media actions.
  static Future<bool> enterPip(
      {bool isPlaying = true, bool enablePip = true}) async {
    if (kIsWeb ||
        defaultTargetPlatform != TargetPlatform.android ||
        !enablePip) {
      return false;
    }
    try {
      final res = await _pipChannel
          .invokeMethod<bool>('enterPip', {'isPlaying': isPlaying});
      return res ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> Function(String action)? _actionHandler;
  static ValueChanged<bool>? _modeHandler;

  /// Registers Dart handlers for PiP window remote controls (play / pause /
  /// rewind / forward) and for activity PiP mode changes.
  static void listen({
    required Future<void> Function(String action) onAction,
    ValueChanged<bool>? onModeChanged,
  }) {
    _actionHandler = onAction;
    _modeHandler = onModeChanged;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    _pipChannel.setMethodCallHandler((call) async {
      if (call.method == 'pipModeChanged') {
        final args = call.arguments;
        final isInPip = args is Map && args['isInPip'] == true;
        _modeHandler?.call(isInPip);
      } else {
        await _actionHandler?.call(call.method);
      }
    });
  }

  /// Removes the PiP handlers. Safe to call when nothing was registered.
  static void stopListening() {
    _actionHandler = null;
    _modeHandler = null;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    _pipChannel.setMethodCallHandler(null);
  }

  /// Whether the activity is currently showing in a PiP window.
  static Future<bool> isInPip() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return false;
    }
    try {
      final res = await _pipChannel.invokeMethod<bool>('isInPip');
      return res ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Checks if Picture-in-Picture is supported on the current device.
  static Future<bool> isPipSupported() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return false;
    }
    try {
      final res = await _pipChannel.invokeMethod<bool>('isPipSupported');
      return res ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Updates current playback state for PiP notification controls.
  static Future<void> updatePipPlayState({required bool isPlaying}) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    try {
      await _pipChannel
          .invokeMethod('updatePlayState', {'isPlaying': isPlaying});
    } catch (_) {}
  }

  /// Toggles automatic PiP entry when the user navigates away from the player.
  static Future<void> setAutoPip(
      {required bool enable, bool enablePip = true}) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    try {
      await _pipChannel
          .invokeMethod('setAutoPip', {'enable': enable && enablePip});
    } catch (_) {}
  }

  static const MethodChannel _muxChannel =
      MethodChannel('cinesphere/media_mux');
  static const EventChannel _muxProgressChannel =
      EventChannel('cinesphere/media_mux_progress');
  static const MethodChannel _storageChannel =
      MethodChannel('cinesphere/storage');

  static Future<int> getAndroidSdkInt() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      throw UnsupportedError(
          'Android SDK information is only available on Android.');
    }
    final sdkInt = await _storageChannel.invokeMethod<num>('getAndroidSdkInt');
    if (sdkInt == null) {
      throw StateError('Android did not return its SDK version.');
    }
    return sdkInt.toInt();
  }

  /// Copies a shared-storage content URI into app cache so the LAN Cast
  /// bridge can serve it with byte-range support.
  static Future<String?> copyContentUriToCache(String contentUri) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return null;
    }
    try {
      return await _storageChannel.invokeMethod<String>(
        'copyContentUriToCache',
        {'uri': contentUri},
      );
    } catch (_) {
      return null;
    }
  }

  /// Lists video files indexed under the shared Downloads folder.
  static Future<List<DeviceVideoFile>> scanDownloadsVideos() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      throw UnsupportedError(
          'Device Downloads scanning is only available on Android.');
    }

    final entries =
        await _storageChannel.invokeListMethod<Object?>('scanDownloadsVideos');
    return (entries ?? const <Object?>[]).map((entry) {
      if (entry is! Map) {
        throw const FormatException(
            'Invalid video entry returned by MediaStore');
      }
      return DeviceVideoFile.fromMap(Map<Object?, Object?>.from(entry));
    }).toList(growable: false);
  }

  /// Remuxes locally staged HLS media into MP4 with the Android FFmpegKitNext
  /// engine. Video/audio are stream-copied when their codecs are MP4-compatible.
  static Future<bool> muxTsToMp4({
    required String videoPath,
    String? audioPath,
    required String outputPath,
    List<String>? videoSegments,
    List<String>? audioSegments,
    int? expectedDurationMs,
    void Function(double progress)? onProgress,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return false;
    }
    StreamSubscription<dynamic>? progressSub;
    if (onProgress != null) {
      try {
        progressSub = _muxProgressChannel.receiveBroadcastStream().listen(
          (event) {
            if (event is num) {
              onProgress(event.toDouble().clamp(0.0, 1.0));
            }
          },
        );
      } catch (_) {}
    }
    try {
      final res = await _muxChannel.invokeMethod<bool>('muxTsToMp4', {
        'videoPath': videoPath,
        'audioPath': audioPath,
        'outputPath': outputPath,
        if (videoSegments != null && videoSegments.isNotEmpty)
          'videoSegments': videoSegments,
        if (audioSegments != null && audioSegments.isNotEmpty)
          'audioSegments': audioSegments,
        if (expectedDurationMs != null && expectedDurationMs > 0)
          'expectedDurationMs': expectedDurationMs,
      });
      return res ?? false;
    } catch (error, stackTrace) {
      DiagnosticService.instance.error(
        'PlatformMediaChannel',
        'Native Android MP4 remux call failed.',
        error,
        stackTrace,
      );
      return false;
    } finally {
      await progressSub?.cancel();
    }
  }

  /// Opens the Android folder picker (`ACTION_OPEN_DOCUMENT_TREE`) so the user
  /// can choose any folder for saved MP4 downloads.
  static Future<({String? treeUri, String displayPath, String? writablePath})?>
      pickDownloadFolder() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return null;
    }
    try {
      final raw = await _storageChannel
          .invokeMapMethod<String, dynamic>('pickDownloadFolder');
      if (raw == null) return null;
      final treeUri = (raw['treeUri'] as String?)?.trim();
      final displayPath =
          (raw['displayPath'] as String?)?.trim() ?? 'Selected Folder';
      final writablePath = (raw['writablePath'] as String?)?.trim();
      return (
        treeUri: (treeUri != null && treeUri.isNotEmpty) ? treeUri : null,
        displayPath: displayPath,
        writablePath: (writablePath != null && writablePath.isNotEmpty)
            ? writablePath
            : null,
      );
    } catch (_) {
      return null;
    }
  }

  /// Streams a finished local file into a persisted SAF [treeUri] folder tree
  /// and deletes [localPath] once written. Returns the document `content://` URI.
  static Future<String?> exportFileToSafTree({
    required String localPath,
    required String treeUri,
    required List<String> subfolders,
    required String fileName,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return null;
    }
    try {
      return await _storageChannel.invokeMethod<String>('exportFileToTree', {
        'localPath': localPath,
        'treeUri': treeUri,
        'subfolders': subfolders,
        'fileName': fileName,
      });
    } catch (_) {
      return null;
    }
  }

  /// Copies an MP4 into the public `Download/Vyro` collection without moving
  /// or deleting its private source file.
  static Future<String> exportMp4ToDownloads({
    required String sourcePath,
    required String fileName,
    List<String> subfolders = const [],
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      throw UnsupportedError('MP4 export is only available on Android.');
    }
    final uri = await _storageChannel.invokeMethod<String>(
      'exportMp4ToDownloads',
      {
        'sourcePath': sourcePath,
        'fileName': fileName,
        'subfolders': subfolders,
      },
    );
    if (uri == null || uri.isEmpty) {
      throw StateError('Android did not return the exported MP4 location.');
    }
    return uri;
  }

  /// Deletes an exported SAF `content://` document.
  static Future<bool> deleteSafUri(String uri) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return false;
    }
    try {
      final res = await _storageChannel
          .invokeMethod<bool>('deleteSafUri', {'uri': uri});
      return res ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Returns the byte length of a SAF `content://` document.
  static Future<int> getSafFileSize(String uri) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return 0;
    }
    try {
      final res = await _storageChannel
          .invokeMethod<num>('getSafFileSize', {'uri': uri});
      return res?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }
}
