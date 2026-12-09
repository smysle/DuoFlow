package core

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"douyin/internal/dy"
	"douyin/internal/hub"
	"douyin/internal/media"
	"douyin/internal/tiktok"
)

func init() { constructors[ModeDouyin] = newDYMode }

// Douyin's CDNs want its page's Referer (internal/app/preload.go).
var (
	dyVideoHeaders = map[string]string{"Referer": "https://www.douyin.com/", "User-Agent": "Mozilla/5.0"}
	dyLiveHeaders  = map[string]string{"Referer": "https://live.douyin.com/", "User-Agent": "Mozilla/5.0"}
)

// dyAPI is the subset of *dy.Client used by search, creator feeds, and follow writes.
type dyAPI interface {
	SearchGeneralElseVideos(keyword string) dy.Pager[dy.Video]
	SearchLive(keyword string) dy.Pager[dy.Video]
	SearchUsers(keyword string) ([]dy.User, error)
	Profile(secUID string) (dy.User, error)
	Posts(secUID string) dy.Pager[dy.Video]
	SetFollowed(uid, secUID string, on bool) (int, error)
}

// dyMode is MyDouyin: dy's client, its writes through the broker's page
// (companion, else the TV's WebView, else ErrNeedCompanion).
type dyMode struct {
	base
	e       *env
	c       *dy.Client
	testAPI dyAPI
	pages   *cursorPages[dy.Video]
	notes   *cursorPages[dy.Comment]
	videos  *videoCache
	users   *userCache

	mu             sync.Mutex
	account        string
	cookieFileInfo os.FileInfo
	cookieSignedIn bool
	qrSession      string
	qrExpires      time.Time
}

func newDYMode(e *env) (adapter, error) {
	c, err := dy.NewAt(e.profileDir, nil) // cookies under e.profileDir (Douyin/)
	if err != nil {
		return nil, ErrUpstream(fmt.Errorf("抖音初始化失败：%w", err))
	}
	c.SetWeb(e.Web("douyin"))
	return &dyMode{e: e, c: c, pages: newCursorPages[dy.Video](), notes: newCursorPages[dy.Comment](), videos: newVideoCache(), users: newUserCache()}, nil
}

func (m *dyMode) api() dyAPI {
	if m.testAPI != nil {
		return m.testAPI
	}
	return m.c
}

// signedIn reuses the parsed login state while the cookie file is unchanged.
func (m *dyMode) signedIn() bool {
	path := filepath.Join(m.e.profileDir, "cookies.json")
	m.mu.Lock()
	defer m.mu.Unlock()
	info, err := os.Stat(path)
	if err != nil {
		m.cookieFileInfo = nil
		return false
	}
	sameFile := func(a, b os.FileInfo) bool {
		return a != nil && b != nil && os.SameFile(a, b) && a.Size() == b.Size() && a.ModTime().Equal(b.ModTime())
	}
	if sameFile(info, m.cookieFileInfo) {
		return m.cookieSignedIn
	}
	m.cookieFileInfo = nil
	raw, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	var cookies []dy.Cookie
	if json.Unmarshal(raw, &cookies) != nil {
		return false
	}
	signedIn := dy.LoggedIn(cookies)
	if after, err := os.Stat(path); err == nil && sameFile(info, after) {
		m.cookieFileInfo, m.cookieSignedIn = after, signedIn
	}
	return signedIn
}

func (m *dyMode) Info(context.Context) ModeInfo {
	return ModeInfo{Ready: true, SignedIn: m.signedIn()}
}

func dyErr(err error) error {
	var ce *Error
	switch {
	case err == nil || errors.As(err, &ce):
		return err
	case errors.Is(err, dy.ErrNeedLogin):
		return ErrNeedLogin("抖音说没登录：请重新导入 Cookie，或用电脑端「客厅伴侣」同步登录")
	case errors.Is(err, dy.ErrVerify):
		return ErrNeedCompanion("抖音要求先完成验证：请在配对的电脑上打开 MyDouyin 刷一下抖音，过了验证再试")
	}
	return err
}

var dyChannels = []ChannelTab{
	{ID: "recommend", Title: "推荐", Kind: "short_feed"},
	{ID: "follow", Title: "关注", Kind: "grid"},
	{ID: "live", Title: "直播", Kind: "live"},
	{ID: "history", Title: "历史", Kind: "grid"},
}

func (m *dyMode) Channels(context.Context) ([]ChannelTab, error) { return dyChannels, nil }

func (m *dyMode) Feed(ctx context.Context, q FeedQuery) (FeedPage, error) {
	if secUID, ok := strings.CutPrefix(q.Channel, "author:"); ok {
		return m.authorFeed(ctx, strings.TrimSpace(secUID), q.Cursor)
	}
	var start func() dy.Pager[dy.Video]
	switch q.Channel {
	case "", "recommend":
		start = func() dy.Pager[dy.Video] { return m.c.Feed }
	case "follow", "history":
		if !m.signedIn() {
			return FeedPage{}, ErrNeedLogin("登录抖音后查看" + map[string]string{"follow": "关注", "history": "观看历史"}[q.Channel])
		}
		start = m.c.FollowFeed
		if q.Channel == "history" {
			start = m.c.History
		}
	case "live":
		start = m.c.LiveRooms
	default:
		return FeedPage{}, errNotFound("抖音没有这个频道：" + q.Channel)
	}
	vs, next, err := m.pages.page(ctx, q.Channel, q.Cursor, start)
	if err != nil {
		return FeedPage{}, dyErr(err)
	}
	if q.Channel == "follow" {
		// Everyone in 关注 is followed, but Douyin's follow feed leaves follow_status out,
		// which showed 关注 unset on every video played from it (#267).
		for i := range vs {
			vs[i].AuthorFollow = max(vs[i].AuthorFollow, 1)
		}
	}
	skipLive := q.Channel != "live" && m.e.settings.Get().SkipLive
	return FeedPage{Items: shortCards(m.e, ModeDouyin, m.videos, vs, skipLive), NextCursor: next, HasMore: next != ""}, nil
}

