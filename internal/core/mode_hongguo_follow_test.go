package core

import (
	"context"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"douyin/internal/hg"
)

type followAccount struct {
	*fakeHGSyncAccount
	added, removed []string
	afterRemove    func(context.Context)
}

func TestHongguoCanceledHistoryDoesNotSetTTL(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	acct := &followAccount{fakeHGSyncAccount: &fakeHGSyncAccount{
		historyFn: func() ([]hg.CloudProgress, error) {
			cancel()
			return []hg.CloudProgress{{Series: hg.Series{ID: "partial"}, EpisodeIndex: 1}}, nil
		},
	}}
	h := newHGFollowMode(t, acct)
	if err := h.syncCloudHistory(ctx, true); err != context.Canceled {
		t.Fatalf("取消同步返回 %v", err)
	}
	if _, ok := h.hist.Get("partial"); ok || !h.cloudSyncedAt.IsZero() {
		t.Fatal("已取消的历史同步写入了进度或刷新时间")
	}
}

func (a *followAccount) SetCloudFavorite(ctx context.Context, id string, on bool) ([]hg.CloudFavorite, error) {
	favs, err := a.fakeHGSyncAccount.SetCloudFavorite(ctx, id, on)
	if on {
		a.added = append(a.added, id)
	} else {
		a.removed = append(a.removed, id)
		if a.afterRemove != nil {
			a.afterRemove(ctx)
		}
	}
	return favs, err
}

func trackIDs(t *testing.T, c *Core) (ids []string, resumes []string) {
	t.Helper()
	var page FeedPage
	if code := call(t, c, "GET", "/api/v1/modes/hongguo/feed?channel=track", nil, &page); code != http.StatusOK {
		t.Fatalf("track HTTP %d", code)
	}
	for _, it := range page.Items {
		ids = append(ids, it.ID)
		if strings.HasPrefix(it.Subtitle, "续看") {
			resumes = append(resumes, it.ID)
		}
	}
	return ids, resumes
}

// A season watched after the one followed resumes from 我的追剧 beside it,
// never standing in for it (#937, #1078).
func TestHongguoFollowCloudSeason(t *testing.T) {
	first := hg.Series{ID: "7300001", AlbumID: "a", Title: "长夜"}
	second := hg.Series{ID: "7300002", AlbumID: "a", Title: "黎明", EpisodeCount: 5}
	svc := &fakeHGMultiSeasonService{
		cdn:        fakeCDN(t).URL,
		seriesByID: map[string]hg.Series{first.ID: first, second.ID: second},
		episodesByID: map[string][]hg.Episode{second.ID: {
			{Index: 1}, {Index: 2}, {Index: 3}, {Index: 4}, {Index: 5, ID: "five", Duration: time.Minute},
		}},
	}
	acct := &followAccount{fakeHGSyncAccount: &fakeHGSyncAccount{
		cloudFavs:    []hg.CloudFavorite{{Series: first}},
		cloudHistory: []hg.CloudProgress{{Series: second, EpisodeID: "five", EpisodeIndex: 5, Position: 17 * time.Second, UpdatedAt: time.Now()}},
	}}
	acct.signedIn.Store(true)
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	swap(t, &newHGAccount, func(hg.Service, string) hgAccount { return acct })
	c := startCore(t, Config{})
	var page FeedPage
	if code := call(t, c, "GET", "/api/v1/modes/hongguo/feed?channel=track", nil, &page); code != http.StatusOK {
		t.Fatal(code)
	}
	if len(page.Items) != 2 || page.Items[0].ID != second.ID || page.Items[0].Episode != 5 || page.Items[0].ProgressSec != 17 ||
		page.Items[0].Subtitle != "续看 · 看到第5集" || page.Items[1].ID != first.ID {
		t.Fatalf("favorites = %+v", page.Items)
	}
	adapter, err := c.mode(ModeHongguo)
	if err != nil {
		t.Fatal(err)
	}
	h := adapter.(*hongguoMode)
	if h.isFavorited(second.ID) || !h.isFavorited(first.ID) {
		t.Fatalf("collected: second %v, first %v; want only first", h.isFavorited(second.ID), h.isFavorited(first.ID))
	}
	card := page.Items[0]
	sess, _ := playAndFetch(t, c, PlayRequest{Source: ModeHongguo, ID: card.ID, EpisodeIndex: card.Episode - 1})
	if sess.ResumePositionSec != 17 || sess.Actions.Collected {
		t.Fatalf("resume = %d collected = %v", sess.ResumePositionSec, sess.Actions.Collected)
	}
	if _, err := h.hist.ToggleFavorite(second); err != nil {
		t.Fatal(err)
	}
	cards, _, err := h.trackFavorites(t.Context(), true, "")
	if err != nil || len(cards) != 2 || !slices.ContainsFunc(cards, func(c MediaCard) bool { return c.ID == second.ID && c.Episode == 5 }) {
		t.Fatalf("both followed = %+v, %v", cards, err)
	}
	actions, err := h.Interact(t.Context(), Interaction{Action: "collect", ID: second.ID, On: false})
	if !slices.Equal(acct.removed, []string{second.ID}) {
		t.Fatalf("account removals = %v", acct.removed)
	}
	if err != nil || actions.Collected || !h.isFavorited(first.ID) || len(h.hist.Favorites()) != 0 || len(h.hist.Recent()) != 1 {
		t.Fatalf("unfollow = %+v, %v", actions, err)
	}
}

