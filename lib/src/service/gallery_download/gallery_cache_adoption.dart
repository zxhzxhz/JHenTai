part of 'gallery_download_service.dart';

/// Outcome of turning already-cached reading pages into a download record.
class CacheAdoptionResult {
  /// The record that now owns the adopted pages, null when nothing could be
  /// adopted (no page had bytes in the image cache).
  final GalleryDownloadInfo? gallery;

  /// How many cached pages this call copied into the download directory.
  final int adoptedCount;

  /// The gallery was already fully downloaded, so nothing was touched.
  final bool alreadyDownloaded;

  const CacheAdoptionResult({
    this.gallery,
    this.adoptedCount = 0,
    this.alreadyDownloaded = false,
  });

  bool get changed => adoptedCount > 0;
}

/// Build the [GalleryDownloadRequest] needed to adopt cached pages of [gid],
/// taking the gallery metadata from the history snapshot that the details page
/// writes when it loads.
///
/// Cache adoption has no network step by design, so when there is no snapshot
/// it returns null and the caller skips adoption — the details page button
/// (which holds the full [GalleryDetail]) is the fallback.
Future<GalleryDownloadRequest?> cacheAdoptionRequestFromHistory({
  required int gid,
  String? token,
  String? title,
  String? galleryUrl,
  String? category,
  int? pageCount,
  String? group,
  bool downloadOriginalImage = false,
}) async {
  final GalleryHistoryModel? history = await historyService.getByGid(gid);
  if (history == null) {
    log.info('Skip cache adoption for $gid: no history snapshot to build the download record from');
    return null;
  }

  return GalleryDownloadRequest(
    gid: gid,
    token: token ?? history.galleryUrl.token,
    title: title ?? history.title,
    category: category ?? history.category,
    pageCount: pageCount ?? history.pageCount,
    galleryUrl: galleryUrl ?? history.galleryUrl.url,
    uploader: history.uploader,
    publishTime: history.publishTime,
    downloadOriginalImage: downloadOriginalImage,
    group: group ?? downloadSetting.defaultGalleryGroup.value ?? 'default'.tr,
    tags: history.tags.join(','),
    tagRefreshTime: DateTime.now().toString(),
    isCacheOnly: true,
  );
}

/// A cached page that can be adopted: the parsed image plus its cache file.
typedef _CachedPage = ({int serialNo, GalleryImage image, io.File file});

/// Cache adoption: turning the pages a user already read (which until now only
/// existed in the disposable image cache) into a real download record, so that
/// * a cache cleanup can no longer destroy them, and
/// * the pages the user already paid for with traffic are never fetched again.
///
/// Nothing in this file touches the network. Pages without cached bytes are
/// left to the regular download pipeline ([continueCacheOnlyDownload]).
extension GalleryCacheAdoption on GalleryDownloadService {
  /// Adopt the pages of [images] that actually have bytes in the image cache.
  ///
  /// [images] maps serialNo to the reader's parsed image — its `url` is the
  /// cache key. When the gallery already has a record, the pages are folded
  /// into that record instead of creating a second one; a fully downloaded
  /// gallery is left untouched.
  Future<CacheAdoptionResult> adoptCachedPages({
    required GalleryDownloadRequest request,
    required Map<int, GalleryImage?> images,
  }) async {
    final int gid = request.gid;

    final GalleryDownloadInfo? existing = galleryDownloadInfos[gid];
    if (existing != null) {
      if (existing.downloadProgress.downloadStatus == DownloadStatus.downloaded) {
        return CacheAdoptionResult(gallery: existing, alreadyDownloaded: true);
      }

      final List<_CachedPage> cached = await _findCachedPages(
        existing.toGalleryDownloadedData(),
        images,
        skipDownloadedIn: existing,
      );
      final int adopted = await _copyCachedPagesInto(existing, cached);
      return CacheAdoptionResult(gallery: existing, adoptedCount: adopted);
    }

    /// Resolve the cache hits before creating any row: a record without bytes
    /// on disk would just be an empty shell in the download list.
    final GalleryDownloadedData probe = _toGalleryDownloadedData(request, DownloadStatus.paused);
    final List<_CachedPage> cached = await _findCachedPages(probe, images);
    if (cached.isEmpty) {
      return const CacheAdoptionResult();
    }

    _ensureDownloadDirExists();

    if (!await _initGalleryInfo(probe)) {
      return const CacheAdoptionResult();
    }

    final GalleryDownloadInfo info = galleryDownloadInfos[gid]!;
    info.isCacheOnly = true;

    final int adopted = await _copyCachedPagesInto(info, cached);

    log.info('Adopt ${adopted}/${info.pageCount} cached pages as download: ${info.title}');

    return CacheAdoptionResult(gallery: info, adoptedCount: adopted);
  }

