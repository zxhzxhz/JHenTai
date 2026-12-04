#!/usr/bin/env bash
# build-ios-local.sh —— JHenTai 本地 iOS 未签名 IPA 一键构建（Windows + reims macOS VM）
#
# 用法（Windows Git Bash）:
#   cd /i/app/JHenTai && bash tools/build-ios-local.sh
#
# 开关（环境变量）:
#   FULL_SYNC=1    清除客户机 ~/jhentai/build 后全量重编（默认保留增量缓存）
#   SKIP_SYNC=1    跳过源码同步，直接在当前客户机代码上编译
#   SKIP_BUILD=1   跳过编译，只用上次产物重新打包
#   NO_PULL=1      不把产物拉回 Windows
#
# 产物: artifacts/JHenTai_<version>_nosign.ipa  +  artifacts/JHenTai-build.log
#
# 依赖（客户机）: ~/sdk348/flutter (Flutter 3.44.8), /usr/local/bin/pod, Xcode 26.6
# 网络: VM 直连 GitHub 会被 reset，必须用 `ssh -R 7890:127.0.0.1:7890` 反代宿主代理
# 详见: docs/BUILD-JHENTAI.md
set -u

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VM_HOST=127.0.0.1
VM_PORT="${VM_PORT:-2223}"
VM_USER="${VM_USER:-admin}"
KEY="${VM_KEY:-$HOME/.ssh/id_ed25519}"
PROXY_PORT="${PROXY_PORT:-7890}"
GUEST_DIR=jhentai
OUT="$SRC/artifacts"

O="-o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30"

say() { printf '%s\n' "$*"; }
g()   { ssh -i "$KEY" -p "$VM_PORT" $O "$VM_USER@$VM_HOST" "$@" 2>&1 | tr -d '\r'; }
# 需要网络的会话：带反向隧道，把宿主 7890 映射到客户机 127.0.0.1:7890
gnet() { ssh -i "$KEY" -p "$VM_PORT" $O -R "$PROXY_PORT:127.0.0.1:$PROXY_PORT" "$VM_USER@$VM_HOST" "$@" 2>&1 | tr -d '\r'; }

ssh_ok() { g 'echo UP' 2>/dev/null | grep -q UP; }

say "=========== 0/5 环境检查 ==========="
ssh_ok || { say "  VM ($VM_HOST:$VM_PORT) 不可达，先起 reims 客户端 / 检查端口"; exit 1; }
g 'echo "  macOS $(sw_vers -productVersion) / $(xcodebuild -version | head -1) / SDK $(xcrun --sdk iphoneos --show-sdk-version)"'
g 'export PATH=$HOME/sdk348/flutter/bin:/usr/local/bin:$PATH
   echo "  $(flutter --version 2>/dev/null | head -1)"
   echo "  CocoaPods $(pod --version 2>/dev/null | tail -1)"' || { say "  客户机缺 flutter/pod，见 docs/BUILD-JHENTAI.md §2"; exit 1; }

say "=========== 1/5 同步源码 ==========="
if [ "${SKIP_SYNC:-0}" = "1" ]; then
  say "  已按 SKIP_SYNC=1 跳过"
else
  SHA=$(git -C "$SRC" rev-parse --short=12 HEAD)
  DIRTY=$(git -C "$SRC" status --porcelain | grep -v '^??' | sha1sum | cut -c1-8)
  STAMP="$SHA-$DIRTY"
  GSTAMP=$(g "cat ~/$GUEST_DIR/.source-stamp 2>/dev/null || echo none")
  if [ "$STAMP" = "$GSTAMP" ] && [ "${FULL_SYNC:-0}" != "1" ]; then
    say "  源码未变（$STAMP），跳过同步（保留 ~/$GUEST_DIR/build 增量缓存）"
  else
    say "  同步 $STAMP ..."
    TMP=$(mktemp -d); STAGE="$TMP/stage"; TAR="$TMP/jh-sync.tar"; mkdir -p "$STAGE"
    ( cd "$SRC" && tar cf - --exclude=./.git --exclude=./build --exclude=./.dart_tool \
        --exclude=./ios/Pods --exclude=./ios/.symlinks --exclude=./artifacts . ) \
      | ( cd "$STAGE" && tar xf - )
    ( cd "$STAGE" && tar cf "$TAR" . )
    say "  传输 $(du -h "$TAR" | cut -f1) ..."
    scp -q -i "$KEY" -P "$VM_PORT" $O "$(cygpath -w "$TAR" 2>/dev/null || echo "$TAR")" \
      "$VM_USER@$VM_HOST:/tmp/jh-sync.tar" || { say "  scp 失败"; rm -rf "$TMP"; exit 1; }
    rm -rf "$TMP"
    WIPE=''
    [ "${FULL_SYNC:-0}" = "1" ] && WIPE='build'
    g "mkdir -p ~/$GUEST_DIR && cd ~/$GUEST_DIR &&
       find . -maxdepth 1 -mindepth 1 ! -name build -exec rm -rf {} + 2>/dev/null;
       $([ -n "$WIPE" ] && echo 'rm -rf build;')
       tar xf /tmp/jh-sync.tar && rm -f /tmp/jh-sync.tar &&
       printf '%s' '$STAMP' > .source-stamp &&
       echo \"  客户机: \$(find . -type f | wc -l) 文件\""
  fi
