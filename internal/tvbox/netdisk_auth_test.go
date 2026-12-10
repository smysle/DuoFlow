package tvbox

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"testing"
)

func TestPushAndClearCompanionPanCookie(t *testing.T) {
	t.Parallel()
	var mu sync.Mutex
	var got []string

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		got = append(got, r.URL.RequestURI())
		mu.Unlock()
		q := r.URL.Query()
		if q.Get("do") == "pan" {
			w.Header().Set("Content-Type", "application/json")
			io.WriteString(w, `{"code":0,"msg":"ok"}`)
			return
		}
		if q.Get("type") == "input" && q.Get("推送") != "" {
			io.WriteString(w, "ok")
			return
		}
		http.NotFound(w, r)
	}))
	defer srv.Close()

	c := New(Config{})
	c.panProxyBase = srv.URL

	cookie := "__pus=abc+123; __puus=xyz=456"
	for _, prov := range []string{"quark", "uc", "baidu", "pan115", "ali", "tianyi", "yidong"} {
		if err := c.PushCompanionPanCookie(context.Background(), prov, cookie); err != nil {
			t.Fatalf("PushCompanionPanCookie(%s) err = %v", prov, err)
		}
		if err := c.ClearCompanionPanCookie(context.Background(), prov); err != nil {
			t.Fatalf("ClearCompanionPanCookie(%s) err = %v", prov, err)
		}
	}

	mu.Lock()
	defer mu.Unlock()
	joined := strings.Join(got, "\n")
	for _, want := range []string{
		"do=pan&action=setQuarkCookie&value=" + url.QueryEscape(cookie),
		"do=quark&type=input&%E6%8E%A8%E9%80%81=" + url.QueryEscape(url.QueryEscape(cookie)),
		"do=pan&action=setAliToken&value=" + url.QueryEscape(cookie),
		"do=pan&action=setTianyiCookie&value=" + url.QueryEscape(cookie),
		"do=pan&action=setYidongCookie&value=" + url.QueryEscape(cookie),
		"do=pan&action=clearQuarkCookie",
		"do=pan&action=clearAliToken",
	} {
		if !strings.Contains(joined, want) {
			t.Errorf("missing expected request %q in:\n%s", want, joined)
		}
	}
}

func TestPushCompanionPanCookieUsesExternalHost(t *testing.T) {
	t.Parallel()
	var mu sync.Mutex
	var hits []string

	extSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		hits = append(hits, r.URL.Path+"?"+r.URL.RawQuery)
		mu.Unlock()
		if strings.HasPrefix(r.URL.Path, "/engine/_loopback/9978/proxy") {
			w.Header().Set("Content-Type", "application/json")
			io.WriteString(w, `{"code":0,"msg":"ok"}`)
			return
		}
		http.NotFound(w, r)
	}))
	defer extSrv.Close()
	extAddr := strings.TrimPrefix(extSrv.URL, "http://")
	_, extPort, _ := net.SplitHostPort(extAddr)

	c := New(Config{})
	c.companion().httpClient.Transport.(*http.Transport).DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
		host, port, _ := net.SplitHostPort(addr)
		if host == "desk.lan" && port == extPort {
			return (&net.Dialer{}).DialContext(ctx, network, extAddr)
		}
		return nil, &net.OpError{Op: "dial", Net: network, Err: io.EOF}
	}
	c.ConfigureCompanion("", "", "http://desk.lan:"+extPort+"/engine")

	if gotURL := c.CompanionPanConfigURL(); gotURL != "http://desk.lan:"+extPort+"/engine/_loopback/9978/proxy?do=pan&action=config" {
		t.Fatalf("paired CompanionPanConfigURL = %q", gotURL)
	}
	if err := c.PushCompanionPanCookie(context.Background(), "quark", "__pus=ext"); err != nil {
		t.Fatalf("PushCompanionPanCookie via external relay err = %v", err)
	}
	mu.Lock()
	gotHits := strings.Join(hits, "\n")
	mu.Unlock()
	if !strings.Contains(gotHits, "/engine/_loopback/9978/proxy?do=pan&action=setQuarkCookie&value=__pus%3Dext") {
		t.Fatalf("external relay hits = %s", gotHits)
	}

	// Bare LAN/Docker external URL (no sub-path) resolves web config to host:9978 directly.
	c.ConfigureCompanion("", "", "http://nas.lan:19978")
	if gotURL := c.CompanionPanConfigURL(); gotURL != "http://nas.lan:9978/proxy?do=pan&action=config" {
		t.Fatalf("bare LAN CompanionPanConfigURL = %q", gotURL)
	}
}

