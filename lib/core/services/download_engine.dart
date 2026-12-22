import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform, Directory, File, HttpStatus;
import 'dart:isolate';
import 'dart:math' show min;
import 'package:dio/dio.dart' as dio_pkg;
import 'package:encrypt/encrypt.dart' as encrypt_pkg;
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'bingeapi_resolver_service.dart';
import 'diagnostic_service.dart';
import 'download_dir_native.dart' if (dart.library.html) 'download_dir_web.dart'
    as download_dir;
import 'os_notifications.dart';
import 'platform_media_channel.dart';
import 'settings_service.dart';
import 'stream_resolver_service.dart';

/// Represents a download progress update with speed, byte counters, and formatted strings.
class DownloadProgressUpdate {
  final String id;
  final double progress; // 0.0 to 1.0
  final int receivedBytes;
  final int totalBytes;
  final int speedBytesPerSec;
  final String speedFormatted;
  final String sizeFormatted;

  const DownloadProgressUpdate({
    required this.id,
    required this.progress,
    required this.receivedBytes,
    required this.totalBytes,
    required this.speedBytesPerSec,
    required this.speedFormatted,
    required this.sizeFormatted,
  });

  int get percentage => (progress * 100).round().clamp(0, 100);
}

/// Target storage configuration resolved from [SettingsService].
class DownloadStorageTarget {
  final DownloadStorageMode mode;
  final String customPath;
  final String customTreeUri;

  const DownloadStorageTarget({
    this.mode = DownloadStorageMode.appFolder,
    this.customPath = '',
    this.customTreeUri = '',
  });
}

