package app

import (
	"context"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"douyin/internal/media"
	"douyin/internal/yt"
)

func ytAudioTestHarness(t *testing.T, formatsByID map[string][]yt.Format) (*app, *ui.Tester, *biliOpenedPlayers) {
	t.Helper()
	opened := &biliOpenedPlayers{}
	svc := &stubYTService{
		watchFn: func(_ context.Context, id string) (*yt.WatchSession, error) {
			return &yt.WatchSession{
				VideoID:         id,
				ServerABRURL:    "https://example.test/sabr",
				UstreamerConfig: []byte("cfg"),
				Formats:         formatsByID[id],
			}, nil
		},
	}
	settingsFile := filepath.Join(t.TempDir(), "settings.json")
	a := withRoots(&app{
		pages: []*page{stub("推荐", 1)}, posted: make(chan func(), 128),
		settingsFile: settingsFile, volume: 1,
		newYTService: func(yt.Config) yt.Service { return svc },
		prepareYTSABR: func(_ context.Context, _ yt.Service, ws *yt.WatchSession) (string, []byte, error) {
			return ws.ServerABRURL, nil, nil
		},
		openYTStream: func(_ context.Context, _ string, opts media.StreamOptions, _ bool) (players, error) {
			fp := &fakeHGVideoPlayer{opts: opts, dur: 10 * time.Minute}
			opened.add(fp)
			return players{vp: fp}, nil
		},
	})
	t.Cleanup(a.ytClose)
	a.loadSettings(settingsFile)
	a.openHubLog()
	tt := newTester(a)
	a.switchMode(modeYouTube)
	a.yt.cfg.AllowAV1, a.yt.cfg.PreferH264 = false, true
	return a, tt, opened
}

func TestYTAudioTrackHUDAndSwitching(t *testing.T) {
	t.Parallel()
	multi := []yt.Format{
		{Itag: 137, IsVideo: true, MimeType: "video/mp4", Codecs: "avc1", Height: 1080, Width: 1920},
		{Itag: 136, IsVideo: true, MimeType: "video/mp4", Codecs: "avc1", Height: 720, Width: 1280},
		{
			Itag: 140, IsAudio: true, MimeType: "audio/mp4", Codecs: "mp4a.40.2", Bitrate: 140_000,
			AudioTrackID: "zh-Hans.6", AudioTrackName: "中文（简体）", AudioIsDefault: true, AudioIsAutoDubbed: true,
		},
		{
			Itag: 140, IsAudio: true, MimeType: "audio/mp4", Codecs: "mp4a.40.2", Bitrate: 128_000,
			AudioTrackID: "en.4", AudioTrackName: "English", AudioIsOriginal: true,
		},
	}
	single := []yt.Format{
		{Itag: 137, IsVideo: true, MimeType: "video/mp4", Codecs: "avc1", Height: 1080, Width: 1920},
		{Itag: 140, IsAudio: true, MimeType: "audio/mp4", Codecs: "mp4a.40.2", Bitrate: 128_000},
	}

	a, tt, opened := ytAudioTestHarness(t, map[string][]yt.Format{
		"single": single,
		"multi":  multi,
	})

	// 1. Single-track video hides the 「音轨」 HUD pill.
	ytOpenAndWait(t, a, tt, "single")
	tt.Frame()
	if tt.HasText("音轨") {
		t.Fatalf("single-track video should hide 音轨 pill, texts=%q", tt.Texts())
	}

	// 2. Multi-language video defaults to original track (en.4) instead of IP-default auto-dubbed (zh-Hans.6).
	yp := ytOpenAndWait(t, a, tt, "multi")
	tt.Frame()
	if !tt.HasText("音轨") {
		t.Fatalf("multi-track video should show 音轨 pill, texts=%q", tt.Texts())
	}
	if got := opened.at(opened.len() - 1).opts.SABR.Audio.AudioTrackID; got != "en.4" {
		t.Fatalf("initial audio track = %q, want en.4", got)
	}

	// 3. Popovers stay mutually exclusive.
	if err := tt.Click("音轨"); err != nil {
		t.Fatalf("click 音轨: %v", err)
	}
	tt.Frame()
	if !yp.audioOpen || !tt.HasText("English (原声)") || !tt.HasText("中文（简体）") {
		t.Fatalf("expected audio popover open with track labels, open=%v texts=%q", yp.audioOpen, tt.Texts())
	}
	if err := tt.Click("1080P"); err != nil {
		t.Fatalf("click quality pill: %v", err)
	}
	tt.Frame()
	if yp.audioOpen || !yp.qualityOpen {
		t.Fatalf("opening quality popover should close audio popover: audio=%v quality=%v", yp.audioOpen, yp.qualityOpen)
	}

	// 4. Advance playback, pause, and switch audio track: preserves position and pause state.
	const pos = 42 * time.Second
	opened.at(opened.len() - 1).setPos(pos)
	a.ytTogglePlay()
	if !yp.paused {
		t.Fatal("expected player paused before audio track switch")
	}
	if err := tt.Click("音轨"); err != nil {
		t.Fatalf("reopen 音轨: %v", err)
	}
	tt.Frame()
	if yp.qualityOpen || !yp.audioOpen {
		t.Fatalf("opening audio popover should close quality popover: audio=%v quality=%v", yp.audioOpen, yp.qualityOpen)
	}
	beforeOpens := opened.len()
	if err := tt.Click("中文（简体）"); err != nil {
		t.Fatalf("click 中文（简体）: %v", err)
	}
	waitYTPost(t, a, tt, func() bool { return opened.len() == beforeOpens+1 && !a.yt.player.loading })
	switched := opened.at(opened.len() - 1)
	if got := switched.opts.SABR.Audio.AudioTrackID; got != "zh-Hans.6" {
		t.Fatalf("switched audio track = %q, want zh-Hans.6", got)
	}
	if switched.Position() != pos {
		t.Fatalf("switched playback position = %v, want %v", switched.Position(), pos)
	}
	if !yp.paused || switched.Playing() {
		t.Fatalf("expected pause state preserved across audio switch: yp.paused=%v playing=%v", yp.paused, switched.Playing())
	}
	if yp.audioOpen {
		t.Fatal("expected audio popover closed after selection")
	}

	// 5. Switching quality preserves the chosen audio track on the same video.
	yp.qualityOpen = true
	tt.Frame()
	beforeQuality := opened.len()
	if err := tt.Click("720P"); err != nil {
		t.Fatalf("click 720P: %v", err)
	}
	waitYTPost(t, a, tt, func() bool { return opened.len() == beforeQuality+1 && !a.yt.player.loading })
	if got := opened.at(opened.len() - 1).opts.SABR.Audio.AudioTrackID; got != "zh-Hans.6" {
		t.Fatalf("quality change lost selected audio track: got %q, want zh-Hans.6", got)
	}

	// 6. Opening a different video resets the per-video audio track selection.
	ytOpenAndWait(t, a, tt, "single")
	if a.yt.player.wantAudioTrackID != "" {
		t.Fatalf("opening new video should reset wantAudioTrackID, got %q", a.yt.player.wantAudioTrackID)
	}
}

