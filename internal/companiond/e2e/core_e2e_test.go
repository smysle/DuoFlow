package e2e_test

import (
	"bytes"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"

	"douyin/internal/companiond"
	"douyin/internal/companiond/webui"
	"douyin/internal/core"
)

// TestHeadlessCompanionWebUIAndAndroidTVCoreEndToEnd proves the full #416 loop:
// WebUI HTML shell -> Admin login cookie -> settings, TVBox subscription, and
// platform Cookie imports -> 6-digit pairing code -> real Android TV core.Start
// pairing over X25519/AES-GCM, syncing config + sessions + watch history.
func TestHeadlessCompanionWebUIAndAndroidTVCoreEndToEnd(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())
	t.Setenv("XDG_CACHE_HOME", t.TempDir())

	// Local mock TVBox subscription endpoint.
	tvboxRepo := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		_, _ = w.Write([]byte(`{
			"sites": [
				{"key": "cms1", "name": "测试资源站", "type": 1, "api": "https://cms.example.invalid/api.php/provide/vod/"}
			]
		}`))
	}))
	defer tvboxRepo.Close()

	nasDir := t.TempDir()
	daemon, err := companiond.New(companiond.Config{
		DataDir:       nasDir,
		ServerName:    "飞牛 NAS 伴侣",
		EphemeralPort: true,
		AdminAddr:     "127.0.0.1:0",
		AdminToken:    "nas-admin-token-416",
		WebUI:         webui.Handler(),
		Logger:        log.New(io.Discard, "", 0),
	})
	if err != nil {
		t.Fatalf("companiond.New: %v", err)
	}
	if err := daemon.Start(); err != nil {
		t.Fatalf("daemon.Start: %v", err)
	}
	defer daemon.Close()

	adminBase := "http://" + daemon.AdminAddr()
	jar, _ := cookiejar.New(nil)
	adminClient := &http.Client{Jar: jar, Timeout: 10 * time.Second}

	// 1. Verify embedded WebUI HTML is served at GET /.
	resp, err := adminClient.Get(adminBase + "/")
	if err != nil {
		t.Fatalf("GET WebUI /: %v", err)
	}
	htmlBytes, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !strings.Contains(string(htmlBytes), "/admin/api/pair/code") {
		t.Fatalf("unexpected WebUI response: status=%d len=%d", resp.StatusCode, len(htmlBytes))
	}

	adminJSON := func(method, path string, reqBody any, out any) {
		t.Helper()
		var bodyReader io.Reader
		if reqBody != nil {
			b, err := json.Marshal(reqBody)
			if err != nil {
				t.Fatalf("marshal %s: %v", path, err)
			}
			bodyReader = bytes.NewReader(b)
		}
		req, err := http.NewRequest(method, adminBase+path, bodyReader)
		if err != nil {
			t.Fatalf("new request %s: %v", path, err)
		}
		if method != http.MethodGet && method != http.MethodHead {
			req.Header.Set("Content-Type", "application/json")
		}
		res, err := adminClient.Do(req)
		if err != nil {
			t.Fatalf("%s %s: %v", method, path, err)
		}
		raw, _ := io.ReadAll(res.Body)
		res.Body.Close()
		if res.StatusCode != http.StatusOK {
			t.Fatalf("%s %s status=%d body=%s", method, path, res.StatusCode, string(raw))
		}
		if out != nil && len(raw) > 0 {
			if err := json.Unmarshal(raw, out); err != nil {
				t.Fatalf("unmarshal %s %s: %v (%s)", method, path, err, string(raw))
			}
		}
	}

	// 2. Sign in to Admin WebUI via session cookie and configure NAS state.
	adminJSON(http.MethodPost, "/admin/api/login", map[string]any{"token": "nas-admin-token-416"}, nil)
	adminJSON(http.MethodPut, "/admin/api/settings", map[string]any{
		"serverName":   "飞牛 NAS 伴侣",
		"tiktokRegion": "JP",
		"danmakuBlock": []string{"剧透屏蔽词"},
		"tts": map[string]any{
			"provider": "openai",
			"apiUrl":   "https://tts.example.invalid/v1",
			"apiKey":   "sk-tts-secret",
			"model":    "tts-1",
			"voice":    "nova",
		},
	}, nil)
	adminJSON(http.MethodPost, "/admin/api/tvbox/sources", map[string]any{
		"name":     "家庭影视源",
		"url":      tvboxRepo.URL + "/config.json",
		"activate": true,
	}, nil)
	adminJSON(http.MethodPost, "/admin/api/accounts/douyin/cookie", map[string]any{
		"cookie": "sessionid=dy_sess_416; sid_guard=dy_guard_416; uid_tt=dy_uid_416",
	}, nil)
	adminJSON(http.MethodPost, "/admin/api/accounts/fanqie/cookie", map[string]any{
		"cookie": "sessionid=fq_sess_416; uid_tt=fq_uid_416",
	}, nil)

	var pairResp struct {
		Code string `json:"code"`
	}
	adminJSON(http.MethodPost, "/admin/api/pair/code", map[string]any{}, &pairResp)
	if len(pairResp.Code) != 6 {
		t.Fatalf("expected 6-digit pairing code, got %q", pairResp.Code)
	}

	// 3. Start a real Android TV core and pair with the headless companion daemon.
	tvDataDir := t.TempDir()
	tvCacheDir := t.TempDir()
	tvCore, err := core.Start(tvDataDir, tvCacheDir, core.Config{
		DeviceID:   "tv-living-416",
		DeviceName: "客厅大电视",
		AppVersion: "0.3.0-tv",
	})
	if err != nil {
		t.Fatalf("core.Start: %v", err)
	}
	defer tvCore.Stop()

	tvInfo := tvCore.Info()
	tvClient := &http.Client{Timeout: 10 * time.Second}
	tvAPI := func(method, path string, reqBody any, out any) {
		t.Helper()
		var bodyReader io.Reader
		if reqBody != nil {
			b, _ := json.Marshal(reqBody)
			bodyReader = bytes.NewReader(b)
		}
		req, err := http.NewRequest(method, tvInfo.APIBaseURL+path, bodyReader)
		if err != nil {
			t.Fatalf("tv new request %s: %v", path, err)
		}
		req.Header.Set("Authorization", "Bearer "+tvInfo.Token)
		if bodyReader != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		res, err := tvClient.Do(req)
		if err != nil {
			t.Fatalf("tv %s %s: %v", method, path, err)
		}
		raw, _ := io.ReadAll(res.Body)
		res.Body.Close()
		if res.StatusCode != http.StatusOK {
			t.Fatalf("tv %s %s status=%d body=%s", method, path, res.StatusCode, string(raw))
		}
		if out != nil && len(raw) > 0 {
			if err := json.Unmarshal(raw, out); err != nil {
				t.Fatalf("tv unmarshal %s: %v (%s)", path, err, string(raw))
			}
		}
	}

	tvAPI(http.MethodPost, "/api/v1/companion/pair", map[string]any{
		"host": "127.0.0.1",
		"port": daemon.CompanionPort(),
		"code": pairResp.Code,
	}, nil)

	// Record a watch history entry on TV, then explicitly run companion sync.
	tvAPI(http.MethodPost, "/api/v1/play/progress", map[string]any{
		"source":      "hongguo",
		"id":          "series-416",
		"episode":     3,
		"title":       "测试短剧",
		"author":      "红果",
		"positionSec": 45,
		"durationSec": 120,
	}, nil)

	var syncRes struct {
		Files   int `json:"files"`
		History int `json:"history"`
	}
	tvAPI(http.MethodPost, "/api/v1/companion/sync", map[string]any{}, &syncRes)
	if syncRes.Files < 3 || syncRes.History < 1 {
		t.Fatalf("unexpected sync result: %+v", syncRes)
	}

	// Verify TV imported settings (tiktokRegion & danmakuBlock).
	var tvSettings struct {
		TikTokRegion string   `json:"tiktokRegion"`
		DanmakuBlock []string `json:"danmakuBlock"`
	}
	tvAPI(http.MethodGet, "/api/v1/settings", nil, &tvSettings)
	if tvSettings.TikTokRegion != "JP" || !slices.Contains(tvSettings.DanmakuBlock, "剧透屏蔽词") {
		t.Fatalf("TV settings did not sync from headless companion: %+v", tvSettings)
	}

	// Verify TV imported TVBox subscription source.
	var tvSources struct {
		ActiveSubID   string `json:"activeSubId"`
		Subscriptions []struct {
			ID   string `json:"id"`
			Name string `json:"name"`
			URL  string `json:"url"`
		} `json:"subscriptions"`
	}
	tvAPI(http.MethodGet, "/api/v1/tvbox/sources", nil, &tvSources)
	foundSource := false
	for _, src := range tvSources.Subscriptions {
		if src.URL == tvboxRepo.URL+"/config.json" && src.ID == tvSources.ActiveSubID {
			foundSource = true
		}
	}
	if !foundSource {
		t.Fatalf("TV did not sync active TVBox source from headless companion: %+v", tvSources)
	}

	// Verify TV auth status sees imported Douyin & Fanqie sessions.
	var authSt struct {
		Modes map[string]struct {
			SignedIn bool `json:"signedIn"`
		} `json:"modes"`
	}
	tvAPI(http.MethodGet, "/api/v1/auth/status", nil, &authSt)
	if !authSt.Modes["douyin"].SignedIn || !authSt.Modes["fanqie"].SignedIn {
		t.Fatalf("expected douyin and fanqie signedIn on TV after companion sync, got %+v", authSt.Modes)
	}

	// Verify NAS Admin status reflects the paired TV and synced watch history,
	// and advertises only truthful headless capabilities (no web-eval / yt-sign).
	var nasStatus companiond.StatusView
	adminJSON(http.MethodGet, "/admin/api/status", nil, &nasStatus)
	if len(nasStatus.Devices) != 1 || nasStatus.Devices[0].ID != "tv-living-416" || nasStatus.HistoryCount < 1 {
		t.Fatalf("NAS status missing paired TV or synced history: %+v", nasStatus)
	}
	if slices.Contains(nasStatus.Capabilities, "web-eval") || slices.Contains(nasStatus.Capabilities, "yt-sign") {
		t.Fatalf("headless companion must not advertise browser-only capabilities: %+v", nasStatus.Capabilities)
	}
}
