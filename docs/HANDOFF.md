# HANDOFF —— JHenTai 长时缓存（Smart Cache）改造交接

> 交接时间：**2026-12-04**
> 仓库：`I:\app\JHenTai`（origin = `github.com/zxhzxhz/JHenTai`，fork 自 `jiangtian616/JHenTai`）
> 分支：`smart-cache`
> 当前 HEAD：`00520a96` —— 基线 `f6996bb9`（上游 master，v8.0.18+345）+ 2 个自研提交
> 编译方案：[`docs/BUILD-JHENTAI.md`](BUILD-JHENTAI.md)

---

## 1. 一句话背景

上游 JHenTai（E-Hentai/ExHentai 客户端，Flutter）只有**短期**页面缓存（默认 1 小时）+ 图片磁盘缓存（按天过期）。历史浏览里的图片隔一段时间再看就必须重新下载。

用户希望把 **NeuronCState/JHenTai fork 里的「长时缓存 / 智能缓存」能力**剥离出来，只取这一个功能，落到上游最新代码上，并且能出未签名 IPA。

---

## 2. 交付物清单

| 交付物 | 位置 | 状态 |
|---|---|---|
| 长时缓存功能（2 个提交） | 分支 `smart-cache` | ✅ 已在基线 `f6996bb9` 上 rebase 干净，无冲突 |
| GitHub Actions 未签名 IPA | `.github/workflows/build-ios-nosign.yml` | ✅ push 到 `smart-cache` 自动触发 |
| 本地构建脚本 | `tools/build-ios-local.sh` | ✅ 实测跑通（增量 4 分 08 秒） |
| 本地构建文档 | `docs/BUILD-JHENTAI.md` | ✅ |
| 本文档 | `docs/HANDOFF.md` | ✅ |
| 未签名 IPA（本地构建） | `artifacts/JHenTai_8.0.18_nosign.ipa` | ✅ 13 MB / 242 项，`top.jtmonster.jhentai`，arm64，未签名 |

---

## 3. 功能定义：什么是「长时缓存」

一个开关统一治理两类缓存，替代上游两个各自为政的时长设置：

| 维度 | 上游行为 | 改造后 |
|---|---|---|
| 页面缓存（HTML/JSON） | `pageCacheMaxAge`，最长 3 天，用户手动选 | 跟随智能缓存保留时间，**支持「不限」** |
| 图片磁盘缓存 | `cacheImageExpireDuration`，最长 30 天 | 同上 |
| 空间上限 | 无 | 可设 512 MB ~ 10 GB，超限自动淘汰 |
| 淘汰策略 | 无 | 按添加日期 / 按使用频率 |
| 用量可见性 | 只能看图片缓存大小 | 页面缓存 + 图片缓存合计，可刷新/一键清空 |
| 关闭时 | — | 回落到固定的 `1 小时 / 7 天`（与上游默认对齐，不再让用户配） |

默认值：**开关开启，保留 7 天，空间不限，按添加日期淘汰。**

### 3.1 设置项（`lib/src/setting/network_setting.dart`）

```
enableSmartCache              enableSmartCacheHint
smartCacheRetention           smartCacheRetentionHint      (不限 / 1d / 3d / 7d / 30d)
smartCacheMaxSize             smartCacheMaxSizeHint        (不限 / 512MB / 1G / 2G / 5G / 10G)
smartCacheEvictPolicy         smartCacheEvictPolicyHint    (按添加日期 / 按使用频率)
smartCacheEvictByAddedDate    smartCacheEvictByUsageFrequency
unlimited                     cacheSize
```

设置页入口：**设置 → 网络 → 智能缓存**（`lib/src/pages/setting/network/setting_network_page.dart`）。
上游的 `pageCacheMaxAge` / `cacheImageExpireDuration` 两项 UI 已移除（配置项通过 `cacheConfigVersion` 迁移）。

---

## 4. 代码地图（按改动性质分三类）

### 4.1 新增文件

| 文件 | 作用 |
|---|---|
| `lib/src/service/smart_cache_service.dart` | 统计聚合（页面 + 图片）、空间上限强制淘汰、响应 `extended_image` 的 cache hit/written 事件 |
| `lib/src/database/table/smart_cache_stat.dart` | Drift 表：`cacheKey / kind(page\|image) / url / addedAt / lastAccessAt / accessCount / sizeBytes` |
| `lib/src/database/dao/smart_cache_stat_dao.dart` | 批量 upsert / hit 计数 / 按 key 删除（**分批 500 条，避开 SQLite 变量上限**） |
| `test/network_setting_test.dart` | 设置迁移与 `effective*` 取值单测 |
| `.github/workflows/build-ios-nosign.yml` | CI：Flutter 3.44.8 + `--no-codesign` + thin-payload → IPA artifact |
| `tools/build-ios-local.sh` | 本地一键构建（VM 链路） |
| `docs/BUILD-JHENTAI.md` / `docs/HANDOFF.md` | 文档 |

