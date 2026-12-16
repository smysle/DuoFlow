package core

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"douyin/internal/media"
)

func TestTrimKeepingForegroundSession(t *testing.T) {
	root := t.TempDir()
	c, err := Start(filepath.Join(root, "data"), filepath.Join(root, "cache"), Config{DeviceID: "ios-trim-test"})
	if err != nil {
		t.Fatal(err)
	}
	defer c.Stop()
	active, warm := newScope(c.env), newScope(c.env)
	c.addSession(active, false)
	c.addSession(warm, false)
	c.TrimKeeping(1, active.id)
	if c.sessionScope(active.id) != active || c.sessionScope(warm.id) != nil || !warm.released || active.released {
		t.Fatal("预热会话较新时仍须保留前台会话")
	}
	next := newScope(c.env)
	c.addSession(next, false)
	c.TrimKeeping(1, "已失效的会话")
	if c.sessionScope(next.id) != next || !active.released {
		t.Fatal("指定会话不存在时应回退至最新会话")
	}
}

func TestCoreSuspendResumeAndTrim(t *testing.T) {
	root := t.TempDir()
	c, err := Start(filepath.Join(root, "data"), filepath.Join(root, "cache"), Config{
		DeviceID:        "ios-duo-test",
		DeviceName:      "iPhone Duo",
		AppVersion:      "0.3.2-ios",
		EnableRemoteWeb: false,
		SupportsAV1:     true,
	})
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer c.Stop()

	orig := c.Info()
	checkHealth := func(info Info) {
		t.Helper()
		req, err := http.NewRequest(http.MethodGet, info.APIBaseURL+"/api/v1/health", nil)
		if err != nil {
			t.Fatalf("new request: %v", err)
		}
		req.Header.Set("Authorization", "Bearer "+info.Token)
		resp, err := (&http.Client{}).Do(req)
		if err != nil {
			t.Fatalf("GET /health: %v", err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("GET /health = %d, want 200", resp.StatusCode)
		}
	}

	checkHealth(orig)

	// Idempotent Suspend + Resume preserves ports when unoccupied.
	c.Suspend()
	c.Suspend()
	resumed, err := c.Resume()
	if err != nil {
		t.Fatalf("Resume: %v", err)
	}
	if resumed.APIBaseURL != orig.APIBaseURL {
		t.Fatalf("APIBaseURL changed unexpectedly: %s -> %s", orig.APIBaseURL, resumed.APIBaseURL)
	}
	if resumed.PortsChanged {
		t.Fatalf("expected PortsChanged=false on unobstructed rebind, got %+v", resumed)
	}
	checkHealth(resumed)

	// Port conflict on API port while suspended triggers clean fallback + PortsChanged=true.
	c.Suspend()
	u, err := url.Parse(orig.APIBaseURL)
	if err != nil {
		t.Fatalf("parse apiBaseUrl: %v", err)
	}
	blocker, err := net.Listen("tcp", u.Host)
	if err != nil {
		t.Fatalf("occupy %s: %v", u.Host, err)
	}
	defer blocker.Close()

	fallback, err := c.Resume()
	if err != nil {
		t.Fatalf("fallback Resume: %v", err)
	}
	if !fallback.PortsChanged {
		t.Fatalf("expected PortsChanged=true when previous port occupied, got %+v", fallback)
	}
	if fallback.APIBaseURL == orig.APIBaseURL {
		t.Fatalf("expected fresh APIBaseURL on port conflict, still %s", fallback.APIBaseURL)
	}
	checkHealth(fallback)

	// Trim must evict older inactive playback sessions (keeping newest 1)
	// and succeed cleanly without breaking subsequent requests.
	old1 := &PlayScope{id: "old-1"}
	old2 := &PlayScope{id: "old-2"}
	newest := &PlayScope{id: "newest"}
	c.mu.Lock()
	c.sessions = []*PlayScope{old1, old2, newest}
	c.mu.Unlock()
	c.Trim(1)
	c.mu.Lock()
	remaining := len(c.sessions)
	newestID := ""
	if remaining == 1 {
		newestID = c.sessions[0].id
	}
	c.mu.Unlock()
	if remaining != 1 || newestID != "newest" {
		t.Fatalf("after Trim expected 1 session (newest), got count=%d id=%q", remaining, newestID)
	}
	if !old1.released || !old2.released || newest.released {
		t.Fatalf("unexpected release state after Trim: old1=%v old2=%v newest=%v", old1.released, old2.released, newest.released)
	}
	checkHealth(c.Info())
}

func TestParseBiliSessionJSONCookies(t *testing.T) {
	raw := []byte(`[{"name":"SESSDATA","value":"abc123","domain":".bilibili.com"},{"name":"SESSDATA","value":"","domain":"www.bilibili.com"},{"name":"bili_jct","value":"csrf456","domain":".bilibili.com"},{"name":"bili_jct","value":"   ","domain":"www.bilibili.com"},{"name":"DedeUserID","value":"42","domain":".bilibili.com"}]`)
	sess, err := parseBiliSession(raw)
	if err != nil {
		t.Fatalf("parseBiliSession JSON array: %v", err)
	}
	if sess.SESSDATA != "abc123" || sess.BiliJCT != "csrf456" || sess.DedeUserID != "42" {
		t.Fatalf("unexpected parsed bili session: %+v", sess)
	}

	cases := []struct {
		name string
		raw  string
	}{
		{
			name: "json string with Cookie header prefix",
			raw:  `"Cookie: SESSDATA=abc123; bili_jct=csrf456; DedeUserID=42"`,
		},
		{
			name: "json string with lowercase cookie prefix",
			raw:  `"cookie: SESSDATA=abc123; bili_jct=csrf456; DedeUserID=42"`,
		},
		{
			name: "raw Cookie header string",
			raw:  `Cookie: SESSDATA=abc123; bili_jct=csrf456; DedeUserID=42`,
		},
		{
			name: "json object wrapping cookies array",
			raw:  `{"cookies":[{"name":"SESSDATA","value":"abc123"},{"name":"bili_jct","value":"csrf456"},{"name":"DedeUserID","value":"42"}]}`,
		},
		{
			name: "json object wrapping cookies string with prefix",
			raw:  `{"cookies":"Cookie: SESSDATA=abc123; bili_jct=csrf456; DedeUserID=42"}`,
		},
		{
			name: "json object with cookie field and prefix",
			raw:  `{"cookie":"Cookie: SESSDATA=abc123; bili_jct=csrf456; DedeUserID=42"}`,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := parseBiliSession([]byte(tc.raw))
			if err != nil {
				t.Fatalf("parseBiliSession(%s): %v", tc.name, err)
			}
			if got.SESSDATA != "abc123" || got.BiliJCT != "csrf456" || got.DedeUserID != "42" {
				t.Fatalf("parseBiliSession(%s) = %+v", tc.name, got)
			}
		})
	}

	if _, err := parseBiliSession([]byte(`not json`)); err == nil {
		t.Fatal("expected error for invalid non-JSON input")
	}
}

