# Multi-Live Hub (MyLive) guide

[Back to README](../../README.en.md) · [简体中文](../mylive.md)

MyLive occupies the Multi-Live mode group (`Cmd+5` on macOS, `Ctrl+5` on Windows / Linux). It combines **Huya Live**, **Douyu Live**, **bilibili Live**, and **Douyin Live** in one native hardware-decoded workspace for single-stream focus or multi-pane viewing.

---

## Capabilities

| Module | Details |
| --- | --- |
| **Pure-Go 4-platform direct streams** | Built-in pure-Go Huya stream resolver and danmaku, pure-Go `goja` Douyu stream extraction and STT danmaku (with commercial CDN preference and TLS compatibility), plus bilibili and Douyin live streams and WebSocket danmaku with no browser tabs needed. |
| **Five layouts, quick swap, and dual-monitor pop-out** | Top bar switches among `1x1` (single), `1x2` (left/right), `2x1` (top/bottom), `1+2` (main + 2 side), and `2x2` (quad-view). Double-click any cell to zoom or enter web fullscreen, swap any secondary cell with `#1` main stage without rebuffering, drag MyLive into the side split pane, or pop it out into an independent secondary window for a second monitor. |
| **4-platform search and custom groups** | Left sidebar manages followed streamers across all four platforms, polling live status every 90 seconds and pinning online rooms at the top. Supports custom groups (such as Esports, Console, Outdoor), parallel 4-platform search, and direct room ID or URL playback. |
| **Per-pane controls and 300% volume gain** | The top bar stays clean with layout and global mute only. Each pane has its own auto-hiding player bar (fades after 2.5 seconds) with line/quality switching, contain/cover fit, per-cell danmaku toggle and size/opacity controls, independent mute and `0%–300%` volume gain (mouse-wheel adjustable, one-click `100%` reset, with the default `-6 dB` attenuation removed), right-click context menu, and a live chat drawer supporting pinned highlighted messages. |
| **Floating PiP cycling** | Picture-in-picture mode lets you cycle across all currently playing live cells using the scroll wheel or `Up` / `Down`. |
| **Platform sign-in and session reuse** | Public streams play without sign-in. For highest-bitrate sources or room chat, MyLive supports direct native Huya QR login, Douyu QR or cookie login, and automatic reuse of local bilibili and Douyin sessions. |

---

## MyLive shortcuts

| Action | Default shortcut |
| --- | --- |
| Solo audio on pane 1 / 2 / 3 / 4 (mutes other panes; press again to restore) | `1` / `2` / `3` / `4` |
| Mute or unmute active pane | `M` |
| Reconnect active pane stream | `R` |
| Cycle active pane focus | `Tab` |
| Refresh live status for all followed streamers | `F5` |

> [!NOTE]
> MyLive subscriptions and platform cookies save locally in `live-follows.json`, `huya-cookies.json`, and `douyu-cookies.json`. Android TV also includes MyLive mode and accepts room IDs or URLs via the phone scan helper.
