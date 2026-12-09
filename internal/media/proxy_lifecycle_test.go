package media

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync/atomic"
	"testing"

	"douyin/internal/netproxy"
)

func TestStreamProxySuspendResumePreservesRoutesAndPort(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write([]byte("hello-ios-proxy"))
	}))
	defer upstream.Close()

	p := &streamProxy{
		routes: make(map[string]*proxyRoute),
		client: upstream.Client(),
	}
	u, release, err := p.registerOptions(context.Background(), upstream.URL+"/clip.mp4", StreamOptions{passthrough: true}, true)
	if err != nil {
		t.Fatalf("registerOptions: %v", err)
	}
	defer release()

	origAddr := p.listenAddr()
	fetch := func(target string) string {
		t.Helper()
		resp, err := http.Get(target)
		if err != nil {
			t.Fatalf("GET %s: %v", target, err)
		}
		defer resp.Body.Close()
		b, err := io.ReadAll(resp.Body)
		if err != nil {
			t.Fatalf("read body: %v", err)
		}
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("status = %d, want 200", resp.StatusCode)
		}
		return string(b)
	}
	if got := fetch(u); got != "hello-ios-proxy" {
		t.Fatalf("initial fetch = %q", got)
	}

	// Suspend closes the listener; Resume should rebind the same port and keep the route working.
	p.suspend()
	if got := p.listenAddr(); got != "<stopped>" {
		t.Fatalf("after suspend listenAddr = %q, want <stopped>", got)
	}
	addr, changed, liveInvalidated, err := p.resume()
	if err != nil {
		t.Fatalf("resume: %v", err)
	}
	if addr != origAddr || changed || liveInvalidated {
		t.Fatalf("expected same-port rebind %s with liveInvalidated=false, got addr=%s changed=%v liveInvalidated=%v", origAddr, addr, changed, liveInvalidated)
	}
	if got := fetch(u); got != "hello-ios-proxy" {
		t.Fatalf("post-resume fetch = %q", got)
	}

	// If another socket occupies the previous port while suspended, resume falls back cleanly.
	p.suspend()
	blocker, err := net.Listen("tcp", origAddr)
	if err != nil {
		t.Fatalf("occupy %s: %v", origAddr, err)
	}
	defer blocker.Close()

	fallbackAddr, changed, liveInvalidated, err := p.resume()
	if err != nil {
		t.Fatalf("fallback resume: %v", err)
	}
	if !changed || liveInvalidated || fallbackAddr == origAddr || fallbackAddr == "" {
		t.Fatalf("expected fallback port change with liveInvalidated=false, got addr=%s changed=%v liveInvalidated=%v", fallbackAddr, changed, liveInvalidated)
	}
	p.suspend()
}

func TestStreamProxySuspendResumeInvalidatesLiveRoutes(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write([]byte("vod-still-alive"))
	}))
	defer upstream.Close()

	p := &streamProxy{
		routes: make(map[string]*proxyRoute),
		client: upstream.Client(),
	}
	vodURL, releaseVOD, err := p.registerOptions(context.Background(), upstream.URL+"/clip.mp4", StreamOptions{passthrough: true}, true)
	if err != nil {
		t.Fatalf("registerOptions VOD: %v", err)
	}
	defer releaseVOD()

	var flvCanceled, sabrCanceled atomic.Bool
	flvTok := "live-flv-tok"
	sabrTok := "live-sabr-tok"
	p.mu.Lock()
	p.routes[flvTok] = &proxyRoute{
		flv:    &flvPlan{live: true},
		cancel: func() { flvCanceled.Store(true) },
	}
	p.routes[sabrTok] = &proxyRoute{
		sabr:   &sabrPlan{src: SABRSource{Live: true}},
		cancel: func() { sabrCanceled.Store(true) },
	}
	p.mu.Unlock()

	origAddr := p.listenAddr()
	p.suspend()

	if !flvCanceled.Load() || !sabrCanceled.Load() {
		t.Fatalf("expected live routes canceled on suspend: flv=%v sabr=%v", flvCanceled.Load(), sabrCanceled.Load())
	}
	p.mu.RLock()
	_, flvStillPresent := p.routes[flvTok]
	_, sabrStillPresent := p.routes[sabrTok]
	p.mu.RUnlock()
	if flvStillPresent || sabrStillPresent {
		t.Fatalf("dead live routes still in p.routes after suspend: flv=%v sabr=%v", flvStillPresent, sabrStillPresent)
	}

	// Idempotent second suspend must not clear liveInvalidated.
	p.suspend()

	addr, changed, liveInvalidated, err := p.resume()
	if err != nil {
		t.Fatalf("resume: %v", err)
	}
	if addr != origAddr || changed {
		t.Fatalf("expected same-port rebind %s, got addr=%s changed=%v", origAddr, addr, changed)
	}
	if !liveInvalidated {
		t.Fatal("expected liveInvalidated=true after live routes were canceled on suspend")
	}

	// VOD route remains alive; removed live routes return 404.
	resp, err := http.Get(vodURL)
	if err != nil {
		t.Fatalf("GET VOD after resume: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || string(body) != "vod-still-alive" {
		t.Fatalf("VOD after resume: status=%d body=%q", resp.StatusCode, body)
	}
	for _, tok := range []string{flvTok, sabrTok} {
		deadResp, err := http.Get("http://" + addr + "/s/" + tok + "/stream.m3u8")
		if err != nil {
			t.Fatalf("GET dead live route %s: %v", tok, err)
		}
		deadResp.Body.Close()
		if deadResp.StatusCode != http.StatusNotFound {
			t.Fatalf("dead live route %s status = %d, want 404", tok, deadResp.StatusCode)
		}
	}

	// Subsequent suspend/resume with only VOD remaining reports liveInvalidated=false.
	p.suspend()
	_, _, liveInvalidated, err = p.resume()
	if err != nil {
		t.Fatalf("second resume: %v", err)
	}
	if liveInvalidated {
		t.Fatal("expected liveInvalidated=false when no live routes existed during suspend")
	}
	p.suspend()
}

