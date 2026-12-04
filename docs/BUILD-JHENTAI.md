# JHenTai 本地编译文档（Windows + reims vgpu macOS 虚拟机）

> 记录**当前可用**的 JHenTai iOS 未签名 IPA 本地编译链路。
> 环境载体与 `I:\APP\livecontainer_dev\BUILD-LOCALnew.md` 是同一台 VM（reims vgpu 承载的 macOS 26.7.2 / Xcode 26.6），本文只补 JHenTai 这个 Flutter 工程特有的部分。
> 核对时间：**2026-12-04**（含一次完整跑通的编译实测）

---

## 0. TL;DR 速查

```bash
# Windows Git Bash。一条命令：同步源码 → pub get → pod install → 编译 → 打包 → 拉回
cd /i/app/JHenTai && bash tools/build-ios-local.sh

# 产物
#   I:\app\JHenTai\artifacts\JHenTai_8.0.18_nosign.ipa        (~13 MB, 未签名)
#   I:\app\JHenTai\artifacts\JHenTai-build.log

# 连进 macOS
ssh -p 2223 admin@127.0.0.1            # 已装公钥，免密；备用密码 admin
```

实测耗时：**首次约 8 分钟**（同步 5 s + pub get 5 s + pod install 3 s + Xcode build 364 s + 打包 10 s）；**增量 约 4 分钟**（Xcode build 180 s）。
冷环境（pub 缓存为空）额外 **+5 分钟**（13 个 GitHub git 依赖）。

---

## 1. 链路与宿主机前置

| 项 | 值 |
|---|---|
| 虚拟机 | reims vgpu 承载的 macOS 26.7.2 (25G332)，Intel x86_64，8 vCPU / 16 GiB |
| SSH | `127.0.0.1:2223`，用户 `admin` |
| SSH 认证 | **公钥免密**（`~/.ssh/id_ed25519` 已装到 `admin@` 的 authorized_keys）；备用密码 `admin` |
| 宿主机代理 | `http://127.0.0.1:7890`（VM 直连 GitHub 会 **Connection reset by peer**，必须走代理） |
| 源码仓库 | `I:\app\JHenTai`（分支 `smart-cache`） |
| 产物目录 | `I:\app\JHenTai\artifacts\` |
| 下载缓存 | `C:\Users\zxhzx\jhbuild-cache\`（Flutter SDK 等大件） |

> 老链路（`build-local-reims.sh`）用的是 `win-sshpass.exe`。**它无法解析 `ssh -R` 反向隧道参数**（会把 `7890:127.0.0.1:7890` 当成主机名去 DNS 解析），所以 JHenTai 链路改用**公钥 + 原生 ssh**，既能开隧道也能免交互。

---

## 2. 客户机环境（JHenTai 专属）

| 项 | 值 | 说明 |
|---|---|---|
| Xcode | 26.6 (17F113) | 工程 `IPHONEOS_DEPLOYMENT_TARGET = 15.0` |
| iOS SDK | 26.5 | |
| CocoaPods | **1.12.1** @ `/usr/local/bin/pod` | **不在非交互 SSH 的默认 PATH**，必须 `export PATH=/usr/local/bin:$PATH` |
| Flutter（本工程用） | **3.44.8** @ `~/sdk348/flutter` | 与 `.github/workflows/build_publish.yml` 里的 `FLUTTER_VERSION` 一致 |
| Flutter（VM 原有） | 3.50.1 @ `~/flutter` | **不能用**：它的 `flutter_localizations` 要求 `intl ^0.20.3`，而本仓库 pin 了 `intl 0.20.2`，`pub get` 直接版本求解失败 |
| 工作目录 | `~/jhentai`（源码）/ `~/jh-build.log`（构建日志） | |

### 2.1 为什么必须换 Flutter 3.44.8

VM 自带 3.50.1 时 `flutter pub get` 报：

```
Because jhentai depends on flutter_localizations from sdk which depends on intl ^0.20.3, intl ^0.20.3 is required.
So, because jhentai depends on intl 0.20.2, version solving failed.
```

不要图省事去改 `pubspec.yaml` 的 intl 约束（会连带影响大量翻译/格式化代码）。正确做法是装一份与 CI 对齐的 3.44.8：

```bash
# 宿主机（Windows，走代理下载，~2.2 GB）
curl -L -o jhbuild-cache/flutter_3.44.8.zip \
  https://storage.googleapis.com/flutter_infra_release/releases/stable/macos/flutter_macos_3.44.8-stable.zip
