#!/bin/bash
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
build_script="$script_dir/build-release.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/mydouyin-test-build-release.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

repo="$tmp/repo"
mkdir -p "$repo"
git -C "$repo" init -q
git -C "$repo" config user.name test
git -C "$repo" config user.email test@example.com
cat >"$repo/mygo.json" <<'EOF'
{
  "name": "MyDouyin",
  "identifier": "dev.margbug.mydouyin",
  "version": "0.2.99",
  "out": "build.noindex",
  "updates": {
    "github": "margbug01/MyDouyin"
  }
}
EOF
git -C "$repo" add mygo.json
git -C "$repo" commit -qm "init"

fake_bin="$tmp/bin"
mkdir -p "$fake_bin"
cat >"$fake_bin/go" <<'EOF'
#!/bin/bash
set -euo pipefail
out=""
platform=""
prev=""
for arg in "$@"; do
  if [[ $prev == "-o" ]]; then
    out=$arg
  elif [[ $prev == "-platform" ]]; then
    platform=$arg
  fi
  prev=$arg
done
if [[ -n ${MOCK_GO_LOG:-} ]]; then
  printf '%s\n' "$platform" >>"$MOCK_GO_LOG"
fi
if [[ ${MOCK_GO_FAIL:-0} == 1 ]]; then
  mkdir -p "$out/windows-amd64"
  echo partial >"$out/windows-amd64/partial.bin"
  exit 1
fi
# Verify no external FFmpeg binaries are staged for Windows builds.
[[ ! -e resources/windows-amd64/ffmpeg.exe ]] || { echo "unexpected ffmpeg.exe in snapshot" >&2; exit 2; }
[[ ! -e resources/windows-arm64/ffmpeg.exe ]] || { echo "unexpected arm64 ffmpeg.exe in snapshot" >&2; exit 2; }
mkdir -p "$out/windows-amd64" "$out/windows-arm64" "$out/darwin-arm64"
printf 'ok-amd64\n' >"$out/windows-amd64/MyDouyin.exe"
printf 'ok-arm64\n' >"$out/windows-arm64/MyDouyin.exe"
printf 'ok\n' >"$out/darwin-arm64/MyDouyin.app"
EOF
chmod +x "$fake_bin/go"

# Seed 3 old releases (one with a leftover src/ dir) plus an unrelated darwin-arm64 dir.
mkdir -p "$repo/build.noindex/darwin-arm64" \
         "$repo/build.noindex/release-0.2.20/src" \
         "$repo/build.noindex/release-0.2.21/src" \
         "$repo/build.noindex/release-0.2.22/src"
touch -t 202611240100 "$repo/build.noindex/release-0.2.20"
touch -t 202611240200 "$repo/build.noindex/release-0.2.21"
touch -t 202611240300 "$repo/build.noindex/release-0.2.22"

# 1. --prune-only --keep 2 keeps 0.2.21 and 0.2.22, removes 0.2.20, strips leftover src/, leaves darwin-arm64.
MYDOUYIN_REPO="$repo" "$build_script" --prune-only --keep 2
[[ ! -d "$repo/build.noindex/release-0.2.20" ]] || { echo "0.2.20 should be pruned" >&2; exit 1; }
[[ -d "$repo/build.noindex/release-0.2.21" && ! -d "$repo/build.noindex/release-0.2.21/src" ]] || { echo "0.2.21 kept without src" >&2; exit 1; }
[[ -d "$repo/build.noindex/release-0.2.22" && ! -d "$repo/build.noindex/release-0.2.22/src" ]] || { echo "0.2.22 kept without src" >&2; exit 1; }
[[ -d "$repo/build.noindex/darwin-arm64" ]] || { echo "darwin-arm64 must stay" >&2; exit 1; }

# 2. Failed build cleans up its partial output dir and leaves existing releases intact.
if PATH="$fake_bin:$PATH" MYDOUYIN_REPO="$repo" MOCK_GO_FAIL=1 \
    "$build_script" >/dev/null 2>&1; then
  echo "expected failed build to exit non-zero" >&2
  exit 1
