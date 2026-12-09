package core

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"

	"douyin/internal/tvbox"
)

// fakeTVBox is a subscription with one CMS JSON site and one live
// playlist, all served from srv.
func fakeTVBox(t *testing.T, episodeCount int) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	base := srv.URL
	episodes := make([]string, episodeCount)
	for i := range episodes {
		episodes[i] = fmt.Sprintf("第%d集$%s/v/%d.m3u8", i+1, base, i+1)
	}
	vod := func(withPlay bool) map[string]any {
		v := map[string]any{"vod_id": "42", "vod_name": "三体", "vod_pic": base + "/pic.jpg", "vod_remarks": fmt.Sprintf("全%d集", episodeCount), "vod_year": "2026", "type_name": "科幻"}
		if withPlay {
			v["vod_play_from"] = "m3u8线路"
			v["vod_play_url"] = strings.Join(episodes, "#")
			v["vod_content"] = "地球往事"
		}
		return v
	}
	mux.HandleFunc("/config.json", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, `{"sites":[{"key":"cms","name":"测试站","type":1,"api":%q,"searchable":1}],"lives":[{"name":"测试直播","url":%q}]}`,
			base+"/api.php/provide/vod/", base+"/live.m3u")
	})
	mux.HandleFunc("/api.php/provide/vod/", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		var body map[string]any
		switch {
		case q.Get("ac") == "":
			body = map[string]any{
				"class":   []any{map[string]any{"type_id": "1", "type_name": "电影"}},
				"filters": map[string]any{"1": []any{map[string]any{"key": "year", "name": "年份", "value": []any{map[string]any{"n": "2026", "v": "2026"}}}}},
				"list":    []any{vod(false)},
			}
		case q.Get("ids") != "":
			body = map[string]any{"list": []any{vod(true)}}
		default: // a category page or a search
			body = map[string]any{"list": []any{vod(false)}, "page": 1, "pagecount": 1}
		}
		_ = json.NewEncoder(w).Encode(body)
	})
	playlist := "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\n" + base + "/seg.ts\n#EXT-X-ENDLIST\n"
	mux.HandleFunc("/v/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		io.WriteString(w, playlist)
	})
	mux.HandleFunc("/live.m3u", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, "#EXTM3U\n#EXTINF:-1 group-title=\"央视\",CCTV-1\n%s/live/1.m3u8\n", base)
	})
	mux.HandleFunc("/live/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		io.WriteString(w, "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:1\n#EXTINF:4,\n"+base+"/seg.ts\n")
	})
	return srv
}

type apiClient struct {
	t    *testing.T
	base string
	tok  string
}

