package app

import (
	"context"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/egoist/mygo/ui"

	"douyin/internal/hg"
)

func openHGNewReleases(t *testing.T, svc hg.Service) (*app, *ui.Tester) {
	t.Helper()
	a, tt := newHGTestApp(t, svc)
	a.switchMode(modeHongguo)
	a.hgSelectRoot(hgRootNew)
	tt.Frame()
	waitUntil(t, a, tt, "new releases loaded", func() bool {
		return a.hg != nil && a.hg.newResult != nil && a.hg.newResult.loaded
	})
	tt.Frame()
	return a, tt
}

func TestHGNewReleasesFilterDefaultAllAndSwitchKind(t *testing.T) {
	t.Parallel()
	days := []hg.NewReleaseDay{
		{Date: "20261208", Label: "今天", Selected: true},
		{Date: "20261209", Label: "明天"},
	}
	svc := &stubHGService{
		newReleasesFn: func(_ context.Context, _, _ string) (hg.NewReleasePage, error) {
			return hg.NewReleasePage{
				Days: days,
				Items: []hg.Series{
					{ID: "7100000001", Title: "都市真人新剧", Category: "都市", ContentType: hg.ContentTypeShortSeries},
					{ID: "7100000002", Title: "武侠漫剧第一季", Category: "古装", ContentType: hg.ContentTypeMotionComic},
					{ID: "7100000003", Title: "悬疑真人短剧", Category: "悬疑", ContentType: hg.ContentTypeShortPlay},
				},
			}, nil
		},
	}

	a, tt := openHGNewReleases(t, svc)

	// Default filter is 全部: all 3 items visible and filter pills rendered below date bar.
	if a.hg.newFilter.kind != hgNewKindAll {
		t.Fatalf("default filter = %v, want hgNewKindAll", a.hg.newFilter.kind)
	}
	for _, want := range []string{"全部", "真人剧", "漫剧", "都市真人新剧", "武侠漫剧第一季", "悬疑真人短剧"} {
		if !tt.HasText(want) {
			t.Fatalf("default view missing %q; texts=%q", want, tt.Texts())
		}
	}

	// Click 漫剧: only motion comic shown.
	if err := tt.Click("漫剧"); err != nil {
		t.Fatalf("click 漫剧: %v", err)
	}
	tt.Frame()
	if !tt.HasText("武侠漫剧第一季") || tt.HasText("都市真人新剧") || tt.HasText("悬疑真人短剧") {
		t.Fatalf("漫剧 filter mismatch; texts=%q", tt.Texts())
	}

	// Click 真人剧: only live-action dramas shown.
	if err := tt.Click("真人剧"); err != nil {
		t.Fatalf("click 真人剧: %v", err)
	}
	tt.Frame()
	if !tt.HasText("都市真人新剧") || !tt.HasText("悬疑真人短剧") || tt.HasText("武侠漫剧第一季") {
		t.Fatalf("真人剧 filter mismatch; texts=%q", tt.Texts())
	}

	// Click 全部: restores full list.
	if err := tt.Click("全部"); err != nil {
		t.Fatalf("click 全部: %v", err)
	}
	tt.Frame()
	if !tt.HasText("都市真人新剧") || !tt.HasText("武侠漫剧第一季") || !tt.HasText("悬疑真人短剧") {
		t.Fatalf("全部 filter mismatch; texts=%q", tt.Texts())
	}
}