func TestCoreResumeInvalidatesLiveSessionsPreservesVOD(t *testing.T) {
	avcFLV, err := os.ReadFile(filepath.Join("..", "..", "testdata", "flv", "avc_aac.flv"))
	if err != nil {
		t.Fatal(err)
	}
	stopFLV := make(chan struct{})
	liveSrv := httptest.NewServer(pacedLiveFLVHandler(avcFLV, stopFLV, nil))
	t.Cleanup(liveSrv.Close)
	t.Cleanup(func() { close(stopFLV) })

	vodSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write([]byte("vod-body-ok"))
	}))
	t.Cleanup(vodSrv.Close)

	root := t.TempDir()
	c, err := Start(filepath.Join(root, "data"), filepath.Join(root, "cache"), Config{
		DeviceID:        "ios-live-resume-test",
		DeviceName:      "iPhone Live Test",
		AppVersion:      "0.3.2-ios",
		EnableRemoteWeb: false,
	})
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer c.Stop()

	vodScope := newScope(c.env)
	vodURL, err := vodScope.Stream(context.Background(), vodSrv.URL+"/movie.mp4", media.StreamOptions{}, true)
	if err != nil {
		t.Fatalf("VOD Stream: %v", err)
	}
	c.addSession(vodScope, false)

	liveScope := newScope(c.env)
	liveURL, err := liveScope.Stream(context.Background(), liveSrv.URL+"/room.flv", media.StreamOptions{}, false)
	if err != nil {
		t.Fatalf("Live Stream: %v", err)
	}
	c.addSession(liveScope, false)

	if !liveScope.isLive() || vodScope.isLive() {
		t.Fatalf("expected liveScope.isLive()=true vodScope.isLive()=false, got live=%v vod=%v", liveScope.isLive(), vodScope.isLive())
	}

	c.Suspend()
	resumed, err := c.Resume()
	if err != nil {
		t.Fatalf("Resume: %v", err)
	}
	if !resumed.SessionsInvalidated {
		t.Fatalf("expected SessionsInvalidated=true after suspending live FLV session, got %+v", resumed)
	}
	if !liveScope.released {
		t.Fatal("expected liveScope to be released on Resume")
	}
	if resumed.PortsChanged {
		t.Fatalf("expected unobstructed Resume to preserve ports, got %+v", resumed)
	}
	if vodScope.released {
		t.Fatal("expected VOD session to remain alive when ports did not change")
	}

	// Dead live URL must 404 while VOD URL stays playable.
	resp, err := http.Get(liveURL)
	if err != nil {
		t.Fatalf("GET dead liveURL: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("GET dead liveURL = %d, want 404", resp.StatusCode)
	}
	if body := string(mustGet200(t, vodURL)); body != "vod-body-ok" {
		t.Fatalf("VOD after resume = %q, want vod-body-ok", body)
	}

	// A second Resume when not suspended must report SessionsInvalidated=false.
	again, err := c.Resume()
	if err != nil {
		t.Fatalf("second Resume: %v", err)
	}
	if again.SessionsInvalidated || again.PortsChanged {
		t.Fatalf("idempotent Resume = %+v, want PortsChanged=false SessionsInvalidated=false", again)
	}
}

