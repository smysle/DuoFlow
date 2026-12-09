package app

import (
	"fmt"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"douyin/internal/dy"
)

func chapterTestApp(t *testing.T, chaps []dy.Chapter, at time.Duration) (*app, *slot, *ui.Tester) {
	t.Helper()
	p := stub("推荐", 2)
	s := p.list[0]
	ready(t, s)
	s.dec = &paced{}
	s.dec.done.Store(int64(at))
	s.v.Duration = 5 * time.Minute
	s.v.Chapters = chaps
	ready(t, p.list[1])
	p.list[1].v.Duration = 2 * time.Minute

	a := withRoots(&app{pages: []*page{p}})
	tt := newTester(a)
	tt.Frame()
	return a, s, tt
}

func TestDouyinNoChaptersHidesButtonAndShortcut(t *testing.T) {
	t.Parallel()
	a, _, tt := chapterTestApp(t, nil, 15*time.Second)

	if _, ok := tt.Find("章节要点"); ok {
		t.Fatalf("chapters button should not show when video has no chapters; texts=%q", tt.Texts())
	}
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if a.chaptersOpen {
		t.Fatal("KeyO should not open chapters menu when video has no chapters")
	}
}

func TestDouyinChaptersListHighlightSeekAndClose(t *testing.T) {
	t.Parallel()
	chaps := []dy.Chapter{
		{At: 0, Title: "片头引入"},
		{At: 35 * time.Second, Title: "核心演示与细节"},
		{At: 2 * time.Minute, Title: "总结与问答"},
	}
	a, s, tt := chapterTestApp(t, chaps, 45*time.Second)

	// Chip reflects the active chapter at 45s.
	if _, ok := tt.Find("章节要点"); !ok {
		t.Fatalf("missing chapters button; texts=%q", tt.Texts())
	}
	if !tt.HasText("章节") || !tt.HasText(" · 核心演示与细节") {
		t.Fatalf("expected active chapter chip text, got %q", tt.Texts())
	}

	if err := tt.Click("章节要点"); err != nil {
		t.Fatalf("click chapters button: %v", err)
	}
	tt.Frame()
	if !a.chaptersOpen {
		t.Fatal("clicking chapters button did not open menu")
	}
	if !tt.HasText("章节要点") || !tt.HasText("共 3 章") {
		t.Fatalf("chapter list header missing: %q", tt.Texts())
	}

	// All timestamps and titles render, and only the active chapter is checked.
	checked := map[string]bool{}
	for _, node := range tt.AccessAll() {
		if node.Role == ui.RoleMenuItemRadio {
			checked[node.Name] = node.Checked
		}
	}
	wantRows := []struct {
		ts, title string
		active    bool
	}{
		{"00:00", "片头引入", false},
		{"00:35", "核心演示与细节", true},
		{"02:00", "总结与问答", false},
	}
	for _, w := range wantRows {
		if !tt.HasText(w.ts) || !tt.HasText(w.title) {
			t.Fatalf("missing chapter row %s %s in %q", w.ts, w.title, tt.Texts())
		}
		label := w.ts + " · " + w.title
		got, ok := checked[label]
		if !ok {
			t.Fatalf("missing menuitemradio %q in %v", label, checked)
		}
		if got != w.active {
			t.Fatalf("chapter %q checked=%v, want %v", label, got, w.active)
		}
	}

	// Clicking a chapter seeks to its timestamp and closes the menu.
	if err := tt.Click("02:00 · 总结与问答"); err != nil {
		t.Fatalf("click chapter row: %v", err)
	}
	tt.Frame()
	if a.chaptersOpen {
		t.Fatal("clicking a chapter did not close menu")
	}
	if got := time.Duration(s.dec.to.Load() - 1); got != 2*time.Minute {
		t.Fatalf("seek target = %v, want 2m0s", got)
	}
}

