package core

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"

	"douyin/internal/bili"
)

type fakeBiliLiveSvc struct {
	bili.CollectionService
	pb bili.LivePlayback
}

func (f *fakeBiliLiveSvc) MediaClient() *http.Client { return http.DefaultClient }
func (f *fakeBiliLiveSvc) DanmakuSegment(context.Context, int64, int) ([]bili.Danmaku, error) {
	return nil, nil
}
func (f *fakeBiliLiveSvc) LivePlayURL(_ context.Context, _ int64, _ int) (bili.LivePlayback, error) {
	return f.pb, nil
}

type biliLiveTestServer struct {
	*httptest.Server

	mu         sync.Mutex
	failStatus map[string]int
	onProbe    func(path string)
	probed     []string
	lastOKPath string
}

func newBiliLiveTestServer(t *testing.T, failStatus map[string]int, onProbe func(path string)) *biliLiveTestServer {
	t.Helper()
	ts := &biliLiveTestServer{
		failStatus: failStatus,
		onProbe:    onProbe,
	}
	ts.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path := r.URL.Path
		if strings.HasSuffix(path, ".m3u8") {
			ts.mu.Lock()
			ts.probed = append(ts.probed, path)
			status := ts.failStatus[path]
			cb := ts.onProbe
			ts.mu.Unlock()

			if cb != nil {
				cb(path)
			}
			if status != 0 {
				w.WriteHeader(status)
				return
			}
			ts.mu.Lock()
			ts.lastOKPath = path
			ts.mu.Unlock()
		}
		name := strings.TrimSuffix(strings.TrimPrefix(path, "/"), ".m3u8")
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		_, _ = fmt.Fprintf(w, "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nseg-%s.ts\n", name)
	}))
	t.Cleanup(ts.Close)
	return ts
}

func (ts *biliLiveTestServer) reset() {
	ts.mu.Lock()
	ts.probed = nil
	ts.lastOKPath = ""
	ts.mu.Unlock()
}

func (ts *biliLiveTestServer) probedPaths() []string {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	return slices.Clone(ts.probed)
}

func (ts *biliLiveTestServer) probedOrder() []string {
	return slices.Compact(ts.probedPaths())
}

func (ts *biliLiveTestServer) okPath() string {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	return ts.lastOKPath
}

func newTestBiliLiveMode(urls []string) (*env, *biliMode) {
	e := &env{apiBase: "http://127.0.0.1:1"}
	bm := &biliMode{
		e: e,
		svc: &fakeBiliLiveSvc{
			pb: bili.LivePlayback{
				RoomID:     2233,
				LiveStatus: 1,
				Title:      "测试直播间",
				UName:      "主播",
				URLs:       urls,
			},
		},
	}
	return e, bm
}

func assertActiveRoute(t *testing.T, routes []RouteRef, wantIdx int) {
	t.Helper()
	for i, rt := range routes {
		if want := i == wantIdx; rt.Active != want {
			t.Fatalf("routes[%d].Active = %v, want %v (routes=%+v)", i, rt.Active, want, routes)
		}
	}
}

func assertPlaylistSegment(t *testing.T, playlist, upstreamSegURL string) {
	t.Helper()
	encoded := base64.RawURLEncoding.EncodeToString([]byte(upstreamSegURL))
	if !strings.Contains(playlist, "#EXTM3U") || !strings.Contains(playlist, encoded) {
		t.Fatalf("playlist = %q, want encoded segment %q (%s)", playlist, encoded, upstreamSegURL)
	}
}

