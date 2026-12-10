package companiond

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"douyin/internal/fq"
	"douyin/internal/hub"
	livepkg "douyin/internal/live"
	"douyin/internal/plugin"
	"douyin/internal/xm"
)

func TestAdminTVBoxProbeLivenessAndKeywordSearch(t *testing.T) {
	t.Setenv("HOME", t.TempDir())

	var mockBase string
	mockTVBox := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/sub.json":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"sites": []map[string]any{
					{
						"key":        "ok_site",
						"name":       "极速影视源",
						"type":       1,
						"api":        mockBase + "/api/ok",
						"searchable": 1,
					},
					{
						"key":        "bad_site",
						"name":       "失效站点",
						"type":       1,
						"api":        mockBase + "/api/fail",
						"searchable": 1,
					},
				},
			})
		case "/api/ok":
			w.Header().Set("Content-Type", "application/json")
			if wd := strings.TrimSpace(r.URL.Query().Get("wd")); wd != "" {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"list": []map[string]any{
						{"vod_id": "101", "vod_name": wd + " 第一部"},
						{"vod_id": "102", "vod_name": wd + " 第二部"},
					},
				})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"class": []map[string]any{
					{"type_id": "1", "type_name": "电影"},
					{"type_id": "2", "type_name": "剧集"},
					{"type_id": "3", "type_name": "动漫"},
				},
				"list": []map[string]any{
					{"vod_id": "1", "vod_name": "热门大片"},
				},
			})
		case "/api/fail":
			http.Error(w, "upstream down", http.StatusInternalServerError)
		default:
			http.NotFound(w, r)
		}
	}))
	defer mockTVBox.Close()
	mockBase = mockTVBox.URL

	srv := startTestDaemon(t, func(c *Config) {
		c.AdminToken = "probe-token"
	})
	authHdr := map[string]string{
		"Authorization": "Bearer probe-token",
		"Content-Type":  "application/json",
	}

	// Add subscription and make it active.
	resp, raw := doAdminReq(t, nil, http.MethodPost, srv.AdminURL()+"/admin/api/tvbox/sources", authHdr, map[string]any{
		"name":     "测试主源",
		"url":      mockBase + "/sub.json",
		"activate": true,
	})
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("add source status=%d body=%s", resp.StatusCode, raw)
	}

	// 1. Liveness & latency probe (defaults to active source when url is empty).
	var probeRes TVBoxProbeResult
	resp, raw = doAdminReq(t, nil, http.MethodPost, srv.AdminURL()+"/admin/api/tvbox/probe", authHdr, map[string]any{})
	if resp.StatusCode != http.StatusOK || json.Unmarshal(raw, &probeRes) != nil {
		t.Fatalf("liveness probe status=%d body=%s", resp.StatusCode, raw)
	}
	if probeRes.TotalSites != 2 || probeRes.TestedSites != 2 || probeRes.OKSites != 1 || probeRes.FailedSites != 1 {
		t.Fatalf("unexpected liveness summary: %+v", probeRes)
	}
	if probeRes.Sites[0].Key != "ok_site" || !probeRes.Sites[0].OK || probeRes.Sites[0].CategoryCount != 3 {
		t.Fatalf("unexpected ok_site liveness result: %+v", probeRes.Sites[0])
	}
	if probeRes.Sites[1].Key != "bad_site" || probeRes.Sites[1].OK || probeRes.Sites[1].Error == "" {
		t.Fatalf("unexpected bad_site liveness result: %+v", probeRes.Sites[1])
	}

	// 2. Keyword search probe.
	var searchRes TVBoxProbeResult
	resp, raw = doAdminReq(t, nil, http.MethodPost, srv.AdminURL()+"/admin/api/tvbox/probe", authHdr, map[string]any{
		"url":     mockBase + "/sub.json",
		"keyword": "流浪地球",
	})
	if resp.StatusCode != http.StatusOK || json.Unmarshal(raw, &searchRes) != nil {
		t.Fatalf("search probe status=%d body=%s", resp.StatusCode, raw)
	}
	if searchRes.Keyword != "流浪地球" || searchRes.OKSites != 1 || searchRes.FailedSites != 1 {
		t.Fatalf("unexpected search probe summary: %+v", searchRes)
	}
	if searchRes.Sites[0].HitCount != 2 || !slices.Contains(searchRes.Sites[0].SampleHits, "流浪地球 第一部") {
		t.Fatalf("unexpected ok_site search hits: %+v", searchRes.Sites[0])
	}
	if searchRes.Sites[1].OK || searchRes.Sites[1].Error == "" {
		t.Fatalf("expected bad_site search error: %+v", searchRes.Sites[1])
	}
}

