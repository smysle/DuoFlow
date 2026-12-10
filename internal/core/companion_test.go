package core

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket/wsjson"

	"douyin/internal/companion"
	"douyin/internal/hub"
	"douyin/internal/plugin"
	"douyin/internal/tvbox"
)

func newTVBoxImportCore(t *testing.T) *Core {
	t.Helper()
	return &Core{
		env:   &env{profileDir: filepath.Join(t.TempDir(), "Douyin"), cacheDir: t.TempDir(), settings: openSettings("")},
		modes: map[Mode]*lazyMode{ModeTVBox: {mode: ModeTVBox}},
	}
}

func tvboxImportFiles(id string) []companion.File {
	return []companion.File{
		{
			Path: "Douyin/tvbox/tvbox-state.json",
			Data: fmt.Appendf(nil, `{"activeSubId":%q,"subscriptions":[{"id":%q,"url":%q}]}`, id, id, "https://"+id+".example/config"),
		},
		{Path: "Douyin/tvbox/tvbox-favorites.json", Data: fmt.Appendf(nil, `[{"siteKey":%q,"vodId":"favorite"}]`, id)},
		{Path: "Douyin/tvbox/tvbox-history.json", Data: fmt.Appendf(nil, `[{"siteKey":%q,"vodId":"series","episodeIdx":4,"position":90000000000}]`, id)},
	}
}

func TestImportFilesTVBox(t *testing.T) {
	c := newTVBoxImportCore(t)
	a, err := c.mode(ModeTVBox)
	if err != nil {
		t.Fatal(err)
	}
	old := a.(*tvboxMode).store
	if _, _, err := old.AddSubscription("TV", "https://tv.example/config"); err != nil {
		t.Fatal(err)
	}
	if _, err := old.ToggleFavorite(tvbox.FavoriteEntry{SiteKey: "tv", VodID: "old"}); err != nil {
		t.Fatal(err)
	}
	if err := old.SaveHistory(tvbox.HistoryEntry{SiteKey: "tv", VodID: "old", EpisodeIdx: 1}); err != nil {
		t.Fatal(err)
	}

	files := tvboxImportFiles("pc")
	if n, err := c.importFiles(files); err != nil || n != len(files) {
		t.Fatalf("imported %d files: %v", n, err)
	}
	for _, f := range files {
		got, err := os.ReadFile(filepath.Join(filepath.Dir(c.env.profileDir), filepath.FromSlash(f.Path)))
		if err != nil || !bytes.Equal(got, f.Data) {
			t.Errorf("%s after import = %s, %v; want %s", f.Path, got, err, f.Data)
		}
	}
	a, err = c.mode(ModeTVBox)
	if err != nil {
		t.Fatal(err)
	}
	s := a.(*tvboxMode).store
	if st := s.LoadState(); st.ActiveSubID != "pc" || len(st.Subscriptions) != 1 ||
		st.Subscriptions[0].ID != "pc" || st.Subscriptions[0].URL != "https://pc.example/config" {
		t.Errorf("reopened subscriptions = %+v", st)
	}
	if f := s.Favorites(); len(f) != 1 || f[0].SiteKey != "pc" || f[0].VodID != "favorite" {
		t.Errorf("reopened favorites = %+v", f)
	}
	if h := s.History(); len(h) != 1 || h[0].SiteKey != "pc" || h[0].VodID != "series" ||
		h[0].EpisodeIdx != 4 || h[0].Position != 90*time.Second {
		t.Errorf("reopened history = %+v", h)
	}
}