scp -P 2223 jhbuild-cache/flutter_3.44.8.zip admin@127.0.0.1:/tmp/
# 客户机
ssh -p 2223 admin@127.0.0.1 'mkdir -p ~/sdk348 && cd ~/sdk348 && unzip -q /tmp/flutter_3.44.8.zip && rm -f /tmp/flutter_3.44.8.zip'
```

> `~/sdk348/flutter` 与原有 `~/flutter` 并存，互不影响（都是完整 SDK，各占 ~4 GB）。

---

## 3. 网络：反向隧道 + 代理

VM 里 `curl https://github.com` 可能返回 200，但 `git clone` 大概率 `Recv failure: Connection reset by peer`（实测 22 秒后被重置）。JHenTai 的 `pubspec.yaml` 有 **13 个 GitHub git 依赖**（dio、photo_view、flutter_slidable、FlutterToast、flutter_draggable_gridview…），必须走代理。

做法：每条需要网络的 SSH 命令都带上 `-R 7890:127.0.0.1:7890`，把**宿主机**代理反向映射到客户机 localhost。

```bash
ssh -p 2223 -R 7890:127.0.0.1:7890 admin@127.0.0.1 '
  export http_proxy=http://127.0.0.1:7890 https_proxy=http://127.0.0.1:7890 ALL_PROXY=http://127.0.0.1:7890
  cd ~/jhentai && flutter pub get'
```

要点：
- 隧道随该 ssh 会话生死，**命令必须在同一个会话里前台跑完**（`nohup` 后台化后会话一退隧道就断）；
- `-R` 的 `127.0.0.1:7890` 是**宿主机侧**解析，所以指向 Windows 的 7890 代理，不是客户机自己的；
- 本链路已在客户机设了 `git config --global http.proxy http://127.0.0.1:7890`，`pod install` 访问 CocoaPods CDN 也靠它 + 上面的 env。

---

## 4. 源码同步

只传工作区（排除 `.git` 263 MB、`build`、`.dart_tool`、`ios/Pods`、`ios/.symlinks`），约 **35 MB / 838 文件**。

```bash
cd /i/app/JHenTai
rm -rf /tmp/jh-stage /tmp/jh-sync.tar; mkdir -p /tmp/jh-stage
tar cf - --exclude=./.git --exclude=./build --exclude=./.dart_tool \
         --exclude=./ios/Pods --exclude=./ios/.symlinks . | (cd /tmp/jh-stage && tar xf -)
(cd /tmp/jh-stage && tar cf /tmp/jh-sync.tar .)
scp -P 2223 "$(cygpath -w /tmp/jh-sync.tar)" admin@127.0.0.1:/tmp/jh-sync.tar
ssh -p 2223 admin@127.0.0.1 '
  mkdir -p ~/jhentai && cd ~/jhentai &&
  find . -maxdepth 1 -mindepth 1 ! -name build -exec rm -rf {} + 2>/dev/null;
  tar xf /tmp/jh-sync.tar && rm -f /tmp/jh-sync.tar && echo "files=$(find . -type f | wc -l)"'
```

保留 `~/jhentai/build`（增量编译缓存）+ `ios/Pods`（若不想每次重装）可显著提速；脚本默认保留，`FULL_SYNC=1` 时连 build 一起清。

### 4.1 ⚠️ CRLF 坑（必读）

Windows 工作区是 **CRLF**，直接 `sh xxx.sh` 会炸：