  /// Fold pages cached *after* a record was adopted into that record. Called
  /// when the reader closes, so completing it later does not have to re-fetch
  /// pages that are already on disk. No-op unless the record is cache-only.
  Future<int> absorbCachedPages({
    required int gid,
    required Map<int, GalleryImage?> images,
  }) async {
    final GalleryDownloadInfo? info = galleryDownloadInfos[gid];
    if (info == null || !info.isCacheOnly) {
      return 0;
    }
    if (info.downloadProgress.downloadStatus == DownloadStatus.downloading) {
      return 0;
    }

    final List<_CachedPage> cached = await _findCachedPages(
      info.toGalleryDownloadedData(),
      images,
      skipDownloadedIn: info,
    );
    if (cached.isEmpty) {
      return 0;
    }

    final int adopted = await _copyCachedPagesInto(info, cached);
    log.info('Absorb $adopted more cached pages into download $gid');
    return adopted;
  }

  /// Complete a cache-only record: fetch only what is neither downloaded nor
  /// cached. Pages whose bytes are still in the image cache are picked up by
  /// [_GalleryDownloadTaskRunner.tryLoadFromCacheInsteadDownload], so this
  /// normally only downloads the pages that were never opened.
  Future<void> continueCacheOnlyDownload(GalleryDownloadInfo gallery) async {
    final GalleryDownloadInfo? info = galleryDownloadInfos[gallery.gid];
    if (info == null) {
      return;
    }

    final DownloadStatus status = info.downloadProgress.downloadStatus;
    if (status == DownloadStatus.downloaded || status == DownloadStatus.downloading) {
      return;
    }

    /// Recompute progress from what is actually recorded before handing the
    /// gallery to the download loop — an adopted record may have been written
    /// while some rows were still marked as a previous attempt.
    await info.ensureImagesLoaded();
    _recountDownloaded(info);

    if (status == DownloadStatus.paused) {
      await resumeDownloadGallery(info);
      return;
    }

    if (await _updateGalleryDownloadStatus(info, DownloadStatus.downloading)) {
      await _startDownloadTask(info);
    }
  }

  /// Throw the adopted pages away and download the whole gallery again at
  /// original resolution. Used by the download list's refresh dialog.
  Future<void> redownloadAsOriginal(GalleryDownloadInfo gallery) async {
    final GalleryDownloadInfo? info = galleryDownloadInfos[gallery.gid];
    if (info == null) {
      return;
    }

    final GalleryDownloadRequest request = GalleryDownloadRequest(
      gid: info.gid,
      token: info.token,
      title: info.title,
      category: info.category,
      pageCount: info.pageCount,
      galleryUrl: info.galleryUrl,
      uploader: info.uploader,
      publishTime: info.publishTime,
      downloadOriginalImage: true,
      group: info.group,
      tags: info.tags,
      tagRefreshTime: info.tagRefreshTime,
      oldVersionGalleryUrl: info.oldVersionGalleryUrl,
      sortOrder: info.sortOrder,
      priority: info.priority,
    );

    log.info('Re-download as original image: ${gallery.gid}');

    /// Removes the row, its image rows and the adopted files, so no part of
    /// the cached (regular quality) copy survives.
    await deleteGallery(info);

    await downloadGallery(request);
  }

  /// Choose the URL whose bytes we can reuse for [image] — mirrors
  /// [_downloadUrlFor] but tolerates rows written before the original-URL
  /// column existed.
  String _cacheUrlFor(GalleryDownloadedData gallery, GalleryImage image) {
    return gallery.downloadOriginalImage ? (image.originalImageUrl ?? image.url) : image.url;
  }

  /// Resolve which entries of [images] have bytes in the extended_image disk
  /// cache. Pages already marked downloaded in [skipDownloadedIn] are skipped
  /// — their bytes already live in the download directory.
  Future<List<_CachedPage>> _findCachedPages(
    GalleryDownloadedData gallery,
    Map<int, GalleryImage?> images, {
    GalleryDownloadInfo? skipDownloadedIn,
  }) async {
    final List<_CachedPage> result = <_CachedPage>[];

    for (final MapEntry<int, GalleryImage?> entry in images.entries) {
      final GalleryImage? image = entry.value;
      if (image == null) {
        continue;
      }
      if (skipDownloadedIn?.images?[entry.key]?.downloadStatus == DownloadStatus.downloaded) {
        continue;
      }

      final io.File? cached = await getCachedImageFile(_cacheUrlFor(gallery, image));
      if (cached == null || !cached.existsSync()) {
        continue;
      }

      result.add((serialNo: entry.key, image: image, file: cached));
    }

    return result;
  }

