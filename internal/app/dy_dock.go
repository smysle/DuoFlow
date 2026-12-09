package app

import (
	"slices"
	"strings"

	"github.com/egoist/mygo/ui"
)

const (
	dyDockHist      = "hist"
	dyDockDownloads = "downloads"
	dyDockHome      = "home"
	dyDockPicks     = "picks"
	dyDockFeed      = "feed"
	dyDockFollow    = "follow"
	dyDockFriends   = "friends"
	dyDockLive      = "live"
	dyDockDrama     = "drama"
	dyDockLikes     = "likes"
	dyDockSaves     = "saves"
	dyDockLocal     = "local"
)

type dyDockGroup int

const (
	dyDockGroupUtil dyDockGroup = iota
	dyDockGroupExplore
	dyDockGroupSocial
	dyDockGroupMedia
	dyDockGroupMine
	dyDockGroupLocal
)

type dyDockSpec struct {
	id     string
	label  string
	note   string
	icon   *ui.SVG
	group  dyDockGroup
	isPage bool
}

var dyDockSpecs = []dyDockSpec{
	{id: dyDockHist, label: "历史", note: "观看历史记录浮窗", icon: iconHistory, group: dyDockGroupUtil},
	{id: dyDockDownloads, label: "下载列表", note: "离线缓存与下载队列", icon: iconDownload, group: dyDockGroupUtil},
	{id: dyDockHome, label: "引力场", note: "围绕搜索框的视频封面星环", icon: iconOrbit, group: dyDockGroupExplore, isPage: true},
	{id: dyDockPicks, label: "精选", note: "分类精选视频网格", icon: iconCompass, group: dyDockGroupExplore, isPage: true},
	{id: dyDockFeed, label: "推荐", note: "个性化推荐视频流", icon: iconSpark, group: dyDockGroupExplore, isPage: true},
	{id: dyDockFollow, label: "关注", note: "已关注账号的最新动态", icon: iconFollow, group: dyDockGroupSocial, isPage: true},
	{id: dyDockFriends, label: "朋友", note: "朋友分享与互动视频", icon: iconFriends, group: dyDockGroupSocial, isPage: true},
	{id: dyDockLive, label: "直播", note: "正在直播的关注与热门直播间", icon: iconLive, group: dyDockGroupMedia, isPage: true},
	{id: dyDockDrama, label: "短剧", note: "抖音小剧场与短剧合集", icon: iconDrama, group: dyDockGroupMedia, isPage: true},
	{id: dyDockLikes, label: "我的喜欢", note: "当前登录账号点赞过的视频", icon: iconHeart, group: dyDockGroupMine, isPage: true},
	{id: dyDockSaves, label: "我的收藏", note: "当前登录账号收藏的视频", icon: iconStar, group: dyDockGroupMine, isPage: true},
	{id: dyDockLocal, label: "本地", note: "本地视频文件夹中的内容", icon: iconFolder, group: dyDockGroupLocal, isPage: true},
}

var dyDockDefaultOrder = func() []string {
	out := make([]string, len(dyDockSpecs))
	for i, sp := range dyDockSpecs {
		out[i] = sp.id
	}
	return out
}()

var dyDockByID = func() map[string]dyDockSpec {
	m := make(map[string]dyDockSpec, len(dyDockSpecs))
	for _, sp := range dyDockSpecs {
		m[sp.id] = sp
	}
	return m
}()

// dyDockLayout stores Douyin's left sidebar order and hidden entries (#449).
// A zero layout uses dyDockDefaultOrder with every entry visible.
type dyDockLayout struct {
	order  []string
	hidden map[string]bool
}

func (l dyDockLayout) ordered() []string {
	if len(l.order) == 0 {
		return slices.Clone(dyDockDefaultOrder)
	}
	out := make([]string, 0, len(dyDockDefaultOrder))
	seen := make(map[string]bool, len(dyDockDefaultOrder))
	for _, id := range l.order {
		if _, ok := dyDockByID[id]; ok && !seen[id] {
			seen[id] = true
			out = append(out, id)
		}
	}
	for _, id := range dyDockDefaultOrder {
		if !seen[id] {
			out = append(out, id)
		}
	}
	return out
}

func (l dyDockLayout) effectivePages(availPages []string) []string {
	ord := l.ordered()
	var allow map[string]bool
	if availPages != nil {
		allow = make(map[string]bool, len(availPages))
		for _, id := range availPages {
			allow[id] = true
		}
	}
	out := make([]string, 0, len(ord))
	for _, id := range ord {
		sp, ok := dyDockByID[id]
		if !ok || !sp.isPage {
			continue
		}
		if allow != nil && !allow[id] {
			continue
		}
		out = append(out, id)
	}
	return out
}

