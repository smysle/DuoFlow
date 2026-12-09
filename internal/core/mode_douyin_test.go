package core

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"testing"

	"douyin/internal/dy"
)

// A failed page keeps its cursor: the retry gets the page, not 列表已过期 (#267).
func TestCursorPageRetriesAfterAFailedFetch(t *testing.T) {
	calls := 0
	start := func() dy.Pager[int] {
		return func() ([]int, error) {
			calls++
			if calls == 2 {
				return nil, errors.New("offline")
			}
			return []int{calls}, nil
		}
	}
	p := newCursorPages[int]()
	ctx := context.Background()
	first, next, err := p.page(ctx, "feed", "", start)
	if err != nil || len(first) != 1 || next == "" {
		t.Fatalf("first page = %v, %q, %v", first, next, err)
	}
	if _, _, err := p.page(ctx, "feed", next, start); err == nil {
		t.Fatal("second page should fail")
	}
	got, _, err := p.page(ctx, "feed", next, start)
	if err != nil || len(got) != 1 || got[0] != 3 {
		t.Fatalf("retry = %v, %v; want [3]", got, err)
	}
}

func TestVodQualityPicksTheNamedElseTheFinestBelowElseSmart(t *testing.T) {
	v := dy.Video{PlayURL: "smart", Qualities: []dy.Quality{{Name: "2K", URL: "2k"}, {Name: "720P", URL: "720"}, {Name: "540P", URL: "540"}}}
	for _, tc := range []struct{ want, got string }{
		{"720P", "720"},
		{"4K", "2k"},
		{"1080P", "720"},
		{"", ""},
		{smartQuality, ""},
		{"原画", ""},
	} {
		q, ok := vodQuality(v, tc.want)
		if q.URL != tc.got || ok != (tc.got != "") {
			t.Errorf("vodQuality(%q) = %+v, %v; want %q", tc.want, q, ok, tc.got)
		}
	}
	if _, ok := vodQuality(dy.Video{Qualities: []dy.Quality{{Name: "1080P", URL: "1080"}}}, "540P"); ok {
		t.Error("nothing at or below 540P should fall back to 智能")
	}
}

// Settings.PreferredQuality picks a Douyin video's definition unless the
// player names one (#267); a live room keeps its own.
func TestPreferredQualityPlaysDouyinVideosOnly(t *testing.T) {
	cdn := fakeCDN(t)
	path := filepath.Join(t.TempDir(), "settings.json")
	if _, _, err := openSettings(path).Patch([]byte(`{"preferredQuality":"1080P"}`)); err != nil {
		t.Fatal(err)
	}
	settings := openSettings(path)
	if got := settings.Get().PreferredQuality; got != "1080P" {
		t.Fatalf("saved preference read back as %q", got)
	}
	if _, _, err := settings.Patch([]byte(`{"preferredQuality":"8K"}`)); err == nil {
		t.Fatal("an unknown definition was accepted")
	}
	m := &dyMode{e: &env{profileDir: t.TempDir(), settings: settings}, videos: newVideoCache()}
	m.videos.put("v1", dy.Video{ID: "v1", PlayURL: cdn.URL + "/ok/smart.mp4", Qualities: []dy.Quality{
		{Name: "4K", URL: cdn.URL + "/ok/4k.mp4"}, {Name: "720P", URL: cdn.URL + "/ok/720.mp4"},
	}})
	hls := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = io.WriteString(w, "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nseg.ts\n")
	}))
	t.Cleanup(hls.Close)
	// Named as a video's definitions are, so the preference would match one if it reached a room.
	m.videos.put("live:1", dy.Video{ID: "live:1", Live: &dy.Live{RoomID: "1", Streams: []dy.LiveStream{
		{Name: "720P", URL: hls.URL + "/720.m3u8"}, {Name: "1080P", URL: hls.URL + "/1080.m3u8"},
	}}})
	play := func(id, quality string) (PlaySession, string) {
		t.Helper()
		scope := newScope(m.e)
		t.Cleanup(scope.release)
		s, err := m.Play(t.Context(), scope, PlayRequest{Source: ModeDouyin, ID: id, Quality: quality})
		if err != nil {
			t.Fatalf("play %s %q: %v", id, quality, err)
		}
		active := ""
		for _, q := range s.Qualities {
			if q.Active {
				active += q.ID
			}
		}
		return s, active
	}

	if s, active := play("v1", ""); active != "720P" || httpGet(t, s.StreamURL) != "FAKE-VIDEO:/ok/720.mp4" {
		t.Fatalf("preferred 1080P played %q (qualities %+v)", active, s.Qualities)
	}
	if s, active := play("v1", "4K"); active != "4K" || httpGet(t, s.StreamURL) != "FAKE-VIDEO:/ok/4k.mp4" {
		t.Fatalf("a quality picked in the player played %q", active)
	}
	if s, active := play("v1", smartQuality); active != smartQuality || httpGet(t, s.StreamURL) != "FAKE-VIDEO:/ok/smart.mp4" {
		t.Fatalf("智能 picked in the player played %q", active)
	}
	if s, active := play("live:1", ""); active != "720P" {
		t.Fatalf("a live room played %q (qualities %+v)", active, s.Qualities)
	}
}

