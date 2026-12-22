import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Persists positive provider-level camera-copy detections for catalogue cards.
class CameraCopyStatusService extends ChangeNotifier {
  CameraCopyStatusService._() { unawaited(_load()); }
  static final CameraCopyStatusService instance = CameraCopyStatusService._();
  static const String _keyPrefix = 'camera_copy_tmdb_';
  final Set<int> _cameraCopyIds = <int>{};
  bool _loaded = false;
  bool isCameraCopy(int tmdbId) =>
      StreamSourceClassifier.isKnownCameraCopyId(tmdbId) ||
      (tmdbId > 0 && _cameraCopyIds.contains(tmdbId));
  Future<void> _load() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      for (final key in preferences.getKeys()) {
        if (!key.startsWith(_keyPrefix) || preferences.getBool(key) != true) continue;
        final id = int.tryParse(key.substring(_keyPrefix.length));
        if (id != null && id > 0) _cameraCopyIds.add(id);
      }
    } catch (_) {
      // Preference failures must not interrupt playback or card rendering.
    } finally {
      _loaded = true;
      notifyListeners();
    }
  }
  void markCameraCopy(int tmdbId) {
    if (tmdbId <= 0 || !_cameraCopyIds.add(tmdbId)) return;
    notifyListeners();
    unawaited(_persist(tmdbId));
  }
  Future<void> _persist(int tmdbId) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setBool('$_keyPrefix$tmdbId', true);
    } catch (_) {
      // Keep the in-memory warning if persistence is unavailable.
    }
  }
  @visibleForTesting
  bool get isLoaded => _loaded;
}
