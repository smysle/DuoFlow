package media

import (
	"bytes"
	"context"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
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

	var logBuf lockedBuffer
	prevLogOut := log.Writer()
	log.SetOutput(&logBuf)
	t.Cleanup(func() { log.SetOutput(prevLogOut) })

	fallbackAddr, changed, liveInvalidated, err := p.resume()
	if err != nil {
		t.Fatalf("fallback resume: %v", err)
	}
	if !changed || liveInvalidated || fallbackAddr == origAddr || fallbackAddr == "" {
		t.Fatalf("expected fallback port change with liveInvalidated=false, got addr=%s changed=%v liveInvalidated=%v", fallbackAddr, changed, liveInvalidated)
	}
	wantLog := "media: loopback proxy fallback from " + origAddr + " to " + fallbackAddr + " ("
	if got := logBuf.String(); !strings.Contains(got, wantLog) || strings.Contains(got, "fallback from  to ") {
		t.Fatalf("fallback log = %q, want %q", got, wantLog)
	}
	p.suspend()
}

type trackCloseListener struct {
	net.Listener
	closed atomic.Bool
}

func (l *trackCloseListener) Close() error {
	l.closed.Store(true)
	return l.Listener.Close()
}

func TestStreamProxyResumeFallsBackWhenRebindProbeFails(t *testing.T) {
	const payload = "rebind-probe-fallback"
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write([]byte(payload))
	}))
	defer upstream.Close()

	var (
		mu          sync.Mutex
		rebindLn    *trackCloseListener
		probedAddrs []string
		blockAddr   atomic.Pointer[string]
	)
	p := &streamProxy{
		routes: make(map[string]*proxyRoute),
		client: upstream.Client(),
		listenFn: func(network, address string) (net.Listener, error) {
			ln, err := net.Listen(network, address)
			if err != nil {
				return nil, err
			}
			wrapped := &trackCloseListener{Listener: ln}
			if blocked := blockAddr.Load(); blocked != nil && address == *blocked {
				mu.Lock()
				rebindLn = wrapped
				mu.Unlock()
			}
			return wrapped, nil
		},
		probeFn: func(addr string) error {
			mu.Lock()
			probedAddrs = append(probedAddrs, addr)
			mu.Unlock()
			if blocked := blockAddr.Load(); blocked != nil && addr == *blocked {
				return errors.New("simulated rebind probe failure")
			}
			return probeLoopbackProxy(addr, time.Second)
		},
	}
	t.Cleanup(p.suspend)

	u, release, err := p.registerOptions(context.Background(), upstream.URL+"/clip.mp4", StreamOptions{passthrough: true}, true)
	if err != nil {
		t.Fatalf("registerOptions: %v", err)
	}
	defer release()

	origAddr := p.listenAddr()
	if !strings.HasPrefix(u, "http://"+origAddr+"/") {
		t.Fatalf("initial proxy URL %q does not use %q", u, origAddr)
	}

	p.suspend()
	mu.Lock()
	probedAddrs = nil
	mu.Unlock()
	blockAddr.Store(&origAddr)

	newAddr, changed, liveInvalidated, err := p.resume()
	if err != nil {
		t.Fatalf("resume with failing rebind probe: %v", err)
	}
	if !changed || liveInvalidated || newAddr == "" || newAddr == origAddr {
		t.Fatalf("expected fallback addr != %s with changed=true liveInvalidated=false, got addr=%s changed=%v liveInvalidated=%v", origAddr, newAddr, changed, liveInvalidated)
	}
	if got := p.listenAddr(); got != newAddr {
		t.Fatalf("listenAddr() = %q, want %q", got, newAddr)
	}

	mu.Lock()
	gotRebindLn := rebindLn
	gotProbed := append([]string(nil), probedAddrs...)
	mu.Unlock()
	if gotRebindLn == nil {
		t.Fatalf("expected resume to bind origAddr %s before falling back", origAddr)
	}
	if !gotRebindLn.closed.Load() {
		t.Fatalf("expected failed rebind listener on %s to be closed after fallback", origAddr)
	}
	if len(gotProbed) < 2 || gotProbed[0] != origAddr || gotProbed[len(gotProbed)-1] != newAddr {
		t.Fatalf("probed addrs during resume = %v, want [%s ... %s]", gotProbed, origAddr, newAddr)
	}

	if conn, dialErr := net.DialTimeout("tcp", origAddr, 200*time.Millisecond); dialErr == nil {
		_ = conn.Close()
		t.Fatalf("old listener %s still accepts connections after fallback", origAddr)
	}

	p.mu.RLock()
	summary := p.probeSummary
	p.mu.RUnlock()
	if !strings.HasPrefix(summary, "fallback="+newAddr+"(") || !strings.Contains(summary, origAddr+"=simulated rebind probe failure") {
		t.Fatalf("probeSummary = %q, want fallback diagnostics for %s -> %s", summary, origAddr, newAddr)
	}
	if status := p.probeStatus(); !strings.Contains(status, "ok; startup=fallback="+newAddr) {
		t.Fatalf("probeStatus() = %q, want ok with startup fallback summary", status)
	}

	newURL := strings.Replace(u, "http://"+origAddr, "http://"+newAddr, 1)
	resp, err := http.Get(newURL)
	if err != nil {
		t.Fatalf("GET %s: %v", newURL, err)
	}
	body, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil || resp.StatusCode != http.StatusOK || string(body) != payload {
		t.Fatalf("stream on fallback addr: status=%d err=%v body=%q, want %q", resp.StatusCode, err, string(body), payload)
	}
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