```
thin-payload.sh: line 2: : command not found
thin-payload.sh: line 3: syntax error near unexpected token `{'
```

仓库里 `thin-payload.sh`、`ipa.sh` 这类脚本在客户机执行前必须先脱 CR：

```bash
tr -d '\r' < thin-payload.sh > /tmp/thin.sh && bash /tmp/thin.sh build/ios/iphoneos/Runner.app
```

CI（GitHub Actions checkout）拿到的是 LF，所以 CI 里不会暴露这个问题——只有本地链路会踩。

---

## 5. 编译流程（5 步）

```bash
export PATH=$HOME/sdk348/flutter/bin:/usr/local/bin:$PATH   # ① flutter 3.44.8 + CocoaPods
export LANG=en_US.UTF-8                                     # CocoaPods 的 UTF-8 告警
export http_proxy=http://127.0.0.1:7890 https_proxy=$http_proxy ALL_PROXY=$http_proxy
cd ~/jhentai

flutter pub get                                             # ② 依赖（13 个 git 依赖，冷启 ~5 min）
flutter precache --ios                                      # ③ iOS 引擎产物
(cd ios && pod install)                                     # ④ 19 个 pod
flutter build ios --release --no-codesign -t lib/src/main.dart   # ⑤ AOT + Xcode 链接
```

实测输出：

```
Xcode build done.                                           364.1s
✓ Built build/ios/iphoneos/Runner.app (34.4MB)
```

必须带 `--no-codesign`：本地没有签名证书，且我们要的就是未签名 IPA。
`-t lib/src/main.dart` 是本项目的入口（上游 `ipa.sh` 同款）。

### 5.1 打包成 IPA

```bash
cd ~/jhentai
VER=$(head -n 5 pubspec.yaml | tail -n 1 | cut -d ' ' -f 2 | cut -d '+' -f 1)   # 8.0.18
tr -d '\r' < thin-payload.sh > /tmp/thin.sh && bash /tmp/thin.sh build/ios/iphoneos/Runner.app
cd build && rm -rf Payload && mkdir -p Payload && cp -R ios/iphoneos/Runner.app Payload/Runner.app
zip -q -9 -r "JHenTai_${VER}_nosign.ipa" Payload
```

`thin-payload.sh` 会对每个 Mach-O 做 `lipo -thin arm64` + `bitcode_strip -r` + `strip -S -x`。
设备构建本来就是 arm64 thin，所以会出现 **`must be a fat file when the -thin option is specified`** 的报错——**属正常**，后续 `bitcode_strip` / `strip` 仍会执行，体积照样变小（34.4 MB → 31 MB Payload → 13 MB IPA）。

---

## 6. 产物与自检

| 文件 | 大小 | 说明 |
|---|---|---|
| `artifacts/JHenTai_8.0.18_nosign.ipa` | ~13 MB / 242 项 | 未签名，可 AltStore/SideStore 自签安装 |
| `artifacts/JHenTai-build.log` | <2 KB | flutter build 日志 |

自检清单（本次实测全部通过）：

```bash
# 打包前（客户机）
lipo -info build/ios/iphoneos/Runner.app/Runner
#   -> Non-fat file: ... is architecture: arm64
codesign -dv build/ios/iphoneos/Runner.app
#   -> code object is not signed at all        ← 期望值
/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" build/ios/iphoneos/Runner.app/Info.plist
#   -> top.jtmonster.jhentai
/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" ...
#   -> 8.0.18      /  CFBundleVersion -> 345

# 打包后（宿主机）
unzip -l JHenTai_8.0.18_nosign.ipa | tail -1        # 242 files
unzip -q -o JHenTai_8.0.18_nosign.ipa Payload/Runner.app/Info.plist -d /tmp/ipachk
strings /tmp/ipachk/Payload/Runner.app/Info.plist | grep -E "top.jtmonster|8.0.18"
md5sum JHenTai_8.0.18_nosign.ipa                    # 0874d5bb02485a7d43b872f39fdf6aed
```

> 二进制 plist 用管道 `unzip -p ... | strings` 有时抓不到内容，**先解到文件再 strings**（与 BUILD-LOCALnew.md 里记录的是同一个坑）。

---

## 7. 本链路专属的坑

| 坑 | 现象 | 原因 / 对策 |
|---|---|---|
| **VM 的 Flutter 太新** | `version solving failed`（intl） | 用 `~/sdk348/flutter`（3.44.8），别用 `~/flutter`（3.50.1） |
| **`pod: command not found`** | 交互式能跑、SSH 里不能 | 非交互 PATH 只有 `/usr/bin:/bin:/usr/sbin:/sbin`；`export PATH=/usr/local/bin:$PATH` |
| **win-sshpass 不支持 -R** | `dial tcp: lookup 7890:127.0.0.1:7890: no such host` | 改用公钥 + 原生 `ssh` |
| **git clone 被重置** | `Recv failure: Connection reset by peer` | 反向隧道 `-R 7890:127.0.0.1:7890` + `http_proxy` env |
| **脚本 `syntax error near '{\'`** | 见 §4.1 | CRLF，`tr -d '\r'` |
| **lipo -thin 报 must be a fat file** | 见 §5.1 | 正常，忽略 |
| **CocoaPods 1.12.1 < 1.16.2** | `Warning: CocoaPods recommended version ...` | 仅告警，实测能正常 `pod install` / 构建；真要升级见 §9 |
| **CocoaPods base configuration 警告** | `did not set the base configuration ...` | Flutter 工程由 `ios/Flutter/*.xcconfig` 接管，属正常提示 |
| **首次 pub get 卡在一个依赖** | 长期停在 `Resolving dependencies...` | 就是 GitHub 被墙/抖动；开隧道重跑即可 |

---

## 8. 与 CI 的对应关系

仓库里有两套构建，产物等价（都是未签名 arm64 IPA）：

| | 本地（本文档） | GitHub Actions |
|---|---|---|
| 入口 | `tools/build-ios-local.sh` | `.github/workflows/build-ios-nosign.yml` |
| 触发 | 手动 | push 到 `smart-cache` / 手动 `workflow_dispatch` |
| 运行环境 | reims macOS VM，Xcode 26.6 | `macos-latest` |
| Flutter | 3.44.8（`~/sdk348`） | 3.44.8（`subosito/flutter-action`） |
| 命令 | `flutter build ios --release --no-codesign -t lib/src/main.dart` | 同 |
| 打包 | `thin-payload.sh` + `zip` | 同 |
| 产物 | `artifacts/*.ipa` | Actions artifact `release-iOS-nosign` |

CI 侧速查：

```bash
gh run list  --repo zxhzxhz/JHenTai --limit 5
gh run watch <run-id> --repo zxhzxhz/JHenTai --exit-status --interval 30
gh api repos/zxhzxhz/JHenTai/actions/runs/<run-id>/artifacts --jq '.artifacts[] | {name, size_in_bytes}'
```

---

## 9. 手工等价流程（不打脚本时）

```bash
# ---------- 宿主机 ----------
cd /i/app/JHenTai
# ① 同步（见 §4）
# ② 编译（一条 ssh 会话里做完，才有隧道）
ssh -p 2223 -R 7890:127.0.0.1:7890 admin@127.0.0.1 '
  export PATH=$HOME/sdk348/flutter/bin:/usr/local/bin:$PATH LANG=en_US.UTF-8
  export http_proxy=http://127.0.0.1:7890 https_proxy=$http_proxy ALL_PROXY=$http_proxy
  cd ~/jhentai && flutter pub get && (cd ios && pod install) &&
  flutter build ios --release --no-codesign -t lib/src/main.dart'
# ③ 打包（无网络需求，可普通会话）
ssh -p 2223 admin@127.0.0.1 'cd ~/jhentai && VER=$(head -n 5 pubspec.yaml | tail -n 1 | cut -d " " -f 2 | cut -d "+" -f 1) &&
  tr -d "\r" < thin-payload.sh > /tmp/thin.sh && bash /tmp/thin.sh build/ios/iphoneos/Runner.app;
  cd build && rm -rf Payload && mkdir -p Payload && cp -R ios/iphoneos/Runner.app Payload/Runner.app &&
  zip -q -9 -r JHenTai_${VER}_nosign.ipa Payload'
# ④ 取件
mkdir -p artifacts
scp -P 2223 admin@127.0.0.1:'~/jhentai/build/JHenTai_*_nosign.ipa' artifacts/
scp -P 2223 admin@127.0.0.1:'~/jh-build.log' artifacts/JHenTai-build.log
```

单点排障：

```bash
ssh -p 2223 admin@127.0.0.1 'pgrep -f xcodebuild | wc -l'                  # 还在编？
ssh -p 2223 admin@127.0.0.1 'grep -E " error: " ~/jh-build.log | head -20' # 编译错误
ssh -p 2223 admin@127.0.0.1 'sw_vers; xcodebuild -version; /usr/local/bin/pod --version; ~/sdk348/flutter/bin/flutter --version | head -1'
```

---

## 10. 日志与文件位置

| 内容 | 位置 |
|---|---|
| 构建日志（客户机） | `~/jh-build.log` |
| pub get 日志（历史） | `~/pubget.log` |
| 源码（客户机） | `~/jhentai`（含 `build/` 增量缓存） |
| Flutter 3.44.8（客户机） | `~/sdk348/flutter` |
| 产物（客户机） | `~/jhentai/build/JHenTai_<ver>_nosign.ipa` |
| 产物（宿主机） | `I:\app\JHenTai\artifacts\` |
| Flutter SDK 下载缓存 | `C:\Users\zxhzx\jhbuild-cache\flutter_3.44.8.zip` |