func TestCoreResumeReleasesInvalidatedNonLiveVODScope(t *testing.T) {
	avcFLV, err := os.ReadFile(filepath.Join("..", "..", "testdata", "flv", "avc_aac.flv"))
	if err != nil {
		t.Fatal(err)
	}
	stopFLV := make(chan struct{})
	flvSrv := httptest.NewServer(pacedLiveFLVHandler(avcFLV, stopFLV, nil))
	t.Cleanup(flvSrv.Close)
	t.Cleanup(func() { close(stopFLV) })

	vodSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write([]byte("vod-body-ok"))
	}))
	t.Cleanup(vodSrv.Close)

	root := t.TempDir()
	c, err := Start(filepath.Join(root, "data"), filepath.Join(root, "cache"), Config{
		DeviceID:        "ios-vod-flv-resume-test",
		DeviceName:      "iPhone VOD FLV Test",
		AppVersion:      "0.3.2-ios",
		EnableRemoteWeb: false,
	})
	if err != nil {
		t.Fatalf("Start: %v", err)
	}
	defer c.Stop()

	healthyVOD := newScope(c.env)
	healthyURL, err := healthyVOD.Stream(context.Background(), vodSrv.URL+"/movie.mp4", media.StreamOptions{}, true)
	if err != nil {
		t.Fatalf("healthyVOD.Stream: %v", err)
	}
	c.addSession(healthyVOD, false)

	// Simulate an incomplete VOD FLV scope (vod=true, so isLive()==false, but its
	// loopback route is an FLV puller canceled and dropped by SuspendLoopback).
	flvURL, flvRelease, err := media.ExposeCoreProxy(context.Background(), flvSrv.URL+"/vod.flv", media.StreamOptions{}, false)
	if err != nil {
		t.Fatalf("ExposeCoreProxy FLV: %v", err)
	}
	incompleteVODFLV := newScope(c.env)
	incompleteVODFLV.mu.Lock()
	incompleteVODFLV.streamURLs = append(incompleteVODFLV.streamURLs, flvURL)
	incompleteVODFLV.releases = append(incompleteVODFLV.releases, flvRelease)
	incompleteVODFLV.mu.Unlock()
	_ = incompleteVODFLV.Subtitle("vtt", func(context.Context) (string, error) { return "WEBVTT\n", nil })
	c.addSession(incompleteVODFLV, false)

	if incompleteVODFLV.isLive() {
		t.Fatal("expected incompleteVODFLV.isLive() == false")
	}

	c.Suspend()
	resumed, err := c.Resume()
	if err != nil {
		t.Fatalf("Resume: %v", err)
	}
	if !resumed.SessionsInvalidated {
		t.Fatalf("expected SessionsInvalidated=true, got %+v", resumed)
	}
	if !incompleteVODFLV.released {
		t.Fatal("expected invalidated non-live VOD FLV scope to be released on Resume")
	}
	if healthyVOD.released {
		t.Fatal("expected healthy VOD scope to survive Resume")
	}
	c.mu.Lock()
	remaining := len(c.sessions)
	keptID := ""
	if remaining == 1 {
		keptID = c.sessions[0].id
	}
	c.mu.Unlock()
	if remaining != 1 || keptID != healthyVOD.id {
		t.Fatalf("c.sessions after Resume = %d (id=%q), want 1 (id=%q)", remaining, keptID, healthyVOD.id)
	}
	c.env.mu.Lock()
	subCount := len(c.env.subtitles)
	c.env.mu.Unlock()
	if subCount != 0 {
		t.Fatalf("subtitle leaked from dropped VOD FLV scope: count=%d", subCount)
	}
	if body := string(mustGet200(t, healthyURL)); body != "vod-body-ok" {
		t.Fatalf("healthy VOD after resume = %q, want vod-body-ok", body)
	}
}

