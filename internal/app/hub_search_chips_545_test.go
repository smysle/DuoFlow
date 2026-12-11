package app

import (
	"errors"
	"image/color"
	"math"
	"net/http"
	"net/url"
	"testing"

	"douyin/internal/dy"
	"douyin/internal/hub"
)

// #545: Search history dropdown displays wrapping horizontal chips with
// color-coded sources, supports expand/collapse when many terms exist, and
// preserves click-to-search, per-chip delete, and clear-all without losing
// search focus.
func TestHubRecentSearchChipsWrapColorAndExpand(t *testing.T) {
	dt := http.DefaultTransport
	t.Cleanup(func() { http.DefaultTransport = dt })
	http.DefaultTransport = &http.Transport{Proxy: func(*http.Request) (*url.URL, error) { return nil, errors.New("offline") }}
	dc, err := dy.New()
	if err != nil {
		t.Fatal(err)
	}
	a := newHubApp(t)
	a.c = dc
	a.hot = []dy.Hot{
		{Word: "热搜第一", Value: 1200000},
		{Word: "热搜第二", Value: 980000},
	}

	// Record 13 searches across multiple sources (oldest first; newest appear first).
	entries := []struct {
		text string
		src  hub.Source
	}{
		{"老词十三", hub.Douyin},
		{"老词十二", hub.Bili},
		{"老词十一", hub.Hongguo},
		{"番茄小说", hub.Fanqie},
		{"人人美剧", hub.Renren},
		{"游戏直播", hub.Live},
		{"喜马播客", hub.Ximalaya},
		{"红果短剧", hub.Hongguo},
		{"TikTok舞", hub.TikTok},
		{"油管教程", hub.YouTube},
		{"B站鬼畜", hub.Bili},
		{"抖音萌宠", hub.Douyin},
		{"极客评测", hub.Bili},
	}
	for _, e := range entries {
		a.hub.RecordSearch(e.text, e.src)
	}

	tt := newTester(a)
	tt.SetSize(1100, 760)
	a.orbit.theme = "dark"
	tt.Frame()

	if err := tt.Click("搜索"); err != nil {
		t.Fatal(err)
	}
	tt.Frame()

	if !tt.HasText("搜索历史") || !tt.HasText("清空") {
		t.Fatalf("missing 搜索历史 header/clear: %q", tt.Texts())
	}

	// Initially collapsed: newest 10 terms visible, oldest 3 hidden behind 展开更多.
	if !tt.HasText("极客评测") || !tt.HasText("番茄小说") {
		t.Fatalf("expected newest 10 terms visible: %q", tt.Texts())
	}
	if tt.HasText("老词十一") || tt.HasText("老词十二") || tt.HasText("老词十三") {
		t.Fatalf("collapsed state leaked older terms: %q", tt.Texts())
	}
	if !tt.HasText("展开更多") {
		t.Fatalf("expected 展开更多 toggle when > %d terms: %q", hubRecentCollapsedLimit, tt.Texts())
	}

	// Verify horizontal wrapping: first two short chips share a row (same Y, second to the right),
	// and later chips wrap onto lower rows (strictly greater Y).
	r0, ok0 := tt.Find("极客评测")
	r1, ok1 := tt.Find("抖音萌宠")
	r9, ok9 := tt.Find("番茄小说")
	if !ok0 || !ok1 || !ok9 {
		t.Fatalf("missing chips: ok0=%v ok1=%v ok9=%v", ok0, ok1, ok9)
	}
	if math.Abs(float64(r0.Y-r1.Y)) > 2 || r1.X <= r0.X+r0.W {
		t.Fatalf("chips did not lay out horizontally on first row: r0=%+v r1=%+v", r0, r1)
	}
	if r9.Y <= r0.Y+r0.H {
		t.Fatalf("10 chips did not wrap onto multiple rows: r0=%+v r9=%+v", r0, r9)
	}

	// Verify color-coding on rendered pixels: Bilibili (pink) vs Douyin (crimson)
	// vs TikTok (cyan) source dots render distinctly in both dark and light themes.
	hasSourcePixel := func(term string, want color.RGBA) bool {
		r, ok := tt.Find(term)
		if !ok {
			return false
		}
		img := tt.Image()
		// The 6x6 source dot sits at the chip's left padding inside its bounds.
		x0 := int(r.X)
		x1 := min(img.Bounds().Max.X-1, int(r.X)+24)
		y0 := int(r.Y)
		y1 := min(img.Bounds().Max.Y-1, int(r.Y+r.H))
		for y := y0; y <= y1; y++ {
			for x := x0; x <= x1; x++ {
				px := img.RGBAAt(x, y)
				if absDiff(px.R, want.R) <= 20 && absDiff(px.G, want.G) <= 20 && absDiff(px.B, want.B) <= 20 {
					return true
				}
			}
		}
		return false
	}

	for _, theme := range []string{"dark", "light"} {
		a.orbit.theme = theme
		tt.Frame()
		if !hasSourcePixel("抖音萌宠", color.RGBA{R: douyinAccent.R, G: douyinAccent.G, B: douyinAccent.B, A: 255}) {
			t.Fatalf("%s: Douyin chip missing Douyin crimson source dot pixel", theme)
		}
		if !hasSourcePixel("B站鬼畜", color.RGBA{R: biliAccent.R, G: biliAccent.G, B: biliAccent.B, A: 255}) {
			t.Fatalf("%s: Bilibili chip missing Bilibili pink source dot pixel", theme)
		}
		tk := hubSourceColor(hub.TikTok)
		if !hasSourcePixel("TikTok舞", color.RGBA{R: tk.R, G: tk.G, B: tk.B, A: 255}) {
			t.Fatalf("%s: TikTok chip missing TikTok cyan source dot pixel", theme)
		}
	}

	// Expand: clicking 展开更多 reveals all 13 terms and switches toggle to 收起
	// while keeping the search box focused.
	a.orbit.theme = "dark"
	tt.Frame()
	if err := tt.Click("展开更多"); err != nil {
		t.Fatalf("click 展开更多: %v", err)
	}
	tt.Frame()
	if !tt.Focused("搜索") {
		t.Fatal("clicking 展开更多 dropped focus from search box")
	}
	if !tt.HasText("老词十一") || !tt.HasText("老词十二") || !tt.HasText("老词十三") || !tt.HasText("收起") {
		t.Fatalf("expanded state missing older terms or 收起: %q", tt.Texts())
	}

	// Collapse back via 收起, still keeping search box focused.
	if err := tt.Click("收起搜索历史"); err != nil {
		t.Fatalf("click 收起搜索历史: %v", err)
	}
	tt.Frame()
	if !tt.Focused("搜索") {
		t.Fatal("clicking 收起 dropped focus from search box")
	}
	if tt.HasText("老词十三") || !tt.HasText("展开更多") {
		t.Fatalf("collapsed state after 收起 unexpected: %q", tt.Texts())
	}

	// Per-chip delete keeps focus and removes only that term.
	if err := tt.Click("删除 抖音萌宠"); err != nil {
		t.Fatalf("delete single chip: %v", err)
	}
	tt.Frame()
	if !tt.Focused("搜索") {
		t.Fatal("deleting a chip dropped focus from search box")
	}
	if tt.HasText("抖音萌宠") || !tt.HasText("B站鬼畜") {
		t.Fatalf("after single delete: %q", tt.Texts())
	}

	// Deleting down to <= 10 terms hides the expand toggle.
	for _, term := range []string{"极客评测", "B站鬼畜"} {
		if err := tt.Click("删除 " + term); err != nil {
			t.Fatalf("delete %s: %v", term, err)
		}
		tt.Frame()
	}
	if tt.HasText("展开更多") || tt.HasText("收起") {
		t.Fatalf("expand/collapse toggle stayed visible with <= %d terms: %q", hubRecentCollapsedLimit, tt.Texts())
	}

	// Clicking a chip picks it and runs the search.
	if err := tt.Click("油管教程"); err != nil {
		t.Fatalf("click chip 油管教程: %v", err)
	}
	tt.Frame()
	if a.query != "油管教程" {
		t.Fatalf("clicking chip set query = %q, want 油管教程", a.query)
	}

	// Clear all removes everything and resets expansion cleanly.
	a.query = ""
	if err := tt.Click("搜索"); err != nil {
		t.Fatal(err)
	}
	tt.Frame()
	if err := tt.Click("清空搜索历史"); err != nil {
		t.Fatalf("clear all: %v", err)
	}
	tt.Frame()
	if !tt.Focused("搜索") {
		t.Fatal("clearing search history dropped focus")
	}
	if len(a.hub.Searches(0)) != 0 || tt.HasText("搜索历史") {
		t.Fatalf("after clear all: searches=%+v texts=%q", a.hub.Searches(0), tt.Texts())
	}
}

func absDiff(a, b uint8) int {
	if a > b {
		return int(a - b)
	}
	return int(b - a)
}