func (l dyDockLayout) isHidden(id string, availPages []string) bool {
	if len(l.hidden) == 0 || !l.hidden[id] {
		return false
	}
	sp, ok := dyDockByID[id]
	if !ok || !sp.isPage {
		return true
	}
	pages := l.effectivePages(availPages)
	if len(pages) == 0 || !slices.Contains(pages, id) {
		return true
	}
	for _, p := range pages {
		if !l.hidden[p] {
			return true
		}
	}
	// When every available root page was marked hidden, keep the first ordered one visible.
	return id != pages[0]
}

func (l dyDockLayout) visiblePageCount(availPages []string) int {
	n := 0
	for _, id := range l.effectivePages(availPages) {
		if !l.isHidden(id, availPages) {
			n++
		}
	}
	return n
}

func (l *dyDockLayout) move(id string, delta int) {
	ord := l.ordered()
	i := slices.Index(ord, id)
	if j := i + delta; i >= 0 && j >= 0 && j < len(ord) {
		ord[i], ord[j] = ord[j], ord[i]
	}
	if slices.Equal(ord, dyDockDefaultOrder) {
		l.order = nil
		return
	}
	l.order = ord
}

func (l *dyDockLayout) hide(id string, hidden bool, availPages []string) {
	sp, ok := dyDockByID[id]
	if !ok {
		return
	}
	if !hidden {
		if l.hidden != nil {
			delete(l.hidden, id)
			if len(l.hidden) == 0 {
				l.hidden = nil
			}
		}
		return
	}
	if l.hidden == nil {
		l.hidden = map[string]bool{}
	}
	if sp.isPage {
		pages := l.effectivePages(availPages)
		allRawHidden := len(pages) > 0
		for _, p := range pages {
			if !l.hidden[p] {
				allRawHidden = false
				break
			}
		}
		if allRawHidden {
			delete(l.hidden, pages[0])
		}
		if !l.isHidden(id, availPages) && l.visiblePageCount(availPages) <= 1 {
			return
		}
	}
	l.hidden[id] = true
}

func (l *dyDockLayout) reset() {
	l.order = nil
	l.hidden = nil
}

func (l dyDockLayout) names() (order, hidden []string) {
	ord := l.ordered()
	if !slices.Equal(ord, dyDockDefaultOrder) {
		order = ord
	}
	for _, id := range ord {
		if l.hidden[id] {
			hidden = append(hidden, id)
		}
	}
	return order, hidden
}

func (l dyDockLayout) equal(other dyDockLayout) bool {
	o1, h1 := l.names()
	o2, h2 := other.names()
	return slices.Equal(o1, o2) && slices.Equal(h1, h2)
}

func parseDyDockLayout(order, hidden []string) dyDockLayout {
	var l dyDockLayout
	seen := make(map[string]bool, len(dyDockDefaultOrder))
	for _, raw := range order {
		id := strings.TrimSpace(raw)
		if _, ok := dyDockByID[id]; ok && !seen[id] {
			seen[id] = true
			l.order = append(l.order, id)
		}
	}
	if slices.Equal(l.ordered(), dyDockDefaultOrder) {
		l.order = nil
	}
	for _, raw := range hidden {
		id := strings.TrimSpace(raw)
		if _, ok := dyDockByID[id]; ok {
			if l.hidden == nil {
				l.hidden = map[string]bool{}
			}
			l.hidden[id] = true
		}
	}
	if len(l.hidden) > 0 {
		pages := l.effectivePages(nil)
		allHidden := len(pages) > 0
		for _, p := range pages {
			if !l.hidden[p] {
				allHidden = false
				break
			}
		}
		if allHidden {
			delete(l.hidden, pages[0])
		}
		if len(l.hidden) == 0 {
			l.hidden = nil
		}
	}
	return l
}

func (a *app) dyDockPage(id string) *page {
	switch id {
	case dyDockHome:
		return a.home
	case dyDockPicks:
		return a.picks
	case dyDockFeed:
		return a.feed
	case dyDockFollow:
		return a.follow
	case dyDockFriends:
		return a.friends
	case dyDockLive:
		return a.live
	case dyDockDrama:
		return a.drama
	case dyDockLocal:
		return a.lv.page
	default:
		return nil
	}
}

func (a *app) dyDockEntryAvailable(id string) bool {
	switch id {
	case dyDockHist, dyDockDownloads:
		return true
	case dyDockLikes, dyDockSaves:
		// Visible signed out for discovery and signed in once mine tabs exist;
		// mirrors orbit.go's top-right account pill gate when me.Name is set before mine.
		return a.mine != nil || a.me.Name == ""
	default:
		return a.dyDockPage(id) != nil
	}
}

func (a *app) dyDockAvailablePages() []string {
	var pages []string
	for _, id := range a.dyDock.ordered() {
		sp, ok := dyDockByID[id]
		if ok && sp.isPage && a.dyDockEntryAvailable(id) {
			pages = append(pages, id)
		}
	}
	return pages
}

