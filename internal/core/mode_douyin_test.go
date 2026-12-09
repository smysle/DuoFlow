package core

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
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
