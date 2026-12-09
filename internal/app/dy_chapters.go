package app

import (
	"fmt"
	"sort"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"

	"douyin/internal/dy"
)

// chapterIndexAt returns the index of the chapter playing at t, or -1 before
// the first chapter or when chapters is empty.
func chapterIndexAt(chapters []dy.Chapter, t time.Duration) int {
	i := sort.Search(len(chapters), func(i int) bool { return chapters[i].At > t })
	return i - 1
}

func truncateChapterTitle(s string, maxRunes int) string {
	s = strings.Join(strings.Fields(s), " ")
	if maxRunes <= 0 || s == "" {
		return ""
	}
	runes := []rune(s)
	if len(runes) <= maxRunes {
		return s
	}
	return string(runes[:maxRunes]) + "…"
}

func (a *app) toggleChaptersMenu() {
	a.chaptersOpen = !a.chaptersOpen
	if a.chaptersOpen {
		a.chaptersReveal = true
		a.qualityOpen, a.speedOpen, a.volumeOpen, a.dmSettingsOpen, a.subtitleOpen = false, false, false, false, false
	}
}

// chaptersMenu draws the player-bar chapter chip and its scrollable chapter
// list popover for Douyin videos that carry chapter_list metadata (#448).
func (a *app) chaptersMenu(c *ui.Context, s *slot, at time.Duration, w float32) {
	if s == nil || s.v.Live != nil || s.v.IsAlbum() || len(s.v.Chapters) == 0 {
		return
	}
	activeIdx := chapterIndexAt(s.v.Chapters, at)
	compact := w > 0 && w < 700

	var activeTitle, shortTitle string
	if activeIdx >= 0 {
		activeTitle = strings.Join(strings.Fields(s.v.Chapters[activeIdx].Title), " ")
		if !compact {
			shortTitle = truncateChapterTitle(activeTitle, 8)
		}
	}

	tip := tl("章节要点 (O)")
	if activeTitle != "" {
		tip = rawStr(fmt.Sprintf("%s · %s (O)", tl("章节要点"), activeTitle))
	}

	b := ui.ButtonBase(c.Key("chapters")).Height(28).PaddingX(10).Radius(8).
		Row().Gap(0).AlignItems(ui.Center).Justify(ui.Center).FocusRing(false).
		Label(tl("章节要点")).Tooltip(rawStr(tip))
	if !compact {
		b.MaxWidth(156)
	}
	if b.Hovered() || a.chaptersOpen {
		b.Background(ui.RGBA(255, 255, 255, 0.12))
	}
	color := ui.RGBA(255, 255, 255, 0.55)
	if a.chaptersOpen || activeIdx >= 0 {
		color = white
	}
	b.Children(func() {
		ui.Text(c, tl("章节")).FontSize(12.5).FontWeight(600).TextColor(color).SingleLine().Shrink(0)
		if shortTitle != "" {
			rawText(c, " · "+shortTitle).FontSize(12.5).FontWeight(600).TextColor(color).SingleLine().Shrink(1).MinWidth(0)
		}
	})
	if b.Clicked() {
		a.toggleChaptersMenu()
	}

	menuW := float32(280)
	if w > 0 {
		menuW = min(menuW, max(200, w-24))
	}
	barMenu(c, "chapters-menu", b, &a.chaptersOpen, menuW, func() {
		ui.Row(c.Key("dy-chapters-head")).Padding(4, 8, 6, 8).Gap(8).AlignItems(ui.Center).Children(func() {
			ui.Text(c, tl("章节要点")).FontSize(12.5).FontWeight(700).TextColor(white).Grow(1)
			ui.Text(c, tl(fmt.Sprintf("共 %d 章", len(s.v.Chapters)))).FontSize(11.5).TextColor(vid.muted)
		})
		ui.Box(c).FillWidth().Height(1).Background(ui.RGBA(255, 255, 255, 0.08)).Margin(0, 0, 4, 0)
		ui.Scroll(c.Key("dy-chapters-list:" + s.v.ID)).MaxHeight(288).Shrink(0).Gap(2).Children(func() {
			for i, ch := range s.v.Chapters {
				active := i == activeIdx
				ts := clock(ch.At)
				title := strings.Join(strings.Fields(ch.Title), " ")
				if title == "" {
					title = tl(fmt.Sprintf("第 %d 章", i+1))
				}
				row := ui.ButtonBase(c.Key(fmt.Sprintf("dy-ch:%d", i))).
					Role(ui.RoleMenuItemRadio).Checked(active).Label(rawStr(ts+" · "+title)).
					MinHeight(32).Padding(6, 8).Gap(8).Radius(7).
					AlignItems(ui.Center).Justify(ui.Start).FocusRing(false)
				switch {
				case active:
					row.Background(vid.accent.Alpha(onOff(row.Hovered(), float32(0.22), 0.14)))
				case row.Hovered() || row.FocusVisible():
					row.Background(vid.press)
				}
				row.Children(func() {
					ui.Box(c).Size(5, 5).Radius(3).Background(onOff(active, vid.accent, ui.RGBA(255, 255, 255, 0.25))).Shrink(0)
					rawText(c, ts).FontSize(12).FontWeight(onOff(active, 700, 500)).FontFeatures("tnum").
						TextColor(onOff(active, vid.accent, vid.muted)).SingleLine().Shrink(0)
					rawText(c, title).FontSize(12.5).FontWeight(onOff(active, 600, 500)).
						TextColor(onOff(active, white, vid.text)).MaxLines(2).Grow(1).Shrink(1).MinWidth(0)
				})
				if active && a.chaptersReveal {
					row.ScrollIntoView()
					a.chaptersReveal = false
				}
				if row.Clicked() {
					a.seek(s, ch.At)
					a.chaptersOpen = false
				}
			}
		})
	})
}