fi

if [ "${SKIP_BUILD:-0}" = "1" ]; then
  say "=========== 2-3/5 已按 SKIP_BUILD=1 跳过编译 ==========="
else
  say "=========== 2/5 pub get + pod install（走反向隧道代理）==========="
  gnet "export PATH=\$HOME/sdk348/flutter/bin:/usr/local/bin:\$PATH LANG=en_US.UTF-8
        export http_proxy=http://127.0.0.1:$PROXY_PORT https_proxy=http://127.0.0.1:$PROXY_PORT ALL_PROXY=http://127.0.0.1:$PROXY_PORT
        cd ~/$GUEST_DIR || exit 1
        flutter pub get 2>&1 | tail -3
        echo '  --- pod install ---'
        cd ios && pod install 2>&1 | tail -3"

  say "=========== 3/5 编译（Release / unsigned）==========="
  gnet "export PATH=\$HOME/sdk348/flutter/bin:/usr/local/bin:\$PATH LANG=en_US.UTF-8
        export http_proxy=http://127.0.0.1:$PROXY_PORT https_proxy=http://127.0.0.1:$PROXY_PORT ALL_PROXY=http://127.0.0.1:$PROXY_PORT
        cd ~/$GUEST_DIR || exit 1
        flutter build ios --release --no-codesign -t lib/src/main.dart > ~/jh-build.log 2>&1
        rc=\$?
        tail -4 ~/jh-build.log
        if [ \$rc -ne 0 ]; then
          echo '  --- 错误摘要 ---'
          grep -E ' error: ' ~/jh-build.log | sort -u | head -20
        fi
        exit \$rc" || { say "  编译失败，完整日志见客户机 ~/jh-build.log"; exit 1; }
fi

say "=========== 4/5 打包（thin-payload + zip）==========="
g "export PATH=/usr/local/bin:\$PATH
   cd ~/$GUEST_DIR || exit 1
   VER=\$(head -n 5 pubspec.yaml | tail -n 1 | cut -d ' ' -f 2 | cut -d '+' -f 1)
   tr -d '\r' < thin-payload.sh > /tmp/thin.sh
   bash /tmp/thin.sh build/ios/iphoneos/Runner.app >/dev/null 2>&1
   cd build && rm -rf Payload && mkdir -p Payload && cp -R ios/iphoneos/Runner.app Payload/Runner.app
   rm -f JHenTai_\${VER}_nosign.ipa
   zip -q -9 -r JHenTai_\${VER}_nosign.ipa Payload
   ls -lh JHenTai_\${VER}_nosign.ipa | awk '{print \"  \" \$9, \$5}'
   echo \"  items=\$(unzip -l JHenTai_\${VER}_nosign.ipa | tail -1 | awk '{print \$2}')\""

say "=========== 5/5 拉回 Windows ==========="
if [ "${NO_PULL:-0}" = "1" ]; then
  say "  已按 NO_PULL=1 跳过"
else
  mkdir -p "$OUT"
  scp -q -i "$KEY" -P "$VM_PORT" $O "$VM_USER@$VM_HOST:~/$(echo $GUEST_DIR)/build/JHenTai_'*'_nosign.ipa" "$OUT/" 2>/dev/null \
    || scp -i "$KEY" -P "$VM_PORT" $O "$VM_USER@$VM_HOST:~/jhentai/build/"'JHenTai_*_nosign.ipa' "$OUT/"
  scp -q -i "$KEY" -P "$VM_PORT" $O "$VM_USER@$VM_HOST:~/jh-build.log" "$OUT/JHenTai-build.log" 2>/dev/null
  say "  -> $OUT/"
  ls -lh "$OUT" | tail -n +2 | sed 's/^/  /'
  for f in "$OUT"/*.ipa; do [ -f "$f" ] && say "  md5 $(md5sum "$f" | cut -d' ' -f1)  $(basename "$f")"; done
fi

say "=========== 摘要 ==========="
g 'export PATH=/usr/local/bin:$PATH; cd ~/jhentai 2>/dev/null && echo "  commit : '"$(git -C "$SRC" rev-parse HEAD 2>/dev/null)"'"
   echo "  xcode  : '"$(g 'xcodebuild -version | head -1')"'"
   echo "  sdk    : '"$(g 'xcrun --sdk iphoneos --show-sdk-version')"'"
   echo "  binary : '"$(g '/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" ~/jhentai/build/ios/iphoneos/Runner.app/Info.plist 2>/dev/null')"'"
   echo "  version: '"$(g 'head -n 5 ~/jhentai/pubspec.yaml | tail -n 1 | cut -d " " -f 2' 2>/dev/null)"'"'