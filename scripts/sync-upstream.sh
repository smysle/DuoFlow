#!/usr/bin/env bash
# Syncs upstream core/desktop/TV changes from margbug01/MyDouyin without
# touching DuoFlow's rebranded docs, iOS client, or iOS core bridge.
#
# Usage:
#   scripts/sync-upstream.sh          # fetch upstream & show new commits since .upstream-sync
#   scripts/sync-upstream.sh --apply  # 3-way apply upstream code changes (skips README/NOTICE/ios/cmd/ioscore)
#   scripts/sync-upstream.sh --bump   # record upstream/main HEAD into .upstream-sync after verifying tests
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/margbug01/MyDouyin.git}"
UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-upstream}"
BASE_FILE="$ROOT/.upstream-sync"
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

if ! git remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1; then
	echo "==> Adding upstream remote ($UPSTREAM_REMOTE -> $UPSTREAM_URL)"
	git remote add "$UPSTREAM_REMOTE" "$UPSTREAM_URL"
	git remote set-url --push "$UPSTREAM_REMOTE" DISABLED
fi

echo "==> Fetching $UPSTREAM_REMOTE/main..."
git fetch "$UPSTREAM_REMOTE" main

if [[ ! -f "$BASE_FILE" ]]; then
	echo "ERROR: missing $BASE_FILE" >&2
	exit 1
fi
BASE_SHA="$(tr -d '[:space:]' < "$BASE_FILE")"
HEAD_SHA="$(git rev-parse --short "$UPSTREAM_REMOTE/main")"

if [[ "$MODE" == "bump" ]]; then
	echo "$HEAD_SHA" > "$BASE_FILE"
	echo "==> Updated .upstream-sync: $BASE_SHA -> $HEAD_SHA"
	exit 0
fi

echo "==> Upstream commits since $BASE_SHA ($UPSTREAM_REMOTE/main = $HEAD_SHA):"
git log --oneline "${BASE_SHA}..${UPSTREAM_REMOTE}/main" || true

if [[ "$MODE" == "preview" ]]; then
	echo ""
	echo "Run './scripts/sync-upstream.sh --apply' to apply code updates (excluding README/NOTICE/AGENTS/ios/cmd/ioscore)."
	exit 0
fi

# Upstream code pathspecs: keep Go module & desktop/TV paths aligned with upstream
# while never clobbering DuoFlow docs, iOS app, or iOS scripts.
BASE_FULL="$(git rev-parse "${BASE_SHA}^{commit}" 2>/dev/null || true)"
HEAD_FULL="$(git rev-parse "${UPSTREAM_REMOTE}/main")"
if [[ "$BASE_SHA" == "$HEAD_SHA" || ( -n "$BASE_FULL" && "$BASE_FULL" == "$HEAD_FULL" ) ]]; then
	echo "==> Already up to date with $UPSTREAM_REMOTE/main ($HEAD_SHA)."
	exit 0
fi

PATCH_FILE="$(mktemp "${TMPDIR:-/tmp}/duoflow-upstream.XXXXXX")"
trap 'rm -f "$PATCH_FILE"' EXIT

echo "==> Applying upstream code diff ($BASE_SHA..$UPSTREAM_REMOTE/main) with 3-way merge..."
git diff --binary "${BASE_SHA}..${UPSTREAM_REMOTE}/main" -- \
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
	echo "==> No applicable upstream code changes in $BASE_SHA..$HEAD_SHA."
	echo "    Run './scripts/sync-upstream.sh --bump' to advance .upstream-sync."
	exit 0
fi

rc=0
git apply --3way --index "$PATCH_FILE" || rc=$?

if [[ "$rc" -ne 0 ]]; then
	echo "==> Upstream diff applied with conflicts (exit $rc). Next steps:"
else
	echo "==> Upstream diff applied! Next steps:"
fi
echo "    1. Resolve any conflict markers if reported"
echo "    2. Verify Go & iOS: go test -short . ./internal/... ./cmd/ioscore && ./scripts/build-ios.sh --test"
echo "    3. Record synced commit: ./scripts/sync-upstream.sh --bump"
exit "$rc"
