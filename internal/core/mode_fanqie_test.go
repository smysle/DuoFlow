package core

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"douyin/internal/companion"
	"douyin/internal/fq"
)

// fakeFanqie serves a two-chapter book the way fanqienovel.com's web pages
// do; the app channel finds nothing there and falls back to them.
func fakeFanqie(t *testing.T, book string, chapters map[string][]string, order []string) {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/reader/directory/detail" {
			var list []map[string]any
			for i, id := range order {
				list = append(list, map[string]any{"itemId": id, "title": fmt.Sprintf("第%d章", i+1), "needPay": 0})
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": map[string]any{"chapterListWithVolume": [][]map[string]any{list}}})
			return
		}
		id := strings.TrimPrefix(r.URL.Path, "/reader/")
		paras, ok := chapters[id]
		if !ok {
			http.NotFound(w, r)
			return
		}
		raw, _ := json.Marshal(map[string]any{"reader": map[string]any{"chapterData": map[string]any{
			"bookId": book, "itemId": id, "bookName": "四季", "title": id, "content": "<p>" + strings.Join(paras, "</p><p>") + "</p>",
		}}})
		fmt.Fprintf(w, `<html><script>window.__INITIAL_STATE__=%s;</script></html>`, raw)
	}))
	t.Cleanup(srv.Close)
	old := newFQService
	newFQService = func(cfg fq.Config) (*fq.Service, error) {
		cfg.DisableOHG = true
		cfg.QPS, cfg.Burst = 100, 100
		cfg.WebBaseURL, cfg.SearchBaseURL, cfg.AppAPIOrigin, cfg.AppRegisterOrigin = srv.URL, srv.URL, srv.URL, srv.URL
		cfg.HTTPClient = srv.Client()
		return fq.NewService(cfg)
	}
	t.Cleanup(func() { newFQService = old })
}

func TestFanqieReaderResumesWhereItWasLeft(t *testing.T) {
	const book, ch1, ch2 = "7200000000000000001", "7200000000000000101", "7200000000000000102"
	fakeFanqie(t, book, map[string][]string{ch1: {"起风了。", "天黑了。"}, ch2: {"一", "二", "三", "四"}}, []string{ch1, ch2})
	c := startCore(t, Config{})

	var first ReadChapter
	if st := call(t, c, "GET", "/api/v1/fanqie/chapter?book="+book, nil, &first); st != http.StatusOK {
		t.Fatalf("first chapter: status %d", st)
	}
	if first.ItemID != ch1 || first.Index != 0 || first.Total != 2 || first.NextID != ch2 || first.PrevID != "" ||
		strings.Join(first.Paragraphs, "|") != "起风了。|天黑了。" || first.Paragraph != 0 {
		t.Fatalf("a new book opens at its first chapter, got %+v", first)
	}

	call(t, c, "POST", "/api/v1/fanqie/progress", ReadProgress{BookID: book, ItemID: ch2, Paragraph: 3}, nil)

	var again ReadChapter
	call(t, c, "GET", "/api/v1/fanqie/chapter?book="+book, nil, &again)
	if again.ItemID != ch2 || again.Index != 1 || again.PrevID != ch1 || again.Paragraph != 3 || len(again.Paragraphs) != 4 {
		t.Fatalf("reopening the book resumes at chapter 2, paragraph 3, got %+v", again)
	}
	var picked ReadChapter
	call(t, c, "GET", "/api/v1/fanqie/chapter?book="+book+"&item="+ch1, nil, &picked)
	if picked.ItemID != ch1 || picked.Paragraph != 0 {
		t.Fatalf("a chapter picked from the contents starts at its top, got %+v", picked)
	}

	var recent FeedPage
	call(t, c, "GET", "/api/v1/modes/fanqie/feed?channel=recent", nil, &recent)
	if len(recent.Items) != 1 || recent.Items[0].ID != book || recent.Items[0].Subtitle != "读到 第2章" {
		t.Fatalf("最近在读 = %+v", recent.Items)
	}
	var h struct{ Items []MediaCard }
	call(t, c, "GET", "/api/v1/hub/history", nil, &h)
	if len(h.Items) != 1 || h.Items[0].Source != ModeFanqie || h.Items[0].ID != book || h.Items[0].Subtitle != "读到第 2 章" {
		t.Fatalf("继续观看 = %+v", h.Items)
	}
}