func (a apiClient) do(method, path string, in, out any) {
	a.t.Helper()
	var body io.Reader
	if in != nil {
		b, _ := json.Marshal(in)
		body = bytes.NewReader(b)
	}
	req, _ := http.NewRequest(method, a.base+path, body)
	req.Header.Set("Authorization", "Bearer "+a.tok)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		a.t.Fatalf("%s %s: %v", method, path, err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK {
		a.t.Fatalf("%s %s: %d %s", method, path, resp.StatusCode, raw)
	}
	if out != nil {
		if err := json.Unmarshal(raw, out); err != nil {
			a.t.Fatalf("%s %s: %v in %s", method, path, err, raw)
		}
	}
}

func TestTVBoxSubscriptionToPlayback(t *testing.T) {
	srv := fakeTVBox(t, 2)
	c, err := Start(t.TempDir(), t.TempDir(), Config{})
	if err != nil {
		t.Fatal(err)
	}
	defer c.Stop()
	api := apiClient{t: t, base: c.Info().APIBaseURL, tok: c.Info().Token}

	// 发现's Douban shelves would leave the machine: one stands in.
	a, err := c.mode(ModeTVBox)
	if err != nil {
		t.Fatal(err)
	}
	a.(*tvboxMode).discover = func(_ context.Context, catID string, _ int, _ string) ([]tvbox.DiscoverItem, bool, error) {
		if catID != "movie_hot" {
			return nil, false, fmt.Errorf("offline")
		}
		return []tvbox.DiscoverItem{{Source: "douban", Title: "三体"}}, false, nil
	}

	var added TVSourceAdded
	api.do("POST", "/api/v1/tvbox/sources", TVSourceInput{Kind: "sub", URL: srv.URL + "/config.json"}, &added)
	if added.Kind != "sub" || added.ID == "" {
		t.Fatalf("added %+v", added)
	}

	var disc FeedPage
	api.do("GET", "/api/v1/modes/tvbox/feed?channel=discover", nil, &disc)
	shelves := map[string]Shelf{}
	for _, s := range disc.Shelves {
		shelves[s.ID] = s
	}
	if h := shelves["home"]; len(h.Items) != 1 || h.Items[0].ID != "cms::42" {
		t.Fatalf("site shelf %+v", h)
	}
	if d := shelves["disc-movie_hot"]; len(d.Items) != 1 {
		t.Fatalf("discover shelf %+v", d)
	}

	var lib FeedPage
	api.do("GET", "/api/v1/modes/tvbox/feed?channel=library&filter="+url.QueryEscape("type=1&year=2026"), nil, &lib)
	if len(lib.Items) != 1 || lib.Items[0].Title != "三体" {
		t.Fatalf("library items %+v", lib.Items)
	}
	if len(lib.Filters) != 3 || lib.Filters[2].Key != "year" {
		t.Fatalf("library filters %+v", lib.Filters)
	}

	// A Douban card opens by finding its title on the sites.
	var d Detail
	api.do("GET", "/api/v1/modes/tvbox/detail?id="+url.QueryEscape(shelves["disc-movie_hot"].Items[0].ID), nil, &d)
	if d.Card.ID != "cms::42" || len(d.Routes) != 1 || len(d.Routes[0].Episodes) != 2 || d.Description != "地球往事" {
		t.Fatalf("detail %+v", d)
	}

	// A route is a TVBox site's line, not a definition: the preferred one leaves it alone.
	api.do("PUT", "/api/v1/settings", map[string]any{"preferredQuality": "720P"}, nil)
	var s PlaySession
	api.do("POST", "/api/v1/play", PlayRequest{Source: ModeTVBox, ID: "cms::42", RouteID: d.Routes[0].ID, EpisodeIndex: 1}, &s)
	if s.StreamType != "hls" || !strings.HasPrefix(s.StreamURL, "http://127.0.0.1:") || s.CurrentEpisodeIndex != 1 {
		t.Fatalf("session %+v", s)
	}
	resp, err := http.Get(s.StreamURL)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if !strings.HasPrefix(string(body), "#EXTM3U") {
		t.Fatalf("stream served %q", body)
	}

	// Progress lands in MyTV's history, which the detail resumes from.
	api.do("POST", "/api/v1/play/progress", ProgressReport{SessionID: s.SessionID, Source: ModeTVBox, ID: "cms::42", EpisodeIndex: 1, PositionSec: 100, DurationSec: 2000}, nil)
	deadline := time.Now().Add(5 * time.Second)
	for {
		api.do("GET", "/api/v1/modes/tvbox/detail?id=cms::42", nil, &d)
		if d.ResumeEpisodeIndex == 1 && d.ResumePositionSec == 100 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("resume %d@%d", d.ResumeEpisodeIndex, d.ResumePositionSec)
		}
		time.Sleep(50 * time.Millisecond)
	}

	var found struct{ Sections []SearchSection }
	api.do("GET", "/api/v1/search?mode=tvbox&q="+url.QueryEscape("三体"), nil, &found)
	if len(found.Sections) != 1 || found.Sections[0].Error != "" || len(found.Sections[0].Items) == 0 || found.Sections[0].Items[0].ID != "cms::42" {
		t.Fatalf("search %+v", found.Sections)
	}

	var live struct {
		Groups []tvboxGroupView `json:"groups"`
	}
	api.do("GET", "/api/v1/tvbox/live/groups", nil, &live)
	if len(live.Groups) != 1 || live.Groups[0].Name != "央视" || len(live.Groups[0].Channels) != 1 {
		t.Fatalf("live groups %+v", live.Groups)
	}
	var ls PlaySession
	api.do("POST", "/api/v1/play", PlayRequest{Source: ModeTVBox, ID: live.Groups[0].Channels[0].ID}, &ls)
	if !ls.IsLive || ls.StreamType != "hls" || ls.Title != "CCTV-1" {
		t.Fatalf("live session %+v", ls)
	}
}

