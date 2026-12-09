package app

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	"douyin/internal/companion"
	"douyin/internal/dy"
	"douyin/internal/fq"
	"douyin/internal/tiktok"
	"douyin/internal/tvbox"
)

// Turning on 客厅伴侣服务 serves a TV that pairs by the code shown: it gets
// this machine's sign-ins, and the setting is saved.
func TestCompanionServiceServesAPairedTV(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", home)
	root, err := os.UserConfigDir()
	if err != nil {
		t.Fatal(err)
	}
	sess := filepath.Join(root, "Douyin", "bilibili-session.json")
	if err := os.MkdirAll(filepath.Dir(sess), 0o700); err != nil {
		t.Fatal(err)
	}
	os.WriteFile(sess, []byte(`{"SESSDATA":"desk"}`), 0o600)

	a := &app{settingsFile: filepath.Join(root, "Douyin", "settings.json")}
	a.setCompanion(true, false)
	defer a.setCompanion(false, false)
	if a.comp.srv == nil || !a.current().Companion {
		t.Fatalf("service not on: %q", a.comp.err)
	}
	code, _ := a.comp.srv.NewCode()
	tv := companion.NewClient(filepath.Join(t.TempDir(), "pair.json"), "tv-1", "客厅电视")
	ctx := context.Background()
	if _, err := tv.Pair(ctx, "127.0.0.1", a.comp.srv.Port(), code); err != nil {
		t.Fatal(err)
	}
	exp, err := tv.Export(ctx, companion.PartSessions)
	if err != nil {
		t.Fatal(err)
	}
	if len(exp.Files) != 1 || exp.Files[0].Path != "Douyin/bilibili-session.json" || string(exp.Files[0].Data) != `{"SESSDATA":"desk"}` {
		t.Fatalf("export = %+v", exp.Files)
	}
	a.setCompanion(false, false)
	if a.comp.srv != nil || a.current().Companion {
		t.Fatal("service still on")
	}
}

func TestTVSendToLivingRoomEpisode(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name                                string
		count, epIdx, wantNumber, wantIndex int
	}{
		{"movie", 1, 0, 1, 0},
		{"series first", 3, 0, 1, 0},
		{"series last", 3, 2, 3, 2},
		{"unknown episode", 1, -1, 0, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			tp := &tvPlayer{
				site:   tvbox.Site{Key: "cms"},
				vod:    tvbox.Vod{ID: "42"},
				detail: tvbox.VodDetail{Routes: []tvbox.PlayRoute{{Episodes: make([]tvbox.Episode, tc.count)}}},
				epIdx:  tc.epIdx,
				resume: 42 * time.Second,
			}
			var a app
			var h companion.Handoff
			a.tvSendToLivingRoom(tp, func(sent companion.Handoff) int {
				h = sent
				return 1
			})
			if h.Item.Episode != tc.wantNumber || h.Episode != tc.wantIndex || h.Item.Progress != 42*time.Second || h.PositionSec != 42 {
				t.Fatalf("handoff = %+v, want item episode %d and playback index %d at 42s", h, tc.wantNumber, tc.wantIndex)
			}
		})
	}
}

func TestCompanionAddressNote(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name  string
		addrs []string
		port  int
		want  string
	}{
		{"single LAN IP", []string{"192.168.31.88"}, 54321, "地址 192.168.31.88:54321"},
		{"multiple capped at 3", []string{"192.168.31.88", "10.0.0.5", "172.16.1.9", "172.16.2.9"}, 54321, "地址 192.168.31.88:54321 / 10.0.0.5:54321 / 172.16.1.9:54321"},
		{"fallback to port when no LAN IP", nil, 54321, "端口 54321"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := companionAddressNote(tc.addrs, tc.port); got != tc.want {
				t.Fatalf("companionAddressNote(%v, %d) = %q, want %q", tc.addrs, tc.port, got, tc.want)
			}
		})
	}
}

func TestCompanionExportIncludesFanqieSessionAndShelf(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", home)
	root, err := os.UserConfigDir()
	if err != nil {
		t.Fatal(err)
	}

	shelfPath := filepath.Join(root, "Douyin", "fanqie", "fanqie-shelf.json")
	if err := os.MkdirAll(filepath.Dir(shelfPath), 0o700); err != nil {
		t.Fatal(err)
	}
	wantShelf := `{"version":1,"items":[{"book_id":"7100000001","source_id":"fanqie","title":"桌面书架书","in_shelf":true}]}`
	if err := os.WriteFile(shelfPath, []byte(wantShelf), 0o600); err != nil {
		t.Fatal(err)
	}

	wantSession := `{"cookies":{"sessionid":"desk-fq-sess"},"user_id":"42","nickname":"桌面番茄"}`
	oldFn := companionFanqieSessionFn
	companionFanqieSessionFn = func() (string, error) { return wantSession, nil }
	t.Cleanup(func() { companionFanqieSessionFn = oldFn })

	exp, err := companionExport(context.Background(), []string{companion.PartConfig, companion.PartSessions})
	if err != nil {
		t.Fatalf("companionExport: %v", err)
	}
	files := make(map[string][]byte, len(exp.Files))
	for _, f := range exp.Files {
		files[f.Path] = f.Data
	}
	if string(files["Douyin/fanqie/fanqie-shelf.json"]) != wantShelf {
		t.Fatalf("exported shelf = %q, want %q", string(files["Douyin/fanqie/fanqie-shelf.json"]), wantShelf)
	}
	sessData, ok := files[companionFanqieSessionPath]
	if !ok {
		t.Fatalf("missing %s in export: %v", companionFanqieSessionPath, exp.Files)
	}
	// Verify exported session bytes are directly readable by TV's fq.FileSecretStore & AuthManager.
	tvSessPath := filepath.Join(t.TempDir(), "fanqie-session.json")
	if err := os.WriteFile(tvSessPath, sessData, 0o600); err != nil {
		t.Fatal(err)
	}
	am, err := fq.NewAuthManager(fq.NewFileSecretStore(tvSessPath), nil, nil, "", "", nil)
	if err != nil {
		t.Fatalf("NewAuthManager from exported session: %v", err)
	}
	st := am.Status()
	if !st.Authenticated || st.Nickname != "桌面番茄" || st.UserID != "42" {
		t.Fatalf("restored auth status = %+v", st)
	}
}

