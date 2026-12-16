// Copyright 2026 MyDouyin Authors
// SPDX-License-Identifier: Apache-2.0

package core

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"douyin/internal/weread"
)

func init() { constructors[ModeWeread] = newWereadMode }

const (
	wrChShelf    = "shelf"
	wrChDiscover = "discover"
	wrTOCRoute   = "toc"
)

// wereadMode is MyWXRead: 微信读书 through internal/weread. Chapters open the
// TV reader through /api/v1/weread/chapter; login is cookie import from a
// desktop browser session (wr_vid/wr_skey).
type wereadMode struct {
	base
	e      *env
	client *weread.Client

	mu     sync.Mutex
	user   *weread.WebUser
	userAt time.Time
}

var newWereadClient = func(opts weread.Options) (*weread.Client, error) {
	return weread.NewClient(opts)
}

func newWereadMode(e *env) (adapter, error) {
	dir := ""
	if e.profileDir != "" {
		dir = filepath.Join(e.profileDir, "weread")
	}
	profilePath := ""
	if dir != "" {
		profilePath = filepath.Join(dir, "weread-session.json")
	}
	cl, err := newWereadClient(weread.Options{ProfilePath: profilePath})
	if err != nil {
		return nil, err
	}
	return &wereadMode{e: e, client: cl}, nil
}

func (w *wereadMode) Info(ctx context.Context) ModeInfo {
	return ModeInfo{Ready: true, SignedIn: w.Auth(ctx).SignedIn}
}

func (w *wereadMode) Auth(ctx context.Context) AuthState {
	_, web := w.client.AuthState()
	if !web {
		return AuthState{SignedIn: false, CanImport: true}
	}
	u, err := w.cachedUser(ctx)
	if err != nil || u == nil {
		return AuthState{SignedIn: true, CanImport: true}
	}
	state := AuthState{SignedIn: true, Account: u.Name, CanImport: true}
	if u.VID > 0 {
		state.AccountID = strconv.Itoa(u.VID)
		state.Account = firstNonEmptyString(u.Name, state.AccountID)
	}
	return state
}

func (w *wereadMode) cachedUser(ctx context.Context) (*weread.WebUser, error) {
	w.mu.Lock()
	if w.user != nil && time.Since(w.userAt) < 5*time.Minute {
		u := w.user
		w.mu.Unlock()
		return u, nil
	}
	w.mu.Unlock()
	u, err := w.client.User(ctx)
	if err != nil {
		return nil, err
	}
	w.mu.Lock()
	w.user, w.userAt = u, time.Now()
	w.mu.Unlock()
	return u, nil
}

func (w *wereadMode) QRStart(context.Context) (QRStart, error) {
	return QRStart{}, ErrUnsupported("微信读书暂不支持内置扫码，请在浏览器登录 weread.qq.com 后导入 Cookie")
}

// ImportAuth accepts {"cookie": "wr_vid=…; wr_skey=…"} or the raw header.
func (w *wereadMode) ImportAuth(ctx context.Context, raw []byte) (AuthState, error) {
	var cookie string
	var obj map[string]interface{}
	if err := json.Unmarshal(raw, &obj); err == nil {
		for _, k := range []string{"cookie", "cookies", "raw"} {
			if v, ok := obj[k].(string); ok && v != "" {
				cookie = v
				break
			}
		}
		if cookie == "" {
			var pairs []string
			for k, v := range obj {
				if s, ok := v.(string); ok && strings.HasPrefix(k, "wr_") {
					pairs = append(pairs, k+"="+s)
				}
			}
			cookie = strings.Join(pairs, "; ")
		}
	}
	if cookie == "" {
		cookie = strings.TrimSpace(string(raw))
	}
	if cookie == "" || !strings.Contains(cookie, "wr_vid") {
		return AuthState{}, errBadRequest("Cookie 里没有 wr_vid，请从已登录的 weread.qq.com 浏览器复制完整 Cookie")
	}
	w.client.ImportCookie(cookie)
	w.mu.Lock()
	w.user = nil
	w.mu.Unlock()
	u, err := w.client.User(ctx)
	if err != nil || u == nil || u.VID == 0 {
		w.client.ImportCookie("")
		return AuthState{}, errBadRequest("这份 Cookie 已失效或不含有效登录态，请重新从浏览器复制")
	}
	return w.Auth(ctx), nil
}

