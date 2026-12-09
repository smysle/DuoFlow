package app

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"douyin/internal/dy"
	"douyin/internal/media"
)

// #392: A fresh feed batch prewarms connections for its first 3 VOD items
// (skipping live rooms and photo albums), and preloadNextVideo prewarms the
// video two steps ahead (idx + 2*step) with deduplication.
func TestPrewarmAdjacentAndListHeadDeduplicated(t *testing.T) {
	t.Parallel()
	var (
		mu     sync.Mutex
		warmed []string
		wg     sync.WaitGroup
	)
	record := func(_ context.Context, rawURL string, _ media.StreamOptions) error {
		defer wg.Done()
		mu.Lock()
		warmed = append(warmed, rawURL)
		mu.Unlock()
		return nil
	}

	batch := []dy.Video{
		{ID: "v0", PlayURL: "https://cdn.example.com/v0.mp4"},
		{ID: "live", PlayURL: "https://cdn.example.com/live.flv", Live: &dy.Live{RoomID: "r1"}},
		{ID: "album", Album: &dy.PhotoAlbum{Photos: []dy.Photo{{URL: "https://cdn.example.com/p1.jpg"}}}},
		{ID: "v1", PlayURL: "https://cdn.example.com/v1.mp4"},
		{ID: "v2", PlayURL: "https://cdn.example.com/v2.mp4"},
		{ID: "v3", PlayURL: "https://cdn.example.com/v3.mp4"},
		{ID: "v4", PlayURL: "https://cdn.example.com/v4.mp4"},
	}

	p := &page{
		title: "推荐",
		next: func() ([]dy.Video, error) {
			return batch, nil
		},
	}
	a := withRoots(&app{
		pages:  []*page{p},
		posted: make(chan func(), 16),
	})
	a.prewarm.fn = record
	tt := newTester(a)

	// 1. Fresh list load triggers HEAD prewarm for first 3 playable VODs: v0, v1, v2.
	wg.Add(3)
	a.more(p)
	waitFor(t, a, tt, func() bool { return len(p.list) == len(batch) })
	wg.Wait()

	mu.Lock()
	gotInit := slices.Clone(warmed)
	slices.Sort(gotInit)
	mu.Unlock()
	wantInit := []string{
		"https://cdn.example.com/v0.mp4",
		"https://cdn.example.com/v1.mp4",
		"https://cdn.example.com/v2.mp4",
	}
	if !slices.Equal(gotInit, wantInit) {
		t.Fatalf("initial batch prewarm = %v, want %v", gotInit, wantInit)
	}

	// 2. Playing at index 3 (v1): idx + 2*step = index 5 (v3) gets prewarmed once;
	// calling preloadNextVideo repeatedly deduplicates v3.
	p.idx = 3
	ready(t, p.list[3])
	wg.Add(1)
	a.preloadNextVideo(p)
	a.preloadNextVideo(p) // deduplicated: must not invoke record again
	wg.Wait()

	mu.Lock()
	countV3 := 0
	for _, u := range warmed {
		if u == "https://cdn.example.com/v3.mp4" {
			countV3++
		}
	}
	mu.Unlock()
	if countV3 != 1 {
		t.Fatalf("v3 prewarm count = %d, want 1 (all=%v)", countV3, warmed)
	}
}

// #392: End-to-end connection prewarm sends a lightweight HEAD request through
// the proxy's upstream client without downloading video bytes.
func TestPrewarmSendsRealHEADRequest(t *testing.T) {
	t.Parallel()
	var headCount atomic.Int32
	done := make(chan struct{}, 2)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodHead {
			headCount.Add(1)
			select {
			case done <- struct{}{}:
			default:
			}
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()

	p := &page{
		title: "推荐",
		done:  true,
		list: []*slot{
			{v: dy.Video{ID: "v0", PlayURL: srv.URL + "/0.mp4"}},
			{v: dy.Video{ID: "v1", PlayURL: srv.URL + "/1.mp4"}},
			{v: dy.Video{ID: "v2", PlayURL: srv.URL + "/2.mp4"}},
		},
	}
	ready(t, p.list[0])
	a := withRoots(&app{pages: []*page{p}})
	a.preloadNextVideo(p)
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for background HEAD prewarm of idx+2")
	}
	if headCount.Load() != 1 {
		t.Fatalf("HEAD count = %d, want 1", headCount.Load())
	}
}