// A site whose film plays from a loopback address, as a netdisk spider's
// proxy on 6677 does (#312), fails in words of where that address lives:
// with no Android source engine the TV asks for the desktop; with a paired
// desktop the failure is the desktop's.
func TestTVBoxLoopbackStreamSaysWhereItShouldComeFrom(t *testing.T) {
	closed := func() string {
		l, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		defer l.Close()
		return strconv.Itoa(l.Addr().(*net.TCPAddr).Port)
	}
	play := "http://127.0.0.1:" + closed() + "/proxy/play/%E5%A4%B8%E7%88%B6%E5%8E%9F/Papeles.2025.1080p.mp4"
	sub := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/config.json" {
			fmt.Fprintf(w, `{"sites":[{"key":"cms","name":"夸父原","type":1,"api":%q}]}`, "http://"+r.Host+"/api.php/provide/vod/")
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"list": []any{map[string]any{
			"vod_id": "42", "vod_name": "巴拿马文件", "vod_play_from": "夸父原", "vod_play_url": "正片$" + play,
		}}})
	}))
	defer sub.Close()
	// The desktop's relay refuses the port, as one whose engine never handed it out.
	desktop := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "not handed out", http.StatusForbidden)
	}))
	defer desktop.Close()
	// "localhost." reaches this machine without reading as loopback, so the TV
	// treats it as another machine on the LAN, and connects to it without a proxy.
	lan := func(u string) string { return strings.Replace(u, "127.0.0.1", "localhost.", 1) }

	c := startCore(t, Config{})
	var added struct{ Error Error }
	if status := call(t, c, "POST", "/api/v1/tvbox/sources", TVSourceInput{Kind: "sub", URL: lan(sub.URL) + "/config.json"}, &added); status != http.StatusOK {
		t.Fatalf("adding the subscription: HTTP %d %+v", status, added.Error)
	}
	a, err := c.mode(ModeTVBox)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name, engine, action, says string
	}{
		{"no engine", "", ActionCompanion, "这台设备上没有安卓源引擎"},
		{"desktop refuses", lan(desktop.URL) + "/engine", ActionRetry, "电脑上的安卓源引擎没有送来这条线路的视频"},
		{"desktop away", "http://localhost.:" + closed() + "/engine", ActionRetry, "连不上已配对的电脑"},
	} {
		if err := a.(*tvboxMode).SetExternalEngine(tc.engine); err != nil {
			t.Fatal(err)
		}
		var env struct{ Error Error }
		status := call(t, c, "POST", "/api/v1/play", PlayRequest{Source: ModeTVBox, ID: "cms::42"}, &env)
		if status == http.StatusOK || env.Error.Action != tc.action || !strings.Contains(env.Error.Message, tc.says) ||
			strings.Contains(env.Error.Message, "connection refused") {
			t.Errorf("%s: HTTP %d %+v, want action %s saying %q", tc.name, status, env.Error, tc.action, tc.says)
		}
	}
}

