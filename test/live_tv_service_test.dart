import 'package:cinesphere/core/models/live_channel.dart';
import 'package:cinesphere/core/services/live_tv_service.dart';
import 'package:cinesphere/core/services/sports_score_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const source = LiveSource(
    id: 'sports',
    name: 'Sports',
    m3uUrl: 'https://example.com/sports.m3u',
    isBuiltIn: true,
  );

  group('parseM3u', () {
    test('parses channels with attrs, groups and guide url', () {
      const body = '''#EXTM3U x-tvg-url="https://epg.example.com/guide.xml.gz"
#EXTINF:-1 tvg-id="beINSportsFR.fr@SD" tvg-logo="https://x/logo.png" group-title="Sports;Football",beIN Sports (1080p)
https://stream.example.com/bein.m3u8
#EXTINF:-1 tvg-id="Eurosport.uk@SD" group-title="Sports",Eurosport
https://stream.example.com/euro.m3u8
''';
      final r = LiveTvService.parseM3u(body, source);
      expect(r.guideUrl, 'https://epg.example.com/guide.xml.gz');
      expect(r.channels, hasLength(2));

      final ch = r.channels.first;
      expect(ch.name, 'beIN Sports (1080p)');
      expect(ch.streamUrl, 'https://stream.example.com/bein.m3u8');
      expect(ch.tvgId, 'beINSportsFR.fr@SD');
      expect(ch.logoUrl, 'https://x/logo.png');
      expect(ch.groups, ['Sports', 'Football']);
      expect(ch.sourceId, 'sports');
      expect(ch.sourceName, 'Sports');
      expect(ch.id, 'sports|https://stream.example.com/bein.m3u8');
    });

    test('handles missing attrs and blank lines', () {
      const body = '''#EXTM3U

#EXTINF:-1,Plain Channel
https://a.example.com/1.ts
#EXTINF:-1 tvg-id="x",Second

https://a.example.com/2.m3u8
''';
      final r = LiveTvService.parseM3u(body, source);
      expect(r.channels, hasLength(2));
      expect(r.channels[0].name, 'Plain Channel');
      expect(r.channels[0].tvgId, '');
      expect(r.channels[0].groups, isEmpty);
      expect(r.channels[0].logoUrl, isNull);
      expect(r.channels[1].streamUrl, 'https://a.example.com/2.m3u8');
      expect(r.guideUrl, isNull);
    });

    test('preserves per-channel VLC and Kodi request headers', () {
      const body = '''#EXTM3U
#EXTINF:-1 tvg-id="secure",Secure channel
#EXTVLCOPT:http-user-agent=Custom Player
#EXTVLCOPT:http-referrer=https://provider.example/
#EXTVLCOPT:http-cookie=session=abc
https://stream.example.com/secure.m3u8
''';
      final parsed = LiveTvService.parseM3u(body, source);
      expect(parsed.channels, hasLength(1));
      expect(parsed.channels.single.headers, {
        'User-Agent': 'Custom Player',
        'Referer': 'https://provider.example/',
        'Cookie': 'session=abc',
      });
    });

    test('parses Kodi stream headers and single-quoted attributes', () {
      const body = '''#EXTM3U
#EXTINF:-1 tvg-id='secure' group-title='Sports',Secure channel
#KODIPROP:inputstream.adaptive.stream_headers=User-Agent=Kodi Player|Referer=https://provider.example/
https://stream.example.com/secure
''';
      final parsed = LiveTvService.parseM3u(body, source);
      expect(parsed.channels, hasLength(1));
      expect(parsed.channels.single.tvgId, 'secure');
      expect(parsed.channels.single.groups, ['Sports']);
      expect(parsed.channels.single.headers, {
        'User-Agent': 'Kodi Player',
        'Referer': 'https://provider.example/',
      });
    });

    test('skips EXTINF without a following URL and VLC opts', () {
      const body = '''#EXTM3U
#EXTINF:-1 tvg-id="a",No URL
#EXTVLCOPT:http-user-agent=Mozilla
#EXTINF:-1 tvg-id="b",Has URL
https://b.example.com/x.m3u8
''';
      final r = LiveTvService.parseM3u(body, source);
      expect(r.channels, hasLength(1));
      expect(r.channels.single.name, 'Has URL');
    });
  });

  group('isHlsUrl', () {
    test('recognizes case-insensitive HLS paths with query parameters', () {
      expect(LiveTvService.isHlsUrl('https://cdn.example/Live.M3U8?token=x'), isTrue);
      expect(LiveTvService.isHlsUrl('https://cdn.example/live?format=hls',
          contentType: 'application/vnd.apple.mpegurl'), isTrue);
      expect(LiveTvService.isHlsUrl('https://cdn.example/movie.mp4'), isFalse);
    });
  });

  group('parseXmltvTime', () {
    test('parses offset times to UTC', () {
      // 2024-01-01 20:00 at +03:00 == 17:00 UTC
      final t = LiveTvService.parseXmltvTime('20240101 200000 +0300');
      expect(t, DateTime.utc(2024, 1, 1, 17, 0));
    });

    test('handles negative offsets and missing offset', () {
      final neg = LiveTvService.parseXmltvTime('20240615 120000 -0500');
      expect(neg, DateTime.utc(2024, 6, 15, 17, 0));
      expect(LiveTvService.parseXmltvTime(null), isNull);
      expect(LiveTvService.parseXmltvTime('garbage'), isNull);
    });
  });


group('SportsScoreService.parseScoreboard', () {
  test('parses fixtures with scores and status', () {
    const body = '''{
      "events": [{
        "name": "Arsenal at Chelsea",
        "date": "2026-12-12T15:00Z",
        "competitions": [{
          "status": {"type": {"state": "in", "detail": "67'"}},
          "competitors": [
            {"homeAway": "home", "score": "2",
             "team": {"displayName": "Chelsea", "logo": "http://l/c.png"}},
            {"homeAway": "away", "score": "1",
             "team": {"displayName": "Arsenal", "logo": "http://l/a.png"}}
          ]
        }]
      }, {
        "name": "Spurs at Villa",
        "date": "2026-12-13T15:00Z",
        "competitions": [{
          "status": {"type": {"state": "pre", "detail": "Sat, December 13th at 10:00 AM EST"}},
          "competitors": [
            {"homeAway": "home", "score": "0",
             "team": {"displayName": "Aston Villa"}},
            {"homeAway": "away", "score": "0",
             "team": {"displayName": "Tottenham"}}
          ]
        }]
      }]
    }''';
    final matches = SportsScoreService.parseScoreboard(body, 'eng.1', 'Premier League');
    expect(matches, hasLength(2));
    expect(matches[0].isLive, isTrue);
    expect(matches[0].homeScore, 2);
    expect(matches[0].awayScore, 1);
    expect(matches[0].homeTeam, 'Chelsea');
    expect(matches[0].detail, "67'");
    expect(matches[1].isLive, isFalse);
    expect(matches[1].leagueName, 'Premier League');
  });
});

}
