#!/usr/bin/env bash
# Builds (and optionally tests / packages unsigned IPA for) the DuoFlow iOS / iPhone Duo app.
#
# Usage:
#   scripts/build-ios.sh                   # build core XCFramework + generate Xcode project + simulator build
#   scripts/build-ios.sh --skip-core       # reuse existing build.noindex/ios-core/DuoFlowCore.xcframework
#   scripts/build-ios.sh --test            # run XCTest suite on iPhone Duo simulator
#   scripts/build-ios.sh --device-unsigned # also compile Release iphoneos arm64 (unsigned)
#   scripts/build-ios.sh --ipa             # implies --device-unsigned and packages build.noindex/DuoFlow-unsigned.ipa
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IOS_DIR="$ROOT/ios"
XCFRAMEWORK="$ROOT/build.noindex/ios-core/DuoFlowCore.xcframework"
SKIP_CORE=0
RUN_TEST=0
BUILD_DEVICE_UNSIGNED=0
PACKAGE_IPA=0
SIM_NAME="${SIM_NAME:-iPhone Duo}"

while [[ $# -gt 0 ]]; do
	case "$1" in
		--skip-core)       SKIP_CORE=1; shift ;;
		--test)            RUN_TEST=1; shift ;;
		--device-unsigned) BUILD_DEVICE_UNSIGNED=1; shift ;;
		--ipa)             BUILD_DEVICE_UNSIGNED=1; PACKAGE_IPA=1; shift ;;
		-h|--help)         sed -n '2,9p' "$0"; exit 0 ;;
		*) echo "unknown arg: $1" >&2; exit 2 ;;
	esac
done

if [[ "$SKIP_CORE" -eq 0 ]]; then
	"$ROOT/scripts/build-ios-core.sh"
elif [[ ! -d "$XCFRAMEWORK" ]]; then
	echo "ERROR: --skip-core set, but $XCFRAMEWORK does not exist; run scripts/build-ios-core.sh first" >&2
	exit 1
fi

if ! command -v xcodegen >/dev/null 2>&1; then
	echo "ERROR: xcodegen is required (brew install xcodegen)" >&2
	exit 1
fi

(
	cd "$IOS_DIR"
	xcodegen generate --spec project.yml
)

DERIVED="$ROOT/build.noindex/ios-derived"
PROJ="$IOS_DIR/DuoFlow.xcodeproj"

if [[ "$RUN_TEST" -eq 1 ]]; then
	echo "==> Running XCTest on simulator: $SIM_NAME"
	xcodebuild -project "$PROJ" \
		-scheme DuoFlow \
		-destination "platform=iOS Simulator,name=$SIM_NAME" \
		-derivedDataPath "$DERIVED" \
		test
else
	echo "==> Building simulator app for: $SIM_NAME"
	xcodebuild -project "$PROJ" \
		-scheme DuoFlow \
		-destination "platform=iOS Simulator,name=$SIM_NAME" \
		-derivedDataPath "$DERIVED" \
		build
fi

if [[ "$BUILD_DEVICE_UNSIGNED" -eq 1 ]]; then
	echo "==> Building unsigned Release iphoneos (arm64)"
	xcodebuild -project "$PROJ" \
		-scheme DuoFlow \
		-sdk iphoneos \
		-configuration Release \
		-derivedDataPath "$DERIVED" \
		CODE_SIGNING_ALLOWED=NO \
		build
fi

if [[ "$PACKAGE_IPA" -eq 1 ]]; then
	APP_PATH="$DERIVED/Build/Products/Release-iphoneos/DuoFlow.app"
	IPA_PATH="$ROOT/build.noindex/DuoFlow-unsigned.ipa"
	STAGE_DIR="$ROOT/build.noindex/ipa-stage"
	rm -rf "$STAGE_DIR" "$IPA_PATH"
	mkdir -p "$STAGE_DIR/Payload"
	cp -R "$APP_PATH" "$STAGE_DIR/Payload/"
	xattr -cr "$STAGE_DIR/Payload" 2>/dev/null || true
	(cd "$STAGE_DIR" && zip -qryX "$IPA_PATH" Payload)
	xattr -c "$IPA_PATH" 2>/dev/null || true
	rm -rf "$STAGE_DIR"
	echo "==> Packaged $IPA_PATH"
	ls -lh "$IPA_PATH"
fi
