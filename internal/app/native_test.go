package app

import (
	"errors"
	"testing"

	"douyin/internal/dy"
	"douyin/internal/media"
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
)

func TestNativeVideoLayerReleasedBeforePaint(t *testing.T) {
	surface := nativeSurface{window: &mygo.Window{}}
	tt := ui.NewTester(func(c *ui.Context) {
		ui.Box(c).Fill().Children(func() {
			stream := &streamPlayer{native: true, layer: &media.Layer{}, err: errors.New("playback failed")}
			surface.video(c, stream, false, ui.Element{}, 0).Size(100, 100)
			stream.layer = nil
		})
	}, 200, 160)
	tt.Frame()
}

func TestNativeBackgroundMasksWebPageAndScrollCorners(t *testing.T) {
	surface := nativeSurface{player: &streamPlayer{layer: &media.Layer{}}, radius: 12}
	tt := ui.NewTester(func(c *ui.Context) {
		ui.Box(c).Fill().Children(func() {
			ui.Box(c).Absolute().Top(0).Bottom(0).Left(0).Right(0).Background(ui.Hex("#ff0000")).ZIndex(-2) // page under the app
			surface.background(c, pal.bg)
			ui.Box(c).Size(12, 12).Background(ui.Hex("#00ff00")) // ordinary foreground UI, above the mask
			surface.viewport = ui.Box(c).Absolute().Left(70).Top(20).Size(100, 100)
			surface.element = ui.Box(c).Absolute().Left(50).Top(40).Size(100, 100)
		})
	}, 200, 160)
	tt.Frame()
	image := tt.Image()
	if foreground := image.RGBAAt(5, 5); foreground.G < 250 || foreground.R > 5 {
		t.Fatalf("background mask covered foreground UI: %v", foreground)
	}
	hidden := image.RGBAAt(180, 70)
	for _, point := range [][2]int{{60, 70}, {80, 130}, {149, 41}} {
		if got := image.RGBAAt(point[0], point[1]); got != hidden {
			t.Fatalf("page escaped video viewport/corner at %v: %v", point, got)
		}
	}
	if hole := image.RGBAAt(80, 70); hole.R < 250 || hole.G > 5 {
		t.Fatalf("video viewport was painted over: %v", hole)
	}
	surface.player = nil
	tt.Frame()
	if got := tt.Image().RGBAAt(80, 70); got != hidden {
		t.Fatalf("hidden video left the page exposed: %v", got)
	}
}

// #558: unmounted/hidden native layers must not report videoPictureReady so
// the stage keeps its opaque cover until PlaceInFit has mounted and flushed.
func TestVideoPictureReadyRequiresVisibleMountedNativeLayer(t *testing.T) {
	t.Parallel()
	unmounted := &streamPlayer{native: true, layer: &media.Layer{}}
	if videoPictureReady(unmounted) {
		t.Fatal("unmounted native layer reported videoPictureReady=true")
	}
	if nativeVideoReady(unmounted) {
		t.Fatal("unmounted native layer reported nativeVideoReady=true")
	}
}