fi
count_after_fail=$(ls -d "$repo"/build.noindex/release-* | wc -l | tr -d ' ')
[[ $count_after_fail == "2" ]] || { echo "expected 2 releases after failed build, got $count_after_fail" >&2; exit 1; }

# 3. Successful build creates new release, includes windows/arm64 by default, prunes down to default KEEP_RELEASES=1, leaves no src/.
go_log="$tmp/go-platforms.log"
PATH="$fake_bin:$PATH" MYDOUYIN_REPO="$repo" MOCK_GO_LOG="$go_log" \
  "$build_script" >/dev/null
grep -q "windows/arm64" "$go_log" || { echo "default platforms must include windows/arm64, got: $(cat "$go_log")" >&2; exit 1; }
grep -q "windows/amd64" "$go_log" || { echo "default platforms must include windows/amd64, got: $(cat "$go_log")" >&2; exit 1; }
releases=("$repo"/build.noindex/release-*)
[[ ${#releases[@]} == 1 ]] || { echo "expected 1 release after build, got ${#releases[@]}" >&2; exit 1; }
[[ -f "${releases[0]}/SOURCE_COMMIT" ]] || { echo "missing SOURCE_COMMIT" >&2; exit 1; }
[[ ! -d "${releases[0]}/src" ]] || { echo "release must not contain src/" >&2; exit 1; }
[[ -d "$repo/build.noindex/darwin-arm64" ]] || { echo "darwin-arm64 must stay" >&2; exit 1; }

# 4. --prune-only --keep 0 clears all release-* dirs.
MYDOUYIN_REPO="$repo" "$build_script" --prune-only --keep 0
shopt -s nullglob
remaining=("$repo"/build.noindex/release-*)
[[ ${#remaining[@]} == 0 ]] || { echo "expected 0 releases after --keep 0" >&2; exit 1; }

# 5. --prune-only succeeds cleanly on an empty build.noindex (Bash 3.2 set -u safe).
MYDOUYIN_REPO="$repo" "$build_script" --prune-only

publish_script="$script_dir/publish-release.sh"
pub_rel="$tmp/release-0.2.99"
mkdir -p "$pub_rel"
for i in 1 2 3 4; do
  printf 'archive-%d\n' "$i" >"$pub_rel/mydouyin-0.2.99-part${i}.tar.gz"
done
printf '{"version":"0.2.99"}\n' >"$pub_rel/update-darwin-arm64.json"
printf 'deadbeef  mydouyin-0.2.99-part1.tar.gz\n' >"$pub_rel/SHA256SUMS"

pub_log="$tmp/publish.log"
cat >"$fake_bin/wrangler" <<'EOF'
#!/bin/bash
set -euo pipefail
[[ $1 == "whoami" ]] && exit 0
sleep 0.05
if [[ ${MOCK_WRANGLER_FAIL:-0} == 1 && "$*" == *"part2"* ]]; then
  exit 1
fi
ts=$(python3 -c 'import time; print(f"{time.time():.6f}")')
printf '%s %s\n' "$ts" "$*" >>"$MOCK_PUB_LOG"
EOF
cat >"$fake_bin/gh" <<'EOF'
#!/bin/bash
set -euo pipefail
[[ $2 == "view" ]] && exit 0
printf 'GH %s\n' "$*" >>"$MOCK_PUB_LOG"
EOF
chmod +x "$fake_bin/wrangler" "$fake_bin/gh"

: >"$pub_log"
if PATH="$fake_bin:$PATH" MYDOUYIN_REPO="$repo" MOCK_PUB_LOG="$pub_log" MOCK_WRANGLER_FAIL=1 \
    "$publish_script" --no-site --jobs 4 "$pub_rel" >/dev/null 2>&1; then
  echo "expected failed R2 upload to exit non-zero" >&2
  exit 1
fi
if grep -q "no-cache" "$pub_log"; then
  echo "mutable manifests must not upload when an immutable upload fails" >&2
  exit 1
fi

: >"$pub_log"
PATH="$fake_bin:$PATH" MYDOUYIN_REPO="$repo" MOCK_PUB_LOG="$pub_log" \
  "$publish_script" --no-site --jobs 4 "$pub_rel" >/dev/null
python3 - "$pub_log" <<'PY'
import sys
lines = open(sys.argv[1]).read().splitlines()
imm = [float(l.split()[0]) for l in lines if "immutable" in l]
mut = [float(l.split()[0]) for l in lines if "no-cache" in l]
gh = [l for l in lines if l.startswith("GH ")]
assert len(imm) == 4 and len(mut) == 2 and len(gh) == 1, lines
assert max(imm) <= min(mut), f"immutable {max(imm)} finished after mutable {min(mut)}"
PY

# 6. Dual Windows arches (windows-amd64 + windows-arm64) with distinct bare MyDouyin.exe
#    and identical install.ps1 publish cleanly without basename collision.
win_rel="$tmp/release-win-dual-0.2.99"
mkdir -p "$win_rel/windows-amd64" "$win_rel/windows-arm64"
printf 'pe-amd64-bytes\n' >"$win_rel/windows-amd64/MyDouyin.exe"
printf 'pe-arm64-bytes-different\n' >"$win_rel/windows-arm64/MyDouyin.exe"
printf 'installer-ps1-v1\n' >"$win_rel/windows-amd64/install.ps1"
printf 'installer-ps1-v1\n' >"$win_rel/windows-arm64/install.ps1"
printf 'setup-amd64\n' >"$win_rel/windows-amd64/mydouyin-setup-0.2.99-amd64.exe"
printf 'setup-arm64\n' >"$win_rel/windows-arm64/mydouyin-setup-0.2.99-arm64.exe"
printf 'tar-amd64\n' >"$win_rel/windows-amd64/mydouyin-0.2.99-windows-amd64.tar.gz"
printf 'tar-arm64\n' >"$win_rel/windows-arm64/mydouyin-0.2.99-windows-arm64.tar.gz"
printf '{"version":"0.2.99"}\n' >"$win_rel/windows-amd64/update-windows-amd64.json"
printf '{"version":"0.2.99"}\n' >"$win_rel/windows-arm64/update-windows-arm64.json"

: >"$pub_log"
PATH="$fake_bin:$PATH" MYDOUYIN_REPO="$repo" MOCK_PUB_LOG="$pub_log" \
  "$publish_script" --no-site --jobs 4 "$win_rel" >/dev/null
python3 - "$pub_log" <<'PY'
import sys
lines = open(sys.argv[1]).read().splitlines()
imm = [l for l in lines if "immutable" in l]
mut = [l for l in lines if "no-cache" in l]
gh = [l for l in lines if l.startswith("GH ")]

imm_keys = {l.split()[4] for l in imm}
mut_keys = {l.split()[4] for l in mut}
assert imm_keys == {
    "almago-releases/mydouyin/mydouyin-setup-0.2.99-amd64.exe",
    "almago-releases/mydouyin/mydouyin-setup-0.2.99-arm64.exe",
    "almago-releases/mydouyin/mydouyin-0.2.99-windows-amd64.tar.gz",
    "almago-releases/mydouyin/mydouyin-0.2.99-windows-arm64.tar.gz",
}, imm_keys
assert len(mut) == 3, mut
assert mut_keys == {
    "almago-releases/mydouyin/install.ps1",
    "almago-releases/mydouyin/update-windows-amd64.json",
    "almago-releases/mydouyin/update-windows-arm64.json",
}, mut_keys
assert len(gh) == 1, gh
gh_line = gh[0]
assert "windows-amd64/MyDouyin.exe" in gh_line, gh_line
assert "windows-arm64/MyDouyin.exe" not in gh_line, gh_line
for want in (
    "mydouyin-setup-0.2.99-amd64.exe",
    "mydouyin-setup-0.2.99-arm64.exe",
    "mydouyin-0.2.99-windows-amd64.tar.gz",
    "mydouyin-0.2.99-windows-arm64.tar.gz",
    "update-windows-amd64.json",
    "update-windows-arm64.json",
    "install.ps1",
):
    assert want in gh_line, f"missing {want} in {gh_line}"
PY

# 7. Differing shared install.ps1 across Windows arches must still fail loudly.
printf 'installer-ps1-different\n' >"$win_rel/windows-arm64/install.ps1"
if PATH="$fake_bin:$PATH" MYDOUYIN_REPO="$repo" MOCK_PUB_LOG="$pub_log" \
    "$publish_script" --no-site --jobs 4 "$win_rel" >/dev/null 2>&1; then
  echo "expected mismatched install.ps1 to fail" >&2
  exit 1
fi

# 8. R2 SigV4 pruning across release, companion, tvbox, and plugins scopes preserves
#    sibling root alma-go-* objects, active manifests, and deletes superseded versions.
cat >"$tmp/prune_check.go" <<'GO'
//go:build ignore

package main

import (
	"bytes"
	"encoding/xml"
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
)

func main() {
	pruneBin := os.Args[1]
	workDir := os.Args[2]

	var mu sync.Mutex
	store := map[string][]byte{
		"alma-go-0.12.190-darwin-arm64.tar.gz":                []byte("root-almago"),
		"mydouyin/hg-playback.json":                           []byte("{}"),
		"mydouyin/install.sh":                                 []byte("sh"),
		"mydouyin/install.ps1":                                []byte("ps1"),
		"mydouyin/install-companion.sh":                       []byte("comp-sh"),
		"mydouyin/mydouyin-0.3.1-to-0.3.2-darwin-arm64.delta": []byte("old-delta"),
		"mydouyin/mydouyin-0.3.2-darwin-arm64.tar.gz":         []byte("old-tar"),
		"mydouyin/mydouyin-setup-0.3.2-amd64.exe":             []byte("old-setup"),
		"mydouyin/mydouyin-tv-0.3.2-universal.apk":            []byte("old-apk"),
		"mydouyin/mydouyin_0.3.2_amd64.deb":                   []byte("old-deb"),
		"mydouyin/mydouyin-0.3.2-to-0.3.3-darwin-arm64.delta": []byte("cur-delta"),
		"mydouyin/mydouyin-0.3.3-darwin-arm64.tar.gz":         []byte("cur-tar"),
		"mydouyin/mydouyin-setup-0.3.3-amd64.exe":             []byte("cur-setup"),
		"mydouyin/mydouyin-tv-0.3.3-universal.apk":            []byte("cur-apk"),
		"mydouyin/mydouyin-tv-api22-0.3.3-arm64-v8a.apk":      []byte("cur-apk22"),
		"mydouyin/mydouyin_0.3.3_amd64.deb":                   []byte("cur-deb"),
		"mydouyin/mydouyin-0.3.3-1.x86_64.rpm":                []byte("cur-rpm"),
		"mydouyin/update-darwin-arm64.json": []byte(`{
  "version": "0.3.3",
  "url": "https://dl.example.invalid/mydouyin/mydouyin-0.3.3-darwin-arm64.tar.gz",
  "deltas": [{"from": "0.3.2", "url": "https://dl.example.invalid/mydouyin/mydouyin-0.3.2-to-0.3.3-darwin-arm64.delta"}]
}`),
		"mydouyin/SHA256SUMS": []byte(strings.Join([]string{
			strings.Repeat("1", 64) + "  install.sh",
			strings.Repeat("2", 64) + "  mydouyin-0.3.2-darwin-arm64.tar.gz",
			strings.Repeat("3", 64) + "  mydouyin-0.3.3-darwin-arm64.tar.gz",
		}, "\n") + "\n"),
		"mydouyin/mydouyin-companion-0.3.2-linux-amd64.tar.gz": []byte("old-comp"),
		"mydouyin/mydouyin-companion-0.3.3-linux-amd64.tar.gz": []byte("cur-comp"),
		"mydouyin/companion-latest.json": []byte(`{
  "version": "0.3.3",
  "packages": {"linux-amd64": {"url": "https://dl.example.invalid/mydouyin/mydouyin-companion-0.3.3-linux-amd64.tar.gz"}}
}`),
		"mydouyin/tvbox-engine-1.3.2-jvm.zip":       []byte("old-tvbox"),
		"mydouyin/tvbox-engine-1.3.2-source.tar.gz": []byte("old-tvbox-src"),
		"mydouyin/tvbox-engine-1.3.3-jvm.zip":       []byte("cur-tvbox"),
		"mydouyin/tvbox-engine-1.3.3-source.tar.gz": []byte("cur-tvbox-src"),
		"mydouyin/tvbox-engine.json": []byte(`{
  "version": "1.3.3",
  "packages": {"jvm": {"url": "https://dl.example.invalid/mydouyin/tvbox-engine-1.3.3-jvm.zip"}}
}`),
		"mydouyin/plugins/dist/radio-0.1.0.mdp":    []byte("old-radio"),
		"mydouyin/plugins/dist/radio-0.1.1.mdp":    []byte("cur-radio"),
		"mydouyin/plugins/dist/dongpian-0.1.3.mdp": []byte("cur-dongpian"),
		"mydouyin/plugins/plugins/radio/icon.png":  []byte("icon"),
		"mydouyin/plugins/index.json": []byte(`{
  "plugins": [
    {"id": "dongpian", "version": "0.1.3", "downloadUrl": "https://dl.example.invalid/mydouyin/plugins/dist/dongpian-0.1.3.mdp"},
    {"id": "radio", "version": "0.1.1", "downloadUrl": "https://dl.example.invalid/mydouyin/plugins/dist/radio-0.1.1.mdp"}
  ]
}`),
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.Header.Get("Authorization"), "AWS4-HMAC-SHA256 Credential=test-ak/") {
			http.Error(w, "missing auth", http.StatusForbidden)
			return
		}
		key := strings.TrimPrefix(strings.TrimPrefix(r.URL.Path, "/almago-releases"), "/")
		mu.Lock()
		defer mu.Unlock()
		if key == "" && r.Method == http.MethodGet && r.URL.Query().Get("list-type") == "2" {
			pfx := r.URL.Query().Get("prefix")
			delim := r.URL.Query().Get("delimiter")
			var keys []string
			for k := range store {
				if !strings.HasPrefix(k, pfx) {
					continue
				}
				rest := strings.TrimPrefix(k, pfx)
				if delim == "/" && strings.Contains(rest, "/") {
					continue
				}
				keys = append(keys, k)
			}
			slices.Sort(keys)
			var buf bytes.Buffer
			buf.WriteString(`<?xml version="1.0" encoding="UTF-8"?><ListBucketResult><IsTruncated>false</IsTruncated>`)
			for _, k := range keys {
				var esc bytes.Buffer
				_ = xml.EscapeText(&esc, []byte(k))
				fmt.Fprintf(&buf, "<Contents><Key>%s</Key><Size>%d</Size></Contents>", esc.String(), len(store[k]))
			}
			buf.WriteString(`</ListBucketResult>`)
			_, _ = w.Write(buf.Bytes())
			return
		}
		switch r.Method {
		case http.MethodGet:
			b, ok := store[key]
			if !ok {
				http.NotFound(w, r)
				return
			}
			_, _ = w.Write(b)
		case http.MethodDelete:
			delete(store, key)
			w.WriteHeader(http.StatusNoContent)
		case http.MethodPut:
			b, _ := io.ReadAll(r.Body)
			store[key] = b
			w.WriteHeader(http.StatusOK)
		default:
			http.Error(w, "bad method", http.StatusMethodNotAllowed)
		}
	}))
	defer srv.Close()

	cfgPath := filepath.Join(workDir, "prune-mygo.json")
	cfg := fmt.Sprintf(`{"name":"MyDouyin","version":"0.3.3","updates":{"url":"https://dl.example.invalid/mydouyin","deltas":1,"s3":{"bucket":"almago-releases","prefix":"mydouyin","endpoint":%q}}}`, srv.URL)
	if err := os.WriteFile(cfgPath, []byte(cfg), 0o644); err != nil {
		panic(err)
	}

	run := func(args ...string) {
		cmd := exec.Command(pruneBin, append([]string{"-config", cfgPath}, args...)...)
		cmd.Env = append(os.Environ(), "AWS_ACCESS_KEY_ID=test-ak", "AWS_SECRET_ACCESS_KEY=test-sk", "ALMAGO_R2_ENV="+filepath.Join(workDir, "no.env"))
		out, err := cmd.CombinedOutput()
		if err != nil {
			fmt.Fprintf(os.Stderr, "prune %v failed: %v\n%s\n", args, err, out)
			os.Exit(1)
		}
	}

	before := len(store)
	run("-scope", "all", "-dry-run")
	if len(store) != before {
		fmt.Fprintf(os.Stderr, "dry-run mutated store: %d -> %d\n", before, len(store))
		os.Exit(1)
	}

	run("-scope", "all")

	for _, gone := range []string{
		"mydouyin/mydouyin-0.3.1-to-0.3.2-darwin-arm64.delta",
		"mydouyin/mydouyin-0.3.2-darwin-arm64.tar.gz",
		"mydouyin/mydouyin-setup-0.3.2-amd64.exe",
		"mydouyin/mydouyin-tv-0.3.2-universal.apk",
		"mydouyin/mydouyin_0.3.2_amd64.deb",
		"mydouyin/mydouyin-companion-0.3.2-linux-amd64.tar.gz",
		"mydouyin/tvbox-engine-1.3.2-jvm.zip",
		"mydouyin/tvbox-engine-1.3.2-source.tar.gz",
		"mydouyin/plugins/dist/radio-0.1.0.mdp",
	} {
		if _, ok := store[gone]; ok {
			fmt.Fprintf(os.Stderr, "expected %s to be deleted\n", gone)
			os.Exit(1)
		}
	}
	for _, kept := range []string{
		"alma-go-0.12.190-darwin-arm64.tar.gz",
		"mydouyin/hg-playback.json",
		"mydouyin/mydouyin-0.3.2-to-0.3.3-darwin-arm64.delta",
		"mydouyin/mydouyin-0.3.3-darwin-arm64.tar.gz",
		"mydouyin/mydouyin-setup-0.3.3-amd64.exe",
		"mydouyin/mydouyin-tv-0.3.3-universal.apk",
		"mydouyin/mydouyin-tv-api22-0.3.3-arm64-v8a.apk",
		"mydouyin/mydouyin_0.3.3_amd64.deb",
		"mydouyin/mydouyin-0.3.3-1.x86_64.rpm",
		"mydouyin/mydouyin-companion-0.3.3-linux-amd64.tar.gz",
		"mydouyin/tvbox-engine-1.3.3-jvm.zip",
		"mydouyin/tvbox-engine-1.3.3-source.tar.gz",
		"mydouyin/plugins/dist/radio-0.1.1.mdp",
		"mydouyin/plugins/dist/dongpian-0.1.3.mdp",
		"mydouyin/plugins/plugins/radio/icon.png",
	} {
		if _, ok := store[kept]; !ok {
			fmt.Fprintf(os.Stderr, "protected key deleted: %s (have=%v)\n", kept, slices.Sorted(maps.Keys(store)))
			os.Exit(1)
		}
	}
	if strings.Contains(string(store["mydouyin/SHA256SUMS"]), "0.3.2-darwin-arm64.tar.gz") {
		fmt.Fprintf(os.Stderr, "stale line remained in SHA256SUMS: %s\n", store["mydouyin/SHA256SUMS"])
		os.Exit(1)
	}
}
GO
go build -o "$tmp/prune-r2" "$script_dir/prune-r2.go"
go run "$tmp/prune_check.go" "$tmp/prune-r2" "$tmp"

echo "PASS: test-build-release.sh"
