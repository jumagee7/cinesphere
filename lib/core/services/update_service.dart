import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

/// A newer build published on GitHub.
class AppUpdate {
  final String version;
  final String currentVersion;
  final String notes;
  final String url;

  const AppUpdate({
    required this.version,
    required this.currentVersion,
    required this.notes,
    required this.url,
  });
}

/// Checks GitHub for a newer Vyro build when the app starts.
///
/// The repo is public, so the anonymous API works without a token. A release
/// is the preferred source (its APK asset is handed to the browser / package
/// installer); when the repo has no release yet the version on `main` is read
/// from `pubspec.yaml` and the releases page is offered instead.
class UpdateService {
  UpdateService._();

  static const String repo = 'jumagee7/cinesphere';
  static const String _releasesList =
      'https://api.github.com/repos/$repo/releases?per_page=20';
  static const String _releasesPage = 'https://github.com/$repo/releases';
  static const String _mainPubspec =
      'https://raw.githubusercontent.com/$repo/main/pubspec.yaml';

  static const MethodChannel _installChannel =
      MethodChannel('cinesphere/install');

  static Future<AppUpdate?> check(
      {Duration timeout = const Duration(seconds: 8)}) async {
    final current = await _currentVersion();
    if (current == null) return null;

    final release = await _latestRelease(timeout);
    if (release != null) {
      if (!isNewer(release.$1, current)) return null;
      return AppUpdate(
        version: release.$1,
        currentVersion: current,
        notes: release.$2,
        url: release.$3,
      );
    }

    final mainVersion = await _mainVersion(timeout);
    if (mainVersion == null || !isNewer(mainVersion, current)) return null;
    return AppUpdate(
      version: mainVersion,
      currentVersion: current,
      notes: '',
      url: _releasesPage,
    );
  }

  /// Downloads [url] to a temp file, calling [onProgress] with 0.0–1.0.
  /// Returns the local file path on success, or throws on error.
  /// Only available on Android; throws [UnsupportedError] on other platforms.
  static Future<String> downloadApk(
    String url, {
    required void Function(double progress) onProgress,
    CancelToken? cancelToken,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      throw UnsupportedError('APK download is only supported on Android.');
    }
    final dir = await getExternalStorageDirectory() ??
        await getApplicationCacheDirectory();
    final file = File('${dir.path}/vyro_update.apk');
    if (await file.exists()) await file.delete();

    final dio = Dio();
    await dio.download(
      url,
      file.path,
      cancelToken: cancelToken,
      onReceiveProgress: (received, total) {
        if (total > 0) onProgress(received / total);
      },
      options: Options(
        headers: {'Accept': 'application/octet-stream'},
        receiveTimeout: const Duration(minutes: 10),
      ),
    );
    return file.path;
  }

  /// Returns true when the user has already granted the install-unknown-sources
  /// permission, or the platform does not need it (< Android 8).
  static Future<bool> hasInstallPermission() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return false;
    }
    try {
      final result =
          await _installChannel.invokeMethod<bool>('hasInstallPermission');
      return result ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Opens the system Settings page that lets the user grant
  /// "Install unknown apps" for this package. Returns once the page is shown;
  /// the actual grant/deny happens asynchronously in Settings.
  static Future<void> openInstallPermissionSettings() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _installChannel
          .invokeMethod<void>('openInstallPermissionSettings');
    } catch (_) {}
  }

  /// Launches the system APK installer for the file at [apkPath].
  /// Requires the install-unknown-sources permission on Android 8+;
  /// check [hasInstallPermission] first.
  static Future<void> installApk(String apkPath) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _installChannel.invokeMethod<void>('installApk', {'path': apkPath});
    } catch (e) {
      throw Exception('Could not launch APK installer: $e');
    }
  }

  static Future<String?> _currentVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      final version = info.version.trim();
      return version.isEmpty ? null : version;
    } catch (_) {
      return null;
    }
  }

  /// `(version, notes, url)` for the newest published release that carries an
  /// installable APK, so the dialog can download and install in place. Releases
  /// without an APK (source-only tags) are skipped: they have nothing to
  /// install, so offering them would only bounce the user to the website.
  static Future<(String, String, String)?> _latestRelease(
    Duration timeout,
  ) async {
    try {
      final res = await http.get(
        Uri.parse(_releasesList),
        headers: const {'Accept': 'application/vnd.github+json'},
      ).timeout(timeout);
      if (res.statusCode != 200) return null;
      final list = jsonDecode(res.body);
      if (list is! List) return null;

      (String, String, String)? best;
      var bestVersion = '';
      for (final entry in list) {
        if (entry is! Map) continue;
        if (entry['draft'] == true || entry['prerelease'] == true) continue;

        final apk = _bestApkUrl(entry['assets'] as List?);
        if (apk == null) continue;

        final tag = (entry['tag_name'] as String? ?? '').trim();
        if (tag.isEmpty) continue;

        final version = _cleanVersion(tag);
        if (best == null || isNewer(version, bestVersion)) {
          best = (version, (entry['body'] as String? ?? '').trim(), apk);
          bestVersion = version;
        }
      }
      return best;
    } catch (_) {
      return null;
    }
  }

  /// The APK asset to hand the installer: arm64-v8a first (covers every modern
  /// phone), then a universal build, then 32-bit, then any APK attached.
  static String? _bestApkUrl(List? assets) {
    if (assets == null) return null;
    String? arm64, universal, armeabi, anyApk;
    for (final asset in assets) {
      if (asset is! Map) continue;
      final name = (asset['name'] as String? ?? '').toLowerCase();
      final download = asset['browser_download_url'] as String?;
      if (!name.endsWith('.apk') || download == null || download.isEmpty) {
        continue;
      }
      anyApk ??= download;
      if (name.contains('arm64')) {
        arm64 ??= download;
      } else if (name.contains('universal')) {
        universal ??= download;
      } else if (name.contains('armeabi') || name.contains('v7a')) {
        armeabi ??= download;
      }
    }
    return arm64 ?? universal ?? armeabi ?? anyApk;
  }

  static Future<String?> _mainVersion(Duration timeout) async {
    try {
      final res = await http.get(Uri.parse(_mainPubspec)).timeout(timeout);
      if (res.statusCode != 200) return null;
      final match =
          RegExp(r'^version:\s*([0-9]+(?:\.[0-9]+)*)', multiLine: true)
              .firstMatch(res.body);
      return match?.group(1);
    } catch (_) {
      return null;
    }
  }

  static String _cleanVersion(String raw) =>
      raw.trim().replaceFirst(RegExp(r'^[vV]'), '').split('+').first;

  /// Numeric semver comparison; `1.2.0` is newer than `1.1.9`.
  static bool isNewer(String latest, String current) {
    List<int> parts(String v) => _cleanVersion(v)
        .split('.')
        .map((p) => int.tryParse(RegExp(r'^\d+').stringMatch(p) ?? '') ?? 0)
        .toList();

    final a = parts(latest);
    final b = parts(current);
    for (var i = 0; i < 3; i++) {
      final x = i < a.length ? a[i] : 0;
      final y = i < b.length ? b[i] : 0;
      if (x != y) return x > y;
    }
    return false;
  }
}
