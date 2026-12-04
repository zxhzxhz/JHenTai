# 缓存转下载（Cache → Download）设计说明

> 实现时间：**2026-12-04**
> 目标：把阅读时产生的临时缓存「转正」为持久化下载记录 —— 不在清理缓存后重新下载，也不为已经看过的页面重复消耗流量。

---

## 1. 一句话设计

**阅读缓存只是「字节恰好还在磁盘上」；下载记录才是「这些字节归我所有」。**
本功能做两件事：

1. **认领**（Adopt）：把图片缓存里已经存在的字节**复制**到下载目录，并在 `gallery_downloaded` / `image` 表里落一条真实记录；
2. **补全**（Complete）：记录上提供「继续下载 / 原图下载」两条路径，前者只抓既没缓存也没下载的页面。

关键点：**缓存文件是复制而不是移动**。缓存仍归 Smart Cache 管理（保留期/空间上限），下载目录的副本独立存在，所以清理缓存不会毁掉下载项；反过来用户清空下载也不会破坏正在读的页面。

---

## 2. 数据结构

### 2.1 新增列 `gallery_downloaded.is_cache_only`（schema 26 → 27）

```dart
BoolColumn get isCacheOnly => boolean().withDefault(const Constant(false))();
```

- `true` = 这条记录只包含「从阅读缓存认领来的页面」，必然是**不完整**的；
- 全部页面落盘后自动置 `false`（见 §5.1），徽标随之消失，行为与普通下载项完全一致；
- 迁移用 `TableMigration(galleryDownloaded, newColumns: [...])`（该表新增列的既有做法；NOT NULL + default 无法原地 ADD COLUMN）；
- 老 metadata 文件没有这个字段，`gallery_metadata_store.read()` 里 `putIfAbsent('isCacheOnly', () => false)` 兜底（drift 的 `fromJson<bool>` 遇 null 会抛）。

### 2.2 页面 → 文件的落点

沿用现有下载目录结构，不新增路径规则：

```
<downloadPath>/<gid> - <sanitizedTitle>/<serialNo>.<ext>     ← 下载目录（持久）
<数据目录>/cache/<md5(imageUrl)>                              ← 图片缓存（可清理）
```

DB 里 `image.path` 存**相对路径**（相对 `pathService.getVisibleDir()`），读取时用
`DownloadPathResolver.computeImageDownloadAbsolutePathFromRelativePath()` 还原——与既有下载项一致。

---

## 3. 认领（adoption）实现

新文件 `lib/src/service/gallery_download/gallery_cache_adoption.dart`（`part of gallery_download_service.dart`，因此能直接访问服务的私有成员）。

| 方法 | 作用 |
|---|---|
| `adoptCachedPages(request, images)` | 把 `images`（serialNo → 阅读器已解析的 `GalleryImage`）里**缓存文件确实存在**的页复制进下载目录，并落库；已有记录则合并进去，已下载完成则原样返回 |
| `absorbCachedPages(gid, images)` | 阅读页关闭时，把「认领之后又看过的页」补进同一条 CACHE 记录 |
| `continueCacheOnlyDownload(info)` | 只补缺失页：`paused` 走 `resumeDownloadGallery`，其它状态重启任务 |
| `redownloadAsOriginal(info)` | 丢弃已认领的页（文件 + 行 + 目录），以 `downloadOriginalImage = true` 重建记录并整本重下 |
| `cacheAdoptionRequestFromHistory(...)` | 用**历史记录快照**补全 `category / uploader / publishTime / tags`（阅读页本身没有这些字段） |

### 3.1 缓存键

图片缓存键就是 `md5(imageUrl)`（`extended_image_library` 的 `getCachedImageFile`）。所以认领时用阅读器里那个**已经解析出来的 URL** 去查缓存文件，命中即复制：

```dart
final io.File? cached = await getCachedImageFile(_cacheUrlFor(gallery, image));  // 命中还会打一次 cache hit 统计
```

> 副作用是正向的：`getCachedImageFile` 会发出 `ExtendedImageCacheEventType.hit`，Smart Cache 的 `lastAccessAt` 因此被刷新，这些文件不会一边认领一边被淘汰。