func (w *wereadMode) Logout(context.Context) error {
	w.client.ImportCookie("")
	w.mu.Lock()
	w.user = nil
	w.mu.Unlock()
	return nil
}

func (w *wereadMode) Close() {}
func (w *wereadMode) Trim()  {}

func (w *wereadMode) Channels(context.Context) ([]ChannelTab, error) {
	return []ChannelTab{
		{ID: wrChShelf, Title: "书架", Kind: "grid"},
		{ID: wrChDiscover, Title: "发现", Kind: "grid"},
	}, nil
}

func (w *wereadMode) Feed(ctx context.Context, q FeedQuery) (FeedPage, error) {
	switch q.Channel {
	case wrChShelf, "":
		books, err := w.client.Shelf(ctx)
		if err != nil {
			return FeedPage{}, err
		}
		return FeedPage{Items: w.shelfCards(books)}, nil
	case wrChDiscover:
		// 发现页复用搜索接口的热门兜底；无独立推荐 API 时给空列表。
		return FeedPage{Items: nil}, nil
	}
	return FeedPage{}, errNotFound("微信读书没有这个频道：" + q.Channel)
}

func (w *wereadMode) shelfCards(bs []weread.ShelfBook) []MediaCard {
	out := make([]MediaCard, 0, len(bs))
	for _, b := range bs {
		if b.BookID == "" {
			continue
		}
		sub := "未开始"
		if b.ReadProgress > 0 {
			sub = fmt.Sprintf("读到 %d%%", b.ReadProgress)
		}
		if b.Finish == 1 {
			sub += " · 已完结"
		}
		out = append(out, MediaCard{
			Source: ModeWeread, ID: b.BookID, Title: b.Title, Author: b.Author,
			Subtitle: strings.TrimSpace(sub), Cover: coverURL(b.Cover), Aspect: Aspect3x4,
		})
	}
	return out
}

func coverURL(cover string) string {
	if cover == "" {
		return ""
	}
	if strings.HasPrefix(cover, "//") {
		return "https:" + cover
	}
	return cover
}

func (w *wereadMode) Search(ctx context.Context, q, cursor string) (SearchSection, error) {
	const pageSize = 20
	offset := adaptAtoi(cursor)
	books, err := w.client.SearchWeb(ctx, q, pageSize, offset)
	if err != nil {
		return SearchSection{}, err
	}
	out := SearchSection{}
	for _, b := range books {
		if b.BookID == "" {
			continue
		}
		out.Items = append(out.Items, MediaCard{
			Source: ModeWeread, ID: b.BookID, Title: b.Title, Author: b.Author,
			Subtitle: b.Category, Cover: coverURL(b.Cover), Aspect: Aspect3x4,
		})
	}
	if len(books) >= pageSize {
		out.NextCursor = strconv.Itoa(offset + len(books))
	}
	return out, nil
}

func (w *wereadMode) Detail(ctx context.Context, q DetailQuery) (Detail, error) {
	info, err := w.client.BookInfoWeb(ctx, q.ID)
	if err != nil {
		return Detail{}, err
	}
	chapters, err := w.client.ChapterInfosWeb(ctx, q.ID)
	if err != nil {
		return Detail{}, err
	}
	eps := make([]Episode, 0, len(chapters))
	for i, ch := range chapters {
		title := ch.Title
		if ch.Paid == 1 {
			title += " 🔒"
		}
		eps = append(eps, Episode{Index: i, ID: strconv.Itoa(ch.ChapterUID), Title: title})
	}
	card := MediaCard{
		Source: ModeWeread, ID: info.BookID, Title: info.Title, Author: info.Author,
		Subtitle: info.Category, Cover: coverURL(info.Cover), Aspect: Aspect3x4,
		TotalEpisodes: len(eps),
	}
	return Detail{
		Card:        card,
		Description: info.Intro,
		Tags:        nonEmpty(info.Category, info.Publisher, wrWords(info.TotalWords)),
		Routes:      []Route{{ID: wrTOCRoute, Name: "目录", Episodes: eps}},
		CanCollect:  true,
	}, nil
}

