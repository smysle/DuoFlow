package tvbox

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
)

func TestStoreSubscriptionUserAgentPersistence(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	dir := t.TempDir()
	s := NewStore(dir)

	sub, st, err := s.AddSubscriptionWithUA("家里直播", "https://iptv.example/live.m3u", "  AptvPlayer/1.4.10  ")
	if err != nil {
		t.Fatalf("AddSubscriptionWithUA: %v", err)
	}
	if sub.UserAgent != "AptvPlayer/1.4.10" || len(st.Subscriptions) != 1 {
		t.Fatalf("sub=%+v st=%+v", sub, st)
	}

	// Plain AddSubscription preserves existing UserAgent.
	again, _, err := s.AddSubscription("家里直播2", "https://iptv.example/live.m3u")
	if err != nil {
		t.Fatalf("AddSubscription: %v", err)
	}
	if again.ID != sub.ID || again.UserAgent != "AptvPlayer/1.4.10" {
		t.Fatalf("plain AddSubscription lost UA: %+v", again)
	}

	// Reload from disk.
	reloaded := NewStore(dir).LoadState()
	if len(reloaded.Subscriptions) != 1 || reloaded.Subscriptions[0].UserAgent != "AptvPlayer/1.4.10" {
		t.Fatalf("reloaded state = %+v", reloaded)
	}

	// SetSubscriptionUserAgent updates and clears.
	updated, _, err := s.SetSubscriptionUserAgent(sub.ID, "CustomPlayer/2.0")
	if err != nil || updated.UserAgent != "CustomPlayer/2.0" {
		t.Fatalf("SetSubscriptionUserAgent update: sub=%+v err=%v", updated, err)
	}
	cleared, _, err := s.SetSubscriptionUserAgent(sub.ID, "   ")
	if err != nil || cleared.UserAgent != "" {
		t.Fatalf("SetSubscriptionUserAgent clear: sub=%+v err=%v", cleared, err)
	}
	if got := NewStore(dir).LoadState().Subscriptions[0].UserAgent; got != "" {
		t.Fatalf("cleared UA persisted as %q", got)
	}
}