func TestHGNewReleasesFilterAutoBackfillNextPage(t *testing.T) {
	t.Parallel()
	var (
		mu      sync.Mutex
		cursors []string
	)
	days := []hg.NewReleaseDay{{Date: "20261208", Label: "今天", Selected: true}}
	svc := &stubHGService{
		newReleasesFn: func(_ context.Context, _, cursor string) (hg.NewReleasePage, error) {
			mu.Lock()
			cursors = append(cursors, cursor)
			mu.Unlock()
			switch cursor {
			case "":
				// Matches production distribution: page 1 has only live-action dramas.
				return hg.NewReleasePage{
					Days:    days,
					HasMore: true,
					Cursor:  "p2",
					Items: []hg.Series{
						{ID: "7200000001", Title: "第一页真人剧A", Category: "都市", ContentType: hg.ContentTypeShortSeries},
						{ID: "7200000002", Title: "第一页真人剧B", Category: "爱情", ContentType: hg.ContentTypeShortSeries},
					},
				}, nil
			case "p2":
				return hg.NewReleasePage{
					Days:    days,
					HasMore: false,
					Items: []hg.Series{
						{ID: "7200000011", Title: "第二页漫剧甲", Category: "玄幻", ContentType: hg.ContentTypeMotionComic},
						{ID: "7200000012", Title: "第二页漫剧乙", Category: "古装", ContentType: hg.ContentTypeMotionComic},
					},
				}, nil
			default:
				return hg.NewReleasePage{Days: days}, nil
			}
		},
	}

	a, tt := openHGNewReleases(t, svc)

	// Switching to 漫剧 when page 1 has 0 comics automatically fetches page 2.
	if err := tt.Click("漫剧"); err != nil {
		t.Fatalf("click 漫剧: %v", err)
	}
	waitUntil(t, a, tt, "backfilled page 2 comics", func() bool {
		return tt.HasText("第二页漫剧甲") && tt.HasText("第二页漫剧乙")
	})
	if tt.HasText("第一页真人剧A") || tt.HasText("第一页真人剧B") {
		t.Fatalf("live-action items leaked into 漫剧 view; texts=%q", tt.Texts())
	}
	mu.Lock()
	gotCursors := append([]string(nil), cursors...)
	mu.Unlock()
	if len(gotCursors) < 2 || gotCursors[1] != "p2" {
		t.Fatalf("expected auto-backfill cursor p2, got %v", gotCursors)
	}
}

func TestHGNewReleasesFilterPersistsAcrossDatesAndEmptyState(t *testing.T) {
	t.Parallel()
	days := []hg.NewReleaseDay{
		{Date: "20261208", Label: "12月8日", Selected: true},
		{Date: "20261209", Label: "12月9日"},
		{Date: "20261210", Label: "12月10日"},
		{Date: "20261211", Label: "12月11日"},
	}
	svc := &stubHGService{
		newReleasesFn: func(_ context.Context, date, _ string) (hg.NewReleasePage, error) {
			if date == "" {
				date = "20261208"
			}
			switch date {
			case "20261208":
				return hg.NewReleasePage{
					Days: days,
					Items: []hg.Series{
						{ID: "7300000001", Title: "8日真人剧", ContentType: hg.ContentTypeShortSeries},
						{ID: "7300000002", Title: "8日漫剧", ContentType: hg.ContentTypeMotionComic},
					},
				}, nil
			case "20261209":
				return hg.NewReleasePage{
					Days: days,
					Items: []hg.Series{
						{ID: "7300000003", Title: "9日真人剧", ContentType: hg.ContentTypeShortSeries},
						{ID: "7300000004", Title: "9日漫剧", ContentType: hg.ContentTypeMotionComic},
					},
				}, nil
			case "20261210":
				// Only live-action drama, no comics.
				return hg.NewReleasePage{
					Days: days,
					Items: []hg.Series{
						{ID: "7300000005", Title: "10日纯真人剧", ContentType: hg.ContentTypeShortSeries},
					},
				}, nil
			case "20261211":
				// Only comic, no live-action drama.
				return hg.NewReleasePage{
					Days: days,
					Items: []hg.Series{
						{ID: "7300000006", Title: "11日纯漫剧", ContentType: hg.ContentTypeMotionComic},
					},
				}, nil
			}
			return hg.NewReleasePage{Days: days}, nil
		},
	}

	a, tt := openHGNewReleases(t, svc)

	// Pick 漫剧 on Dec 8.
	if err := tt.Click("漫剧"); err != nil {
		t.Fatalf("click 漫剧: %v", err)
	}
	tt.Frame()
	if !tt.HasText("8日漫剧") || tt.HasText("8日真人剧") {
		t.Fatalf("Dec 8 漫剧 mismatch; texts=%q", tt.Texts())
	}

	// Switch to Dec 9: 漫剧 selection persists and filters Dec 9 immediately.
	if err := tt.Click("12月9日"); err != nil {
		t.Fatalf("click 12月9日: %v", err)
	}
	waitUntil(t, a, tt, "Dec 9 comic shown", func() bool {
		return a.hg.newDate == "20261209" && a.hg.newResult.loaded && tt.HasText("9日漫剧")
	})
	if a.hg.newFilter.kind != hgNewKindComic || tt.HasText("9日真人剧") {
		t.Fatalf("Dec 9 filter did not persist: kind=%v texts=%q", a.hg.newFilter.kind, tt.Texts())
	}

	// Switch to Dec 10 (no comics): shows comic empty state.
	if err := tt.Click("12月10日"); err != nil {
		t.Fatalf("click 12月10日: %v", err)
	}
	waitUntil(t, a, tt, "Dec 10 comic empty state", func() bool {
		return a.hg.newDate == "20261210" && a.hg.newResult.loaded && tt.HasText("该日期暂无漫剧上新")
	})
	if a.hg.newFilter.kind != hgNewKindComic || tt.HasText("10日纯真人剧") {
		t.Fatalf("Dec 10 empty state mismatch: kind=%v texts=%q", a.hg.newFilter.kind, tt.Texts())
	}

	// Switch filter to 真人剧 on Dec 10 -> shows live-action drama; then switch to Dec 11 -> live-action empty state.
	if err := tt.Click("真人剧"); err != nil {
		t.Fatalf("click 真人剧: %v", err)
	}
	tt.Frame()
	if !tt.HasText("10日纯真人剧") {
		t.Fatalf("Dec 10 真人剧 missing; texts=%q", tt.Texts())
	}
	if err := tt.Click("12月11日"); err != nil {
		t.Fatalf("click 12月11日: %v", err)
	}
	waitUntil(t, a, tt, "Dec 11 drama empty state", func() bool {
		return a.hg.newDate == "20261211" && a.hg.newResult.loaded && tt.HasText("该日期暂无真人剧上新")
	})
	if a.hg.newFilter.kind != hgNewKindDrama || tt.HasText("11日纯漫剧") {
		t.Fatalf("Dec 11 drama empty state mismatch: kind=%v texts=%q", a.hg.newFilter.kind, tt.Texts())
	}
}

