#!/usr/bin/env bash
# Syncs upstream core/desktop/TV changes from margbug01/MyDouyin without
# touching DuoFlow's rebranded docs, iOS client, or iOS core bridge.
#
# Usage:
#   scripts/sync-upstream.sh          # fetch upstream & show new commits since .upstream-sync
#   scripts/sync-upstream.sh --apply  # 3-way apply upstream code changes (skips README/NOTICE/ios/cmd/ioscore)
#   scripts/sync-upstream.sh --bump   # 验证后仅记录本次 --apply 使用的上游提交
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/margbug01/MyDouyin.git}"
UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-upstream}"
BASE_FILE="$ROOT/.upstream-sync"
PENDING="$ROOT/build.noindex/upstream-sync.pending"
MODE="preview"

while [[ $# -gt 0 ]]; do
	case "$1" in
		--apply) MODE="apply"; shift ;;
		--bump)  MODE="bump"; shift ;;
		-h|--help) sed -n '2,8p' "$0"; exit 0 ;;
		*) echo "unknown arg: $1" >&2; exit 2 ;;
	esac
done

cd "$ROOT"

if [[ ! -f "$BASE_FILE" ]]; then
	echo "ERROR: missing $BASE_FILE" >&2
	exit 1
fi
BASE_SHA="$(tr -d '[:space:]' < "$BASE_FILE")"
BASE_FULL="$(git rev-parse --verify "${BASE_SHA}^{commit}")"
BRANCH="$(git symbolic-ref -q HEAD || git rev-parse HEAD)"

if [[ "$MODE" == "bump" ]]; then
	if [[ ! -s "$PENDING" ]] || ! read -r previous target branch < "$PENDING" ||
	   [[ "$previous" != "$BASE_FULL" || "$branch" != "$BRANCH" || ! "$target" =~ ^[a-f0-9]{40}$ ]] ||
	   ! git merge-base --is-ancestor "$BASE_FULL" "$target"; then
		echo "当前分支和基线没有对应的同步记录，请先运行 --apply。" >&2
		exit 1
	fi
	if [[ -n "$(git ls-files -u)" ]]; then
		echo "请先解决并暂存所有冲突，再更新基线。" >&2
		exit 1
	fi
	HEAD_SHA="$(git rev-parse --short "$target")"
	echo "$HEAD_SHA" > "$BASE_FILE"
	echo "==> Updated .upstream-sync: $BASE_SHA -> $HEAD_SHA"
	exit 0
fi

if ! git remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1; then
	echo "==> Adding upstream remote ($UPSTREAM_REMOTE -> $UPSTREAM_URL)"
	git remote add "$UPSTREAM_REMOTE" "$UPSTREAM_URL"
	git remote set-url --push "$UPSTREAM_REMOTE" DISABLED
fi

echo "==> Fetching $UPSTREAM_REMOTE/main..."
git fetch "$UPSTREAM_REMOTE" main

HEAD_FULL="$(git rev-parse --verify "${UPSTREAM_REMOTE}/main^{commit}")"
HEAD_SHA="$(git rev-parse --short "$HEAD_FULL")"
echo "==> Upstream commits since $BASE_SHA ($UPSTREAM_REMOTE/main = $HEAD_SHA):"
git log --oneline "${BASE_FULL}..${HEAD_FULL}"

if [[ "$MODE" == "preview" ]]; then
	echo ""
	echo "Run './scripts/sync-upstream.sh --apply' to apply code updates (excluding README/NOTICE/AGENTS/ios/cmd/ioscore)."
	exit 0
fi

# Upstream code pathspecs: keep Go module & desktop/TV paths aligned with upstream
# while never clobbering DuoFlow docs, iOS app, or iOS scripts.
if [[ "$BASE_FULL" == "$HEAD_FULL" ]]; then
	echo "==> Already up to date with $UPSTREAM_REMOTE/main ($HEAD_SHA)."
	exit 0
fi

if ! git merge-base --is-ancestor "$BASE_FULL" "$HEAD_FULL" || [[ -n "$(git ls-files -u)" ]]; then
	echo "上游基线发生分叉或工作区尚有冲突，无法应用更新。" >&2
	exit 1
fi

# 上游可能在验证期间前进，只允许确认这一次生成补丁的目标。
mkdir -p "$(dirname "$PENDING")"
: > "$PENDING"
record_applied_commit() {
	printf '%s %s %s\n' "$BASE_FULL" "$HEAD_FULL" "$BRANCH" > "$PENDING"
}

PATCH_FILE="$(mktemp "${TMPDIR:-/tmp}/duoflow-upstream.XXXXXX")"
trap 'rm -f "$PATCH_FILE"' EXIT

echo "==> Applying upstream code diff ($BASE_SHA..$UPSTREAM_REMOTE/main) with 3-way merge..."
git diff --binary "${BASE_FULL}..${HEAD_FULL}" -- \
	':(exclude)README.md' \
	':(exclude)README.en.md' \
	':(exclude)NOTICE' \
	':(exclude)AGENTS.md' \
	':(exclude)docs/screenshots/duoflow-*' \
	':(exclude)ios/**' \
	':(exclude)cmd/ioscore/**' \
	':(exclude)scripts/build-ios*.sh' \
	':(exclude)scripts/sync-upstream.sh' \
	':(exclude).upstream-sync' \
	> "$PATCH_FILE"

if [[ ! -s "$PATCH_FILE" ]]; then
	record_applied_commit
	echo "==> No applicable upstream code changes in $BASE_SHA..$HEAD_SHA."
	echo "    Run './scripts/sync-upstream.sh --bump' to advance .upstream-sync."
	exit 0
fi

rc=0
git apply --3way --index "$PATCH_FILE" || rc=$?

if [[ "$rc" -ne 0 && -z "$(git ls-files -u)" ]]; then
	echo "应用补丁失败，未记录同步目标。" >&2
	exit "$rc"
fi
record_applied_commit
if [[ "$rc" -ne 0 ]]; then
	echo "==> Upstream diff applied with conflicts (exit $rc). Next steps:"
else
	echo "==> Upstream diff applied! Next steps:"
fi
echo "    1. Resolve any conflict markers if reported"
echo "    2. Verify Go & iOS: go test -short . ./internal/... ./cmd/ioscore && ./scripts/build-ios.sh --test"
echo "    3. Record synced commit: ./scripts/sync-upstream.sh --bump"
exit "$rc"