const (
	dySearchInitialMinVideos = 12
	dySearchAuxTimeout       = 6 * time.Second
)

func (m *dyMode) Search(ctx context.Context, q, cursor string) (SearchSection, error) {
	cards, next, err := m.searchVideos(ctx, q, cursor, 1, 2)
	if err != nil {
		return SearchSection{}, dyErr(err)
	}
	return SearchSection{Kind: "video", Items: cards, NextCursor: next}, nil
}

func (m *dyMode) SearchMulti(ctx context.Context, q, cursor string) ([]SearchSection, error) {
	if cursor != "" {
		if strings.HasPrefix(cursor, "search-live:") {
			vs, next, err := m.pages.page(ctx, "search-live:"+q, cursor, nil)
			if err != nil {
				return nil, dyErr(err)
			}
			return []SearchSection{{
				Source: ModeDouyin, Kind: "live", Label: "直播",
				Items: shortCards(m.e, ModeDouyin, m.videos, vs, false), NextCursor: next,
			}}, nil
		}
		cards, next, err := m.searchVideos(ctx, q, cursor, 1, 2)
		if err != nil {
			return nil, dyErr(err)
		}
		return []SearchSection{{
			Source: ModeDouyin, Kind: "video", Label: "视频",
			Items: cards, NextCursor: next,
		}}, nil
	}

	auxCtx, auxCancel := context.WithTimeout(ctx, dySearchAuxTimeout)
	defer auxCancel()

	var (
		videoCards []MediaCard
		videoNext  string
		videoErr   error
		liveCards  []MediaCard
		liveNext   string
		liveErr    error
		userCards  []MediaCard
		usersErr   error
		wg         sync.WaitGroup
	)
	wg.Add(3)
	go func() {
		defer wg.Done()
		videoCards, videoNext, videoErr = m.searchVideos(ctx, q, "", dySearchInitialMinVideos, 2)
	}()
	go func() {
		defer wg.Done()
		vs, next, err := m.pages.page(auxCtx, "search-live:"+q, "", func() dy.Pager[dy.Video] { return m.api().SearchLive(q) })
		if err != nil {
			liveErr = err
			return
		}
		liveCards, liveNext = shortCards(m.e, ModeDouyin, m.videos, vs, false), next
	}()
	go func() {
		defer wg.Done()
		us, err := m.fetchUsers(auxCtx, q)
		if err != nil {
			usersErr = err
			return
		}
		userCards = dyUserCards(m.e, m.videos, m.users, us, m.signedIn())
	}()
	wg.Wait()

	var sections []SearchSection
	if len(userCards) > 0 {
		sections = append(sections, SearchSection{Source: ModeDouyin, Kind: "user", Label: "用户", Items: userCards})
	}
	if len(liveCards) > 0 {
		sections = append(sections, SearchSection{Source: ModeDouyin, Kind: "live", Label: "直播", Items: liveCards, NextCursor: liveNext})
	}
	if videoErr == nil && (len(videoCards) > 0 || len(sections) == 0) {
		sections = append(sections, SearchSection{Source: ModeDouyin, Kind: "video", Label: "视频", Items: videoCards, NextCursor: videoNext})
	}
	if len(sections) == 0 {
		for _, err := range []error{videoErr, liveErr, usersErr} {
			if err != nil {
				return nil, dyErr(err)
			}
		}
		sections = append(sections, SearchSection{Source: ModeDouyin, Kind: "video", Label: "视频", Items: []MediaCard{}})
	}
	return sections, nil
}