func TestHistoryMetadataAndCommentAvatarNormalization(t *testing.T) {
	c := startCore(t, Config{})

	// Progress report with horizontal Douyin card and multi-episode Hongguo card.
	for _, rep := range []ProgressReport{
		{
			Source:      ModeDouyin,
			ID:          "dy-landscape-1",
			DurationSec: 120,
			PositionSec: 45,
			Card: MediaCard{
				Source:     ModeDouyin,
				ID:         "dy-landscape-1",
				Title:      "横屏抖音",
				Cover:      "//p3.douyinpic.example/cover.jpg",
				Aspect:     Aspect16x9,
				IsVertical: false,
			},
		},
		{
			Source:       ModeHongguo,
			ID:           "hg-series-1",
			EpisodeIndex: 4,
			DurationSec:  90,
			PositionSec:  30,
			Card: MediaCard{
				Source:        ModeHongguo,
				ID:            "hg-series-1",
				Title:         "测试短剧",
				Cover:         "//p3.hongguo.example/cover.heic",
				Aspect:        Aspect3x4,
				IsVertical:    true,
				TotalEpisodes: 80,
			},
		},
	} {
		if st := call(t, c, "POST", "/api/v1/play/progress", rep, nil); st != http.StatusOK {
			t.Fatalf("progress %s: HTTP %d", rep.ID, st)
		}
	}

	var hist struct {
		Items []MediaCard `json:"items"`
	}
	if st := call(t, c, "GET", "/api/v1/hub/history", nil, &hist); st != http.StatusOK || len(hist.Items) != 2 {
		t.Fatalf("history: st=%d items=%+v", st, hist.Items)
	}
	byID := map[string]MediaCard{}
	for _, it := range hist.Items {
		byID[it.ID] = it
	}
	dyCard := byID["dy-landscape-1"]
	if dyCard.IsVertical || dyCard.Aspect != Aspect16x9 {
		t.Fatalf("landscape Douyin history card = %+v, want IsVertical=false Aspect=16:9", dyCard)
	}
	if !strings.Contains(dyCard.Cover, url.QueryEscape("https://p3.douyinpic.example/cover.jpg")) {
		t.Fatalf("expected protocol-relative cover normalized to https in ImageURL, got %q", dyCard.Cover)
	}
	hgCard := byID["hg-series-1"]
	if !hgCard.IsVertical || hgCard.TotalEpisodes != 80 || hgCard.Episode != 5 {
		t.Fatalf("Hongguo history card = %+v, want IsVertical=true TotalEpisodes=80 Episode=5", hgCard)
	}

	// Verify pluginStreamType always derives remuxed HLS from final proxied URL and preserves mp4.
	if got := pluginStreamType("mp4", "http://127.0.0.1:1234/s/tok/stream.m3u8"); got != "hls" {
		t.Fatalf("pluginStreamType remuxed HLS = %q, want hls", got)
	}
	if got := pluginStreamType("mp4", "http://127.0.0.1:1234/s/tok/video.mp4"); got != "mp4" {
		t.Fatalf("pluginStreamType mp4 = %q, want mp4", got)
	}
}