func TestAdminPluginInstallFromMDPURL(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Cleanup(func() { hub.UnregisterSource("urlplug") })

	var zipBuf bytes.Buffer
	zw := zip.NewWriter(&zipBuf)
	manifestRaw, err := json.Marshal(plugin.Manifest{
		ID:          "urlplug",
		Version:     "2.0.1",
		Name:        "URLPlug",
		Label:       "远程测试插件",
		Group:       plugin.GroupVODDrama,
		AccentColor: "#10B981",
		Entry:       "index.js",
		Capabilities: []string{
			plugin.CapHome,
			plugin.CapSearch,
		},
		Channels: []plugin.ChannelSpec{{ID: "home", Title: "首页", Kind: "shelves"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	for name, data := range map[string][]byte{
		"manifest.json": manifestRaw,
		"index.js":      []byte(`module.exports = {};`),
	} {
		fw, err := zw.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := fw.Write(data); err != nil {
			t.Fatal(err)
		}
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	mdpBytes := zipBuf.Bytes()

	pkgSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/urlplug.mdp" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/zip")
		_, _ = w.Write(mdpBytes)
	}))
	defer pkgSrv.Close()

	srv := startTestDaemon(t, func(c *Config) {
		c.AdminToken = "urlplug-token"
		c.HTTPClient = pkgSrv.Client()
	})
	authHdr := map[string]string{
		"Authorization": "Bearer urlplug-token",
		"Content-Type":  "application/json",
	}

	var installResp struct {
		OK     bool       `json:"ok"`
		Plugin PluginView `json:"plugin"`
	}
	resp, raw := doAdminReq(t, nil, http.MethodPost, srv.AdminURL()+"/admin/api/plugins", authHdr, map[string]string{
		"url": pkgSrv.URL + "/urlplug.mdp",
	})
	if resp.StatusCode != http.StatusOK || json.Unmarshal(raw, &installResp) != nil || !installResp.OK {
		t.Fatalf("POST /admin/api/plugins by URL status=%d body=%s", resp.StatusCode, raw)
	}
	if installResp.Plugin.ID != "urlplug" || installResp.Plugin.Version != "2.0.1" || installResp.Plugin.Label != "远程测试插件" {
		t.Fatalf("unexpected installed plugin: %+v", installResp.Plugin)
	}

	// Verify & delete cleanly.
	var rep plugin.VerifyReport
	resp, raw = doAdminReq(t, nil, http.MethodPost, srv.AdminURL()+"/admin/api/plugins/urlplug/verify", authHdr, map[string]bool{"probeNetwork": false})
	if resp.StatusCode != http.StatusOK || json.Unmarshal(raw, &rep) != nil || !rep.OK {
		t.Fatalf("verify urlplug status=%d body=%s", resp.StatusCode, raw)
	}
	resp, raw = doAdminReq(t, nil, http.MethodDelete, srv.AdminURL()+"/admin/api/plugins/urlplug", authHdr, "{}")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("delete urlplug status=%d body=%s", resp.StatusCode, raw)
	}
}

