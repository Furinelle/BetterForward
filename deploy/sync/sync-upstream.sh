#!/usr/bin/env bash
# Merge SideCloudGroup/BetterForward into Furinelle/BetterForward, run tests, push,
# then rebuild and swap the containers when they are not running HEAD. Notifies via Telegram.
set -euo pipefail

BRANCH="${BRANCH:-main}"
DIR=/opt/betterforward
REPO=$DIR/sync/repo
ENV_FILE=$DIR/.env
# One container and one data directory per bot. All bots share the image line in compose.yaml and are
# checked, backed up and rolled back together. The defaults cover a single bot; for more, set e.g.
# Environment="CONTAINERS=bot-a bot-b" "DATA_DIRS=data data-b" in the service unit.
CONTAINERS="${CONTAINERS:-betterforward-furinelle}"
DATA_DIRS="${DATA_DIRS:-data}"
# Telegram chat that receives sync and deploy notices, e.g. Environment=NOTIFY_CHAT=... in the service unit.
NOTIFY_CHAT="${NOTIFY_CHAT:?set NOTIFY_CHAT to the Telegram chat ID for notices}"

notify() {
    local token
    token=$(sed -n 's/^TOKEN=//p' "$ENV_FILE")
    curl -fsS -o /dev/null "https://api.telegram.org/bot${token}/sendMessage" \
        --data-urlencode "chat_id=${NOTIFY_CHAT}" --data-urlencode "text=$1" || echo "notify failed" >&2
}

# Report a failure and exit; the EXIT trap reports every other non-zero exit (set -e).
die() {
    notify "$1"
    reported=1
    exit 1
}
reported=
trap 'rc=$?; [ "$rc" -eq 0 ] || [ -n "$reported" ] || notify "⚠️ BetterForward 同步脚本异常退出（退出码 $rc），详情见 journalctl -u betterforward-sync"' EXIT

fail() {
    echo "$1" >&2
    git -C "$REPO" merge --abort 2>/dev/null || true
    git -C "$REPO" reset -q --hard "origin/$BRANCH"
    die "⚠️ BetterForward 上游同步失败（$BRANCH）：$1"
}

# Every bot container passes container_healthy; one that was never created fails it.
healthy() {
    local since=$1 c
    for c in $CONTAINERS; do
        container_healthy "$since" "$c" || return 1
    done
}

# Started, still running without restarts, and the bot logged that its workers are up.
container_healthy() {
    local since=$1 c=$2
    for _ in $(seq 1 30); do
        sleep 3
        [ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$c" 2>/dev/null)" = "true 0" ] || return 1
        if docker logs --since "$since" "$c" 2>&1 | grep -qE '消息队列已初始化|Message queue initialized'; then
            sleep 10
            [ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$c")" = "true 0" ]
            return
        fi
    done
    return 1
}