func wrWords(n int) string {
	if n >= 10000 {
		return fmt.Sprintf("%.1f 万字", float64(n)/10000)
	}
	if n > 0 {
		return strconv.Itoa(n) + " 字"
	}
	return ""
}

// Chapter reads itemID (chapterUid) of bookID through the web API; an empty
// itemID falls back to the first chapter.
func (w *wereadMode) Chapter(ctx context.Context, bookID, itemID string) (ReadChapter, error) {
	if bookID == "" {
		return ReadChapter{}, errBadRequest("缺少 book")
	}
	chapters, err := w.client.ChapterInfosWeb(ctx, bookID)
	if err != nil {
		return ReadChapter{}, err
	}
	if len(chapters) == 0 {
		return ReadChapter{}, errNotFound("目录为空")
	}
	idx := 0
	if itemID != "" {
		idx = -1
		for i, ch := range chapters {
			if strconv.Itoa(ch.ChapterUID) == itemID {
				idx = i
				break
			}
		}
		if idx < 0 {
			return ReadChapter{}, errNotFound("目录里没有这一章")
		}
	}
	meta := chapters[idx]
	out := ReadChapter{
		BookID: bookID, ItemID: strconv.Itoa(meta.ChapterUID), Title: meta.Title,
		Index: idx, Total: len(chapters),
	}
	if idx > 0 {
		out.PrevID = strconv.Itoa(chapters[idx-1].ChapterUID)
	}
	if idx+1 < len(chapters) {
		out.NextID = strconv.Itoa(chapters[idx+1].ChapterUID)
	}
	paras, err := w.client.ChapterTextWeb(ctx, bookID, meta.ChapterUID)
	if err != nil {
		return ReadChapter{}, err
	}
	if len(paras) == 0 {
		out.Locked = true
		out.Notice = "这一章需要在微信读书里购买或开通会员后才能读"
	} else {
		out.Paragraphs = paras
	}
	return out, nil
}

// SaveProgress uploads the reading position to weread.qq.com.
func (w *wereadMode) SaveProgress(ctx context.Context, p ReadProgress) error {
	if p.BookID == "" || p.ItemID == "" {
		return errBadRequest("缺少 bookId 或 itemId")
	}
	uid, err := strconv.Atoi(p.ItemID)
	if err != nil {
		return errBadRequest("itemId 不是章节号")
	}
	return w.client.ReadProgressUpload(ctx, p.BookID, uid, 0, 0, p.Paragraph)
}

// --- API wiring (mirrors fqChapter/fqProgress) ---

func (c *Core) weread() (*wereadMode, error) {
	a, err := c.modeLocked(ModeWeread)
	if err != nil {
		return nil, err
	}
	w, ok := a.(*wereadMode)
	if !ok {
		return nil, ErrUnsupported("微信读书尚未接入")
	}
	return w, nil
}

func (c *Core) wrChapter(r *http.Request) (any, error) {
	w, err := c.weread()
	if err != nil {
		return nil, err
	}
	q := r.URL.Query()
	return w.Chapter(r.Context(), q.Get("book"), q.Get("item"))
}

func (c *Core) wrProgress(r *http.Request) (any, error) {
	var p ReadProgress
	if err := decodeBody(r, &p); err != nil {
		return nil, err
	}
	w, err := c.weread()
	if err != nil {
		return nil, err
	}
	if err := w.SaveProgress(r.Context(), p); err != nil {
		return nil, err
	}
	return map[string]bool{"ok": true}, nil
}