func seedRichBackupState(t *testing.T, srv *Server, suffix string) {
	t.Helper()
	authHdr := map[string]string{
		"Authorization": "Bearer " + srv.AdminToken(),
		"Content-Type":  "application/json",
	}

	// Settings
	resp, raw := doAdminReq(t, nil, http.MethodPut, srv.AdminURL()+"/admin/api/settings", authHdr, map[string]any{
		"serverName":   "Host-" + suffix,
		"proxyUrl":     "http://127.0.0.1:789" + suffix[:1],
		"tiktokRegion": "JP",
		"danmakuBlock": []string{"block-" + suffix},
		"tts": map[string]any{
			"provider": "openai",
			"apiUrl":   "http://192.168.1.9:5050/v1",
			"apiKey":   "secret-key-" + suffix,
			"model":    "tts-1",
			"voice":    "nova",
		},
	})
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("seed settings status=%d body=%s", resp.StatusCode, raw)
	}

	// TVBox subscription
	if _, _, err := srv.tvbox.store.AddSubscription("Sub-"+suffix, "https://example.com/"+suffix+".json"); err != nil {
		t.Fatalf("seed tvbox sub: %v", err)
	}

	// Live follows
	liveStore, err := livepkg.NewFollowStore(srv.liveFollowsPath())
	if err != nil {
		t.Fatalf("live store: %v", err)
	}
	if _, _, err := liveStore.Add(livepkg.Channel{
		Platform: "huya",
		RoomID:   "room-" + suffix,
		Name:     "Streamer-" + suffix,
	}); err != nil {
		t.Fatalf("seed live follow: %v", err)
	}

	// Fanqie shelf & custom sources
	fqStore, err := fq.NewStore(srv.fanqieDir(), nil)
	if err != nil {
		t.Fatalf("fq store: %v", err)
	}
	if _, err := fqStore.AddToShelf(fq.ShelfItem{
		SourceID: "fq",
		BookID:   "book-" + suffix,
		Title:    "Novel-" + suffix,
		Author:   "Author-" + suffix,
	}); err != nil {
		t.Fatalf("seed fq shelf: %v", err)
	}
	fqSrcStore, err := fq.NewSourceStore(srv.fanqieDir())
	if err != nil {
		t.Fatalf("fq source store: %v", err)
	}
	srcJSON, err := json.Marshal([]fq.BookSource{{
		ID:         "src-" + suffix,
		Name:       "Source-" + suffix,
		BaseURL:    "https://src-" + suffix + ".example.com",
		Enabled:    true,
		SearchURL:  "https://src-" + suffix + ".example.com/search?q={query}",
		SearchMode: fq.RuleModeJSON,
		Search: fq.SearchRule{
			List:   "items",
			BookID: "id",
			Title:  "title",
		},
	}})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := fqSrcStore.ImportJSON(srcJSON); err != nil {
		t.Fatalf("seed fq source: %v", err)
	}

	// Ximalaya subs
	xmRaw, err := json.MarshalIndent([]xm.Album{{ID: "xm-" + suffix, Title: "Album-" + suffix}}, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := writeAtomic0600(srv.ximalayaSubsPath(), xmRaw); err != nil {
		t.Fatalf("seed xm subs: %v", err)
	}

	// Plugin history & session (dongpian)
	histStore, err := plugin.NewHistoryStore(srv.pluginHistoryPath("dongpian"))
	if err != nil {
		t.Fatalf("plugin history store: %v", err)
	}
	histStore.Put(plugin.HistoryEntry{
		VariantID: "vid-" + suffix,
		Title:     "Show-" + suffix,
		UpdatedAt: time.Now().UTC(),
	})
	if err := histStore.Flush(); err != nil {
		t.Fatalf("flush plugin history: %v", err)
	}
	if err := writeAtomic0600(srv.pluginSessionPath("dongpian"), []byte(`{"cookie":"dp_tok_`+suffix+`"}`)); err != nil {
		t.Fatalf("seed plugin session: %v", err)
	}
}

