<div align="center">

<p>
  <img src="docs/douyin-icon.png" width="58" height="58" alt="抖音">
  &nbsp;&nbsp;
  <img src="docs/hongguo-icon.png" width="58" height="58" alt="红果短剧">
  &nbsp;&nbsp;
  <img src="docs/tiktok-icon.png" width="58" height="58" alt="TikTok">
  &nbsp;&nbsp;
  <img src="docs/bilibili-icon.png" width="58" height="58" alt="哔哩哔哩">
  &nbsp;&nbsp;
  <img src="docs/youtube-icon.png" width="58" height="58" alt="YouTube">
  &nbsp;&nbsp;
  <img src="docs/renren-icon.png" width="58" height="58" alt="人人视频">
  &nbsp;&nbsp;
  <img src="docs/tvbox-icon.png" width="58" height="58" alt="影视 TVBox">
  &nbsp;&nbsp;
  <img src="docs/fanqie-icon.png" width="58" height="58" alt="番茄小说">
  &nbsp;&nbsp;
  <img src="docs/live-icon.png" width="58" height="58" alt="聚合直播">
  &nbsp;&nbsp;
  <img src="docs/ximalaya-icon.png" width="58" height="58" alt="喜马拉雅">
</p>

# DuoFlow

**开源原生全平台影音、多屏直播、小说阅读与有声书客户端（iPhone Duo / iOS · macOS / Windows · Android TV）**

**简体中文** · [English](README.en.md)

