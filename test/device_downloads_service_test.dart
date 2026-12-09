import 'package:flutter_test/flutter_test.dart';

import 'package:cinesphere/core/models/device_video_file.dart';
import 'package:cinesphere/core/services/device_downloads_service.dart';

void main() {
  group('DeviceDownloadsService.toDownloadItem', () {
    test('organizes files in a Series season folder as episodes', () {
      final item = DeviceDownloadsService.toDownloadItem(
        const DeviceVideoFile(
          id: 17,
          uri: 'content://media/external/video/media/17',
          displayName: "Orange Is the New Black - S03E01 - Mother's Day.mp4",
          relativePath:
              'Download/Vyro/Series/Orange Is the New Black/Season 3/',
          sizeBytes: 1024 * 1024,
          durationMs: 3600000,
        ),
      );

      expect(item.seriesName, 'Orange Is the New Black');
      expect(item.season, 3);
      expect(item.episode, 1);
      expect(item.episodeTitle, "Mother's Day");
      expect(item.title, contains('S03E01'));
    });

    test('infers a series from a season and episode filename', () {
      final item = DeviceDownloadsService.toDownloadItem(
        const DeviceVideoFile(
          id: 18,
          uri: 'content://media/external/video/media/18',
          displayName: 'Example.Show.S02E04.The.Return.mp4',
          relativePath: 'Download/',
          sizeBytes: 0,
          durationMs: 0,
        ),
      );

      expect(item.seriesName, 'Example.Show');
      expect(item.season, 2);
      expect(item.episode, 4);
    });

    test('keeps ordinary downloaded videos in Movies', () {
      final item = DeviceDownloadsService.toDownloadItem(
        const DeviceVideoFile(
          id: 19,
          uri: 'content://media/external/video/media/19',
          displayName: 'My Movie.mp4',
          relativePath: 'Download/Vyro/Movies/',
          sizeBytes: 1024,
          durationMs: 60000,
        ),
      );

      expect(item.season, isNull);
      expect(item.seriesName, isNull);
      expect(item.title, 'My Movie');
    });
  });

  test('rejects malformed MediaStore entries', () {
    expect(
      () => DeviceVideoFile.fromMap({
        'id': 1,
        'uri': '/storage/emulated/0/Download/video.mp4',
        'displayName': 'video.mp4',
        'relativePath': 'Download/',
      }),
      throwsFormatException,
    );
  });

  test('matches shared Downloads paths but not app-specific storage paths',
      () {
    const video = DeviceVideoFile(
      id: 20,
      uri: 'content://media/external/video/media/20',
      displayName: 'My Movie.mp4',
      relativePath: 'Download/Vyro/Movies/',
      sizeBytes: 1024,
      durationMs: 60000,
    );

    expect(
      DeviceDownloadsService.contentUriForPath(
        '/storage/emulated/0/Download/Vyro/Movies/My Movie.mp4',
        [video],
      ),
      video.uri,
    );
    expect(
      DeviceDownloadsService.contentUriForPath(
        '/storage/emulated/0/Android/data/com.example.app/files/Download/'
        'Vyro/Movies/My Movie.mp4',
        [video],
      ),
      isNull,
    );
  });
}