func TestAdminBackupExportImportPreservesTokenAndMergesAdditively(t *testing.T) {
	t.Setenv("HOME", t.TempDir())

	srvA := startTestDaemon(t, func(c *Config) { c.AdminToken = "111111-token-A" })
	srvB := startTestDaemon(t, func(c *Config) { c.AdminToken = "222222-token-B" })

	seedRichBackupState(t, srvA, "1alpha")
	seedRichBackupState(t, srvB, "2beta")

	hdrA := map[string]string{"Authorization": "Bearer 111111-token-A", "Content-Type": "application/json"}
	hdrB := map[string]string{"Authorization": "Bearer 222222-token-B", "Content-Type": "application/json"}

	// Export from Server A.
	resp, exportedRaw := doAdminReq(t, nil, http.MethodGet, srvA.AdminURL()+"/admin/api/backup/export", hdrA, nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET /admin/api/backup/export status=%d body=%s", resp.StatusCode, exportedRaw)
	}
	if strings.Contains(string(exportedRaw), "111111-token-A") || strings.Contains(string(exportedRaw), "secret-key-1alpha") {
		t.Fatalf("exported backup leaked secret token/key: %s", string(exportedRaw))
	}

	// Tamper exported settings with machine-local fields to verify import strips/ignores them.
	var archive BackupArchive
	if err := json.Unmarshal(exportedRaw, &archive); err != nil {
		t.Fatalf("unmarshal archive: %v", err)
	}
	var setMap map[string]any
	if err := json.Unmarshal(archive.Settings, &setMap); err != nil {
		t.Fatalf("unmarshal archive.Settings: %v", err)
	}
	setMap["adminToken"] = "hijacked-token"
	setMap["adminAddr"] = "0.0.0.0:9999"
	setMap["companionPort"] = 9998
	setMap["proxyUrl"] = "http://10.9.9.9:1111"
	archive.Settings, _ = json.Marshal(setMap)

	// Import into Server B.
	var impResp struct {
		OK       bool     `json:"ok"`
		Restored []string `json:"restored"`
	}
	resp, raw := doAdminReq(t, nil, http.MethodPost, srvB.AdminURL()+"/admin/api/backup/import", hdrB, archive)
	if resp.StatusCode != http.StatusOK || json.Unmarshal(raw, &impResp) != nil || !impResp.OK {
		t.Fatalf("POST /admin/api/backup/import status=%d body=%s", resp.StatusCode, raw)
	}

	// Admin token & local proxyUrl on Server B MUST remain intact.
	if srvB.AdminToken() != "222222-token-B" {
		t.Fatalf("Server B admin token changed: %q", srvB.AdminToken())
	}
	resp, raw = doAdminReq(t, nil, http.MethodGet, srvB.AdminURL()+"/admin/api/settings", hdrB, nil)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("Server B auth broken after import: status=%d body=%s", resp.StatusCode, raw)
	}
	var bSettings SettingsView
	if err := json.Unmarshal(raw, &bSettings); err != nil {
		t.Fatal(err)
	}
	if bSettings.ProxyURL != "http://127.0.0.1:7892" {
		t.Fatalf("Server B proxyUrl overwritten: got %q, want http://127.0.0.1:7892", bSettings.ProxyURL)
	}
	if !bSettings.TTS.APIKeySet {
		t.Fatal("Server B existing TTS API key was wiped by backup import")
	}
	if !slices.Contains(bSettings.DanmakuBlock, "block-1alpha") || !slices.Contains(bSettings.DanmakuBlock, "block-2beta") {
		t.Fatalf("danmakuBlock not merged additively: %v", bSettings.DanmakuBlock)
	}

	// Verify additive merge across TVBox, live follows, fanqie shelf & sources, ximalaya subs, plugin history.
	tvState := srvB.tvbox.store.LoadState()
	if len(tvState.Subscriptions) != 2 {
		t.Fatalf("TVBox subscriptions not merged additively: %+v", tvState.Subscriptions)
	}
	liveStore, _ := livepkg.NewFollowStore(srvB.liveFollowsPath())
	if len(liveStore.List()) != 2 {
		t.Fatalf("live follows not merged additively: %+v", liveStore.List())
	}
	fqStore, _ := fq.NewStore(srvB.fanqieDir(), nil)
	if len(fqStore.ListShelf()) != 2 {
		t.Fatalf("fanqie shelf not merged additively: %+v", fqStore.ListShelf())
	}
	fqSrcStore, _ := fq.NewSourceStore(srvB.fanqieDir())
	if len(fqSrcStore.List()) != 2 {
		t.Fatalf("fanqie sources not merged additively: %+v", fqSrcStore.List())
	}
	xmRaw, _ := os.ReadFile(srvB.ximalayaSubsPath())
	var xmList []xm.Album
	_ = json.Unmarshal(xmRaw, &xmList)
	if len(xmList) != 2 {
		t.Fatalf("ximalaya subs not merged additively: %+v", xmList)
	}
	histStore, _ := plugin.NewHistoryStore(srvB.pluginHistoryPath("dongpian"))
	if len(histStore.List()) != 2 {
		t.Fatalf("plugin history not merged additively: %+v", histStore.List())
	}
}