func (m *dyMode) fetchUsers(ctx context.Context, q string) ([]dy.User, error) {
	type answer struct {
		users []dy.User
		err   error
	}
	got := make(chan answer, 1)
	m.pages.pending.Go(func() {
		us, err := m.api().SearchUsers(q)
		got <- answer{us, err}
	})
	select {
	case a := <-got:
		return a.users, a.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (m *dyMode) fetchProfile(ctx context.Context, secUID string) (dy.User, error) {
	type answer struct {
		user dy.User
		err  error
	}
	got := make(chan answer, 1)
	m.pages.pending.Go(func() {
		u, err := m.api().Profile(secUID)
		got <- answer{u, err}
	})
	select {
	case a := <-got:
		return a.user, a.err
	case <-ctx.Done():
		return dy.User{}, ctx.Err()
	}
}

func (m *dyMode) searchVideos(ctx context.Context, q, cursor string, minItems, maxFetches int) ([]MediaCard, string, error) {
	return m.collectVideoPages(ctx, "search:"+q, cursor, func() dy.Pager[dy.Video] { return m.api().SearchGeneralElseVideos(q) }, minItems, maxFetches)
}

func (m *dyMode) collectVideoPages(ctx context.Context, key, cursor string, start func() dy.Pager[dy.Video], minItems, maxFetches int) ([]MediaCard, string, error) {
	var out []MediaCard
	seen := map[string]bool{}
	cur := cursor
	for range max(maxFetches, 1) {
		vs, next, err := m.pages.page(ctx, key, cur, start)
		if err != nil {
			if len(out) > 0 {
				return out, cur, nil
			}
			return nil, "", err
		}
		for _, c := range shortCards(m.e, ModeDouyin, m.videos, vs, false) {
			if !seen[c.ID] {
				seen[c.ID] = true
				out = append(out, c)
			}
		}
		cur = next
		if cur == "" || len(out) >= minItems {
			break
		}
	}
	return out, cur, nil
}

func (m *dyMode) authorFeed(ctx context.Context, secUID, cursor string) (FeedPage, error) {
	if secUID == "" {
		return FeedPage{}, errBadRequest("缺少作者 ID")
	}
	key := "author:" + secUID
	start := func() dy.Pager[dy.Video] { return m.api().Posts(secUID) }
	if cursor != "" {
		cards, next, err := m.collectVideoPages(ctx, key, cursor, start, 1, 2)
		if err != nil {
			return FeedPage{}, dyErr(err)
		}
		return FeedPage{Items: cards, NextCursor: next, HasMore: next != ""}, nil
	}

	var (
		prof    dy.User
		profErr error
		cards   []MediaCard
		next    string
		postErr error
		wg      sync.WaitGroup
	)
	wg.Add(2)
	go func() {
		defer wg.Done()
		prof, profErr = m.fetchProfile(ctx, secUID)
	}()
	go func() {
		defer wg.Done()
		cards, next, postErr = m.collectVideoPages(ctx, key, "", start, 1, 2)
	}()
	wg.Wait()

	var hero *MediaCard
	var shelves []Shelf
	if profErr == nil && prof.ID != "" {
		h := dyUserCard(m.e, m.videos, m.users, prof, m.signedIn())
		hero = &h
		if prof.Live != nil && cardID(*prof.Live) != "" && cardID(*prof.Live) != "live:" {
			shelves = append(shelves, Shelf{
				ID:     "live",
				Title:  "正在直播",
				Aspect: Aspect9x16,
				Items:  []MediaCard{shortCard(m.e, ModeDouyin, *prof.Live)},
			})
		}
	} else if cached, ok := m.users.get(secUID); ok {
		h := dyUserCard(m.e, m.videos, m.users, cached, m.signedIn())
		hero = &h
	} else if len(cards) > 0 {
		v, _ := m.videos.get(cards[0].ID)
		u := dy.User{ID: secUID, Name: firstNonEmptyString(v.Author, cards[0].Author), UID: v.AuthorUID, Avatar: v.Avatar, FollowStatus: v.AuthorFollow}
		h := dyUserCard(m.e, m.videos, m.users, u, m.signedIn())
		hero = &h
	}
	if postErr != nil && hero == nil {
		return FeedPage{}, dyErr(postErr)
	}
	if cards == nil {
		cards = []MediaCard{}
	}
	return FeedPage{Hero: hero, Shelves: shelves, Items: cards, NextCursor: next, HasMore: next != ""}, nil
}

func (m *dyMode) Suggest(_ context.Context, q string) ([]string, error) { return m.c.Suggest(q) }

func (m *dyMode) Hot(context.Context) ([]string, error) {
	hs, err := m.c.HotSearch()
	if err != nil {
		return nil, err
	}
	out := make([]string, 0, min(len(hs), 20))
	for _, h := range hs[:min(len(hs), 20)] {
		out = append(out, h.Word)
	}
	return out, nil
}

// video is id's video: the one a list brought, else read again.
func (m *dyMode) video(ctx context.Context, id string) (dy.Video, error) {
	if v, ok := m.videos.get(id); ok {
		return v, nil
	}
	if rid, ok := strings.CutPrefix(id, "live:"); ok {
		v, err := m.c.LiveRoom(ctx, rid)
		if errors.Is(err, dy.ErrLiveEnded) {
			return dy.Video{}, errNotFound("主播已下播")
		}
		return v, err
	}
	v, err := m.c.Video(id)
	if err == nil {
		m.videos.put(cardID(v), v)
	}
	return v, err
}

func (m *dyMode) Detail(ctx context.Context, q DetailQuery) (Detail, error) {
	v, err := m.video(ctx, q.ID)
	if err != nil {
		return Detail{}, dyErr(err)
	}
	return shortDetail(m.e, ModeDouyin, v, m.signedIn()), nil
}

func (m *dyMode) Comments(ctx context.Context, id, cursor string) (CommentPage, error) {
	cs, next, err := m.notes.page(ctx, "comments:"+id, cursor, func() dy.Pager[dy.Comment] { return m.c.Comments(id) })
	if err != nil {
		return CommentPage{}, dyErr(err)
	}
	return shortComments(m.e, ModeDouyin, cs, next), nil
}

func (m *dyMode) Play(ctx context.Context, scope *PlayScope, req PlayRequest) (PlaySession, error) {
	v, err := m.video(ctx, req.ID)
	if err != nil {
		return PlaySession{}, dyErr(err)
	}
	s := shortSession(m.e, ModeDouyin, v, m.signedIn())
	if v.Live != nil {
		rid := strings.TrimPrefix(cardID(v), "live:")
		if err := playLive(ctx, scope, &s, v, req.Quality, media.StreamOptions{Headers: dyLiveHeaders}); err != nil {
			return PlaySession{}, dyErr(err)
		}
		s.Danmaku = DanmakuInfo{Supported: true, Mode: "live", WSEndpoint: "/api/v1/danmaku/ws?source=douyin&roomId=" + rid}
		return s, nil
	}
	if err := playVOD(ctx, scope, &s, v, req.Quality, m.e.settings.Get().PreferredQuality, media.StreamOptions{Headers: dyVideoHeaders}); err != nil {
		return PlaySession{}, dyErr(err)
	}
	s.Danmaku = DanmakuInfo{Supported: true, Mode: "vod", Endpoint: "/api/v1/danmaku?source=douyin&id=" + v.ID}
	return s, nil
}

// dyDanmakuSeg is a danmaku segment's length (as Bilibili's), fetched in
// the 32-second windows Douyin's page asks.
const (
	dyDanmakuSeg    = 6 * time.Minute
	dyDanmakuWindow = 32 * time.Second
)

func (m *dyMode) Danmaku(ctx context.Context, id string, _, seg int) ([]DanmakuItem, error) {
	v, err := m.video(ctx, id)
	if err != nil {
		return nil, dyErr(err)
	}
	from := time.Duration(seg) * dyDanmakuSeg
	length := v.Duration
	if length <= 0 {
		length = from + dyDanmakuSeg
	}
	to := min(from+dyDanmakuSeg, length)
	var windows []time.Duration
	for t := from; t < to; t += dyDanmakuWindow {
		windows = append(windows, t)
	}
	got := make([][]dy.Danmaku, len(windows))
	errs := make([]error, len(windows))
	var wg sync.WaitGroup
	for i, t := range windows {
		wg.Add(1)
		go func() {
			defer wg.Done()
			got[i], errs[i] = m.c.Danmaku(v.ID, length, t, min(t+dyDanmakuWindow, to))
		}()
	}
	wg.Wait()
	var out []DanmakuItem
	failed := 0
	for i := range windows {
		if errs[i] != nil {
			if failed++; failed == len(windows) {
				return nil, dyErr(errs[0])
			}
		}
		for _, d := range got[i] {
			out = append(out, DanmakuItem{TimeSec: d.At.Seconds(), Text: d.Text, Color: "#FFFFFF", Mode: 1, Size: 25})
		}
	}
	return out, nil
}

func (m *dyMode) LiveDanmaku(ctx context.Context, roomID string, connected func(), send func(DanmakuItem)) error {
	v, err := m.c.LiveRoom(ctx, roomID)
	if err != nil {
		if errors.Is(err, dy.ErrLiveEnded) {
			return errNotFound("主播已下播")
		}
		return dyErr(err)
	}
	poll := m.c.LivePoll(*v.Live)
	connected()
	fails := 0
	for ctx.Err() == nil {
		msgs, wait, err := poll(ctx)
		if err != nil {
			if fails++; fails >= 5 {
				return err
			}
			wait = 2 * time.Second
		} else {
			fails = 0
		}
		for _, msg := range msgs {
			if msg.GiftCount == 0 && strings.TrimSpace(msg.Text) != "" {
				send(DanmakuItem{Text: msg.Text, Color: "#FFFFFF", Mode: 1, Size: 25})
			}
		}
		select {
		case <-ctx.Done():
		case <-time.After(max(wait, time.Second)):
		}
	}
	return nil
}

func (m *dyMode) Interact(_ context.Context, in Interaction) (PlayActions, error) {
	if !m.signedIn() {
		return PlayActions{}, ErrNeedLogin("登录抖音后才能点赞、收藏、关注")
	}
	v, _ := m.videos.get(in.ID)
	var err error
	switch in.Action {
	case "like":
		if err = m.c.SetLiked(in.ID, in.On); err == nil {
			v.Liked = in.On
		}
	case "collect":
		if err = m.c.SetSaved(in.ID, v.AwemeType, in.On); err == nil {
			v.Saved = in.On
		}
	case "follow":
		userIDFromCard, _ := strings.CutPrefix(in.ID, "user:")
		sec := firstNonEmptyString(in.AuthorID, v.AuthorID, userIDFromCard)
		uid := v.AuthorUID
		if uid == "" && sec != "" {
			if u, ok := m.users.get(sec); ok {
				uid = u.UID
			}
		}
		if uid == "" && sec != "" {
			if u, perr := m.api().Profile(sec); perr == nil && u.UID != "" {
				m.users.put(u)
				uid = u.UID
			}
		}
		var st int
		if st, err = m.api().SetFollowed(uid, sec, in.On); err == nil {
			v.AuthorID, v.AuthorUID, v.AuthorFollow = sec, uid, st
			if sec != "" {
				m.users.setFollow(sec, st)
			}
		}
	default:
		return PlayActions{}, ErrUnsupported("抖音没有这个操作：" + in.Action)
	}
	if err != nil {
		return PlayActions{}, dyErr(err)
	}
	if v.ID != "" {
		m.videos.put(cardID(v), v)
	}
	return shortActions(v, true), nil
}

// Report tells Douyin the video was watched, which its 观看历史 keeps.
func (m *dyMode) Report(_ context.Context, r ProgressReport) error {
	if !m.signedIn() || strings.HasPrefix(r.ID, "live:") {
		return nil
	}
	v, ok := m.videos.get(r.ID)
	if !ok {
		return nil
	}
	return m.c.Watched(v.ID, v.AuthorUID, v.AwemeType)
}

func (m *dyMode) Auth(context.Context) AuthState {
	m.mu.Lock()
	acc := m.account
	m.mu.Unlock()
	return AuthState{SignedIn: m.signedIn(), Account: acc, CanQR: m.e.bridge != nil && m.e.bridge.Connected(), CanImport: true}
}

func (m *dyMode) QRStart(context.Context) (QRStart, error) {
	if m.e.bridge == nil || !m.e.bridge.Connected() {
		return QRStart{}, ErrUnsupported("抖音扫码需要电视 WebView，请稍后重试，或通过手机助手导入 Cookie")
	}
	const lifetime = 180
	m.mu.Lock()
	defer m.mu.Unlock()
	m.qrSession = randHex(12)
	m.qrExpires = time.Now().Add(lifetime * time.Second)
	return QRStart{SessionID: m.qrSession, ExpiresInSec: lifetime, Hint: "打开抖音 App，点左上角的扫一扫"}, nil
}

func (m *dyMode) QRPoll(ctx context.Context, id string) (QRPoll, error) {
	expired := QRPoll{Status: QRExpired, Message: "二维码已过期，请刷新"}
	m.mu.Lock()
	active := id != "" && id == m.qrSession && time.Now().Before(m.qrExpires)
	m.mu.Unlock()
	if !active {
		return expired, nil
	}
	ctx, cancel := context.WithTimeout(ctx, webEvalTimeout)
	defer cancel()
	// The consumer site can serve a phone-only login form in Android WebView.
	page := "https://creator.douyin.com/?tv_login=" + id
	r, err := bridgeEval(ctx, m.e.bridge, page, dy.LoginStateJS, false)
	if err != nil {
		return QRPoll{Status: QRFailed, Message: "抖音登录页打不开：" + err.Error()}, nil
	}
	var st struct {
		Src                      string
		Scanned, Expired, Verify bool
	}
	if err := json.Unmarshal(r.Value, &st); err != nil {
		return QRPoll{}, err
	}
	if st.Verify {
		return QRPoll{Status: QRFailed, Message: "抖音要求额外验证。请在手机或电脑完成验证后重试，或通过手机助手导入登录态。"}, nil
	}
	if st.Src == "" && slices.ContainsFunc(r.Cookies, func(c webCookie) bool { return c.Name == "sessionid" && c.Value != "" }) {
		confirmed, err := bridgeEval(ctx, m.e.bridge, dy.LoginURL, dy.LoginCheckJS, false)
		if err == nil && string(confirmed.Value) == `"valid"` {
			cs := make([]dy.Cookie, 0, len(confirmed.Cookies))
			for _, c := range confirmed.Cookies {
				cs = append(cs, dy.Cookie{Name: c.Name, Value: c.Value, Domain: c.Domain, Path: c.Path})
			}
			if !dy.LoggedIn(cs) {
				return QRPoll{Status: QRWaiting, Message: "正在同步抖音主站登录态…"}, nil
			}
			m.mu.Lock()
			defer m.mu.Unlock()
			if id != m.qrSession || time.Now().After(m.qrExpires) {
				return expired, nil
			}
			if err := m.c.SaveCookies(cs); err != nil {
				return QRPoll{Status: QRFailed, Message: "无法保存抖音登录态：" + err.Error()}, nil
			}
			m.qrSession, m.account = "", ""
			return QRPoll{Status: QRConfirmed, Message: "抖音登录成功"}, nil
		}
	}
	if st.Scanned {
		return QRPoll{Status: QRScanned, Message: "已扫码，请在手机上确认登录"}, nil
	}
	if st.Expired {
		return QRPoll{Status: QRWaiting, Message: "二维码已过期，正在刷新"}, nil
	}
	if st.Src == "" {
		return QRPoll{Status: QRWaiting, Message: "正在获取抖音二维码…"}, nil
	}
	return QRPoll{Status: QRWaiting, QRURL: st.Src}, nil
}

// ImportAuth takes cookies.json as the desktop keeps it (a JSON array of
// cookies), or what a browser exports.
func (m *dyMode) ImportAuth(_ context.Context, raw []byte) (AuthState, error) {
	var cs []dy.Cookie
	if json.Unmarshal(raw, &cs) != nil || len(cs) == 0 {
		var err error
		if cs, err = tiktok.ParseImportedCookies(string(raw)); err != nil {
			return AuthState{}, errBadRequest("Cookie 格式不对：" + err.Error())
		}
	}
	if !dy.LoggedIn(cs) {
		return AuthState{}, errBadRequest("这份 Cookie 里没有 sessionid，不是登录后的抖音 Cookie")
	}
	if ok, err := m.c.CheckLogin(cs); err == nil && !ok {
		return AuthState{}, ErrNeedLogin("这份抖音 Cookie 已失效，请重新登录后再导出")
	}
	if err := m.c.SaveCookies(cs); err != nil {
		return AuthState{}, err
	}
	acc := ""
	if u, err := m.c.Self(); err == nil {
		acc = u.Name
	}
	m.mu.Lock()
	m.account = acc
	m.mu.Unlock()
	return AuthState{SignedIn: true, Account: acc, CanImport: true}, nil
}

func (m *dyMode) Logout(context.Context) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.account, m.qrSession = "", ""
	return m.c.Logout()
}

func (m *dyMode) Recent(context.Context) ([]hub.Item, error) {
	if !m.signedIn() {
		return nil, nil
	}
	vs, err := m.c.History()()
	if err != nil {
		return nil, err
	}
	return shortHubItems(ModeDouyin, vs), nil
}

func (m *dyMode) Trim() {
	m.pages.clear()
	m.notes.clear()
	m.videos.clear()
	m.users.clear()
}

func (m *dyMode) Close() {
	m.pages.pending.Wait()
	m.notes.pending.Wait()
}

// --- what Douyin and TikTok share: dy.Video lists and their play ---

// cursorPages keeps the pagers of the lists the TV pages through: a page's
// nextCursor names the pager that gives the next, as dy's lists page by
// state, not by a cursor the API could pass back.
type cursorPages[T any] struct {
	pending sync.WaitGroup // a canceled request's pager can still save refreshed cookies
	mu      sync.Mutex
	m       map[string]*pagerSlot[T]
	order   []string
}

type pagerSlot[T any] struct {
	mu   sync.Mutex
	next dy.Pager[T]
}

const keepPagers = 48

func newCursorPages[T any]() *cursorPages[T] { return &cursorPages[T]{m: map[string]*pagerSlot[T]{}} }

// page is the next page of key's list: from cursor's pager, or with ""
// from a pager start makes. next is "" after the last page.
func (p *cursorPages[T]) page(ctx context.Context, key, cursor string, start func() dy.Pager[T]) (items []T, next string, err error) {
	var slot *pagerSlot[T]
	if cursor == "" {
		slot = &pagerSlot[T]{next: start()}
	} else {
		p.mu.Lock()
		slot = p.m[cursor]
		delete(p.m, cursor)
		p.mu.Unlock()
		if slot == nil {
			return nil, "", &Error{Status: http.StatusGone, Code: "cursor_expired", Message: "列表已过期，请刷新", Action: ActionRetry}
		}
	}
	type answer struct {
		items []T
		err   error
	}
	got := make(chan answer, 1)
	p.pending.Go(func() { // dy's calls take no context
		slot.mu.Lock()
		defer slot.mu.Unlock()
		items, err := slot.next()
		got <- answer{items, err}
	})
	// A pager stays where it was when a fetch fails, so its cursor goes back for the
	// next try: dropping it answered every retry 列表已过期 and the list never grew (#267).
	keep := func() {
		if cursor != "" {
			p.mu.Lock()
			p.m[cursor] = slot
			p.mu.Unlock()
		}
	}
	var a answer
	select {
	case a = <-got:
	case <-ctx.Done():
		keep()
		return nil, "", ctx.Err()
	}
	if a.err != nil {
		keep()
		return nil, "", a.err
	}
	if len(a.items) == 0 {
		return a.items, "", nil
	}
	next = key + "#" + randHex(6)
	p.mu.Lock()
	p.m[next] = slot
	p.order = append(p.order, next)
	for len(p.order) > keepPagers {
		delete(p.m, p.order[0])
		p.order = p.order[1:]
	}
	p.mu.Unlock()
	return a.items, next, nil
}

func (p *cursorPages[T]) clear() {
	p.mu.Lock()
	clear(p.m)
	p.order = nil
	p.mu.Unlock()
}

// videoCache keeps the videos lists brought, by card id, so playing one
// needs no second read.
type videoCache struct {
	mu sync.Mutex
	m  map[string]dy.Video
}

const keepVideos = 400

func newVideoCache() *videoCache { return &videoCache{m: map[string]dy.Video{}} }

func (c *videoCache) get(id string) (dy.Video, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	v, ok := c.m[id]
	return v, ok
}

func (c *videoCache) put(id string, v dy.Video) {
	c.mu.Lock()
	if len(c.m) >= keepVideos {
		clear(c.m)
	}
	c.m[id] = v
	c.mu.Unlock()
}

func (c *videoCache) clear() {
	c.mu.Lock()
	clear(c.m)
	c.mu.Unlock()
}

type userCache struct {
	mu sync.Mutex
	m  map[string]dy.User
}

const keepUsers = 200

func newUserCache() *userCache { return &userCache{m: map[string]dy.User{}} }

func (c *userCache) get(secUID string) (dy.User, bool) {
	if c == nil || secUID == "" {
		return dy.User{}, false
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	u, ok := c.m[secUID]
	return u, ok
}

func (c *userCache) put(u dy.User) {
	if c == nil || u.ID == "" {
		return
	}
	c.mu.Lock()
	if len(c.m) >= keepUsers {
		clear(c.m)
	}
	c.m[u.ID] = u
	c.mu.Unlock()
}

func (c *userCache) setFollow(secUID string, status int) {
	if c == nil || secUID == "" {
		return
	}
	c.mu.Lock()
	if u, ok := c.m[secUID]; ok {
		u.FollowStatus = status
		c.m[secUID] = u
	}
	c.mu.Unlock()
}

func (c *userCache) clear() {
	if c == nil {
		return
	}
	c.mu.Lock()
	clear(c.m)
	c.mu.Unlock()
}

func dyUserCards(e *env, videos *videoCache, users *userCache, us []dy.User, signedIn bool) []MediaCard {
	out := make([]MediaCard, 0, len(us))
	seen := map[string]bool{}
	for _, u := range us {
		if u.ID == "" || seen[u.ID] {
			continue
		}
		seen[u.ID] = true
		out = append(out, dyUserCard(e, videos, users, u, signedIn))
	}
	return out
}

func dyUserCard(e *env, videos *videoCache, users *userCache, u dy.User, signedIn bool) MediaCard {
	users.put(u)
	extra := map[string]any{
		"kind":      "user",
		"uid":       u.UID,
		"handle":    u.Handle,
		"place":     u.Place,
		"signature": u.Signature,
		"followers": u.Followers,
		"following": u.Following,
		"liked":     u.Liked,
		"works":     u.Works,
		"followed":  u.FollowStatus > 0,
		"canFollow": signedIn && (u.UID != "" || u.ID != ""),
	}
	badge := ""
	if u.Live != nil {
		if rid := cardID(*u.Live); rid != "" && rid != "live:" {
			if videos != nil {
				videos.put(rid, *u.Live)
			}
			badge = "直播中"
			extra["liveId"] = rid
		}
	}
	return MediaCard{
		Source:      ModeDouyin,
		ID:          "user:" + u.ID,
		Title:       u.Name,
		Subtitle:    dyUserSummary(u),
		Author:      u.Name,
		AuthorID:    u.ID,
		Cover:       e.ImageURL(ModeDouyin, u.Avatar),
		CoverFormat: "auto",
		Aspect:      Aspect3x4,
		Badge:       badge,
		Extra:       extra,
	}
}

func dyUserSummary(u dy.User) string {
	var parts []string
	if u.Followers > 0 {
		parts = append(parts, formatCNCount(u.Followers)+"粉丝")
	}
	if u.Works > 0 {
		parts = append(parts, fmt.Sprintf("%d作品", u.Works))
	}
	if len(parts) > 0 {
		return strings.Join(parts, " · ")
	}
	if u.Handle != "" {
		return "抖音号 " + u.Handle
	}
	return strings.TrimSpace(u.Signature)
}

func formatCNCount(n int) string {
	switch {
	case n >= 100_000_000:
		return fmt.Sprintf("%.1f亿", float64(n)/100_000_000)
	case n >= 10_000:
		return fmt.Sprintf("%.1f万", float64(n)/10_000)
	default:
		return fmt.Sprintf("%d", n)
	}
}

// cardID is v's id on the TV: a live room's by the address it reopens at
// (Douyin's web_rid, TikTok's room id), so the hub's history can replay it.
func cardID(v dy.Video) string {
	if v.Live != nil {
		return "live:" + firstNonEmptyString(v.Live.WebRID, v.Live.RoomID)
	}
	return v.ID
}

func firstNonEmptyString(ss ...string) string {
	for _, s := range ss {
		if s != "" {
			return s
		}
	}
	return ""
}

// shortCards turns a list into cards, keeping each video for its play; a
// 图文 post, which the TV cannot play, is left out.
func shortCards(e *env, mode Mode, cache *videoCache, vs []dy.Video, skipLive bool) []MediaCard {
	out := make([]MediaCard, 0, len(vs))
	for _, v := range vs {
		if v.IsAlbum() || (skipLive && v.Live != nil) || cardID(v) == "" || cardID(v) == "live:" {
			continue
		}
		cache.put(cardID(v), v)
		out = append(out, shortCard(e, mode, v))
	}
	return out
}

func shortCard(e *env, mode Mode, v dy.Video) MediaCard {
	extra := map[string]any{"likes": v.Likes, "comments": v.Comments}
	if v.Avatar != "" {
		extra["authorAvatar"] = e.ImageURL(mode, v.Avatar)
	}
	c := MediaCard{
		Source: mode, ID: cardID(v), Title: v.Desc, Author: v.Author, AuthorID: v.AuthorID,
		Cover: e.ImageURL(mode, firstNonEmptyString(v.Cover, v.Poster)), CoverFormat: "auto",
		Aspect: Aspect9x16, IsVertical: v.W == 0 || v.H >= v.W, DurationSec: int(v.Duration.Seconds()),
		Extra: extra,
	}
	if !c.IsVertical {
		c.Aspect = Aspect16x9
	}
	if v.Live != nil {
		c.IsLive, c.Badge, c.Subtitle = true, "直播", joinNonEmpty(" ", v.Live.Viewers, "在看")
		if v.Live.Viewers == "" {
			c.Subtitle = ""
		}
	} else if v.Duration > 0 {
		c.Badge = fmt.Sprintf("%d:%02d", int(v.Duration.Minutes()), int(v.Duration.Seconds())%60)
	}
	return c
}

func shortActions(v dy.Video, signed bool) PlayActions {
	live := v.Live != nil
	return PlayActions{
		CanLike: signed && !live, Liked: v.Liked, CanCollect: signed && !live, Collected: v.Saved,
		CanFollow: signed && (v.AuthorID != "" || v.AuthorUID != ""), Followed: v.AuthorFollow > 0,
		LikeCount: int64(v.Likes), CommentCount: int64(v.Comments),
	}
}

func shortDetail(e *env, mode Mode, v dy.Video, signed bool) Detail {
	act := shortActions(v, signed)
	return Detail{
		Card: shortCard(e, mode, v), Description: v.Desc,
		Routes: []Route{{ID: "route-0", Name: modeMeta[mode].Label, Episodes: []Episode{{
			ID: cardID(v), Title: v.Desc, DurationSec: int(v.Duration.Seconds()), Extra: map[string]any{},
		}}}},
		CanCollect: act.CanCollect, Collected: act.Collected, CanFollow: act.CanFollow, Followed: act.Followed,
	}
}

func shortComments(e *env, mode Mode, cs []dy.Comment, next string) CommentPage {
	out := CommentPage{Items: make([]Comment, 0, len(cs)), NextCursor: next, HasMore: next != ""}
	for _, c := range cs {
		when := ""
		if !c.Time.IsZero() {
			when = c.Time.Format("01-02")
		}
		out.Items = append(out.Items, Comment{
			ID: c.ID, Author: c.Author, Avatar: e.ImageURL(mode, c.Avatar), Text: c.Text,
			TimeText: joinNonEmpty(" · ", when, c.Place), LikeCount: int64(c.Likes), ReplyCount: int64(c.Replies),
		})
	}
	return out
}

func shortSession(e *env, mode Mode, v dy.Video, signed bool) PlaySession {
	s := PlaySession{
		ID: cardID(v), Title: v.Desc, Author: v.Author, AuthorID: v.AuthorID, AuthorAvatar: e.ImageURL(mode, v.Avatar),
		Cover: e.ImageURL(mode, firstNonEmptyString(v.Poster, v.Cover)),
		IsLive: v.Live != nil, IsVertical: v.W == 0 || v.H >= v.W, DurationSec: int(v.Duration.Seconds()),
		Actions: shortActions(v, signed), Qualities: []Quality{}, Routes: []RouteRef{}, Episodes: []Episode{},
		Subtitles: []Subtitle{},
	}
	if v.W > 0 && v.H > 0 {
		s.AspectRatio = float64(v.W) / float64(v.H)
	}
	return s
}

// streamType names what the loopback URL serves.
func streamType(u string) string {
	switch {
	case strings.Contains(u, ".m3u8"):
		return "hls"
	case strings.Contains(u, ".mpd"):
		return "dash"
	}
	return "progressive"
}

// smartQuality is the ID of Douyin's own pick, which has no name. A request
// names it to play that pick over Settings.PreferredQuality.
const smartQuality = "智能"

// qualityRank orders the definitions internal/dy and internal/tiktok name a
// video's qualities in; the names are also Settings.PreferredQuality's values.
var qualityRank = map[string]int{"4K": 5, "2K": 4, "1080P": 3, "720P": 2, "540P": 1}

// vodQuality is the definition v plays in for want: the one named, else the
// finest below it (1080P for 4K where v has none), else ok is false and v
// plays in Douyin's pick. The desktop picks the same way (internal/app
// videoQuality).
func vodQuality(v dy.Video, want string) (q dy.Quality, ok bool) {
	for _, c := range v.Qualities {
		if c.Name == want && c.URL != "" {
			return c, true
		}
	}
	limit := qualityRank[want]
	for _, c := range v.Qualities {
		if r := qualityRank[c.Name]; c.URL != "" && r > 0 && r <= limit && r > qualityRank[q.Name] {
			q, ok = c, true
		}
	}
	return q, ok
}

// playVOD exposes v's file in the definition quality names, or preferred
// (Settings.PreferredQuality) when the request names none; Douyin's 智能
// pick otherwise. A live room never comes here: it keeps its own qualities.
func playVOD(ctx context.Context, scope *PlayScope, s *PlaySession, v dy.Video, quality, preferred string, opts media.StreamOptions) error {
	if quality == "" {
		quality = preferred
	}
	pick, ok := vodQuality(v, quality)
	u := v.PlayURL
	if ok {
		u = pick.URL
	}
	s.Qualities = append(s.Qualities, Quality{ID: smartQuality, Label: smartQuality, Active: !ok})
	for _, q := range v.Qualities {
		s.Qualities = append(s.Qualities, Quality{ID: q.Name, Label: q.Name, Active: ok && q.Name == pick.Name})
	}
	if u == "" {
		return ErrUnsupported("这个作品没有可播放的视频")
	}
	opts.Loudness = v.Loudness
	lu, err := scope.Stream(ctx, u, opts, true)
	if err != nil {
		return err
	}
	s.StreamURL, s.StreamType = lu, streamType(lu)
	return nil
}

// playLive exposes the room's HLS: the stream quality names, else the
// H.264 one the room advertises, else any; then its FLV, which the proxy
// serves as HLS (a TikTok room may have only FLV); each tried until one
// answers.
func playLive(ctx context.Context, scope *PlayScope, s *PlaySession, v dy.Video, quality string, opts media.StreamOptions) error {
	l := v.Live
	var cands []string
	seen := map[string]bool{}
	add := func(us ...string) {
		for _, u := range us {
			if u != "" && !seen[u] {
				seen[u] = true
				cands = append(cands, u)
			}
		}
	}
	for _, st := range l.Streams {
		if quality != "" && st.Name == quality {
			add(st.URL, st.BackupURL)
			if st.URL == "" {
				add(st.FLV, st.BackupFLV)
			}
		}
	}
	add(l.H264HLS)
	for _, st := range l.Streams {
		if st.H264 {
			add(st.URL, st.BackupURL)
		}
	}
	add(l.HLS)
	for _, st := range l.Streams {
		add(st.URL, st.BackupURL)
	}
	for _, st := range l.Streams {
		add(st.FLV, st.BackupFLV)
	}
	if len(cands) == 0 {
		return ErrUnsupported("这个直播间没有可播放的流")
	}
	var err error
	for _, u := range cands[:min(len(cands), 4)] {
		var lu string
		if lu, err = scope.Stream(ctx, u, opts, false); err == nil {
			s.StreamURL, s.StreamType = lu, streamType(lu)
			for _, st := range l.Streams {
				s.Qualities = append(s.Qualities, Quality{ID: st.Name, Label: st.Name, Active: u == st.URL || u == st.BackupURL || u == st.FLV || u == st.BackupFLV})
			}
			return nil
		}
	}
	return err
}

func shortHubItems(mode Mode, vs []dy.Video) []hub.Item {
	out := make([]hub.Item, 0, len(vs))
	for _, v := range vs {
		if v.ID == "" || v.IsAlbum() {
			continue
		}
		it := hub.Item{
			Source: hubSource(mode), ID: cardID(v), Title: v.Desc, Author: v.Author, UID: v.AuthorID,
			Cover: v.Cover, Live: v.Live != nil, Duration: v.Duration,
		}
		if v.W > 0 && v.H > 0 {
			vert := v.H >= v.W
			it.Vertical = &vert
		}
		out = append(out, it)
	}
	return out
}
