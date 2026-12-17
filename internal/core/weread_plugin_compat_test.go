package core

import (
	"context"
	"net/http"
	"os"
	"path/filepath"
	"testing"

	"douyin/internal/plugin"
	"douyin/internal/weread"
)

// 旧版和新版阅读器使用同一组书籍、章节与账号编号。
type testWeReadPlugin struct {
	plugin.BaseInstance
	writes chan plugin.ChapterProgress
}

func (p *testWeReadPlugin) AuthStatus(context.Context) (plugin.AuthInfo, error) {
	return plugin.AuthInfo{SignedIn: true, UserID: "879", Nickname: "读者"}, nil
}

func (p *testWeReadPlugin) HomeFeed(context.Context, string) (plugin.HomeFeed, error) {
	return plugin.HomeFeed{Sections: []plugin.FeedSection{{
		ID: "reading", Title: "在读", Cards: []plugin.CatalogCard{{ID: "book", Title: "测试书", ContentKind: "book"}},
	}}}, nil
}

func (p *testWeReadPlugin) Detail(context.Context, string) (plugin.WorkDetail, error) {
	return plugin.WorkDetail{Card: plugin.CatalogCard{ID: "book", Title: "测试书", ContentKind: "book"}}, nil
}

func (p *testWeReadPlugin) AllEpisodes(context.Context, string) ([]plugin.EpisodeItem, error) {
	return []plugin.EpisodeItem{
		{ID: "19", Number: 1, Token: "book:19", Title: "序章"},
		{ID: "763", Number: 2, Token: "book:763", Title: "第二章"},
	}, nil
}

func (p *testWeReadPlugin) ReadChapter(_ context.Context, book, item string) (plugin.ChapterContent, error) {
	if book != "book" || item != "763" {
		return plugin.ChapterContent{}, errBadRequest("章节编号不匹配")
	}
	return plugin.ChapterContent{BookID: book, ItemID: item, Index: 1, Total: 2, PrevID: "19",
		Title: "第二章", Paragraphs: []string{"甲", "乙"}, ProgressAt: 1797492077000}, nil
}

func (p *testWeReadPlugin) SaveChapterProgress(_ context.Context, progress plugin.ChapterProgress) error {
	p.writes <- progress
	return nil
}

func TestWeReadPluginShelfChapterAndBookmark(t *testing.T) {
	c := startCore(t, Config{})
	m, ok := c.Plugins().Manifest("weread")
	if !ok || !m.Builtin || !m.HasCapability(plugin.CapReader) {
		t.Fatal("缺少预装阅读插件")
	}
	p := &testWeReadPlugin{writes: make(chan plugin.ChapterProgress, 2)}
	c.Plugins().RegisterCustom(m, func(m plugin.Manifest, _ plugin.RuntimeConfig, h *plugin.HistoryStore) (plugin.Instance, error) {
		p.M, p.Hist = m, h
		return p, nil
	})
	get := func(path string, out any) {
		t.Helper()
		if status := call(t, c, "GET", "/api/v1/"+path, nil, out); status != http.StatusOK {
			t.Fatalf("%s 返回 %d", path, status)
		}
	}
	var page FeedPage
	get("modes/weread/feed?channel=shelf", &page)
	if len(page.Shelves) != 1 || len(page.Shelves[0].Items) != 1 || page.Shelves[0].Aspect != Aspect3x4 || page.Shelves[0].Items[0].ID != "book" {
		t.Fatalf("书架内容异常 %+v", page)
	}
	var auth struct{ Modes map[Mode]AuthState }
	get("auth/status", &auth)
	if s := auth.Modes[ModeWeread]; !s.SignedIn || s.Account != "读者" || s.AccountID != "879" {
		t.Fatalf("未取得与旧书签相同的账号标识 %+v", s)
	}
	var detail Detail
	get("modes/weread/detail?id=book", &detail)
	if detail.ResumeRouteID != "" || len(detail.Routes) != 1 || detail.Routes[0].ID != wrTOCRoute || len(detail.Routes[0].Episodes) != 2 {
		t.Fatalf("目录异常 %+v", detail.Routes)
	}
	item := detail.Routes[0].Episodes[1].ID
	if item != "763" {
		t.Fatalf("应使用原始章节编号，实际为 %q", item)
	}
	for _, prefix := range []string{"weread", "modes/weread"} {
		var chapter ReadChapter
		get(prefix+"/chapter?book=book&item="+item, &chapter)
		if chapter.ItemID != item || chapter.Index != 1 || chapter.PrevID != "19" || len(chapter.Paragraphs) != 2 || chapter.ProgressAt != 1797492077000 {
			t.Fatalf("%s 返回错误章节 %+v", prefix, chapter)
		}
		progress := ReadProgress{BookID: "book", ItemID: item, Paragraph: 1, Offset: 7}
		if code := call(t, c, "POST", "/api/v1/"+prefix+"/progress", progress, nil); code != http.StatusOK {
			t.Fatalf("%s 记录进度失败 %d", prefix, code)
		}
		select {
		case got := <-p.writes:
			if got.BookID != "book" || got.ItemID != "763" || got.Paragraph != 1 || got.Offset != 7 {
				t.Fatalf("进度不完整 %+v", got)
			}
		default:
			t.Fatal("插件未收到进度")
		}
	}
}

func TestWeReadLegacyProfileSelection(t *testing.T) {
	c := startCore(t, Config{})
	dir := c.env.profileDir
	path := filepath.Join(dir, "weread", "weread-session.json")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	legacy, err := weread.NewClient(weread.Options{ProfilePath: path})
	if err != nil {
		t.Fatal(err)
	}
	// 只在临时目录构造离线状态，不请求平台。
	legacy.ImportCookie("offline-test")
	if _, ok := c.signInMode(ModeWeread).(*wereadMode); !ok {
		t.Fatal("旧用户升级时应沿用原阅读器")
	}
	if _, err := os.Stat(filepath.Join(dir, "weread-session.json")); !os.IsNotExist(err) {
		t.Fatal("旧账号资料不应复制给插件")
	}
	legacy.ImportCookie("")
	c.resetModes()
	if a, err := c.modeLocked(ModeWeread); err != nil {
		t.Fatal(err)
	} else if _, ok := a.(*pluginMode); !ok {
		t.Fatalf("退出旧账号后重新加载应走插件，实际为 %T", a)
	}
}