func newHGFollowMode(t *testing.T, acct *followAccount) *hongguoMode {
	t.Helper()
	acct.signedIn.Store(true)
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return &fakeHGMultiSeasonService{}, nil })
	swap(t, &newHGAccount, func(hg.Service, string) hgAccount { return acct })
	c := startCore(t, Config{})
	a, err := c.mode(ModeHongguo)
	if err != nil {
		t.Fatal(err)
	}
	return a.(*hongguoMode)
}

func waitHGFollow[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case result := <-ch:
		return result
	case <-time.After(2 * time.Second):
		t.Fatal("等待红果追剧操作超时")
		var zero T
		return zero
	}
}

func TestHongguoFollowSwitchDuringHistory(t *testing.T) {
	entered, release := make(chan struct{}), make(chan struct{})
	acct := &followAccount{fakeHGSyncAccount: &fakeHGSyncAccount{
		cloudFavs: []hg.CloudFavorite{{Series: hg.Series{ID: "old", AlbumID: "a"}}},
		historyFn: func() ([]hg.CloudProgress, error) {
			close(entered)
			<-release
			return []hg.CloudProgress{{Series: hg.Series{ID: "old-next", AlbumID: "a"}, EpisodeIndex: 3}}, nil
		},
	}}
	h := newHGFollowMode(t, acct)
	if _, err := h.hist.ToggleFavorite(hg.Series{ID: "device"}); err != nil {
		t.Fatal(err)
	}

	// 旧书架已经加载，等待续播历史时换号。新账号不应等待旧请求结束。
	done := make(chan []MediaCard, 1)
	go func() {
		cards, _, err := h.trackFavorites(t.Context(), true, "")
		if err != nil {
			t.Error(err)
		}
		done <- cards
	}()
	waitHGFollow(t, entered)
	err := func() error {
		defer close(release)
		if err := h.Logout(t.Context()); err != nil {
			return err
		}
		acct.mu.Lock()
		acct.historyFn = nil
		acct.cloudFavs = []hg.CloudFavorite{{Series: hg.Series{ID: "new", AlbumID: "b"}}}
		acct.cloudHistory = []hg.CloudProgress{{Series: hg.Series{ID: "new-next", AlbumID: "b"}, EpisodeIndex: 2}}
		acct.mu.Unlock()
		acct.signedIn.Store(true)
		ctx, cancel := context.WithTimeout(t.Context(), time.Second)
		defer cancel()
		cards, _, err := h.trackFavorites(ctx, true, "")
		if len(cards) != 3 || cards[0].ID != "new-next" || cards[0].Episode != 2 || cards[1].ID != "new" {
			t.Errorf("新账号续播卡片异常 %+v", cards)
		}
		return err
	}()
	if err != nil {
		t.Fatal(err)
	}
	if cards := waitHGFollow(t, done); len(cards) != 1 || cards[0].ID != "device" {
		t.Fatalf("旧请求未退回本地收藏 %+v", cards)
	}
	if _, ok := h.hist.Get("old-next"); ok || h.isFavorited("old") || h.isFavorited("new-next") || !h.isFavorited("new") {
		t.Fatal("旧请求污染新账号的历史或收藏")
	}
}

func TestHongguoUnfollowSameTitleDifferentAlbums(t *testing.T) {
	first := hg.Series{ID: "first", AlbumID: "a", Title: "长夜"}
	other := hg.Series{ID: "other", AlbumID: "b", Title: "长夜"}
	next := hg.Series{ID: "next", Title: "长夜第二季"}
	acct := &followAccount{fakeHGSyncAccount: &fakeHGSyncAccount{
		cloudFavs:    []hg.CloudFavorite{{Series: first}, {Series: other}},
		cloudHistory: []hg.CloudProgress{{Series: next, EpisodeIndex: 8}},
	}}
	h := newHGFollowMode(t, acct)
	cards, _, err := h.trackFavorites(t.Context(), true, "")
	if err != nil || len(cards) != 2 || cards[0].ID != first.ID || cards[1].ID != other.ID || h.isFavorited(next.ID) {
		t.Fatalf("同名剧被错误合并 %+v，%v", cards, err)
	}
	// 有明确的分季关系时，续播卡不替代原季，操作也只影响所选季。
	h.seasons.put(first.ID, []hg.Season{{SeriesID: next.ID}})
	cards, _, err = h.trackFavorites(t.Context(), true, "")
	if err != nil || len(cards) != 3 || cards[0].ID != next.ID || h.isFavorited(next.ID) {
		t.Fatalf("续播卡关联到错误收藏 %+v，%v", cards, err)
	}
	_, err = h.Interact(t.Context(), Interaction{Action: "collect", ID: first.ID, On: false})
	if err != nil || !slices.Equal(acct.removed, []string{first.ID}) || !h.isFavorited(other.ID) {
		t.Fatalf("取消追剧误伤同名剧 %v，%v", acct.removed, err)
	}
}

