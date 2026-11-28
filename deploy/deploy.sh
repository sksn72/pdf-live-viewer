#!/usr/bin/env bash
set -euo pipefail
umask 022

# 本番機の checkout で、CI が通ったコミットを checkout してから実行する。
APP_DIR=${APP_DIR:-/srv/pdf-live-viewer}
DATA=${DATA_DIR:-$APP_DIR/data}
SERVICE=${SERVICE:-pdf-live-viewer}
PORT=${PORT:-8080}
KEEP_RELEASES=${KEEP_RELEASES:-3}

RELEASES=$APP_DIR/releases
BACKUPS=$APP_DIR/backups
CURRENT=$APP_DIR/current

log() { printf '==> %s\n' "$*"; }
die() { printf 'deploy: %s\n' "$*" >&2; exit 1; }

stopped=0
cleanup() {
    if ((stopped)); then
        sudo systemctl start "$SERVICE" || true
    fi
}
trap cleanup EXIT

((KEEP_RELEASES >= 1)) || die "KEEP_RELEASES は 1 以上にしてください"

node -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit(a > 22 || (a === 22 && b >= 18) ? 0 : 1)' \
    || die "Node.js 22.18 以降が必要です"

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SRC=$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null) \
    || die "git checkout 内の deploy/deploy.sh を実行してください"

SHA=$(git -C "$SRC" rev-parse HEAD)
STAMP=$(date +%Y%m%d-%H%M%S)
RELEASE=$RELEASES/$STAMP-$SHA
BACKUP=$BACKUPS/$STAMP

if [ -n "$(git -C "$SRC" status --porcelain)" ]; then
    log "warning: 未コミットの変更は無視され、HEAD だけがデプロイされます"
fi

log "deploy $(git -C "$SRC" log -1 --format='%h %s')"

mkdir -p "$RELEASES" "$BACKUPS" "$APP_DIR"
exec 9>"$APP_DIR/.deploy.lock"
flock -n 9 || die "別のデプロイが実行中です"

mkdir -p "$RELEASE"
git -C "$SRC" archive --format=tar HEAD | tar -x -C "$RELEASE"
(cd "$RELEASE" && npm ci --include=dev && npm run build) \
    || die "ビルドに失敗しました: $RELEASE"

prev=""
if [ -L "$CURRENT" ]; then
    prev=$(readlink -f "$CURRENT")
fi

rollback() {
    if [ -n "$prev" ] && [ -d "$prev" ]; then
        log "前のリリースへ戻します: $prev"
        ln -sfn "$prev" "$CURRENT.tmp"
        mv -Tf "$CURRENT.tmp" "$CURRENT"
        sudo systemctl start "$SERVICE" || true
    else
        log "戻せるリリースがありません。サービスは停止したままです"
        sudo systemctl stop "$SERVICE" || true
    fi
    stopped=0
    exit 1
}

mkdir -p "$BACKUP"
log "サービスを停止します: $SERVICE"
sudo systemctl stop "$SERVICE"
stopped=1

shopt -s nullglob
db_files=("$DATA"/app.db*)
if ((${#db_files[@]} > 0)); then
    if ! cp -a "${db_files[@]}" "$BACKUP/"; then
        log "DB バックアップに失敗しました。サービスを再起動します"
        sudo systemctl start "$SERVICE" || true
        stopped=0
        exit 1
    fi
    log "DB をバックアップしました: $BACKUP"
else
    log "DB はまだありません"
fi

if ! { ln -sfn "$RELEASE" "$CURRENT.tmp" && mv -Tf "$CURRENT.tmp" "$CURRENT"; }; then
    log "リリースの切り替えに失敗しました"
    rollback
fi

if ! sudo systemctl start "$SERVICE"; then
    rollback
fi
stopped=0

ok=0
for _ in $(seq 1 20); do
    if sudo systemctl is-active --quiet "$SERVICE" &&
        curl -fsS --max-time 2 "http://127.0.0.1:$PORT/api/health" >/dev/null; then
        ok=1
        break
    fi
    sleep 1
done

if ((ok == 0)); then
    log "ヘルスチェックに失敗しました。ログ: sudo journalctl -u $SERVICE -n 50"
    rollback
fi

ls -1dt "$RELEASES"/*/ 2>/dev/null | tail -n +$((KEEP_RELEASES + 1)) | xargs -r rm -rf ||
    log "古いリリースを削除できませんでした"
log "デプロイ完了: $RELEASE"
