# Douyin (MyDouyin) and TikTok (MyTikTok) guide

[Back to README](../../README.en.md) · [简体中文](../douyin-tiktok.md)

MyDouyin and MyTikTok share the Short Video mode group. Press `Cmd+1` (macOS) or `Ctrl+1` (Windows / Linux) to enter the group, and press it again to toggle between Douyin and TikTok. Both modes share the native short-video player while keeping page stacks, login sessions, watch history, and network routes separate.

---

## MyDouyin mode

<div align="center">
<img src="../../docs/screenshots/player.webp" width="880" alt="MyDouyin native Douyin video player screenshot showing 1080p playback, side engagement rail, and live danmaku controls">
</div>

### Capabilities

| Module | Details |
| --- | --- |
| **Orbit home screen** | Opens to a centered search bar surrounded by 8 video cards. Switch across Picks, Following, Watch Later, and History, cycle non-repeating batches via click or scroll wheel, toggle pure search or Douyin trending topics, and render cached local snapshots immediately on launch. |
| **Native VOD and Skip Live** | Vertical slide switching, `W/A/S/D` and arrow-key navigation (hold `Right` or `D` for 2x speed), double-tap `Space` to like with a centered heart animation, quality and speed menus, autoplay-next, clean screen (shows a `2.5 DIP` bottom progress line while controls fade out), audio-only listening, picture-in-picture, theater mode with **Fit to video**, and fullscreen. Enable **Skip Live** under **Settings > Playback** to filter live rooms out of recommendation feeds. |
| **7-level video scale and crop** | Both live rooms and VOD streams provide a scale menu with Fit, Fill, Stretch, and `125%`, `150%`, `175%`, `200%` centered zoom crop to remove top and bottom black bars in portrait multi-host streams across macOS, Windows, and Linux native layers. |
| **Chapter list and frame preview** | Videos with chapters show chapter dots along the seek bar. Hover to inspect timestamp, chapter title, and sprite-sheet frame preview, or open the clickable chapter menu from the bottom bar to jump directly. |
| **Expandable long descriptions** | Descriptions longer than two lines display an **Expand / Collapse** button. Expanded text renders inside a dark translucent scrollable overlay with clickable `#topics`, `@mentions`, and text copy; scrolling inside the overlay does not switch videos. |
| **Customizable sidebar and channels** | Covers Picks, Recommend, Following, Friends, Live, Short Dramas, Mixes, Creator Profiles, Works, Likes, Saves, Watch History, Watch Later, read-only DMs, and Notifications. You can customize left-rail entries and pin **My Likes** and **My Favorites** directly. Sidebars adapt to window width (`340 / 380 / 420 DIP`), and videos watched past 2 seconds batch-report to Douyin watch history. |
| **Live rooms** | Multi-quality H.264 stream selection (Original, Blu-ray, Ultra HD, HD, SD, Auto), automatic primary and backup CDN failover, live danmaku, chat feed, and regular gifting. On macOS, recommendation live cards carrying fresh stream URLs start playing directly without blocking on room-entry calls. |
| **Comments, image replies, and in-app links** | Virtualized comment list with nested reply threads and **Author** badges on top-level comments, replies, and `@` targets. Supports Douyin emoji picker, image upload via file picker, clipboard paste, or drag-and-drop, full-resolution lightbox (`Left` / `Right` to switch, `+` / `-` / `0` to zoom), and in-app opening for video, note, profile, `@mention`, and `v.douyin.com` links. |
| **Search and local short videos** | Search defaults to All (Comprehensive) with an All / Video switcher. Local short videos support a category menu (`E`, then `1` through `9` to toggle categories) and moving files to Trash or Recycle Bin (`Delete` or `Cmd+Backspace`, press twice to confirm). |
| **Caching and weak-network resilience** | Local media proxy includes a `24 MiB / 64 MiB` chunked RAM cache (re-seeking regular and CENC streams without re-fetching), 32-connection pool with automatic retries, head and next-item prewarming, second-to-last prefetch paging, and a centered buffering pill when seeks exceed `300ms`. |
| **On-demand signing and single instance** | Write actions (like, save, follow, comment, danmaku) spin up an ~80 MB signing page on demand and destroy it after 10 seconds idle. WebView prewarming and captcha-loop gating prevent repeated verification popup storms. A single-instance lock prevents duplicate launches from invalidating sessions. |

### Douyin and TikTok shortcuts

All shortcuts below can be rebound under **Settings > Shortcuts**:

| Action | Default shortcut |
| --- | --- |
| Like / double-tap `Space` to like (Douyin) | `Z` / double-tap `Space` |
| Toggle comments | `X` |
| Favorite (save) | `C` |
| Toggle creator works (TikTok opens creator profile) | `F` |
| Follow or unfollow | `G` |
| Watch later | `L` |
| Download current video or image post | `V` |
| Autoplay / danmaku / clean screen | `K` / `B` / `J` |
| Not interested (Douyin feed) / recommend to friends (Douyin) | `Alt+R` / `P` |
| Local video category menu / move to Trash | `E` / `Delete` or `Cmd+Backspace` |

---

## MyTikTok mode

MyTikTok shares the native short-video surface, Orbit home, and 7-level video zoom while adding multilingual subtitle translation, overseas proxy isolation, and OS-encrypted session storage on Windows.

### Capabilities

| Module | Details |
| --- | --- |
| **For You and channels** | Browse For You, Following, Search, Creator Profiles, and TikTok Live with Skip Live and expandable long descriptions, keeping page stacks and accounts completely separate from MyDouyin. |
| **WebVTT subtitles and caption translation** | Renders native WebVTT subtitles over video and translates non-Chinese subtitles to Chinese by default, plus inline **Show translation / Show original** toggles for foreign captions (configurable under **Settings > Playback > Subtitles**). |
| **Comments and interactions** | Browse comment threads and nested replies (with Author badges), like, favorite, follow creators, and post comments with built-in X-Bogus signing. |
| **Sign-in options and encrypted cookies** | Supports in-app web, QR, and email sign-in, plus clipboard cURL or Cookie-Editor JSON import for external browser passkey logins. On Windows, sessions are encrypted via native DPAPI (`TikTok/cookies.dpapi`, bound to the current Windows user, migrating and removing legacy plaintext `cookies.json` automatically). On macOS and Linux, cookies persist locally with `0600` permissions. |

---

## Overseas proxy isolation and routing rules

1. **System proxy detection or manual proxy**: In MyTikTok and MyYouTube, API calls, media streaming, and subtitle translation follow your OS system proxy automatically when left blank (macOS network proxy via `scutil`, Windows Internet Options, reacting within 5 seconds). You can also enter a manual `http://` or `socks5://` overseas proxy (shared by TikTok, YouTube, and MyTV) and set a TikTok region under **Settings > Network & Proxy**.
2. **Domestic modes stay direct**: The overseas proxy never affects Douyin, Hongguo, bilibili, Renren Video, Fanqie Novel, MyLive, or Ximalaya.
3. **Rule-based proxy tools (such as Clash)**: Route all ByteDance domains directly, not just `GEOSITE,douyin`. Douyin login and captcha flows call shared domains including `zijieapi.com`, `bytedance.com`, and `byteimg.com`. Routing those through an overseas node mixes domestic and overseas IPs in one session and triggers error `[5014]`. Place the TikTok rule ahead of `bytedance` because `bytedance` includes `tiktok.com`:

```text
GEOSITE,tiktok,PROXY
GEOSITE,bytedance,DIRECT
GEOSITE,cn,DIRECT
```
