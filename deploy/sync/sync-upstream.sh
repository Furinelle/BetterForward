#!/usr/bin/env bash
# Merge SideCloudGroup/BetterForward into Furinelle/BetterForward, run tests, push,
# then rebuild and swap the container when it is not running HEAD. Notifies via Telegram.
set -euo pipefail

BRANCH="${BRANCH:-main}"
DIR=/opt/betterforward
REPO=$DIR/sync/repo
ENV_FILE=$DIR/.env
CONTAINER=betterforward-furinelle
# Telegram chat that receives sync and deploy notices, e.g. Environment=NOTIFY_CHAT=... in the service unit.
NOTIFY_CHAT="${NOTIFY_CHAT:?set NOTIFY_CHAT to the Telegram chat ID for notices}"

notify() {
    local token
    token=$(sed -n 's/^TOKEN=//p' "$ENV_FILE")
    curl -fsS -o /dev/null "https://api.telegram.org/bot${token}/sendMessage" \
        --data-urlencode "chat_id=${NOTIFY_CHAT}" --data-urlencode "text=$1" || echo "notify failed" >&2
}

fail() {
    echo "$1" >&2
    git -C "$REPO" merge --abort 2>/dev/null || true
    git -C "$REPO" reset -q --hard "origin/$BRANCH"
    notify "⚠️ BetterForward 上游同步失败（$BRANCH）：$1"
    exit 1
}

# Started, still running without restarts, and the bot logged that its workers are up.
healthy() {
    local since=$1
    for _ in $(seq 1 30); do
        sleep 3
        [ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$CONTAINER" 2>/dev/null)" = "true 0" ] || return 1
        if docker logs --since "$since" "$CONTAINER" 2>&1 | grep -qE '消息队列已初始化|Message queue initialized'; then
            sleep 10
            [ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$CONTAINER")" = "true 0" ]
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
        || { notify "⚠️ BetterForward 镜像构建失败（$sha），仍运行 $old_image"; exit 1; }

    cd "$DIR"
    docker compose stop -t 20 >/dev/null 2>&1
    rm -rf data.pre-deploy && cp -a data data.pre-deploy
    sed -i "s#^\( *image: *\).*#\1$new_image#" compose.yaml
    since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    docker compose up -d >/dev/null 2>&1

    if healthy "$since"; then
        rm -rf data.pre-deploy
        [ "$old_image" != "$new_image" ] && docker rmi "$old_image" >/dev/null 2>&1 || true
        notify "🚀 BetterForward 已部署 $version"
        return
    fi

    local tail_log
    tail_log=$(docker logs --tail 5 "$CONTAINER" 2>&1 | tail -c 600)
    docker compose down -t 5 >/dev/null 2>&1
    rm -rf data && mv data.pre-deploy data
    sed -i "s#^\( *image: *\).*#\1$old_image#" compose.yaml
    since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    docker compose up -d >/dev/null 2>&1
    if healthy "$since"; then
        notify "⚠️ BetterForward $sha 启动失败，已回退到 $old_image 并恢复数据。
最后日志：
$tail_log"
    else
        notify "🆘 BetterForward $sha 启动失败，回退到 $old_image 后仍未正常启动，需要人工处理。"
    fi
    exit 1
}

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
