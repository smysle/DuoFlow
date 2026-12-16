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
	# 每次构建独立归档。核对包内主程序和版本后，再更新兼容旧流程的固定路径。
	python3 - "$ROOT" "$APP_PATH" "$IPA_PATH" <<'PYIPA'
import datetime
import hashlib
import pathlib
import plistlib
import re
import shutil
import sys
import zipfile

root, app, latest = map(pathlib.Path, sys.argv[1:])
project = (root / "ios/project.yml").read_text()

def setting(name):
    match = re.search(r'^\s*' + name + r':\s*"([0-9.]+)"', project, re.M)
    if not match:
        raise SystemExit("无法读取版本配置 " + name)
    return match.group(1)

version = setting("MARKETING_VERSION")
build = setting("CURRENT_PROJECT_VERSION")
stamp = datetime.datetime.now().strftime("%Y-%m-%d_%H-%M-%S")
folder = root / "outputs" / f"DuoFlow-{version}-{stamp}"
folder.mkdir(parents=True, exist_ok=False)
ipa = folder / f"DuoFlow-{version}-{build}-iOS-unsigned-{stamp}.ipa"
prefix = "Payload/DuoFlow.app/"
with zipfile.ZipFile(ipa, "x", compression=zipfile.ZIP_DEFLATED) as archive:
    for file in sorted(app.rglob("*")):
        if file.is_file():
            archive.write(file, prefix + file.relative_to(app).as_posix())

with zipfile.ZipFile(ipa) as archive:
    info = plistlib.loads(archive.read(prefix + "Info.plist"))
    expected = {"CFBundleIdentifier": "com.smysle.duoflow.ios",
                "CFBundleShortVersionString": version, "CFBundleVersion": build}
    for key, value in expected.items():
        if info.get(key) != value:
            raise SystemExit(f"IPA 的 {key} 与预期不符，请检查构建配置")
    binary = archive.getinfo(prefix + info["CFBundleExecutable"])
    if not binary.file_size or not (binary.external_attr >> 16) & 0o111 or archive.testzip():
        raise SystemExit("IPA 主程序不可执行或压缩包损坏")
digest = hashlib.sha256(ipa.read_bytes()).hexdigest()
(folder / "SHA256SUMS").write_text(f"{digest}  {ipa.name}\n")
shutil.copyfile(ipa, latest)
print(f"已核验并归档 {ipa}\nSHA-256 {digest}")
PYIPA
fi
