import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/setting/download_setting.dart';

/// [DownloadSetting] initializes its path fields in `doInitBean`, which needs
/// the path service. Tests only exercise the config serialization, so the path
/// fields are stubbed out instead.
DownloadSetting newSetting() {
  return DownloadSetting()
    ..defaultDownloadPath = '/tmp/download'
    ..downloadPath = '/tmp/download'.obs
    ..defaultExtraGalleryScanPath = '/tmp/local_gallery'
    ..extraGalleryScanPath = <String>['/tmp/local_gallery'].obs
    ..singleImageSavePath = '/tmp/save'.obs
    ..tempDownloadPath = '/tmp'.obs;
}

/// A config as written by a release that did not know about the cache
/// auto-save setting yet.
String legacyConfig({int? autoSaveCachedThreshold}) {
  return jsonEncode({
    'downloadPath': '/tmp/download',
    'extraGalleryScanPath': ['/tmp/local_gallery'],
    'singleImageSavePath': '/tmp/save',
    'downloadOriginalImageByDefault': false,
    'defaultGalleryGroup': null,
    'defaultArchiveGroup': null,
    'prioritizeRecentGalleryGroups': true,
    'recentGalleryGroups': <String>[],
    'downloadTaskConcurrency': 6,
    'maximum': 2,
    'period': 1000,
    'downloadAllGalleriesOfSamePriority': false,
    'useJH2UpdateGallery': false,
    'archiveDownloadIsolateCount': 1,
    'manageArchiveDownloadConcurrency': true,
    'deleteArchiveFileAfterDownload': true,
    'restoreTasksAutomatically': false,
    if (autoSaveCachedThreshold != null) 'autoSaveCachedThreshold': autoSaveCachedThreshold,
  });
}

void main() {
  test('recent gallery groups can be disabled', () {
    DownloadSetting setting = newSetting();
    setting.recentGalleryGroups = ['recent', 'older'];

    expect(setting.preferredGalleryGroups, ['recent', 'older']);

    setting.prioritizeRecentGalleryGroups.value = false;
    expect(setting.preferredGalleryGroups, isEmpty);
  });

  group('cache auto save settings', () {
    test('defaults to off with an 80% threshold', () {
      DownloadSetting setting = newSetting();

      expect(setting.autoSaveCachedAsDownload.value, isFalse);
      expect(setting.autoSaveCachedThreshold.value, 80);
    });

    test('config round-trip keeps both values', () {
      DownloadSetting setting = newSetting();
      setting.autoSaveCachedAsDownload.value = true;
      setting.autoSaveCachedThreshold.value = 35;

      String config = setting.toConfigString();

      DownloadSetting restored = newSetting()..applyBeanConfig(config);
      expect(restored.autoSaveCachedAsDownload.value, isTrue);
      expect(restored.autoSaveCachedThreshold.value, 35);
    });

    test('configs written before the setting existed keep the defaults', () {
      DownloadSetting setting = newSetting();

      /// Same shape as a config written by an older release: the mandatory
      /// fields are there, the two new keys are not.
      setting.applyBeanConfig(legacyConfig());

      expect(setting.autoSaveCachedAsDownload.value, isFalse);
      expect(setting.autoSaveCachedThreshold.value, 80);
    });

    test('out of range thresholds are clamped', () {
      DownloadSetting setting = newSetting();

      setting.applyBeanConfig(legacyConfig(autoSaveCachedThreshold: 420));
      expect(setting.autoSaveCachedThreshold.value, 100);

      setting.applyBeanConfig(legacyConfig(autoSaveCachedThreshold: -5));
      expect(setting.autoSaveCachedThreshold.value, 0);
    });
  });
}