/// Engine responsible for the physical download transfer of media bytes to storage,
/// tracking download progress, drawing progress on UI, and dispatching native notifications.
class DownloadEngine {
  static String _sanitizeName(String name) {
    final clean = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), ' ').trim();
    return clean.replaceAll(RegExp(r'\s+'), ' ');
  }

  /// App-private managed storage folder (always writable on all Android versions
  /// without external storage permissions).
  static Future<String> getAppDownloadBaseDir() async {
    if (kIsWeb) return '__web__';
    if (!kIsWeb && Platform.isAndroid) {
      try {
        final extDirs = await getExternalStorageDirectories(
            type: StorageDirectory.downloads);
        if (extDirs != null && extDirs.isNotEmpty) {
          final cineDir = Directory('${extDirs.first.path}/Vyro');
          if (_ensureWritable(cineDir)) return cineDir.path;
        }
      } catch (_) {}
    }

    final docDir = await getApplicationDocumentsDirectory();
    final cineDir = Directory('${docDir.path}/Vyro');
    if (!cineDir.existsSync()) {
      cineDir.createSync(recursive: true);
    }
    return cineDir.path;
  }

  /// Resolves the active base directory (and optional SAF tree URI when scoped
  /// storage requires native document export) for [target].
  static Future<({String baseDir, String? safTreeUri})> resolveStorageTarget(
      DownloadStorageTarget target) async {
    if (kIsWeb) return (baseDir: '__web__', safTreeUri: null);

    switch (target.mode) {
      case DownloadStorageMode.appFolder:
        return (baseDir: await getAppDownloadBaseDir(), safTreeUri: null);
      case DownloadStorageMode.downloadsFolder:
        return (baseDir: await getPublicDownloadBaseDir(), safTreeUri: null);
      case DownloadStorageMode.customFolder:
        final custom = target.customPath.trim();
        if (custom.isNotEmpty && _ensureWritable(Directory(custom))) {
          return (baseDir: custom, safTreeUri: null);
        }
        final treeUri = target.customTreeUri.trim();
        if (treeUri.isNotEmpty) {
          return (baseDir: await getAppDownloadBaseDir(), safTreeUri: treeUri);
        }
        _dlog(
            '⚠️ Custom download folder unavailable — falling back to app storage');
        return (baseDir: await getAppDownloadBaseDir(), safTreeUri: null);
    }
  }

  /// Resolves the public base download directory where other apps and file managers can access media.
  static Future<String> getPublicDownloadBaseDir() async {
    if (kIsWeb) return '__web__';
    if (!kIsWeb && Platform.isAndroid) {
      final publicDownload = Directory('/storage/emulated/0/Download');
      if (publicDownload.existsSync()) {
        final cineDir = Directory('${publicDownload.path}/Vyro');
        if (_ensureWritable(cineDir)) return cineDir.path;
        _dlog('⚠️ Shared Downloads folder is not writable — using app storage');
      }
      try {
        final extDirs = await getExternalStorageDirectories(
            type: StorageDirectory.downloads);
        if (extDirs != null && extDirs.isNotEmpty) {
          final cineDir = Directory('${extDirs.first.path}/Vyro');
          if (_ensureWritable(cineDir)) return cineDir.path;
        }
      } catch (_) {}
    }

    try {
      final dlDir = await getDownloadsDirectory();
      if (dlDir != null) {
        final cineDir = Directory('${dlDir.path}/Vyro');
        if (_ensureWritable(cineDir)) return cineDir.path;
      }
    } catch (_) {}

    final docDir = await getApplicationDocumentsDirectory();
    final cineDir = Directory('${docDir.path}/Vyro');
    if (!cineDir.existsSync()) {
      cineDir.createSync(recursive: true);
    }
    return cineDir.path;
  }

  /// Creates [dir] and proves a file can actually be written inside it.
  /// Scoped storage can make the shared Downloads folder exist yet reject
  /// writes, which would otherwise surface as an opaque failed download.
  static bool _ensureWritable(Directory dir) {
    try {
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final probe = File('${dir.path}/.cine_write_probe');
      probe.writeAsStringSync('ok');
      probe.deleteSync();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Resolves the local absolute filesystem path for a download item.
  /// Mirrors the in-app Downloads browser:
  /// - Movies: /Vyro/Movies/<Movie Title>.mp4
  /// - Series: /Vyro/Series/<Series Title>/Season <X>/<Series Title> - S01E02 - <Episode Title>.mp4
  static Future<String> resolveDownloadPath(
    String id, {
    String? title,
    String? seriesName,
    int? season,
    int? episode,
    String? episodeTitle,
    DownloadStorageTarget storageTarget = const DownloadStorageTarget(),
  }) async {
    if (kIsWeb) return '__web__/$id.mp4';
    final resolved = await resolveStorageTarget(storageTarget);
    return downloadPathIn(
      resolved.baseDir,
      id: id,
      title: title,
      seriesName: seriesName,
      season: season,
      episode: episode,
      episodeTitle: episodeTitle,
    );
  }

  /// Path layout for a finished download under [baseDir]. Exposed so the
  /// Movies/Series tree can be asserted without touching the real disk.
  @visibleForTesting
  static String downloadPathIn(
    String baseDir, {
    required String id,
    String? title,
    String? seriesName,
    int? season,
    int? episode,
    String? episodeTitle,
  }) {
    if (season != null && episode != null) {
      final names = _episodeNames(
        title: title,
        seriesName: seriesName,
        season: season,
        episode: episode,
        episodeTitle: episodeTitle,
      );
      return '$baseDir/Series/${names.series}/${names.season}/'
          '${names.base}.mp4';
    }
    final mName = _movieName(id: id, title: title);
    return '$baseDir/Movies/$mName.mp4';
  }

  static String downloadMp4FileName({
    required String id,
    String? title,
    String? seriesName,
    int? season,
    int? episode,
    String? episodeTitle,
  }) {
    if (season != null && episode != null) {
      return '${_episodeNames(
        title: title,
        seriesName: seriesName,
        season: season,
        episode: episode,
        episodeTitle: episodeTitle,
      ).base}.mp4';
    }
    return '${_movieName(id: id, title: title)}.mp4';
  }

  /// Resolves the local directory for an offline HLS playlist and its segments.
  /// Final files land in the same Movies/Series tree; the staging folder only
  /// survives when a stream cannot be folded into a single playable file.
  static Future<String> resolveHlsDownloadDir(
    String id, {
    String? title,
    String? seriesName,
    int? season,
    int? episode,
    String? episodeTitle,
    DownloadStorageTarget storageTarget = const DownloadStorageTarget(),
  }) async {
    if (kIsWeb) return '__web__/$id';
    final resolved = await resolveStorageTarget(storageTarget);
    return hlsStagingDirIn(
      resolved.baseDir,
      id: id,
      title: title,
      seriesName: seriesName,
      season: season,
      episode: episode,
      episodeTitle: episodeTitle,
    );
  }

  /// Staging folder layout under [baseDir]. Episodes stage beside their final
  /// file; movies stage in a hidden folder so a failed fold never leaves a
  /// stray movie directory in the flat Movies list.
  @visibleForTesting
  static String hlsStagingDirIn(
    String baseDir, {
    required String id,
    String? title,
    String? seriesName,
    int? season,
    int? episode,
    String? episodeTitle,
  }) {
    if (season != null && episode != null) {
      final names = _episodeNames(
        title: title,
        seriesName: seriesName,
        season: season,
        episode: episode,
        episodeTitle: episodeTitle,
      );
      return '$baseDir/Series/${names.series}/${names.season}/${names.base}';
    }
    final mName = _movieName(id: id, title: title);
    return '$baseDir/.staging/$mName';
  }

  static String _movieName({required String id, String? title}) =>
      _sanitizeName(title != null && title.isNotEmpty ? title : id);

  static ({String series, String season, String base}) _episodeNames({
    required String? title,
    required String? seriesName,
    required int season,
    required int episode,
    required String? episodeTitle,
  }) {
    final sName = _sanitizeName(
      (seriesName != null && seriesName.isNotEmpty)
          ? seriesName
          : (title != null ? title.split(' • ').first : 'Series'),
    );
    final epNum = episode.toString().padLeft(2, '0');
    final sNum = season.toString().padLeft(2, '0');
    final epName = (episodeTitle != null && episodeTitle.isNotEmpty)
        ? ' - ${_sanitizeName(episodeTitle)}'
        : '';
    return (
      series: sName,
      season: 'Season $season',
      base: '$sName - S${sNum}E$epNum$epName',
    );
  }

  /// Ensures the destination folder exists on disk.
  static Future<void> ensureDownloadDir(String savePath) async {
    await download_dir.createDownloadDir(savePath);
    _dlog('📁 download dir ensured for: $savePath');
  }

  /// Transfers a direct stream or file to disk with live progress, speed calculation,
  /// UI drawing callbacks, and native system notification updates.
  static Future<void> executeDownloadWithProgress({
    required String id,
    required String title,
    required String streamUrl,
    required String savePath,
    required Map<String, String>? headers,
    required void Function(DownloadProgressUpdate update) onProgress,
    required bool Function() isCancelledOrPaused,
    bool showNotification = true,
  }) async {
    if (kIsWeb) {
      throw Exception('Downloads are not supported on web.');
    }

    await ensureDownloadDir(savePath);

    int lastReceived = 0;
    int lastTimestamp = DateTime.now().millisecondsSinceEpoch;
    int speedBytesPerSec = 0;
    int lastProgressTime = 0;
    int lastNotificationTime = 0;
    int lastNotificationPct = -1;

    final dioClient = dio_pkg.Dio();
    try {
      await dioClient.download(
        streamUrl,
        savePath,
        onReceiveProgress: (received, total) {
          if (isCancelledOrPaused()) {
            dioClient.close(force: true);
            OsNotifications.cancelDownload(id);
            return;
          }

          final now = DateTime.now().millisecondsSinceEpoch;
          final isDone = total > 0 && received >= total;
          // Emit at most every ~400ms so Dio socket chunks do not rebuild the
          // entire UI widget tree hundreds of times per second.
          if (!isDone && now - lastProgressTime < 400) return;
          lastProgressTime = now;

          final timeDelta = now - lastTimestamp;
          if (timeDelta >= 400) {
            final bytesDelta = received - lastReceived;
            if (bytesDelta >= 0 && timeDelta > 0) {
              speedBytesPerSec = (bytesDelta * 1000 ~/ timeDelta);
            }
            lastReceived = received;
            lastTimestamp = now;
          }

          final pct = total > 0 ? (received / total).clamp(0.0, 1.0) : 0.0;
          final pctInt = (pct * 100).round();
          final speedStr = _formatSpeed(speedBytesPerSec);
          final sizeStr = _formatTransferSize(received, total);

          final update = DownloadProgressUpdate(
            id: id,
            progress: pct,
            receivedBytes: received,
            totalBytes: total,
            speedBytesPerSec: speedBytesPerSec,
            speedFormatted: speedStr,
            sizeFormatted: sizeStr,
          );

          // 1. Draw progress onto the UI via callback
          onProgress(update);

          // 2. Update Android notification progress bar (throttled)
          if (showNotification &&
              (now - lastNotificationTime >= 750 ||
                  (pctInt - lastNotificationPct).abs() >= 2)) {
            lastNotificationTime = now;
            lastNotificationPct = pctInt;
            final body = speedStr.isNotEmpty
                ? '$pctInt% • $speedStr • $sizeStr'
                : '$pctInt% • $sizeStr';
            OsNotifications.showDownloadProgress(
              key: id,
              title: title,
              progress: pctInt,
              body: body,
            );
          }
        },
        options: dio_pkg.Options(
          headers: headers,
          receiveTimeout: const Duration(minutes: 60),
          sendTimeout: const Duration(seconds: 30),
        ),
      );

      if (!isCancelledOrPaused()) {
        await _assertNotHtmlFile(savePath);
      }

      // On successful completion, notify with notification banner
      if (showNotification && !isCancelledOrPaused()) {
        await OsNotifications.showDownloadComplete(
          key: id,
          title: title,
          body: '"$title" is ready to watch offline',
        );
      }
    } catch (e) {
      if (isCancelledOrPaused()) {
        await OsNotifications.cancelDownload(id);
        return;
      }
      _dlog('❌ Download error: $e');
      await OsNotifications.cancelDownload(id);
      throw Exception('Download transfer failed: $e');
    } finally {
      dioClient.close(force: true);
    }
  }

  /// Downloads [streamUrl] for offline playback.
  ///
  /// HLS sources (including master playlists whose URL carries no `.m3u8`
  /// suffix) are staged as a self-contained folder: the selected video
  /// variant, the separate `#EXT-X-MEDIA` audio rendition when the stream
  /// carries one, their keys and segments, plus a rewritten local
  /// `index.m3u8` master playlist. Non-HLS sources are saved as a single file.
  /// Returns the saved path, or an empty string when cancelled/paused.
  static Future<String> downloadStreamWithProgress({
    required String id,
    required String title,
    String? seriesName,
    int? season,
    int? episode,
    String? episodeTitle,
    required String streamUrl,
    required VideoQuality quality,
    required Map<String, String>? headers,
    required void Function(DownloadProgressUpdate update) onProgress,
    required bool Function() isCancelledOrPaused,
    bool showNotification = true,
    List<String> obfHosts = const [],
    String? initialMasterPlaylist,
    DownloadStorageTarget storageTarget = const DownloadStorageTarget(),
    @visibleForTesting String? overrideDir,
  }) async {
    if (kIsWeb) {
      throw Exception('Downloads are not supported on web.');
    }

    final dioClient = dio_pkg.Dio(dio_pkg.BaseOptions(
      headers: headers,
      connectTimeout: const Duration(seconds: 25),
      receiveTimeout: const Duration(seconds: 40),
    ));

    try {
      _dlog(
          'Inspecting stream for "$title": $streamUrl (Quality: ${quality.name})');
      final resolvedTarget = overrideDir != null
          ? (baseDir: overrideDir, safTreeUri: null)
          : await resolveStorageTarget(storageTarget);
      final hasCachedMaster = initialMasterPlaylist != null &&
          StreamManifestUtils.isValidHlsManifest(initialMasterPlaylist);

      if (!hasCachedMaster &&
          !await _looksLikeHls(dioClient, streamUrl, obfHosts: obfHosts)) {
        dioClient.close(force: true);
        _dlog('Direct media stream — saving as a single file');
        final directSavePath = downloadPathIn(
          resolvedTarget.baseDir,
          id: id,
          title: title,
          seriesName: seriesName,
          season: season,
          episode: episode,
          episodeTitle: episodeTitle,
        );
        await executeDownloadWithProgress(
          id: id,
          title: title,
          streamUrl: streamUrl,
          savePath: directSavePath,
          headers: headers,
          onProgress: onProgress,
          isCancelledOrPaused: isCancelledOrPaused,
          showNotification: false,
        );
        if (isCancelledOrPaused()) {
          await OsNotifications.cancelDownload(id);
          return '';
        }
        final finalPath = await _maybeExportToSaf(
          localFilePath: directSavePath,
          safTreeUri: resolvedTarget.safTreeUri,
          id: id,
          title: title,
          seriesName: seriesName,
          season: season,
          episode: episode,
          episodeTitle: episodeTitle,
        );
        if (showNotification && !isCancelledOrPaused()) {
          await OsNotifications.showDownloadComplete(
            key: id,
            title: title,
            body: '"$title" is ready to watch offline',
          );
        }
        return finalPath;
      }

      final masterBody = hasCachedMaster
          ? initialMasterPlaylist
          : await _fetchPlaylistText(dioClient, streamUrl, obfHosts);

      String videoPlaylistUrl = streamUrl;
      String? variantTag;
      String? audioPlaylistUrl;

      // 1. If master playlist, select the matching variant and its audio rendition
      if (masterBody.contains('#EXT-X-STREAM-INF')) {
        final variant = _pickHlsVariant(masterBody, streamUrl, quality);
        if (variant != null) {
          videoPlaylistUrl = variant.url;
          variantTag = variant.tag;
          audioPlaylistUrl =
              _pickAudioRendition(masterBody, streamUrl, variant.audioGroup)
                  ?.url;
        }
      }
      _dlog('Selected HLS variant for ${quality.name}: $videoPlaylistUrl'
          '${audioPlaylistUrl != null ? ' (+ separate audio rendition)' : ''}');

      final hlsDir = overrideDir ??
          hlsStagingDirIn(
            resolvedTarget.baseDir,
            id: id,
            title: title,
            seriesName: seriesName,
            season: season,
            episode: episode,
            episodeTitle: episodeTitle,
          );
      final localPlaylistPath = '$hlsDir/index.m3u8';
      await download_dir.createDownloadDir(localPlaylistPath);

      final video = await _stagePlaylist(
        dio: dioClient,
        playlistUrl: videoPlaylistUrl,
        hlsDir: hlsDir,
        prefix: 'v_',
        obfHosts: obfHosts,
      );
      final audio = audioPlaylistUrl == null
          ? null
          : await _stagePlaylist(
              dio: dioClient,
              playlistUrl: audioPlaylistUrl,
              hlsDir: hlsDir,
              prefix: 'a_',
              obfHosts: obfHosts,
            );

      final jobs = <_SegmentJob>[...video.segments, ...?audio?.segments];
      if (jobs.isEmpty) {
        throw Exception('HLS playlist contains no media segments');
      }

      final totalSegments = jobs.length;
      await _prepareSegmentCache(hlsDir, jobs);

      var completedSegments = 0;
      var downloadedBytes = 0;
      var speedBytesPerSec = 0;
      var lastSpeedTimestamp = DateTime.now().millisecondsSinceEpoch;
      var lastSpeedBytes = 0;
      var lastEmitTimestamp = 0;
      var lastNotificationTime = 0;
      var lastNotificationPct = -1;

      void report({bool force = false}) {
        final now = DateTime.now().millisecondsSinceEpoch;
        final speedWindow = now - lastSpeedTimestamp;
        if (speedWindow >= 400) {
          final delta = downloadedBytes - lastSpeedBytes;
          if (delta >= 0) {
            speedBytesPerSec = delta * 1000 ~/ speedWindow;
          }
          lastSpeedBytes = downloadedBytes;
          lastSpeedTimestamp = now;
        }

        final isFinal = completedSegments >= totalSegments;
        // Several workers can land in the same event-loop turn; redrawing the
        // tile and the notification for each one wastes frames and causes stutter.
        if (!force && !isFinal && now - lastEmitTimestamp < 400) return;
        lastEmitTimestamp = now;

        final pct = (completedSegments / totalSegments).clamp(0.0, 1.0);
        final pctInt = (pct * 100).round();
        final estimatedTotalBytes =
            pct > 0 ? (downloadedBytes / pct).round() : downloadedBytes;
        final speedStr = _formatSpeed(speedBytesPerSec);
        final sizeStr =
            _formatTransferSize(downloadedBytes, estimatedTotalBytes);

        onProgress(DownloadProgressUpdate(
          id: id,
          progress: pct,
          receivedBytes: downloadedBytes,
          totalBytes: estimatedTotalBytes,
          speedBytesPerSec: speedBytesPerSec,
          speedFormatted: speedStr,
          sizeFormatted: sizeStr,
        ));

        if (showNotification &&
            (force ||
                now - lastNotificationTime >= 1000 ||
                (pctInt - lastNotificationPct).abs() >= 5)) {
          lastNotificationTime = now;
          lastNotificationPct = pctInt;
          final body = speedStr.isNotEmpty
              ? '$pctInt% • $speedStr • $sizeStr'
              : '$pctInt% • $sizeStr';
          OsNotifications.showDownloadProgress(
            key: id,
            title: title,
            progress: pctInt,
            body: body,
          );
        }
      }

      _dlog('Beginning download of $totalSegments HLS segments to $hlsDir '
          '($_segmentConcurrency at a time)');

      var nextIndex = 0;
      Object? firstError;

      Future<void> worker() async {
        while (firstError == null) {
          if (isCancelledOrPaused()) return;
          final index = nextIndex++;
          if (index >= totalSegments) return;
          final job = jobs[index];
          final segSavePath = '$hlsDir/${job.localName}';
          try {
            var segmentBytes =
                await _cachedSegmentBytes(segSavePath, job.expectedBytes);
            if (segmentBytes == null) {
              await _downloadSegmentWithRetry(dioClient, job, segSavePath);
              segmentBytes = await File(segSavePath).length();
            }
            downloadedBytes += segmentBytes;
            completedSegments++;
            report(force: completedSegments == totalSegments);
          } catch (e) {
            if (isCancelledOrPaused()) return;
            firstError ??= e;
            return;
          }
        }
      }

      // Pausing must interrupt segments already in flight, otherwise it only
      // takes effect at the next segment boundary.
      final cancelWatcher =
          Timer.periodic(const Duration(milliseconds: 500), (_) {
        if (isCancelledOrPaused()) dioClient.close(force: true);
      });
      try {
        final workerCount = totalSegments < _segmentConcurrency
            ? totalSegments
            : _segmentConcurrency;
        await Future.wait(
            List<Future<void>>.generate(workerCount, (_) => worker()));
      } finally {
        cancelWatcher.cancel();
      }

      if (isCancelledOrPaused()) {
        dioClient.close(force: true);
        OsNotifications.cancelDownload(id);
        return '';
      }
      if (firstError != null) {
        throw firstError!;
      }

      // Write rewritten playlists and the local master that ties them together.
      await download_dir.writeTextFile(
          '$hlsDir/video.m3u8', video.lines.join('\n'));
      if (audio != null) {
        await download_dir.writeTextFile(
            '$hlsDir/audio.m3u8', audio.lines.join('\n'));
      }
      await download_dir.writeTextFile(
        localPlaylistPath,
        _buildLocalMaster(variantTag, hasAudio: audio != null),
      );
      _dlog('✅ HLS offline playlist saved: $localPlaylistPath');

      if (showNotification && !isCancelledOrPaused()) {
        await OsNotifications.showDownloadComplete(
          key: id,
          title: title,
          body: '"$title" is ready to watch offline',
        );
      }

      return localPlaylistPath;
    } catch (e) {
      if (isCancelledOrPaused()) {
        await OsNotifications.cancelDownload(id);
        return '';
      }
      _dlog('❌ Download error: $e');
      await OsNotifications.cancelDownload(id);
      throw Exception('Download failed: $e');
    } finally {
      dioClient.close(force: true);
    }
  }

  /// Segments are independent HTTP objects, so overlapping a handful of
  /// requests turns a latency-bound fetch into a bandwidth-bound one.
  static const int _segmentConcurrency = 4;

  /// Converts an already-staged HLS folder (`index.m3u8` / `video.m3u8` + `.ts`
  /// segments) into a single `.mp4` file (or SAF URI if using a SAF custom folder).
  static Future<String?> convertSegmentedDownloadToMp4({
    required String playlistPath,
    required String id,
    required String title,
    String? seriesName,
    int? season,
    int? episode,
    String? episodeTitle,
    DownloadStorageTarget storageTarget = const DownloadStorageTarget(),
    String? outputPathOverride,
    bool preserveStaging = false,
    void Function(double progress)? onProgress,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      final playlistFile = File(playlistPath);
      if (!await playlistFile.exists()) return null;
      final hlsDir = playlistFile.parent.path;

      File videoPlaylist = File('$hlsDir/video.m3u8').existsSync()
          ? File('$hlsDir/video.m3u8')
          : playlistFile;
      File? audioPlaylist = File('$hlsDir/audio.m3u8').existsSync()
          ? File('$hlsDir/audio.m3u8')
          : null;

      // If index.m3u8 is a master playlist referencing other local playlists
      // (without standard video.m3u8 / audio.m3u8 filenames), resolve them.
      if (!File('$hlsDir/video.m3u8').existsSync()) {
        final masterText = await playlistFile.readAsString();
        if (masterText.contains('#EXT-X-STREAM-INF')) {
          final lines = masterText
              .split('\n')
              .map((l) => l.trim())
              .where((l) => l.isNotEmpty)
              .toList();
          for (var i = 0; i < lines.length; i++) {
            final l = lines[i];
            if (l.startsWith('#EXT-X-MEDIA:TYPE=AUDIO') &&
                audioPlaylist == null) {
              final uri = RegExp(r'URI="([^"]+)"').firstMatch(l)?.group(1);
              if (uri != null) {
                final candidate = File('$hlsDir/$uri');
                if (candidate.existsSync()) audioPlaylist = candidate;
              }
            }
            if (l.startsWith('#EXT-X-STREAM-INF') && i + 1 < lines.length) {
              final next = lines[i + 1];
              if (!next.startsWith('#')) {
                final candidate = File('$hlsDir/$next');
                if (candidate.existsSync()) {
                  videoPlaylist = candidate;
                  break;
                }
              }
            }
          }
        }
      }

      final video = await _parseLocalPlaylistForFold(
        videoPlaylist,
        hlsRootDir: hlsDir,
      );
      if (video.segments.isEmpty) return null;

      _StagedPlaylist? audio;
      if (audioPlaylist != null && await audioPlaylist.exists()) {
        final parsedAudio = await _parseLocalPlaylistForFold(
          audioPlaylist,
          hlsRootDir: hlsDir,
        );
        if (parsedAudio.segments.isNotEmpty) {
          audio = parsedAudio;
        }
      }

      final resolvedTarget = await resolveStorageTarget(storageTarget);
      return await _foldIntoSingleFile(
        id: id,
        title: title,
        seriesName: seriesName,
        season: season,
        episode: episode,
        episodeTitle: episodeTitle,
        hlsDir: hlsDir,
        video: video,
        audio: audio,
        baseDir: resolvedTarget.baseDir,
        safTreeUri: resolvedTarget.safTreeUri,
        outputPathOverride: outputPathOverride,
        preserveStaging: preserveStaging,
        onProgress: onProgress,
      );
    } catch (e) {
      _dlog('⚠️ Failed to convert segmented download to MP4: $e');
      return null;
    }
  }

  /// Concatenates (and decrypts if AES-128) downloaded segments and remuxes them
  /// into a standalone `.mp4` file, optionally exporting into a SAF folder URI.
  static Future<String?> _foldIntoSingleFile({
    required String id,
    required String title,
    required String? seriesName,
    required int? season,
    required int? episode,
    required String? episodeTitle,
    required String hlsDir,
    required _StagedPlaylist video,
    required _StagedPlaylist? audio,
    String? baseDir,
    String? safTreeUri,
    String? outputPathOverride,
    bool preserveStaging = false,
    void Function(double progress)? onProgress,
  }) async {
    if (!Platform.isAndroid) return null;
    final decTempPaths = <String>[];
    try {
      final effectiveBase = baseDir ?? (await getPublicDownloadBaseDir());
      final outPath = outputPathOverride ??
          downloadPathIn(
            effectiveBase,
            id: id,
            title: title,
            seriesName: seriesName,
            season: season,
            episode: episode,
            episodeTitle: episodeTitle,
          );

      final expectedDurationMs =
          video.totalDurationMs > 0 ? video.totalDurationMs : null;
      // Always mux into an app-private temp file inside hlsDir first so
      // Android MediaMuxer never stalls or fails on Scoped Storage / FUSE paths
      // in /storage/emulated/0/Download.
      final muxOutPath = '$hlsDir/.vyro_muxed.mp4';
      decTempPaths.add(muxOutPath);

      Future<void> placeOutputFile(String sourcePath) async {
        final outFile = File(outPath);
        await outFile.parent.create(recursive: true);
        if (await outFile.exists()) {
          await outFile.delete();
        }
        try {
          await File(sourcePath).rename(outPath);
        } catch (_) {
          await File(sourcePath).copy(outPath);
          await _discardFile(sourcePath);
        }
      }

      // Prep work (concat / per-segment materialization) fills the first
      // half of the progress range; the native mux fills the second half.
      int prepPasses(_StagedPlaylist? p) {
        if (p == null || p.segments.isEmpty) return 0;
        if (p.initName != null) return 1;
        return 1 +
            ((p.segments.length > 1 &&
                    p.segments.any((s) => s.keyLocalName != null))
                ? 1
                : 0);
      }

      final videoUnits = video.segments.length;
      final audioUnits = audio?.segments.length ?? 0;
      final prepTotalUnits =
          videoUnits * prepPasses(video) + audioUnits * prepPasses(audio);
      var prepCursor = 0.0;
      void Function(double)? prepReporter(int units) {
        if (onProgress == null || prepTotalUnits <= 0) return null;
        final base = prepCursor;
        prepCursor += units;
        return (f) =>
            onProgress(0.5 * (base + f * units) / prepTotalUnits);
      }

      void reportMux(double f) => onProgress?.call(0.5 + 0.5 * f);

      // fMP4 playlists can't be concatenated into one file and remuxed —
      // MediaExtractor stops after the first movie fragment, which is what
      // produced exports that played only a few seconds. Each fragment is
      // materialized as init+fragment (a self-contained MP4) and the
      // segment-by-segment muxer treats them like TS segments.
      String videoPathArg;
      List<String>? videoSegPaths;
      if (video.initName != null) {
        videoSegPaths = await _materializeFmp4Segments(
          hlsDir: hlsDir,
          playlist: video,
          initName: video.initName!,
          prefix: '.seg_v',
          onProgress: prepReporter(videoUnits),
        );
        if (videoSegPaths.isEmpty) {
          _dlog(
              '⚠️ No fMP4 video segments materialized; keeping staged playlist');
          return null;
        }
        decTempPaths.addAll(videoSegPaths);
        videoPathArg = videoSegPaths.first;
      } else {
        final videoTemp = '$hlsDir/.vyro_video.ts';
        decTempPaths.add(videoTemp);
        await _concatPlaylistMedia(
          destPath: videoTemp,
          hlsDir: hlsDir,
          playlist: video,
          isFmp4: false,
          onProgress: prepReporter(videoUnits),
        );
        videoPathArg = videoTemp;
        if (video.segments.every((s) => s.keyLocalName == null)) {
          videoSegPaths = [
            for (final s in video.segments) '$hlsDir/${s.localName}'
          ];
        } else if (video.segments.length > 1) {
          videoSegPaths = await _materializeDecryptedSegments(
            hlsDir: hlsDir,
            playlist: video,
            prefix: '.dec_v',
            onProgress: prepReporter(videoUnits),
          );
          decTempPaths.addAll(videoSegPaths);
        }
      }

      String? audioPathArg;
      List<String>? audioSegPaths;
      if (audio != null && audio.segments.isNotEmpty) {
        if (audio.initName != null) {
          audioSegPaths = await _materializeFmp4Segments(
            hlsDir: hlsDir,
            playlist: audio,
            initName: audio.initName!,
            prefix: '.seg_a',
            onProgress: prepReporter(audioUnits),
          );
          if (audioSegPaths.isNotEmpty) {
            decTempPaths.addAll(audioSegPaths);
            audioPathArg = audioSegPaths.first;
          } else {
            audioSegPaths = null;
          }
        } else {
          final audioTemp = '$hlsDir/.vyro_audio.ts';
          decTempPaths.add(audioTemp);
          await _concatPlaylistMedia(
            destPath: audioTemp,
            hlsDir: hlsDir,
            playlist: audio,
            isFmp4: false,
            onProgress: prepReporter(audioUnits),
          );
          audioPathArg = audioTemp;
          if (audio.segments.every((s) => s.keyLocalName == null)) {
            audioSegPaths = [
              for (final s in audio.segments) '$hlsDir/${s.localName}'
            ];
          } else if (audio.segments.length > 1) {
            audioSegPaths = await _materializeDecryptedSegments(
              hlsDir: hlsDir,
              playlist: audio,
              prefix: '.dec_a',
              onProgress: prepReporter(audioUnits),
            );
            decTempPaths.addAll(audioSegPaths);
          }
        }
      }

      final muxed = await PlatformMediaChannel.muxTsToMp4(
        videoPath: videoPathArg,
        audioPath: audioPathArg,
        outputPath: muxOutPath,
        videoSegments: videoSegPaths,
        audioSegments: audioSegPaths,
        expectedDurationMs: expectedDurationMs,
        onProgress: reportMux,
      );

      for (final temp in decTempPaths) {
        if (temp == muxOutPath) continue;
        await _discardFile(temp);
      }

      if (!muxed || !await _hasBytes(muxOutPath)) {
        await _discardFile(muxOutPath);
        _dlog('⚠️ Remux produced no MP4; keeping staged playlist. Native mux returned false or output was missing/empty. See TsMuxer diagnostics for the exact stage and codec/track failure.');
        return null;
      }

      await placeOutputFile(muxOutPath);
      if (!await _hasBytes(outPath)) {
        await _discardFile(outPath);
        return null;
      }

      final finalPath = outputPathOverride == null
          ? await _maybeExportToSaf(
              localFilePath: outPath,
              safTreeUri: safTreeUri,
              id: id,
              title: title,
              seriesName: seriesName,
              season: season,
              episode: episode,
              episodeTitle: episodeTitle,
            )
          : outPath;
      if (!preserveStaging) {
        await _cleanupStaging(
          hlsDir,
          keep: finalPath.startsWith('content://') ? '' : finalPath,
        );
      }
      return finalPath;
    } catch (e) {
      for (final temp in decTempPaths) {
        await _discardFile(temp);
      }
      _dlog('❌ MP4 export pipeline failed during segment preparation/remux: $e');
      return null;
    }
  }

  static Future<String> _maybeExportToSaf({
    required String localFilePath,
    required String? safTreeUri,
    required String id,
    required String? title,
    required String? seriesName,
    required int? season,
    required int? episode,
    required String? episodeTitle,
  }) async {
    if (safTreeUri == null || safTreeUri.isEmpty || !Platform.isAndroid) {
      return localFilePath;
    }
    final List<String> subfolders;
    final String fileName;
    if (season != null && episode != null) {
      final names = _episodeNames(
        title: title,
        seriesName: seriesName,
        season: season,
        episode: episode,
        episodeTitle: episodeTitle,
      );
      subfolders = ['Series', names.series, names.season];
      fileName = '${names.base}.mp4';
    } else {
      subfolders = ['Movies'];
      fileName = '${_movieName(id: id, title: title)}.mp4';
    }

    final exportedUri = await PlatformMediaChannel.exportFileToSafTree(
      localPath: localFilePath,
      treeUri: safTreeUri,
      subfolders: subfolders,
      fileName: fileName,
    );
    if (exportedUri != null && exportedUri.isNotEmpty) {
      _dlog('📁 Exported MP4 to chosen SAF folder: $exportedUri');
      return exportedUri;
    }
    return localFilePath;
  }

  /// Writes [playlist] segments into [destPath], decrypting AES-128 segments
  /// and stripping any fake non-TS CDN header padding when applicable.
  @visibleForTesting
  static Future<void> concatSegmentsForMux({
    required String destPath,
    required String hlsDir,
    required List<
            ({
              String localName,
              String? keyLocalName,
              String? ivHex,
              int mediaSequence
            })>
        segments,
    String? initName,
    bool isFmp4 = false,
  }) async {
    final staged = _StagedPlaylist(
      lines: const [],
      initName: initName,
      segments: [
        for (final s in segments)
          _SegmentJob(
            url: '',
            localName: s.localName,
            keyLocalName: s.keyLocalName,
            ivHex: s.ivHex,
            mediaSequence: s.mediaSequence,
          ),
      ],
    );
    await _concatPlaylistMedia(
      destPath: destPath,
      hlsDir: hlsDir,
      playlist: staged,
      isFmp4: isFmp4,
    );
  }

  static Future<void> _concatPlaylistMedia({
    required String destPath,
    required String hlsDir,
    required _StagedPlaylist playlist,
    required bool isFmp4,
    void Function(double progress)? onProgress,
  }) async {
    final out = File(destPath);
    await out.parent.create(recursive: true);
    final sink = out.openWrite();
    final keyCache = <String, Uint8List>{};

    try {
      if (playlist.initName != null) {
        final initFile = File('$hlsDir/${playlist.initName}');
        if (!await initFile.exists()) {
          throw Exception('Missing init segment ${playlist.initName}');
        }
        await sink.addStream(initFile.openRead());
      }

      for (var i = 0; i < playlist.segments.length; i += 16) {
        final end = min(i + 16, playlist.segments.length);
        final batch = <_IsolateSegInput>[];
        for (var j = i; j < end; j++) {
          final job = playlist.segments[j];
          final f = File('$hlsDir/${job.localName}');
          if (!await f.exists()) {
            throw Exception('Missing segment ${job.localName}');
          }
          Uint8List? keyBytes;
          if (job.keyLocalName != null) {
            keyBytes = keyCache[job.keyLocalName!] ??=
                await File('$hlsDir/${job.keyLocalName!}').readAsBytes();
          }
          batch.add(_IsolateSegInput(
            path: f.path,
            keyBytes: keyBytes,
            ivBytes: job.keyLocalName != null
                ? parseHexIv(job.ivHex, job.mediaSequence)
                : null,
            isFmp4: isFmp4,
          ));
        }
        final processed = kIsWeb
            ? _processSegmentBatchSync(batch)
            : await Isolate.run(() => _processSegmentBatchSync(batch));
        for (final chunk in processed) {
          sink.add(chunk);
        }
        onProgress?.call(playlist.segments.isEmpty
            ? 1.0
            : end / playlist.segments.length);
      }
    } finally {
      await sink.flush();
      await sink.close();
    }
  }

  /// Writes one self-contained MP4 per fMP4 fragment: the init segment bytes
  /// followed by the (optionally decrypted) media fragment. Each output file
  /// is a valid standalone fragmented MP4 that MediaExtractor can read, so
  /// the segment-by-segment muxer can process them exactly like TS segments.
  static Future<List<String>> _materializeFmp4Segments({
    required String hlsDir,
    required _StagedPlaylist playlist,
    required String initName,
    required String prefix,
    void Function(double progress)? onProgress,
  }) async {
    final initFile = File('$hlsDir/$initName');
    if (!await initFile.exists()) {
      throw Exception('Missing init segment $initName');
    }
    final initBytes = await initFile.readAsBytes();
    final paths = <String>[];
    final keyCache = <String, Uint8List>{};
    for (var i = 0; i < playlist.segments.length; i += 16) {
      final end = min(i + 16, playlist.segments.length);
      final batch = <_IsolateSegInput>[];
      final indices = <int>[];
      for (var j = i; j < end; j++) {
        final job = playlist.segments[j];
        final src = File('$hlsDir/${job.localName}');
        if (!await src.exists()) continue;
        Uint8List? keyBytes;
        if (job.keyLocalName != null) {
          keyBytes = keyCache[job.keyLocalName!] ??=
              await File('$hlsDir/${job.keyLocalName!}').readAsBytes();
        }
        batch.add(_IsolateSegInput(
          path: src.path,
          keyBytes: keyBytes,
          ivBytes: job.keyLocalName != null
              ? parseHexIv(job.ivHex, job.mediaSequence)
              : null,
          isFmp4: true,
        ));
        indices.add(j);
      }
      if (batch.isEmpty) continue;
      final processed = kIsWeb
          ? _processSegmentBatchSync(batch)
          : await Isolate.run(() => _processSegmentBatchSync(batch));
      for (var k = 0; k < processed.length; k++) {
        final outPath =
            '$hlsDir/${prefix}_${indices[k].toString().padLeft(4, '0')}.mp4';
        final sink = File(outPath).openWrite();
        sink.add(initBytes);
        sink.add(processed[k]);
        await sink.flush();
        await sink.close();
        paths.add(outPath);
      }
      onProgress?.call(playlist.segments.isEmpty
          ? 1.0
          : end / playlist.segments.length);
    }
    return paths;
  }

  static Future<List<String>> _materializeDecryptedSegments({
    required String hlsDir,
    required _StagedPlaylist playlist,
    required String prefix,
    void Function(double progress)? onProgress,
  }) async {
    final paths = <String>[];
    final keyCache = <String, Uint8List>{};
    for (var i = 0; i < playlist.segments.length; i += 16) {
      final end = min(i + 16, playlist.segments.length);
      final batch = <_IsolateSegInput>[];
      final indices = <int>[];
      for (var j = i; j < end; j++) {
        final job = playlist.segments[j];
        final src = File('$hlsDir/${job.localName}');
        if (!await src.exists()) continue;
        Uint8List? keyBytes;
        if (job.keyLocalName != null) {
          keyBytes = keyCache[job.keyLocalName!] ??=
              await File('$hlsDir/${job.keyLocalName!}').readAsBytes();
        }
        batch.add(_IsolateSegInput(
          path: src.path,
          keyBytes: keyBytes,
          ivBytes: job.keyLocalName != null
              ? parseHexIv(job.ivHex, job.mediaSequence)
              : null,
          isFmp4: false,
        ));
        indices.add(j);
      }
      if (batch.isEmpty) continue;
      final processed = kIsWeb
          ? _processSegmentBatchSync(batch)
          : await Isolate.run(() => _processSegmentBatchSync(batch));
      for (var k = 0; k < processed.length; k++) {
        final outPath =
            '$hlsDir/${prefix}_${indices[k].toString().padLeft(4, '0')}.ts';
        await File(outPath).writeAsBytes(processed[k], flush: false);
        paths.add(outPath);
      }
      onProgress?.call(playlist.segments.isEmpty
          ? 1.0
          : end / playlist.segments.length);
    }
    return paths;
  }

  static List<Uint8List> _processSegmentBatchSync(
      List<_IsolateSegInput> batch) {
    final out = <Uint8List>[];
    for (final item in batch) {
      final raw = File(item.path).readAsBytesSync();
      if (item.keyBytes == null || item.ivBytes == null) {
        out.add(item.isFmp4 ? raw : stripLeadingNonTsSync(raw));
      } else {
        final plain = decryptAes128Segment(raw, item.keyBytes!, item.ivBytes!);
        out.add(item.isFmp4 ? plain : stripLeadingNonTsSync(plain));
      }
    }
    return out;
  }

  /// AES-128-CBC decryption for HLS media segments (PKCS7, with raw fallback).
  @visibleForTesting
  static Uint8List decryptAes128Segment(
    Uint8List cipherBytes,
    Uint8List keyBytes,
    Uint8List ivBytes,
  ) {
    if (cipherBytes.isEmpty || keyBytes.length != 16 || ivBytes.length != 16) {
      return cipherBytes;
    }
    // Truncate any stray non-block trailing padding so AES-128-CBC never throws
    // InvalidArgumentError on segments with malformed tails.
    final alignedLen = (cipherBytes.length ~/ 16) * 16;
    if (alignedLen == 0) return cipherBytes;
    final alignedBytes = alignedLen == cipherBytes.length
        ? cipherBytes
        : Uint8List.sublistView(cipherBytes, 0, alignedLen);

    final key = encrypt_pkg.Key(keyBytes);
    final iv = encrypt_pkg.IV(ivBytes);
    try {
      final encrypter = encrypt_pkg.Encrypter(
        encrypt_pkg.AES(key, mode: encrypt_pkg.AESMode.cbc),
      );
      return Uint8List.fromList(
        encrypter.decryptBytes(encrypt_pkg.Encrypted(alignedBytes), iv: iv),
      );
    } catch (_) {
      final encrypter = encrypt_pkg.Encrypter(
        encrypt_pkg.AES(key, mode: encrypt_pkg.AESMode.cbc, padding: null),
      );
      return Uint8List.fromList(
        encrypter.decryptBytes(encrypt_pkg.Encrypted(alignedBytes), iv: iv),
      );
    }
  }

  /// Strips fake leading PNG/GIF/padding bytes prepended by CDNs before the
  /// first MPEG-TS `0x47` sync byte. Leaves valid MPEG-TS and fMP4 untouched.
  static Uint8List stripLeadingNonTsSync(Uint8List bytes) {
    if (bytes.length < 8 || bytes[0] == 0x47) return bytes;
    // Preserve ISO BMFF (fMP4) boxes such as ftyp / styp / moof / sidx
    final box = String.fromCharCodes(bytes.sublist(4, 8));
    if (box == 'ftyp' || box == 'styp' || box == 'moof' || box == 'sidx') {
      return bytes;
    }
    final limit = min(65536, bytes.length - 1);
    for (var i = 1; i < limit; i++) {
      if (bytes[i] == 0x47 &&
          (i + 188 >= bytes.length || bytes[i + 188] == 0x47)) {
        return bytes.sublist(i);
      }
    }
    return bytes;
  }

  /// Converts `#EXT-X-KEY` `IV=0x...` hex or falls back to RFC 8216 sequence IV.
  @visibleForTesting
  static Uint8List parseHexIv(String? ivHex, int sequenceNumber) {
    if (ivHex != null && ivHex.isNotEmpty) {
      var clean = ivHex.trim().toLowerCase();
      if (clean.startsWith('0x')) clean = clean.substring(2);
      clean = clean.padLeft(32, '0');
      if (clean.length == 32) {
        final out = Uint8List(16);
        var valid = true;
        for (var i = 0; i < 16; i++) {
          final byteVal =
              int.tryParse(clean.substring(i * 2, i * 2 + 2), radix: 16);
          if (byteVal == null) {
            valid = false;
            break;
          }
          out[i] = byteVal;
        }
        if (valid) return out;
      }
    }
    final out = Uint8List(16);
    var v = sequenceNumber;
    for (var i = 15; i >= 8 && v > 0; i--) {
      out[i] = v & 0xFF;
      v >>= 8;
    }
    return out;
  }

  static Future<_StagedPlaylist> _parseLocalPlaylistForFold(
    File file, {
    String? hlsRootDir,
  }) async {
    final body = await file.readAsString();
    final lines = body
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    final segments = <_SegmentJob>[];
    var seq = 0;
    String? activeKeyName;
    String? activeIvHex;
    String? initName;
    double? nextSegDurSec;
    var totalDurSec = 0.0;

    final rootNorm = hlsRootDir?.replaceAll('\\', '/');
    final parentNorm = file.parent.path.replaceAll('\\', '/');
    String relPrefix = '';
    if (rootNorm != null &&
        parentNorm.length > rootNorm.length &&
        parentNorm.startsWith(rootNorm)) {
      relPrefix = parentNorm.substring(rootNorm.length);
      if (relPrefix.startsWith('/')) relPrefix = relPrefix.substring(1);
      if (relPrefix.isNotEmpty && !relPrefix.endsWith('/')) relPrefix += '/';
    }

    String qualifyName(String raw) =>
        raw.startsWith('/') || raw.contains(':\\') ? raw : '$relPrefix$raw';

    for (final line in lines) {
      if (line.startsWith('#EXTINF:')) {
        final rawDur =
            line.substring('#EXTINF:'.length).split(',').first.trim();
        nextSegDurSec = double.tryParse(rawDur);
        continue;
      }
      if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
        seq = int.tryParse(
                line.substring('#EXT-X-MEDIA-SEQUENCE:'.length).trim()) ??
            0;
        continue;
      }
      if (line.startsWith('#EXT-X-KEY')) {
        if (line.contains('METHOD=NONE')) {
          activeKeyName = null;
          activeIvHex = null;
        } else if (line.contains('METHOD=AES-128')) {
          final rawKey = RegExp(r'URI="([^"]+)"').firstMatch(line)?.group(1);
          activeKeyName = rawKey != null ? qualifyName(rawKey) : null;
          activeIvHex = RegExp(r'IV=([^,\s]+)').firstMatch(line)?.group(1);
        }
        continue;
      }
      if (line.startsWith('#EXT-X-MAP')) {
        final rawInit = RegExp(r'URI="([^"]+)"').firstMatch(line)?.group(1);
        initName ??= rawInit != null ? qualifyName(rawInit) : null;
        continue;
      }
      if (!line.startsWith('#')) {
        if (nextSegDurSec != null && nextSegDurSec > 0) {
          totalDurSec += nextSegDurSec;
        }
        segments.add(_SegmentJob(
          url: '',
          localName: qualifyName(line),
          keyLocalName: activeKeyName,
          ivHex: activeIvHex,
          mediaSequence: seq + segments.length,
          durationSec: nextSegDurSec,
        ));
        nextSegDurSec = null;
      }
    }

    return _StagedPlaylist(
      lines: lines,
      segments: segments,
      initName: initName,
      totalDurationMs: (totalDurSec * 1000).round(),
    );
  }

  /// True when [path] exists and holds bytes.
  static Future<bool> _hasBytes(String path) async {
    try {
      return await File(path).length() > 0;
    } catch (_) {
      return false;
    }
  }

  /// Bytes a finished download occupies on disk.
  ///
  /// A staged playlist path points at `index.m3u8` inside the folder that
  /// holds the segments, so the whole folder is what the user actually owns.
  static Future<int> savedMediaBytes(String path) async {
    try {
      if (path.startsWith('content://')) {
        return await PlatformMediaChannel.getSafFileSize(path);
      }
      final f = File(path);
      if (await f.exists()) {
        if (!path.toLowerCase().endsWith('.m3u8')) return await f.length();
      }
      final dir = f.parent;
      if (!await dir.exists()) return 0;
      var total = 0;
      await for (final entity in dir.list(recursive: true)) {
        if (entity is! File) continue;
        try {
          total += await entity.length();
        } catch (_) {}
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// Removes a media file that turned out to be empty or unusable.
  static Future<void> _discardFile(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }

  /// Removes staging artifacts, keeping the finished media file.
  static Future<void> _cleanupStaging(String dirPath,
      {required String keep}) async {
    try {
      final dir = Directory(dirPath);
      if (!await dir.exists()) return;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity.path == keep) continue;
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
      }
      if ((await dir.list(followLinks: false).toList()).isEmpty) {
        await dir.delete();
      }
    } catch (_) {}
  }

  /// Deletes every on-disk artifact a download may have produced for [id].
  ///
  /// A transfer cancelled or removed mid-flight never had a final path
  /// persisted, so [savedPath] alone is not enough: the deterministic staging
  /// folder, the folded `.mp4` and any `.part` leftovers are removed too.
  /// Paths are per-item (movie title / episode `SxxExx`), so sibling episodes
  /// and other downloads are never touched.
  static Future<bool> purgeDownloadArtifacts({
    required String id,
    String? title,
    String? seriesName,
    int? season,
    int? episode,
    String? episodeTitle,
    String? savedPath,
    DownloadStorageTarget storageTarget = const DownloadStorageTarget(),
  }) async {
    if (kIsWeb) return true;
    var ok = true;
    final resolved = await resolveStorageTarget(storageTarget);
    final targets = <String>{
      if (savedPath != null && savedPath.isNotEmpty) savedPath,
      hlsStagingDirIn(
        resolved.baseDir,
        id: id,
        title: title,
        seriesName: seriesName,
        season: season,
        episode: episode,
        episodeTitle: episodeTitle,
      ),
      downloadPathIn(
        resolved.baseDir,
        id: id,
        title: title,
        seriesName: seriesName,
        season: season,
        episode: episode,
        episodeTitle: episodeTitle,
      ),
    };

    for (final path in targets) {
      if (path.startsWith('content://')) {
        try {
          if (!await PlatformMediaChannel.deleteSafUri(path)) ok = false;
        } catch (_) {
          ok = false;
        }
        continue;
      }
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
        final part = File('$path.part');
        if (await part.exists()) await part.delete();
        final dir = Directory(path);
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (e) {
        _dlog('Could not purge download artifact "$path": $e');
        ok = false;
      }
    }
    return ok;
  }

  /// One dropped request on a CDN edge should cost a few seconds of retry,
  /// not the whole download.
  static const int _segmentAttempts = 3;

  static const String _resumeMarker = '.vyro_resume';

  /// Reads the first bytes of [url] to tell an m3u8 playlist apart from a
  /// direct media file. Stream URLs such as `…/playlist/<id>?token=…` carry
  /// no `.m3u8` suffix, so a suffix check alone would misroute them.
  static Future<bool> _looksLikeHls(
    dio_pkg.Dio dio,
    String url, {
    List<String> obfHosts = const [],
  }) async {
    if (BingeApiResolverService.isObfuscatedManifestUrl(url, obfHosts)) {
      // Throws if HTML or non-HLS, returns true when valid #EXTM3U.
      await _fetchPlaylistText(dio, url, obfHosts);
      return true;
    }

    Future<dio_pkg.Response<dio_pkg.ResponseBody>> probe(bool withRange) =>
        dio.get<dio_pkg.ResponseBody>(
          url,
          options: dio_pkg.Options(
            responseType: dio_pkg.ResponseType.stream,
            headers: withRange ? const {'Range': 'bytes=0-1023'} : null,
            validateStatus: (s) => s != null && s >= 200 && s < 500,
          ),
        );

    var resp = await probe(true);
    var status = resp.statusCode ?? 0;
    if (status == HttpStatus.requestedRangeNotSatisfiable ||
        status == HttpStatus.forbidden) {
      await resp.data?.stream.drain<void>().catchError((_) {});
      resp = await probe(false);
      status = resp.statusCode ?? 0;
    }
    if (status >= 400) {
      throw Exception('Stream returned HTTP $status');
    }

    final data = resp.data;
    if (data == null) return false;
    final bytes = <int>[];
    await for (final chunk in data.stream) {
      bytes.addAll(chunk);
      if (bytes.length >= 64) break;
    }
    if (StreamManifestUtils.bytesLookLikeHtml(bytes)) {
      throw Exception('Server returned HTML instead of a playable stream');
    }
    var start = 0;
    while (start < bytes.length &&
        (bytes[start] == 0x20 ||
            bytes[start] == 0x0A ||
            bytes[start] == 0x0D)) {
      start++;
    }
    if (start + 7 > bytes.length) return false;
    return String.fromCharCodes(bytes.sublist(start, start + 7)) == '#EXTM3U';
  }

  /// Fetches and decodes an HLS playlist (including BingeAPI `.txt` XOR
  /// manifests on [obfHosts]), rejecting HTML error pages.
  static Future<String> _fetchPlaylistText(
    dio_pkg.Dio dio,
    String playlistUrl,
    List<String> obfHosts,
  ) async {
    final isObf =
        BingeApiResolverService.isObfuscatedManifestUrl(playlistUrl, obfHosts);
    final fetchUrl = isObf
        ? BingeApiResolverService.rewriteObfuscatedManifestUrl(playlistUrl)
        : playlistUrl;

    final resp = await dio.get<List<int>>(
      fetchUrl,
      options: dio_pkg.Options(responseType: dio_pkg.ResponseType.bytes),
    );
    final bytes = resp.data ?? const <int>[];
    final body = isObf
        ? BingeApiResolverService.decodeObfuscatedManifestBytes(bytes)
        : utf8.decode(bytes, allowMalformed: true);

    if (StreamManifestUtils.looksLikeHtml(body)) {
      throw Exception(
          'Server returned HTML instead of HLS playlist at $playlistUrl');
    }
    if (!StreamManifestUtils.isValidHlsManifest(body)) {
      throw Exception('Invalid HLS playlist at $playlistUrl');
    }
    return body;
  }

  static Future<void> _assertNotHtmlFile(String path) async {
    final file = File(path);
    if (!await file.exists()) {
      throw FileSystemException('Downloaded media file is missing', path);
    }
    if (await file.length() <= 0) {
      await _discardFile(path);
      throw FileSystemException('Downloaded media file is empty', path);
    }
    final head = <int>[];
    await for (final chunk in file.openRead(0, 64)) {
      head.addAll(chunk);
      if (head.length >= 64) break;
    }
    if (StreamManifestUtils.bytesLookLikeHtml(head)) {
      try {
        await file.delete();
      } catch (_) {}
      throw Exception('Server returned HTML instead of video media');
    }
  }

  /// Downloads [url] to [savePath] through a `.part` file, so a segment that
  /// was interrupted by a killed process can never masquerade as complete.
  static Future<void> _downloadToFile(
    dio_pkg.Dio dio,
    String url,
    String savePath, {
    String? range,
    bool verifyNotHtml = true,
  }) async {
    final partPath = '$savePath.part';
    try {
      await dio.download(
        url,
        partPath,
        deleteOnError: true,
        options: dio_pkg.Options(
          receiveTimeout: const Duration(seconds: 60),
          sendTimeout: const Duration(seconds: 20),
          headers: range == null ? null : {'Range': range},
        ),
      );
      if (verifyNotHtml) {
        await _assertNotHtmlFile(partPath);
      }
      await File(partPath).rename(savePath);
    } catch (_) {
      try {
        final part = File(partPath);
        if (await part.exists()) await part.delete();
      } catch (_) {}
      rethrow;
    }
  }

  static Future<void> _downloadSegmentWithRetry(
    dio_pkg.Dio dio,
    _SegmentJob job,
    String savePath,
  ) async {
    Object? lastError;
    for (var attempt = 1; attempt <= _segmentAttempts; attempt++) {
      try {
        await _downloadToFile(dio, job.url, savePath, range: job.rangeHeader);
        return;
      } catch (error) {
        lastError = error;
        if (attempt == _segmentAttempts) break;
        await Future<void>.delayed(Duration(milliseconds: 400 * attempt));
      }
    }
    throw lastError ?? Exception('Segment download failed');
  }

  /// Bytes of an already staged segment, or null when it has to be fetched.
  static Future<int?> _cachedSegmentBytes(
      String path, int? expectedBytes) async {
    try {
      final file = File(path);
      if (!await file.exists()) return null;
      final length = await file.length();
      if (length <= 0) return null;
      if (expectedBytes != null && length != expectedBytes) return null;
      return length;
    } catch (_) {
      return null;
    }
  }

  /// Keeps staged segments across pause/resume only while the playlist still
  /// points at the same remote objects: re-resolving a stream can hand back a
  /// different encode, where `seg_0003` is not the same video anymore.
  static Future<void> _prepareSegmentCache(
    String hlsDir,
    List<_SegmentJob> jobs,
  ) async {
    final marker = File('$hlsDir/$_resumeMarker');
    final signature = _resumeSignature(jobs);
    var reusable = false;
    try {
      reusable =
          await marker.exists() && await marker.readAsString() == signature;
    } catch (_) {}

    if (!reusable) {
      try {
        await for (final entity in Directory(hlsDir).list()) {
          if (entity is! File) continue;
          final name = entity.uri.pathSegments.last;
          if (name.endsWith('.ts') ||
              name.endsWith('.m4s') ||
              name.endsWith('.part')) {
            await entity.delete();
          }
        }
      } catch (_) {}
    }
    try {
      await marker.writeAsString(signature);
    } catch (_) {}
  }

  /// Segment URLs carry rotating tokens; resume only cares that the host and
  /// path of every segment still line up with what was staged.
  static String _stableUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    return '${uri.host}${uri.path}';
  }

  /// Uses a deterministic signature for the staged playlist. String.hashCode
  /// is not a persistence format and is not guaranteed to be stable between
  /// VM processes, so it must not decide whether files survive an app restart.
  static String _resumeSignature(List<_SegmentJob> jobs) {
    const mask = 0xffffffff;
    var hashA = 0x811c9dc5;
    var hashB = 0x9e3779b9;
    final source =
        '${jobs.length}\n${jobs.map((job) => _stableUrl(job.url)).join('\n')}';
    for (final unit in source.codeUnits) {
      hashA = ((hashA ^ unit) * 0x01000193) & mask;
      hashB = ((hashB ^ unit) * 0x01000193) & mask;
    }
    return '${jobs.length}|${hashA.toRadixString(16).padLeft(8, '0')}${hashB.toRadixString(16).padLeft(8, '0')}';
  }

  /// Rewrites a media playlist so every key, init map and segment it
  /// references is a local file inside [hlsDir]. Keys and init maps are
  /// downloaded immediately; segments are returned as download jobs.
  static Future<_StagedPlaylist> _stagePlaylist({
    required dio_pkg.Dio dio,
    required String playlistUrl,
    required String hlsDir,
    required String prefix,
    List<String> obfHosts = const [],
  }) async {
    final body = await _fetchPlaylistText(dio, playlistUrl, obfHosts);

    final playlistUri = Uri.parse(playlistUrl);
    final lines = <String>[];
    final segments = <_SegmentJob>[];
    final keyNames = <String, String>{};
    var initIndex = 0;
    String? initName;
    String? activeKeyName;
    String? activeIvHex;
    var mediaSequenceBase = 0;
    int? rangeLength;
    int? rangeOffset;
    var lastRangeEnd = 0;
    double? nextSegDurSec;
    var totalDurSec = 0.0;

    for (final raw in body.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;

      if (!line.startsWith('#')) {
        final start = rangeOffset ?? 0;
        final end = rangeLength != null ? start + rangeLength - 1 : null;
        final localName =
            '${prefix}seg_${segments.length.toString().padLeft(4, '0')}.ts';
        if (nextSegDurSec != null && nextSegDurSec > 0) {
          totalDurSec += nextSegDurSec;
        }
        segments.add(_SegmentJob(
          url: playlistUri.resolve(line).toString(),
          localName: localName,
          rangeHeader: end == null ? null : 'bytes=$start-$end',
          expectedBytes: rangeLength,
          keyLocalName: activeKeyName,
          ivHex: activeIvHex,
          mediaSequence: mediaSequenceBase + segments.length,
          durationSec: nextSegDurSec,
        ));
        if (end != null) lastRangeEnd = end + 1;
        rangeLength = null;
        rangeOffset = null;
        nextSegDurSec = null;
        lines.add(localName);
        continue;
      }

      if (line.startsWith('#EXTINF:')) {
        final rawDur =
            line.substring('#EXTINF:'.length).split(',').first.trim();
        nextSegDurSec = double.tryParse(rawDur);
        lines.add(line);
        continue;
      }

      if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
        mediaSequenceBase = int.tryParse(
                line.substring('#EXT-X-MEDIA-SEQUENCE:'.length).trim()) ??
            0;
        lines.add(line);
        continue;
      }

      if (line.startsWith('#EXT-X-KEY')) {
        final keyUri = RegExp(r'URI="([^"]+)"').firstMatch(line)?.group(1);
        if (keyUri == null || line.contains('METHOD=NONE')) {
          activeKeyName = null;
          activeIvHex = null;
          lines.add(line);
          continue;
        }
        final keyUrl = playlistUri.resolve(keyUri).toString();
        final keyName = keyNames.putIfAbsent(
            keyUrl, () => '${prefix}key_${keyNames.length}.bin');
        await _downloadToFile(dio, keyUrl, '$hlsDir/$keyName');
        if (line.contains('METHOD=AES-128')) {
          activeKeyName = keyName;
          activeIvHex = RegExp(r'IV=([^,\s]+)').firstMatch(line)?.group(1);
        } else {
          activeKeyName = null;
          activeIvHex = null;
        }
        lines.add(line.replaceFirst(RegExp(r'URI="[^"]+"'), 'URI="$keyName"'));
        continue;
      }

      if (line.startsWith('#EXT-X-MAP')) {
        final mapUri = RegExp(r'URI="([^"]+)"').firstMatch(line)?.group(1);
        if (mapUri == null) {
          lines.add(line);
          continue;
        }
        final mapUrl = playlistUri.resolve(mapUri).toString();
        final mapName = '${prefix}init_${initIndex++}.mp4';
        await _downloadToFile(dio, mapUrl, '$hlsDir/$mapName');
        initName ??= mapName;
        lines.add(line.replaceFirst(RegExp(r'URI="[^"]+"'), 'URI="$mapName"'));
        continue;
      }

      if (line.startsWith('#EXT-X-BYTERANGE')) {
        // Each remote byte range becomes its own complete local segment, so
        // the tag itself is dropped from the rewritten playlist.
        final spec = line.substring('#EXT-X-BYTERANGE:'.length).trim();
        final parts = spec.split('@');
        rangeLength = int.tryParse(parts[0].trim());
        rangeOffset = parts.length > 1
            ? int.tryParse(parts[1].trim())
            : (rangeLength != null ? lastRangeEnd : null);
        continue;
      }

      lines.add(line);
    }

    return _StagedPlaylist(
      lines: lines,
      segments: segments,
      initName: initName,
      totalDurationMs: (totalDurSec * 1000).round(),
    );
  }

  /// Builds the offline master playlist pointing at the staged video (and
  /// audio) media playlists, preserving the chosen variant's attributes.
  static String _buildLocalMaster(String? variantTag,
      {required bool hasAudio}) {
    final b = StringBuffer('#EXTM3U\n#EXT-X-VERSION:3\n');
    if (hasAudio) {
      b.writeln('#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Audio",'
          'DEFAULT=YES,AUTOSELECT=YES,URI="audio.m3u8"');
    }
    b.writeln('#EXT-X-STREAM-INF:'
        '${_normalizeVariantTag(variantTag, hasAudio: hasAudio)}');
    b.writeln('video.m3u8');
    return b.toString();
  }

  /// Drops rendition references we do not stage (subtitles/captions) and
  /// points the `AUDIO` attribute at the local audio group.
  static String _normalizeVariantTag(String? tag, {required bool hasAudio}) {
    final parts = <String>[];
    if (tag != null && tag.trim().isNotEmpty) {
      final buf = StringBuffer();
      var inQuotes = false;
      for (final code in tag.trim().codeUnits) {
        final ch = String.fromCharCode(code);
        if (ch == '"') inQuotes = !inQuotes;
        if (ch == ',' && !inQuotes) {
          parts.add(buf.toString());
          buf.clear();
          continue;
        }
        buf.write(ch);
      }
      if (buf.isNotEmpty) parts.add(buf.toString());
    }

    final kept = parts.map((p) => p.trim()).where((p) {
      if (p.isEmpty) return false;
      final key = p.split('=').first.trim().toUpperCase();
      return key != 'AUDIO' && key != 'SUBTITLES' && key != 'CLOSED-CAPTIONS';
    }).toList();
    if (kept.isEmpty ||
        !kept.any((p) => p.toUpperCase().startsWith('BANDWIDTH='))) {
      kept.insert(0, 'BANDWIDTH=1');
    }
    if (hasAudio) kept.add('AUDIO="audio"');
    return kept.join(',');
  }

  /// Parses variant streams from a master playlist and selects the best match.
  static _HlsVariant? _pickHlsVariant(
      String masterBody, String baseUrl, VideoQuality quality) {
    final base = Uri.parse(baseUrl);
    final lines = masterBody.split('\n');
    final variants = <_HlsVariant>[];

    for (int i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (!line.startsWith('#EXT-X-STREAM-INF:')) continue;

      final tag = line.substring('#EXT-X-STREAM-INF:'.length);
      int height = 0;
      int bandwidth = 0;

      final resMatch = RegExp(r'RESOLUTION=\d+x(\d+)').firstMatch(tag);
      if (resMatch != null) {
        height = int.tryParse(resMatch.group(1)!) ?? 0;
      }

      final bwMatch = RegExp(r'BANDWIDTH=(\d+)').firstMatch(tag);
      if (bwMatch != null) {
        bandwidth = int.tryParse(bwMatch.group(1)!) ?? 0;
      }

      // Find next non-empty, non-tag line as the variant's playlist URL
      for (int j = i + 1; j < lines.length; j++) {
        final nextLine = lines[j].trim();
        if (nextLine.isNotEmpty && !nextLine.startsWith('#')) {
          variants.add(_HlsVariant(
            url: base.resolve(nextLine).toString(),
            tag: tag,
            height: height,
            bandwidth: bandwidth,
            audioGroup: RegExp(r'AUDIO="([^"]*)"').firstMatch(tag)?.group(1),
          ));
          break;
        }
      }
    }

    if (variants.isEmpty) return null;

    int heightOf(_HlsVariant v) => v.height > 0
        ? v.height
        : (v.bandwidth > 2500000 ? 1080 : (v.bandwidth > 1200000 ? 720 : 480));

    // "Highest available" is not a height target: take the tallest rendition
    // the master actually offers, breaking ties on bandwidth.
    if (quality == VideoQuality.highest) {
      var best = variants.first;
      for (final v in variants.skip(1)) {
        final h = heightOf(v);
        final bestH = heightOf(best);
        if (h > bestH || (h == bestH && v.bandwidth > best.bandwidth)) {
          best = v;
        }
      }
      return best;
    }

    int targetHeight = 1080;
    switch (quality) {
      case VideoQuality.uhd4k:
        targetHeight = 2160;
        break;
      case VideoQuality.fullHd1080:
        targetHeight = 1080;
        break;
      case VideoQuality.hd720:
        targetHeight = 720;
        break;
      case VideoQuality.sd480:
        targetHeight = 480;
        break;
      case VideoQuality.auto:
      case VideoQuality.highest:
        targetHeight = 1080;
        break;
    }

    final underTarget =
        variants.where((variant) => heightOf(variant) <= targetHeight).toList();
    final candidates = underTarget.isNotEmpty
        ? underTarget
        : variants
            .where((variant) => heightOf(variant) > targetHeight)
            .toList();
    var best = candidates.first;
    for (final variant in candidates.skip(1)) {
      final height = heightOf(variant);
      final bestHeight = heightOf(best);
      final isBetterHeight =
          underTarget.isNotEmpty ? height > bestHeight : height < bestHeight;
      if (isBetterHeight ||
          (height == bestHeight && variant.bandwidth > best.bandwidth)) {
        best = variant;
      }
    }

    return best;
  }

  /// Selects the audio rendition to download: the one referenced by the
  /// chosen variant's AUDIO group, preferring English (matching the device
  /// language the player normally picks), then the master's DEFAULT=YES.
  static _HlsRendition? _pickAudioRendition(
      String masterBody, String baseUrl, String? groupId) {
    final base = Uri.parse(baseUrl);
    final renditions = <_HlsRendition>[];

    for (final raw in masterBody.split('\n')) {
      final line = raw.trim();
      if (!line.startsWith('#EXT-X-MEDIA:')) continue;
      final attrs = line.substring('#EXT-X-MEDIA:'.length);
      if (!RegExp(r'TYPE=AUDIO').hasMatch(attrs)) continue;

      final uri = RegExp(r'URI="([^"]+)"').firstMatch(attrs)?.group(1);
      if (uri == null || uri.isEmpty) continue;

      renditions.add(_HlsRendition(
        url: base.resolve(uri).toString(),
        groupId:
            RegExp(r'GROUP-ID="([^"]*)"').firstMatch(attrs)?.group(1) ?? '',
        language:
            RegExp(r'LANGUAGE="([^"]*)"').firstMatch(attrs)?.group(1) ?? '',
        isDefault: RegExp(r'DEFAULT=YES').hasMatch(attrs),
      ));
    }

    if (renditions.isEmpty) return null;
    final candidates = groupId == null
        ? renditions
        : renditions.where((r) => r.groupId == groupId).toList();
    final pool = candidates.isNotEmpty ? candidates : renditions;

    // Match ExoPlayer's streaming choice: the device-language track when
    // present, otherwise the rendition the master marks as default.
    for (final r in pool) {
      if (r.language.toLowerCase().startsWith('en')) return r;
    }
    for (final r in pool) {
      if (r.isDefault) return r;
    }
    return pool.first;
  }

  /// Backward-compatible download wrapper.
  static Future<void> executeDownload({
    required String streamUrl,
    required String savePath,
    required Map<String, String>? headers,
    required void Function(double progress) onProgress,
    required bool Function() isCancelledOrPaused,
  }) async {
    await executeDownloadWithProgress(
      id: savePath.hashCode.toString(),
      title: 'Downloading media',
      streamUrl: streamUrl,
      savePath: savePath,
      headers: headers,
      onProgress: (u) => onProgress(u.progress),
      isCancelledOrPaused: isCancelledOrPaused,
      showNotification: false,
    );
  }

  static String _formatSpeed(int bytesPerSec) {
    if (bytesPerSec <= 0) return '';
    final kb = bytesPerSec / 1024.0;
    if (kb >= 1024.0) {
      return '${(kb / 1024.0).toStringAsFixed(1)} MB/s';
    }
    return '${kb.toStringAsFixed(0)} KB/s';
  }

  static String _formatTransferSize(int received, int total) {
    if (total <= 0) {
      final mb = received / (1024.0 * 1024.0);
      return '${mb.toStringAsFixed(1)} MB';
    }
    final recMb = received / (1024.0 * 1024.0);
    final totMb = total / (1024.0 * 1024.0);
    if (totMb >= 1024.0) {
      return '${(recMb / 1024.0).toStringAsFixed(2)} GB / ${(totMb / 1024.0).toStringAsFixed(2)} GB';
    }
    return '${recMb.toStringAsFixed(1)} MB / ${totMb.toStringAsFixed(1)} MB';
  }

  static void _dlog(String msg, {LogLevel level = LogLevel.info}) {
    DiagnosticService.instance.log('DownloadEngine', msg, level: level);
  }
}