func TestCompanionServiceRebindsStablePortAcrossToggle(t *testing.T) {
	ln, err := net.Listen("tcp", ":0")
	if err != nil {
		t.Fatal(err)
	}
	wantPort := ln.Addr().(*net.TCPAddr).Port
	ln.Close()

	dir := t.TempDir()
	a := &app{settingsFile: filepath.Join(dir, "settings.json")}
	t.Setenv("MYDOUYIN_COMPANION_PORT", strconv.Itoa(wantPort))
	a.setCompanion(true, false)
	if a.comp.srv == nil {
		t.Fatalf("first start failed: %q", a.comp.err)
	}
	if got := a.comp.srv.Port(); got != wantPort {
		a.setCompanion(false, false)
		t.Fatalf("first start port = %d, want %d", got, wantPort)
	}
	a.setCompanion(false, false)

	// Without env override, toggling back on must rebind the persisted port from companion.json.
	t.Setenv("MYDOUYIN_COMPANION_PORT", "")
	a.setCompanion(true, false)
	defer a.setCompanion(false, false)
	if a.comp.srv == nil {
		t.Fatalf("second start failed: %q", a.comp.err)
	}
	if got := a.comp.srv.Port(); got != wantPort {
		t.Fatalf("restarted port = %d, want persisted %d", got, wantPort)
	}
}

func TestCompanionExportIncludesProtectedTikTokCookies(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", home)
	t.Setenv("APPDATA", home)
	root, err := os.UserConfigDir()
	if err != nil {
		t.Fatal(err)
	}

	restoreProt := tiktok.SetDefaultCookieProtectorForTest(appTestCookieProtector{key: 0x55})
	defer restoreProt()

	ttClient, err := tiktok.New()
	if err != nil {
		t.Fatalf("tiktok.New: %v", err)
	}
	wantCookies := []dy.Cookie{
		{Name: "sessionid", Value: "desk_tt_sess_secret", Domain: ".tiktok.com", Path: "/", HTTPOnly: true, Secure: true},
		{Name: "tt_chain_token", Value: "desk_tt_chain", Domain: ".tiktok.com", Path: "/", HTTPOnly: true, Secure: true},
	}
	if err := ttClient.SaveCookies(wantCookies); err != nil {
		t.Fatalf("SaveCookies: %v", err)
	}

	// Verify desktop disk has ONLY encrypted cookies.dpapi, never plaintext cookies.json.
	dpapiPath := filepath.Join(root, "TikTok", "cookies.dpapi")
	sealed, err := os.ReadFile(dpapiPath)
	if err != nil {
		t.Fatalf("missing cookies.dpapi: %v", err)
	}
	if bytes.Contains(sealed, []byte("desk_tt_sess_secret")) {
		t.Fatal("cookies.dpapi contains plaintext sessionid")
	}
	plainPath := filepath.Join(root, "TikTok", "cookies.json")
	if _, err := os.Stat(plainPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected no plaintext TikTok/cookies.json on disk, stat err = %v", err)
	}

	// Pair a TV client with the desktop Companion server and request PartSessions.
	a := &app{settingsFile: filepath.Join(root, "Douyin", "settings.json")}
	a.setCompanion(true, false)
	defer a.setCompanion(false, false)
	if a.comp.srv == nil {
		t.Fatalf("companion service failed to start: %q", a.comp.err)
	}
	code, _ := a.comp.srv.NewCode()
	tv := companion.NewClient(filepath.Join(t.TempDir(), "pair.json"), "tv-tt", "客厅电视")
	ctx := context.Background()
	if _, err := tv.Pair(ctx, "127.0.0.1", a.comp.srv.Port(), code); err != nil {
		t.Fatalf("tv.Pair: %v", err)
	}
	exp, err := tv.Export(ctx, companion.PartSessions)
	if err != nil {
		t.Fatalf("tv.Export: %v", err)
	}

	var ttData []byte
	for _, f := range exp.Files {
		if f.Path == companionTikTokCookiesPath {
			ttData = f.Data
			break
		}
	}
	if len(ttData) == 0 {
		t.Fatalf("paired TV export missing %s: %+v", companionTikTokCookiesPath, exp.Files)
	}
	var gotCookies []dy.Cookie
	if err := json.Unmarshal(ttData, &gotCookies); err != nil {
		t.Fatalf("unmarshal exported TikTok cookies: %v", err)
	}
	if !tiktok.LoggedIn(gotCookies) || len(gotCookies) != 2 || gotCookies[0].Value != "desk_tt_sess_secret" || gotCookies[1].Value != "desk_tt_chain" {
		t.Fatalf("exported TikTok cookies = %+v", gotCookies)
	}

	// Exporting to TV must never write plaintext cookies.json to desktop disk.
	if _, err := os.Stat(plainPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("companion export created plaintext TikTok/cookies.json on disk: stat err = %v", err)
	}
}
