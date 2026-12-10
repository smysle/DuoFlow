package app

import (
	"fmt"
	"net/http"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"douyin/internal/dy"
)

// 正在播放 pressed with the video playing far down an author's videos asks
// Douyin once, from its publish time, and the grid then begins at it, with
// 回到最新作品 above; not there, it says so and leaves the grid alone.
func TestWorksPlayingJumpsToVideo(t *testing.T) {
	t.Parallel()
	created := time.Unix(1786357800, 0)
	from := fmt.Sprint(created.UnixMilli() + 1000)
	for _, tc := range []struct {
		name  string
		reply string
		found bool
	}{
		{"found", awemes("v324", "v325", "v326"), true},
		{"gone", awemes("v900"), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c, asked := fakeDouyin(t, func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Query().Get("max_cursor") == from {
					fmt.Fprint(w, tc.reply)
					return
				}
				http.Error(w, "unexpected", http.StatusTeapot)
			})
			a := withRoots(&app{c: c, me: dy.User{ID: "me"}, pages: []*page{stub("推荐", 1)}, posted: make(chan func(), 64)})
			sh := &sheet{v: dy.Video{ID: "v324", AuthorID: "au", Created: created}}
			f := sh.feed(sheetTabAuthor)
			newest := []dy.Video{{ID: "v1"}, {ID: "v2"}, {ID: "v3"}}
			f.items = newest
			f.seeking = true

			a.locatePlaying(sh, f, f.items, false, false, "")
			drain(t, a, func() bool { return !f.busy })

			if n := len(asked()); n != 1 {
				t.Fatalf("asked Douyin %d times, want once", n)
			}
			if q := asked()[0].Query(); q.Get("max_cursor") != from || q.Get("sec_user_id") != "au" {
				t.Fatalf("asked %v, want max_cursor=%s for au", q, from)
			}
			if f.seeking {
				t.Fatal("still seeking")
			}
			if !tc.found {
				if f.startCursor != 0 || len(f.items) != len(newest) || a.toast == "" {
					t.Fatalf("not found: begins at %d, items %d, toast %q", f.startCursor, len(f.items), a.toast)
				}
				return
			}
			if fmt.Sprint(f.startCursor) != from || len(f.items) != 3 || f.items[0].ID != "v324" || f.next == nil || f.done {
				t.Fatalf("found: begins at %d, items %+v, next %v, done %v", f.startCursor, f.items, f.next != nil, f.done)
			}
		})
	}
}

// Binge-watching: TA的作品 jumped to episode 113, then 114 plays next and
// shares the author's grid (followSheet). 114 is newer, above where the grid
// begins: 正在播放 asks Douyin once more, from 114's publish time, rather than
// paging further down to older videos.
func TestWorksPlayingJumpsAgainForANewerVideo(t *testing.T) {
	t.Parallel()
	ep113, ep114 := time.Unix(1786357800, 0), time.Unix(1786444200, 0)
	from113, from114 := fmt.Sprint(ep113.UnixMilli()+1000), fmt.Sprint(ep114.UnixMilli()+1000)
	c, asked := fakeDouyin(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Query().Get("max_cursor") {
		case from113:
			fmt.Fprint(w, awemes("ep113", "ep112"))
		case from114:
			fmt.Fprint(w, awemes("ep114", "ep113", "ep112"))
		default:
			http.Error(w, "unexpected", http.StatusTeapot)
		}
	})
	a := withRoots(&app{c: c, pages: []*page{stub("推荐", 1)}, posted: make(chan func(), 64)})
	prev := &sheet{v: dy.Video{ID: "ep113", AuthorID: "au", Created: ep113}}
	f := prev.feed(sheetTabAuthor)
	f.items, f.seeking = []dy.Video{{ID: "ep200"}}, true
	a.locatePlaying(prev, f, f.items, false, false, "")
	drain(t, a, func() bool { return !f.busy })

	sh := &sheet{v: dy.Video{ID: "ep114", AuthorID: "au", Created: ep114}, author: f}
	f.seeking = true
	a.locatePlaying(sh, f, f.items, false, false, "")
	drain(t, a, func() bool { return !f.busy })

	if n := len(asked()); n != 2 {
		t.Fatalf("asked Douyin %d times, want twice", n)
	}
	if got := asked()[1].Query().Get("max_cursor"); got != from114 {
		t.Fatalf("second ask from %s, want 114's %s", got, from114)
	}
	if f.seeking || len(f.items) == 0 || f.items[0].ID != "ep114" || a.toast != "" {
		t.Fatalf("seeking %v, items %+v, toast %q", f.seeking, f.items, a.toast)
	}
}