func TestFanqieAuthImportCloudShelfProgressAndRemote(t *testing.T) {
	const (
		bookID = "7200000000000000001"
		ch1    = "7200000000000000101"
		ch2    = "7200000000000000102"
	)
	var progressUploads atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("x-tt-agw-login", "1")
		cookie := r.Header.Get("Cookie")
		switch r.URL.Path {
		case "/api/reader/user/info":
			if strings.Contains(cookie, "expired-sess") {
				_, _ = io.WriteString(w, `{"code":401,"message":"not logged in","data":{"is_login":false}}`)
				return
			}
			_, _ = io.WriteString(w, `{"code":0,"message":"success","data":{"id":"889900","name":"番茄书友"}}`)
		case "/reading/bookapi/bookshelf/info/v:version/":
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"book_shelf_info":[{"book_id":"`+bookID+`","book_type":0,"add_shelf_time":1796600000}]}}`)
		case "/api/bookshelf/multidetail":
			_, _ = io.WriteString(w, `{"code":0,"message":"success","data":{"detail_list":[{"book_id":"`+bookID+`","book_name":"云端好书","author":"测试作者","serial_count":"120"}]}}`)
		case "/api/book/simple/info":
			_, _ = io.WriteString(w, `{"code":0,"message":"success","data":{"bookList":[]}}`)
		case "/reading/bookapi/read_history/list/v:version/":
			if r.URL.Query().Get("offset") == "0" {
				_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"has_more":false,"data_list":[{"book_id_str":"`+bookID+`","book_type":0,"item_id_str":"`+ch2+`","real_chapter_order":2,"chapter_name":"第二章 云端续读","progress_rate":"0.5","para_index":1,"read_timestamp_ms":1796601000000}]}}`)
				return
			}
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"has_more":false,"data_list":[]}}`)
		case "/reading/bookapi/read_history/update/v:version/", "/reading/bookapi/read_progress/upload/v1/":
			progressUploads.Add(1)
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{}}`)
		case "/api/reader/directory/detail":
			_, _ = io.WriteString(w, `{"code":0,"data":{"chapterListWithVolume":[[{"itemId":"`+ch1+`","title":"第一章","needPay":0},{"itemId":"`+ch2+`","title":"第二章 云端续读","needPay":0}]]}}`)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)

	old := newFQService
	newFQService = func(cfg fq.Config) (*fq.Service, error) {
		cfg.DisableOHG = true
		cfg.DisableAppChannel = true
		cfg.QPS, cfg.Burst = 1000, 1000
		cfg.WebBaseURL, cfg.SearchBaseURL = srv.URL, srv.URL
		cfg.HTTPClient = srv.Client()
		return fq.NewService(cfg)
	}
	t.Cleanup(func() { newFQService = old })

	c := startCore(t, Config{EnableRemoteWeb: true})

	// 1. Signed-out initial status.
	var authResp struct {
		Modes map[Mode]AuthState `json:"modes"`
	}
	if st := call(t, c, "GET", "/api/v1/auth/status", nil, &authResp); st != http.StatusOK {
		t.Fatalf("initial auth/status: HTTP %d", st)
	}
	if authResp.Modes[ModeFanqie].SignedIn {
		t.Fatalf("expected signed out initially, got %+v", authResp.Modes[ModeFanqie])
	}

	// 2. Expired cookie is rejected and does not leave a session file behind.
	if st := call(t, c, "POST", "/api/v1/auth/fanqie/import", []map[string]string{{"name": "sessionid", "value": "expired-sess"}}, nil); st != http.StatusUnauthorized {
		t.Fatalf("expired cookie import = HTTP %d, want 401", st)
	}
	sessFile := filepath.Join(c.env.profileDir, "fanqie", "fanqie-session.json")
	if _, err := os.Stat(sessFile); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expired import left session file behind: %v", err)
	}

	// 3. Valid WebLoginSite JSON cookie array logs in, persists 0600 file, and syncs cloud shelf.
	var imported AuthState
	if st := call(t, c, "POST", "/api/v1/auth/fanqie/import", []map[string]string{
		{"name": "ttwid", "value": "guest-ttwid"},
		{"name": "sessionid", "value": "valid-sess"},
	}, &imported); st != http.StatusOK {
		t.Fatalf("valid JSON array import: HTTP %d", st)
	}
	if !imported.SignedIn || imported.Account != "番茄书友" || imported.CanQR || !imported.CanImport {
		t.Fatalf("imported auth = %+v", imported)
	}
	info, err := os.Stat(sessFile)
	if err != nil {
		t.Fatalf("session file missing after import: %v", err)
	}
	if runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		t.Fatalf("session file perm = %04o, want 0600", info.Mode().Perm())
	}

	// 4. Both /api/v1/auth/status and /api/v1/modes report fanqie signedIn.
	call(t, c, "GET", "/api/v1/auth/status", nil, &authResp)
	if !authResp.Modes[ModeFanqie].SignedIn || authResp.Modes[ModeFanqie].Account != "番茄书友" {
		t.Fatalf("auth/status after import = %+v", authResp.Modes[ModeFanqie])
	}
	var modesResp struct {
		Modes []ModeInfo `json:"modes"`
	}
	call(t, c, "GET", "/api/v1/modes", nil, &modesResp)
	foundSignedIn := false
	for _, m := range modesResp.Modes {
		if m.ID == ModeFanqie {
			foundSignedIn = m.SignedIn
		}
	}
	if !foundSignedIn {
		t.Fatalf("/api/v1/modes did not mark fanqie signedIn: %+v", modesResp.Modes)
	}

	// 5. Shelf feed exposes cloud bookshelf & cloud reading progress.
	var shelf FeedPage
	if st := call(t, c, "GET", "/api/v1/modes/fanqie/feed?channel=shelf", nil, &shelf); st != http.StatusOK {
		t.Fatalf("shelf feed: HTTP %d", st)
	}
	if len(shelf.Items) != 1 || shelf.Items[0].ID != bookID || shelf.Items[0].Title != "云端好书" || shelf.Items[0].Subtitle != "读到 第二章 云端续读" {
		t.Fatalf("cloud shelf items = %+v", shelf.Items)
	}

	// 6. Saving progress while signed in uploads cloud progress asynchronously.
	if st := call(t, c, "POST", "/api/v1/fanqie/progress", ReadProgress{BookID: bookID, ItemID: ch2, Paragraph: 2}, nil); st != http.StatusOK {
		t.Fatalf("save progress: HTTP %d", st)
	}
	deadline := time.Now().Add(2 * time.Second)
	for progressUploads.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(15 * time.Millisecond)
	}
	if progressUploads.Load() == 0 {
		t.Fatal("expected SaveProgress to trigger cloud progress upload while signed in")
	}

	// 7. Logout clears session and removes fanqie-session.json.
	if st := call(t, c, "POST", "/api/v1/auth/fanqie/logout", nil, nil); st != http.StatusOK {
		t.Fatalf("logout: HTTP %d", st)
	}
	call(t, c, "GET", "/api/v1/auth/status", nil, &authResp)
	if authResp.Modes[ModeFanqie].SignedIn {
		t.Fatalf("still signed in after logout: %+v", authResp.Modes[ModeFanqie])
	}
	if _, err := os.Stat(sessFile); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("session file should be removed after logout, err=%v", err)
	}

	// 8. Phone remote /remote/api/cookie imports raw Cookie string for fanqie.
	remoteBase, remoteKey, ok := strings.Cut(c.Info().RemoteWebURL, "/remote?k=")
	if !ok || remoteBase == "" || remoteKey == "" {
		t.Fatalf("unexpected RemoteWebURL: %q", c.Info().RemoteWebURL)
	}
	reqBody, _ := json.Marshal(map[string]any{"mode": "fanqie", "data": "sessionid=remote-sess; ttwid=remote-ttwid"})
	req, _ := http.NewRequest("POST", remoteBase+"/remote/api/cookie", bytes.NewReader(reqBody))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Remote-Key", remoteKey)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("POST /remote/api/cookie: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(resp.Body)
		t.Fatalf("/remote/api/cookie fanqie HTTP %d: %s", resp.StatusCode, b)
	}
	var remoteAuth AuthState
	if err := json.NewDecoder(resp.Body).Decode(&remoteAuth); err != nil {
		t.Fatalf("decode remote auth: %v", err)
	}
	if !remoteAuth.SignedIn || remoteAuth.Account != "番茄书友" {
		t.Fatalf("remote fanqie import = %+v", remoteAuth)
	}

	// 9. Remote page lists fanqie and parseOpen recognizes fanqienovel.com/page/<id>.
	if !strings.Contains(string(remoteHTML), `<option value="fanqie">番茄小说</option>`) ||
		!strings.Contains(string(remoteHTML), `['fanqie','番茄小说']`) {
		t.Fatal("remote.html missing fanqie cookie option or search chip")
	}
	if target, ok := parseOpen("https://fanqienovel.com/page/" + bookID); !ok || target.Source != ModeFanqie || target.ID != bookID {
		t.Fatalf("parseOpen fanqie page = %+v, %v", target, ok)
	}
}

