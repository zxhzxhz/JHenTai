#!/usr/bin/env bash
# dev-sync.sh —— 开发内循环：把工作区推到 macOS VM 并（可选）跑 analyze / build_runner
#
# 用法:
#   bash tools/dev-sync.sh            # 只同步源码
#   bash tools/dev-sync.sh analyze    # 同步 + flutter analyze
#   bash tools/dev-sync.sh gen        # 同步 + drift codegen（database.g.dart 回拉）
#   bash tools/dev-sync.sh test       # 同步 + flutter test
#
# 公钥免密 + 反向隧道代理（git 依赖 / pod 需要），详见 docs/BUILD-JHENTAI.md
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VM_HOST=127.0.0.1; VM_PORT="${VM_PORT:-2223}"; VM_USER="${VM_USER:-admin}"
KEY="${VM_KEY:-$HOME/.ssh/id_ed25519}"; PROXY_PORT="${PROXY_PORT:-7890}"
GUEST_DIR="${GUEST_DIR:-jhentai}"
O="-o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30"

gnet() { ssh -i "$KEY" -p "$VM_PORT" $O -R "$PROXY_PORT:127.0.0.1:$PROXY_PORT" "$VM_USER@$VM_HOST" "$@" 2>&1 | tr -d '\r'; }

export PATH_GUEST='export PATH=$HOME/sdk348/flutter/bin:/usr/local/bin:$PATH LANG=en_US.UTF-8
export http_proxy=http://127.0.0.1:'"$PROXY_PORT"' https_proxy=http://127.0.0.1:'"$PROXY_PORT"' ALL_PROXY=http://127.0.0.1:'"$PROXY_PORT"

TMP=$(mktemp -d); STAGE="$TMP/stage"; TAR="$TMP/sync.tar"; mkdir -p "$STAGE"
( cd "$SRC" && tar cf - --exclude=./.git --exclude=./build --exclude=./.dart_tool \
    --exclude=./ios/Pods --exclude=./ios/.symlinks --exclude=./artifacts . ) | ( cd "$STAGE" && tar xf - )
( cd "$STAGE" && tar cf "$TAR" . )
scp -q -i "$KEY" -P "$VM_PORT" $O "$(cygpath -w "$TAR" 2>/dev/null || echo "$TAR")" "$VM_USER@$VM_HOST:/tmp/jh-sync.tar"
rm -rf "$TMP"
gnet "cd ~/$GUEST_DIR && tar xf /tmp/jh-sync.tar && rm -f /tmp/jh-sync.tar" >/dev/null
echo "synced -> ~/$GUEST_DIR"

case "${1:-}" in
  analyze)
    gnet "$PATH_GUEST; cd ~/$GUEST_DIR && flutter analyze 2>&1 | tail -40"
    ;;
  test)
    # Run the suites in a fresh, tunnel-less session: `flutter test` right
    # inside the syncing session intermittently fails to load every suite on
    # this VM (flutter_tester dies before reporting), while a separate
    # connection is reliable.
    ssh -i "$KEY" -p "$VM_PORT" $O "$VM_USER@$VM_HOST"       'export PATH=$HOME/sdk348/flutter/bin:/usr/local/bin:$PATH LANG=en_US.UTF-8
       cd ~/jhentai && flutter test --concurrency=1 2>&1 | tail -30' 2>&1 | tr -d ''
    ;;
  gen)
    gnet "$PATH_GUEST; cd ~/$GUEST_DIR && dart run build_runner build --delete-conflicting-outputs 2>&1 | tail -15"
    scp -q -i "$KEY" -P "$VM_PORT" $O "$VM_USER@$VM_HOST:~/$(echo $GUEST_DIR)/lib/src/database/database.g.dart" "$SRC/lib/src/database/database.g.dart"
    echo "database.g.dart 已回拉到本地"
    ;;
  *)
    ;;
esac