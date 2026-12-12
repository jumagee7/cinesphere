import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// One soccer fixture from ESPN's public scoreboard API (no key needed).
class SoccerMatch {
  final String league;
  final String leagueName;
  final String homeTeam;
  final String awayTeam;
  final String? homeLogo;
  final String? awayLogo;
  final int? homeScore;
  final int? awayScore;

  /// 'pre' | 'in' | 'post'
  final String state;

  /// Status text: "67'", "HT", "Scheduled", "FT" etc.
  final String detail;
  final DateTime? startTime;

  /// Broadcasters carrying this fixture (e.g. "Peacock", "Sky Sports",
  /// "beIN"), from ESPN's broadcast metadata — empty when unknown.
  final List<String> broadcasters;

  const SoccerMatch({
    required this.league,
    required this.leagueName,
    required this.homeTeam,
    required this.awayTeam,
    required this.state,
    required this.detail,
    this.homeScore,
    this.awayScore,
    this.homeLogo,
    this.awayLogo,
    this.startTime,
    this.broadcasters = const [],
  });

  bool get isLive => state == 'in';
  bool get isFinished => state == 'post';
}

/// Today's football fixtures across the major leagues, for the Live TV
/// screen's "what's on" strip. Results are cached briefly — scores move
/// slowly and the API is rate-limited.
class SportsScoreService extends ChangeNotifier {
  SportsScoreService({http.Client? client})
      : _client = client ?? http.Client();

  /// Ordered by global popularity — the strip and any league grouping read
  /// better when the biggest competitions come first.
  static const _leagues = <String, String>{
    'eng.1': 'Premier League',
    'uefa.champions': 'Champions League',
    'esp.1': 'La Liga',
    'ger.1': 'Bundesliga',
    'ita.1': 'Serie A',
    'fra.1': 'Ligue 1',
    'eng.fa': 'FA Cup',
    'uefa.europa': 'Europa League',
    'eng.league_cup': 'Carabao Cup',
    'eng.2': 'Championship',
    'ned.1': 'Eredivisie',
    'por.1': 'Liga Portugal',
    'fifa.world': 'World Cup',
    'usa.1': 'MLS',
    'mex.1': 'Liga MX',
    'arg.1': 'Argentina',
    'bra.1': 'Brazil',
    'eng.3': 'League One',
    'eng.4': 'League Two',
    'eng.w.1': 'WSL',
    'eng.trophy': 'EFL Trophy',
    'uefa.europa.conf': 'Conference League',
  };

  static const _cacheFor = Duration(minutes: 3);

  final http.Client _client;
  List<SoccerMatch> _matches = [];
  bool _loading = false;
  DateTime? _fetchedAt;
  bool _loaded = false;

  List<SoccerMatch> get matches => List.unmodifiable(_matches);
  bool get isLoading => _loading;
  bool get loaded => _loaded;

  /// Popularity rank of a league code — lower sorts first.
  static int leagueRank(String code) {
    final keys = _leagues.keys.toList();
    final i = keys.indexOf(code);
    return i < 0 ? keys.length : i;
  }

  /// Live matches first, then by league popularity, then kickoff time —
  /// the strip is about "what can I watch right now".
  List<SoccerMatch> get ordered {
    int rank(SoccerMatch m) => m.isLive ? 0 : m.isFinished ? 2 : 1;
    return List.of(_matches)..sort((a, b) {
        final r = rank(a).compareTo(rank(b));
        if (r != 0) return r;
        final l = leagueRank(a.league).compareTo(leagueRank(b.league));
        if (l != 0) return l;
        final t = (a.startTime ?? DateTime(0))
            .compareTo(b.startTime ?? DateTime(0));
        return t != 0 ? t : a.leagueName.compareTo(b.leagueName);
      });
  }

  Future<void> fetch({bool force = false}) async {
    if (_loading) return;
    if (!force &&
        _fetchedAt != null &&
        DateTime.now().difference(_fetchedAt!) < _cacheFor) {
      return;
    }
    _loading = true;
    notifyListeners();
    try {
      final results = await Future.wait(
        _leagues.entries.map((e) => _fetchLeague(e.key, e.value)),
        eagerError: false,
      );
      _matches = results.expand((l) => l).toList();
      _fetchedAt = DateTime.now();
      _loaded = true;
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  Future<List<SoccerMatch>> _fetchLeague(String code, String name) async {
    try {
      final res = await _client
          .get(
            Uri.parse(
              'https://site.api.espn.com/apis/site/v2/sports/soccer/$code/scoreboard',
            ),
            headers: {'User-Agent': 'Vyro/1.0'},
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) return const [];
      return parseScoreboard(res.body, code, name);
    } catch (_) {
      return const [];
    }
  }

  @visibleForTesting
  static List<SoccerMatch> parseScoreboard(
    String body,
    String leagueCode,
    String leagueName,
  ) {
    final decoded = jsonDecode(body);
    final events = (decoded is Map ? decoded['events'] : null) as List? ??
        const [];
    final out = <SoccerMatch>[];
    for (final e in events) {
      if (e is! Map) continue;
      final comps = e['competitions'] as List?;
      if (comps == null || comps.isEmpty) continue;
      final comp = comps.first as Map;
      final status = (comp['status'] as Map?)?['type'] as Map?;
      final stateRaw = status?['state'] as String? ?? 'pre';
      final state = switch (stateRaw) {
        'in' => 'in',
        'post' => 'post',
        _ => 'pre',
      };
      final detail = (comp['status'] as Map?)?['type']?['detail'] as String? ??
          status?['shortDetail'] as String? ??
          '';
      String? home, away;
      int? hs, as_;
      String? hl, al;
      for (final c in (comp['competitors'] as List? ?? const [])) {
        if (c is! Map) continue;
        final team = c['team'] as Map?;
        final display = team?['displayName'] as String? ?? '';
        final score = c['score'] as String?;
        final logo = team?['logo'] as String?;
        if (c['homeAway'] == 'home') {
          home = display;
          hs = score == null ? null : int.tryParse(score);
          hl = logo;
        } else {
          away = display;
          as_ = score == null ? null : int.tryParse(score);
          al = logo;
        }
      }
      if (home == null || away == null) continue;
      final broadcasters = <String>[];
      for (final b in (comp['broadcasts'] as List? ?? const [])) {
        if (b is! Map) continue;
        final names = b['names'] as List? ?? const [];
        for (final n in names) {
          if (n is String && n.trim().isNotEmpty) {
            broadcasters.add(n.trim());
          }
        }
      }
      out.add(SoccerMatch(
        league: leagueCode,
        leagueName: leagueName,
        homeTeam: home,
        awayTeam: away,
        homeScore: hs,
        awayScore: as_,
        homeLogo: hl,
        awayLogo: al,
        state: state,
        detail: detail,
        startTime: DateTime.tryParse(e['date'] as String? ?? ''),
        broadcasters: broadcasters,
      ));
    }
    return out;
  }
}