func newMockWebDAVServer(t *testing.T, wantUser, wantPass string) (*httptest.Server, func() map[string][]byte) {
	t.Helper()
	var mu sync.Mutex
	dirs := map[string]bool{"/": true, "/dav/": true}
	files := map[string][]byte{}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		u, p, ok := r.BasicAuth()
		if !ok || u != wantUser || p != wantPass {
			w.Header().Set("WWW-Authenticate", `Basic realm="dav"`)
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		clean := path.Clean(r.URL.Path)
		if strings.HasSuffix(r.URL.Path, "/") && !strings.HasSuffix(clean, "/") {
			clean += "/"
		}
		mu.Lock()
		defer mu.Unlock()

		switch r.Method {
		case "PROPFIND":
			dirKey := clean
			if !strings.HasSuffix(dirKey, "/") {
				dirKey += "/"
			}
			if !dirs[dirKey] {
				http.NotFound(w, r)
				return
			}
			w.Header().Set("Content-Type", "application/xml; charset=utf-8")
			w.WriteHeader(http.StatusMultiStatus)
			_, _ = w.Write([]byte(`<?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>` + dirKey + `</d:href></d:response></d:multistatus>`))
		case "MKCOL":
			dirKey := clean
			if !strings.HasSuffix(dirKey, "/") {
				dirKey += "/"
			}
			parent := path.Dir(strings.TrimSuffix(dirKey, "/"))
			if !strings.HasSuffix(parent, "/") {
				parent += "/"
			}
			if !dirs[parent] {
				http.Error(w, "parent missing", http.StatusConflict)
				return
			}
			if dirs[dirKey] {
				http.Error(w, "exists", http.StatusMethodNotAllowed)
				return
			}
			dirs[dirKey] = true
			w.WriteHeader(http.StatusCreated)
		case http.MethodPut:
			parent := path.Dir(clean)
			if !strings.HasSuffix(parent, "/") {
				parent += "/"
			}
			if !dirs[parent] {
				http.Error(w, "parent missing", http.StatusConflict)
				return
			}
			body, _ := io.ReadAll(r.Body)
			files[clean] = body
			w.WriteHeader(http.StatusCreated)
		case http.MethodGet:
			data, exists := files[clean]
			if !exists {
				http.NotFound(w, r)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(data)
		case http.MethodDelete:
			delete(files, clean)
			w.WriteHeader(http.StatusNoContent)
		default:
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		}
	}))
	t.Cleanup(srv.Close)

	snapshot := func() map[string][]byte {
		mu.Lock()
		defer mu.Unlock()
		cp := make(map[string][]byte, len(files))
		for k, v := range files {
			cp[k] = append([]byte(nil), v...)
		}
		return cp
	}
	return srv, snapshot
}