type fakeDYAPI struct {
	videoPages [][]dy.Video
	videoErr   error
	livePages  [][]dy.Video
	liveErr    error
	users      []dy.User
	usersErr   error
	profiles   map[string]dy.User
	profileErr error
	postPages  map[string][][]dy.Video
	postErr    error

	profileCalls int
	followCalls  []struct {
		uid, sec string
		on       bool
	}
}

func slicePager(pages [][]dy.Video, err error) dy.Pager[dy.Video] {
	idx := 0
	return func() ([]dy.Video, error) {
		if err != nil {
			return nil, err
		}
		if idx >= len(pages) {
			return nil, nil
		}
		p := pages[idx]
		idx++
		return p, nil
	}
}

func (f *fakeDYAPI) SearchGeneralElseVideos(string) dy.Pager[dy.Video] {
	return slicePager(f.videoPages, f.videoErr)
}

func (f *fakeDYAPI) SearchLive(string) dy.Pager[dy.Video] {
	return slicePager(f.livePages, f.liveErr)
}

func (f *fakeDYAPI) SearchUsers(string) ([]dy.User, error) {
	return f.users, f.usersErr
}

func (f *fakeDYAPI) Profile(secUID string) (dy.User, error) {
	f.profileCalls++
	if f.profileErr != nil {
		return dy.User{}, f.profileErr
	}
	u, ok := f.profiles[secUID]
	if !ok {
		return dy.User{}, errors.New("not found")
	}
	return u, nil
}

func (f *fakeDYAPI) Posts(secUID string) dy.Pager[dy.Video] {
	return slicePager(f.postPages[secUID], f.postErr)
}

func (f *fakeDYAPI) SetFollowed(uid, secUID string, on bool) (int, error) {
	if uid == "" {
		return 0, errors.New("missing uid")
	}
	f.followCalls = append(f.followCalls, struct {
		uid, sec string
		on       bool
	}{uid, secUID, on})
	if on {
		return 1, nil
	}
	return 0, nil
}