// A netdisk spider on a paired desktop's engine that gave up waiting for a
// QR scan sends the user to the desktop, where the engine's dialog shows
// (#312): the TV cannot show it.
func TestTVBoxSpiderWaitingForAScanSendsTheUserToTheDesktop(t *testing.T) {
	engine := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/engine/health" {
			io.WriteString(w, `{"status":"ok"}`)
			return
		}
		var call struct{ Method string }
		_ = json.NewDecoder(r.Body).Decode(&call)
		if call.Method == "playerContent" {
			io.WriteString(w, `{"code":1,"stage":"interaction","error":"等待扫码超时"}`)
			return
		}
		io.WriteString(w, `{"code":0,"data":{"list":[{"vod_id":"7","vod_name":"巴拿马文件","vod_play_from":"夸父智","vod_play_url":"正片$pan/7"}]}}`)
	}))
	defer engine.Close()
	sub := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"sites":[{"key":"kf","name":"夸父智","type":3,"api":"csp_KuaFu"}]}`)
	}))
	defer sub.Close()
	// "localhost." is the desktop on the LAN, as in the test above.
	lan := func(u string) string { return strings.Replace(u, "127.0.0.1", "localhost.", 1) }

	c := startCore(t, Config{})
	a, err := c.mode(ModeTVBox)
	if err != nil {
		t.Fatal(err)
	}
	if err := a.(*tvboxMode).SetExternalEngine(lan(engine.URL) + "/engine"); err != nil {
		t.Fatal(err)
	}
	var added struct{ Error Error }
	if status := call(t, c, "POST", "/api/v1/tvbox/sources", TVSourceInput{Kind: "sub", URL: lan(sub.URL)}, &added); status != http.StatusOK {
		t.Fatalf("adding the subscription: HTTP %d %+v", status, added.Error)
	}
	var env struct{ Error Error }
	status := call(t, c, "POST", "/api/v1/play", PlayRequest{Source: ModeTVBox, ID: "kf::7"}, &env)
	if status == http.StatusOK || env.Error.Action != ActionRetry || !strings.Contains(env.Error.Message, "二维码会在电脑上弹出") {
		t.Fatalf("HTTP %d %+v, want the user sent to scan on the desktop", status, env.Error)
	}
}

// Pure type-3 JAR spider subscriptions (e.g. 肥猫 / 摸鱼儿) explain why search
// cannot run without an Android source engine, distinguish unpaired vs paired
// desktop states, search normally once an external engine is connected, and
// leave genuinely unsearchable non-T3 subscriptions unchanged (#369).
func TestTVBoxSearchGuidesMissingAndroidSourceEngine(t *testing.T) {
	t3Sub := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, `{"sites":[{"key":"fm","name":"肥猫","type":3,"api":"csp_FeiMao","searchable":1}]}`)
	}))
	defer t3Sub.Close()

	unsearchableSub := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, `{"sites":[{"key":"cms","name":"只读站","type":1,"api":%q,"searchable":0}]}`, "http://"+r.Host+"/api.php/provide/vod/")
	}))
	defer unsearchableSub.Close()

	engine := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/engine/health" {
			io.WriteString(w, `{"status":"ok"}`)
			return
		}
		var req struct{ Method string }
		_ = json.NewDecoder(r.Body).Decode(&req)
		if req.Method == "searchContent" {
			io.WriteString(w, `{"code":0,"data":{"list":[{"vod_id":"99","vod_name":"三体"}]}}`)
			return
		}
		io.WriteString(w, `{"code":0,"data":{"list":[]}}`)
	}))
	defer engine.Close()

	brokenDesktop := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "电脑端没有安卓源引擎", http.StatusNotFound)
	}))
	defer brokenDesktop.Close()

	lan := func(u string) string { return strings.Replace(u, "127.0.0.1", "localhost.", 1) }

	t.Run("pure T3 unpaired asks to pair companion", func(t *testing.T) {
		c := startCore(t, Config{})
		var added struct{ Error Error }
		if st := call(t, c, "POST", "/api/v1/tvbox/sources", TVSourceInput{Kind: "sub", URL: lan(t3Sub.URL)}, &added); st != http.StatusOK {
			t.Fatalf("add sub: HTTP %d %+v", st, added.Error)
		}
		a, err := c.mode(ModeTVBox)
		if err != nil {
			t.Fatal(err)
		}
		_, err = a.Search(context.Background(), "三体", "")
		var ce *Error
		if !errors.As(err, &ce) || ce.Code != "need_companion" || ce.Action != ActionCompanion || !strings.Contains(ce.Message, "桌面伴侣") {
			t.Fatalf("Search err = %v (%+v), want need_companion guiding to companion", err, ce)
		}
		var found struct{ Sections []SearchSection }
		if st := call(t, c, "GET", "/api/v1/search?mode=tvbox&q="+url.QueryEscape("三体"), nil, &found); st != http.StatusOK {
			t.Fatalf("search HTTP %d", st)
		}
		if len(found.Sections) != 1 || !strings.Contains(found.Sections[0].Error, "安卓源引擎") || !strings.Contains(found.Sections[0].Error, "桌面伴侣") {
			t.Fatalf("sections = %+v", found.Sections)
		}
	})

	t.Run("pure T3 paired without engine guides to check desktop engine", func(t *testing.T) {
		c := startCore(t, Config{})
		c.env.paired = func() bool { return true }
		var added struct{ Error Error }
		if st := call(t, c, "POST", "/api/v1/tvbox/sources", TVSourceInput{Kind: "sub", URL: lan(t3Sub.URL)}, &added); st != http.StatusOK {
			t.Fatalf("add sub: HTTP %d %+v", st, added.Error)
		}
		a, err := c.mode(ModeTVBox)
		if err != nil {
			t.Fatal(err)
		}
		// Case 1: paired, external engine URL not configured yet (type-3 skipped during load).
		_, err = a.Search(context.Background(), "三体", "")
		var ce *Error
		if !errors.As(err, &ce) || ce.Code != "need_companion" || ce.Action != ActionCompanion || !strings.Contains(ce.Message, "确认已配对的电脑在线") {
			t.Fatalf("paired/no-url Search err = %v (%+v), want desktop engine check hint", err, ce)
		}
		// Case 2: paired, external engine URL configured but desktop lacks engine or is offline.
		if err := a.(*tvboxMode).SetExternalEngine(lan(brokenDesktop.URL) + "/engine"); err != nil {
			t.Fatal(err)
		}
		_, err = a.Search(context.Background(), "三体", "")
		ce = nil
		if !errors.As(err, &ce) || ce.Code != "need_companion" || ce.Action != ActionCompanion || !strings.Contains(ce.Message, "确认已配对的电脑在线") {
			t.Fatalf("paired/broken-engine Search err = %v (%+v), want desktop engine check hint", err, ce)
		}
	})

	t.Run("pure T3 with external engine searches normally", func(t *testing.T) {
		c := startCore(t, Config{})
		a, err := c.mode(ModeTVBox)
		if err != nil {
			t.Fatal(err)
		}
		if err := a.(*tvboxMode).SetExternalEngine(lan(engine.URL) + "/engine"); err != nil {
			t.Fatal(err)
		}
		var added struct{ Error Error }
		if st := call(t, c, "POST", "/api/v1/tvbox/sources", TVSourceInput{Kind: "sub", URL: lan(t3Sub.URL)}, &added); st != http.StatusOK {
			t.Fatalf("add sub: HTTP %d %+v", st, added.Error)
		}
		var found struct{ Sections []SearchSection }
		if st := call(t, c, "GET", "/api/v1/search?mode=tvbox&q="+url.QueryEscape("三体"), nil, &found); st != http.StatusOK {
			t.Fatalf("search HTTP %d", st)
		}
		if len(found.Sections) != 1 || found.Sections[0].Error != "" || len(found.Sections[0].Items) != 1 || found.Sections[0].Items[0].ID != "fm::99" {
			t.Fatalf("sections = %+v", found.Sections)
		}
	})

	t.Run("truly unsearchable non-T3 subscription keeps original error", func(t *testing.T) {
		c := startCore(t, Config{})
		var added struct{ Error Error }
		if st := call(t, c, "POST", "/api/v1/tvbox/sources", TVSourceInput{Kind: "sub", URL: lan(unsearchableSub.URL)}, &added); st != http.StatusOK {
			t.Fatalf("add sub: HTTP %d %+v", st, added.Error)
		}
		a, err := c.mode(ModeTVBox)
		if err != nil {
			t.Fatal(err)
		}
		_, err = a.Search(context.Background(), "三体", "")
		var ce *Error
		if !errors.As(err, &ce) || ce.Code != "unsupported" || ce.Message != "这个订阅没有能搜索的站点" {
			t.Fatalf("Search err = %v (%+v), want unsupported original error", err, ce)
		}
	})
}

func TestTVBoxSourcesLazilyLoadsActiveSubAfterActivate(t *testing.T) {
	sub1 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, `{"sites":[{"key":"s1","name":"站点一","type":1,"api":"http://127.0.0.1/api1","searchable":1}]}`)
	}))
	defer sub1.Close()

	sub2 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, `{
			"sites":[
				{"key":"s2","name":"站点二","type":1,"api":"http://127.0.0.1/api2","searchable":1},
				{"key":"spider","name":"三类爬虫","type":3,"api":"csp_Spider","searchable":1}
			],
			"lives":[{"name":"订阅直播","url":"http://127.0.0.1/live.m3u"}]
		}`)
	}))
	defer sub2.Close()

	c := startCore(t, Config{})
	lan := func(u string) string { return strings.Replace(u, "127.0.0.1", "localhost.", 1) }
	var added1, added2 TVSourceAdded
	if st := call(t, c, "POST", "/api/v1/tvbox/sources", TVSourceInput{Kind: "sub", Name: "源1", URL: lan(sub1.URL)}, &added1); st != http.StatusOK {
		t.Fatalf("add sub1: HTTP %d", st)
	}
	if st := call(t, c, "POST", "/api/v1/tvbox/sources", TVSourceInput{Kind: "sub", Name: "源2", URL: lan(sub2.URL)}, &added2); st != http.StatusOK {
		t.Fatalf("add sub2: HTTP %d", st)
	}
	// Activate sub1, then activate sub2 again (clearing cached config) and call
	// GET /api/v1/tvbox/sources directly without calling Discover first.
	if st := call(t, c, "POST", "/api/v1/tvbox/sources/"+added1.ID+"/activate", nil, nil); st != http.StatusOK {
		t.Fatalf("activate sub1: HTTP %d", st)
	}
	if st := call(t, c, "POST", "/api/v1/tvbox/sources/"+added2.ID+"/activate", nil, nil); st != http.StatusOK {
		t.Fatalf("activate sub2: HTTP %d", st)
	}

	var sources struct {
		ActiveSubID  string          `json:"activeSubId"`
		Lives        []tvboxLiveView `json:"lives"`
		Sites        []tvboxSiteView `json:"sites"`
		SkippedType3 []string        `json:"skippedType3"`
	}
	if st := call(t, c, "GET", "/api/v1/tvbox/sources", nil, &sources); st != http.StatusOK {
		t.Fatalf("GET sources: HTTP %d", st)
	}
	if sources.ActiveSubID != added2.ID {
		t.Fatalf("activeSubId = %q, want %q", sources.ActiveSubID, added2.ID)
	}
	if len(sources.Sites) != 1 || sources.Sites[0].Key != "s2" {
		t.Fatalf("sites = %+v, want [s2]", sources.Sites)
	}
	if len(sources.Lives) != 1 || !sources.Lives[0].FromSub || sources.Lives[0].Name != "订阅直播" {
		t.Fatalf("lives = %+v, want subscription live", sources.Lives)
	}
	if len(sources.SkippedType3) != 1 || sources.SkippedType3[0] != "三类爬虫" {
		t.Fatalf("skippedType3 = %+v, want [三类爬虫]", sources.SkippedType3)
	}
}
