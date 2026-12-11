# Fanqie Novel (MyFanqie) and Ximalaya (MyXimalaya) guide

[Back to README](../../README.en.md) · [简体中文](../fanqie-ximalaya.md)

MyFanqie and MyXimalaya share the Reading & Audio mode group (`Cmd+6` on macOS, `Ctrl+6` on Windows / Linux; press again to switch between them). You can read novels in MyFanqie while MyXimalaya continues playing audiobooks in the docked bottom mini-bar.

---

## MyFanqie mode (Fanqie Novel)

The floating left rail provides four entries: **Shelf, Store, Charts, and History**. Reading records and search join cross-mode Hub history (`hub.json`) and cross-source search.

> [!IMPORTANT]
> MyFanqie reads free chapters directly. Paid chapters, paid stories, and paid publications remain locked and paid authentication is never bypassed. Custom book sources and optional HTTP Sidecars are user-supplied; verify that you have the right to use them.

### Capabilities

| Module | Details |
| --- | --- |
| **Direct free-chapter reading and stale-ID healing** | Reads full directories and free chapter text via anonymous endpoints without QR login or an Android emulator, falling back to web endpoints when needed while keeping paid chapters locked. If a cached chapter ID expires (`101004`), the reader re-resolves the chapter by index and directory automatically. |
| **Store, charts, and Hongguo cross-links** | Covers Shelf, Store (`Recommend / Popular / Published / Genres`), Charts, Search, and local History. Links bidirectionally with MyHongguo dramas (**Read original** from Hongguo into `MyFanqie`, and **Find short dramas** / **Find comic dramas** back into `MyHongguo`). |
| **Native typography, narrow window, and split side-pane** | Adjust font size (`13–32 px`), line height (`1.30–2.40×`), desktop page width (up to `1800 px`), first-line indent, 5 paper themes (`Follow / Paper / Sepia / Sage / Night`), and Scroll or Paged modes (scrolling past the end of a chapter in scroll mode advances to the next chapter). Includes next-chapter prefetch, bookmarks, in-chapter and cached-book search, and local WOFF-to-TTF font unpacking. Standalone `MyFanqie` supports narrow windows down to `500 DIP`, and also runs inside the right split side-pane alongside video playback without stealing video shortcuts. |
| **Paragraph, chapter, and book comments** | Parses official paragraph indices to display inline comment count bubbles at the end of paragraphs (toggleable in typography settings). Opens a comment drawer from the top bar or chapter footer (docked side-by-side at `>= 1080 DIP`, floating overlay on narrow windows) switching across **Paragraph / Chapter / Book comments** with hot/latest sorting and nested replies. Book detail pages also offer a **Book reviews** modal with ratings, reading duration, and attached images. Hidden for third-party book sources. |
| **High-speed auto-read (50–2000 WPM)** | Supports continuous scroll and timed page-turn auto-read from `50` to `2000` characters per minute (`0.35s` minimum page dwell), with four presets (`Slow 100 / Medium 200 / Fast 450 / Turbo 900`) and adaptive stepping. Click blank text area to pause or resume. |
| **Read-aloud TTS** | Click **Listen** in the reader toolbar for a floating player bar with active paragraph highlight, scroll follow, next-paragraph pre-synthesis, automatic next-chapter advance (stops on locked chapters), pitch-preserving `0.5x–2.0x` speed, and OS `NowPlaying` controls. Uses built-in offline OS speech (`say` on macOS, SAPI on Windows, [Piper](https://github.com/rhasspy/piper) on Linux with Piper and a Chinese voice model installed) by default, plus an optional **OpenAI-compatible `/v1/audio/speech`** endpoint (API key stored in the OS keychain, automatic fallback to offline OS TTS) with an independent `200 MiB` LRU audio cache. |
| **Cloud shelf and automatic cross-device progress sync** | Optional Fanqie web account sign-in (credentials stored strictly in the OS keychain) enables bidirectional cloud shelf and progress sync **for the built-in `fanqie` source only** (custom-source books stay strictly local). Cloud progress alignment is enabled by default: newer mobile reading positions advance desktop and TV cards automatically (scanning up to 200 full-field history items while preventing stale opens from overwriting newer mobile progress). Large shelves use a `90s` desktop timeout (`30s` on TV) with missing-field batch fetch degradation. |
| **Offline cache, TXT export, and custom sources** | Bounded local LRU disk cache (default `100 MiB`, configurable or `0` to disable), throttled **Cache all** (skipping cached and locked chapters), and UTF-8 **Export TXT** (cached readable chapters only). Supports JSON shelf/bookmark export/import, WebDAV backup, declarative JS-free JSON/regex custom book sources (local file, paste, or SSRF-guarded URL; Legado JS sources are rejected), and user-supplied HTTP Sidecars (bearer token stored in OS keychain). |

### MyFanqie default reader shortcuts

All 8 reader shortcuts can be rebound under **Settings > Shortcuts**:

| Action | Default shortcut |
| --- | --- |
| Previous or next chapter | `[` / `]` (also `Left` / `Right` in scroll mode) |
| Previous or next page | `PageUp` / `PageDown` (also `Left` / `Right` / `Space` in paged mode) |
| Toggle table of contents | `G` |
| Add or remove quick bookmark | `B` |
| Play or pause TTS read-aloud | `R` |
| Find in book | `Cmd+F` (macOS) / `Ctrl+F` (Windows / Linux) |

---

## MyXimalaya mode (Ximalaya)

The floating left rail provides cross-mode **History** plus **Recommend, Categories, Rankings, Mine, and History** across desktop, Android TV, and CLI for audiobooks, comedy, storytelling, and podcasts.

### Capabilities

| Module | Details |
| --- | --- |
| **Discovery, categories, rankings, and search** | Curated recommendations, multi-filter categories (Comprehensive, Newest, Hottest), trending audio charts, and dual-tab Album / Track search integrated with top-bar cross-source search and global `hub.json` history. |
| **Album details, paginated tracks, and manuscripts** | Displays ratings, play counts, narrator info, synopses, and 200-track paginated episode lists (ascending/descending sort and resume marker), plus an expandable **Manuscript** drawer for supported tracks. |
| **Persistent player bar and cross-mode playback** | Docked 76 px player bar integrated with OS `NowPlaying`, `0.75x–3.0x` pitch-preserving speed, sleep timer (`15 / 30 / 60 min` or end of track), and loudness normalization. Switching to `MyFanqie` to read novels or browsing silent feeds keeps a mini audio bar playing in the background, pausing automatically whenever another mode starts audible video or TTS. |
| **`nyx` cloud history and latest-timestamp resume** | Syncs listening history via Ximalaya's shared multi-device `/nyx/v1/history/query/android` endpoint. Both desktop and Android TV compare cloud and local timestamps on launch and resume from whichever position is newer. |
| **QR / cookie sign-in and listen-time unlocking** | Free public albums play without sign-in with local subscriptions and history. Optional Ximalaya QR or cookie login syncs cloud subscriptions and unlocks VIP or paid tracks via the lite listen-time welfare quota, honestly metering and debiting real elapsed listening time on both desktop and TV. |