func TestHGNewReleasesFilterHydratesUnknownContentTypeViaBatch(t *testing.T) {
	t.Parallel()
	var batchCalls atomic.Int32
	days := []hg.NewReleaseDay{{Date: "20261208", Label: "今天", Selected: true}}
	svc := &stubHGService{
		newReleasesFn: func(_ context.Context, _, _ string) (hg.NewReleasePage, error) {
			return hg.NewReleasePage{
				Days: days,
				Items: []hg.Series{
					// ContentType omitted (0) and categories contain only genre words.
					{ID: "7400000001", Title: "待水合漫剧", Category: "古装", Tags: []string{"古装", "武侠"}},
					{ID: "7400000002", Title: "待水合真人剧", Category: "都市", Tags: []string{"都市"}},
				},
			}, nil
		},
		batchFn: func(_ context.Context, ids []string) ([]hg.Series, error) {
			batchCalls.Add(1)
			out := make([]hg.Series, 0, len(ids))
			for _, id := range ids {
				switch id {
				case "7400000001":
					out = append(out, hg.Series{ID: id, ContentType: hg.ContentTypeMotionComic})
				case "7400000002":
					out = append(out, hg.Series{ID: id, ContentType: hg.ContentTypeShortSeries})
				}
			}
			return out, nil
		},
	}

	a, tt := openHGNewReleases(t, svc)

	if err := tt.Click("漫剧"); err != nil {
		t.Fatalf("click 漫剧: %v", err)
	}
	waitUntil(t, a, tt, "hydrated comic visible", func() bool {
		return !a.hg.newFilter.hydrating && tt.HasText("待水合漫剧")
	})
	if tt.HasText("待水合真人剧") {
		t.Fatalf("live-action item shown in 漫剧 after hydration; texts=%q", tt.Texts())
	}
	if batchCalls.Load() != 1 {
		t.Fatalf("batch calls = %d, want 1", batchCalls.Load())
	}

	// Switching to 真人剧 and back reuses cached ContentType without calling GetSeriesBatch again.
	if err := tt.Click("真人剧"); err != nil {
		t.Fatalf("click 真人剧: %v", err)
	}
	tt.Frame()
	if !tt.HasText("待水合真人剧") || tt.HasText("待水合漫剧") {
		t.Fatalf("真人剧 after hydration mismatch; texts=%q", tt.Texts())
	}
	if batchCalls.Load() != 1 {
		t.Fatalf("batch calls after reuse = %d, want 1", batchCalls.Load())
	}
}