func TestLoadSubscriptionAndLivesUserAgentPrecedence(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	var mu sync.Mutex
	seenUA := map[string]string{}

	mux := http.NewServeMux()
	var base string
	mux.HandleFunc("/sub.json", func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seenUA["/sub.json"] = r.Header.Get("User-Agent")
		mu.Unlock()
		if r.Header.Get("User-Agent") != "SubCustomUA/1.0" {
			http.Error(w, "forbidden ua", http.StatusForbidden)
			return
		}
		fmt.Fprintf(w, `{
			"lives": [
				{"name": "继承订阅UA", "url": %q},
				{"name": "json ua覆盖", "url": %q, "ua": "LiveUA/2.0"},
				{"name": "json userAgent覆盖", "url": %q, "userAgent": "LiveUserAgent/2.1"},
				{"name": "json headers覆盖", "url": %q, "headers": {"User-Agent": "LiveHeadersUA/2.2", "Referer": "https://ref.example/"}}
			]
		}`, base+"/live-inherit.m3u", base+"/live-ua.m3u", base+"/live-useragent.m3u", base+"/live-headers.m3u")
	})
	mux.HandleFunc("/live-inherit.m3u", func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seenUA["/live-inherit.m3u"] = r.Header.Get("User-Agent")
		mu.Unlock()
		if r.Header.Get("User-Agent") != "SubCustomUA/1.0" {
			http.Error(w, "forbidden live ua", http.StatusForbidden)
			return
		}
		fmt.Fprintf(w, "#EXTM3U\n#EXTINF:-1 group-title=\"央视\",CCTV-1\n%s/stream/cctv1.m3u8\n", base)
	})
	mux.HandleFunc("/standalone.m3u", func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seenUA["/standalone.m3u"] = r.Header.Get("User-Agent")
		mu.Unlock()
		if r.Header.Get("User-Agent") != "StandaloneSubUA/9.0" {
			http.Error(w, "forbidden standalone ua", http.StatusForbidden)
			return
		}
		fmt.Fprintf(w, "#EXTM3U\n#EXTINF:-1 group-title=\"卫视\",湖南卫视\n%s/stream/hunan.m3u8\n", base)
	})
	mux.HandleFunc("/stream/cctv1.m3u8", func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seenUA["/stream/cctv1.m3u8"] = r.Header.Get("User-Agent")
		mu.Unlock()
		if r.Header.Get("User-Agent") != "SubCustomUA/1.0" {
			http.Error(w, "forbidden stream ua", http.StatusForbidden)
			return
		}
		io.WriteString(w, "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nseg.ts\n")
	})

	srv := httptest.NewServer(mux)
	defer srv.Close()
	base = srv.URL

	c := New(Config{ProfileDir: t.TempDir()})
	ctx := context.Background()

	// 1. JSON config subscription with custom UA.
	cfg, err := c.LoadSubscription(ctx, Subscription{URL: base + "/sub.json", UserAgent: "SubCustomUA/1.0"}, "")
	if err != nil {
		t.Fatalf("LoadSubscription(sub.json): %v", err)
	}
	if len(cfg.Lives) != 4 {
		t.Fatalf("lives len = %d, want 4", len(cfg.Lives))
	}
	wantLiveUAs := []string{"SubCustomUA/1.0", "LiveUA/2.0", "LiveUserAgent/2.1", "LiveHeadersUA/2.2"}
	for i, want := range wantLiveUAs {
		if got := cfg.Lives[i].Headers["User-Agent"]; got != want {
			t.Fatalf("lives[%d] (%s) User-Agent = %q, want %q", i, cfg.Lives[i].Name, got, want)
		}
	}
	if got := cfg.Lives[3].Headers["Referer"]; got != "https://ref.example/" {
		t.Fatalf("lives[3] Referer = %q", got)
	}

	// LoadLive sends inherited custom UA to playlist and propagates to channel.
	groups, err := c.LoadLive(ctx, cfg.Lives[0])
	if err != nil {
		t.Fatalf("LoadLive: %v", err)
	}
	ch := groups[0].Channels[0]
	if ch.Headers["User-Agent"] != "SubCustomUA/1.0" {
		t.Fatalf("channel headers = %+v", ch.Headers)
	}
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, ch.URLs[0], nil)
	for k, v := range ch.Headers {
		req.Header.Set(k, v)
	}
	resp, err := c.LiveMediaClient().Do(req)
	if err != nil {
		t.Fatalf("LiveMediaClient stream fetch: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("stream status = %d", resp.StatusCode)
	}

	// 2. Standalone M3U subscription with custom UA.
	m3uCfg, err := c.LoadSubscription(ctx, Subscription{URL: base + "/standalone.m3u", UserAgent: "StandaloneSubUA/9.0"}, "")
	if err != nil {
		t.Fatalf("LoadSubscription(standalone.m3u): %v", err)
	}
	if len(m3uCfg.Lives) != 1 || len(m3uCfg.Lives[0].Channels) != 1 {
		t.Fatalf("standalone lives = %+v", m3uCfg.Lives)
	}
	if got := m3uCfg.Lives[0].Channels[0].Headers["User-Agent"]; got != "StandaloneSubUA/9.0" {
		t.Fatalf("standalone channel UA = %q, want StandaloneSubUA/9.0", got)
	}

	mu.Lock()
	defer mu.Unlock()
	if seenUA["/sub.json"] != "SubCustomUA/1.0" || seenUA["/live-inherit.m3u"] != "SubCustomUA/1.0" || seenUA["/stream/cctv1.m3u8"] != "SubCustomUA/1.0" || seenUA["/standalone.m3u"] != "StandaloneSubUA/9.0" {
		t.Fatalf("recorded upstream UAs = %+v", seenUA)
	}
}

