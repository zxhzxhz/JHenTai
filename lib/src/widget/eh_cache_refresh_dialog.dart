import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/utils/route_util.dart';

import '../config/ui_config.dart';

/// How a cache-only download record should be completed.
enum CacheRefreshChoice {
  /// Fetch only the pages that are neither downloaded nor cached, keeping the
  /// adopted pages and the current (regular) image quality.
  continueDownload,

  /// Throw the adopted pages away and download the whole gallery at original
  /// resolution.
  originalDownload,
}

/// Refresh dialog for a download record that was created from reading cache.
///
/// Both options are shown as explicit action tiles instead of plain buttons so
/// the trade-off (cheap completion vs. full original-quality download) is
/// readable at a glance.
class EHCacheRefreshDialog extends StatelessWidget {
  /// Downloaded / total pages, shown so the user knows how much is missing.
  final int downloadedCount;
  final int totalCount;

  const EHCacheRefreshDialog({
    Key? key,
    required this.downloadedCount,
    required this.totalCount,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('refreshCacheDownload'.tr),
      contentPadding: const EdgeInsets.only(top: 8, bottom: 8),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${'cacheDownloadProgress'.tr}: $downloadedCount / $totalCount',
            style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
          ).paddingOnly(left: 24, right: 24, bottom: 8),
          _buildAction(
            context,
            icon: Icons.download_for_offline_outlined,
            title: 'continueDownload'.tr,
            subtitle: 'continueDownloadHint'.tr,
            choice: CacheRefreshChoice.continueDownload,
          ),
          _buildAction(
            context,
            icon: Icons.hd_outlined,
            title: 'downloadCacheOriginal'.tr,
            subtitle: 'downloadCacheOriginalHint'.tr,
            choice: CacheRefreshChoice.originalDownload,
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: backRoute, child: Text('cancel'.tr)),
      ],
      actionsPadding: const EdgeInsets.only(left: 24, right: 24, bottom: 12),
    );
  }

  Widget _buildAction(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String subtitle,
    required CacheRefreshChoice choice,
  }) {
    return InkWell(
      onTap: () => backRoute(result: choice),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, color: UIConfig.resumePauseButtonColor(context)),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title),
                  const SizedBox(height: 2),
                  Text(subtitle, style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}