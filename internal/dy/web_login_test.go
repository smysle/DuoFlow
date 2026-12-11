package dy

import (
	"io"
	"net/http"
	"strings"
	"testing"

	"douyin/internal/sign"
)

func TestLoginScriptsChrome66CompatibilityAndQRFormats(t *testing.T) {
	t.Parallel()
	scripts := map[string]string{
		"LoginStateJS":     LoginStateJS,
		"LoginCheckJS":     LoginCheckJS,
		"SSOGetQRCodeJS":   SSOGetQRCodeJS,
		"SSOCheckQRCodeJS": SSOCheckQRCodeJS(`tok"1&2`),
		"PassportVerifyJS": PassportVerifyJS(`{"account_flow":"verify","url":"https://cdn.example/verify.js"}`),
	}
	for name, js := range scripts {
		if strings.Contains(js, "catch {") || strings.Contains(js, "catch{") {
			t.Errorf("%s uses ES2019 optional catch binding (breaks older WebViews)", name)
		}
		if strings.Contains(js, "?.") || strings.Contains(js, "??") {
			t.Errorf("%s uses ES2020 syntax (breaks Android 9 Chrome 68-79 WebView)", name)
		}
	}
	for _, want := range []string{
		`querySelectorAll("canvas")`,
		`toDataURL("image/png")`,
		`naturalWidth`,
		`blob:`,
		`https://`,
	} {
		if !strings.Contains(LoginStateJS, want) {
			t.Errorf("LoginStateJS missing %q", want)
		}
	}
	if !strings.Contains(SSOCheckQRCodeJS(`tok"1`), `"tok\"1"`) {
		t.Errorf("SSOCheckQRCodeJS did not JSON-quote token safely")
	}
	pv := PassportVerifyJS(`{"account_flow":"verify","url":"https://cdn.example/v.js"}`)
	for _, want := range []string{
		`webpackChunkdouyin_web`,
		`x-tt-verify-passport-decision`,
		`"second_verify"`,
		`parsed.verify_from !== "verify_center"`,
	} {
		if !strings.Contains(pv, want) {
			t.Errorf("PassportVerifyJS missing %q", want)
		}
	}
	for _, forbidden := range []string{
		`window.fetch =`,
		`XMLHttpRequest.prototype.open =`,
	} {
		if strings.Contains(pv, forbidden) {
			t.Errorf("PassportVerifyJS must not hook native APIs (%q)", forbidden)
		}
	}
}

func TestFollowFeedCellRoomAndFollowLiveAuthorFollow(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	c := &Client{http: &http.Client{Transport: funcRT(func(r *http.Request) (*http.Response, error) {
		var body string
		switch r.URL.Path {
		case "/aweme/v1/web/follow/feed/":
			body = `{
				"status_code": 0,
				"has_more": 0,
				"cursor": 1,
				"data": [
					{
						"cell_room": {
							"rawdata": "{\"id_str\":\"777\",\"status\":2,\"title\":\"关注流直播\",\"owner\":{\"id_str\":\"u1\",\"nickname\":\"主播A\",\"sec_uid\":\"sec-a\",\"web_rid\":\"w777\",\"avatar_thumb\":{\"url_list\":[\"https://example.com/a.jpg\"]}},\"stream_url\":{\"hls_pull_url\":\"https://example.com/live.m3u8\"}}"
						}
					}
				]
			}`
		case "/webcast/feed/follow_top/":
			body = `{
				"status_code": 0,
				"data": [
					{
						"web_rid": "w888",
						"data": {
							"id_str": "888",
							"status": 2,
							"title": "顶栏直播",
							"owner": {"id_str": "u2", "nickname": "主播B", "sec_uid": "sec-b", "avatar_thumb": {"url_list": ["https://example.com/b.jpg"]}}
						}
					}
				]
			}`
		default:
			return &http.Response{StatusCode: 404, Status: "404 Not Found", Body: io.NopCloser(strings.NewReader(""))}, nil
		}
		return &http.Response{StatusCode: 200, Status: "200 OK", Body: io.NopCloser(strings.NewReader(body))}, nil
	})}, signer: sign.New(ua)}
	c.login.Store(&login{cookie: "sessionid=s"})

	vs, err := c.FollowFeed()()
	if err != nil {
		t.Fatalf("FollowFeed: %v", err)
	}
	if len(vs) != 1 || vs[0].Live == nil || vs[0].Live.WebRID != "w777" {
		t.Fatalf("FollowFeed cell_room = %+v, want live room w777", vs)
	}

	rooms, err := c.FollowLive()
	if err != nil {
		t.Fatalf("FollowLive: %v", err)
	}
	if len(rooms) != 1 || rooms[0].Live == nil || rooms[0].Live.WebRID != "w888" || rooms[0].AuthorFollow < 1 {
		t.Fatalf("FollowLive = %+v, want room w888 with AuthorFollow>=1", rooms)
	}
}