func TestAdminWebDAVConfigTestPushAndPull(t *testing.T) {
	t.Setenv("HOME", t.TempDir())

	davSrv, snap := newMockWebDAVServer(t, "alice", "app-pass-123")

	srvA := startTestDaemon(t, func(c *Config) {
		c.AdminToken = "dav-token-A"
		c.HTTPClient = davSrv.Client()
	})
	srvB := startTestDaemon(t, func(c *Config) {
		c.AdminToken = "dav-token-B"
		c.HTTPClient = davSrv.Client()
	})

	seedRichBackupState(t, srvA, "1cloud")
	seedRichBackupState(t, srvB, "2local")

	hdrA := map[string]string{"Authorization": "Bearer dav-token-A", "Content-Type": "application/json"}
	hdrB := map[string]string{"Authorization": "Bearer dav-token-B", "Content-Type": "application/json"}

	// 1. PUT /admin/api/webdav saves webdav.json and masks password on GET.
	davCfg := map[string]string{
		"url":      davSrv.URL + "/dav/MyDouyin/",
		"dir":      "nas-home",
		"user":     "alice",
		"password": "app-pass-123",
	}
	var view WebDAVConfigView
	resp, raw := doAdminReq(t, nil, http.MethodPut, srvA.AdminURL()+"/admin/api/webdav", hdrA, davCfg)
	if resp.StatusCode != http.StatusOK || json.Unmarshal(raw, &view) != nil || !view.PasswordSet {
		t.Fatalf("PUT /admin/api/webdav status=%d body=%s", resp.StatusCode, raw)
	}
	if strings.Contains(string(raw), "app-pass-123") {
		t.Fatalf("PUT /admin/api/webdav leaked password: %s", string(raw))
	}
	if _, err := os.Stat(filepath.Join(srvA.dataDir, "Douyin", "webdav.json")); err != nil {
		t.Fatalf("expected Douyin/webdav.json: %v", err)
	}

	// Updating without password preserves saved password.
	resp, raw = doAdminReq(t, nil, http.MethodPut, srvA.AdminURL()+"/admin/api/webdav", hdrA, map[string]string{
		"url":  davSrv.URL + "/dav/MyDouyin/",
		"dir":  "nas-home",
		"user": "alice",
	})
	if resp.StatusCode != http.StatusOK || json.Unmarshal(raw, &view) != nil || !view.PasswordSet {
		t.Fatalf("PUT preserve password status=%d body=%s", resp.StatusCode, raw)
	}
	resp, raw = doAdminReq(t, nil, http.MethodGet, srvA.AdminURL()+"/admin/api/webdav", hdrA, nil)
	if resp.StatusCode != http.StatusOK || strings.Contains(string(raw), "app-pass-123") {
		t.Fatalf("GET /admin/api/webdav status=%d body=%s", resp.StatusCode, raw)
	}

	// 2. POST /admin/api/webdav/test creates folders via MKCOL and cleans up probe file.
	resp, raw = doAdminReq(t, nil, http.MethodPost, srvA.AdminURL()+"/admin/api/webdav/test", hdrA, map[string]any{})
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /admin/api/webdav/test status=%d body=%s", resp.StatusCode, raw)
	}
	if _, probeLeft := snap()["/dav/MyDouyin/nas-home/mydouyin-test.json"]; probeLeft {
		t.Fatal("webdav probe file was not deleted after test")
	}

	// 3. POST /admin/api/webdav/push uploads all PC-compatible remote filenames.
	var pushResp struct {
		OK    bool     `json:"ok"`
		Files []string `json:"files"`
	}
	resp, raw = doAdminReq(t, nil, http.MethodPost, srvA.AdminURL()+"/admin/api/webdav/push", hdrA, map[string]any{})
	if resp.StatusCode != http.StatusOK || json.Unmarshal(raw, &pushResp) != nil || !pushResp.OK {
		t.Fatalf("POST /admin/api/webdav/push status=%d body=%s", resp.StatusCode, raw)
	}
	files := snap()
	wantRemoteFiles := []string{
		"/dav/MyDouyin/nas-home/mydouyin-settings.json",
		"/dav/MyDouyin/nas-home/mydouyin-tvbox-state.json",
		"/dav/MyDouyin/nas-home/mydouyin-fanqie-shelf.json",
		"/dav/MyDouyin/nas-home/mydouyin-fanqie-sources.json",
		"/dav/MyDouyin/nas-home/mydouyin-live-follows.json",
		"/dav/MyDouyin/nas-home/mydouyin-ximalaya-subs.json",
		"/dav/MyDouyin/nas-home/mydouyin-plugins-index.json",
		"/dav/MyDouyin/nas-home/mydouyin-dongpian-history.json",
		"/dav/MyDouyin/nas-home/mydouyin-dongpian-session.json",
	}
	for _, remotePath := range wantRemoteFiles {
		if len(files[remotePath]) == 0 {
			t.Errorf("missing expected WebDAV file %s", remotePath)
		}
	}
	var env settingsBackupEnvelope
	if err := json.Unmarshal(files["/dav/MyDouyin/nas-home/mydouyin-settings.json"], &env); err != nil || env.Format != "mydouyin-settings" {
		t.Fatalf("mydouyin-settings.json not PC-compatible envelope: err=%v env=%+v", err, env)
	}

	// 4. POST /admin/api/webdav/pull on Server B merges everything without wiping local records.
	resp, raw = doAdminReq(t, nil, http.MethodPut, srvB.AdminURL()+"/admin/api/webdav", hdrB, davCfg)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("PUT webdav on B status=%d body=%s", resp.StatusCode, raw)
	}
	var pullResp struct {
		OK       bool     `json:"ok"`
		Restored []string `json:"restored"`
	}
	resp, raw = doAdminReq(t, nil, http.MethodPost, srvB.AdminURL()+"/admin/api/webdav/pull", hdrB, map[string]any{})
	if resp.StatusCode != http.StatusOK || json.Unmarshal(raw, &pullResp) != nil || !pullResp.OK {
		t.Fatalf("POST /admin/api/webdav/pull status=%d body=%s", resp.StatusCode, raw)
	}
	if len(srvB.tvbox.store.LoadState().Subscriptions) != 2 {
		t.Fatalf("Server B TVBox subs after WebDAV pull: %+v", srvB.tvbox.store.LoadState().Subscriptions)
	}
	fqStore, _ := fq.NewStore(srvB.fanqieDir(), nil)
	if len(fqStore.ListShelf()) != 2 {
		t.Fatalf("Server B fanqie shelf after WebDAV pull: %+v", fqStore.ListShelf())
	}
	liveStore, _ := livepkg.NewFollowStore(srvB.liveFollowsPath())
	if len(liveStore.List()) != 2 {
		t.Fatalf("Server B live follows after WebDAV pull: %+v", liveStore.List())
	}

	// 5. Status payload exposes lanAddrDetails alongside lanAddrs.
	var st StatusView
	resp, raw = doAdminReq(t, nil, http.MethodGet, srvB.AdminURL()+"/admin/api/status", hdrB, nil)
	if resp.StatusCode != http.StatusOK || json.Unmarshal(raw, &st) != nil {
		t.Fatalf("GET /admin/api/status status=%d body=%s", resp.StatusCode, raw)
	}
	if st.LANAddrDetails == nil {
		t.Fatal("StatusView.LANAddrDetails should be non-nil JSON array")
	}
}