### 3.2 为什么先探缓存再建记录

`adoptCachedPages` 先解析出「真正有缓存字节的页」，**只有非空才创建 DB 行**。否则会在下载列表里留下一条 0 页的空壳记录。

---

## 4. 三个入口

### 4.1 阅读器自动转存（静默）

- 设置项：`设置 → 下载 → 观看时自动保存为下载`（默认**关**，阈值默认 **80%**，可 0–100 调整）
- 口径：**已实际浏览的独立页数 / 总页数**，即 `ReadPageState.viewedPages`（`recordReadProgress` 里加入）。
  拖动进度条跳到最后一页只会让 `viewedPages` 多 1 项，**不会**触发转存。
- 触发：`viewedPages.length * 100 >= threshold * pageCount`，且该 gid 还没有下载记录。
- 重试：页面的字节可能还在传输中，因此**首次跨过阈值就试一次**，之后每多看 5 页再试（`_cacheAdoptionRetryStep`），直到真的认领到内容或已存在记录。
- 完全离线：只用「历史快照 + 缓存文件」，不发任何请求。历史快照缺失时直接跳过（此时可用详情页按钮）。

### 4.2 阅读页关闭时增量吸收

`ReadPageLogic.onClose` → `absorbCachedPages(gid, _currentImages())`：把阈值触发之后又看的页面并进同一条 CACHE 记录（PRD 边界情况 4）。没有 CACHE 记录时是 no-op。

### 4.3 详情页「缓存转下载」按钮（种子按钮右侧）

- 一键，**不弹**分组 / 原图画质对话框，使用 `defaultGalleryGroup`；
- 已存在记录 → `continueCacheOnlyDownload`（没完成就补全）；已完成 → 置灰并提示 `alreadyDownloaded`；
- 没有记录 → 直接 `downloadGallery(request)`：解析 href / 图片页（这一步通常命中 Smart Cache 的页面缓存），然后**每张图先走 `tryLoadFromCacheInsteadDownload`**，缓存里有的复制、没有的才联网。
  也就是说：即使详情页拿不到「哪些页已缓存」，缓存页依然零流量。
- 这条路径创建的是普通下载项（`isCacheOnly = false`）。原因是：从详情页看这是一次「整本下载」，若用户从未读过（无缓存）就不该显示 CACHE 徽标 —— 与产品确认过的「退化为普通下载」一致。

---

## 5. 状态流转

| 触发入口 | 前置条件 | 网络 | 标识 | 弹窗 |
|---|---|---|---|---|
| 阅读器自动 | 已浏览比例 ≥ 阈值，且无记录 | **无** | `CACHE` | 否 |
| 阅读页关闭 | 存在 CACHE 记录 | 无 | `CACHE` | 否 |
| 详情页按钮 | 点击 | 仅缺页 | 下载中 → 完成后无标识 | 否 |
| 列表 `Refresh` → 继续下载 | 手动 | 仅缺页 | 完成后无标识 | 是 |
| 列表 `Refresh` → 原图下载 | 手动（需登录） | 整本原图 | 变为 `原图` | 是 |

### 5.1 徽标何时消失

两个地方会调用 `_clearCacheOnlyFlag`：

1. `_copyCachedPagesInto` 结束时若 `curCount >= pageCount`（一次认领就凑齐了整本）；
2. `_updateProgressAfterImageDownloaded` 里状态 CAS 成 `downloaded` 之后。

清除时同时写 DB、刷新 `galleryDownloadProgressId` / `galleryDownloadSuccessId`，列表与宫格的 CACHE 徽标立即消失。

### 5.2 与「恢复全部」的关系

`resumeAllDownloadGallery` **故意跳过** `isCacheOnly` 的记录：认领缓存不是用户发起的下载，自动恢复不应该凭空消耗流量。补全只通过显式 Refresh / 详情页按钮触发。

---

## 6. UI 位置速查