  /// Copy [pages] into the gallery's download directory and record them as
  /// downloaded. The cache copies are kept — the reader may still be showing
  /// them, and the cache folder is managed by the smart cache.
  Future<int> _copyCachedPagesInto(GalleryDownloadInfo info, List<_CachedPage> pages) async {
    if (pages.isEmpty) {
      return 0;
    }

    await info.ensureImagesLoaded();
    final GalleryDownloadedData gallery = info.toGalleryDownloadedData();

    int adopted = 0;
    for (final _CachedPage page in pages) {
      final String url = _cacheUrlFor(gallery, page.image);
      final String absolutePath = DownloadPathResolver.computeImageDownloadAbsolutePath(gallery, url, page.serialNo);
      final String relativePath = DownloadPathResolver.computeImageDownloadRelativePath(gallery, url, page.serialNo);

      try {
        await io.File(absolutePath).parent.create(recursive: true);
        await page.file.copy(absolutePath);
      } catch (e, st) {
        log.error('Adopt cached image failed, gid: ${gallery.gid}, serialNo: ${page.serialNo}', e, st);
        continue;
      }

      final GalleryImage? resident = info.images?[page.serialNo];
      final GalleryImage image = (resident ?? page.image).copyWith(
        url: url,
        originalImageUrl: page.image.originalImageUrl ?? resident?.originalImageUrl,
        path: relativePath,
        downloadStatus: DownloadStatus.downloaded,
      );

      if (resident != null) {
        await _updateImageInDatabase(
          ImageCompanion(
            gid: Value(gallery.gid),
            serialNo: Value(page.serialNo),
            url: Value(image.url),
            originalImageUrl: Value(image.originalImageUrl),
            path: Value(relativePath),
            imageHash: Value(image.imageHash ?? ''),
            downloadStatusIndex: Value(DownloadStatus.downloaded.index),
          ),
        );
      } else {
        await _saveNewImageInfoInDatabase(image, page.serialNo, gallery.gid);
      }

      info.upsertImage(page.serialNo, image);
      update(['$downloadImageId::${gallery.gid}::${page.serialNo}', '$downloadImageUrlId::${gallery.gid}::${page.serialNo}']);
      adopted++;
    }

    if (adopted == 0) {
      return 0;
    }

    await info.ensureImagesLoaded();
    _recountDownloaded(info);
    update(['$galleryDownloadProgressId::${gallery.gid}']);

    /// Everything is on disk now: this is no longer a partial record, so the
    /// CACHE badge disappears and the item behaves like a normal download.
    if (info.downloadProgress.curCount >= info.pageCount) {
      await _clearCacheOnlyFlag(info);
      await _updateGalleryDownloadStatus(info, DownloadStatus.downloaded);
    }

    await _flushMetadataSave(info);
    return adopted;
  }

  /// Recount `curCount` / `hasDownloaded` from the resident image list.
  void _recountDownloaded(GalleryDownloadInfo info) {
    final List<GalleryImage?>? images = info.images;
    if (images == null) {
      return;
    }

    int downloaded = 0;
    for (int serialNo = 0; serialNo < info.pageCount; serialNo++) {
      final bool isDownloaded = images[serialNo]?.downloadStatus == DownloadStatus.downloaded;
      info.downloadProgress.hasDownloaded[serialNo] = isDownloaded;
      if (isDownloaded) {
        downloaded++;
      }
    }
    info.downloadProgress.curCount = downloaded;
  }

  /// Clear the persistent cache-only flag and refresh the download list.
  Future<void> _clearCacheOnlyFlag(GalleryDownloadInfo info) async {
    if (!info.isCacheOnly) {
      return;
    }
    info.isCacheOnly = false;
    await _updateGalleryInDatabase(
      GalleryDownloadedCompanion(gid: Value(info.gid), isCacheOnly: const Value(false)),
    );
    update([galleryCountChangedId, '$galleryDownloadProgressId::${info.gid}', '$galleryDownloadSuccessId::${info.gid}']);
  }
}