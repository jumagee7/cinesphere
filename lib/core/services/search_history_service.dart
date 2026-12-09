import 'package:shared_preferences/shared_preferences.dart';

class SearchHistoryService {
  static const _key = 'recent_searches_v1';
  static const maxEntries = 5;

  static Future<List<String>> load() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getStringList(_key) ?? const [];
  }

  static Future<List<String>> remember(String query) async {
    final normalized = query.trim().replaceAll(RegExp(r'\s+'), ' ');
    final prefs = await SharedPreferences.getInstance();
    final searches = prefs.getStringList(_key) ?? <String>[];
    if (normalized.isEmpty) return searches;

    searches.removeWhere(
      (entry) => entry.toLowerCase() == normalized.toLowerCase(),
    );
    final updated = [normalized, ...searches].take(maxEntries).toList();
    await prefs.setStringList(_key, updated);
    return updated;
  }
}