func TestImportFilesTVBoxConcurrent(t *testing.T) {
	c := newTVBoxImportCore(t)
	first, second := tvboxImportFiles("first"), tvboxImportFiles("second")
	if _, err := c.importFiles(first); err != nil {
		t.Fatal(err)
	}

	check := func() {
		t.Helper()
		a, err := c.mode(ModeTVBox)
		if err != nil {
			t.Error(err)
			return
		}
		s := a.(*tvboxMode).store
		st, f, h := s.LoadState(), s.Favorites(), s.History()
		id := st.ActiveSubID
		if (id != "first" && id != "second") || len(st.Subscriptions) != 1 || st.Subscriptions[0].ID != id ||
			len(f) != 1 || f[0].SiteKey != id || len(h) != 1 || h[0].SiteKey != id {
			t.Errorf("mixed import: state %+v, favorites %+v, history %+v", st, f, h)
		}
	}
	// Pairing can start a sync while the user requests another and opens MyTV.
	for range 10 {
		start := make(chan struct{})
		var wg sync.WaitGroup
		for _, files := range [][]companion.File{first, second} {
			wg.Go(func() {
				<-start
				if n, err := c.importFiles(files); err != nil || n != len(files) {
					t.Errorf("imported %d files: %v", n, err)
				}
			})
		}
		close(start)
		check()
		wg.Wait()
		check()
	}
}

func TestSlowUploadDoesNotHoldProfiles(t *testing.T) {
	c := newTVBoxImportCore(t)
	pr, pw := io.Pipe()
	var got map[string]string
	done := make(chan error, 1)
	go func() {
		_, err := c.usingModes(func(r *http.Request) (any, error) {
			return nil, decodeBody(r, &got)
		})(httptest.NewRequest("POST", "/api/v1/tvbox/sources", pr))
		done <- err
	}()
	io.WriteString(pw, `{"url":`)
	if !c.profileMu.TryLock() {
		t.Fatal("a request still uploading its body blocks companion import")
	}
	c.profileMu.Unlock()
	io.WriteString(pw, `"https://tv.example/config"}`)
	pw.Close()
	if err := <-done; err != nil || got["url"] != "https://tv.example/config" {
		t.Fatalf("body = %v, %v", got, err)
	}
}