func TestResolvePluginSessionStreamType(t *testing.T) {
	cases := []struct {
		name       string
		urlKind    string
		proxiedURL string
		rawURL     string
		want       string
	}{
		{
			name:       "remuxed dash to hls",
			urlKind:    "dash",
			proxiedURL: "http://127.0.0.1:1234/s/tok/stream.m3u8",
			rawURL:     "https://cdn.example/manifest.mpd",
			want:       "hls",
		},
		{
			name:       "remuxed flv to hls",
			urlKind:    "flv",
			proxiedURL: "http://127.0.0.1:1234/s/tok/stream.m3u8",
			rawURL:     "https://cdn.example/live.flv",
			want:       "hls",
		},
		{
			name:       "proxied mp4 preserves mp4",
			urlKind:    "mp4",
			proxiedURL: "http://127.0.0.1:1234/s/tok/stream.mp4",
			rawURL:     "https://cdn.example/video.mp4",
			want:       "mp4",
		},
		{
			name:       "extensionless live audio falls back to progressive",
			urlKind:    "live_audio",
			proxiedURL: "http://127.0.0.1:1234/s/tok/stream",
			rawURL:     "https://radio.example/live",
			want:       "progressive",
		},
		{
			name:       "mp3 live audio preserves mp3",
			urlKind:    "live_audio",
			proxiedURL: "http://127.0.0.1:1234/s/tok/stream.mp3",
			rawURL:     "https://radio.example/live.mp3",
			want:       "mp3",
		},
		{
			name:       "live_hls kind without extension",
			urlKind:    "live_hls",
			proxiedURL: "http://127.0.0.1:1234/s/tok/stream",
			rawURL:     "https://radio.example/stream",
			want:       "hls",
		},
		{
			name:       "dash without remux stays dash",
			urlKind:    "dash",
			proxiedURL: "http://127.0.0.1:1234/s/tok/stream.mpd",
			rawURL:     "https://cdn.example/manifest.mpd",
			want:       "dash",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := resolvePluginSessionStreamType(tc.urlKind, tc.proxiedURL, tc.rawURL); got != tc.want {
				t.Fatalf("resolvePluginSessionStreamType(%q, %q, %q) = %q, want %q",
					tc.urlKind, tc.proxiedURL, tc.rawURL, got, tc.want)
			}
		})
	}
}
