package app

import (
	"context"
	"fmt"
	"slices"
	"testing"

	"github.com/egoist/mygo/ui"

	"douyin/internal/hg"
)

func TestHGDanmakuEmptyWindows(t *testing.T) {
	for _, tc := range []struct {
		name            string
		first           hg.DanmakuPage
		message, button string
		wantCursors     []string
	}{
		{"empty episode", hg.DanmakuPage{}, "本集暂无弹幕", "", []string{""}},
		{"total only", hg.DanmakuPage{Total: 16}, "暂未获取到可显示的弹幕", "重新加载", []string{"", ""}},
		{"blank window", hg.DanmakuPage{Total: 16, Items: []hg.Danmaku{{Text: "  "}}, HasMore: true, Cursor: "next"}, "后续弹幕", "", []string{"", "next"}},
		{"timeout on next", hg.DanmakuPage{Total: 16, HasMore: true, Cursor: "next"}, "请求超时", "重试", []string{"", "next", "next"}},
		{"stalled cursor", hg.DanmakuPage{Total: 16, HasMore: true, Cursor: "next"}, "暂未获取到可显示的弹幕", "重新加载", []string{"", "next", ""}},
		{"empty limit", hg.DanmakuPage{Total: 16, HasMore: true, Cursor: "1"}, "暂未获取到可显示的弹幕", "加载更多弹幕", []string{"", "1", "2", "3", "4"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var cursors []string
			svc := &playerStubHGService{danmakuFn: func(_ context.Context, _, _ string, _ int64, cursor string) (hg.DanmakuPage, error) {
				cursors = append(cursors, cursor)
				if len(cursors) == 1 {
					return tc.first, nil
				}
				if len(cursors) < len(tc.wantCursors) {
					switch tc.name {
					case "timeout on next":
						return hg.DanmakuPage{}, context.DeadlineExceeded
					case "stalled cursor":
						return tc.first, nil
					case "empty limit":
						return hg.DanmakuPage{HasMore: true, Cursor: fmt.Sprint(len(cursors))}, nil
					}
				}
				return hg.DanmakuPage{Items: []hg.Danmaku{{Text: "后续弹幕"}}}, nil
			}}
			hp := &hgPlayer{series: hg.Series{ID: "s"}, episodes: []hg.Episode{{ID: "ep"}}}
			a := &app{dmOff: true, posted: make(chan func(), 8), hg: &hgApp{svc: svc, player: hp}}
			tt := ui.NewTester(func(c *ui.Context) { a.hgDanmakuDrawerBody(c, hp) }, 420, 320)
			settle := func() {
				t.Helper()
				tt.Frame()
				waitUntil(t, a, tt, "danmaku", func() bool { return !hp.dmLoading })
				tt.Frame()
			}
			settle()
			countLabel := fmt.Sprintf("共 16 条 · 已获取 %d 条", len(hp.danmaku))
			if !tt.HasText(tc.message) || (tc.first.Total > 0 && (tt.HasText("本集暂无弹幕") || !tt.HasText(countLabel))) {
				t.Fatalf("got %q", tt.Texts())
			}
			if tc.button != "" {
				if err := tt.Click(tc.button); err != nil {
					t.Fatal(err)
				}
				settle()
				if !tt.HasText("后续弹幕") {
					t.Fatalf("after %s: %q", tc.button, tt.Texts())
				}
			}
			if !slices.Equal(cursors, tc.wantCursors) {
				t.Fatalf("cursors %q, want %q", cursors, tc.wantCursors)
			}
		})
	}
}
