/// A single linear TV channel parsed from an M3U playlist.
class LiveChannel {
  /// Stable identity for the channel row: source id + stream URL.
  final String id;
  final String name;
  final String? logoUrl;
  final String streamUrl;

  /// `tvg-id` attribute — the key XMLTV `<programme channel="...">` uses.
  final String tvgId;

  /// `group-title` attributes split on ';' (iptv-org style multi-category).
  final List<String> groups;

  final String sourceId;
  final String sourceName;

  /// Per-channel HTTP headers supplied by an M3U playlist.
  final Map<String, String> headers;

  const LiveChannel({
    required this.id,
    required this.name,
    required this.streamUrl,
    required this.tvgId,
    required this.groups,
    required this.sourceId,
    required this.sourceName,
    this.headers = const {},
    this.logoUrl,
  });
}

/// One XMLTV programme overlapping "now" for a channel.
class EpgProgramme {
  final DateTime start;
  final DateTime stop;
  final String title;
  final String? description;

  const EpgProgramme({
    required this.start,
    required this.stop,
    required this.title,
    this.description,
  });
}

/// A configured M3U playlist source.
class LiveSource {
  final String id;
  final String name;
  final String m3uUrl;
  final bool enabled;
  final bool isBuiltIn;

  const LiveSource({
    required this.id,
    required this.name,
    required this.m3uUrl,
    this.enabled = true,
    this.isBuiltIn = false,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'm3uUrl': m3uUrl,
        'enabled': enabled,
        'isBuiltIn': isBuiltIn,
      };

  factory LiveSource.fromJson(Map<String, dynamic> j) => LiveSource(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        m3uUrl: j['m3uUrl'] as String? ?? '',
        enabled: j['enabled'] as bool? ?? true,
        isBuiltIn: j['isBuiltIn'] as bool? ?? false,
      );
}