func TestBiliPlayLiveExposesFallbackRoutesAndSelectsRequestedLine(t *testing.T) {
	srv := newBiliLiveTestServer(t, nil, nil)
	e, bm := newTestBiliLiveMode([]string{
		srv.URL + "/line1.m3u8",
		srv.URL + "/line2.m3u8",
		srv.URL + "/line3.m3u8",
	})

	// Default request selects line 0 and exposes all fallback lines.
	scope0 := newScope(e)
	t.Cleanup(scope0.release)
	s0, err := bm.playLive(t.Context(), scope0, 2233, PlayRequest{Source: ModeBili, ID: "live:2233"})
	if err != nil {
		t.Fatalf("playLive default: %v", err)
	}
	if len(s0.Routes) != 3 {
		t.Fatalf("routes len = %d, want 3 (%+v)", len(s0.Routes), s0.Routes)
	}
	if s0.Routes[0].ID != biliRouteParts || s0.Routes[1].ID != "live-1" || s0.Routes[2].ID != "live-2" {
		t.Fatalf("unexpected default route IDs: %+v", s0.Routes)
	}
	assertActiveRoute(t, s0.Routes, 0)
	assertPlaylistSegment(t, httpGet(t, s0.StreamURL), srv.URL+"/seg-line1.ts")
	if p := srv.okPath(); p != "/line1.m3u8" {
		t.Fatalf("default upstream path = %q, want /line1.m3u8", p)
	}

	// Explicit fallback route selects line 2.
	scope2 := newScope(e)
	t.Cleanup(scope2.release)
	s2, err := bm.playLive(t.Context(), scope2, 2233, PlayRequest{Source: ModeBili, ID: "live:2233", RouteID: "live-2"})
	if err != nil {
		t.Fatalf("playLive live-2: %v", err)
	}
	assertActiveRoute(t, s2.Routes, 2)
	assertPlaylistSegment(t, httpGet(t, s2.StreamURL), srv.URL+"/seg-line3.ts")
	if p := srv.okPath(); p != "/line3.m3u8" {
		t.Fatalf("live-2 upstream path = %q, want /line3.m3u8", p)
	}

	// Single-URL room keeps legacy single route name.
	bm.svc = &fakeBiliLiveSvc{
		pb: bili.LivePlayback{
			RoomID:     2233,
			LiveStatus: 1,
			URLs:       []string{srv.URL + "/only.m3u8"},
		},
	}
	scope1 := newScope(e)
	t.Cleanup(scope1.release)
	s1, err := bm.playLive(t.Context(), scope1, 2233, PlayRequest{Source: ModeBili, ID: "live:2233"})
	if err != nil {
		t.Fatalf("playLive single: %v", err)
	}
	if len(s1.Routes) != 1 || s1.Routes[0].ID != biliRouteParts || s1.Routes[0].Name != "直播" || !s1.Routes[0].Active {
		t.Fatalf("single-url routes = %+v", s1.Routes)
	}
	assertPlaylistSegment(t, httpGet(t, s1.StreamURL), srv.URL+"/seg-only.ts")
}