// The video playing already among the loaded ones is scrolled to without
// asking Douyin anything.
func TestWorksPlayingLoadedAsksNothing(t *testing.T) {
	t.Parallel()
	c, asked := fakeDouyin(t, func(w http.ResponseWriter, r *http.Request) { http.Error(w, "unexpected", http.StatusTeapot) })
	a := withRoots(&app{c: c, pages: []*page{stub("推荐", 1)}, posted: make(chan func(), 64)})
	sh := &sheet{v: dy.Video{ID: "v5", AuthorID: "au", Created: time.Unix(1786357800, 0)}}
	f := sh.feed(sheetTabAuthor)
	for i := 1; i <= 40; i++ {
		f.items = append(f.items, dy.Video{ID: fmt.Sprint("v", i)})
	}
	f.done, f.seeking = true, true
	a.locatePlaying(sh, f, f.items, false, true, "")
	if f.seeking || f.startCursor != 0 || f.busy || len(asked()) != 0 {
		t.Fatalf("seeking %v, begins at %d, busy %v, asked %d", f.seeking, f.startCursor, f.busy, len(asked()))
	}
}

// In the panel, 正在播放 floats over TA的作品 only while the video playing is
// out of sight, and a press brings the grid to it.
func TestWorksPlayingPill(t *testing.T) {
	t.Parallel()
	p := stub("推荐", 1)
	a := withRoots(&app{pages: []*page{p}})
	tt := newTester(a)
	works := make([]dy.Video, 90)
	for i := range works {
		works[i] = dy.Video{ID: fmt.Sprint("w", i), AuthorID: "au", Author: "作者"}
	}
	show := func(playing int) {
		t.Helper()
		sh := &sheet{done: true, v: works[playing], tab: sheetTabAuthor}
		f := sh.feed(sheetTabAuthor)
		f.items, f.done, f.profile = works, true, &dy.User{}
		a.sheet = sh
		tt.Frame()
		tt.Advance(videoSheetMotion.Duration)
		tt.Frame()
		tt.Advance(videoSheetMotion.Duration)
		tt.Frame()
	}
	show(0)
	if _, ok := tt.Find("正在播放"); ok {
		t.Fatal("正在播放 shows with the video playing in sight")
	}
	show(80)
	shot(t, tt, "works-pill.png")
	pill, ok := tt.Find("正在播放")
	if !ok {
		t.Fatalf("no 正在播放 with the video playing far down: %q", tt.Texts())
	}
	tt.ClickAt(pill.X+pill.W/2, pill.Y+pill.H/2)
	for i := 0; i < 4; i++ {
		tt.Frame()
		tt.Advance(100 * time.Millisecond)
	}
	if first, last := a.sheet.author.list.Visible(); 1+80/3 < first || 1+80/3 > last {
		t.Fatalf("pressed, rows %d-%d show; the video playing is on row %d", first, last, 1+80/3)
	}
	if _, ok := tt.Find("正在播放"); ok {
		t.Fatal("正在播放 still shows with the video playing in sight")
	}
}