type trackCloseReader struct {
	closed atomic.Bool
}

func (r *trackCloseReader) Read([]byte) (int, error) { return 0, io.EOF }
func (r *trackCloseReader) Close() error {
	r.closed.Store(true)
	return nil
}

func TestLiveEndlessSuspendResumeAndAddRouteDropLiveRest(t *testing.T) {
	stopSrv := make(chan struct{})
	upstreamDone := make(chan struct{})
	var closeOnce sync.Once
	endlessSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "audio/mpeg")
		// Write >= 3*tsPacketSize (564 B) so preflight's TS sniff peek returns immediately.
		_, _ = w.Write(bytes.Repeat([]byte("A"), 1024))
		if fl, ok := w.(http.Flusher); ok {
			fl.Flush()
		}
		select {
		case <-r.Context().Done():
		case <-stopSrv:
		}
		closeOnce.Do(func() { close(upstreamDone) })
	}))
	t.Cleanup(endlessSrv.Close)
	t.Cleanup(func() { close(stopSrv) })

	liveURL, release, err := ExposeCoreProxy(context.Background(), endlessSrv.URL+"/radio", StreamOptions{}, false)
	if err != nil {
		t.Fatalf("ExposeCoreProxy liveEndless: %v", err)
	}
	defer release()

	route := localProxy.routeOf(liveURL)
	if route == nil || !route.liveEndless || !route.hasLiveRest() {
		t.Fatalf("expected liveEndless route with liveRest before suspend, got route=%v", route)
	}

	// HEAD on liveEndless must set Accept-Ranges: none without consuming liveRest.
	headResp, err := http.Head(liveURL)
	if err != nil {
		t.Fatalf("HEAD %s: %v", liveURL, err)
	}
	headResp.Body.Close()
	if got := headResp.Header.Get("Accept-Ranges"); got != "none" {
		t.Fatalf("HEAD Accept-Ranges = %q, want none", got)
	}
	if !route.hasLiveRest() {
		t.Fatal("HEAD unexpectedly consumed liveRest")
	}

	SuspendLoopback()
	if route.hasLiveRest() {
		t.Fatal("SuspendLoopback did not drop liveRest")
	}
	if route.ctx.Err() == nil {
		t.Fatal("SuspendLoopback did not cancel liveEndless route context")
	}
	if HasLoopbackRoute(liveURL) {
		t.Fatal("HasLoopbackRoute still true after SuspendLoopback for liveEndless route")
	}
	select {
	case <-upstreamDone:
	case <-time.After(2 * time.Second):
		t.Fatal("upstream liveEndless connection was not closed on SuspendLoopback")
	}

	_, _, liveInvalidated, err := ResumeLoopback()
	if err != nil {
		t.Fatalf("ResumeLoopback: %v", err)
	}
	if !liveInvalidated {
		t.Fatal("expected ResumeLoopback liveInvalidated=true after suspending liveEndless route")
	}

	// addRoute rejecting a stale pre-suspend route must synchronously drop liveRest.
	p := &streamProxy{routes: make(map[string]*proxyRoute)}
	p.suspend()
	rc := &trackCloseReader{}
	var canceled atomic.Bool
	if err := p.addRoute("stale-live", &proxyRoute{
		liveEndless: true,
		liveRest:    rc,
		cancel:      func() { canceled.Store(true) },
	}, 0); !errors.Is(err, errProxySuspended) {
		t.Fatalf("addRoute while suspended err = %v, want %v", err, errProxySuspended)
	}
	if !rc.closed.Load() {
		t.Fatal("addRoute did not synchronously close liveRest when rejecting route")
	}
	if !canceled.Load() {
		t.Fatal("addRoute did not cancel rejected route")
	}
}