func TestParsePlaylistDirectivesAndPipeHeaders(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	defaults := map[string]string{"User-Agent": "SourceDefaultUA/1.0"}

	m3u := strings.Join([]string{
		`#EXTM3U user-agent="PlaylistRootUA/2.0"`,
		`#EXTINF:-1 group-title="央视",CCTV-1`,
		`http://live.example/cctv1.m3u8`,
		`#EXTINF:-1 group-title="央视" user-agent="ExtInfUA/3.0",CCTV-2`,
		`http://live.example/cctv2.m3u8`,
		`#EXTINF:-1 group-title="央视" http-user-agent="ExtInfHttpUA/3.1",CCTV-3`,
		`http://live.example/cctv3.m3u8`,
		`#EXTINF:-1 group-title="央视",CCTV-4`,
		`#EXTHTTP:{"User-Agent":"ExtHttpUA/4.0","Referer":"https://exthttp.example/"}`,
		`http://live.example/cctv4.m3u8`,
		`#EXTINF:-1 group-title="央视",CCTV-5`,
		`#KODIPROP:inputstream.adaptive.stream_headers=User-Agent=KodiUA%2F5.0%20Plus+1&Referer=https%3A%2F%2Fkodi.example%2F&Cookie=sid%3D42`,
		`http://live.example/cctv5.m3u8`,
		`#EXTINF:-1 group-title="央视" user-agent="LowerPrecedenceUA/3.0",CCTV-6`,
		`#EXTVLCOPT:http-user-agent=VlcUA/3.5`,
		`http://live.example/cctv6.m3u8|User-Agent=PipeUA/6.0&Referer=https://pipe.example/&Origin=https://origin.example`,
		`#EXTINF:-1 group-title="安全",EvilFile`,
		`file:///etc/passwd|User-Agent=EvilUA/1.0`,
	}, "\n")

	chs := parsePlaylist(m3u, defaults, false)
	if len(chs) != 6 {
		t.Fatalf("parsed %d channels, want 6 (evil file:// must be dropped): %+v", len(chs), chs)
	}

	check := func(idx int, name, wantURL, wantUA, wantRef, wantOrigin, wantCookie string) {
		t.Helper()
		ch := chs[idx]
		if ch.Name != name {
			t.Fatalf("ch[%d].Name = %q, want %q", idx, ch.Name, name)
		}
		if len(ch.URLs) != 1 || ch.URLs[0] != wantURL {
			t.Fatalf("ch[%d].URLs = %v, want [%s]", idx, ch.URLs, wantURL)
		}
		if got := ch.Headers["User-Agent"]; got != wantUA {
			t.Fatalf("ch[%d] (%s) User-Agent = %q, want %q", idx, name, got, wantUA)
		}
		if wantRef != "" && ch.Headers["Referer"] != wantRef {
			t.Fatalf("ch[%d] (%s) Referer = %q, want %q", idx, name, ch.Headers["Referer"], wantRef)
		}
		if wantOrigin != "" && ch.Headers["Origin"] != wantOrigin {
			t.Fatalf("ch[%d] (%s) Origin = %q, want %q", idx, name, ch.Headers["Origin"], wantOrigin)
		}
		if wantCookie != "" && ch.Headers["Cookie"] != wantCookie {
			t.Fatalf("ch[%d] (%s) Cookie = %q, want %q", idx, name, ch.Headers["Cookie"], wantCookie)
		}
	}

	check(0, "CCTV-1", "http://live.example/cctv1.m3u8", "PlaylistRootUA/2.0", "", "", "")
	check(1, "CCTV-2", "http://live.example/cctv2.m3u8", "ExtInfUA/3.0", "", "", "")
	check(2, "CCTV-3", "http://live.example/cctv3.m3u8", "ExtInfHttpUA/3.1", "", "", "")
	check(3, "CCTV-4", "http://live.example/cctv4.m3u8", "ExtHttpUA/4.0", "https://exthttp.example/", "", "")
	check(4, "CCTV-5", "http://live.example/cctv5.m3u8", "KodiUA/5.0 Plus+1", "https://kodi.example/", "", "sid=42")
	check(5, "CCTV-6", "http://live.example/cctv6.m3u8", "PipeUA/6.0", "https://pipe.example/", "https://origin.example", "")

	// TXT playlist with defaults + pipe headers + $线路名 + file:// rejection.
	txt := strings.Join([]string{
		"央视,#genre#",
		"CCTV-1,http://txt.example/1.m3u8",
		"CCTV-2,http://txt.example/2.m3u8|User-Agent=TxtPipeUA/7.0&Referer=https://txt.example/$高清",
		"BadLocal,file:///etc/passwd|User-Agent=Bad/1.0",
	}, "\n")
	txtChs := parsePlaylist(txt, defaults, false)
	if len(txtChs) != 2 {
		t.Fatalf("txt channels = %+v, want 2", txtChs)
	}
	if txtChs[0].Headers["User-Agent"] != "SourceDefaultUA/1.0" {
		t.Fatalf("txt[0] headers = %+v", txtChs[0].Headers)
	}
	if txtChs[1].URLs[0] != "http://txt.example/2.m3u8" ||
		txtChs[1].Headers["User-Agent"] != "TxtPipeUA/7.0" ||
		txtChs[1].Headers["Referer"] != "https://txt.example/" {
		t.Fatalf("txt[1] = %+v", txtChs[1])
	}
}
