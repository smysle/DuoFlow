# bilibili (MyBili) guide

[Back to README](../../README.en.md) · [简体中文](../bilibili.md)

MyBili shares the Video Community mode group with YouTube (`Cmd+3` on macOS, `Ctrl+3` on Windows / Linux; press again to switch between bilibili and YouTube). The floating left rail provides seven entries: **Home, Dynamics, Popular, Rankings, Anime, Live, and Mine**.

---

## Capabilities

| Module | Details |
| --- | --- |
| **Personalized App and Web dual feed** | Switch between **Personalized (App)** and **Web Recommend** from the Home top bar (preference persists across launches). Signed-in users default to bilibili's mobile App recommendation feed with automatic fallback to Web Recommend if upstream fails. Press `F5` to refresh feeds or search results; up to 200 decoded home thumbnails (`80 MB` cap) stay cached during playback so returning never flashes blank cards. |
| **Card feedback and blocklist manager** | Each recommendation and popular card has a `⋯` menu for **Not interested** (by tag or channel) and **Block uploader** (syncs with bilibili's server blacklist when signed in) with one-click undo. Manage blocked uploaders and tags in the top-bar **Blocklist** dialog. |
| **Native decode and multi-CDN DASH acceleration** | Bridges split DASH audio and video tracks to HLS locally for AVFoundation (macOS) and Media Foundation (Windows) hardware decoding. The proxy supports multi-connection, multi-CDN concurrent chunked downloads (independent HTTP/1.1 connections, `256 KiB` to `2 MiB` dynamic chunks, up to 6 concurrent streams, `48 MiB` low-priority prefetch for the next two segments, CDN node scoring, `403`/timeout backoff, and slow-tail hedging), toggled via the **Accelerate** (`加速`) button on the player bar. High-bitrate index timeouts automatically step down one quality tier, and manual quality choices persist for the session. |
| **Multi-account VIP stream borrowing** | Save and switch across multiple bilibili accounts. While browsing on a standard account, MyBili automatically borrows a saved VIP account to fetch 4K, HDR, or high-frame-rate streams (the quality menu shows which account was borrowed, and failures fall back cleanly to the active account). |
| **Three-tab sign-in dialog** | Sign in via **QR code**, **In-app WebView** (muted WebView automatically captures `.bilibili.com` cookies), or **Cookie import** (accepts HTTP `Cookie` headers, Cookie-Editor JSON, Netscape `cookies.txt`, and key-value pairs, validating via account API before saving to the multi-account store). Useful for international and multi-account setups. |
| **Pure-Go DASH batch downloads** | Remuxes split `.m4s` DASH audio and video streams into standard `.mp4` files in pure Go with zero FFmpeg dependency (supports VIP stream borrowing). Download single-part videos from the player bar, or select and batch-download multi-part videos, UGC collections, and DRM-free anime episodes (skipping trailers automatically) from the episode drawer, tracked in the top-bar download panel. |
| **Favorites batch actions and playlists** | Own favorite folders support a **Batch manage** mode to select multiple or all loaded videos and move, copy, or remove them in bulk. Watch Later and Favorites support sequential, reverse, and deterministic shuffle playback queues with a side playlist panel and automatic advance across multi-part videos. |
| **Segmented danmaku and AI subtitles** | Loads long-video danmaku in 6-minute segments (up to 3,000 per segment, 60 segments max). Supports hover-to-pause with collision-free resume, continuous sliders for font size, opacity, area, and speed, pakku-style grouped repeat counts `text (12)`, top-letterbox danmaku placement on widescreen videos, live danmaku posting, and bilibili AI subtitles when signed in. |
| **Comments, wide cards, resume, and in-app links** | Rankings, Watch History, and Watch Later use two-column wide cards. Resumes long videos (including multi-part) at the last local part and timestamp with a **Play from start** prompt. Click **Share** to copy the link or right-click to copy the BV ID. Supports like, coin, one-tap triple, save, and follow. Links in comments and descriptions (videos, uploader spaces, anime, live rooms, `b23.tv` short links, bare BV IDs, and blue search terms) open directly inside the app. |
| **Live rooms, uploader spaces, and right-click actions** | Live recommendations and search with WebSocket danmaku, Super Chats, quality switching, and chat. Clicking an uploader opens their space and resumes playback on return. Drag the left edge of the player sidebar (`300` to `640 px`) to resize it, and map right-click or double-right-click on the video to toggle comments, go back, or return home. |
| **True HDR via external player on Windows** | Built-in playback stays SDR on Windows to avoid dark 8-bit BGRA rendering. When signed into a VIP account with quality set to Auto or 4K, clicking **External player** fetches the `qn=125` 10-bit PQ / BT.2020 HDR stream through the local proxy and hands it to your external player (falling back cleanly after 5 seconds if unavailable). |

---

## bilibili shortcuts

All 14 bilibili shortcuts can be rebound under **Settings > Shortcuts** (several defaults avoid global `W`, `D`, `T`, and `M` bindings):

| Action | Default shortcut |
| --- | --- |
| Refresh Home, Dynamics, list, or search results | `F5` |
| Toggle right sidebar (comments, episodes, danmaku, playlist) | `X` |
| Fullscreen / theater mode (widescreen) | `F` / `Shift+T` |
| Like / one-tap triple | `Q` / `Shift+Q` |
| Coin / favorite / watch later / follow uploader | `C` / `E` / `L` / `G` |
| Toggle danmaku | `B` |
| Mute or unmute | `Shift+M` |
| Previous or next part / playlist item | `P` or `PageUp` / `N` or `PageDown` |
| Go back | `Cmd+[` (macOS), `Alt+Left`, or `Backspace` |

> [!NOTE]
> bilibili sessions save locally to `bilibili-session.json` (and the multi-account store) inside the app config directory, isolated from all other modes.