// #499: After 正在播放 locates the current video in TA的作品, wheel/Up/Down
// steps along TA的作品 (down = older, up = newer), auto-pages near the end,
// stops at bounds, and returning via Esc restores normal feed stepping.
func TestWorksPlayingLocateThenStepUpDownAndAutoPage(t *testing.T) {
	t.Parallel()
	work := func(id string) dy.Video {
		return dy.Video{ID: id, AuthorID: "au", Author: "作者", Desc: "作品" + id}
	}
	rec := stub("推荐", 3)
	rec.list[0].v = work("w10")
	rec.list[1].v = dy.Video{ID: "rec1", AuthorID: "other", Author: "别人"}
	rec.list[2].v = dy.Video{ID: "rec2", AuthorID: "other2", Author: "别人2"}

	pageCalls := 0
	nextWorks := func() ([]dy.Video, error) {
		pageCalls++
		if pageCalls == 1 {
			return []dy.Video{work("w12"), work("w13")}, nil
		}
		return nil, nil
	}

	a := withRoots(&app{pages: []*page{rec}, posted: make(chan func(), 64)})
	sh := &sheet{done: true, v: rec.list[0].v, tab: sheetTabAuthor}
	f := sh.feed(sheetTabAuthor)
	f.items = []dy.Video{work("w8"), work("w9"), work("w10"), work("w11")}
	f.next = nextWorks
	f.seeking = true
	a.sheet = sh

	a.locatePlaying(sh, f, f.items, false, false, "")
	if !f.located {
		t.Fatal("locatePlaying did not mark feed located")
	}

	stepNow := func(d int) {
		a.lastNav = time.Time{}
		a.step(d)
	}

	// Down (+1) steps to w11 (older in TA的作品), not rec1, and triggers auto-paging.
	stepNow(1)
	if got := a.cur(); got == rec || got.list[got.idx].v.ID != "w11" {
		t.Fatalf("after step(+1): page=%q id=%q, want w11", got.title, got.list[got.idx].v.ID)
	}
	if a.sheet == nil || a.sheet.tab != sheetTabAuthor || a.sheet.v.ID != "w11" || a.sheet.author != f {
		t.Fatalf("sheet after step(+1): %+v", a.sheet)
	}
	drain(t, a, func() bool { return len(a.cur().list) == 6 && !a.cur().fetching })

	// Step down through auto-paged items w12 -> w13, then stop at bottom bound.
	stepNow(1)
	if id := a.cur().list[a.cur().idx].v.ID; id != "w12" {
		t.Fatalf("after second step(+1): id=%q, want w12", id)
	}
	stepNow(1)
	if id := a.cur().list[a.cur().idx].v.ID; id != "w13" {
		t.Fatalf("after third step(+1): id=%q, want w13", id)
	}
	drain(t, a, func() bool { return a.cur().done })
	stepNow(1)
	if id := a.cur().list[a.cur().idx].v.ID; id != "w13" {
		t.Fatalf("past bottom bound: id=%q, want w13", id)
	}

	// Step up back to top bound w8, then stop at top bound.
	for _, want := range []string{"w12", "w11", "w10", "w9", "w8", "w8"} {
		stepNow(-1)
		if id := a.cur().list[a.cur().idx].v.ID; id != want {
			t.Fatalf("step(-1): id=%q, want %q", id, want)
		}
	}

	// Esc closes sheet, second Esc returns to 推荐, restoring normal feed stepping.
	a.escape()
	if a.sheet != nil {
		t.Fatal("first Esc did not close TA的作品 sheet")
	}
	a.escape()
	if a.cur() != rec || rec.idx != 0 {
		t.Fatalf("second Esc did not return to 推荐: page=%q idx=%d", a.cur().title, rec.idx)
	}
	stepNow(1)
	if a.cur() != rec || rec.idx != 1 || rec.list[rec.idx].v.ID != "rec1" {
		t.Fatalf("after returning to 推荐, step(+1) gave page=%q idx=%d", a.cur().title, rec.idx)
	}
}

