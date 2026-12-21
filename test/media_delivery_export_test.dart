import 'dart:convert';
import 'dart:io';

import 'package:cinesphere/core/services/media_delivery_service.dart';
import 'package:cinesphere/core/services/settings_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const storageChannel = MethodChannel('cinesphere/storage');

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storageChannel, null);
  });

  test('download/export choice survives persistence and defaults off', () {
    const item = DownloadItem(
      id: 'opt-in',
      movieId: 'opt-in',
      title: 'Opt-in export',
      imageUrl: '',
      genre: '',
      duration: '',
      badge: 'HD',
      status: DownloadStatus.pending,
      progress: 0,
      size: '1 MB',
      exportAfterDownload: true,
      deleteAfterExport: true,
    );

    final restored = DownloadItem.fromJson(item.toJson());
    expect(restored.exportAfterDownload, isTrue);
    expect(restored.deleteAfterExport, isTrue);
    final legacyJson = item.toJson()
      ..remove('exportAfterDownload')
      ..remove('deleteAfterExport');
    final legacyItem = DownloadItem.fromJson(legacyJson);
    expect(legacyItem.exportAfterDownload, isFalse);
    expect(legacyItem.deleteAfterExport, isFalse);
  });

  Future<(MediaDeliveryService, File)> createService({
    required String id,
  }) async {
    final directory =
        await Directory.systemTemp.createTemp('cinesphere_export_test_');
    final source = File(
      '${directory.path}${Platform.pathSeparator}$id.mp4',
    );
    await source.writeAsBytes([0, 1, 2, 3]);
    addTearDown(() async {
      if (await directory.exists()) await directory.delete(recursive: true);
    });

    final item = DownloadItem(
      id: id,
      movieId: id,
      title: 'Export test',
      imageUrl: '',
      genre: '',
      duration: '',
      badge: 'HD',
      status: DownloadStatus.completed,
      progress: 1,
      size: '1 MB',
      sizeMb: 1,
    );
    SharedPreferences.setMockInitialValues({
      'dl_path_$id': source.path,
      'media_delivery_queue_v1': jsonEncode([item.toJson()]),
    });

    final service = MediaDeliveryService(SettingsService());
    await service.initialize();
    addTearDown(service.dispose);
    return (service, source);
  }

  test('delete removes the file before dropping its queue entry', () async {
    final (service, source) = await createService(id: 'delete-download');

    final deleted = await service.delete('delete-download');

    expect(deleted, isTrue);
    expect(await source.exists(), isFalse);
    expect(service.downloads, isEmpty);
    expect(
      (await SharedPreferences.getInstance())
          .getString('dl_path_delete-download'),
      isNull,
    );
  });

  test('failed SAF deletion keeps the download and URI for retry', () async {
    const id = 'saf-delete-failure';
    const uri = 'content://downloads/document/123';
    const item = DownloadItem(
      id: id,
      movieId: id,
      title: 'SAF delete failure',
      imageUrl: '',
      genre: '',
      duration: '',
      badge: 'HD',
      status: DownloadStatus.completed,
      progress: 1,
      size: '1 MB',
    );
    SharedPreferences.setMockInitialValues({
      'dl_path_$id': uri,
      'media_delivery_queue_v1': jsonEncode([item.toJson()]),
    });
    final service = MediaDeliveryService(SettingsService());
    await service.initialize();
    addTearDown(service.dispose);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storageChannel, (call) async {
      expect(call.method, 'deleteSafUri');
      expect(call.arguments, {'uri': uri});
      return false;
    });

    final deleted = await service.delete(id);

    expect(deleted, isFalse);
    expect(service.downloads, hasLength(1));
    expect(
      (await SharedPreferences.getInstance()).getString('dl_path_$id'),
      uri,
    );
  });

  test('MP4 export keeps the private copy unless deletion is requested',
      () async {
    final (service, source) = await createService(id: 'keep-copy');
    var methodCalls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storageChannel, (call) async {
      expect(call.method, 'exportMp4ToDownloads');
      expect(call.arguments, {
        'sourcePath': source.path,
        'fileName': 'Export test.mp4',
        'subfolders': <String>[],
      });
      methodCalls++;
      return 'content://downloads/exported.mp4';
    });

    final result = await service.exportDownloadAsMp4('keep-copy');

    expect(methodCalls, 1);
    expect(result.location, 'content://downloads/exported.mp4');
    expect(result.sourceDeleted, isFalse);
    expect(await source.exists(), isTrue);
    expect(service.downloads, hasLength(1));
  });

  test('optional deletion removes the private file and queue item after export',
      () async {
    final (service, source) = await createService(id: 'delete-copy');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storageChannel, (call) async {
      expect(call.method, 'exportMp4ToDownloads');
      return 'content://downloads/exported.mp4';
    });

    final result = await service.exportDownloadAsMp4(
      'delete-copy',
      deleteAfterExport: true,
    );

    expect(result.sourceDeleted, isTrue);
    expect(await source.exists(), isFalse);
    expect(service.downloads, isEmpty);
    expect(
      (await SharedPreferences.getInstance()).getString('dl_path_delete-copy'),
      isNull,
    );
  });

  test('failed export leaves the private download untouched', () async {
    final (service, source) = await createService(id: 'failed-export');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storageChannel, (_) async {
      throw PlatformException(
        code: 'EXPORT_FAILED',
        message: 'Storage unavailable',
      );
    });

    await expectLater(
      service.exportDownloadAsMp4(
        'failed-export',
        deleteAfterExport: true,
      ),
      throwsA(isA<PlatformException>()),
    );

    expect(await source.exists(), isTrue);
    expect(service.downloads, hasLength(1));
  });
}
