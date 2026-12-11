package app

import (
	"context"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"douyin/internal/bili"
)

func biliChapterTestApp(t *testing.T, chaps []bili.Chapter, startAt time.Duration, multiPart bool) (*app, *biliPlayer, *fakeHGVideoPlayer, *ui.Tester) {
	t.Helper()
	pages := []bili.Page{{CID: 5131, Index: 1, Part: "P1", Duration: 3 * time.Minute}}
	if multiPart {
		pages = append(pages, bili.Page{CID: 5132, Index: 2, Part: "P2", Duration: 3 * time.Minute})
	}
	svc := &stubBiliService{
		loggedIn: true,
		account:  bili.Account{MID: 88, Name: "章节测试用户", Level: 5},
	}
	svc.recommendFn = func(context.Context, int) ([]bili.Video, error) {
		return []bili.Video{{
			AID: 513, BVID: "BV1ch5130001", CID: 5131, Title: "B站章节测试视频",
			Duration: 3 * time.Minute, Owner: bili.Author{MID: 99, Name: "讲师UP"},
		}}, nil
	}
	svc.detailFn = func(_ context.Context, bvid string) (bili.VideoDetail, error) {
		return bili.VideoDetail{
			Video: bili.Video{
				AID: 513, BVID: bvid, CID: 5131, Title: "B站章节测试视频",
				Duration: 3 * time.Minute, Owner: bili.Author{MID: 99, Name: "讲师UP"},
			},
			Pages: pages,
		}, nil
	}
	svc.playerInfoFn = func(_ context.Context, _ string, cid int64) (bili.PlayerInfo, error) {
		if cid == 5131 {
			return bili.PlayerInfo{Chapters: chaps}, nil
		}
		return bili.PlayerInfo{}, nil
	}

	a, tt, _ := newBiliTestApp(t, svc)
	tt.SetSize(1360, 820)
	a.switchMode(modeBili)
	waitUntil(t, a, tt, "feed ready", func() bool { return tt.HasText("B站章节测试视频") })
	if err := tt.Click("B站章节测试视频"); err != nil {
		t.Fatalf("open bili video: %v", err)
	}
	waitUntil(t, a, tt, "player + chapters loaded", func() bool {
		bp := a.bili.player
		return bp != nil && bp.pl.vp != nil && bp.infoLoaded && bp.detailLoaded
	})
	bp := a.bili.player
	vp, ok := bp.pl.vp.(*fakeHGVideoPlayer)
	if !ok {
		t.Fatalf("unexpected bili video player type %T", bp.pl.vp)
	}
	vp.setPos(startAt)
	bp.lastAt = startAt
	tt.Frame()
	tt.Frame()
	return a, bp, vp, tt
}

func TestBiliNoChaptersHidesControlAndShortcut(t *testing.T) {
	t.Parallel()
	_, bp, _, tt := biliChapterTestApp(t, nil, 10*time.Second, false)

	if _, ok := tt.Find("章节要点"); ok {
		t.Fatalf("bili chapters button should hide without chapters; texts=%q", tt.Texts())
	}
	if _, ok := tt.Find("下一章"); ok {
		t.Fatalf("bili next chapter button should hide without chapters; texts=%q", tt.Texts())
	}
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if bp.chaptersOpen {
		t.Fatal("KeyO should not open bili chapters when video has no chapters")
	}
}

