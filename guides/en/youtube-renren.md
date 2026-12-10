# YouTube (MyYouTube) and Renren Video (MyRenren) guide

[Back to README](../../README.en.md) · [简体中文](../youtube-renren.md)

MyYouTube belongs to the Video Community group (`Cmd+3` / `Ctrl+3`, paired with MyBili). MyRenren belongs to the Series & Movies group (`Cmd+4` / `Ctrl+4`, paired with MyTV).

---

## MyYouTube mode

The floating left rail provides five entries: **Home, Explore, Subscriptions, Live, and Mine**.

### Capabilities

| Module | Details |
| --- | --- |
| **Pure-Go SABR hardware playback** | Built-in pure-Go YouTube SABR (Server ABR) adaptive streaming decoded natively by AVFoundation on macOS and Media Foundation on Windows (auto-selecting hardware-compatible AV1 or H.264 tracks) with **no Node, Deno, yt-dlp, or FFmpeg required**. An on-demand hidden WebView runs only when minting BotGuard PoTokens or solving signatures, then destroys itself after 3 minutes idle. |
| **Multi-language audio track switcher** | Selects the video's original audio language by default so auto-dubbing does not replace original speech. Use the **Audio track** selector on the player control bar to switch across available dubbed tracks anytime. |
| **Bilingual subtitles and watch drawer** | Fetches multilingual captions with translation support, letting you toggle **Bilingual (Original + Chinese) / Translation Only / Off** in the player menu. Videos without native captions can use the global AI subtitles pipeline. The right drawer combines nested comments, clickable video chapters, and related videos. |
| **Home, Explore, channels, and direct URLs** | Browse personalized Home, Explore topics (Music, News, Courses, Sports, Live), Subscriptions, Live, and Mine (History, Watch Later, Liked). Search supports suggestions as well as pasting a YouTube URL or video ID directly; open any channel page to browse uploads and subscribe. |
| **One-click OAuth2 sign-in** | Uses YouTube TV OAuth2 device authorization: click **One-click browser sign-in** (copies the code and opens the pre-filled activation page) or scan the QR code on your phone. Sessions save locally to `youtube-session.json` and sync Home, Subscriptions, History, Watch Later, Liked videos, Likes, Channel Subscriptions, and Save to Watch Later. |
| **Overseas proxy and live platform notes** | Shares the overseas proxy setting with MyTikTok (auto-detects OS system proxy when blank, or manual `http://` / `socks5://`) without affecting domestic modes. YouTube Live plays natively on macOS; on Windows, SABR live streams are not yet supported and prompt to open in a browser. |

---

## MyRenren mode

The floating left rail provides cross-mode **History** plus **Home, Categories, Rankings, and Mine** for US, Korean, and Japanese series, movies, and anime via a pure-Go client and native OS hardware decoding.

### Capabilities

| Module | Details |
| --- | --- |
| **Home channels and poster shelves** | Horizontal channel navigation covers Featured, US, Korean, Japanese dramas, movies, and anime, paired with a hero banner strip and 2:3 vertical poster shelves displaying ratings, corner badges, and episode status tags. |
| **Multi-row filters and two-level rankings** | **Categories** offers multi-row filter pills for type, area, year, genre, and sort order with one-click reset. **Rankings** switches across top-level boards and sub-boards in two-column wide cards showing rank medals, ratings, and synopses. |
| **Cross-source search and hot search** | Top search integrates shared recent searches (single-item delete and clear all), cross-source search, debounced suggestions, and Renren hot search to jump straight into playback or results. |
| **Native playback and Alibaba Cloud CDN failover** | Pure-Go client prefers direct Alibaba Cloud CDN routes with automatic backup failover. Supports multi-season and grouped episode switching, auto-advance, quality selection (`SD / HD / 4K`), VIP pre-roll auto-skip, trailer fallback for web-restricted titles, `0.5x–2x` playback speed, theater mode, and fullscreen. |
| **Four-tab player drawer** | Right-hand drawer integrates **Episodes**, **Comments** (hot/latest sort with expandable nested replies), **Danmaku** (All and Curated toggle with clickable timestamps and live overlay), and **Related** titles. |
| **Public browsing and zero-copy sign-in** | Browse and play public episodes without signing in. For HD streams or cloud sync, sign in inside the app via **SMS verification code (with built-in Shumei slider captcha)**, **Android App QR scan**, or **automatic in-app WebView login** with no manual token copy-paste. Sessions persist in `renren-session.json` (`0600` permissions), syncing cloud watch history and favorites under **Mine**. Connects directly as a domestic mode. |
