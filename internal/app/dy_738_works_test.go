package app

import (
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"douyin/internal/dy"
)

// #738: TA的作品 opened by F or the avatar finds the video playing, so ↓ and
// ↑ go through the author's videos rather than 推荐, and Esc goes back to
// 推荐 at the video it left.
func TestAuthorWorksOpenedBrowsesTheAuthor(t *testing.T) {
	t.Parallel()
	base := time.Unix(1786357800, 0).Unix()
	var chrono []timelinePost
	for i, id := range []string{"w0", "w1", "w2", "w3"} {
		chrono = append(chrono, timelinePost{id: id, sec: base - int64(i)*86400})
	}
	for _, entry := range []string{"F", "avatar"} {
		t.Run(entry, func(t *testing.T) {
			t.Parallel()
			c, _ := fakeDouyin(t, serveAuthorTimeline(nil, chrono))
			rec := stub("推荐", 3)
			rec.list[0].v = dy.Video{ID: "w1", AuthorID: "au", Author: "作者", Created: time.Unix(base-86400, 0)}
			rec.list[1].v = dy.Video{ID: "rec1", AuthorID: "other", Author: "别人"}
			rec.list[2].v = dy.Video{ID: "rec2", AuthorID: "other2", Author: "别人2"}
			ready(t, rec.list[0])
			a := withRoots(&app{c: c, pages: []*page{rec}, posted: make(chan func(), 256)})
			tt := newTester(a)
			pump := func(what string, want func() bool) {
				t.Helper()
				for deadline := time.Now().Add(5 * time.Second); !want(); {
					if time.Now().After(deadline) {
						t.Fatalf("timed out waiting for %s", what)
					}
					select {
					case fn := <-a.posted:
						fn()
					default:
						tt.Advance(16 * time.Millisecond)
					}
				}
			}
			key := func(k ui.Key) {
				t.Helper()
				a.lastNav = time.Time{}
				tt.Key(0, k)
				tt.Advance(16 * time.Millisecond)
			}
			playing := func() string { p := a.cur(); return p.list[p.idx].v.ID }

			tt.Frame()
			if entry == "F" {
				key(ui.KeyF)
			} else if err := tt.Click("TA的作品"); err != nil {
				t.Fatal(err)
			}
			pump("TA的作品 to find w1", func() bool {
				return a.sheet != nil && a.sheet.tab == sheetTabAuthor && a.sheet.author.located
			})

			for _, want := range []string{"w2", "w3"} {
				key(ui.KeyDown)
				if a.cur() == rec || playing() != want {
					t.Fatalf("↓ played %q on %q, want %s", playing(), a.cur().title, want)
				}
			}
			for _, want := range []string{"w2", "w1", "w0"} {
				key(ui.KeyUp)
				if a.cur() == rec || playing() != want {
					t.Fatalf("↑ played %q on %q, want %s", playing(), a.cur().title, want)
				}
			}
			if a.sheet == nil || a.sheet.v.ID != "w0" {
				t.Fatal("TA的作品 did not follow the author's video playing")
			}

			key(ui.KeyEscape)
			if a.sheet != nil {
				t.Fatal("Esc left TA的作品 open")
			}
			key(ui.KeyEscape)
			if a.cur() != rec || rec.idx != 0 {
				t.Fatalf("Esc went to %q at %d, want 推荐 at 0", a.cur().title, rec.idx)
			}
			key(ui.KeyDown)
			if a.cur() != rec || playing() != "rec1" {
				t.Fatalf("↓ back in 推荐 played %q", playing())
			}
		})
	}
}