deploy() {
    local sha=$1 old_image new_image version since
    new_image="betterforward-furinelle:$sha"
    old_image=$(sed -n 's/^ *image: *//p' "$DIR/compose.yaml")
    version="$(git -C "$REPO" describe --tags --abbrev=0 upstream/main)-furinelle-$sha"

    docker build -q --build-arg VERSION="$version" -t "$new_image" "$REPO" >/dev/null \
        || die "⚠️ BetterForward 镜像构建失败（$sha），仍运行 $old_image"

    cd "$DIR"
    docker compose stop -t 20 >/dev/null 2>&1
    for d in $DATA_DIRS; do
        [ -d "$d" ] || continue
        rm -rf "$d.pre-deploy" && cp -a "$d" "$d.pre-deploy" && continue
        # compose.yaml is still untouched, so this brings the old image back up.
        rm -rf ./*.pre-deploy
        docker compose up -d >/dev/null 2>&1 || true
        die "⚠️ BetterForward 部署前备份 $d 失败（磁盘满？），已按 $old_image 重新启动，没有部署 $sha"
    done
    sed -i "s#^\( *image: *\).*#\1$new_image#" compose.yaml
    since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    # A container that fails to start is caught by healthy() and rolled back below.
    docker compose up -d >/dev/null 2>&1 || true

    if healthy "$since"; then
        for d in $DATA_DIRS; do rm -rf "$d.pre-deploy"; done
        [ "$old_image" != "$new_image" ] && docker rmi "$old_image" >/dev/null 2>&1 || true
        notify "🚀 BetterForward 已部署 $version"
        return
    fi

    local tail_log c restored
    # A container that was never created has no logs; that must not abort the rollback under pipefail.
    tail_log=$(for c in $CONTAINERS; do echo "[$c]"; docker logs --tail 5 "$c" 2>&1 | tail -c 600 || true; done)
    docker compose down -t 5 >/dev/null 2>&1
    # Without a new schema migration the old image runs fine on the newer data, so keep what the
    # healthy bot handled in the meantime; otherwise go back to the snapshots.
    if git -C "$REPO" diff --quiet "${old_image##*:}" "$sha" -- db_migrate; then
        rm -rf ./*.pre-deploy
        restored="数据未回退"
    else
        for d in $DATA_DIRS; do
            [ -d "$d.pre-deploy" ] || continue
            rm -rf "$d" && mv "$d.pre-deploy" "$d"
        done
        restored="已恢复部署前的数据"
    fi
    sed -i "s#^\( *image: *\).*#\1$old_image#" compose.yaml
    since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    docker compose up -d >/dev/null 2>&1 || true
    if healthy "$since"; then
        die "⚠️ BetterForward $sha 启动失败，已回退到 $old_image，$restored。
最后日志：
$tail_log"
    fi
    die "🆘 BetterForward $sha 启动失败，回退到 $old_image 后仍未正常启动，需要人工处理（$restored）。"
}

# A deploy killed half-way (e.g. by TimeoutStartSec) leaves its snapshots behind; stop until someone looks.
if compgen -G "$DIR/*.pre-deploy" >/dev/null; then
    die "🆘 BetterForward 上次部署没有完成（留下了 *.pre-deploy），需要人工处理"
fi

# Spam rules live in the data volume and are hot-reloaded; a failure here must not block the code sync.
# The rule updater is kept on the server only; without it this step is skipped.
RULES_UPDATER=$DIR/sync/update-spam-regex.py
if [ -f "$RULES_UPDATER" ]; then
    if rules=$(python3 -I "$RULES_UPDATER" 2>&1); then
        case "$rules" in updated*) notify "🧹 垃圾消息正则已更新：${rules#updated }" ;; esac
    else
        notify "⚠️ 垃圾消息正则更新失败，继续使用旧规则：$rules"
    fi
fi

cd "$REPO"
git fetch -q origin
git fetch -q upstream
git checkout -q "$BRANCH"
git reset -q --hard "origin/$BRANCH"

count=$(git rev-list --count "HEAD..upstream/main")
if [ "$count" -gt 0 ]; then
    log=$(git log --oneline --no-merges "HEAD..upstream/main" | head -15)
    git merge -q --no-edit upstream/main || fail "合并冲突：$(git diff --name-only --diff-filter=U | tr '\n' ' ')"

    docker run --rm -v "$REPO":/src -w /src python:3.13-alpine sh -ec '
        apk add -q --no-cache gettext >/dev/null
        for po in locale/*/LC_MESSAGES/BetterForward.po; do msgfmt --check -o "${po%.po}.mo" "$po"; done
        pip install -q --root-user-action=ignore --disable-pip-version-check -r requirements-dev.txt
        python -m pytest -q -p no:cacheprovider
        find . -name __pycache__ -type d -prune -exec rm -rf {} +
    ' > /tmp/betterforward-sync-test.log 2>&1 || fail "测试未通过：$(tail -3 /tmp/betterforward-sync-test.log | tr '\n' ' ')"
    rm -f /tmp/betterforward-sync-test.log

    if ! git diff --quiet; then
        git commit -q -am "chore: rebuild translations after upstream merge"
    fi
    git push -q origin "$BRANCH" || fail "推送失败"
    notify "✅ BetterForward 已合并上游 ${count} 个提交到 ${BRANCH}，测试通过，开始部署。
${log}"
fi

# Also covers a deploy that failed earlier and commits pushed to the fork by hand.
sha=$(git rev-parse --short HEAD)
if grep -q "image: betterforward-furinelle:$sha\$" "$DIR/compose.yaml"; then
    echo "up to date"
    exit 0
fi
deploy "$sha"