func TestPushAndClearSpiderPanCookieFishConfig(t *testing.T) {
	t.Parallel()
	var mu sync.Mutex
	var cursor int64
	var events []CompanionUIEvent
	var savedCookie string
	var cleared bool

	pushEv := func(ev CompanionUIEvent) {
		cursor++
		ev.Seq = cursor
		events = append(events, ev)
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/health":
			io.WriteString(w, `{"status":"ok"}`)
		case "/spider/call":
			var req map[string]string
			_ = json.NewDecoder(r.Body).Decode(&req)
			mu.Lock()
			switch req["action"] {
			case "quark_scan":
				pushEv(CompanionUIEvent{
					Type: "show",
					Dialog: &CompanionUIDialog{
						ID: 1,
						Content: &CompanionUINode{
							ID: 10, Kind: "group", Axis: "v", Scroll: true,
							Children: []*CompanionUINode{
								{
									ID: 13, Kind: "group", Axis: "h", Clickable: true, Enabled: true,
									Children: []*CompanionUINode{{ID: 15, Kind: "text", Text: "扫码登录", Bold: true}},
								},
								{
									ID: 18, Kind: "group", Axis: "h", Clickable: true, Enabled: true,
									Children: []*CompanionUINode{
										{ID: 20, Kind: "text", Text: "手动输入Cookie", Bold: true},
										{ID: 21, Kind: "text", Text: "  粘贴或扫码填入"},
										{ID: 22, Kind: "text", Text: "›"},
									},
								},
							},
						},
					},
				})
			case "quark_clean":
				pushEv(CompanionUIEvent{
					Type: "show",
					Dialog: &CompanionUIDialog{
						ID:      3,
						Buttons: []CompanionUIButton{{Which: -2, Text: "取消", Enabled: true}, {Which: -1, Text: "确认清除", Enabled: true}},
					},
				})
			}
			mu.Unlock()
			io.WriteString(w, `{"code":0,"data":""}`)
		case "/ui/events":
			var after int64
			_, _ = io.Copy(io.Discard, r.Body)
			if v := r.URL.Query().Get("after"); v != "" {
				_ = json.Unmarshal([]byte(v), &after)
			}
			mu.Lock()
			var out []CompanionUIEvent
			for _, ev := range events {
				if ev.Seq > after {
					out = append(out, ev)
				}
			}
			resp := CompanionUIEventsResp{Cursor: cursor, Events: out}
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(resp)
		case "/ui/input":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			mu.Lock()
			dlgID := int(body["dialog"].(float64))
			typ, _ := body["type"].(string)
			switch {
			case dlgID == 1 && typ == "click" && int(body["view"].(float64)) == 18:
				pushEv(CompanionUIEvent{Type: "dismiss", ID: 1})
				pushEv(CompanionUIEvent{
					Type: "show",
					Dialog: &CompanionUIDialog{
						ID:      2,
						Buttons: []CompanionUIButton{{Which: -2, Text: "关闭", Enabled: true}, {Which: -1, Text: "保存", Enabled: true}},
						Content: &CompanionUINode{
							ID: 33, Kind: "group", Axis: "v",
							Children: []*CompanionUINode{
								{ID: 35, Kind: "input", Hint: "粘贴夸克网盘 Cookie", Enabled: true},
							},
						},
					},
				})
			case dlgID == 2 && typ == "button" && int(body["which"].(float64)) == -1:
				if inputs, ok := body["inputs"].(map[string]any); ok {
					savedCookie, _ = inputs["35"].(string)
				}
				pushEv(CompanionUIEvent{Type: "dismiss", ID: 2})
				pushEv(CompanionUIEvent{Type: "toast", Text: "夸克Cookie已保存"})
			case dlgID == 3 && typ == "button" && int(body["which"].(float64)) == -1:
				cleared = true
				pushEv(CompanionUIEvent{Type: "dismiss", ID: 3})
			}
			mu.Unlock()
			io.WriteString(w, `{"ok":true}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	c := New(Config{})
	c.ConfigureCompanion("", "", srv.URL)
	fishSite := Site{Key: "FishConfig", Name: "🍼┆设置┆中心", Type: SiteSpider, API: "csp_FishConfig"}

	wantCookie := "__pus=fish123; __puus=fish456"
	if err := c.PushSpiderPanCookie(context.Background(), fishSite, "quark", wantCookie); err != nil {
		t.Fatalf("PushSpiderPanCookie err = %v", err)
	}
	mu.Lock()
	gotCookie := savedCookie
	mu.Unlock()
	if gotCookie != wantCookie {
		t.Fatalf("savedCookie = %q, want %q", gotCookie, wantCookie)
	}

	if err := c.ClearSpiderPanCookie(context.Background(), fishSite, "quark"); err != nil {
		t.Fatalf("ClearSpiderPanCookie err = %v", err)
	}
	mu.Lock()
	gotCleared := cleared
	mu.Unlock()
	if !gotCleared {
		t.Fatal("ClearSpiderPanCookie did not confirm quark_clean dialog")
	}
}

func TestCompanionUIListCheckedAndActionParsing(t *testing.T) {
	t.Parallel()
	// Both single-choice (int) and multi-choice ([]bool) AlertDialog lists must decode.
	raw := `{
		"cursor": 2,
		"events": [
			{"type":"show","dialog":{"id":1,"list":{"mode":"single","items":["A","B"],"checked":1}}},
			{"type":"show","dialog":{"id":2,"list":{"mode":"multi","items":["夸克","UC","百度"],"checked":[true,false,true]}}}
		]
	}`
	var resp CompanionUIEventsResp
	if err := json.Unmarshal([]byte(raw), &resp); err != nil {
		t.Fatalf("unmarshal multi/single list failed: %v", err)
	}
	if resp.Events[0].Dialog.List.Checked != 1 {
		t.Fatalf("single checked = %d, want 1", resp.Events[0].Dialog.List.Checked)
	}
	gotMulti := resp.Events[1].Dialog.List.CheckedMulti
	if len(gotMulti) != 3 || !gotMulti[0] || gotMulti[1] || !gotMulti[2] {
		t.Fatalf("multi checked = %v, want [true false true]", gotMulti)
	}

	// parseJSONResult recognizes explicit action, vod_tag=="action", and action:// IDs.
	res, err := parseJSONResult(Site{Key: "FishConfig"}, []byte(`{"list":[
		{"vod_id":"quark_scan","vod_name":"扫码登录","action":"quark_scan"},
		{"vod_id":"{\"actionId\":\"set_cookie\",\"type\":\"input\"}","vod_name":"设置Cookie","vod_tag":"action"},
		{"vod_id":"action://ali_login","vod_name":"阿里登录"}
	]}`))
	if err != nil {
		t.Fatalf("parseJSONResult err = %v", err)
	}
	if len(res.items) != 3 {
		t.Fatalf("items = %d, want 3", len(res.items))
	}
	if res.items[0].Action != "quark_scan" ||
		res.items[1].Action != `{"actionId":"set_cookie","type":"input"}` ||
		res.items[2].Action != "action://ali_login" {
		t.Fatalf("parsed actions = %q, %q, %q", res.items[0].Action, res.items[1].Action, res.items[2].Action)
	}

	// ParseSpiderActionPayload parses FongMi interactive & toast JSON payloads.
	p, ok := ParseSpiderActionPayload(`{"actionId":"save_quark","type":"input","title":"输入夸克Cookie","tip":"粘贴Cookie"}`)
	if !ok || !p.Interactive() || p.ActionID != "save_quark" {
		t.Fatalf("ParseSpiderActionPayload input = %+v, %v", p, ok)
	}
	p2, ok := ParseSpiderActionPayload(`{"msg":"保存成功"}`)
	if !ok || p2.Interactive() || p2.Msg != "保存成功" {
		t.Fatalf("ParseSpiderActionPayload msg = %+v, %v", p2, ok)
	}
	if _, ok := ParseSpiderActionPayload(`{}`); ok {
		t.Fatal("empty JSON object should not parse as action payload")
	}
}