func TestBiliPlayLivePreflightFallback(t *testing.T) {
	cases := []struct {
		name       string
		routeID    string
		failPaths  map[string]int
		wantActive int
		wantPath   string
		wantSeg    string
		wantOrder  []string
	}{
		{
			name:       "empty_route_falls_back_from_502_to_line2",
			routeID:    "",
			failPaths:  map[string]int{"/line1.m3u8": http.StatusBadGateway},
			wantActive: 1,
			wantPath:   "/line2.m3u8",
			wantSeg:    "/seg-line2.ts",
			wantOrder:  []string{"/line1.m3u8", "/line2.m3u8"},
		},
		{
			name:       "detail_route0_falls_back_from_502_to_line2",
			routeID:    biliRouteParts,
			failPaths:  map[string]int{"/line1.m3u8": http.StatusBadGateway},
			wantActive: 1,
			wantPath:   "/line2.m3u8",
			wantSeg:    "/seg-line2.ts",
			wantOrder:  []string{"/line1.m3u8", "/line2.m3u8"},
		},
		{
			name:       "explicit_live1_falls_through_from_502_to_line3",
			routeID:    "live-1",
			failPaths:  map[string]int{"/line2.m3u8": http.StatusBadGateway},
			wantActive: 2,
			wantPath:   "/line3.m3u8",
			wantSeg:    "/seg-line3.ts",
			wantOrder:  []string{"/line2.m3u8", "/line3.m3u8"},
		},
		{
			name:       "explicit_live2_wraps_around_to_line1",
			routeID:    "live-2",
			failPaths:  map[string]int{"/line3.m3u8": http.StatusBadGateway},
			wantActive: 0,
			wantPath:   "/line1.m3u8",
			wantSeg:    "/seg-line1.ts",
			wantOrder:  []string{"/line3.m3u8", "/line1.m3u8"},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			srv := newBiliLiveTestServer(t, tc.failPaths, nil)
			e, bm := newTestBiliLiveMode([]string{
				srv.URL + "/line1.m3u8",
				srv.URL + "/line2.m3u8",
				srv.URL + "/line3.m3u8",
			})
			scope := newScope(e)
			t.Cleanup(scope.release)

			s, err := bm.playLive(t.Context(), scope, 2233, PlayRequest{
				Source:  ModeBili,
				ID:      "live:2233",
				RouteID: tc.routeID,
			})
			if err != nil {
				t.Fatalf("playLive(%q): %v", tc.routeID, err)
			}
			assertActiveRoute(t, s.Routes, tc.wantActive)
			if got := srv.probedOrder(); !slices.Equal(got, tc.wantOrder) {
				t.Fatalf("probed order = %v, want %v", got, tc.wantOrder)
			}
			if p := srv.okPath(); p != tc.wantPath {
				t.Fatalf("upstream path = %q, want %q", p, tc.wantPath)
			}
			assertPlaylistSegment(t, httpGet(t, s.StreamURL), srv.URL+tc.wantSeg)
		})
	}

	t.Run("all_lines_502_returns_error", func(t *testing.T) {
		srv := newBiliLiveTestServer(t, map[string]int{
			"/line1.m3u8": http.StatusBadGateway,
			"/line2.m3u8": http.StatusBadGateway,
			"/line3.m3u8": http.StatusBadGateway,
		}, nil)
		e, bm := newTestBiliLiveMode([]string{
			srv.URL + "/line1.m3u8",
			srv.URL + "/line2.m3u8",
			srv.URL + "/line3.m3u8",
		})
		scope := newScope(e)
		t.Cleanup(scope.release)

		if _, err := bm.playLive(t.Context(), scope, 2233, PlayRequest{Source: ModeBili, ID: "live:2233"}); err == nil {
			t.Fatal("expected error when all lines fail")
		}
		wantOrder := []string{"/line1.m3u8", "/line2.m3u8", "/line3.m3u8"}
		if got := srv.probedOrder(); !slices.Equal(got, wantOrder) {
			t.Fatalf("probed order = %v, want %v", got, wantOrder)
		}
	})
}