func TestLocalProxyFuncHonorsRuntimeSystemAndExplicitProxy(t *testing.T) {
	t.Cleanup(func() {
		_ = SetProxy("")
		_ = netproxy.SetRuntimeSystemProxy("")
	})
	_ = SetProxy("")
	if err := netproxy.SetRuntimeSystemProxy("http://127.0.0.1:8888"); err != nil {
		t.Fatalf("SetRuntimeSystemProxy: %v", err)
	}

	extReq := &http.Request{URL: &url.URL{Scheme: "https", Host: "cdn.example.com", Path: "/video.mp4"}}
	got, err := localProxyFunc(extReq)
	if err != nil || got == nil || got.String() != "http://127.0.0.1:8888" {
		t.Fatalf("runtime system proxy = (%v, %v), want http://127.0.0.1:8888", got, err)
	}

	// Loopback and private LAN hosts must bypass proxy.
	for _, host := range []string{"127.0.0.1:8080", "localhost:8080", "192.168.1.50:5244"} {
		localReq := &http.Request{URL: &url.URL{Scheme: "http", Host: host, Path: "/clip.mp4"}}
		if u, err := localProxyFunc(localReq); err != nil || u != nil {
			t.Fatalf("local host %s proxy = (%v, %v), want (nil, nil)", host, u, err)
		}
	}

	// Explicit settings.proxyUrl overrides runtime system proxy.
	if err := SetProxy("http://127.0.0.1:9999"); err != nil {
		t.Fatalf("SetProxy: %v", err)
	}
	got, err = localProxyFunc(extReq)
	if err != nil || got == nil || got.String() != "http://127.0.0.1:9999" {
		t.Fatalf("explicit proxy = (%v, %v), want http://127.0.0.1:9999", got, err)
	}

	// Clearing explicit proxy falls back to runtime system proxy again.
	if err := SetProxy(""); err != nil {
		t.Fatalf("clear SetProxy: %v", err)
	}
	got, err = localProxyFunc(extReq)
	if err != nil || got == nil || got.String() != "http://127.0.0.1:8888" {
		t.Fatalf("fallback runtime system proxy = (%v, %v), want http://127.0.0.1:8888", got, err)
	}
}

func TestVODCacheEvictAll(t *testing.T) {
	pool := newVODCachePool(4<<20, 2<<20, 64<<10)
	r1 := pool.newRoute(512 << 10)
	r2 := pool.newRoute(512 << 10)
	defer r1.Close()
	defer r2.Close()

	r1.put(0, make([]byte, 128<<10))
	r2.put(0, make([]byte, 128<<10))
	if pool.usedBytes() == 0 {
		t.Fatal("expected non-zero cached bytes before evictAll")
	}

	pool.evictAll()
	if got := pool.usedBytes(); got != 0 {
		t.Fatalf("pool.usedBytes() after evictAll = %d, want 0", got)
	}
	if got := r1.usedBytes(); got != 0 {
		t.Fatalf("r1.usedBytes() after evictAll = %d, want 0", got)
	}
	// Route remains open and usable after trim.
	r1.put(0, []byte("still-usable"))
	if got := string(r1.readPrefix(0, 12)); got != "still-usable" {
		t.Fatalf("post-trim readPrefix = %q", got)
	}
}

func TestStreamProxyRejectsRegisterWhileSuspended(t *testing.T) {
	p := &streamProxy{
		routes: make(map[string]*proxyRoute),
	}
	p.suspend()
	_, _, err := p.registerOptions(context.Background(), "http://127.0.0.1/clip.mp4", StreamOptions{passthrough: true}, true)
	if !errors.Is(err, errProxySuspended) {
		t.Fatalf("registerOptions while suspended err = %v, want %v", err, errProxySuspended)
	}
}

func TestCoreVODNonPassthroughHev1Rewrite(t *testing.T) {
	file := append([]byte(nil), testStsd("hev1", "dvhe")...)
	vodSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write(file)
	}))
	defer vodSrv.Close()

	prev := coreVODPassthrough
	coreVODPassthrough = false
	t.Cleanup(func() { coreVODPassthrough = prev })

	vodURL, release, err := ExposeCoreProxy(context.Background(), vodSrv.URL+"/vod.mp4", StreamOptions{}, true)
	if err != nil {
		t.Fatalf("ExposeCoreProxy non-passthrough vod: %v", err)
	}
	defer release()

	resp, err := http.Get(vodURL)
	if err != nil {
		t.Fatalf("GET %s: %v", vodURL, err)
	}
	defer resp.Body.Close()
	got, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatalf("read body: %v", err)
	}
	if !bytes.Contains(got, []byte("hvc1")) || bytes.Contains(got, []byte("hev1")) {
		t.Fatalf("expected hev1->hvc1 rewrite in non-passthrough VOD proxy, got %q", got)
	}
}