// #558: retiring a visible native player pauses it immediately, keeps its
// frozen layer alive across one Metal frame so the opaque cover/slide lands
// first, closes it on the next frame, and bounds rapid consecutive swipes to
// at most one retiring player.
func TestNativeSurfaceRetireDefersCloseAndBoundsRapidSwipes(t *testing.T) {
	t.Parallel()
	win := &mygo.Window{}
	var s nativeSurface
	s.window = win

	// Helper stream players without media.Live: Close() only marks closed=true
	// when live is nil, so guard via closed check (skip live.Close by setting live=nil).
	makePlayer := func() *streamPlayer {
		return &streamPlayer{native: true}
	}

	// 1) Normal switch: pause immediately, survive Frame 1, close on Frame 2.
	p1 := makePlayer()
	s.player = p1
	if !s.retireVisible(p1) {
		t.Fatal("retireVisible returned false")
	}
	if !p1.paused {
		t.Fatal("retired player was not paused immediately")
	}
	if s.player != nil {
		t.Fatal("retired player remained active on surface")
	}
	if p1.closed {
		t.Fatal("retired player closed synchronously before next opaque frame")
	}
	// Frame 1: opaque cover/slide paints; retiring stays alive until presented.
	s.begin(win)
	s.end()
	if p1.closed {
		t.Fatal("retired player closed during Frame 1 before Metal presented")
	}
	// Frame 2: Frame 1 is now on screen; retiring closes cleanly.
	s.begin(win)
	s.end()
	if !p1.closed || s.retiring != nil {
		t.Fatalf("Frame 2 did not close retiring player: closed=%v retiring=%v", p1.closed, s.retiring)
	}

	// 2) Rapid consecutive swipes: retiring a second player immediately closes
	// the previous retiring player so resources never accumulate.
	p2 := makePlayer()
	p3 := makePlayer()
	s.player = p2
	s.retireVisible(p2)
	s.player = p3
	s.retireVisible(p3)
	if !p2.closed {
		t.Fatal("superseded retiring player was not closed immediately on rapid swipe")
	}
	if p3.closed || s.retiring != p3 {
		t.Fatal("newest retiring player did not stay deferred")
	}

	// 3) Modal overlay (s.off) closes retiring immediately so it cannot cover WebViews.
	s.begin(win)
	s.off = true
	s.end()
	s.off = false
	if !p3.closed || s.retiring != nil {
		t.Fatal("s.off did not immediately close retiring player")
	}

	// 4) hide() (mode switch / window close) closes retiring immediately.
	p4 := makePlayer()
	s.player = p4
	s.retireVisible(p4)
	s.hide()
	if !p4.closed || s.retiring != nil {
		t.Fatal("hide() did not immediately close retiring player")
	}

	// 5) Same-window non-retire transition (e.g. held player) defers hiding by
	// one presented frame and cancels cleanly if the player resumes on the next frame.
	p5 := &streamPlayer{native: true, layer: &media.Layer{}}
	s.player = p5
	s.begin(win) // prevPlayer = p5, player = nil
	s.end()      // Frame 1: defers hide (hideFrames 2 -> 1)
	if s.hidingPlayer != p5 || s.hideFrames != 1 {
		t.Fatalf("after Frame 1: hidingPlayer=%v hideFrames=%d, want p5 and 1", s.hidingPlayer, s.hideFrames)
	}
	// Resuming p5 on the next frame cancels the pending hide.
	s.begin(win)
	s.player = p5
	s.end()
	if s.hidingPlayer != nil || s.hideFrames != 0 {
		t.Fatalf("resuming player did not cancel deferred hide: hidingPlayer=%v hideFrames=%d", s.hidingPlayer, s.hideFrames)
	}
}

// #558: rapid consecutive swipes must still preload upcoming video posters even
// while the current slot has not finished opening its video stream yet.
func TestRapidSwipePreloadsUpcomingPosters(t *testing.T) {
	t.Parallel()
	im := newImages(func(string) ([]byte, error) {
		return nil, errors.New("stub")
	}, func(func()) {})
	p := &page{title: "推荐", done: true, list: []*slot{
		{v: dy.Video{ID: "0", Poster: "https://example.test/p0.jpg"}, loading: true},
		{v: dy.Video{ID: "1", Poster: "https://example.test/p1.jpg"}},
		{v: dy.Video{ID: "2", Poster: "https://example.test/p2.jpg"}},
		{v: dy.Video{ID: "3", Poster: "https://example.test/p3.jpg"}},
	}}
	a := withRoots(&app{pages: []*page{p}, img: im})
	a.preloadNextVideo(p)

	for _, want := range []string{"https://example.test/p0.jpg", "https://example.test/p1.jpg", "https://example.test/p2.jpg"} {
		if im.m[want] == nil {
			t.Fatalf("poster %q was not queued for preload while current slot is still loading", want)
		}
	}
	if im.m["https://example.test/p3.jpg"] != nil {
		t.Fatal("poster 3 steps ahead should not be eagerly fetched")
	}
}