class _HlsVariant {
  final String url;
  final String tag;
  final int height;
  final int bandwidth;
  final String? audioGroup;

  const _HlsVariant({
    required this.url,
    required this.tag,
    required this.height,
    required this.bandwidth,
    this.audioGroup,
  });
}

class _HlsRendition {
  final String url;
  final String groupId;
  final String language;
  final bool isDefault;

  const _HlsRendition({
    required this.url,
    required this.groupId,
    required this.language,
    required this.isDefault,
  });
}

class _SegmentJob {
  final String url;
  final String localName;
  final String? rangeHeader;
  final int? expectedBytes;
  final String? keyLocalName;
  final String? ivHex;
  final int mediaSequence;
  final double? durationSec;

  const _SegmentJob({
    required this.url,
    required this.localName,
    this.rangeHeader,
    this.expectedBytes,
    this.keyLocalName,
    this.ivHex,
    this.mediaSequence = 0,
    this.durationSec,
  });
}

class _StagedPlaylist {
  final List<String> lines;
  final List<_SegmentJob> segments;

  /// Local file name of the `#EXT-X-MAP` init segment, when the playlist uses
  /// fMP4 fragments instead of MPEG-TS.
  final String? initName;
  final int totalDurationMs;

  const _StagedPlaylist({
    required this.lines,
    required this.segments,
    this.initName,
    this.totalDurationMs = 0,
  });
}

class _IsolateSegInput {
  final String path;
  final Uint8List? keyBytes;
  final Uint8List? ivBytes;
  final bool isFmp4;

  const _IsolateSegInput({
    required this.path,
    this.keyBytes,
    this.ivBytes,
    required this.isFmp4,
  });
}