func TestCompanionSyncFanqieSessionAndLosslessShelfMerge(t *testing.T) {
	tOlder := time.Date(2026, 12, 8, 10, 0, 0, 0, time.UTC)
	tNewer := time.Date(2026, 12, 8, 12, 0, 0, 0, time.UTC)

	// Prepare desktop-exported Fanqie session and shelf files.
	deskSessionJSON, err := fq.EncodeFileSecret(
		fq.AuthSecretKey,
		`{"cookies":{"sessionid":"desk-sess"},"user_id":"1001","nickname":"电脑书友"}`,
	)
	if err != nil {
		t.Fatal(err)
	}
	deskStore, err := fq.NewStore("", func() time.Time { return tOlder })
	if err != nil {
		t.Fatal(err)
	}
	if _, err := deskStore.AddToShelf(fq.ShelfItem{BookID: "7300000001", SourceID: fq.BuiltinSourceID, Title: "共享书"}); err != nil {
		t.Fatal(err)
	}
	if _, err := deskStore.SetProgress(fq.ShelfItem{
		BookID:     "7300000001",
		SourceID:   fq.BuiltinSourceID,
		Title:      "共享书",
		LastItemID: "item-old",
		LastTitle:  "第1章 桌面旧进度",
		LastOrder:  1,
		LastReadAt: tOlder,
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := deskStore.AddToShelf(fq.ShelfItem{BookID: "7300000002", SourceID: fq.BuiltinSourceID, Title: "桌面独有书"}); err != nil {
		t.Fatal(err)
	}
	deskShelfJSON, err := deskStore.ExportJSON()
	if err != nil {
		t.Fatal(err)
	}

	// Fake Fanqie backend fails cloud shelf so test strictly verifies local lossless merge.
	srvFQ := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "offline", http.StatusServiceUnavailable)
	}))
	t.Cleanup(srvFQ.Close)
	old := newFQService
	newFQService = func(cfg fq.Config) (*fq.Service, error) {
		cfg.DisableOHG = true
		cfg.DisableAppChannel = true
		cfg.QPS, cfg.Burst = 1000, 1000
		cfg.WebBaseURL, cfg.SearchBaseURL = srvFQ.URL, srvFQ.URL
		cfg.HTTPClient = srvFQ.Client()
		return fq.NewService(cfg)
	}
	t.Cleanup(func() { newFQService = old })

	compSrv := companion.NewServer(companion.ServerConfig{StateDir: t.TempDir(), Name: "Desktop"}, companion.Handlers{
		Export: func(context.Context, []string) (companion.Export, error) {
			return companion.Export{Files: []companion.File{
				{Path: "Douyin/fanqie/fanqie-session.json", Data: deskSessionJSON},
				{Path: "Douyin/fanqie/fanqie-shelf.json", Data: deskShelfJSON},
			}}, nil
		},
	})
	if err := compSrv.Start(); err != nil {
		t.Fatal(err)
	}
	defer compSrv.Close()

	c := startCore(t, Config{DeviceID: "tv-fq", DeviceName: "客厅电视"})

	// Seed TV-local shelf with newer progress on 7300000001 and a TV-only book 7300000003.
	tvStore, err := fq.NewStore(filepath.Join(c.env.profileDir, "fanqie"), func() time.Time { return tNewer })
	if err != nil {
		t.Fatal(err)
	}
	if _, err := tvStore.AddToShelf(fq.ShelfItem{BookID: "7300000001", SourceID: fq.BuiltinSourceID, Title: "共享书"}); err != nil {
		t.Fatal(err)
	}
	if _, err := tvStore.SetProgress(fq.ShelfItem{
		BookID:     "7300000001",
		SourceID:   fq.BuiltinSourceID,
		Title:      "共享书",
		LastItemID: "item-new",
		LastTitle:  "第8章 电视新进度",
		LastOrder:  8,
		LastReadAt: tNewer,
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := tvStore.AddToShelf(fq.ShelfItem{BookID: "7300000003", SourceID: fq.BuiltinSourceID, Title: "电视独有书"}); err != nil {
		t.Fatal(err)
	}

	code, _ := compSrv.NewCode()
	if st := call(t, c, "POST", "/api/v1/companion/pair", map[string]any{"host": "127.0.0.1", "port": compSrv.Port(), "code": code}, nil); st != http.StatusOK {
		t.Fatalf("pair: HTTP %d", st)
	}
	if st := call(t, c, "POST", "/api/v1/companion/sync", nil, nil); st != http.StatusOK {
		t.Fatalf("sync: HTTP %d", st)
	}

	// Verify TV immediately reports Fanqie signed in (without entering Fanqie first).
	var authResp struct {
		Modes map[Mode]AuthState `json:"modes"`
	}
	call(t, c, "GET", "/api/v1/auth/status", nil, &authResp)
	if !authResp.Modes[ModeFanqie].SignedIn || authResp.Modes[ModeFanqie].Account != "电脑书友" {
		t.Fatalf("fanqie auth after companion sync = %+v", authResp.Modes[ModeFanqie])
	}
	sessInfo, err := os.Stat(filepath.Join(c.env.profileDir, "fanqie", "fanqie-session.json"))
	if err != nil {
		t.Fatalf("synced fanqie-session.json missing: %v", err)
	}
	if runtime.GOOS != "windows" && sessInfo.Mode().Perm() != 0o600 {
		t.Fatalf("synced session perm = %04o, want 0600", sessInfo.Mode().Perm())
	}

	// Verify lossless shelf merge: desktop-only book added, TV-only book kept, TV newer progress preserved.
	var shelf FeedPage
	call(t, c, "GET", "/api/v1/modes/fanqie/feed?channel=shelf", nil, &shelf)
	byID := make(map[string]MediaCard, len(shelf.Items))
	for _, it := range shelf.Items {
		byID[it.ID] = it
	}
	if len(byID) != 3 {
		t.Fatalf("merged shelf count = %d, items = %+v", len(byID), shelf.Items)
	}
	if byID["7300000001"].Subtitle != "读到 第8章 电视新进度" {
		t.Fatalf("TV newer progress overwritten: %+v", byID["7300000001"])
	}
	if byID["7300000002"].Title != "桌面独有书" || byID["7300000003"].Title != "电视独有书" {
		t.Fatalf("missing merged books: %+v", byID)
	}
}

func TestFanqieShelfFeedLargeMultiBatchSync(t *testing.T) {
	const totalBooks = 110 // 3 batches: 50, 50, 10
	var multiCalls, simpleCalls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("x-tt-agw-login", "1")
		switch r.URL.Path {
		case "/api/reader/user/info":
			_, _ = io.WriteString(w, `{"code":0,"message":"success","data":{"id":"889900","name":"番茄书友"}}`)
		case "/reading/bookapi/bookshelf/info/v:version/":
			rows := make([]string, totalBooks)
			for i := 0; i < totalBooks; i++ {
				rows[i] = fmt.Sprintf(`{"book_id":"%d","book_type":0,"add_shelf_time":%d}`, 7500000000+i, 1796600000+i)
			}
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"book_shelf_info":[`+strings.Join(rows, ",")+`]}}`)
		case "/api/bookshelf/multidetail":
			multiCalls.Add(1)
			var req struct {
				Books []struct {
					BookID string `json:"book_id"`
				} `json:"books"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			details := make([]string, len(req.Books))
			for i, b := range req.Books {
				details[i] = fmt.Sprintf(`{"book_id":%q,"book_name":"电视书%s","author":"作者","thumb_url":"https://img.example.com/%s.jpg"}`, b.BookID, b.BookID[len(b.BookID)-3:], b.BookID)
			}
			_, _ = io.WriteString(w, `{"code":0,"message":"success","data":{"detail_list":[`+strings.Join(details, ",")+`]}}`)
		case "/api/book/simple/info":
			simpleCalls.Add(1)
			_, _ = io.WriteString(w, `{"code":0,"message":"success","data":{"bookList":[]}}`)
		case "/reading/bookapi/read_history/list/v:version/":
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"has_more":false,"data_list":[]}}`)
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)

	old := newFQService
	newFQService = func(cfg fq.Config) (*fq.Service, error) {
		cfg.DisableOHG = true
		cfg.DisableAppChannel = true
		cfg.QPS, cfg.Burst = 1000, 1000
		cfg.WebBaseURL, cfg.SearchBaseURL = srv.URL, srv.URL
		cfg.HTTPClient = srv.Client()
		return fq.NewService(cfg)
	}
	t.Cleanup(func() { newFQService = old })

	c := startCore(t, Config{})
	if st := call(t, c, "POST", "/api/v1/auth/fanqie/import", []map[string]string{{"name": "sessionid", "value": "valid-sess"}}, nil); st != http.StatusOK {
		t.Fatalf("import auth: HTTP %d", st)
	}
	var shelf FeedPage
	if st := call(t, c, "GET", "/api/v1/modes/fanqie/feed?channel=shelf", nil, &shelf); st != http.StatusOK {
		t.Fatalf("shelf feed: HTTP %d", st)
	}
	if len(shelf.Items) != totalBooks {
		t.Fatalf("shelf len = %d, want %d", len(shelf.Items), totalBooks)
	}
	if multiCalls.Load() != 3 || simpleCalls.Load() != 0 {
		t.Fatalf("calls = (multi=%d simple=%d), want (3, 0)", multiCalls.Load(), simpleCalls.Load())
	}
}

func TestFanqieTVScoresAcrossFeedSearchDetailAndShelf(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	const bookID = "7200000000000000099"
	const chID = "7200000000000000901"

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/service/2/device_register/":
			_, _ = io.WriteString(w, `{"device_id_str":"7100000000000001","install_id_str":"7100000000000002"}`)
		case "/api/rank/recommend/list":
			_, _ = io.WriteString(w, fmt.Sprintf(`{"code":0,"message":"success","data":{"book_list":[{"book_id":%q,"book_name":"山海纪","author":"阿甲","category":"玄幻","thumb_url":"https://img.example.com/1.jpg","rank_score":"2550万热度"}]}}`, bookID))
		case "/api/novel/channel/homepage/search/search/v1/":
			_, _ = io.WriteString(w, fmt.Sprintf(`{"code":0,"message":"success","data":{"has_more":false,"offset":1,"ret_data":[{"book_id":%q,"title":"山海纪","author":"阿甲","category":"玄幻","genre":"0","thumb_url":"https://img.example.com/1.jpg","score":""}]}}`, bookID))
		case "/page/" + bookID:
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			_, _ = io.WriteString(w, fmt.Sprintf(`<html><script>window.__INITIAL_STATE__={"page":{"bookId":%q,"bookName":"山海纪","author":"阿甲","abstract":"简介","category":"玄幻","wordNumber":80000,"chapterTotal":1}};</script></html>`, bookID))
		case "/reading/bookapi/directory/all_items/v":
			_, _ = io.WriteString(w, fmt.Sprintf(`{"code":0,"data":{"book_info":{"book_id":%q,"book_name":"山海纪","author":"阿甲","score":"9.7"},"item_data_list":[{"item_id":%q,"title":"第一章","volume_name":"正文"}]}}`, bookID, chID))
		case "/reading/bookapi/multi-detail/v":
			_, _ = io.WriteString(w, fmt.Sprintf(`{"code":0,"message":"SUCCESS","data":[{"book_id":%q,"score":"9.7"}]}`, bookID))
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)

	old := newFQService
	newFQService = func(cfg fq.Config) (*fq.Service, error) {
		cfg.DisableOHG = true
		cfg.QPS, cfg.Burst = 1000, 1000
		cfg.WebBaseURL, cfg.SearchBaseURL, cfg.AppAPIOrigin, cfg.AppRegisterOrigin = srv.URL, srv.URL, srv.URL, srv.URL
		cfg.HTTPClient = srv.Client()
		return fq.NewService(cfg)
	}
	t.Cleanup(func() { newFQService = old })

	c := startCore(t, Config{})

	// 1. Discover feed replaces heat rank_score with real 9.7 rating via multi-detail.
	var disc FeedPage
	if st := call(t, c, "GET", "/api/v1/modes/fanqie/feed?channel=discover", nil, &disc); st != http.StatusOK {
		t.Fatalf("discover feed: HTTP %d", st)
	}
	if len(disc.Items) != 1 || disc.Items[0].Score != "9.7" {
		t.Fatalf("discover card = %+v, want score 9.7", disc.Items)
	}

	// 2. Search returns 9.7 on MediaCard.
	var sr struct {
		Sections []SearchSection `json:"sections"`
	}
	if st := call(t, c, "GET", "/api/v1/search?mode=fanqie&q=%E5%B1%B1%E6%B5%B7", nil, &sr); st != http.StatusOK {
		t.Fatalf("search: HTTP %d", st)
	}
	if len(sr.Sections) == 0 || len(sr.Sections[0].Items) != 1 || sr.Sections[0].Items[0].Score != "9.7" {
		t.Fatalf("search sections = %+v, want score 9.7", sr.Sections)
	}

	// 3. Detail returns Card.Score = "9.7".
	var det Detail
	if st := call(t, c, "GET", "/api/v1/modes/fanqie/detail?id="+bookID, nil, &det); st != http.StatusOK {
		t.Fatalf("detail: HTTP %d", st)
	}
	if det.Card.Score != "9.7" {
		t.Fatalf("detail Card.Score = %q, want 9.7", det.Card.Score)
	}

	// 4. Collecting book persists score onto bookshelf feed.
	if st := call(t, c, "POST", "/api/v1/play/interact", Interaction{Source: ModeFanqie, ID: bookID, Action: "collect", On: true}, nil); st != http.StatusOK {
		t.Fatalf("collect: HTTP %d", st)
	}
	var shelf FeedPage
	if st := call(t, c, "GET", "/api/v1/modes/fanqie/feed?channel=shelf", nil, &shelf); st != http.StatusOK {
		t.Fatalf("shelf feed: HTTP %d", st)
	}
	if len(shelf.Items) != 1 || shelf.Items[0].Score != "9.7" {
		t.Fatalf("shelf card = %+v, want score 9.7", shelf.Items)
	}
}