func TestYTDownloadUsesSelectedOrOriginalAudioTrack(t *testing.T) {
	dir := t.TempDir()
	old := downloadsDir
	downloadsDir = func() (string, error) { return dir, nil }
	t.Cleanup(func() { downloadsDir = old })

	multi := []yt.Format{
		{Itag: 137, IsVideo: true, MimeType: "video/mp4", Codecs: "avc1", Height: 1080, Width: 1920},
		{
			Itag: 140, IsAudio: true, MimeType: "audio/mp4", Codecs: "mp4a.40.2", Bitrate: 140_000,
			AudioTrackID: "zh-Hans.6", AudioTrackName: "中文（简体）", AudioIsDefault: true, AudioIsAutoDubbed: true,
		},
		{
			Itag: 140, IsAudio: true, MimeType: "audio/mp4", Codecs: "mp4a.40.2", Bitrate: 128_000,
			AudioTrackID: "en.4", AudioTrackName: "English", AudioIsOriginal: true,
		},
	}
	a, tt, _ := ytAudioTestHarness(t, map[string][]yt.Format{"dQw4w9WgXcQ": multi})
	var downloadedAudioID string
	a.saveYTSABR = func(_ context.Context, _ *http.Client, _ map[string]string, src media.SABRSource, dst string, _ func(time.Duration, time.Duration)) error {
		if src.Audio != nil {
			downloadedAudioID = src.Audio.AudioTrackID
		}
		return os.WriteFile(dst, []byte("ok"), 0o600)
	}

	ytOpenAndWait(t, a, tt, "dQw4w9WgXcQ")
	if err := tt.Click("下载"); err != nil {
		t.Fatalf("click 下载: %v", err)
	}
	tt.Frame()
	if err := tt.Click("开始下载"); err != nil {
		t.Fatalf("click 开始下载: %v", err)
	}
	waitYTPost(t, a, tt, func() bool { return tt.HasText("已完成") })
	if downloadedAudioID != "en.4" {
		t.Fatalf("download audio track = %q, want original en.4", downloadedAudioID)
	}
}

func TestYTAudioI18nTranslations(t *testing.T) {
	if got := enText["音轨"]; got != "Audio" {
		t.Fatalf("enText[音轨] = %q, want Audio", got)
	}
	if got := enText["%s (原声)"]; got != "%s (Original)" {
		t.Fatalf("enText[%%s (原声)] = %q, want %%s (Original)", got)
	}
	defer setUILang("")
	setUILang("en")
	if got := tl("音轨"); got != "Audio" {
		t.Fatalf("tl(音轨) = %q, want Audio", got)
	}
	if got := tl(ytAudioTrackLabel(yt.AudioTrack{ID: "en.4", Name: "English", IsOriginal: true})); got != "English (Original)" {
		t.Fatalf("tl(English (原声)) = %q, want English (Original)", got)
	}
}