func newTestDYMode(t *testing.T, api dyAPI, signedIn bool) *dyMode {
	t.Helper()
	dir := t.TempDir()
	if signedIn {
		raw, _ := json.Marshal([]dy.Cookie{{Name: "sessionid", Value: "test-session"}})
		if err := os.WriteFile(filepath.Join(dir, "cookies.json"), raw, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	settings := openSettings(filepath.Join(dir, "settings.json"))
	return &dyMode{
		e:       &env{profileDir: dir, apiBase: "http://127.0.0.1:43210", token: "tok", settings: settings},
		testAPI: api,
		pages:   newCursorPages[dy.Video](),
		notes:   newCursorPages[dy.Comment](),
		videos:  newVideoCache(),
		users:   newUserCache(),
	}
}

func makeDYVideos(prefix string, start, count int) []dy.Video {
	out := make([]dy.Video, count)
	for i := range count {
		id := fmt.Sprintf("%s%d", prefix, start+i)
		out[i] = dy.Video{
			ID: id, Desc: "视频 " + id, Author: "作者A", AuthorID: "sec-a", AuthorUID: "1001",
			Avatar: "https://example.com/avatar.jpg", Cover: "https://example.com/c.jpg",
			PlayURL: "https://example.com/" + id + ".mp4", W: 720, H: 1280,
		}
	}
	return out
}

func TestDouyinSearchMultiSurfacesUsersLiveAndPaginatesVideos(t *testing.T) {
	page1 := append(makeDYVideos("v", 1, 8), dy.Video{ID: "album1", Album: &dy.PhotoAlbum{Photos: []dy.Photo{{URL: "https://example.com/p.jpg"}}}})
	page2 := makeDYVideos("v", 9, 8)
	page3 := makeDYVideos("v", 17, 5)
	live1 := []dy.Video{{
		ID: "live:r1", Desc: "吸猫直播间", Author: "猫主", AuthorID: "sec-live",
		Cover: "https://example.com/l1.jpg",
		Live:  &dy.Live{RoomID: "r1", WebRID: "w1", Viewers: "1.2万", HLS: "https://example.com/l1.m3u8"},
	}}
	live2 := []dy.Video{{
		ID: "live:r2", Desc: "猫咪日常", Author: "猫主2", AuthorID: "sec-live2",
		Cover: "https://example.com/l2.jpg",
		Live:  &dy.Live{RoomID: "r2", WebRID: "w2", Viewers: "520", HLS: "https://example.com/l2.m3u8"},
	}}
	api := &fakeDYAPI{
		videoPages: [][]dy.Video{page1, page2, page3},
		livePages:  [][]dy.Video{live1, live2},
		users: []dy.User{
			{ID: "sec-u1", UID: "2001", Name: "姜姜是也", Followers: 125000, Works: 45, Avatar: "https://example.com/u1.jpg"},
		},
	}
	m := newTestDYMode(t, api, true)

	secs, err := m.SearchMulti(t.Context(), "猫", "")
	if err != nil {
		t.Fatalf("SearchMulti initial: %v", err)
	}
	if len(secs) != 3 {
		t.Fatalf("got %d sections, want 3 (users, live, videos): %+v", len(secs), secs)
	}
	if secs[0].Kind != "user" || len(secs[0].Items) != 1 || secs[0].Items[0].ID != "user:sec-u1" || secs[0].Items[0].AuthorID != "sec-u1" {
		t.Fatalf("unexpected users section: %+v", secs[0])
	}
	if secs[1].Kind != "live" || len(secs[1].Items) != 1 || !secs[1].Items[0].IsLive || secs[1].NextCursor == "" {
		t.Fatalf("unexpected live section: %+v", secs[1])
	}
	// Page 1 had 8 playable videos (<12), so initial search fetched page 2 automatically (16 total) and kept cursor for page 3.
	if secs[2].Kind != "video" || len(secs[2].Items) != 16 || secs[2].NextCursor == "" {
		t.Fatalf("unexpected video section: len=%d next=%q", len(secs[2].Items), secs[2].NextCursor)
	}

	// Paginate videos -> returns only video section with page 3.
	moreVideos, err := m.SearchMulti(t.Context(), "猫", secs[2].NextCursor)
	if err != nil {
		t.Fatalf("SearchMulti video next page: %v", err)
	}
	if len(moreVideos) != 1 || moreVideos[0].Kind != "video" || len(moreVideos[0].Items) != 5 || moreVideos[0].Items[0].ID != "v17" {
		t.Fatalf("unexpected next video page: %+v", moreVideos)
	}

	// Paginate live -> returns only live section with page 2.
	moreLive, err := m.SearchMulti(t.Context(), "猫", secs[1].NextCursor)
	if err != nil {
		t.Fatalf("SearchMulti live next page: %v", err)
	}
	if len(moreLive) != 1 || moreLive[0].Kind != "live" || len(moreLive[0].Items) != 1 || moreLive[0].Items[0].ID != "live:w2" {
		t.Fatalf("unexpected next live page: %+v", moreLive)
	}
}

func TestDouyinSearchMultiKeepsVideosWhenAuxSearchesFail(t *testing.T) {
	api := &fakeDYAPI{
		videoPages: [][]dy.Video{makeDYVideos("v", 1, 12)},
		liveErr:    errors.New("live blocked"),
		usersErr:   errors.New("users blocked"),
	}
	m := newTestDYMode(t, api, true)

	secs, err := m.SearchMulti(t.Context(), "猫", "")
	if err != nil {
		t.Fatalf("SearchMulti should survive aux failures: %v", err)
	}
	if len(secs) != 1 || secs[0].Kind != "video" || len(secs[0].Items) != 12 {
		t.Fatalf("got %+v, want single 12-item video section", secs)
	}

	// When all searches fail with ErrNeedLogin, SearchMulti returns ErrNeedLogin.
	failAPI := &fakeDYAPI{videoErr: dy.ErrNeedLogin, liveErr: dy.ErrNeedLogin, usersErr: dy.ErrNeedLogin}
	fm := newTestDYMode(t, failAPI, false)
	if _, err := fm.SearchMulti(t.Context(), "猫", ""); err == nil {
		t.Fatal("expected error when all searches fail")
	} else if ce := asError(err); ce.Action != ActionLogin {
		t.Fatalf("error action = %q, want %q", ce.Action, ActionLogin)
	}
}

func TestDouyinAuthorFeedAndFollowInteract(t *testing.T) {
	liveRoom := dy.Video{
		ID: "live:room9", Desc: "开播中", Author: "姜姜是也", AuthorID: "sec-u1",
		Live: &dy.Live{RoomID: "room9", WebRID: "web9", Viewers: "888", HLS: "https://example.com/live.m3u8"},
	}
	api := &fakeDYAPI{
		profiles: map[string]dy.User{
			"sec-u1": {
				ID: "sec-u1", UID: "2001", Name: "姜姜是也", Handle: "jiangjiang", Place: "上海",
				Signature: "天天拍猫", Followers: 56000, Liked: 340000, Works: 20, FollowStatus: 0,
				Avatar: "https://example.com/u1.jpg", Live: &liveRoom,
			},
		},
		postPages: map[string][][]dy.Video{
			"sec-u1": {makeDYVideos("p", 1, 6), makeDYVideos("p", 7, 4)},
		},
	}
	m := newTestDYMode(t, api, true)

	page1, err := m.Feed(t.Context(), FeedQuery{Channel: "author:sec-u1"})
	if err != nil {
		t.Fatalf("author feed page 1: %v", err)
	}
	if page1.Hero == nil || page1.Hero.ID != "user:sec-u1" || page1.Hero.Title != "姜姜是也" {
		t.Fatalf("unexpected hero: %+v", page1.Hero)
	}
	if len(page1.Shelves) != 1 || page1.Shelves[0].ID != "live" || len(page1.Shelves[0].Items) != 1 || !page1.Shelves[0].Items[0].IsLive {
		t.Fatalf("expected live shelf for broadcasting creator: %+v", page1.Shelves)
	}
	if len(page1.Items) != 6 || !page1.HasMore || page1.NextCursor == "" {
		t.Fatalf("unexpected page 1 items: len=%d hasMore=%v next=%q", len(page1.Items), page1.HasMore, page1.NextCursor)
	}
	if api.profileCalls != 1 {
		t.Fatalf("profileCalls = %d, want 1", api.profileCalls)
	}

	page2, err := m.Feed(t.Context(), FeedQuery{Channel: "author:sec-u1", Cursor: page1.NextCursor})
	if err != nil {
		t.Fatalf("author feed page 2: %v", err)
	}
	if len(page2.Items) != 4 || page2.Items[0].ID != "p7" {
		t.Fatalf("unexpected page 2 items: %+v", page2.Items)
	}
	if api.profileCalls != 1 {
		t.Fatalf("paginating author feed must not re-fetch profile; profileCalls=%d", api.profileCalls)
	}

	// Follow creator directly from creator profile card ID ("user:sec-u1").
	act, err := m.Interact(t.Context(), Interaction{Source: ModeDouyin, ID: "user:sec-u1", AuthorID: "sec-u1", Action: "follow", On: true})
	if err != nil {
		t.Fatalf("follow from creator profile: %v", err)
	}
	if !act.Followed || len(api.followCalls) != 1 || api.followCalls[0].uid != "2001" {
		t.Fatalf("follow result = %+v calls = %+v", act, api.followCalls)
	}

	// PlaySession carries AuthorID and AuthorAvatar so the player can open the creator page.
	cdn := fakeCDN(t)
	m.videos.put("vplay", dy.Video{
		ID: "vplay", Desc: "小猫", Author: "姜姜是也", AuthorID: "sec-u1", Avatar: "https://example.com/u1.jpg",
		PlayURL: cdn.URL + "/ok/vplay.mp4",
	})
	scope := newScope(m.e)
	t.Cleanup(scope.release)
	sess, err := m.Play(t.Context(), scope, PlayRequest{Source: ModeDouyin, ID: "vplay"})
	if err != nil {
		t.Fatalf("play video: %v", err)
	}
	if sess.AuthorID != "sec-u1" || sess.AuthorAvatar == "" {
		t.Fatalf("session missing creator info: authorId=%q authorAvatar=%q", sess.AuthorID, sess.AuthorAvatar)
	}
}

func TestDouyinSearchAndAuthorFeedHTTP(t *testing.T) {
	api := &fakeDYAPI{
		videoPages: [][]dy.Video{makeDYVideos("v", 1, 8), makeDYVideos("v", 9, 6), makeDYVideos("v", 15, 3)},
		livePages: [][]dy.Video{{
			{ID: "live:r1", Desc: "撸猫", Author: "主播", AuthorID: "sec-l", Live: &dy.Live{RoomID: "r1", WebRID: "w1", Viewers: "99", HLS: "https://example.com/l.m3u8"}},
		}},
		users:    []dy.User{{ID: "sec-u1", UID: "2001", Name: "猫奴", Followers: 5000, Works: 12}},
		profiles: map[string]dy.User{"sec-u1": {ID: "sec-u1", UID: "2001", Name: "猫奴", Signature: "吸猫日常", Followers: 5000, Works: 12}},
		postPages: map[string][][]dy.Video{
			"sec-u1": {makeDYVideos("u", 1, 4)},
		},
	}
	c := startCore(t, Config{})
	c.modes[ModeDouyin].a = &dyMode{
		e:       c.env,
		testAPI: api,
		pages:   newCursorPages[dy.Video](),
		notes:   newCursorPages[dy.Comment](),
		videos:  newVideoCache(),
		users:   newUserCache(),
	}

	var resp struct {
		Sections []SearchSection `json:"sections"`
	}
	if code := call(t, c, "GET", "/api/v1/search?mode=douyin&q="+url.QueryEscape("猫"), nil, &resp); code != http.StatusOK {
		t.Fatalf("search HTTP %d", code)
	}
	if len(resp.Sections) != 3 || resp.Sections[0].Kind != "user" || resp.Sections[1].Kind != "live" || resp.Sections[2].Kind != "video" {
		t.Fatalf("unexpected sections: %+v", resp.Sections)
	}
	if len(resp.Sections[2].Items) != 14 || resp.Sections[2].NextCursor == "" {
		t.Fatalf("video section len=%d next=%q", len(resp.Sections[2].Items), resp.Sections[2].NextCursor)
	}

	// Paginating search must not fail and returns page 3.
	var pageResp struct {
		Sections []SearchSection `json:"sections"`
	}
	q := "mode=douyin&q=" + url.QueryEscape("猫") + "&cursor=" + url.QueryEscape(resp.Sections[2].NextCursor)
	if code := call(t, c, "GET", "/api/v1/search?"+q, nil, &pageResp); code != http.StatusOK {
		t.Fatalf("search next page HTTP %d", code)
	}
	if len(pageResp.Sections) != 1 || len(pageResp.Sections[0].Items) != 3 {
		t.Fatalf("unexpected next page: %+v", pageResp.Sections)
	}

	// Creator feed endpoint returns hero profile and works.
	var feed FeedPage
	if code := call(t, c, "GET", "/api/v1/modes/douyin/feed?channel="+url.QueryEscape("author:sec-u1"), nil, &feed); code != http.StatusOK {
		t.Fatalf("author feed HTTP %d", code)
	}
	if feed.Hero == nil || feed.Hero.Title != "猫奴" || len(feed.Items) != 4 {
		t.Fatalf("unexpected author feed: hero=%+v items=%d", feed.Hero, len(feed.Items))
	}
}