![iOS 17+ / iPhone Duo](https://img.shields.io/badge/iOS%2017%2B-iPhone%20Duo%20Native-fe2c55?style=flat-square&logo=apple&logoColor=white) ![macOS 13+ Apple Silicon | Intel](https://img.shields.io/badge/macOS%2013%2B-Apple%20Silicon%20%7C%20Intel-111111?style=flat-square&logo=apple&logoColor=white) ![Windows 10/11 x64 | ARM64](https://img.shields.io/badge/Windows-10%20%7C%2011%20x64%20%7C%20ARM64-0078d4?style=flat-square) ![Android TV](https://img.shields.io/badge/Android-TV%20%2F%20Tablet-3ddc84?style=flat-square&logo=android&logoColor=white) [![Apache-2.0](https://img.shields.io/badge/License-Apache%202.0-2563eb?style=flat-square)](LICENSE)

<br>

<img src="docs/screenshots/duoflow-hero.webp" width="900" alt="DuoFlow iPhone Duo 客户端界面展示">

</div>

> [!IMPORTANT]
> **开源协议与上游致谢**：DuoFlow 基于开源项目 [margbug01/MyDouyin](https://github.com/margbug01/MyDouyin) 遵循 [Apache License 2.0](LICENSE) 衍生开发，保留全部上游核心引擎、桌面端与 Android TV 能力，并深度新增面向 **iPhone Duo 折叠屏与 iOS 17+** 的原生 SwiftUI + 内嵌纯 Go 核心（`DuoFlowCore.xcframework`）客户端。完整第三方声明见 [NOTICE](NOTICE)。
>
> DuoFlow 与抖音、红果短剧、TikTok、哔哩哔哩、YouTube、人人视频、番茄小说、虎牙、斗鱼、喜马拉雅等平台均无官方关联。所有账号凭证、观看历史与片源均仅保存在本地，零遥测收集；TVBox / 网盘 / 直播源与插件均由用户自行添加，请自行确保合法合规使用。

---

## 界面预览（iPhone Duo 展开态实机截图）

| 多平台发现页（展开 180° · 左侧完整导航栏） | 折痕分栏播放与 60/120Hz 弹幕 |
| :---: | :---: |
| <img src="docs/screenshots/duoflow-discover.webp" width="430" alt="多平台发现页"> | <img src="docs/screenshots/duoflow-player.webp" width="430" alt="折痕分栏播放与弹幕"> |
| **物理折痕双页书本阅读（番茄小说）** | **双栏设置、插件管理与客厅伴侣** |
| <img src="docs/screenshots/duoflow-reader.webp" width="430" alt="物理折痕双页书本阅读"> | <img src="docs/screenshots/duoflow-settings.webp" width="430" alt="双栏设置与伴侣"> |

---

## 核心特性

### 1. 多平台原生聚合引擎（纯 Go 内核，零外部工具依赖）
一个应用内无缝切换十余种平台与插件源，无需 Electron、无需 FFmpeg / yt-dlp / Node / 安卓模拟器：

- **短视频与漫剧**：抖音、TikTok、红果短剧（含流式 CENC 解密与竖/横屏多集剧）
- **长视频与社区**：哔哩哔哩（番剧/分段弹幕/AI 字幕/扫码登录）、YouTube（纯 Go SABR 自适应流/中英双语字幕/设备码授权）、人人视频
- **自定义影视与网盘**：TVBox 订阅源（纯 Go MKV/TS/FLV → fMP4 HLS 转封装、广告过滤、文件夹浏览）、OpenList / WebDAV 网盘、自定义插件管理
- **多平台直播**：虎牙 / 斗鱼 / B 站 / 抖音四平台聚合直播 + TVBox IPTV 直播组，实时 WebSocket 弹幕
- **小说与有声书**：番茄小说与微信读书（双页排版、章节预加载、按平台保存进度）、喜马拉雅有声书与播客（全局后台续播 + 迷你播控条）
- **国内外代理隔离**：国内平台直连，TikTok / YouTube / 插件可独立走系统代理或自定义 `http://` / `socks5://` 代理，互不干扰

### 2. 原生 iPhone Duo / iOS 17+ 客户端（`ios/` + `cmd/ioscore/`）
- **内嵌 Go 静态核心（`DuoFlowCore.xcframework`）**：通过 `CGO_ENABLED=1 GOOS=ios -buildmode=c-archive` 编入进程内（`iphoneos/arm64` + `iphonesimulator/arm64`），零 `mygo`/`purego` 依赖泄露，支持 iOS 前后台 Socket 挂起恢复、Jetsam 内存裁剪与 `AVPlayer` 硬解。
- **iPhone Duo 折叠屏深度适配（iOS 27.1+ SDK + iOS 17+ 通用回退）**：
  - 禁用系统默认 82pt 黑色竖栏（`preferredVerticalBarBehavior = .disabled`），展开态（`951×669`）释放完整画布与左侧 6 组完整导航栏；
  - 接入 `UIHingeInteraction` 与原生 `GeometryProxy.reservedRegions(kind: .division)`，精准区分横屏竖折痕、竖屏横折痕、悬停桌面态（Tabletop）与普通 iPhone 横屏；
  - 跨姿态保活底层 `AVPlayerSurface` 不中断播放，小说阅读器在展开态沿物理折痕自动双页分栏。
- **原生播放、弹幕与字幕体验**：
  - 支持在已加载的评论和回复中搜索正文或昵称。抖音、哔哩哔哩、红果短剧、人人视频和 YouTube 支持展开回复并逐页加载。
  - 点播可选 0.5× 至 3×，直播保持原速。
  - 缓冲态冻结时钟的 60/120Hz 零重叠弹幕引擎（滚动/顶部/底部三轨分离、视频有效区域裁切、VOD 指数退避、直播 WS 重连）；
  - 多条重叠字幕、ASS/SRT/VTT 完整解析与 10Hz 同步；分离音视频流双轨同步；
  - 真全屏（隐藏状态栏/底部横条/折叠横屏切换）、长按 2×、横滑进度、竖滑亮度音量、双击 ±10s、外置播放器保活与全局听书迷你条；
  - 局域网客厅伴侣（Bonjour `_mydouyin-companion._tcp` + 手动 IPv4/IPv6 配对）与 `WKWebView` 反向签名桥接。

---

## 目录结构

```text
.
├── cmd/ioscore/            # iOS 进程内 Go 核心 C-Archive 入口（DuoFlowCore.xcframework）
├── ios/                    # 原生 SwiftUI iPhone Duo / iOS 客户端（XcodeGen）
│   ├── Sources/
│   │   ├── Shared/         # 契约模型、DuoPosture 几何引擎、统一主题
│   │   ├── Core/           # CoreRuntime、CoreClient、NativeReverseBridge、CoverImageLoader
│   │   ├── Duo/            # DuoHingeObserver、DuoSplitContainer、DuoAdaptiveChrome
│   │   ├── Player/         # PlaybackController、DanmakuOverlay、SubtitleParser、三态播放舞台
│   │   ├── Browse/         # AppShell、FeedGrid、Detail、Search、History、双页 Reader
│   │   ├── Settings/       # Settings、Web/QR/Cookie 登录、插件管理、伴侣、TVBox/网盘/直播
│   │   └── App/            # AppStore 状态机与 DuoFlowApp 入口
│   ├── Resources/          # Info.plist、AppIcon、PrivacyInfo.xcprivacy
│   └── Tests/              # 39 项单元与内嵌核心集成测试
├── internal/               # 纯 Go 核心引擎、媒体代理与桌面客户端
├── tv/android/             # Android TV / 平板客户端
└── scripts/
    ├── build-ios-core.sh   # 编译双架构 DuoFlowCore.xcframework
    ├── build-ios.sh        # 生成 Xcode 工程、跑 XCTest、打包无签名 IPA
    └── sync-upstream.sh    # 一键同步上游 margbug01/MyDouyin 核心与桌面/TV 更新
```

---

## 快速构建与测试

### 1. Go 核心与全仓测试
```bash
# 运行全部 Go 单元测试（含 Swift/Go 契约同步检查 TestSwiftContractSync）
go test -short . ./internal/... ./cmd/ioscore

# 并发竞态测试
go test -race -short ./internal/core ./internal/media ./internal/netproxy ./internal/bili ./internal/plugin ./cmd/ioscore
```

### 2. iOS / iPhone Duo 构建、测试与打 IPA
需要 macOS + Xcode + [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）+ Go 1.27.3+：

```bash
# 一键编译 Go 核心 XCFramework + 生成 Xcode 工程 + 跑 iPhone Duo 模拟器 XCTest + 打包无签名 IPA
./scripts/build-ios.sh --test --ipa

# 产物位置：
# - build.noindex/ios-core/DuoFlowCore.xcframework
# - build.noindex/DuoFlow-unsigned.ipa（可直接用 AltStore / SideStore / Sideloadly / 巨魔签名安装）

# 用 Xcode 打开工程真机签名运行（在 Signing & Capabilities 选择你的 Apple Team）
open ios/DuoFlow.xcodeproj
```

### 3. 拉取上游更新（`margbug01/MyDouyin`）
为了在重命名为 **DuoFlow** 的同时依然能轻松吸收上游核心、平台适配与桌面/TV 更新，仓库保留了上游 Go 模块路径与 `.upstream-sync` 基线标记：

```bash
# 1. 查看上游新增提交（只拉取不改动工作区）
./scripts/sync-upstream.sh

# 2. 三方合并应用上游代码改动（自动排除 DuoFlow 的 README / NOTICE / ios / cmd/ioscore）
./scripts/sync-upstream.sh --apply

# 3. 通过验证后记录本次 --apply 的提交。若上游又有更新，留给下一次同步
go test -short . ./internal/... ./cmd/ioscore && ./scripts/build-ios.sh --test
./scripts/sync-upstream.sh --bump
```

---

## 开源协议

本项目基于 [Apache License 2.0](LICENSE) 发布。上游及第三方组件版权与许可说明详见 [NOTICE](NOTICE)。