// #392: Browsing to the second-to-last video (p.idx >= len(p.list)-2) triggers
// async next-page prefetch so the user does not stall on the final item.
func TestFeedPrefetchesNextPageAtSecondToLast(t *testing.T) {
	t.Parallel()
	var fetches atomic.Int32
	p := &page{
		title: "推荐",
		next: func() ([]dy.Video, error) {
			n := fetches.Add(1)
			return []dy.Video{
				{ID: fmt.Sprintf("extra-%d-a", n)},
				{ID: fmt.Sprintf("extra-%d-b", n)},
			}, nil
		},
	}
	for i := range 8 {
		p.list = append(p.list, &slot{v: dy.Video{ID: fmt.Sprintf("init-%d", i)}, loading: true})
	}
	a := withRoots(&app{
		pages:  []*page{p},
		posted: make(chan func(), 16),
	})
	tt := newTester(a)

	// At index 0 of 8, not yet near the tail.
	a.fill()
	if fetches.Load() != 0 {
		t.Fatalf("prefetched too early at idx=0/8: fetches=%d", fetches.Load())
	}

	// Step to the second-to-last item (idx == len-2 == 6): must trigger next page automatically.
	a.moveVideo(p, len(p.list)-2, 1, time.Now())
	waitFor(t, a, tt, func() bool { return fetches.Load() >= 1 && len(p.list) >= 10 })
	if len(p.list) < 10 {
		t.Fatalf("expected prefetched items appended, len(list)=%d", len(p.list))
	}
}

// #392: After a seek, if playback stays stalled past 300ms the centered
// "正在缓冲…" pill appears; once position advances (or paused) it disappears.
func TestSeekBufferingOverlayShowsAfter300msAndClearsOnProgress(t *testing.T) {
	t.Parallel()
	a, tt, s := newPlayingShortVideo(t)
	a.now = tt.Now
	dec := s.dec

	// Start playback at 5s and seek to 30s while decoder stalls at 5s.
	dec.done.Store(int64(5 * time.Second))
	a.seek(s, 30*time.Second)
	tt.Frame()

	// Before 300ms: buffering pill must stay hidden.
	tt.Advance(200 * time.Millisecond)
	if tt.HasText("正在缓冲…") {
		t.Fatal("buffering pill appeared before 300ms threshold")
	}

	// Past 300ms with decoder still stalled: centered buffering pill appears.
	tt.Advance(150 * time.Millisecond)
	if !tt.HasText("正在缓冲…") {
		t.Fatalf("buffering pill missing after 350ms stall: texts=%q", tt.Texts())
	}

	// English locale maps "正在缓冲…" via douyin_accel_i18n.go without touching i18n_en.go.
	if got := enText["正在缓冲…"]; got != "Buffering…" {
		t.Fatalf("enText[正在缓冲…] = %q, want %q", got, "Buffering…")
	}

	// Decoder lands at target 30s and advances to 30.2s: pill clears immediately.
	dec.done.Store(int64(30*time.Second + 200*time.Millisecond))
	tt.Frame()
	if tt.HasText("正在缓冲…") {
		t.Fatalf("buffering pill did not clear once playback progressed: texts=%q", tt.Texts())
	}

	// Paused state never displays the buffering pill even after a long seek stall.
	dec.done.Store(int64(10 * time.Second))
	a.seek(s, 45*time.Second)
	a.paused = true
	tt.Advance(500 * time.Millisecond)
	if tt.HasText("正在缓冲…") {
		t.Fatal("buffering pill appeared while paused")
	}
}
