package bili

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
)

func TestImportCookieFormatsAndMultiAccount(t *testing.T) {
	var (
		mu             sync.Mutex
		lastNavCookies []string
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/x/frontend/finger/spi":
			_, _ = w.Write([]byte(`{"code":0,"data":{"b_3":"B3_IMP","b_4":"B4_IMP"}}`))
		case "/x/web-interface/nav":
			ck := r.Header.Get("Cookie")
			mu.Lock()
			lastNavCookies = append(lastNavCookies, ck)
			mu.Unlock()
			switch {
			case strings.Contains(ck, "SESSDATA=SESS_HDR%2C1"):
				_, _ = w.Write([]byte(`{"code":0,"data":{"isLogin":true,"mid":1001,"uname":"头格式用户","face":"//i0.hdslb.com/bfs/face/1.jpg","money":12.5,"vipType":2,"vipStatus":1,"level_info":{"current_level":6},"vip_label":{"text":"年度大会员"},"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png"}}}`))
			case strings.Contains(ck, "SESSDATA=SESS_JSON%2C2"):
				_, _ = w.Write([]byte(`{"code":0,"data":{"isLogin":true,"mid":2002,"uname":"JSON用户","face":"https://i0.hdslb.com/bfs/face/2.jpg","money":3.0,"vipType":0,"vipStatus":0,"level_info":{"current_level":4},"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png"}}}`))
			case strings.Contains(ck, "SESSDATA=SESS_NETSCAPE"):
				_, _ = w.Write([]byte(`{"code":0,"data":{"isLogin":true,"mid":3003,"uname":"Netscape用户","face":"https://i0.hdslb.com/bfs/face/3.jpg","money":0,"vipType":0,"vipStatus":0,"level_info":{"current_level":3},"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png"}}}`))
			case strings.Contains(ck, "SESSDATA=SESS_LINES_UPDATED"):
				_, _ = w.Write([]byte(`{"code":0,"data":{"isLogin":true,"mid":2002,"uname":"JSON用户新名","face":"https://i0.hdslb.com/bfs/face/2b.jpg","money":9.0,"vipType":1,"vipStatus":1,"level_info":{"current_level":5},"vip_label":{"text":"月度大会员"},"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png"}}}`))
			default:
				_, _ = w.Write([]byte(`{"code":-101,"data":{"isLogin":false}}`))
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	dir := t.TempDir()
	c := New(Config{
		ProfileDir:  dir,
		HTTPClient:  srv.Client(),
		BaseURL:     srv.URL,
		PassportURL: srv.URL,
		WebURL:      srv.URL,
	})
	ctx := context.Background()

	// 1. Raw HTTP Cookie: header string with optional sid, b_nut, ac_time_value.
	acc1, err := c.ImportCookie(ctx, "Cookie: SESSDATA=SESS_HDR%2C1; bili_jct=CSRF_HDR; DedeUserID=1001; DedeUserID__ckMd5=MD5_1; sid=SID_1; b_nut=1700000000; ac_time_value=ACTIME_1")
	if err != nil {
		t.Fatalf("ImportCookie(header) error = %v", err)
	}
	if acc1.MID != 1001 || acc1.Name != "头格式用户" || !acc1.IsVIP() || acc1.Avatar != "https://i0.hdslb.com/bfs/face/1.jpg" {
		t.Fatalf("acc1 = %+v", acc1)
	}
	if !c.LoggedIn() || c.csrfToken() != "CSRF_HDR" {
		t.Fatalf("client state after header import: loggedIn=%v csrf=%q", c.LoggedIn(), c.csrfToken())
	}
	mu.Lock()
	firstCookie := lastNavCookies[0]
	mu.Unlock()
	if !strings.Contains(firstCookie, "sid=SID_1") || !strings.Contains(firstCookie, "b_nut=1700000000") {
		t.Fatalf("expected sid and b_nut sent to /nav, got %q", firstCookie)
	}
	accs := c.Accounts()
	if len(accs) != 1 || accs[0].Session.RefreshToken != "ACTIME_1" || accs[0].Session.SID != "SID_1" || accs[0].Session.BNut != "1700000000" {
		t.Fatalf("saved account 1 = %+v", accs)
	}

	// 2. Browser extension JSON array (Cookie-Editor), ignoring unrelated domains.
	jsonInput := `[
		{"domain": ".example.com", "name": "SESSDATA", "value": "WRONG_DOMAIN"},
		{"domain": ".bilibili.com", "name": "SESSDATA", "value": "SESS_JSON%2C2"},
		{"domain": ".bilibili.com", "name": "bili_jct", "value": "CSRF_JSON"},
		{"name": "ac_time_value", "value": "ACTIME_2"}
	]`
	acc2, err := c.ImportCookie(ctx, jsonInput)
	if err != nil {
		t.Fatalf("ImportCookie(json) error = %v", err)
	}
	if acc2.MID != 2002 || acc2.Name != "JSON用户" || acc2.IsVIP() {
		t.Fatalf("acc2 = %+v", acc2)
	}
	if got := len(c.Accounts()); got != 2 {
		t.Fatalf("Accounts len after JSON import = %d, want 2", got)
	}

	// 3. Netscape cookies.txt with #HttpOnly_ prefix and no bili_jct.
	netscapeInput := strings.Join([]string{
		"# Netscape HTTP Cookie File",
		".other.com\tTRUE\t/\tTRUE\t1999999999\tSESSDATA\tWRONG_OTHER",
		"#HttpOnly_.bilibili.com\tTRUE\t/\tTRUE\t1999999999\tSESSDATA\tSESS_NETSCAPE",
		".bilibili.com\tTRUE\t/\tFALSE\t1999999999\tDedeUserID\t3003",
	}, "\n")
	acc3, err := c.ImportCookie(ctx, netscapeInput)
	if err != nil {
		t.Fatalf("ImportCookie(netscape) error = %v", err)
	}
	if acc3.MID != 3003 || acc3.Name != "Netscape用户" {
		t.Fatalf("acc3 = %+v", acc3)
	}
	if !c.LoggedIn() || len(c.Accounts()) != 3 {
		t.Fatalf("after netscape import: loggedIn=%v accounts=%d", c.LoggedIn(), len(c.Accounts()))
	}

	// 4. Newline-separated key=value lines updating existing MID 2002 (upsert, no duplicate).
	linesInput := "SESSDATA=SESS_LINES_UPDATED\nbili_jct=CSRF_UPDATED\nrefresh_token=REF_UPDATED\n"
	acc2Updated, err := c.ImportCookie(ctx, linesInput)
	if err != nil {
		t.Fatalf("ImportCookie(lines) error = %v", err)
	}
	if acc2Updated.MID != 2002 || acc2Updated.Name != "JSON用户新名" || !acc2Updated.IsVIP() {
		t.Fatalf("acc2Updated = %+v", acc2Updated)
	}
	if got := len(c.Accounts()); got != 3 {
		t.Fatalf("Accounts len after upsert = %d, want 3", got)
	}

	// Reload from disk and verify multi-account persistence.
	reloaded := New(Config{ProfileDir: dir})
	if !reloaded.LoggedIn() || reloaded.CurrentAccount().MID != 2002 || reloaded.CurrentAccount().Name != "JSON用户新名" {
		t.Fatalf("reloaded state: loggedIn=%v acc=%+v", reloaded.LoggedIn(), reloaded.CurrentAccount())
	}
	if len(reloaded.Accounts()) != 3 {
		t.Fatalf("reloaded accounts len = %d, want 3", len(reloaded.Accounts()))
	}
}

func TestImportCookieRejectsMissingOrExpiredWithoutPollutingAccounts(t *testing.T) {
	navHits := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/x/frontend/finger/spi":
			_, _ = w.Write([]byte(`{"code":0,"data":{"b_3":"B3_REJ","b_4":"B4_REJ"}}`))
		case "/x/web-interface/nav":
			navHits++
			_, _ = w.Write([]byte(`{"code":-101,"message":"账号未登录","data":{"isLogin":false}}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	c := New(Config{
		ProfileDir:  t.TempDir(),
		HTTPClient:  srv.Client(),
		BaseURL:     srv.URL,
		PassportURL: srv.URL,
		WebURL:      srv.URL,
	})
	c.SetSession(Session{
		SESSDATA:   "SESS_EXISTING",
		BiliJCT:    "CSRF_EXISTING",
		DedeUserID: "9001",
		Account:    Account{MID: 9001, Name: "已有账号", Level: 5},
	})

	ctx := context.Background()

	// Empty input.
	if _, err := c.ImportCookie(ctx, "   "); err == nil {
		t.Fatal("expected error for empty cookie input")
	}
	// Missing SESSDATA must fail locally without hitting /nav.
	if _, err := c.ImportCookie(ctx, "bili_jct=ONLY_CSRF; DedeUserID=12345"); err == nil || !strings.Contains(err.Error(), "SESSDATA") {
		t.Fatalf("expected missing SESSDATA error, got %v", err)
	}
	if navHits != 0 {
		t.Fatalf("expected 0 /nav requests when SESSDATA missing, got %d", navHits)
	}

	// Expired / unauthenticated cookie must be rejected by /nav without clearing existing account.
	if _, err := c.ImportCookie(ctx, "SESSDATA=EXPIRED_TOKEN; bili_jct=BAD_CSRF"); err == nil {
		t.Fatal("expected error for expired cookie")
	}
	if navHits != 1 {
		t.Fatalf("expected 1 /nav request for expired cookie, got %d", navHits)
	}
	if !c.LoggedIn() || c.CurrentAccount().MID != 9001 || c.CurrentAccount().Name != "已有账号" {
		t.Fatalf("existing account was polluted or cleared: loggedIn=%v acc=%+v", c.LoggedIn(), c.CurrentAccount())
	}
	if accs := c.Accounts(); len(accs) != 1 || accs[0].MID != "9001" || !accs[0].Active {
		t.Fatalf("saved accounts polluted after failed import: %+v", accs)
	}
}