func TestOverlappingSyncsKeepNewestSnapshot(t *testing.T) {
	var mu sync.Mutex
	exports := 0
	firstHeld := make(chan struct{})
	release := make(chan struct{})
	srv := companion.NewServer(companion.ServerConfig{StateDir: t.TempDir(), Name: "PC"}, companion.Handlers{
		Export: func(context.Context, []string) (companion.Export, error) {
			mu.Lock()
			exports++
			n := exports
			mu.Unlock()
			if n == 1 {
				close(firstHeld)
				<-release
			}
			return companion.Export{Files: []companion.File{
				{Path: "Douyin/bilibili-session.json", Data: fmt.Appendf(nil, `{"SESSDATA":"snapshot-%d"}`, n)},
			}}, nil
		},
	})
	if err := srv.Start(); err != nil {
		t.Fatal(err)
	}
	defer srv.Close()
	c := startCore(t, Config{DeviceID: "tv", DeviceName: "TV"})
	events := dialWS(t, c, "/api/v1/events")
	code, _ := srv.NewCode()
	if st := call(t, c, "POST", "/api/v1/companion/pair", map[string]any{"host": "127.0.0.1", "port": srv.Port(), "code": code}, nil); st != 200 {
		t.Fatalf("pair: %d", st)
	}
	<-firstHeld // the core's own sync after pairing has the older snapshot
	synced := make(chan int, 1)
	go func() { synced <- call(t, c, "POST", "/api/v1/companion/sync", nil, nil) }() // the TV app's sync
	deadline := time.Now().Add(300 * time.Millisecond)
	for time.Now().Before(deadline) {
		mu.Lock()
		n := exports
		mu.Unlock()
		if n == 2 {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	close(release)
	if st := <-synced; st != 200 {
		t.Fatalf("sync: %d", st)
	}
	readEvent(t, events, EvToast) // the pairing's own sync has finished
	mu.Lock()
	want := fmt.Sprintf(`{"SESSDATA":"snapshot-%d"}`, exports)
	mu.Unlock()
	if got, err := os.ReadFile(filepath.Join(c.env.profileDir, "bilibili-session.json")); err != nil || string(got) != want {
		t.Fatalf("session after overlapping syncs = %s, %v; want %s", got, err, want)
	}
}

func TestImportFilesTVBoxPendingProgress(t *testing.T) {
	c := newTVBoxImportCore(t)
	log, err := hub.OpenLog("")
	if err != nil {
		t.Fatal(err)
	}
	c.env.hub = log
	c.comp = &companionState{client: &companion.Client{}}
	a, err := c.mode(ModeTVBox)
	if err != nil {
		t.Fatal(err)
	}
	tv := a.(*tvboxMode)
	tv.mu.Lock() // Hold Report before it saves the old episode history.
	req := httptest.NewRequest("POST", "/api/v1/play/progress", strings.NewReader(`{"source":"tvbox","id":"tv::old","episodeIndex":1}`))
	_, err = c.progress(req)
	if c.profileMu.TryLock() {
		c.profileMu.Unlock()
		t.Error("an import could close MyTV with a progress report still pending")
	}
	tv.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	f := companion.File{Path: "Douyin/tvbox/tvbox-history.json", Data: []byte(`[]`)}
	if _, err := c.importFiles([]companion.File{f}); err != nil {
		t.Fatal(err)
	}
	if h := tv.store.History(); len(h) != 1 || h[0].VodID != "old" {
		t.Fatalf("pending progress did not finish: %+v", h)
	}
	path := filepath.Join(tv.dir, "tvbox-history.json")
	if b, err := os.ReadFile(path); err != nil || !bytes.Equal(b, f.Data) {
		t.Errorf("history after pending progress and import = %s, %v", b, err)
	}
}

func TestCompPairHostPortAndAutoProbe(t *testing.T) {
	srv := companion.NewServer(companion.ServerConfig{StateDir: t.TempDir(), Name: "书房电脑"}, companion.Handlers{})
	if err := srv.Start(); err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	t.Run("inline host:port splits port", func(t *testing.T) {
		c := startCore(t, Config{DeviceID: "tv-inline", DeviceName: "TV"})
		code, _ := srv.NewCode()
		var out struct {
			Paired   bool   `json:"paired"`
			PeerName string `json:"peerName"`
		}
		st := call(t, c, "POST", "/api/v1/companion/pair", map[string]any{
			"host": fmt.Sprintf("127.0.0.1:%d", srv.Port()),
			"port": 0,
			"code": code,
		}, &out)
		if st != http.StatusOK || !out.Paired || out.PeerName != "书房电脑" {
			t.Fatalf("pair with host:port = %d %+v", st, out)
		}
	})

	t.Run("port=0 probes host for live port", func(t *testing.T) {
		c := startCore(t, Config{DeviceID: "tv-probe", DeviceName: "TV"})
		probedHost := ""
		c.comp.probeHost = func(_ context.Context, host string, _ time.Duration) (companion.Peer, error) {
			probedHost = host
			return companion.Peer{ID: "p1", Name: "书房电脑", Host: host, Port: srv.Port()}, nil
		}
		code, _ := srv.NewCode()
		var out struct {
			Paired bool `json:"paired"`
		}
		st := call(t, c, "POST", "/api/v1/companion/pair", map[string]any{
			"host": "127.0.0.1",
			"port": 0,
			"code": code,
		}, &out)
		if st != http.StatusOK || !out.Paired || probedHost != "127.0.0.1" {
			t.Fatalf("pair with port=0 = %d %+v probed=%q", st, out, probedHost)
		}
	})

	t.Run("port=0 probe failure returns guidance", func(t *testing.T) {
		c := startCore(t, Config{DeviceID: "tv-probe-fail", DeviceName: "TV"})
		c.comp.probeHost = func(_ context.Context, _ string, _ time.Duration) (companion.Peer, error) {
			return companion.Peer{}, companion.ErrProbeTimeout
		}
		var out struct {
			Error struct {
				Code    string `json:"code"`
				Message string `json:"message"`
			} `json:"error"`
		}
		st := call(t, c, "POST", "/api/v1/companion/pair", map[string]any{
			"host": "192.168.31.88",
			"port": 0,
			"code": "123456",
		}, &out)
		if st != http.StatusBadGateway || out.Error.Code != "pair_failed" || !strings.Contains(out.Error.Message, "IP:端口") {
			t.Fatalf("probe fail = %d %+v", st, out)
		}
	})

	t.Run("invalid port returns 400", func(t *testing.T) {
		c := startCore(t, Config{DeviceID: "tv-bad-port", DeviceName: "TV"})
		st := call(t, c, "POST", "/api/v1/companion/pair", map[string]any{
			"host": "192.168.31.88:99999",
			"port": 0,
			"code": "123456",
		}, nil)
		if st != http.StatusBadRequest {
			t.Fatalf("bad port status = %d, want 400", st)
		}
	})
}

func TestCompanionSyncEmitsEventsAndTracksLastSyncAt(t *testing.T) {
	srv := companion.NewServer(companion.ServerConfig{StateDir: t.TempDir(), Name: "书房电脑"}, companion.Handlers{
		Export: func(context.Context, []string) (companion.Export, error) {
			return companion.Export{Files: []companion.File{
				{Path: "Douyin/bilibili-session.json", Data: []byte(`{"SESSDATA":"abc","DedeUserID":"42"}`)},
				{Path: "Douyin/settings.json", Data: []byte(`{"proxyUrl":"http://10.0.0.5:7890"}`)},
			}}, nil
		},
	})
	if err := srv.Start(); err != nil {
		t.Fatal(err)
	}
	defer srv.Close()

	c := startCore(t, Config{DeviceID: "tv-sync-ev", DeviceName: "客厅电视"})
	events := dialWS(t, c, "/api/v1/events")
	code, _ := srv.NewCode()

	if st := call(t, c, "POST", "/api/v1/companion/pair", map[string]any{
		"host": "127.0.0.1", "port": srv.Port(), "code": code,
	}, nil); st != http.StatusOK {
		t.Fatalf("pair status = %d", st)
	}

	gotEvents := map[string]map[string]any{}
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		ctx, cancel := context.WithDeadline(context.Background(), deadline)
		var ev Event
		err := wsjson.Read(ctx, events, &ev)
		cancel()
		if err != nil {
			t.Fatalf("read event (got=%v): %v", gotEvents, err)
		}
		if m, ok := ev.Payload.(map[string]any); ok {
			gotEvents[ev.Type] = m
		}
		if ev.Type == EvToast {
			break
		}
	}
	if gotEvents[EvCompanionStatus] == nil || gotEvents[EvCompanionStatus]["paired"] != true {
		t.Fatalf("expected EvCompanionStatus on pair sync, got %v", gotEvents)
	}
	if authEv := gotEvents[EvAuthUpdated]; authEv == nil || authEv["mode"] != string(ModeBili) {
		t.Fatalf("expected EvAuthUpdated for bili on pair sync, got %v", gotEvents)
	}
	if proxyEv := gotEvents[EvRemoteProxy]; proxyEv == nil || proxyEv["proxyUrl"] != "http://10.0.0.5:7890" {
		t.Fatalf("expected EvRemoteProxy on settings import, got %v", gotEvents)
	}

	var status struct {
		Paired     bool   `json:"paired"`
		Host       string `json:"host"`
		Port       int    `json:"port"`
		LastSyncAt string `json:"lastSyncAt"`
	}
	if st := call(t, c, "GET", "/api/v1/companion/status", nil, &status); st != http.StatusOK {
		t.Fatalf("companion status HTTP %d", st)
	}
	if !status.Paired || status.Host != "127.0.0.1" || status.Port != srv.Port() {
		t.Fatalf("unexpected companion status: %+v", status)
	}
	if _, err := time.Parse(time.RFC3339, status.LastSyncAt); err != nil {
		t.Fatalf("expected RFC3339 lastSyncAt, got %q (%v)", status.LastSyncAt, err)
	}

	if st := call(t, c, "DELETE", "/api/v1/companion/pair", nil, nil); st != http.StatusOK {
		t.Fatalf("unpair HTTP %d", st)
	}
	status = struct {
		Paired     bool   `json:"paired"`
		Host       string `json:"host"`
		Port       int    `json:"port"`
		LastSyncAt string `json:"lastSyncAt"`
	}{}
	if st := call(t, c, "GET", "/api/v1/companion/status", nil, &status); st != http.StatusOK {
		t.Fatalf("status after unpair HTTP %d", st)
	}
	if status.Paired || status.LastSyncAt != "" {
		t.Fatalf("expected lastSyncAt cleared after unpair, got %+v", status)
	}
}

type probeAuthAdapter struct {
	base
	onAuth func(context.Context) AuthState
}

func (a *probeAuthAdapter) Auth(ctx context.Context) AuthState {
	if a.onAuth != nil {
		return a.onAuth(ctx)
	}
	return AuthState{}
}

func TestEmitCompanionSyncedDoesNotHoldProfileMuOrLoadPlugins(t *testing.T) {
	dir := t.TempDir()
	profileDir := filepath.Join(dir, "Douyin")
	if err := os.MkdirAll(profileDir, 0o700); err != nil {
		t.Fatal(err)
	}

	unloadedPluginMode := Mode("plug_unloaded")
	loadedPluginMode := Mode("plug_loaded")
	unloadedManifest := plugin.Manifest{ID: string(unloadedPluginMode), Name: "Unloaded", Label: "Unloaded"}
	loadedManifest := plugin.Manifest{ID: string(loadedPluginMode), Name: "Loaded", Label: "Loaded"}

	// Create session files on disk for both plugins and bili.
	for _, name := range []string{
		"bilibili-session.json",
		unloadedManifest.SessionFileName(),
		loadedManifest.SessionFileName(),
	} {
		if err := os.WriteFile(filepath.Join(profileDir, name), []byte(`{"SESSDATA":"abc"}`), 0o600); err != nil {
			t.Fatal(err)
		}
	}

	var (
		c                 *Core
		unloadedConstruct bool
		loadedAuthCalls   int
		biliAuthCalls     int
		heldProfileMu     bool
	)

	loadedAdapter := &probeAuthAdapter{
		onAuth: func(context.Context) AuthState {
			loadedAuthCalls++
			if !c.profileMu.TryLock() {
				heldProfileMu = true
			} else {
				c.profileMu.Unlock()
			}
			return AuthState{SignedIn: true, Account: "plugin-user"}
		},
	}
	biliAdapter := &probeAuthAdapter{
		onAuth: func(context.Context) AuthState {
			biliAuthCalls++
			if !c.profileMu.TryLock() {
				heldProfileMu = true
			} else {
				c.profileMu.Unlock()
			}
			return AuthState{SignedIn: true, Account: "bili-user"}
		},
	}

	c = &Core{
		env: &env{
			profileDir: profileDir,
			events:     &events{},
		},
		modes: map[Mode]*lazyMode{
			ModeBili: {
				mode:  ModeBili,
				newFn: func(*env) (adapter, error) { return biliAdapter, nil },
			},
			unloadedPluginMode: {
				mode: unloadedPluginMode,
				newFn: func(*env) (adapter, error) {
					unloadedConstruct = true
					return &probeAuthAdapter{}, nil
				},
			},
			loadedPluginMode: {
				mode: loadedPluginMode,
				a:    loadedAdapter,
			},
		},
		pluginModes: map[Mode]plugin.Manifest{
			unloadedPluginMode: unloadedManifest,
			loadedPluginMode:   loadedManifest,
		},
		modeList: []Mode{ModeBili, unloadedPluginMode, loadedPluginMode},
		comp:     &companionState{client: &companion.Client{}},
	}

	files := []companion.File{
		{Path: "Douyin/bilibili-session.json", Data: []byte(`{"SESSDATA":"abc"}`)},
		{Path: "Douyin/" + unloadedManifest.SessionFileName(), Data: []byte(`[]`)},
		{Path: "Douyin/" + loadedManifest.SessionFileName(), Data: []byte(`[]`)},
	}
	c.emitCompanionSynced(context.Background(), files)

	if heldProfileMu {
		t.Fatal("emitCompanionSynced held profileMu across adapter.Auth(ctx)")
	}
	if unloadedConstruct {
		t.Fatal("emitCompanionSynced eagerly constructed an unloaded plugin adapter")
	}
	if biliAuthCalls != 1 {
		t.Fatalf("bili Auth calls = %d, want 1", biliAuthCalls)
	}
	if loadedAuthCalls != 1 {
		t.Fatalf("already-loaded plugin Auth calls = %d, want 1", loadedAuthCalls)
	}
}
