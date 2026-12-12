package app

import (
	"context"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"

	"douyin/internal/dy"
)

type dyLiveNav struct {
	tree        []dy.LiveCategory
	parent, sub dy.LivePartition
	query       string
}

func (a *app) selectLivePartition(parent, sub dy.LivePartition) {
	a.liveNav.parent, a.liveNav.sub, a.liveNav.query = parent, sub, ""
	a.live.restart = func() dy.Pager[dy.Video] { return a.c.LivePartitionRooms(parent, sub) }
	a.refresh(a.live)
}

func (a *app) liveCategoriesRow(c *ui.Context) {
	nav := &a.liveNav
	if nav.tree == nil {
		nav.tree = dy.DefaultLiveCategories()
		if client := a.c; client != nil {
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
				defer cancel()
				tree := client.LiveCategories(ctx)
				a.post(func() { nav.tree = tree })
			}()
		}
	}
	var all dy.LivePartition
	ui.Row(c.Key("dy-live-nav")).Padding(0, 24).Gap(12).AlignItems(ui.Center).Children(func() {
		ui.ScrollHorizontal(c.Key("dy-live-categories")).Grow(1).MinWidth(0).Height(40 + barGutter).PaddingBottom(barGutter).Gap(8).AlignItems(ui.Center).Children(func() {
			if a.biliPill(c, "dy-live-all", "全部", nav.parent.ID == "") {
				a.selectLivePartition(all, all)
			}
			for _, category := range nav.tree {
				p := category.Partition
				if a.biliPill(c, "dy-live-cat-"+p.ID, p.Title, nav.parent.ID == p.ID) {
					a.selectLivePartition(p, all)
				}
			}
		})
		ui.Row(c.Key("dy-live-find")).Width(186).Height(30).MarginBottom(barGutter).Radius(8).Padding(0, 4, 0, 10).Gap(6).
			AlignItems(ui.Center).Background(pal.searchTint).Border(1, pal.searchBorder).Children(func() {
			ui.Icon(c, iconSearch).Size(13, 13).TextColor(pal.faint)
			ui.TextInputBase(c.Key("dy-live-query"), &nav.query).Grow(1).MinWidth(0).
				Placeholder(tl("搜索直播分区")).FontSize(13).Label(tl("搜索直播分区"))
			if nav.query != "" && iconButton(c.Key("dy-live-clear"), iconClose, 11, pal.muted, "清空").Clicked() {
				nav.query = ""
			}
		})
	})

	// Searching spans all categories, so a game can be found from 全部 or 聊天.
	query := strings.ToLower(strings.TrimSpace(nav.query))
	type match struct{ parent, sub dy.LivePartition }
	var matches []match
	for _, category := range nav.tree {
		if query == "" && category.Partition.ID != nav.parent.ID {
			continue
		}
		for _, child := range category.Children {
			p := child.Partition
			if query == "" || strings.Contains(strings.ToLower(p.Title), query) || strings.Contains(strings.ToLower(tl(p.Title)), query) {
				matches = append(matches, match{category.Partition, p})
			}
		}
	}
	if query == "" && len(matches) == 0 {
		return
	}
	ui.ScrollHorizontal(c.Key("dy-live-subs")).Height(38+barGutter).Padding(0, 24, barGutter, 24).Gap(8).AlignItems(ui.Center).Children(func() {
		if a.biliPill(c, "dy-live-sub-all", "全部", nav.sub.ID == "" && query == "") {
			a.selectLivePartition(nav.parent, all)
		}
		if len(matches) == 0 {
			ui.Text(c, tl("未找到匹配的分区")).FontSize(13).TextColor(pal.muted)
		}
		for _, m := range matches {
			if a.biliPill(c, "dy-live-sub-"+m.parent.ID+"-"+m.sub.ID, m.sub.Title, nav.sub.ID == m.sub.ID) {
				a.selectLivePartition(m.parent, m.sub)
			}
		}
	})
}
