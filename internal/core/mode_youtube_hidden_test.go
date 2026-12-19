package core

import (
	"context"
	"net/http"
	"net/url"
	"slices"
	"testing"

	"douyin/internal/yt"
)

// fakeYTHiding keeps what was hidden and the feedback sent, as *yt.Client
// does, with a home and a watch history whose cards carry tokens.
type fakeYTHiding struct {
	*fakeYTAccounts
	notInterested []yt.Video
	blocked       []string
	removedTokens []string
}

func (f *fakeYTHiding) Home(context.Context, string) (yt.FeedPage, error) {
	return yt.FeedPage{Items: []yt.Video{{ID: "homehome001", FeedbackToken: "tok-ni"}}}, nil
}

func (f *fakeYTHiding) LibraryFeed(_ context.Context, bid, _ string) (yt.FeedPage, error) {
	if bid != yt.BrowseHistory {
		return yt.FeedPage{}, nil
	}
	return yt.FeedPage{Items: []yt.Video{{ID: "seenseen001", FeedbackToken: "tok-h1"}, {ID: "seenseen002", FeedbackToken: "tok-h2"}}}, nil
}

func (f *fakeYTHiding) NotInterested(_ context.Context, v yt.Video, on bool) error {
	if on {
		f.notInterested = append(f.notInterested, v)
	}
	return nil
}

func (f *fakeYTHiding) BlockChannel(id, _ string, on bool) error {
	if on {
		f.blocked = append(f.blocked, id)
	}
	return nil
}

func (f *fakeYTHiding) RemoveFromHistory(_ context.Context, token string) error {
	f.removedTokens = append(f.removedTokens, token)
	return nil
}

func TestYouTubeFeedStateFollowsAccount(t *testing.T) {
	fake := &fakeYTHiding{fakeYTAccounts: &fakeYTAccounts{fakeYT: &fakeYT{}, saved: []yt.SavedAccount{
		{ID: "a", Active: true}, {ID: "b"},
	}}}
	m := &ytMode{svc: fake}
	before := m.feedState()
	before.historyPage(yt.FeedPage{Items: []yt.Video{{ID: "同一视频", FeedbackToken: "历史"}}})
	noteYTFeedback([]yt.Video{{ID: "同一视频", FeedbackToken: "推荐"}}, before.recommendations)
	if err := m.RemoveHistory("同一视频"); err != nil || !slices.Equal(fake.removedTokens, []string{"历史"}) {
		t.Fatalf("删除历史使用了其他操作的数据，%v，%v", fake.removedTokens, err)
	}
	if err := m.SwitchAccount(t.Context(), "b"); err != nil {
		t.Fatal(err)
	}
	page := yt.FeedPage{Items: []yt.Video{{ID: "同一视频", FeedbackToken: "迟到的历史"}}}
	before.historyPage(page)
	before.comments.put("同一视频", "迟到的评论")
	before.replies.put("同一条评论", "迟到的回复")
	before.frames.put("同一视频", &SeekPreview{})
	after := m.feedState()
	_, comments := after.comments.get("同一视频")
	_, replies := after.replies.get("同一条评论")
	if _, ok := after.frames.get("同一视频"); ok || comments || replies {
		t.Fatal("旧账号的预览图或评论游标写入了新账号")
	}
	removed, _ := after.removed.get("同一视频")
	_, history := after.history.get("同一视频")
	_, recommendations := after.recommendations.get("同一视频")
	if history || recommendations || removed {
		t.Fatal("切换账号后仍沿用上一账号的推荐或观看记录")
	}
}

func TestYouTubeNotInterestedBlockAndRemoveHistory(t *testing.T) {
	fake := &fakeYTHiding{fakeYTAccounts: &fakeYTAccounts{fakeYT: &fakeYT{ws: fakeWatch()}, saved: []yt.SavedAccount{
		{ID: "dev-a", Account: yt.Account{Name: "Alice"}, Active: true},
	}}}
	swap(t, &newYTService, func(yt.Config) yt.Service { return fake })
	c := startCore(t, Config{})

	var home FeedPage
	if code := call(t, c, "GET", "/api/v1/modes/youtube/feed?channel=home", nil, &home); code != http.StatusOK {
		t.Fatalf("home: HTTP %d", code)
	}
	for _, in := range []Interaction{
		{Source: ModeYouTube, ID: "homehome001", Action: "dislike", On: true},
		{Source: ModeYouTube, ID: "homehome001", AuthorID: "UCNs0aV5i7TRwQzOyUseS_ww", Action: "block", On: true},
	} {
		var act PlayActions
		if code := call(t, c, "POST", "/api/v1/play/interact", in, &act); code != http.StatusOK {
			t.Fatalf("%s: HTTP %d", in.Action, code)
		}
	}
	if len(fake.notInterested) != 1 || fake.notInterested[0].FeedbackToken != "tok-ni" {
		t.Fatalf("不感兴趣 = %+v, want the card's token", fake.notInterested)
	}
	if !slices.Equal(fake.blocked, []string{"UCNs0aV5i7TRwQzOyUseS_ww"}) {
		t.Fatalf("blocked = %q", fake.blocked)
	}

	var lib FeedPage
	call(t, c, "GET", "/api/v1/modes/youtube/feed?channel=library", nil, &lib)
	q := url.Values{"source": {"youtube"}, "id": {"seenseen001"}}.Encode()
	if code := call(t, c, "DELETE", "/api/v1/hub/history?"+q, nil, nil); code != http.StatusOK {
		t.Fatalf("delete history: HTTP %d", code)
	}
	if !slices.Equal(fake.removedTokens, []string{"tok-h1"}) {
		t.Fatalf("removal tokens sent = %q", fake.removedTokens)
	}
	call(t, c, "GET", "/api/v1/modes/youtube/feed?channel=library", nil, &lib)
	if got := cardIDs(lib.Shelves[0].Items); lib.Shelves[0].Title != "观看记录" || !slices.Equal(got, []string{"seenseen002"}) {
		t.Fatalf("观看记录 after removing = %q", got)
	}
}
