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
	files := fstest.MapFS{
		"api.ts": {Data: []byte(`
export async function authStatus() { return { signedIn: true, account: "读者", vid: "879" }; }
export async function fetchPromo() { return []; }
export async function fetchRanks() { return {lists: [], categories: []}; }
export async function fetchProgress() { return null; }
export async function fetchCategoryBooks() { return {books: [], hasMore: false}; }
export async function fetchReviews() { return []; }
export async function getLoginUid() { return ""; }
export async function getLoginInfo() { return null; }
export const LOGIN_CONFIRM_URL = "";
export function appIdFor() { return ""; }
export async function fetchShelf() { return [{bookId: "book", title: "测试书", readProgress: 12}]; }
export async function fetchBookInfo() { return {bookId: "book", title: "测试书", format: "epub"}; }
export async function fetchChapterInfos(book) {
  if (book === "empty") return [];
  if (book === "other") return [{chapterUid: 42, title: "另一本书"}];
  return [{chapterUid: 19, title: "序章"}, {chapterUid: 763, chapterIdx: 2, title: "第二章"}];
}
export async function readChapterText(book, item) {
  const paragraphs = [String(item)], offsets = [0];
  for (let i = 1; i < 125; i++) {
    paragraphs.push("第" + i + "段");
    offsets.push(i * 10);
  }
  return {paragraphs, offsets, images: [], empty: false, preview: false};
}
export async function searchBooks() { return []; }
export async function uploadProgress(book, pos, seconds) {
  if (book !== "book" || pos.chapterUid !== 763 || pos.chapterIdx !== 2 ||
      pos.offset !== 1230 || pos.summary !== "第123段第124段" || pos.progress !== 100 || seconds < 0) {
    throw new Error("进度与目录不符");
  }
}
export function importCookie() {}
export function logout() {}
`)},
	}
	for _, name := range []string{m.Entry, "chapter.ts", "crypto.ts"} {
		data, err := fs.ReadFile(sub, name)
		if err != nil {
			t.Fatal(err)
		}
		files[name] = &fstest.MapFile{Data: data}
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
	found := false
	for _, section := range home.Sections {
		if section.ID == "shelf" && len(section.Cards) == 1 && section.Cards[0].ID == "book" {
			found = true
		}
	}
	if err != nil || !found {
		t.Fatalf("书架或在读分组异常 %+v %v", home, err)
	}
	episodes, err := inst.AllEpisodes(ctx, "book")
	if err != nil || len(episodes) != 2 || episodes[1].ID != "763" {
		t.Fatalf("章节编号错误 %+v %v", episodes, err)
	}
	chapter, err := inst.ReadChapter(ctx, "book", episodes[1].ID)
	if err != nil || chapter.ItemID != "763" || chapter.Index != 1 || chapter.PrevID != "19" || len(chapter.Paragraphs) != 125 || chapter.Paragraphs[0] != "763" {
		t.Fatalf("续读章节错误 %+v %v", chapter, err)
	}
	if _, err := inst.ReadChapter(ctx, "book", "19"); err != nil {
		t.Fatal(err)
	}
	progress := ChapterProgress{BookID: "book", ItemID: "763", Paragraph: 123}
	if err := inst.SaveChapterProgress(ctx, progress); err != nil {
		t.Fatalf("预读相邻章节后保存进度失败 %v", err)
	}
	for _, id := range []string{"763abc", "999"} {
		if err := inst.SaveChapterProgress(ctx, ChapterProgress{BookID: "book", ItemID: id}); err == nil {
			t.Fatalf("接受了无效章节号 %q", id)
		}
	}
	other, err := inst.ReadChapter(ctx, "other", "")
	if err != nil || other.ItemID != "42" || other.Total != 1 {
		t.Fatalf("切书后目录错误 %+v %v", other, err)
	}
	if err := inst.SaveChapterProgress(ctx, progress); err != nil {
		t.Fatalf("切书后未能保存上一本书的位置 %v", err)
	}
	if _, err := inst.ReadChapter(ctx, "empty", ""); err == nil || !strings.Contains(err.Error(), "目录为空") {
		t.Fatalf("空目录提示异常 %v", err)
	}
}