func TestLiveEndlessSkipsRewriteHEV1AndStreamsFlushing(t *testing.T) {
	prevRewrite := rewriteHEV1
	rewriteHEV1 = true
	t.Cleanup(func() { rewriteHEV1 = prevRewrite })

	stsd := testStsd("hev1", "dvhe")
	tailChunk := []byte("tail-live-chunk")
	stopSrv := make(chan struct{})
	releaseChunk2 := make(chan struct{})
	var reqCount atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := reqCount.Add(1)
		w.Header().Set("Content-Type", "audio/mp4")
		fl, _ := w.(http.Flusher)
		if n == 1 {
			// Write >= 3*tsPacketSize (564 B) so preflight's TS sniff peek returns immediately.
			_, _ = w.Write(bytes.Repeat([]byte{0xFF, 0xF1}, 512))
			if fl != nil {
				fl.Flush()
			}
			select {
			case <-r.Context().Done():
			case <-stopSrv:
			}
			return
		}
		_, _ = w.Write(stsd)
		if fl != nil {
			fl.Flush()
		}
		select {
		case <-releaseChunk2:
			_, _ = w.Write(tailChunk)
			if fl != nil {
				fl.Flush()
			}
		case <-r.Context().Done():
		case <-stopSrv:
		}
	}))
	t.Cleanup(srv.Close)
	t.Cleanup(func() { close(stopSrv) })

	p := &streamProxy{
		routes: make(map[string]*proxyRoute),
		client: srv.Client(),
	}
	liveURL, release, err := p.registerOptions(context.Background(), srv.URL+"/radio", StreamOptions{passthrough: false}, false)
	if err != nil {
		t.Fatalf("registerOptions liveEndless: %v", err)
	}
	defer p.suspend()
	defer release()

	route := p.routeOf(liveURL)
	if route == nil || !route.liveEndless || !route.hasLiveRest() {
		t.Fatalf("expected liveEndless route with liveRest, got route=%v", route)
	}

	// Consume the preflight liveRest on the first GET.
	resp1, err := http.Get(liveURL)
	if err != nil {
		t.Fatalf("first GET %s: %v", liveURL, err)
	}
	if got := resp1.Header.Get("Accept-Ranges"); got != "none" {
		resp1.Body.Close()
		t.Fatalf("first GET Accept-Ranges = %q, want none", got)
	}
	firstBuf := make([]byte, 1024)
	if _, err := io.ReadFull(resp1.Body, firstBuf); err != nil {
		resp1.Body.Close()
		t.Fatalf("read first live GET: %v", err)
	}
	resp1.Body.Close()
	if route.hasLiveRest() {
		t.Fatal("first GET did not consume liveRest")
	}

	// Second GET (even with Range: bytes=0-1 after liveRest was consumed) must reconnect
	// upstream, skip hev1PatchWriter, and flush chunks live before EOF.
	req2, err := http.NewRequest(http.MethodGet, liveURL, nil)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	req2.Header.Set("Range", "bytes=0-1")
	resp2, err := http.DefaultClient.Do(req2)
	if err != nil {
		t.Fatalf("second GET %s: %v", liveURL, err)
	}
	defer resp2.Body.Close()
	if got := resp2.Header.Get("Accept-Ranges"); got != "none" {
		t.Fatalf("second GET Accept-Ranges = %q, want none", got)
	}

	gotChunk1 := make([]byte, len(stsd))
	readErr := make(chan error, 1)
	go func() {
		_, err := io.ReadFull(resp2.Body, gotChunk1)
		readErr <- err
	}()
	select {
	case err := <-readErr:
		if err != nil {
			t.Fatalf("read flushed chunk1: %v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for flushed chunk1 on live endless stream")
	}
	if !bytes.Equal(gotChunk1, stsd) {
		t.Fatalf("live endless chunk1 was mutated (hev1 rewrite ran?): got %q, want %q", gotChunk1, stsd)
	}

	close(releaseChunk2)
	gotTail := make([]byte, len(tailChunk))
	if _, err := io.ReadFull(resp2.Body, gotTail); err != nil {
		t.Fatalf("read tail chunk: %v", err)
	}
	if !bytes.Equal(gotTail, tailChunk) {
		t.Fatalf("tail chunk = %q, want %q", gotTail, tailChunk)
	}
}

func TestRegisterAtRejectsHostlessURL(t *testing.T) {
	p := &streamProxy{routes: make(map[string]*proxyRoute)}
	cases := []struct {
		name string
		url  string
		opts StreamOptions
		vod  bool
	}{
		{name: "http vod", url: "http:///path", vod: true},
		{name: "https live", url: "https:///path", vod: false},
		{name: "cenc vod", url: "http:///path", opts: StreamOptions{DecryptKey: make([]byte, 16)}, vod: true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			u, rel, err := p.registerOptions(context.Background(), tc.url, tc.opts, tc.vod)
			if err == nil {
				if rel != nil {
					rel()
				}
				t.Fatalf("registerOptions(%q) succeeded with url=%q, want error", tc.url, u)
			}
			if u != "" || rel != nil {
				t.Fatalf("registerOptions(%q) returned url=%q release=%v on error", tc.url, u, rel != nil)
			}
		})
	}
}
