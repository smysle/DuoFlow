package media

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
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

	var flvCanceled, scanCanceled, indexedCanceled, sabrCanceled atomic.Bool
	flvTok := "live-flv-tok"
	scanTok := "scan-flv-tok"
	indexedTok := "indexed-flv-tok"
	sabrTok := "live-sabr-tok"
	p.mu.Lock()
	p.routes[flvTok] = &proxyRoute{
		flv:    &flvPlan{live: true},
		cancel: func() { flvCanceled.Store(true) },
	}
	p.routes[scanTok] = &proxyRoute{
		flv:    &flvPlan{live: false, complete: false},
		cancel: func() { scanCanceled.Store(true) },
	}
	p.routes[indexedTok] = &proxyRoute{
		flv:        &flvPlan{live: false, complete: true},
		cachedBody: []byte("#EXTM3U\n"),
		cachedType: "application/vnd.apple.mpegurl",
		cancel:     func() { indexedCanceled.Store(true) },
	}
	p.routes[sabrTok] = &proxyRoute{
		sabr:   &sabrPlan{src: SABRSource{Live: true}},
		cancel: func() { sabrCanceled.Store(true) },
	}
	p.mu.Unlock()

	origAddr := p.listenAddr()
	p.suspend()

	if !flvCanceled.Load() || !scanCanceled.Load() || !sabrCanceled.Load() {
		t.Fatalf("expected puller routes canceled on suspend: flv=%v scan=%v sabr=%v", flvCanceled.Load(), scanCanceled.Load(), sabrCanceled.Load())
	}
	if indexedCanceled.Load() {
		t.Fatal("indexed complete VOD FLV route should not be canceled on suspend")
	}
	p.mu.RLock()
	_, flvStillPresent := p.routes[flvTok]
	_, scanStillPresent := p.routes[scanTok]
	indexedRoute, indexedStillPresent := p.routes[indexedTok]
	_, sabrStillPresent := p.routes[sabrTok]
	p.mu.RUnlock()
	if flvStillPresent || scanStillPresent || sabrStillPresent {
		t.Fatalf("dead puller routes still in p.routes after suspend: flv=%v scan=%v sabr=%v", flvStillPresent, scanStillPresent, sabrStillPresent)
	}
	if !indexedStillPresent {
		t.Fatal("indexed complete VOD FLV route missing after suspend")
	}
	indexedRoute.mu.Lock()
	cachedLen, cachedType := len(indexedRoute.cachedBody), indexedRoute.cachedType
	indexedRoute.mu.Unlock()
	if cachedLen != 0 || cachedType != "" {
		t.Fatalf("suspend did not clear cachedBody/cachedType: len=%d type=%q", cachedLen, cachedType)
	}
	p.mu.Lock()
	delete(p.routes, indexedTok)
	p.mu.Unlock()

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

	// Racing suspend during preflight must abort before inserting into p.routes.
	entered := make(chan struct{})
	releaseUpstream := make(chan struct{})
	slowUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		close(entered)
		<-releaseUpstream
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write([]byte("late-vod"))
	}))
	defer slowUpstream.Close()

	p2 := &streamProxy{
		routes: make(map[string]*proxyRoute),
		client: slowUpstream.Client(),
	}
	regErrCh := make(chan error, 1)
	go func() {
		_, rel, rerr := p2.registerOptions(context.Background(), slowUpstream.URL+"/clip.mp4", StreamOptions{}, true)
		if rel != nil {
			rel()
		}
		regErrCh <- rerr
	}()
	<-entered
	p2.suspend()
	close(releaseUpstream)
	if rerr := <-regErrCh; !errors.Is(rerr, errProxySuspended) {
		t.Fatalf("registerOptions racing suspend err = %v, want %v", rerr, errProxySuspended)
	}
	p2.mu.RLock()
	nRoutes := len(p2.routes)
	p2.mu.RUnlock()
	if nRoutes != 0 {
		t.Fatalf("routes leaked after racing suspend: %d", nRoutes)
	}

	// Racing suspend -> resume (with port rebind) during preflight must still
	// fail with errProxySuspended so stale addr/cachedBody are never registered.
	rebindEntered := make(chan struct{})
	rebindRelease := make(chan struct{})
	rebindUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		close(rebindEntered)
		<-rebindRelease
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		_, _ = w.Write([]byte("#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:4.0,\nseg0.ts\n#EXT-X-ENDLIST\n"))
	}))
	defer rebindUpstream.Close()

	pRebind := &streamProxy{
		routes: make(map[string]*proxyRoute),
		client: rebindUpstream.Client(),
	}
	rebindErrCh := make(chan error, 1)
	go func() {
		_, rel, rerr := pRebind.registerOptions(context.Background(), rebindUpstream.URL+"/index.m3u8", StreamOptions{}, true)
		if rel != nil {
			rel()
		}
		rebindErrCh <- rerr
	}()
	<-rebindEntered
	origAddr := pRebind.listenAddr()
	pRebind.suspend()
	blocker, err := net.Listen("tcp", origAddr)
	if err != nil {
		t.Fatalf("occupy %s: %v", origAddr, err)
	}
	defer blocker.Close()
	if _, changed, _, rerr := pRebind.resume(); rerr != nil || !changed {
		t.Fatalf("resume after port rebind: changed=%v err=%v", changed, rerr)
	}
	close(rebindRelease)
	if rerr := <-rebindErrCh; !errors.Is(rerr, errProxySuspended) {
		t.Fatalf("registerOptions racing suspend->resume err = %v, want %v", rerr, errProxySuspended)
	}
	pRebind.mu.RLock()
	rebindRoutes := len(pRebind.routes)
	pRebind.mu.RUnlock()
	if rebindRoutes != 0 {
		t.Fatalf("stale pre-suspend route inserted after resume: %d", rebindRoutes)
	}
	pRebind.suspend()

	// Failed resume bind must keep p.suspended == true so registerAt stays blocked.
	p3 := &streamProxy{
		listen: "127.0.0.1:99999",
		routes: make(map[string]*proxyRoute),
	}
	p3.suspend()
	if _, _, _, err := p3.resume(); err == nil {
		t.Fatal("expected resume with invalid listen addr to fail")
	}
	p3.mu.RLock()
	stillSuspended := p3.suspended
	p3.mu.RUnlock()
	if !stillSuspended {
		t.Fatal("p.suspended became false after failed resume bind")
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

func TestHasLoopbackRouteReportsDroppedRoutes(t *testing.T) {
	vodSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write([]byte("vod-ok"))
	}))
	defer vodSrv.Close()

	vodURL, releaseVOD, err := ExposeCoreProxy(context.Background(), vodSrv.URL+"/vod.mp4", StreamOptions{}, true)
	if err != nil {
		t.Fatalf("ExposeCoreProxy: %v", err)
	}
	defer releaseVOD()

	if !HasLoopbackRoute(vodURL) {
		t.Fatalf("HasLoopbackRoute(%q) = false, want true", vodURL)
	}
	if HasLoopbackRoute("http://127.0.0.1:1/not-a-route") {
		t.Fatal("HasLoopbackRoute unexpectedly true for non-route path")
	}

	// Inject an incomplete VOD FLV route on localProxy and verify SuspendLoopback drops it.
	tok := "test-incomplete-vod-flv"
	addr, err := LoopbackAddr()
	if err != nil {
		t.Fatalf("LoopbackAddr: %v", err)
	}
	var canceled atomic.Bool
	localProxy.mu.Lock()
	localProxy.routes[tok] = &proxyRoute{
		flv:    &flvPlan{live: false, complete: false},
		cancel: func() { canceled.Store(true) },
	}
	localProxy.mu.Unlock()
	t.Cleanup(func() {
		localProxy.mu.Lock()
		delete(localProxy.routes, tok)
		localProxy.mu.Unlock()
	})

	flvURL := "http://" + addr + "/s/" + tok + "/stream.m3u8"
	if !HasLoopbackRoute(flvURL) {
		t.Fatal("expected incomplete VOD FLV route present before suspend")
	}

	SuspendLoopback()
	_, _, liveInvalidated, err := ResumeLoopback()
	if err != nil {
		t.Fatalf("ResumeLoopback: %v", err)
	}
	if !liveInvalidated || !canceled.Load() {
		t.Fatalf("expected incomplete VOD FLV canceled: liveInvalidated=%v canceled=%v", liveInvalidated, canceled.Load())
	}
	if HasLoopbackRoute(flvURL) {
		t.Fatal("HasLoopbackRoute still true for dropped incomplete VOD FLV route")
	}
	if !HasLoopbackRoute(vodURL) {
		t.Fatal("HasLoopbackRoute became false for surviving VOD route")
	}
}