### 4.2 内嵌补丁库 `third_party/extended_image_library/`

上游 `extended_image` 依赖 `extended_image_library`，后者的磁盘缓存目录是**写死**的，无法独立测量/清理。这里把整库 vendored 进来（通过 `pubspec.yaml` 的 `path:` 依赖覆盖），只加两处钩子：

- `extendedImageDiskCacheDirectory` —— 允许 App 指定缓存根目录；
- `notifyExtendedImageCacheEvent` / `ExtendedImageCacheEventType.{hit,written}` —— 让上层统计命中与写入。

其余代码与上游 8.1.0 一致。这是本改造**唯一"重"的地方**：升级 `extended_image` 时需要重新核对这个 vendored 副本。

### 4.3 改动的既有文件

| 文件 | 改动 |
|---|---|
| `lib/src/service/path_service.dart` | 新增 `smartCacheDir`（**数据目录**下 `cache/`），并把旧版本遗留的 `temp/autotemp`、`temp/cacheimage` 后台迁移过来 |
| `lib/src/service/schedule_service.dart` | 启动清理改为**按 `smart_cache_stat.lastAccessAt`** 判过期（atime 不可信），并同步删除统计行 |
| `lib/src/network/eh_cache_manager.dart` | 命中/写入落统计、滑动过期仅在接近到期时重写、gzip 解压挪到 isolate、`expired()` 尊重「不限」 |
| `lib/src/network/eh_request.dart` | 缓存过期时间改用 `networkSetting.effectivePageCacheMaxAge` |
| `lib/src/database/database.dart` + `database.g.dart` | schema **v25 → v26**，新增 `SmartCacheStat` 表 |
| `lib/src/pages/setting/network/setting_network_page.dart` | 智能缓存区块 + 缓存总量 Tile（刷新 / 清空） |
| `lib/src/pages/setting/advanced/setting_advanced_page.dart` | 图片缓存大小统计指向 `smartCacheDir` |
| `lib/src/l18n/*.dart`（6 种语言） | 新增上述文案 key |
| `pubspec.yaml` | `extended_image_library: {path: third_party/extended_image_library}` |

---

## 5. 两个提交讲清楚

```
765ec7e3  feat: extract long-term smart cache from NeuronCState fork
00520a96  fix(cache): keep the long-term cache out of the OS temp directory
```

### 5.1 `765ec7e3` —— 功能移植

从 NeuronCState fork 剥出「智能缓存」，**刻意丢弃**了该 fork 的其它改造：LAN 共享 / 可信配对、翻译与 OCR 运行时、Apple 风格设置页、阅读器实验特性。移植手法：以上游 master 为基线重打补丁，而不是直接合并 fork（fork 已漂移且改动互相纠缠）。

### 5.2 `00520a96` —— 修「历史图片要重新下载」

用户反馈的现象，定位到两个独立根因：

1. **缓存放在 OS 临时目录**
   原实现把图片缓存放 `getTemporaryDirectory()/autotemp`。iOS 会在 App 不在运行时清空 `<container>/tmp`（升级、存储紧张、重签都会发生），整份长时缓存随时蒸发。
   → 迁到**数据目录**（`getVisibleDir()/cache`），只有删除 App 才会消失；旧位置的文件在启动时后台 `rename`（跨卷则 copy+delete）搬过来，**老用户不丢缓存**。

2. **用 atime 判过期，而 iOS 根本不更新 atime**
   `File.lastAccessed` 在 APFS 上不刷新，昨天看过的图仍报「创建时间」，一旦超过保留期就在启动清理时被删。
   → 改用 `smart_cache_stat.lastAccessAt` 作为真实最后访问时间，文件 mtime 仅作兜底；删除文件时连带删统计行。

附带修：`SmartCacheStatDao.deleteByKeys` 分批 500 条，避免一次过期几千条时撞 SQLite 绑定变量上限。

---

## 6. 怎么继续干活

### 6.1 编译（最重要，先跑通这个）

```bash
cd /i/app/JHenTai && bash tools/build-ios-local.sh
# 产物 artifacts/JHenTai_<version>_nosign.ipa
```

细节、坑、自检清单全部在 [`docs/BUILD-JHENTAI.md`](BUILD-JHENTAI.md)。**必读的两条**：

- VM 上必须用 `~/sdk348/flutter`（3.44.8）。`~/flutter`（3.50.1）会因 `intl` 约束直接解析失败；
- 客户机 `git clone github.com` 会被 reset，网络命令必须带 `ssh -R 7890:127.0.0.1:7890` + `http_proxy`。

