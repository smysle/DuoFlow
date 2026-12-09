package app

import (
	"fmt"
	"testing"

	"github.com/egoist/mygo/ui"
)

func rectsOverlap(ax, ay, aw, ah, bx, by, bw, bh float32) bool {
	return ax < bx+bw && ax+aw > bx && ay < by+bh && ay+ah > by
}

// TestWindowsDialogsClearCaptionButtons verifies that under Windows top-right
// window caption buttons (minimize/maximize/close), both 观看历史 and 设置
// dialogs keep their close buttons inside the viewport, clear of the caption
// button zone, and clickable across compact and desktop window sizes (#383).
func TestWindowsDialogsClearCaptionButtons(t *testing.T) {
	bars := []struct {
		name string
		bar  ui.TitleBar
	}{
		{"win56", ui.TitleBar{Height: 56, Right: 138, Bottom: 56}},
		{"win36", ui.TitleBar{Height: 36, Right: 144, Bottom: 36}},
	}
	sizes := []struct {
		w, h float32
	}{
		{420, 520},
		{700, 560},
		{960, 620},
		{1280, 800},
	}

	for _, b := range bars {
		for _, sz := range sizes {
			t.Run(fmt.Sprintf("%s_%dx%d", b.name, int(sz.w), int(sz.h)), func(t *testing.T) {
				a := newHubApp(t)
				tt := newTester(a)
				tt.SetSize(int(sz.w), int(sz.h))
				tt.SetTitleBar(b.bar)
				tt.Frame()

				capW := max(b.bar.Right, float32(144))
				capH := max(b.bar.Bottom, b.bar.Height, float32(36))
				capX := sz.w - capW

				// 1. 观看历史 dialog
				a.hubUI.open = true
				a.hubUI.mode = hubPanelHistory
				tt.Frame()
				closeBox, ok := tt.Find("关闭")
				if !ok {
					t.Fatalf("hub close button not found at %vx%v", sz.w, sz.h)
				}
				if closeBox.X < 0 || closeBox.Y < 0 || closeBox.X+closeBox.W > sz.w+0.5 || closeBox.Y+closeBox.H > sz.h+0.5 {
					t.Fatalf("hub close button %+v overflows viewport %vx%v", closeBox, sz.w, sz.h)
				}
				if rectsOverlap(closeBox.X, closeBox.Y, closeBox.W, closeBox.H, capX, 0, capW, capH) {
					t.Fatalf("hub close button %+v overlaps Windows caption zone [%v..%v, 0..%v]", closeBox, capX, sz.w, capH)
				}
				if err := tt.Click("关闭"); err != nil {
					t.Fatalf("click hub close: %v", err)
				}
				if a.hubUI.open {
					t.Fatal("hub dialog remained open after clicking close")
				}

				// 2. 设置 dialog
				a.settingsOpen = true
				tt.Frame()
				setClose, ok := tt.Find("关闭设置")
				if !ok {
					t.Fatalf("settings close button not found at %vx%v", sz.w, sz.h)
				}
				if setClose.X < 0 || setClose.Y < 0 || setClose.X+setClose.W > sz.w+0.5 || setClose.Y+setClose.H > sz.h+0.5 {
					t.Fatalf("settings close button %+v overflows viewport %vx%v", setClose, sz.w, sz.h)
				}
				if rectsOverlap(setClose.X, setClose.Y, setClose.W, setClose.H, capX, 0, capW, capH) {
					t.Fatalf("settings close button %+v overlaps Windows caption zone [%v..%v, 0..%v]", setClose, capX, sz.w, capH)
				}
				if err := tt.Click("关闭设置"); err != nil {
					t.Fatalf("click settings close: %v", err)
				}
				if a.settingsOpen {
					t.Fatal("settings dialog remained open after clicking close")
				}
			})
		}
	}
}