func TestHongguoUnfollowStopsOnAccountChange(t *testing.T) {
	first := hg.Series{ID: "first", AlbumID: "a"}
	second := hg.Series{ID: "second", AlbumID: "a"}
	third := hg.Series{ID: "third", AlbumID: "a"}
	acct := &followAccount{fakeHGSyncAccount: &fakeHGSyncAccount{
		cloudFavs:    []hg.CloudFavorite{{Series: first}, {Series: second}},
		cloudHistory: []hg.CloudProgress{{Series: third, EpisodeIndex: 4, Position: 17 * time.Second}},
	}}
	h := newHGFollowMode(t, acct)
	cards, _, err := h.trackFavorites(t.Context(), true, "")
	if err != nil || len(cards) != 3 || cards[0].ID != third.ID {
		t.Fatalf("多季合并失败 %+v，%v", cards, err)
	}
	// 第一季的写入返回前完成换号，新账号也收藏了原来的两季。
	acct.afterRemove = func(ctx context.Context) {
		if err := h.Logout(t.Context()); err != nil {
			t.Error(err)
		}
		acct.mu.Lock()
		acct.cloudFavs = []hg.CloudFavorite{{Series: first}, {Series: second}}
		acct.mu.Unlock()
		acct.signedIn.Store(true)
		if err := h.syncCloudFavorites(t.Context()); err != nil {
			t.Error(err)
		}
		if ctx.Err() == nil {
			t.Error("退出后旧账号的收藏写入仍未取消")
		}
	}
	done := make(chan error, 1)
	go func() {
		_, err := h.Interact(t.Context(), Interaction{Action: "collect", ID: first.ID, On: false})
		done <- err
	}()
	if err := waitHGFollow(t, done); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(acct.removed, []string{first.ID}) || !h.isFavorited(first.ID) || !h.isFavorited(second.ID) {
		t.Fatalf("取消追剧越过账号边界，原季操作为 %v", acct.removed)
	}
}

func TestHongguoFollowRefreshDuringUnfollow(t *testing.T) {
	for _, stage := range []string{"书架", "历史"} {
		t.Run(stage, func(t *testing.T) {
			first := hg.Series{ID: "first", AlbumID: "a"}
			second := hg.Series{ID: "second", AlbumID: "a"}
			acct := &followAccount{fakeHGSyncAccount: &fakeHGSyncAccount{
				cloudFavs: []hg.CloudFavorite{{Series: first}},
			}}
			h := newHGFollowMode(t, acct)
			if err := h.syncCloudFavorites(t.Context()); err != nil {
				t.Fatal(err)
			}
			if err := h.hist.RecordProgress(second, hg.Episode{ID: "e1", Index: 1}, 17*time.Second); err != nil {
				t.Fatal(err)
			}
			// 模拟在旧快照返回前取消追剧，阻塞点分别位于书架请求和后续历史同步。
			entered, release := make(chan struct{}), make(chan struct{})
			if stage == "书架" {
				acct.favsFn = func() ([]hg.CloudFavorite, error) {
					close(entered)
					<-release
					return []hg.CloudFavorite{{Series: first}}, nil
				}
			} else {
				acct.historyFn = func() ([]hg.CloudProgress, error) {
					close(entered)
					<-release
					return nil, nil
				}
			}
			done := make(chan []MediaCard, 1)
			go func() {
				cards, _, err := h.trackFavorites(t.Context(), true, "")
				if err != nil {
					t.Error(err)
				}
				done <- cards
			}()
			waitHGFollow(t, entered)
			_, err := h.Interact(t.Context(), Interaction{Action: "collect", ID: first.ID, On: false})
			close(release)
			if err != nil {
				t.Fatal(err)
			}
			if cards := waitHGFollow(t, done); len(cards) != 0 || h.isFavorited(first.ID) {
				t.Fatalf("迟到的同步恢复了已取消的追剧 %+v", cards)
			}
		})
	}
}