// #499: After jumpWorks locates a distant video, up stops at the top bound and
// down steps to the older work; closing TA的作品 before stepping restores the
// underlying recommend feed immediately.
func TestWorksPlayingJumpThenStepAndCloseRestoresFeed(t *testing.T) {
	t.Parallel()
	created := time.Unix(1786357800, 0)
	from := fmt.Sprint(created.UnixMilli() + 1000)

	t.Run("jump_bounds_and_step", func(t *testing.T) {
		c, _ := fakeDouyin(t, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Query().Get("max_cursor") == from {
				fmt.Fprint(w, awemes("v324", "v325", "v326"))
				return
			}
			fmt.Fprint(w, `{"status_code":0,"has_more":0,"aweme_list":[]}`)
		})
		rec := stub("推荐", 2)
		rec.list[0].v = dy.Video{ID: "v324", AuthorID: "au", Author: "作者", Created: created}
		rec.list[1].v = dy.Video{ID: "rec1", AuthorID: "other", Author: "别人"}
		a := withRoots(&app{c: c, pages: []*page{rec}, posted: make(chan func(), 64)})
		sh := &sheet{done: true, v: rec.list[0].v, tab: sheetTabAuthor}
		f := sh.feed(sheetTabAuthor)
		f.items = []dy.Video{{ID: "v1"}}
		f.seeking = true
		a.sheet = sh

		a.locatePlaying(sh, f, f.items, false, false, "")
		drain(t, a, func() bool { return !f.busy })
		if !f.located {
			t.Fatal("jumpWorks did not mark feed located")
		}

		// At top of jumped list: Up (-1) stays bounded and does not leave TA的作品.
		a.lastNav = time.Time{}
		a.step(-1)
		if a.cur() != rec || rec.idx != 0 {
			t.Fatalf("step(-1) at jump top changed feed: page=%q idx=%d", a.cur().title, rec.idx)
		}

		// Down (+1) advances to v325 in TA的作品.
		a.lastNav = time.Time{}
		a.step(1)
		if a.cur() == rec || a.cur().list[a.cur().idx].v.ID != "v325" {
			t.Fatalf("step(+1) after jump: page=%q id=%q, want v325", a.cur().title, a.cur().list[a.cur().idx].v.ID)
		}
	})

	t.Run("close_sheet_restores_feed", func(t *testing.T) {
		rec := stub("推荐", 2)
		rec.list[0].v = dy.Video{ID: "w1", AuthorID: "au", Author: "作者"}
		rec.list[1].v = dy.Video{ID: "rec1", AuthorID: "other", Author: "别人"}
		a := withRoots(&app{pages: []*page{rec}, posted: make(chan func(), 64)})
		sh := &sheet{done: true, v: rec.list[0].v, tab: sheetTabAuthor}
		f := sh.feed(sheetTabAuthor)
		f.items = []dy.Video{{ID: "w0", AuthorID: "au"}, {ID: "w1", AuthorID: "au"}, {ID: "w2", AuthorID: "au"}}
		f.done, f.seeking = true, true
		a.sheet = sh

		a.locatePlaying(sh, f, f.items, false, true, "")
		if !f.located {
			t.Fatal("locatePlaying did not mark feed located")
		}
		a.escape() // closes TA的作品 sheet
		if a.sheet != nil {
			t.Fatal("sheet still open after Esc")
		}
		a.lastNav = time.Time{}
		a.step(1)
		if a.cur() != rec || rec.idx != 1 || rec.list[rec.idx].v.ID != "rec1" {
			t.Fatalf("closing sheet did not restore 推荐 stepping: page=%q idx=%d", a.cur().title, rec.idx)
		}
	})
}

// #499: Stepping along TA的作品 after 正在播放 locate keeps 播放中 and scroll
// synced so the active work stays visible without re-showing 正在播放.
func TestWorksPlayingStepKeepsScrollSynced(t *testing.T) {
	t.Parallel()
	works := make([]dy.Video, 90)
	for i := range works {
		works[i] = dy.Video{ID: fmt.Sprint("w", i), AuthorID: "au", Author: "作者"}
	}
	rec := stub("推荐", 2)
	rec.list[0].v = works[80]
	rec.list[1].v = dy.Video{ID: "rec1", AuthorID: "other", Author: "别人"}
	a := withRoots(&app{pages: []*page{rec}, posted: make(chan func(), 64)})
	tt := newTester(a)

	sh := &sheet{done: true, v: works[80], tab: sheetTabAuthor}
	f := sh.feed(sheetTabAuthor)
	f.items, f.done, f.profile = works, true, &dy.User{}
	a.sheet = sh
	tt.Frame()
	tt.Advance(videoSheetMotion.Duration)
	tt.Frame()
	tt.Advance(videoSheetMotion.Duration)
	tt.Frame()

	pill, ok := tt.Find("正在播放")
	if !ok {
		t.Fatalf("missing 正在播放 pill: %q", tt.Texts())
	}
	tt.ClickAt(pill.X+pill.W/2, pill.Y+pill.H/2)
	for range 4 {
		tt.Frame()
		tt.Advance(100 * time.Millisecond)
	}

	// Step down 9 items (3 rows) via Down arrow key and verify 播放中 stays in view.
	for i := 81; i <= 89; i++ {
		a.lastNav = time.Time{}
		tt.Key(0, ui.KeyDown)
		tt.Frame()
		if got := a.cur().list[a.cur().idx].v.ID; got != fmt.Sprint("w", i) {
			t.Fatalf("after KeyDown to %d: got %q", i, got)
		}
	}
	for range 3 {
		tt.Frame()
		tt.Advance(100 * time.Millisecond)
	}
	if first, last := a.sheet.author.list.Visible(); 1+89/3 < first || 1+89/3 > last {
		t.Fatalf("after stepping to w89, rows %d-%d visible, want row %d", first, last, 1+89/3)
	}
	if _, ok := tt.Find("正在播放"); ok {
		t.Fatal("正在播放 reappeared while stepping along TA的作品")
	}
}
