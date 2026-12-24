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
  static const String _releaseManifest =
      'https://raw.githubusercontent.com/$repo/main/docs/latest.json';

  static const MethodChannel _installChannel =
      MethodChannel('cinesphere/install');

  static Future<AppUpdate?> check(
      {Duration timeout = const Duration(seconds: 8)}) async {
    final current = await _currentVersion();
    if (current == null) {
      throw StateError('Could not read the installed app version.');
    }

    final android = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
    final abis = await deviceAbis();
    // Never guess arm64 when ABI detection fails: a 32-bit device would be
    // offered an APK Android cannot install. Fail visibly and retry later.
    if (android && abis.isEmpty) {
      throw StateError('Could not determine this device\'s supported APK architecture.');
    }
    final release = await _latestRelease(timeout, abis);
    if (release != null) {
      if (!isNewer(release.$1, current)) return null;
      return AppUpdate(
        version: release.$1,
        currentVersion: current,
        notes: release.$2,
        url: release.$3,
      );
    }

    // Android must only be prompted when an installable APK asset was found.
    // A generic releases-page fallback sends users to GitHub instead of showing
    // the in-app Download action.
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      throw StateError('Could not verify the latest Android release.');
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

  /// The device's ABIs, best first — `["arm64-v8a", "armeabi-v7a", …]` on a
  /// modern phone, `["armeabi-v7a"]` on a 32-bit one. Used to pick the release
  /// split that will actually install. Empty on non-Android, where there is no
  /// split to match.
  static Future<List<String>> deviceAbis() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const [];
    }
    try {
      final list =
          await _installChannel.invokeMethod<List<Object?>>('deviceAbis');
      return (list ?? const <Object?>[])
          .whereType<String>()
          .map((a) => a.trim().toLowerCase())
          .where((a) => a.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    }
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

  /// Finds the newest installable release for another device's ABI list.
  /// Used by the phone-to-TV updater so the phone never sends its own ABI split.
  static Future<AppUpdate?> latestForAbis(
    List<String> targetAbis, {
    required String currentVersion,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (targetAbis.isEmpty) {
      throw StateError('The TV did not report a supported APK architecture.');
    }
    final release = await _latestRelease(timeout, targetAbis);
    if (release == null) {
      throw StateError('No compatible TV APK was found in the latest GitHub releases.');
    }
    if (!isNewer(release.$1, currentVersion)) return null;
    return AppUpdate(
      version: release.$1,
      currentVersion: currentVersion,
      notes: release.$2,
      url: release.$3,
    );
  }

  static Future<String> currentVersion() async {
    final value = await _currentVersion();
    if (value == null) throw StateError('Could not read the installed app version.');
    return value;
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
    List<String> abis,
  ) async {
    try {
      final res = await http.get(
        Uri.parse(_releasesList),
        headers: const {'Accept': 'application/vnd.github+json'},
      ).timeout(timeout);
      if (res.statusCode != 200) return await _latestReleaseFallback(timeout, abis);
      final list = jsonDecode(res.body);
      if (list is! List) return await _latestReleaseFallback(timeout, abis);

      (String, String, String)? best;
      var bestVersion = '';
      for (final entry in list) {
        if (entry is! Map) continue;
        if (entry['draft'] == true || entry['prerelease'] == true) continue;

        final apk = _bestApkUrl(entry['assets'] as List?, abis);
        if (apk == null) continue;

        final tag = (entry['tag_name'] as String? ?? '').trim();
        if (tag.isEmpty) continue;

        final version = _cleanVersion(tag);
        if (best == null || isNewer(version, bestVersion)) {
          best = (version, (entry['body'] as String? ?? '').trim(), apk);
          bestVersion = version;
        }
      }
      return best ?? await _latestReleaseFallback(timeout, abis);
    } catch (_) {
      return _latestReleaseFallback(timeout, abis);
    }
  }

  /// Retry through GitHub's latest-release endpoint if release listing fails.
  /// Only a direct APK asset is accepted; Android never falls back to a web page.
  static Future<(String, String, String)?> _latestReleaseFallback(
    Duration timeout,
    List<String> abis,
  ) async {
    try {
      final res = await http.get(
        Uri.parse('https://api.github.com/repos/$repo/releases/latest'),
        headers: const {'Accept': 'application/vnd.github+json'},
      ).timeout(timeout);
      if (res.statusCode == 200) {
        final entry = jsonDecode(res.body);
        if (entry is Map && entry['draft'] != true && entry['prerelease'] != true) {
          final apk = _bestApkUrl(entry['assets'] as List?, abis);
          final tag = (entry['tag_name'] as String? ?? '').trim();
          if (apk != null && tag.isNotEmpty) {
            return (_cleanVersion(tag), (entry['body'] as String? ?? '').trim(), apk);
          }
        }
      }
    } catch (_) {
      // Continue to the static manifest below.
    }
    return await _latestManifest(timeout, abis);
  }

  /// Static manifest is hosted with the site and avoids depending solely on
  /// GitHub's rate-limited Releases API. It contains direct ABI-specific APK URLs.
  static Future<(String, String, String)?> _latestManifest(
    Duration timeout,
    List<String> abis,
  ) async {
    try {
      final response = await http.get(Uri.parse(_releaseManifest)).timeout(timeout);
      if (response.statusCode != 200) return null;
      final data = jsonDecode(response.body);
      if (data is! Map) return null;
      final tag = (data['tag'] as String? ?? '').trim();
      final assets = data['assets'];
      if (tag.isEmpty || assets is! Map) return null;

      String? apk;
      for (final abi in abis) {
        final value = assets[abi];
        if (value is String && isDirectApkUrl(value.trim())) {
          apk = value.trim();
          break;
        }
      }
      // A universal APK is safe when ABI detection is unavailable. Never
      // substitute arm64/ARMv7 for a different or unknown architecture.
      final universal = assets['universal'];
      if (apk == null && universal is String && isDirectApkUrl(universal.trim())) {
        apk = universal.trim();
      }
      if (apk == null) return null;
      return (_cleanVersion(tag), '', apk);
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static String? selectApkUrlForTesting(List assets, List<String> deviceAbis) =>
      _bestApkUrl(assets, deviceAbis);

  /// Whether a release asset [name] (already lowercased) targets [abi].
  static bool _assetMatchesAbi(String name, String abi) {
    // `x86` is a prefix of `x86_64`, so the 32-bit match must exclude it.
    if (abi == 'x86') return name.contains('x86') && !name.contains('x86_64');
    if (abi == 'arm64-v8a') return name.contains('arm64');
    if (abi == 'armeabi-v7a' || abi == 'armeabi') return name.contains('armeabi');
    return name.contains(abi);
  }

  /// The APK asset to hand the installer for this device.
  ///
  /// The device's own ABI wins — a 32-bit (armeabi-v7a) phone must never be
  /// handed the arm64 build, which Android rejects with
  /// `INSTALL_FAILED_NO_MATCHING_ABIS`. [deviceAbis] is best-first, so the
  /// device gets the fastest ABI it supports. A universal build covers any
  /// device, and only a release with nothing else attached falls back to a
  /// plain APK.
  static String? _bestApkUrl(List? assets, List<String> deviceAbis) {
    if (assets == null) return null;

    final apks = <String, String>{}; // lowercased asset name -> download url
    String? universal;
    for (final asset in assets) {
      if (asset is! Map) continue;
      final name = (asset['name'] as String? ?? '').toLowerCase();
      final download = asset['browser_download_url'] as String?;
      if (!name.endsWith('.apk') || download == null || download.isEmpty) {
        continue;
      }
      apks[name] = download;
      if (name.contains('universal')) universal ??= download;
    }

    for (final abi in deviceAbis) {
      for (final entry in apks.entries) {
        if (_assetMatchesAbi(entry.key, abi)) return entry.value;
      }
    }
    // No exact ABI match: only a universal APK is safe. Returning null makes
    // the caller use the manifest fallback or show a recoverable check error.
    return universal;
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

  /// Recognises direct APK links even when a query string is present.
  static bool isDirectApkUrl(String value) =>
      Uri.tryParse(value)?.path.toLowerCase().endsWith('.apk') ?? false;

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