func TestHongguoEachSeasonFollowedByItsOwnID(t *testing.T) {
	now := time.Now()
	seasons := make([]hg.Series, 8)
	svc := &fakeHGMultiSeasonService{cdn: fakeCDN(t).URL, seriesByID: map[string]hg.Series{}, episodesByID: map[string][]hg.Episode{}}
	acct := &followAccount{fakeHGSyncAccount: &fakeHGSyncAccount{}}
	for i := range seasons {
		s := hg.Series{ID: strconv.Itoa(7400001 + i), AlbumID: "album", Title: "长夜 第" + strconv.Itoa(i+1) + "季", EpisodeCount: 3}
		seasons[i] = s
		svc.seriesByID[s.ID] = s
		svc.episodesByID[s.ID] = []hg.Episode{{Index: 1, ID: s.ID + "-1"}, {Index: 2, ID: s.ID + "-2"}, {Index: 3, ID: s.ID + "-3"}}
		if i < 7 {
			acct.cloudFavs = append(acct.cloudFavs, hg.CloudFavorite{Series: s})
		}
		acct.cloudHistory = append(acct.cloudHistory, hg.CloudProgress{
			Series: s, EpisodeID: s.ID + "-2", EpisodeIndex: 2, Position: 9 * time.Second, UpdatedAt: now.Add(time.Duration(i-8) * time.Hour),
		})
	}
	acct.signedIn.Store(true)
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	swap(t, &newHGAccount, func(hg.Service, string) hgAccount { return acct })
	c := startCore(t, Config{})
	adapter, err := c.mode(ModeHongguo)
	if err != nil {
		t.Fatal(err)
	}
	h := adapter.(*hongguoMode)
	eighth := seasons[7].ID
	followed := func() (ids []string) {
		for _, s := range seasons {
			if h.isFavorited(s.ID) {
				ids = append(ids, s.ID)
			}
		}
		return ids
	}
	idsOf := func(ss []hg.Series) (ids []string) {
		for _, s := range ss {
			ids = append(ids, s.ID)
		}
		return ids
	}
	sorted := func(ids []string) []string { return slices.Sorted(slices.Values(ids)) }

	ids, resumes := trackIDs(t, c)
	if len(ids) != 8 || ids[0] != eighth || !slices.Equal(resumes, []string{eighth}) || !slices.Equal(sorted(ids[1:]), idsOf(seasons[:7])) {
		t.Fatalf("我的追剧 = %v (续看 %v), want season 8 to resume ahead of seasons 1-7", ids, resumes)
	}
	if got := followed(); !slices.Equal(got, idsOf(seasons[:7])) {
		t.Fatalf("followed = %v, want seasons 1-7", got)
	}
	var d Detail
	if code := call(t, c, "GET", "/api/v1/modes/hongguo/detail?id="+eighth, nil, &d); code != http.StatusOK || d.Collected {
		t.Fatalf("season 8 detail HTTP %d collected %v, want not followed", code, d.Collected)
	}
	sess, _ := playAndFetch(t, c, PlayRequest{Source: ModeHongguo, ID: eighth, EpisodeIndex: 1})
	if sess.Actions.Collected {
		t.Fatal("season 8 plays as followed")
	}

	actions, err := h.Interact(t.Context(), Interaction{Action: "collect", ID: eighth, On: true})
	if err != nil || !actions.Collected || len(acct.removed) != 0 || !slices.Equal(acct.added, []string{eighth}) {
		t.Fatalf("follow season 8 = %+v, %v; added %v removed %v", actions, err, acct.added, acct.removed)
	}
	if got := followed(); !slices.Equal(got, idsOf(seasons)) {
		t.Fatalf("followed after season 8 = %v, want all 8", got)
	}
	ids, resumes = trackIDs(t, c)
	if !slices.Equal(sorted(ids), idsOf(seasons)) || len(resumes) != 0 {
		t.Fatalf("我的追剧 after season 8 = %v (续看 %v), want all 8 seasons", ids, resumes)
	}

	third := seasons[2].ID
	actions, err = h.Interact(t.Context(), Interaction{Action: "collect", ID: third, On: false})
	if err != nil || actions.Collected || !slices.Equal(acct.removed, []string{third}) {
		t.Fatalf("unfollow season 3 = %+v, %v; removed %v", actions, err, acct.removed)
	}
	rest := slices.DeleteFunc(idsOf(seasons), func(id string) bool { return id == third })
	if got := followed(); !slices.Equal(got, rest) {
		t.Fatalf("followed after unfollowing season 3 = %v, want %v", got, rest)
	}
	if ids, _ = trackIDs(t, c); !slices.Equal(sorted(ids), rest) {
		t.Fatalf("我的追剧 after unfollowing season 3 = %v, want %v", ids, rest)
	}
}
