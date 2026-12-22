import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:cinesphere/core/services/update_service.dart';
import 'package:cinesphere/shared/widgets/update_dialog.dart';

void main() {
  group('UpdateService.isDirectApkUrl', () {
    test('accepts direct APK assets with or without query parameters', () {
      expect(UpdateService.isDirectApkUrl(
        'https://github.com/jumagee7/cinesphere/releases/download/v1/Vyro.apk'), isTrue);
      expect(UpdateService.isDirectApkUrl(
        'https://github.com/jumagee7/cinesphere/releases/download/v1/Vyro.apk?download=1'), isTrue);
      expect(UpdateService.isDirectApkUrl(
        'https://github.com/jumagee7/cinesphere/releases'), isFalse);
    });
  });


  group('UpdateService.selectApkUrlForTesting', () {
    const assets = [
      {
        'name': 'Vyro-arm64-v8a.apk',
        'browser_download_url': 'https://example.com/arm64.apk',
      },
      {
        'name': 'Vyro-armeabi-v7a.apk',
        'browser_download_url': 'https://example.com/armv7.apk',
      },
      {
        'name': 'Vyro-x86_64.apk',
        'browser_download_url': 'https://example.com/x86_64.apk',
      },
    ];

    test('selects the exact supported ABI, not the first APK', () {
      expect(
        UpdateService.selectApkUrlForTesting(assets, ['armeabi-v7a']),
        'https://example.com/armv7.apk',
      );
      expect(
        UpdateService.selectApkUrlForTesting(assets, ['x86_64']),
        'https://example.com/x86_64.apk',
      );
    });

    test('does not guess an architecture when detection fails', () {
      expect(UpdateService.selectApkUrlForTesting(assets, []), isNull);
      expect(
        UpdateService.selectApkUrlForTesting([
          {
            'name': 'Vyro-universal.apk',
            'browser_download_url': 'https://example.com/universal.apk',
          },
        ], []),
        'https://example.com/universal.apk',
      );
    });
  });

  group('UpdateService.isNewer', () {
    test('compares version parts numerically', () {
      expect(UpdateService.isNewer('1.2.0', '1.1.9'), isTrue);
      expect(UpdateService.isNewer('2.0.0', '1.99.99'), isTrue);
      expect(UpdateService.isNewer('1.0.10', '1.0.9'), isTrue);
      expect(UpdateService.isNewer('1.0.0', '1.0.0'), isFalse);
      expect(UpdateService.isNewer('1.0.0', '1.0.1'), isFalse);
    });

    test('ignores the leading v and build suffix', () {
      expect(UpdateService.isNewer('v1.1.0', '1.0.0+3'), isTrue);
      expect(UpdateService.isNewer('1.0.0+7', '1.0.0'), isFalse);
    });
  });

  testWidgets('update dialog names both versions and can be dismissed',
      (tester) async {
    const update = AppUpdate(
      version: '1.2.0',
      currentVersion: '1.0.0',
      notes: 'Playlist fixes',
      url: 'https://github.com/jumagee7/cinesphere/releases',
    );

    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: AppUpdateDialog(update: update)),
    ));

    expect(find.text('Update available'), findsOneWidget);
    expect(find.textContaining('1.2.0'), findsOneWidget);
    expect(find.textContaining('1.0.0'), findsOneWidget);
    expect(find.text('Playlist fixes'), findsOneWidget);

    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();
    expect(find.byType(AppUpdateDialog), findsNothing);
  });
}