func TestBiliPlayLiveRouteIDParsing(t *testing.T) {
	srv := newBiliLiveTestServer(t, nil, nil)
	e, bm := newTestBiliLiveMode([]string{
		srv.URL + "/line1.m3u8",
		srv.URL + "/line2.m3u8",
		srv.URL + "/line3.m3u8",
	})

	cases := []struct {
		name       string
		routeID    string
		wantActive int
		wantPath   string
		wantSeg    string
	}{
		{name: "negative", routeID: "live--1", wantActive: 0, wantPath: "/line1.m3u8", wantSeg: "/seg-line1.ts"},
		{name: "non_numeric", routeID: "live-abc", wantActive: 0, wantPath: "/line1.m3u8", wantSeg: "/seg-line1.ts"},
		{name: "out_of_range", routeID: "live-99", wantActive: 0, wantPath: "/line1.m3u8", wantSeg: "/seg-line1.ts"},
		{name: "live_zero", routeID: "live-0", wantActive: 0, wantPath: "/line1.m3u8", wantSeg: "/seg-line1.ts"},
		{name: "whitespace_only", routeID: "   ", wantActive: 0, wantPath: "/line1.m3u8", wantSeg: "/seg-line1.ts"},
		{name: "trimmed_live1", routeID: " live-1 ", wantActive: 1, wantPath: "/line2.m3u8", wantSeg: "/seg-line2.ts"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			srv.reset()
			scope := newScope(e)
			t.Cleanup(scope.release)

			s, err := bm.playLive(t.Context(), scope, 2233, PlayRequest{
				Source:  ModeBili,
				ID:      "live:2233",
				RouteID: tc.routeID,
			})
			if err != nil {
				t.Fatalf("playLive(%q): %v", tc.routeID, err)
			}
			assertActiveRoute(t, s.Routes, tc.wantActive)
			if p := srv.okPath(); p != tc.wantPath {
				t.Fatalf("upstream path = %q, want %q", p, tc.wantPath)
			}
			assertPlaylistSegment(t, httpGet(t, s.StreamURL), srv.URL+tc.wantSeg)
		})
	}

	// Out-of-range, whitespace-only, and live-0 routes still fall back when line 0 fails.
	for _, tc := range []struct {
		name    string
		routeID string
	}{
		{name: "fallback_live99", routeID: "live-99"},
		{name: "fallback_whitespace", routeID: "   "},
		{name: "fallback_live0", routeID: "live-0"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			failSrv := newBiliLiveTestServer(t, map[string]int{"/line1.m3u8": http.StatusBadGateway}, nil)
			fe, fbm := newTestBiliLiveMode([]string{
				failSrv.URL + "/line1.m3u8",
				failSrv.URL + "/line2.m3u8",
				failSrv.URL + "/line3.m3u8",
			})
			scope := newScope(fe)
			t.Cleanup(scope.release)

			s, err := fbm.playLive(t.Context(), scope, 2233, PlayRequest{
				Source:  ModeBili,
				ID:      "live:2233",
				RouteID: tc.routeID,
			})
			if err != nil {
				t.Fatalf("playLive(%q): %v", tc.routeID, err)
			}
			assertActiveRoute(t, s.Routes, 1)
			if p := failSrv.okPath(); p != "/line2.m3u8" {
				t.Fatalf("upstream path = %q, want /line2.m3u8", p)
			}
			assertPlaylistSegment(t, httpGet(t, s.StreamURL), failSrv.URL+"/seg-line2.ts")
		})
	}
}

func TestBiliPlayLiveCanceledContextStopsFallback(t *testing.T) {
	t.Run("canceled_during_first_probe", func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		t.Cleanup(cancel)

		srv := newBiliLiveTestServer(t, map[string]int{
			"/line1.m3u8": http.StatusBadGateway,
		}, func(path string) {
			if path == "/line1.m3u8" {
				cancel()
			}
		})
		e, bm := newTestBiliLiveMode([]string{
			srv.URL + "/line1.m3u8",
			srv.URL + "/line2.m3u8",
			srv.URL + "/line3.m3u8",
		})
		scope := newScope(e)
		t.Cleanup(scope.release)

		_, err := bm.playLive(ctx, scope, 2233, PlayRequest{Source: ModeBili, ID: "live:2233"})
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("err = %v, want context.Canceled", err)
		}
		if got := srv.probedPaths(); !slices.Equal(got, []string{"/line1.m3u8"}) {
			t.Fatalf("probed = %v, want only [/line1.m3u8]", got)
		}
	})

	t.Run("already_canceled_before_probe", func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		cancel()

		srv := newBiliLiveTestServer(t, nil, nil)
		e, bm := newTestBiliLiveMode([]string{
			srv.URL + "/line1.m3u8",
			srv.URL + "/line2.m3u8",
		})
		scope := newScope(e)
		t.Cleanup(scope.release)

		_, err := bm.playLive(ctx, scope, 2233, PlayRequest{Source: ModeBili, ID: "live:2233"})
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("err = %v, want context.Canceled", err)
		}
		if got := srv.probedPaths(); len(got) != 0 {
			t.Fatalf("probed = %v, want no probes", got)
		}
	})
}

