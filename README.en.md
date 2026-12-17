<div align="center">

<p>
  <img src="docs/douyin-icon.png" width="58" height="58" alt="Douyin">
  &nbsp;&nbsp;
  <img src="docs/hongguo-icon.png" width="58" height="58" alt="Hongguo">
  &nbsp;&nbsp;
  <img src="docs/tiktok-icon.png" width="58" height="58" alt="TikTok">
  &nbsp;&nbsp;
  <img src="docs/bilibili-icon.png" width="58" height="58" alt="bilibili">
  &nbsp;&nbsp;
  <img src="docs/youtube-icon.png" width="58" height="58" alt="YouTube">
  &nbsp;&nbsp;
  <img src="docs/renren-icon.png" width="58" height="58" alt="Renren">
  &nbsp;&nbsp;
  <img src="docs/tvbox-icon.png" width="58" height="58" alt="TVBox">
  &nbsp;&nbsp;
  <img src="docs/fanqie-icon.png" width="58" height="58" alt="Fanqie">
  &nbsp;&nbsp;
  <img src="docs/live-icon.png" width="58" height="58" alt="Multi-Live">
  &nbsp;&nbsp;
  <img src="docs/ximalaya-icon.png" width="58" height="58" alt="Ximalaya">
</p>

# DuoFlow

**Open-source native multi-platform media, live, novel & audiobook client (iPhone Duo / iOS · macOS / Windows · Android TV)**

[简体中文](README.md) · **English**

![iOS 17+ / iPhone Duo](https://img.shields.io/badge/iOS%2017%2B-iPhone%20Duo%20Native-fe2c55?style=flat-square&logo=apple&logoColor=white) ![macOS 13+ Apple Silicon | Intel](https://img.shields.io/badge/macOS%2013%2B-Apple%20Silicon%20%7C%20Intel-111111?style=flat-square&logo=apple&logoColor=white) ![Windows 10/11 x64 | ARM64](https://img.shields.io/badge/Windows-10%20%7C%2011%20x64%20%7C%20ARM64-0078d4?style=flat-square) ![Android TV](https://img.shields.io/badge/Android-TV%20%2F%20Tablet-3ddc84?style=flat-square&logo=android&logoColor=white) [![Apache-2.0](https://img.shields.io/badge/License-Apache%202.0-2563eb?style=flat-square)](LICENSE)

<br>

<img src="docs/screenshots/duoflow-hero.webp" width="900" alt="DuoFlow iPhone Duo Client Showcase">

</div>

> [!IMPORTANT]
> **License & Upstream Attribution**: DuoFlow is derived from [margbug01/MyDouyin](https://github.com/margbug01/MyDouyin) under the [Apache License 2.0](LICENSE). It preserves the pure-Go core, desktop client, and Android TV client while adding a native **iPhone Duo / iOS 17+** SwiftUI client powered by an in-process Go XCFramework (`DuoFlowCore.xcframework`). See [NOTICE](NOTICE) for full copyright and third-party notices.
>
> DuoFlow is an independent open-source project with zero official affiliation with any content platform. All sessions, history, and user-added subscriptions stay strictly local with zero telemetry.

---

## Screenshots (iPhone Duo Unfolded)

| Multi-Platform Discover (180° Unfolded) | Split-Screen Playback & 60/120Hz Danmaku |
| :---: | :---: |
| <img src="docs/screenshots/duoflow-discover.webp" width="430" alt="Multi-Platform Discover"> | <img src="docs/screenshots/duoflow-player.webp" width="430" alt="Split-Screen Playback and Danmaku"> |
| **Crease-Aligned Two-Page Spread Reader** | **Adaptive Settings, Plugins & Companion** |
| <img src="docs/screenshots/duoflow-reader.webp" width="430" alt="Two-Page Spread Reader"> | <img src="docs/screenshots/duoflow-settings.webp" width="430" alt="Adaptive Settings and Companion"> |

---

## Highlights

- **10+ Media Modes in Pure Go**: Douyin, TikTok, Hongguo Short Dramas, bilibili, YouTube (pure-Go SABR + bilingual subtitles), Renren Video, TVBox subscriptions & OpenList/WebDAV drives (pure-Go MKV/TS/FLV-to-fMP4 HLS remuxing), 4-platform Multi-Live (Huya / Douyu / bilibili / Douyin) + IPTV, Fanqie Novel free-chapter reader, Ximalaya audiobooks, and installable third-party plugins — zero Electron, FFmpeg, yt-dlp, or Node required.
- **Native iPhone Duo / iOS 17+ App (`ios/` + `cmd/ioscore/`)**:
  - In-process dual-slice Go static library (`DuoFlowCore.xcframework` for `iphoneos/arm64` and `iphonesimulator/arm64`) with zero `mygo`/`purego` leaks, iOS background socket suspend/resume with live stream invalidation recovery, and Jetsam memory trimming.
  - Native iOS 27.1 foldable support (`UIHingeInteraction`, `GeometryProxy.reservedRegions(kind: .division)`, `preferredVerticalBarBehavior = .disabled`) with clean iOS 17+ fallback, posture-preserving video playback, crease-aligned two-page novel spread, and true edge-to-edge fullscreen.
  - Collision-free 60/120Hz danmaku engine (freezes cleanly during buffering, video-rect bounded, separated scroll/top/bottom lanes, VOD exponential backoff, live WS reconnect), overlapping multi-cue subtitle parser, dual-player split `audioUrl` sync, global background audiobook mini-bar, Bonjour companion pairing, and domain-isolated `WKWebView` reverse signing bridge.

---

## Build & Verify

### Go Core Tests
```bash
go test -short . ./internal/... ./cmd/ioscore
go test -race -short ./internal/core ./internal/media ./internal/netproxy ./internal/bili ./internal/plugin ./cmd/ioscore
```

### iOS / iPhone Duo Build, Tests & Unsigned IPA
Requires macOS, Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), and Go 1.27.3+:

```bash
# Build DuoFlowCore.xcframework, generate DuoFlow.xcodeproj, run 39 XCTests on iPhone Duo simulator, and package unsigned IPA
./scripts/build-ios.sh --test --ipa

# Output: build.noindex/DuoFlow-unsigned.ipa
# Or open in Xcode to sign and install to your device:
open ios/DuoFlow.xcodeproj
```

### Syncing Upstream Updates (`margbug01/MyDouyin`)
DuoFlow keeps Go module paths compatible with upstream and tracks the last synced commit in `.upstream-sync`:

```bash
# Preview upstream commits since last sync
./scripts/sync-upstream.sh

# 3-way apply upstream core/desktop/TV updates (automatically skips DuoFlow docs & iOS files)
./scripts/sync-upstream.sh --apply

# After verifying Go + iOS tests, record the new synced upstream commit
./scripts/sync-upstream.sh --bump
```

---

## License

Licensed under the [Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for upstream and third-party attributions.