| 元素 | 文件 |
|---|---|
| 设置项（开关 + 滑块） | `lib/src/pages/setting/download/setting_download_page.dart`（紧跟「默认原图下载」之后） |
| 配置读写 | `lib/src/setting/download_setting.dart` |
| 列表徽标 / Refresh 按钮 | `lib/src/pages/download/list/gallery/gallery_list_download_page.dart` |
| 宫格徽标 | `lib/src/pages/download/grid/mixin/grid_download_page_mixin.dart`（`GridGallery`，与 `原图` 徽标同一套样式，文字换成 `CACHE`） |
| 宫格 Refresh 按钮 | `lib/src/pages/download/grid/gallery/gallery_grid_download_page.dart` |
| Refresh 选择弹窗 | `lib/src/widget/eh_cache_refresh_dialog.dart`（`CacheRefreshChoice`） |
| 弹窗调用 | `lib/src/pages/download/mixin/gallery/gallery_download_page_logic_mixin.dart` → `handleRefreshCacheDownload` |
| 详情页按钮 | `lib/src/pages/details/details_page.dart` → `_buildCacheToDownloadButton`（在 `_buildTorrentButton` 之后） |
| 详情页逻辑 | `lib/src/pages/details/details_page_logic.dart` → `handleTapCacheToDownload` |
| 阅读器触发 | `lib/src/pages/read/read_page_logic.dart` → `_maybeAutoSaveCachedPages` / `_autoSaveCachedPages` / `onClose` |
| i18n（6 语言） | `lib/src/l18n/{en_US,zh_CN,zh_TW,ko_KR,pt_BR,ru_RU}.dart` |

---

## 7. 验收步骤

前置：设置里把阈值调到 **30%**，开启开关。

1. **自动转存（无流量）**
   打开一部未下载过的画廊 → 阅读到 30% 以上 → 返回下载列表：
   - 出现该画廊，带 `CACHE` 徽标，进度为「已缓存页数 / 总页数」；
   - 全程飞行模式也能出现（证明没有联网）。
2. **清理缓存不毁记录**
   设置 → 网络 → 智能缓存 → 清空缓存 → 回到下载列表：条目还在，打开仍能看已认领的页（因为文件已在下载目录）。
3. **继续下载**
   点 `Refresh` → `继续下载`：只补缺失页；完成后 `CACHE` 徽标消失。
4. **原图下载**
   点 `Refresh` → `原图下载`（需登录）：整本重下，徽标变 `原图`。
5. **阈值口径**
   新画廊直接拖到最后一页：**不应**出现 `CACHE` 记录（`viewedPages` 只有 2 页）。
6. **详情页按钮**
   未读过的画廊点「缓存转下载」：正常整本下载，全程无对话框；
   已读一部分的点它：缺失页被补齐，已看过的页不产生流量（可在 Smart Cache 统计里看到 hit）。
7. **数据库**
   ```bash
   grep -n "schemaVersion" lib/src/database/database.dart      # 27
   sqlite3 <db> '.schema gallery_downloaded_v2'                # 含 is_cache_only
   sqlite3 <db> 'select gid, is_cache_only from gallery_downloaded_v2'
   ```

---

## 8. 已知取舍

| 取舍 | 说明 |
|---|---|
| 认领需要「已解析的图片 URL」 | 缓存键是 URL 的 md5，没解析过 URL 的页无法反查缓存文件。这些页在「继续下载」时由 `tryLoadFromCacheInsteadDownload` 兜底（命中页面缓存时同样零流量） |
| 详情页按钮不创建 CACHE 记录 | 见 §4.3：没有阅读缓存时它退化为普通下载，不该出现 CACHE 徽标 |
| 复制而非移动缓存文件 | 缓存与下载各留一份，代价是一份额外磁盘占用；换来的是清理缓存不影响下载项、清理下载不影响正在读的页面 |
| 原图重下会删除整本目录 | “覆盖/废弃旧缓存”的直接实现；用户点原图下载即表示接受重新消耗流量 |
| 阈值按「看过页数」而非「当前页码」 | 防止拖进度条直接跳到最后一页误触发 |