func (a *app) openDyMineFromDock(tab, signedOutToast string) {
	if a.mine != nil && a.mine[tab] != nil {
		a.showMine(tab)
		return
	}
	if a.signedIn {
		a.toast = "正在载入账号数据，请稍候"
		return
	}
	a.toast = signedOutToast
	if a.openLoginFn != nil {
		a.openLoginFn()
		return
	}
	a.openLogin()
	if !a.loginOpen && a.win == nil {
		a.toast = signedOutToast
	}
}

type dyDockRenderItem struct {
	spec    dyDockSpec
	active  bool
	onClick func()
}

func (a *app) dyDockRenderItems() (items []dyDockRenderItem, divs int) {
	availPages := a.dyDockAvailablePages()
	root := a.pages[0]
	for _, id := range a.dyDock.ordered() {
		if a.dyDock.isHidden(id, availPages) || !a.dyDockEntryAvailable(id) {
			continue
		}
		sp := dyDockByID[id]
		var it dyDockRenderItem
		it.spec = sp
		switch id {
		case dyDockHist:
			it.active = a.hubUI.open
			it.onClick = a.openHubHistory
		case dyDockDownloads:
			it.active = a.dl.open
			it.onClick = func() { a.dl.open = true }
		case dyDockHome:
			p := a.home
			it.active = p == root
			it.onClick = func() {
				if a.isHome(a.cur()) {
					a.cycleOrbit()
				} else {
					a.root(p)
				}
			}
		case dyDockLikes:
			it.active = a.mine != nil && a.mine["喜欢"] != nil && root == a.mine["喜欢"]
			it.onClick = func() { a.openDyMineFromDock("喜欢", "登录后可查看我的喜欢") }
		case dyDockSaves:
			it.active = a.mine != nil && a.mine["收藏"] != nil && root == a.mine["收藏"]
			it.onClick = func() { a.openDyMineFromDock("收藏", "登录后可查看我的收藏") }
		default:
			p := a.dyDockPage(id)
			it.active = p == root
			it.onClick = func() { a.root(p) }
		}
		if len(items) > 0 && items[len(items)-1].spec.group != sp.group {
			divs++
		}
		items = append(items, it)
	}
	return items, divs
}

func (a *app) renderDouyinDock(c *ui.Context, h float32) {
	items, divs := a.dyDockRenderItems()
	dock, look := a.dockFrame(c, "dock", h, len(items), divs)
	dock.Children(func() {
		for i, it := range items {
			if i > 0 && items[i-1].spec.group != it.spec.group {
				ui.Box(c.Key("div-"+items[i-1].spec.id+"-"+it.spec.id)).Height(1).Margin(2, 10).Background(pal.hairline)
			}
			if dockRow(c, "dock:"+it.spec.id, it.spec.icon, it.spec.label, it.active, pal.strong, look, "") && it.onClick != nil {
				it.onClick()
			}
		}
	})
}

func dyDockMoveButton(c *ui.Context, key string, icon *ui.SVG, label string, disabled bool) bool {
	b := ui.ButtonBase(c.Key(key)).Size(26, 26).Radius(6).Center().FocusRing(false).
		Disabled(disabled).Label(tl(label)).Border(1, pal.hairline)
	if disabled {
		b.Opacity(0.32)
	} else if b.Hovered() || b.FocusVisible() {
		b.Background(pal.press)
	} else {
		b.Background(pal.pillBg)
	}
	b.Children(func() {
		ui.Icon(c, icon).Size(13, 13).TextColor(onOff(b.Hovered() && !disabled, pal.strong, pal.muted))
	})
	return !disabled && b.Clicked()
}

func (a *app) dyDockSettings(c *ui.Context, s *settingsUI) {
	s.group("抖音侧栏", func() {
		ord := a.dyDock.ordered()
		availPages := a.dyDockAvailablePages()
		lastPageShown := a.dyDock.visiblePageCount(availPages) <= 1
		for i, id := range ord {
			sp := dyDockByID[id]
			s.row(sp.label, sp.note, func() {
				ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
					if dyDockMoveButton(c, "dy-dock-up:"+id, iconChevronUp, sp.label+" 上移", i == 0) {
						a.dyDock.move(id, -1)
					}
					if dyDockMoveButton(c, "dy-dock-down:"+id, iconChevronDown, sp.label+" 下移", i == len(ord)-1) {
						a.dyDock.move(id, 1)
					}
					shown := !a.dyDock.isHidden(id, availPages)
					disabled := shown && sp.isPage && lastPageShown && slices.Contains(availPages, id)
					sw := ui.Switch(c.Key("dy-dock-shown:"+id), &shown).Label(tl("显示 " + sp.label)).Disabled(disabled)
					if sw.Changed() {
						a.dyDock.hide(id, !shown, availPages)
					}
				})
			})
		}
		if order, hidden := a.dyDock.names(); order != nil || hidden != nil {
			s.row("重置侧栏", "恢复抖音左侧栏默认顺序与显示状态，至少保留一个页面入口", func() {
				if ui.Button(c.Key("dy-dock-reset"), tl("恢复默认")).Clicked() {
					a.dyDock.reset()
				}
			})
		}
	})
}