### 6.2 同步上游

```bash
cd /i/app/JHenTai
git fetch upstream
git rebase upstream/master          # 保持线性，历史上两次都无冲突
git push --force-with-lease origin smart-cache
```

上游改动与我们的接触面很小，历次同步的冲突点只有 `setting_network_page.dart`（上游也在改这一页）。若冲突：**保留上游的页面结构，把「智能缓存」区块重新插进去**，不要回退上游改动。

### 6.3 验证功能是否还活着

```bash
# 数据库是否有新表（schema 26）
grep -n "schemaVersion" lib/src/database/database.dart          # => 26
grep -n "SmartCacheStat," lib/src/database/database.dart        # => 表已注册

# 缓存目录是否在数据目录而不是 temp
grep -n "smartCacheDir =" lib/src/service/path_service.dart     # => join(getVisibleDir().path, ...)
grep -rn "pathService.tempDir" lib/                             # => 只应剩 sqlite 临时目录 / 临时下载

# 过期判断是否用统计表
grep -n "lastAccessMap\|SmartCacheStatDao.deleteByKeys" lib/src/service/schedule_service.dart
```

真机/模拟器验收要点：看一会儿画廊 → 杀掉 App → 过保留期的一天以上（或把保留期改成 1 天再重启）→ 回历史 → 图片应**无 loading 直接出现**；设置 → 网络 → 智能缓存里的「当前缓存大小」应随浏览增长，清空按钮能立即归零。

---

## 7. 已知问题 / 待办（按优先级）

| # | 事项 | 说明 |
|---|---|---|
| 1 | **CocoaPods 1.12.1 偏旧** | Flutter 3.44.8 提示建议 ≥1.16.2。实测能编过，但插件多了可能踩坑。升级路径：VM 上 `sudo gem install cocoapods -v 1.16.2`（要通代理） |
| 2 | **`win-sshpass` 与 `-R` 不兼容** | 老链路脚本仍用 sshpass；JHenTai 链路改用公钥。若哪天公钥失效需重装：`ssh-copy-id -p 2223 admin@127.0.0.1`（密码 admin） |
| 3 | **vendored `extended_image_library` 需要跟版** | 上游 `extended_image` 升大版本时要核对 vendored 副本（见 §4.2） |
| 4 | **CI 未跑测试** | `build-ios-nosign.yml` 只编译。`test/` 里的单测要在本地 `flutter test` 手动跑（VM 上没配 Flutter 3.44.8 之外的测试环境） |
| 5 | **长时缓存没有跨设备/版本兼容保证** | 改动 schema/键名时要写 migration，否则升级会丢统计（文件本身还在，只会退回「按文件写入时间」判过期） |
| 6 | **AltSource 未更新** | `altsource/AltSource.json` 是上游正式发版用的，我们的 fork 没有自己的源 |

---

## 8. 一键交接自检

新接手的人按顺序跑完这四条，就说明环境与代码都是好的：

```bash
# 1. 代码在手且干净
cd /i/app/JHenTai && git log --oneline -3 && git status --short

# 2. 与上游的关系清楚（应显示 2 个自研提交）
git rev-list --count upstream/master..HEAD

# 3. VM 可达、工具链齐
ssh -p 2223 admin@127.0.0.1 'sw_vers -productVersion; xcodebuild -version | head -1; ~/sdk348/flutter/bin/flutter --version | head -1; /usr/local/bin/pod --version | tail -1'

# 4. 能出包
bash tools/build-ios-local.sh
```

跑完第 4 条能看到 `artifacts/JHenTai_8.0.18_nosign.ipa` + md5，就算交接完成。

---

## 9. 关键路径速查

| 内容 | 路径 |
|---|---|
| 仓库 | `I:\app\JHenTai` |
| 分支 / HEAD | `smart-cache` @ `00520a96` |
| 上游基线 | `f6996bb9`（v8.0.18+345） |
| 产物 | `I:\app\JHenTai\artifacts\` |
| 构建文档 | `I:\app\JHenTai\docs\BUILD-JHENTAI.md` |
| 构建脚本 | `I:\app\JHenTai\tools\build-ios-local.sh` |
| CI workflow | `.github/workflows/build-ios-nosign.yml` |
| VM 源码 | `admin@127.0.0.1:~/jhentai`（端口 2223） |
| VM 构建日志 | `admin@127.0.0.1:~/jh-build.log` |
| VM 编译环境工装文档 | `I:\APP\livecontainer_dev\BUILD-LOCALnew.md` |
| NeuronCState 参考源 | `github.com/NeuronCState/JHenTai`（本地 remote `neuron`） |