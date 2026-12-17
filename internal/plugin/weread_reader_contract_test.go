package plugin

import (
	"io/fs"
	"strings"
	"testing"
	"testing/fstest"
)

// 仅替换网络层，执行随包入口，验证登录状态、书架、目录和正文能串起来。
func TestWeReadEmbeddedReaderContract(t *testing.T) {
	sub, err := fs.Sub(builtinFS, "builtin/weread")
	if err != nil {
		t.Fatal(err)
	}
	m, err := readManifestFromFS(sub, true, "")
	if err != nil {
		t.Fatal(err)
	}
	entry, err := fs.ReadFile(sub, m.Entry)
	if err != nil {
		t.Fatal(err)
	}
	files := fstest.MapFS{
		m.Entry: {Data: entry},
		"api.ts": {Data: []byte(`
export async function authStatus() { return { signedIn: true, account: "读者", vid: "879" }; }
export async function fetchShelf() { return [{bookId: "book", title: "测试书", readProgress: 12}]; }
export async function fetchBookInfo() { return {bookId: "book", title: "测试书", format: "epub"}; }
export async function fetchChapterInfos(book) {
  if (book === "empty") return [];
  if (book === "other") return [{chapterUid: 42, title: "另一本书"}];
  return [{chapterUid: 19, title: "序章"}, {chapterUid: 763, chapterIdx: 2, title: "第二章"}];
}
export async function readChapterText(book, item) { return {paragraphs: [String(item), "正文"]}; }
export async function searchBooks() { return []; }
export async function uploadProgress(book, uid, idx, progress) {
  if (book !== "book" || uid !== 763 || idx !== 2 || progress !== 123) throw new Error("进度与目录不符");
}
export function importCookie() {}
export function logout() {}
`)},
	}
	cp, err := compilePluginFS(m, files)
	if err != nil {
		t.Fatal(err)
	}
	inst, err := newScriptInstance(m, RuntimeConfig{}, nil, cp)
	if err != nil {
		t.Fatal(err)
	}
	defer inst.Close()
	ctx := t.Context()
	auth, err := inst.AuthStatus(ctx)
	if err != nil || !auth.SignedIn || auth.UserID != "879" || auth.Nickname != "读者" {
		t.Fatalf("账号字段未正确传入内核 %+v %v", auth, err)
	}
	home, err := inst.HomeFeed(ctx, "")
	if err != nil || len(home.Sections) == 0 || len(home.Sections[0].Cards) != 1 || home.Sections[0].Cards[0].ID != "book" {
		t.Fatalf("书架或在读分组异常 %+v %v", home, err)
	}
	episodes, err := inst.AllEpisodes(ctx, "book")
	if err != nil || len(episodes) != 2 || episodes[1].ID != "763" {
		t.Fatalf("章节编号错误 %+v %v", episodes, err)
	}
	chapter, err := inst.ReadChapter(ctx, "book", episodes[1].ID)
	if err != nil || chapter.ItemID != "763" || chapter.Index != 1 || chapter.PrevID != "19" || len(chapter.Paragraphs) != 2 || chapter.Paragraphs[0] != "763" {
		t.Fatalf("续读章节错误 %+v %v", chapter, err)
	}
	if err := inst.SaveChapterProgress(ctx, ChapterProgress{BookID: "book", ItemID: "763", Paragraph: 123}); err != nil {
		t.Fatal(err)
	}
	other, err := inst.ReadChapter(ctx, "other", "")
	if err != nil || other.ItemID != "42" || other.Total != 1 {
		t.Fatalf("切书后目录错误 %+v %v", other, err)
	}
	if _, err := inst.ReadChapter(ctx, "empty", ""); err == nil || !strings.Contains(err.Error(), "目录为空") {
		t.Fatalf("空目录提示异常 %v", err)
	}
}