func TestBiliChaptersPillNextJumpPopoverHopAndClose(t *testing.T) {
	t.Parallel()
	chaps := []bili.Chapter{
		{From: 15 * time.Second, To: 45 * time.Second, Title: "引言"},
		{From: 45 * time.Second, To: 90 * time.Second, Title: "核心演示"},
		{From: 90 * time.Second, To: 3 * time.Minute, Title: "总结"},
	}
	_, bp, vp, tt := biliChapterTestApp(t, chaps, 5*time.Second, false)

	// Before chapter 1 (starts at 15s): pill shows fallback "章节" and enabled "下一章".
	if _, ok := tt.Find("章节要点"); !ok {
		t.Fatalf("missing bili chapters button; texts=%q", tt.Texts())
	}
	if !tt.HasText("章节") {
		t.Fatalf("expected fallback 章节 label before first chapter; texts=%q", tt.Texts())
	}
	if nextNode, ok := findAccessNode(tt, "下一章"); !ok || nextNode.Disabled {
		t.Fatalf("expected enabled 下一章 before chapter 1, got ok=%v node=%+v", ok, nextNode)
	}

	// Clicking 下一章 jumps directly to chapter 1 without opening the popover.
	if err := tt.Click("下一章"); err != nil {
		t.Fatalf("click 下一章 before chapter 1: %v", err)
	}
	tt.Frame()
	if bp.chaptersOpen {
		t.Fatal("clicking 下一章 should not open bili chapters popover")
	}
	if got := vp.Position(); got != 15*time.Second {
		t.Fatalf("position after 下一章 = %v, want 15s", got)
	}
	if !tt.HasText("第1章：引言") {
		t.Fatalf("pill did not update to 第1章：引言: %q", tt.Texts())
	}

	// Open popover via left half click.
	if err := tt.Click("章节要点"); err != nil {
		t.Fatalf("click bili chapters button: %v", err)
	}
	tt.Frame()
	if !bp.chaptersOpen {
		t.Fatal("clicking bili chapters button did not open popover")
	}
	if !tt.HasText("章节要点") || !tt.HasText("共 3 章") {
		t.Fatalf("bili chapters header missing: %q", tt.Texts())
	}
	if _, ok := tt.Find("关闭章节列表"); !ok {
		t.Fatalf("missing bili chapters close button; texts=%q", tt.Texts())
	}
	if checked := chapterRadioStates(tt); !checked["00:15 · 引言"] || checked["00:45 · 核心演示"] || checked["01:30 · 总结"] {
		t.Fatalf("unexpected initial bili chapter highlights: %v", checked)
	}

	// Clicking chapter 3 seeks without closing popover, updates highlight, and disables 下一章.
	if err := tt.Click("01:30 · 总结"); err != nil {
		t.Fatalf("click bili chapter 3: %v", err)
	}
	tt.Frame()
	if !bp.chaptersOpen {
		t.Fatal("clicking bili chapter row should keep popover open")
	}
	if got := vp.Position(); got != 90*time.Second {
		t.Fatalf("position after chapter 3 click = %v, want 1m30s", got)
	}
	if !tt.HasText("第3章：总结") {
		t.Fatalf("pill did not update to 第3章：总结: %q", tt.Texts())
	}
	if checked := chapterRadioStates(tt); !checked["01:30 · 总结"] || checked["00:15 · 引言"] {
		t.Fatalf("highlight did not follow seek to chapter 3: %v", checked)
	}
	if nextNode, ok := findAccessNode(tt, "下一章"); !ok || !nextNode.Disabled {
		t.Fatalf("expected 下一章 disabled on last chapter, got ok=%v node=%+v", ok, nextNode)
	}

	// Continuous hop to chapter 2 while popover stays open, then advance to chapter 3 via 下一章 without closing.
	if err := tt.Click("00:45 · 核心演示"); err != nil {
		t.Fatalf("click bili chapter 2: %v", err)
	}
	tt.Frame()
	if !bp.chaptersOpen || vp.Position() != 45*time.Second {
		t.Fatalf("after chapter 2 hop: open=%v pos=%v", bp.chaptersOpen, vp.Position())
	}
	if checked := chapterRadioStates(tt); !checked["00:45 · 核心演示"] {
		t.Fatalf("highlight did not move to chapter 2: %v", checked)
	}
	if err := tt.Click("下一章"); err != nil {
		t.Fatalf("click 下一章 while popover open: %v", err)
	}
	tt.Frame()
	if !bp.chaptersOpen {
		t.Fatal("clicking 下一章 while popover is open should keep popover open")
	}
	if got := vp.Position(); got != 90*time.Second {
		t.Fatalf("position after 下一章 = %v, want 1m30s", got)
	}
	if checked := chapterRadioStates(tt); !checked["01:30 · 总结"] {
		t.Fatalf("highlight did not move to chapter 3 after 下一章: %v", checked)
	}

	// Explicit × close button dismisses popover.
	if err := tt.Click("关闭章节列表"); err != nil {
		t.Fatalf("click 关闭章节列表: %v", err)
	}
	tt.Frame()
	if bp.chaptersOpen {
		t.Fatal("clicking 关闭章节列表 did not close bili chapters popover")
	}
}