func TestDouyinChaptersShortcutFocusAndDismissal(t *testing.T) {
	t.Parallel()
	chaps := []dy.Chapter{
		{At: 0, Title: "序幕"},
		{At: time.Minute, Title: "正片"},
	}
	a, _, tt := chapterTestApp(t, chaps, 10*time.Second)

	// Shortcut O toggles open and closed when no text input is focused.
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if !a.chaptersOpen {
		t.Fatal("KeyO did not open chapters menu")
	}
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if a.chaptersOpen {
		t.Fatal("second KeyO did not close chapters menu")
	}

	// Typing into the danmaku input blocks KeyO from toggling the menu.
	tt.SetSize(1360, 800)
	tt.Frame()
	tt.Frame()
	if err := tt.Click("弹幕内容"); err != nil {
		t.Fatalf("focus danmaku input: %v", err)
	}
	tt.Frame()
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if a.chaptersOpen {
		t.Fatal("KeyO should not open chapters menu while text input is focused")
	}

	// Unfocus input, open with O, then Escape closes popover without leaving theater.
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	a.theater = true
	tt.Frame()
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if !a.chaptersOpen {
		t.Fatal("KeyO in theater mode did not open chapters menu")
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if a.chaptersOpen || !a.theater {
		t.Fatalf("Escape should close chapters only: chaptersOpen=%v theater=%v", a.chaptersOpen, a.theater)
	}
	a.theater = false
	tt.Frame()

	// Opening another bar menu closes chaptersOpen.
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if err := tt.Click("倍速：倍速"); err != nil {
		t.Fatalf("click speed menu: %v", err)
	}
	tt.Frame()
	if a.chaptersOpen || !a.speedOpen {
		t.Fatalf("opening speed menu should close chapters: chaptersOpen=%v speedOpen=%v", a.chaptersOpen, a.speedOpen)
	}
	a.speedOpen = false
	tt.Frame()

	// Clear mode closes an open chapters menu.
	tt.Key(0, ui.KeyO)
	tt.Frame()
	tt.Key(0, ui.KeyJ)
	tt.Frame()
	if a.chaptersOpen || !a.clear {
		t.Fatalf("clear mode should close chapters: chaptersOpen=%v clear=%v", a.chaptersOpen, a.clear)
	}
	a.setClear(false)
	tt.Frame()

	// Switching videos closes chaptersOpen.
	tt.Key(0, ui.KeyO)
	tt.Frame()
	tt.Key(0, ui.KeyDown)
	tt.Frame()
	if a.chaptersOpen {
		t.Fatal("switching videos should close chapters menu")
	}
}

func TestDouyinChaptersNarrowBarAndManyChaptersScroll(t *testing.T) {
	t.Parallel()
	chaps := make([]dy.Chapter, 24)
	for i := range chaps {
		chaps[i] = dy.Chapter{
			At:    time.Duration(i*10) * time.Second,
			Title: fmt.Sprintf("第%d部分 长标题用于验证滚动与裁剪行为", i+1),
		}
	}
	a, _, tt := chapterTestApp(t, chaps, 150*time.Second)

	// Open the 24-chapter menu and ensure the popup stays bounded inside the window.
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if !a.chaptersOpen {
		t.Fatal("chapters menu failed to open")
	}
	head, ok := tt.Find("共 24 章")
	if !ok {
		t.Fatalf("missing chapter count header in %q", tt.Texts())
	}
	if head.Y < 0 {
		t.Fatalf("chapter popup clipped past top of window: head=%+v", head)
	}
	a.chaptersOpen = false

	// Narrow window with comments open beside the video still fits bar controls.
	a.sheet = &sheet{done: true}
	tt.SetSize(960, 620)
	tt.Frame()
	tt.Frame()
	bar, ok := tt.Find("进度")
	if !ok {
		t.Fatal("missing progress bar in narrow window")
	}
	left, right := bar.X-12, bar.X+bar.W+12
	for _, label := range []string{"暂停", "章节要点", "网页全屏", "全屏"} {
		r, ok := tt.Find(label)
		if !ok {
			t.Fatalf("narrow window missing %q", label)
		}
		if r.X < left || r.X+r.W > right {
			t.Fatalf("narrow window control %q out of bounds [%.0f, %.0f]: %+v", label, left, right, r)
		}
	}
}

func TestDouyinChaptersKeepsControlsVisiblePastTimeout(t *testing.T) {
	t.Parallel()
	chaps := []dy.Chapter{
		{At: 0, Title: "片头"},
		{At: time.Minute, Title: "正片"},
	}
	a, _, tt := chapterTestApp(t, chaps, 10*time.Second)

	bar, ok := tt.Find("进度")
	if !ok {
		t.Fatal("controls should show initially")
	}
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if !a.chaptersOpen {
		t.Fatal("chapters menu should open via O")
	}
	tt.Move(bar.X+bar.W/2, bar.Y-200)
	tt.Advance(controlsHideAfter + 500*time.Millisecond)
	tt.Frame()
	tt.Advance(250 * time.Millisecond)
	tt.Frame()
	if _, ok := tt.Find("进度"); !ok {
		t.Fatal("chapters menu open: controls bar should stay visible past timeout")
	}
}