func TestBiliPlayLivePreservesBackupCDNRoutes(t *testing.T) {
	srv := newBiliLiveTestServer(t, nil, nil)
	// Simulate 6 format×codec combos on CDN0 + 2 on CDN1.
	urls := make([]string, 8)
	for i := range 6 {
		urls[i] = fmt.Sprintf("%s/cdn0-%d.m3u8", srv.URL, i)
	}
	urls[6] = srv.URL + "/cdn1-0.m3u8"
	urls[7] = srv.URL + "/cdn1-1.m3u8"
	e, bm := newTestBiliLiveMode(urls)

	// Selecting live-6 and live-7 reaches backup CDN1 lines.
	for _, tc := range []struct {
		routeID  string
		wantIdx  int
		wantPath string
		wantSeg  string
	}{
		{routeID: "live-6", wantIdx: 6, wantPath: "/cdn1-0.m3u8", wantSeg: "/seg-cdn1-0.ts"},
		{routeID: "live-7", wantIdx: 7, wantPath: "/cdn1-1.m3u8", wantSeg: "/seg-cdn1-1.ts"},
	} {
		scope := newScope(e)
		t.Cleanup(scope.release)
		s, err := bm.playLive(t.Context(), scope, 2233, PlayRequest{
			Source:  ModeBili,
			ID:      "live:2233",
			RouteID: tc.routeID,
		})
		if err != nil {
			t.Fatalf("playLive(%q): %v", tc.routeID, err)
		}
		if len(s.Routes) != 8 {
			t.Fatalf("routes len = %d, want 8", len(s.Routes))
		}
		if s.Routes[6].ID != "live-6" || s.Routes[6].Name != "线路 7" || s.Routes[7].ID != "live-7" || s.Routes[7].Name != "线路 8" {
			t.Fatalf("unexpected backup CDN routes: %+v", s.Routes[6:])
		}
		assertActiveRoute(t, s.Routes, tc.wantIdx)
		if p := srv.okPath(); p != tc.wantPath {
			t.Fatalf("%s upstream path = %q, want %q", tc.routeID, p, tc.wantPath)
		}
		assertPlaylistSegment(t, httpGet(t, s.StreamURL), srv.URL+tc.wantSeg)
	}

	// If all 6 CDN0 lines fail with 502, default playback falls through to CDN1 (live-6).
	failCDN0 := make(map[string]int, 6)
	for i := range 6 {
		failCDN0[fmt.Sprintf("/cdn0-%d.m3u8", i)] = http.StatusBadGateway
	}
	failSrv := newBiliLiveTestServer(t, failCDN0, nil)
	failURLs := make([]string, 8)
	for i := range 6 {
		failURLs[i] = fmt.Sprintf("%s/cdn0-%d.m3u8", failSrv.URL, i)
	}
	failURLs[6] = failSrv.URL + "/cdn1-0.m3u8"
	failURLs[7] = failSrv.URL + "/cdn1-1.m3u8"
	fe, fbm := newTestBiliLiveMode(failURLs)

	scope := newScope(fe)
	t.Cleanup(scope.release)
	s, err := fbm.playLive(t.Context(), scope, 2233, PlayRequest{Source: ModeBili, ID: "live:2233"})
	if err != nil {
		t.Fatalf("playLive CDN0 failover: %v", err)
	}
	assertActiveRoute(t, s.Routes, 6)
	if p := failSrv.okPath(); p != "/cdn1-0.m3u8" {
		t.Fatalf("CDN0 failover path = %q, want /cdn1-0.m3u8", p)
	}
	assertPlaylistSegment(t, httpGet(t, s.StreamURL), failSrv.URL+"/seg-cdn1-0.ts")

	// More than 12 URLs are capped at 12 routes.
	manyURLs := make([]string, 14)
	for i := range manyURLs {
		manyURLs[i] = fmt.Sprintf("%s/line-%d.m3u8", srv.URL, i)
	}
	me, mbm := newTestBiliLiveMode(manyURLs)
	mScope := newScope(me)
	t.Cleanup(mScope.release)
	ms, err := mbm.playLive(t.Context(), mScope, 2233, PlayRequest{Source: ModeBili, ID: "live:2233", RouteID: "live-12"})
	if err != nil {
		t.Fatalf("playLive >12 URLs: %v", err)
	}
	if len(ms.Routes) != 12 {
		t.Fatalf("routes len = %d, want 12", len(ms.Routes))
	}
	assertActiveRoute(t, ms.Routes, 0)
	if p := srv.okPath(); p != "/line-0.m3u8" {
		t.Fatalf("out-of-cap route path = %q, want /line-0.m3u8", p)
	}
}