func TestBiliChaptersShortcutDismissalMutualExclusionAndParts(t *testing.T) {
	t.Parallel()
	chaps := []bili.Chapter{
		{From: 0, To: 30 * time.Second, Title: "片头"},
		{From: 30 * time.Second, To: 3 * time.Minute, Title: "正片"},
	}
	a, bp, _, tt := biliChapterTestApp(t, chaps, 10*time.Second, true)

	// KeyO toggles bili chapters open and closed.
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if !bp.chaptersOpen {
		t.Fatal("KeyO did not open bili chapters popover")
	}
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if bp.chaptersOpen {
		t.Fatal("second KeyO did not close bili chapters popover")
	}

	// Escape closes chapters only, keeping theater mode and staying in the player.
	a.theater = true
	tt.Frame()
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if !bp.chaptersOpen {
		t.Fatal("KeyO in bili theater mode did not open chapters popover")
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if bp.chaptersOpen || !a.theater || !a.biliPlaying() {
		t.Fatalf("Escape should close chapters only: open=%v theater=%v playing=%v", bp.chaptersOpen, a.theater, a.biliPlaying())
	}
	a.theater = false
	tt.Frame()

	// Opening another toolbar menu closes bili chapters, and reopening chapters closes it.
	bp.drawerOpen = false
	tt.Frame()
	tt.Frame()
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if err := tt.Click("倍速：倍速"); err != nil {
		t.Fatalf("click bili speed menu: %v", err)
	}
	tt.Frame()
	if bp.chaptersOpen || !bp.speedOpen {
		t.Fatalf("opening speed menu should close chapters: chaptersOpen=%v speedOpen=%v", bp.chaptersOpen, bp.speedOpen)
	}
	if err := tt.Click("章节要点"); err != nil {
		t.Fatalf("reopen bili chapters: %v", err)
	}
	tt.Frame()
	if !bp.chaptersOpen || bp.speedOpen {
		t.Fatalf("reopening chapters should close speed menu: chaptersOpen=%v speedOpen=%v", bp.chaptersOpen, bp.speedOpen)
	}
	if err := tt.Click("字幕"); err != nil {
		t.Fatalf("click bili subtitle menu: %v", err)
	}
	tt.Frame()
	if bp.chaptersOpen || !bp.subtitleOpen {
		t.Fatalf("opening subtitle menu should close chapters: chaptersOpen=%v subtitleOpen=%v", bp.chaptersOpen, bp.subtitleOpen)
	}
	if err := tt.Click("章节要点"); err != nil {
		t.Fatalf("reopen bili chapters after subtitle: %v", err)
	}
	tt.Frame()
	if !bp.chaptersOpen || bp.subtitleOpen {
		t.Fatalf("reopening chapters should close subtitle menu: chaptersOpen=%v subtitleOpen=%v", bp.chaptersOpen, bp.subtitleOpen)
	}

	// Clear mode (J) closes bili chapters.
	tt.Key(0, ui.KeyJ)
	tt.Frame()
	if bp.chaptersOpen || !a.clear {
		t.Fatalf("clear mode should close bili chapters: chaptersOpen=%v clear=%v", bp.chaptersOpen, a.clear)
	}
	a.setClear(false)
	tt.Frame()

	// Switching parts closes bili chapters.
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if !bp.chaptersOpen {
		t.Fatal("KeyO before part switch did not open chapters")
	}
	a.biliPlayPart(1)
	tt.Frame()
	if bp.chaptersOpen {
		t.Fatal("switching parts should close bili chapters popover")
	}
}

func TestBiliChaptersKeepsControlsVisiblePastTimeout(t *testing.T) {
	t.Parallel()
	chaps := []bili.Chapter{
		{From: 0, To: 30 * time.Second, Title: "片头"},
		{From: 30 * time.Second, To: 3 * time.Minute, Title: "正片"},
	}
	_, bp, _, tt := biliChapterTestApp(t, chaps, 10*time.Second, false)

	bar, ok := tt.Find("进度")
	if !ok {
		t.Fatal("bili controls should show initially")
	}
	tt.Key(0, ui.KeyO)
	tt.Frame()
	if !bp.chaptersOpen {
		t.Fatal("KeyO did not open bili chapters popover")
	}
	tt.Move(bar.X+bar.W/2, bar.Y-200)
	tt.Advance(controlsHideAfter + 500*time.Millisecond)
	tt.Frame()
	tt.Advance(250 * time.Millisecond)
	tt.Frame()
	if _, ok := tt.Find("进度"); !ok {
		t.Fatal("bili chapters open: controls bar should stay visible past timeout")
	}
}

func TestChapters513EnglishTranslation(t *testing.T) {
	prev := uiLang()
	setUILang(langEnglish)
	t.Cleanup(func() { setUILang(prev) })

	for zh, want := range map[string]string{
		"第1章：":   "Ch 1: ",
		"第2章":    "Ch 2",
		"下一章":    "Next",
		"已是最后一章": "Last chapter",
		"关闭章节列表": "Close chapters",
	} {
		if got := tl(zh); got != want {
			t.Fatalf("tl(%q) = %q, want %q", zh, got, want)
		}
	}
}
