#!/usr/bin/env bash
# Builds DuoFlow's in-process Go core (cmd/ioscore) into a dual-slice
# static XCFramework (iphoneos arm64 + iphonesimulator arm64) at:
#   build.noindex/ios-core/DuoFlowCore.xcframework
#
# Usage:
#   scripts/build-ios-core.sh                 # both device + simulator slices
#   scripts/build-ios-core.sh --sim-only      # simulator arm64 only (faster dev loop)
#   scripts/build-ios-core.sh --device-only   # iphoneos arm64 only
#
# Environment: GO (default: go on PATH, else ~/.local/bin/go), MIN_IOS (default 17.0).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="$ROOT/build.noindex/ios-core"
XCFRAMEWORK="$OUT_DIR/DuoFlowCore.xcframework"
MIN_IOS="${MIN_IOS:-17.0}"
BUILD_DEVICE=1
BUILD_SIM=1

while [[ $# -gt 0 ]]; do
	case "$1" in
		--sim-only)    BUILD_DEVICE=0; shift ;;
		--device-only) BUILD_SIM=0; shift ;;
		-h|--help)     sed -n '2,11p' "$0"; exit 0 ;;
		*) echo "unknown arg: $1" >&2; exit 2 ;;
	esac
done

if [[ "$BUILD_DEVICE" -eq 0 && "$BUILD_SIM" -eq 0 ]]; then
	echo "ERROR: cannot combine --sim-only and --device-only" >&2
	exit 2
fi

GO="${GO:-$(command -v go || true)}"
[[ -n "$GO" ]] || GO="$HOME/.local/bin/go"
[[ -x "$GO" ]] || { echo "ERROR: go not found (set GO=...)" >&2; exit 1; }

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/duoflow-ios-core.XXXXXX")"
trap 'rm -rf "$WORK_TMP"' EXIT

build_slice() {
	local sdk="$1"       # iphoneos | iphonesimulator
	local arch="$2"      # arm64
	local target="$3"    # arm64-apple-ios17.0 | arm64-apple-ios17.0-simulator
	local slice_dir="$WORK_TMP/$sdk-$arch"
	local headers_dir="$slice_dir/Headers"
	mkdir -p "$headers_dir"

	local sdk_path clang_bin cc_wrapper
	sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
	clang_bin="$(xcrun --sdk "$sdk" --find clang)"
	cc_wrapper="$slice_dir/cc-wrapper.sh"
	cat >"$cc_wrapper" <<EOF
#!/usr/bin/env bash
exec "$clang_bin" -isysroot "$sdk_path" -target "$target" "\$@"
EOF
	chmod +x "$cc_wrapper"

	echo "==> Building Go core c-archive ($sdk/$arch, min iOS $MIN_IOS)"
	(
		cd "$ROOT"
		CGO_ENABLED=1 \
		GOOS=ios \
		GOARCH="$arch" \
		CC="$cc_wrapper" \
		"$GO" build -trimpath -buildmode=c-archive \
			-ldflags="-s -w" \
			-o "$slice_dir/libduoflow_core.a" \
			./cmd/ioscore
	)

	# Copy Go-generated C header and write clean modulemap so Swift imports `DuoFlowCore`.
	cp "$slice_dir/libduoflow_core.h" "$headers_dir/duoflow_core.h"
	cat >"$headers_dir/module.modulemap" <<'EOF'
module DuoFlowCore {
	header "duoflow_core.h"
	export *
}
EOF

	# Verify all required C symbols exist in the static archive in one pass (avoids SIGPIPE under pipefail).
	local syms
	syms="$(nm -g "$slice_dir/libduoflow_core.a" 2>/dev/null)"
	for sym in _DuoFlowStartCore _DuoFlowStopCore _DuoFlowTrimMemory _DuoFlowSuspendCore _DuoFlowResumeCore _DuoFlowFreeString; do
		if ! grep -q " T ${sym}$" <<<"$syms"; then
			echo "ERROR: missing exported symbol ${sym} in $slice_dir/libduoflow_core.a" >&2
			exit 1
		fi
	done
}

# Verify zero desktop mygo/purego packages leak into GOOS=ios core dependency tree.
DEPS="$(cd "$ROOT" && CGO_ENABLED=1 GOOS=ios GOARCH=arm64 "$GO" list -f '{{range .Deps}}{{println .}}{{end}}' ./cmd/ioscore)"
LEAKED="$(grep -E 'mygo|purego' <<<"$DEPS" || true)"
if [[ -n "$LEAKED" ]]; then
	echo "ERROR: macOS desktop packages leaked into GOOS=ios ./cmd/ioscore:" >&2
	echo "$LEAKED" >&2
	exit 1
fi

XCFW_ARGS=()
if [[ "$BUILD_DEVICE" -eq 1 ]]; then
	build_slice iphoneos arm64 "arm64-apple-ios${MIN_IOS}"
	XCFW_ARGS+=(-library "$WORK_TMP/iphoneos-arm64/libduoflow_core.a" -headers "$WORK_TMP/iphoneos-arm64/Headers")
fi
if [[ "$BUILD_SIM" -eq 1 ]]; then
	build_slice iphonesimulator arm64 "arm64-apple-ios${MIN_IOS}-simulator"
	XCFW_ARGS+=(-library "$WORK_TMP/iphonesimulator-arm64/libduoflow_core.a" -headers "$WORK_TMP/iphonesimulator-arm64/Headers")
fi

mkdir -p "$OUT_DIR"
rm -rf "$XCFRAMEWORK" "$OUT_DIR/MyDouyinCore.xcframework"
xcodebuild -create-xcframework "${XCFW_ARGS[@]}" -output "$XCFRAMEWORK"

echo "==> Built $XCFRAMEWORK"
ls -lh "$XCFRAMEWORK"
