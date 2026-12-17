package core

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"douyin/internal/hg"
)

type hgCommentsService struct{ hg.Service }

func (hgCommentsService) ListSeriesComments(_ context.Context, series, cursor string) (hg.CommentPage, error) {
	return hg.CommentPage{
		Total:   1080,
		Cursor:  "c2",
		HasMore: true,
		Items: []hg.Comment{{
			ID:         "sr-1",
			Author:     "剧迷甲",
			AvatarURL:  "https://example.com/a.jpg",
			Text:       series + " 剧评 " + cursor,
			Score:      "10",
			Likes:      88,
			ReplyCount: 3,
		}},
	}, nil
}

func (hgCommentsService) ListEpisodeComments(_ context.Context, series, episode, cursor string) (hg.CommentPage, error) {
	return hg.CommentPage{
		Total: 326,
		Items: []hg.Comment{{
			ID:         "ep-1",
			Author:     "追剧乙",
			Text:       series + " 本集 " + episode + " " + cursor,
			Likes:      42,
			ReplyCount: 2,
		}},
	}, nil
}

func (hgCommentsService) ListSeriesReplies(_ context.Context, series, commentID, cursor string) (hg.CommentPage, error) {
	return hg.CommentPage{
		Total:   3,
		Cursor:  "10",
		HasMore: true,
		Items: []hg.Comment{{
			ID:        "srep-1",
			Author:    "回复甲",
			AvatarURL: "https://example.com/r.jpg",
			ReplyTo:   "剧迷甲",
			Text:      series + " 剧评回复 " + commentID + " " + cursor,
			Likes:     12,
		}},
	}, nil
}

func (hgCommentsService) ListEpisodeReplies(_ context.Context, series, episode, commentID, cursor string) (hg.CommentPage, error) {
	return hg.CommentPage{
		Total: 2,
		Items: []hg.Comment{{
			ID:      "erep-1",
			Author:  "回复乙",
			ReplyTo: "追剧乙",
			Text:    series + " 本集回复 " + episode + " " + commentID + " " + cursor,
			Likes:   9,
		}},
	}, nil
}

func TestHongguoCommentsFollowEpisode(t *testing.T) {
	h := hongguoMode{svc: hgCommentsService{}}
	for id, want := range map[string]string{
		"series1:ep1":   "series1 本集 ep1 next",
		" series1:ep2 ": "series1 本集 ep2 next",
		"series1":       "series1 剧评 next",
	} {
		page, err := h.Comments(t.Context(), id, "next")
		if err != nil || len(page.Items) != 1 || page.Items[0].Text != want {
			t.Errorf("Comments(%q) = %+v, %v, want %q", id, page, err, want)
		}
		if id == "series1" && (page.Total != 1080 || page.Items[0].Score != "10") {
			t.Errorf("series comment metadata = %+v, want total=1080 score=10", page)
		}
		if strings.Contains(id, ":") && page.Total != 326 {
			t.Errorf("episode comment total = %d, want 326", page.Total)
		}
	}
}

func TestHongguoCommentRepliesRouteSeriesAndEpisode(t *testing.T) {
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return hgCommentsService{}, nil })
	c := startCore(t, Config{})

	var seriesReplies CommentPage
	if code := call(t, c, "GET", "/api/v1/modes/hongguo/comments?id=series1&replyId=sr-1&cursor=0", nil, &seriesReplies); code != http.StatusOK {
		t.Fatalf("series replies HTTP %d", code)
	}
	if seriesReplies.Total != 3 || !seriesReplies.HasMore || seriesReplies.NextCursor != "10" || len(seriesReplies.Items) != 1 {
		t.Fatalf("series replies = %+v", seriesReplies)
	}
	if seriesReplies.Items[0].ReplyTo != "剧迷甲" || seriesReplies.Items[0].Text != "series1 剧评回复 sr-1 0" {
		t.Fatalf("series reply item = %+v", seriesReplies.Items[0])
	}
	if !strings.Contains(seriesReplies.Items[0].Avatar, "/api/v1/image?") {
		t.Fatalf("series reply avatar should be proxied, got %q", seriesReplies.Items[0].Avatar)
	}

	var epReplies CommentPage
	if code := call(t, c, "GET", "/api/v1/modes/hongguo/comments?id=series1:ep1&replyId=ep-1", nil, &epReplies); code != http.StatusOK {
		t.Fatalf("episode replies HTTP %d", code)
	}
	if epReplies.Total != 2 || len(epReplies.Items) != 1 || epReplies.Items[0].ReplyTo != "追剧乙" || epReplies.Items[0].Text != "series1 本集回复 ep1 ep-1 " {
		t.Fatalf("episode replies = %+v", epReplies)
	}
}

func TestHongguoCardAndPlayCarryFollowCountAndSynopsis(t *testing.T) {
	cdn := fakeCDN(t)
	svc := &fakeHGMultiSeasonService{
		cdn: cdn.URL,
		seriesByID: map[string]hg.Series{
			"1001": {
				ID:           "1001",
				Title:        "荒岛我为王",
				Abstract:     "流落荒岛的逆袭故事。",
				Score:        "4512.8万热度",
				Category:     "都市",
				Tags:         []string{"都市", "逆袭"},
				ContentType:  hg.ContentTypeShortSeries,
				EpisodeCount: 106,
				FollowCount:  135000,
			},
		},
		episodesByID: map[string][]hg.Episode{
			"1001": {{ID: "ep-1", Index: 1, Title: "第1集", Duration: 90 * time.Second}},
		},
	}
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	c := startCore(t, Config{})

	var d Detail
	if code := call(t, c, "GET", "/api/v1/modes/hongguo/detail?id=1001", nil, &d); code != http.StatusOK {
		t.Fatalf("detail HTTP %d", code)
	}
	if d.Card.Extra["abstract"] != "流落荒岛的逆袭故事。" || d.Card.Extra["contentTypeLabel"] != "真人剧" {
		t.Fatalf("card extra = %+v", d.Card.Extra)
	}
	if fc, ok := d.Card.Extra["followCount"].(float64); !ok || int64(fc) != 135000 {
		t.Fatalf("card followCount = %#v, want 135000", d.Card.Extra["followCount"])
	}

	session, _ := playAndFetch(t, c, PlayRequest{Source: ModeHongguo, ID: "1001"})
	if session.Actions.FavoriteCount != 135000 || !session.Actions.CanCollect {
		t.Fatalf("play actions = %+v, want favoriteCount=135000", session.Actions)
	}
}

type fakeHGRelatedService struct {
	hg.Service

	series     hg.Series
	episodes   []hg.Episode
	seasons    []hg.Season
	seasonsErr error
	searchHits map[string][]hg.Series
	searchErr  error
	batchByID  map[string]hg.Series
	batchErr   error
	recommends []hg.Series
	recErr     error
	slowDelay  time.Duration
}

func (f *fakeHGRelatedService) MediaClient() *http.Client { return nil }
func (f *fakeHGRelatedService) GetSeries(context.Context, string) (hg.Series, error) {
	return f.series, nil
}
func (f *fakeHGRelatedService) ListEpisodes(context.Context, string) ([]hg.Episode, error) {
	return f.episodes, nil
}
func (f *fakeHGRelatedService) Seasons(ctx context.Context, _ string) ([]hg.Season, error) {
	if f.slowDelay > 0 {
		select {
		case <-time.After(f.slowDelay):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	return f.seasons, f.seasonsErr
}
func (f *fakeHGRelatedService) Search(ctx context.Context, query, _ string, _ hg.SearchFilter) (hg.Page[hg.Series], error) {
	if f.slowDelay > 0 {
		select {
		case <-time.After(f.slowDelay):
		case <-ctx.Done():
			return hg.Page[hg.Series]{}, ctx.Err()
		}
	}
	if f.searchErr != nil {
		return hg.Page[hg.Series]{}, f.searchErr
	}
	return hg.Page[hg.Series]{Items: f.searchHits[query]}, nil
}
func (f *fakeHGRelatedService) GetSeriesBatch(_ context.Context, ids []string) ([]hg.Series, error) {
	if f.batchErr != nil {
		return nil, f.batchErr
	}
	out := make([]hg.Series, 0, len(ids))
	for _, id := range ids {
		if s, ok := f.batchByID[id]; ok {
			out = append(out, s)
		}
	}
	return out, nil
}
func (f *fakeHGRelatedService) SeriesRecommend(ctx context.Context, _ string) ([]hg.Series, error) {
	if f.slowDelay > 0 {
		select {
		case <-time.After(f.slowDelay):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	return f.recommends, f.recErr
}

func TestHongguoDetailAggregatesSeasonsSameNovelVersionsAndRecommends(t *testing.T) {
	svc := &fakeHGRelatedService{
		series: hg.Series{
			ID:           "1001",
			Title:        "好一个乖乖女（第一季）",
			EpisodeCount: 88,
			Actors:       []string{"柯淳", "余茵"},
			RelatedNovel: &hg.RelatedNovel{
				BookID:     "book-99",
				Title:      "《好一个乖乖女》",
				ShortTitle: "好一个乖乖女",
			},
		},
		episodes: []hg.Episode{{ID: "e1", Index: 1, Duration: 90 * time.Second}},
		seasons: []hg.Season{
			{SeriesID: "1001", Title: "好一个乖乖女第一季", Label: "第1季", EpisodeCount: 88, ReleaseStatus: hg.ReleaseFinished, Current: true},
			{SeriesID: "1002", Title: "好一个乖乖女第二季", Label: "第2季", EpisodeCount: 80, ReleaseStatus: hg.ReleaseFinished},
			{SeriesID: "1003", Title: "好一个乖乖女第三季", Label: "第3季", EpisodeCount: 0, ReleaseStatus: hg.ReleaseUpcoming, StatusText: "待上线"},
		},
		searchHits: map[string][]hg.Series{
			"好一个乖乖女": {
				{ID: "1001", Title: "好一个乖乖女（第一季）"},
				{ID: "1002", Title: "好一个乖乖女第二季"}, // already in seasons -> deduped
				{ID: "2001", Title: "好一个乖乖女（新版）", EpisodeCount: 76},
				{ID: "2002", Title: "好一个乖乖女", EpisodeCount: 82},
				{ID: "2999", Title: "毫不相干的霸总剧", EpisodeCount: 60}, // filtered out
			},
		},
		batchByID: map[string]hg.Series{
			"2001": {
				ID:           "2001",
				Title:        "好一个乖乖女（新版）",
				EpisodeCount: 76,
				Score:        "4520.0万热度",
				Actors:       []string{"王凯沐", "马秋元"},
				RelatedNovel: &hg.RelatedNovel{BookID: "book-99"},
			},
			"2002": {
				ID:           "2002",
				Title:        "好一个乖乖女",
				EpisodeCount: 82,
				Score:        "1280.5万热度",
				Actors:       []string{"何聪睿", "刘念"},
			},
		},
		recommends: []hg.Series{
			{ID: "1001", Title: "好一个乖乖女（第一季）"}, // current -> excluded
			{ID: "2001", Title: "好一个乖乖女（新版）"},  // already in versions -> deduped
			{ID: "3001", Title: "同类推荐短剧", EpisodeCount: 70, Score: "890.0万热度"},
		},
	}
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	c := startCore(t, Config{})

	var d Detail
	if code := call(t, c, "GET", "/api/v1/modes/hongguo/detail?id=1001", nil, &d); code != http.StatusOK {
		t.Fatalf("detail HTTP %d", code)
	}

	// Expected order: Seasons (1002, 1003) -> Same-novel versions (2001, 2002) -> Recommend (3001).
	wantIDs := []string{"1002", "1003", "2001", "2002", "3001"}
	if len(d.Related) != len(wantIDs) {
		t.Fatalf("related len = %d, want %d: %+v", len(d.Related), len(wantIDs), d.Related)
	}
	for i, want := range wantIDs {
		if d.Related[i].ID != want {
			t.Fatalf("related[%d].ID = %q, want %q (all=%+v)", i, d.Related[i].ID, want, d.Related)
		}
	}
	if d.Related[0].Badge != "第2季" || d.Related[0].Subtitle != "同系列 · 全80集" {
		t.Fatalf("season 2 card = %+v", d.Related[0])
	}
	if d.Related[1].Badge != "待上线" || d.Related[1].Extra["reservationOnly"] != true {
		t.Fatalf("upcoming season card = %+v", d.Related[1])
	}
	if d.Related[2].Badge != "同原著不同版" || d.Related[2].Author != "王凯沐 / 马秋元" || d.Related[2].Score != "4520.0万热度" {
		t.Fatalf("version 2001 card = %+v", d.Related[2])
	}
	if d.Related[3].Badge != "同原著不同版" || d.Related[3].Author != "何聪睿 / 刘念" {
		t.Fatalf("version 2002 card = %+v", d.Related[3])
	}
	if d.Related[4].Title != "同类推荐短剧" {
		t.Fatalf("recommend card = %+v", d.Related[4])
	}
}

func TestHongguoDetailRelatedDegradesSafelyOnErrors(t *testing.T) {
	svc := &fakeHGRelatedService{
		series:     hg.Series{ID: "5001", Title: "测试短剧（漫剧版）", EpisodeCount: 40},
		episodes:   []hg.Episode{{ID: "e1", Index: 1}},
		seasonsErr: errors.New("seasons unavailable"),
		searchErr:  errors.New("search throttled"),
		recErr:     errors.New("recommend down"),
	}
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	c := startCore(t, Config{})

	var d Detail
	if code := call(t, c, "GET", "/api/v1/modes/hongguo/detail?id=5001", nil, &d); code != http.StatusOK {
		t.Fatalf("detail failed when related enrichment errored: HTTP %d", code)
	}
	if d.Card.ID != "5001" || len(d.Routes) != 1 || len(d.Routes[0].Episodes) != 1 {
		t.Fatalf("core detail broken: %+v", d)
	}
	if len(d.Related) != 0 {
		t.Fatalf("expected empty related on total upstream failure, got %+v", d.Related)
	}
}

func TestHGCoreTitleAndMatching(t *testing.T) {
	for raw, want := range map[string]string{
		"《好一个乖乖女》":       "好一个乖乖女",
		"好一个乖乖女第2季":      "好一个乖乖女",
		"好一个乖乖女（新版）":     "好一个乖乖女",
		"引她入室【真人版】第3部":   "引她入室",
		"废土黑作坊：从造一级弹开始3": "废土黑作坊：从造一级弹开始",
	} {
		if got := hg.CoreTitle(raw); got != want {
			t.Errorf("hg.CoreTitle(%q) = %q, want %q", raw, got, want)
		}
	}
	keys := []string{hg.NormTitleKey("好一个乖乖女")}
	if !hg.SameWorkMatch("好一个乖乖女（男频版）", keys) {
		t.Fatal("expected bracketed adaptation to match")
	}
	if hg.SameWorkMatch("完全不同的短剧", keys) {
		t.Fatal("unexpected match for unrelated title")
	}
}

type fakeHGMultiSeasonService struct {
	hg.Service

	cdn          string
	streams      []hg.Stream
	seriesByID   map[string]hg.Series
	episodesByID map[string][]hg.Episode
	seasonsByID  map[string][]hg.Season
	seasonsErr   error
	seasonsCalls int
}

func (f *fakeHGMultiSeasonService) MediaClient() *http.Client { return nil }
func (f *fakeHGMultiSeasonService) GetSeries(_ context.Context, id string) (hg.Series, error) {
	if s, ok := f.seriesByID[id]; ok {
		return s, nil
	}
	return hg.Series{ID: id}, nil
}
func (f *fakeHGMultiSeasonService) ListEpisodes(_ context.Context, id string) ([]hg.Episode, error) {
	return f.episodesByID[id], nil
}
func (f *fakeHGMultiSeasonService) Seasons(_ context.Context, id string) ([]hg.Season, error) {
	f.seasonsCalls++
	if f.seasonsErr != nil {
		return nil, f.seasonsErr
	}
	return f.seasonsByID[id], nil
}
func (f *fakeHGMultiSeasonService) ResolvePlayback(_ context.Context, epID string) (hg.Playback, error) {
	if f.streams != nil {
		return hg.Playback{EpisodeID: epID, Streams: f.streams}, nil
	}
	return hg.Playback{
		EpisodeID: epID,
		Duration:  90 * time.Second,
		Streams: []hg.Stream{
			{Definition: "720p", Codec: "h264", URL: f.cdn + "/ok/hg-" + epID + ".mp4", Width: 720, Height: 1280},
		},
	}, nil
}

func TestHongguoPreferredResolution(t *testing.T) {
	cdn := fakeCDN(t)
	svc := &fakeHGMultiSeasonService{
		episodesByID: map[string][]hg.Episode{"series": {{ID: "ep", Index: 1}}},
		streams: []hg.Stream{
			{Definition: "1080p", Codec: "bytevc1", URL: cdn.URL + "/ok/hd.mp4", Width: 1920, Height: 1080},
			{Definition: "540p", Codec: "bytevc1", URL: cdn.URL + "/ok/sd.mp4", Width: 540, Height: 960},
		},
	}
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	c := startCore(t, Config{})
	req := PlayRequest{Source: ModeHongguo, ID: "series"}
	check := func(want, codec string) {
		t.Helper()
		session, body := playAndFetch(t, c, req)
		if body != "FAKE-VIDEO:/ok/"+want+".mp4" || session.VideoCodec != codec {
			t.Errorf("got %q (%s), want %s (%s)", body, session.VideoCodec, want, codec)
		}
	}
	check("hd", "bytevc1")
	req.Extra = map[string]any{"legacyHevc": true}
	check("sd", "bytevc1")
	req.Extra = nil
	if code := call(t, c, "PUT", "/api/v1/settings", map[string]any{"hongguoResolution": 720}, nil); code != http.StatusOK {
		t.Fatalf("save Hongguo resolution: HTTP %d", code)
	}
	check("sd", "bytevc1")
	req.Quality = "1080p"
	check("hd", "bytevc1")
	req.Quality = ""
	svc.streams = append(svc.streams, hg.Stream{Definition: "1080p", Codec: "avc1", URL: cdn.URL + "/ok/avc.mp4"})
	check("avc", "avc1")
}

func TestHongguoPlayLastEpisodeSetsNextCardToNextSeason(t *testing.T) {
	cdn := fakeCDN(t)
	allSeasons := []hg.Season{
		{SeriesID: "1001", Title: "好一个乖乖女第一季", Label: "第1季", EpisodeCount: 2, ReleaseStatus: hg.ReleaseFinished, Current: true},
		{SeriesID: "1002", Title: "好一个乖乖女第二季", Label: "第2季", EpisodeCount: 2, ReleaseStatus: hg.ReleaseReleased},
		{SeriesID: "1003", Title: "好一个乖乖女第三季", Label: "第3季", EpisodeCount: 0, ReleaseStatus: hg.ReleaseUpcoming, StatusText: "待上线"},
	}
	svc := &fakeHGMultiSeasonService{
		cdn: cdn.URL,
		seriesByID: map[string]hg.Series{
			"1001": {ID: "1001", Title: "好一个乖乖女第一季", EpisodeCount: 2, ReleaseStatus: hg.ReleaseFinished},
			"1002": {ID: "1002", Title: "好一个乖乖女第二季", EpisodeCount: 2, ReleaseStatus: hg.ReleaseReleased},
		},
		episodesByID: map[string][]hg.Episode{
			"1001": {
				{ID: "s1-e1", Index: 1, Title: "第1集", Duration: 90 * time.Second},
				{ID: "s1-e2", Index: 2, Title: "第2集", Duration: 95 * time.Second},
			},
			"1002": {
				{ID: "s2-e1", Index: 1, Title: "第1集", Duration: 88 * time.Second},
				{ID: "s2-e2", Index: 2, Title: "第2集", Duration: 92 * time.Second},
			},
		},
		seasonsByID: map[string][]hg.Season{
			"1001": allSeasons,
			"1002": allSeasons,
		},
	}
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	c := startCore(t, Config{})

	// Episode 1 of Season 1 advances to Episode 2 of Season 1 without fetching seasons.
	s1e1, body := playAndFetch(t, c, PlayRequest{Source: ModeHongguo, ID: "1001", EpisodeIndex: 0})
	if body != "FAKE-VIDEO:/ok/hg-s1-e1.mp4" {
		t.Fatalf("s1e1 body = %q", body)
	}
	if s1e1.NextCard == nil || s1e1.NextCard.ID != "1001" || s1e1.NextCard.Episode != 2 {
		t.Fatalf("s1e1 NextCard = %+v, want season 1 episode 2", s1e1.NextCard)
	}
	if svc.seasonsCalls != 0 {
		t.Fatalf("seasonsCalls = %d on non-final episode, want 0", svc.seasonsCalls)
	}

	// Final episode of Season 1 resolves NextCard to Episode 1 of Season 2.
	s1e2, body := playAndFetch(t, c, PlayRequest{Source: ModeHongguo, ID: "1001", EpisodeIndex: 1})
	if body != "FAKE-VIDEO:/ok/hg-s1-e2.mp4" {
		t.Fatalf("s1e2 body = %q", body)
	}
	if s1e2.NextCard == nil {
		t.Fatal("s1e2 NextCard = nil, want Season 2 Episode 1")
	}
	if s1e2.NextCard.Source != ModeHongguo || s1e2.NextCard.ID != "1002" || s1e2.NextCard.Episode != 1 ||
		s1e2.NextCard.Badge != "第2季" || s1e2.NextCard.Subtitle != "第1集" || !s1e2.NextCard.IsVertical {
		t.Fatalf("s1e2 NextCard = %+v, want Season 2 Episode 1 card", s1e2.NextCard)
	}

	// Following NextCard plays Season 2 Episode 1.
	nextReq := PlayRequest{Source: s1e2.NextCard.Source, ID: s1e2.NextCard.ID, EpisodeIndex: s1e2.NextCard.Episode - 1}
	s2e1, body := playAndFetch(t, c, nextReq)
	if body != "FAKE-VIDEO:/ok/hg-s2-e1.mp4" || s2e1.ID != "1002" || s2e1.CurrentEpisodeIndex != 0 {
		t.Fatalf("s2e1 = %+v body = %q", s2e1, body)
	}

	// Final episode of Season 2 stops before upcoming Season 3.
	s2e2, _ := playAndFetch(t, c, PlayRequest{Source: ModeHongguo, ID: "1002", EpisodeIndex: 1})
	if s2e2.NextCard != nil {
		t.Fatalf("s2e2 NextCard = %+v, want nil because Season 3 is upcoming", s2e2.NextCard)
	}
}

func TestHongguoPlayLastEpisodeGuardsUnplayableAndCyclicSeasons(t *testing.T) {
	cdn := fakeCDN(t)
	cases := []struct {
		name       string
		currentID  string
		seasons    []hg.Season
		seasonsErr error
	}{
		{
			name:      "final available season does not loop back to season 1",
			currentID: "1002",
			seasons: []hg.Season{
				{SeriesID: "1001", Title: "第一季", Label: "第1季", EpisodeCount: 2, ReleaseStatus: hg.ReleaseFinished},
				{SeriesID: "1002", Title: "第二季", Label: "第2季", EpisodeCount: 1, ReleaseStatus: hg.ReleaseFinished, Current: true},
			},
		},
		{
			name:      "cyclic season list back to season 1 is rejected",
			currentID: "1002",
			seasons: []hg.Season{
				{SeriesID: "1001", Title: "第一季", Label: "第1季", EpisodeCount: 2, ReleaseStatus: hg.ReleaseFinished},
				{SeriesID: "1002", Title: "第二季", Label: "第2季", EpisodeCount: 1, ReleaseStatus: hg.ReleaseFinished, Current: true},
				{SeriesID: "1001", Title: "第一季", Label: "第1季", EpisodeCount: 2, ReleaseStatus: hg.ReleaseFinished},
			},
		},
		{
			name:      "reservation status text season is skipped as unplayable",
			currentID: "1001",
			seasons: []hg.Season{
				{SeriesID: "1001", Title: "第一季", Label: "第1季", EpisodeCount: 1, ReleaseStatus: hg.ReleaseFinished, Current: true},
				{SeriesID: "1002", Title: "第二季", Label: "第2季", EpisodeCount: 0, StatusText: "预约上线"},
			},
		},
		{
			name:      "reservation id prefix season is rejected",
			currentID: "1001",
			seasons: []hg.Season{
				{SeriesID: "1001", Title: "第一季", Label: "第1季", EpisodeCount: 1, ReleaseStatus: hg.ReleaseFinished, Current: true},
				{SeriesID: "reservation:1002", Title: "第二季", Label: "第2季", EpisodeCount: 10, ReleaseStatus: hg.ReleaseReleased},
			},
		},
		{
			name:      "does not skip over unreleased immediate next season to reach season 3",
			currentID: "1001",
			seasons: []hg.Season{
				{SeriesID: "1001", Title: "第一季", Label: "第1季", EpisodeCount: 1, ReleaseStatus: hg.ReleaseFinished, Current: true},
				{SeriesID: "1002", Title: "第二季", Label: "第2季", EpisodeCount: 0, ReleaseStatus: hg.ReleaseUpcoming, StatusText: "待上线"},
				{SeriesID: "1003", Title: "第三季", Label: "第3季", EpisodeCount: 50, ReleaseStatus: hg.ReleaseReleased},
			},
		},
		{
			name:       "seasons upstream failure leaves playback ok with nil NextCard",
			currentID:  "1001",
			seasonsErr: errors.New("seasons rpc failed"),
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			svc := &fakeHGMultiSeasonService{
				cdn: cdn.URL,
				seriesByID: map[string]hg.Series{
					tc.currentID: {ID: tc.currentID, Title: "测试剧", EpisodeCount: 1, ReleaseStatus: hg.ReleaseFinished},
				},
				episodesByID: map[string][]hg.Episode{
					tc.currentID: {{ID: tc.currentID + "-e1", Index: 1, Title: "第1集", Duration: 60 * time.Second}},
				},
				seasonsByID: map[string][]hg.Season{tc.currentID: tc.seasons},
				seasonsErr:  tc.seasonsErr,
			}
			swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
			c := startCore(t, Config{})

			sess, _ := playAndFetch(t, c, PlayRequest{Source: ModeHongguo, ID: tc.currentID, EpisodeIndex: 0})
			if sess.NextCard != nil {
				t.Fatalf("NextCard = %+v, want nil", sess.NextCard)
			}
		})
	}
}

type fakeHGByteVC2Service struct {
	hg.Service
	series   hg.Series
	episodes []hg.Episode
}

func (f *fakeHGByteVC2Service) MediaClient() *http.Client { return nil }
func (f *fakeHGByteVC2Service) GetSeries(context.Context, string) (hg.Series, error) {
	return f.series, nil
}
func (f *fakeHGByteVC2Service) ListEpisodes(context.Context, string) ([]hg.Episode, error) {
	return f.episodes, nil
}
func (f *fakeHGByteVC2Service) ResolvePlayback(_ context.Context, epID string) (hg.Playback, error) {
	return hg.Playback{
		EpisodeID: epID,
		Duration:  51 * time.Second,
		Streams: []hg.Stream{
			{Definition: "1080p", Codec: "bytevc2", URL: "https://cdn.example/ep83-vvc.mp4", Width: 1922, Height: 1080},
		},
	}, nil
}

func TestHongguoPlayRejectsByteVC2OnlyAsUnsupported(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	svc := &fakeHGByteVC2Service{
		series:   hg.Series{ID: "7703172063460084798", Title: "末世星主：一切从零开始", EpisodeCount: 1, ReleaseStatus: hg.ReleaseFinished},
		episodes: []hg.Episode{{ID: "7703172116828408856", Index: 83, Title: "第83集", Duration: 51 * time.Second}},
	}
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	c := startCore(t, Config{})

	var errBody struct {
		Error Error `json:"error"`
	}
	status := call(t, c, "POST", "/api/v1/play", PlayRequest{Source: ModeHongguo, ID: svc.series.ID, EpisodeIndex: 0}, &errBody)
	if status != http.StatusNotImplemented || errBody.Error.Code != "unsupported" {
		t.Fatalf("POST /api/v1/play = HTTP %d (%+v), want 501 unsupported", status, errBody.Error)
	}
	if !strings.Contains(errBody.Error.Message, "ByteVC2") || strings.Contains(errBody.Error.Message, "HEVC") {
		t.Fatalf("POST /api/v1/play message = %q, want ByteVC2 and no HEVC", errBody.Error.Message)
	}
}

type fakeHGSyncAccount struct {
	hgAccount

	mu           sync.Mutex
	signedIn     atomic.Bool
	cloudHistory []hg.CloudProgress
	cloudFavs    []hg.CloudFavorite
	resvUpcoming []hg.CloudReservation
	resvOnline   []hg.CloudReservation
	historyCalls int
	favCalls     int
	uploads      []hg.CloudProgress
	uploadErrFn  func(hg.CloudProgress) error
	historyFn    func() ([]hg.CloudProgress, error)
	favsFn       func() ([]hg.CloudFavorite, error)
	resvDeletes  []struct {
		itemIDs []string
		online  bool
	}
	resvDeleteErr error
	cooldownRem   time.Duration
}

func (a *fakeHGSyncAccount) LoggedIn() bool { return a.signedIn.Load() }
func (a *fakeHGSyncAccount) CurrentAccount() hg.Account {
	return hg.Account{BizUserID: "1", Name: "同步测试号"}
}
func (a *fakeHGSyncAccount) Logout() error {
	a.signedIn.Store(false)
	return nil
}
func (a *fakeHGSyncAccount) CloudFavorites(_ context.Context) ([]hg.CloudFavorite, error) {
	a.mu.Lock()
	a.favCalls++
	fn := a.favsFn
	items := append([]hg.CloudFavorite(nil), a.cloudFavs...)
	a.mu.Unlock()
	if fn != nil {
		return fn()
	}
	return items, nil
}
func (a *fakeHGSyncAccount) SetCloudFavorite(_ context.Context, seriesID string, add bool) ([]hg.CloudFavorite, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	var next []hg.CloudFavorite
	found := false
	for _, f := range a.cloudFavs {
		if f.Series.ID == seriesID {
			if add {
				found = true
				next = append(next, f)
			}
			continue
		}
		next = append(next, f)
	}
	if add && !found {
		next = append(next, hg.CloudFavorite{Series: hg.Series{ID: seriesID}})
	}
	a.cloudFavs = next
	return append([]hg.CloudFavorite(nil), a.cloudFavs...), nil
}
func (a *fakeHGSyncAccount) CloudReservations(_ context.Context, online bool) ([]hg.CloudReservation, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if online {
		return append([]hg.CloudReservation(nil), a.resvOnline...), nil
	}
	return append([]hg.CloudReservation(nil), a.resvUpcoming...), nil
}
func (a *fakeHGSyncAccount) DeleteCloudReservations(_ context.Context, itemIDs []string, online bool) ([]hg.CloudReservation, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.resvDeletes = append(a.resvDeletes, struct {
		itemIDs []string
		online  bool
	}{itemIDs: append([]string(nil), itemIDs...), online: online})
	if a.resvDeleteErr != nil {
		return nil, a.resvDeleteErr
	}
	drop := make(map[string]bool, len(itemIDs))
	for _, id := range itemIDs {
		drop[id] = true
	}
	target := &a.resvUpcoming
	if online {
		target = &a.resvOnline
	}
	var kept []hg.CloudReservation
	for _, r := range *target {
		key := r.ItemID
		if key == "" {
			key = strings.TrimPrefix(r.Series.ID, "reservation:")
		}
		if drop[key] || drop[strings.TrimPrefix(r.Series.ID, "reservation:")] {
			continue
		}
		kept = append(kept, r)
	}
	*target = kept
	return append([]hg.CloudReservation(nil), *target...), nil
}
func (a *fakeHGSyncAccount) CloudHistory(_ context.Context, bookType, offset, _ int) (hg.CloudHistoryPage, error) {
	a.mu.Lock()
	if bookType != hg.BookTypeSeries || offset > 0 {
		a.mu.Unlock()
		return hg.CloudHistoryPage{}, nil
	}
	a.historyCalls++
	fn := a.historyFn
	items := append([]hg.CloudProgress(nil), a.cloudHistory...)
	a.mu.Unlock()
	if fn != nil {
		res, err := fn()
		if err != nil {
			return hg.CloudHistoryPage{}, err
		}
		return hg.CloudHistoryPage{Items: res}, nil
	}
	return hg.CloudHistoryPage{Items: items}, nil
}
func (a *fakeHGSyncAccount) UploadCloudProgress(_ context.Context, p hg.CloudProgress) error {
	a.mu.Lock()
	errFn := a.uploadErrFn
	if errFn != nil {
		a.mu.Unlock()
		if err := errFn(p); err != nil {
			return err
		}
		a.mu.Lock()
	}
	a.uploads = append(a.uploads, p)
	a.mu.Unlock()
	return nil
}
func (a *fakeHGSyncAccount) ReportCooldownRemaining() time.Duration {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.cooldownRem
}
func (a *fakeHGSyncAccount) uploadList() []hg.CloudProgress {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]hg.CloudProgress(nil), a.uploads...)
}

func TestHongguoFlushBeforeContinueWatching(t *testing.T) {
	series := hg.Series{ID: "843", Title: "续播", EpisodeCount: 2}
	svc := &fakeHGMultiSeasonService{
		cdn:          fakeCDN(t).URL,
		seriesByID:   map[string]hg.Series{series.ID: series},
		episodesByID: map[string][]hg.Episode{series.ID: {{ID: "one", Index: 1}, {ID: "two", Index: 2}}},
	}
	acct := &fakeHGSyncAccount{cloudHistory: []hg.CloudProgress{{Series: series, EpisodeID: "one", EpisodeIndex: 1, Position: 12 * time.Second, UpdatedAt: time.Now().Add(-time.Hour)}}}
	acct.signedIn.Store(true)
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	swap(t, &newHGAccount, func(hg.Service, string) hgAccount { return acct })
	c := startCore(t, Config{})
	s, _ := playAndFetch(t, c, PlayRequest{Source: ModeHongguo, ID: series.ID, EpisodeIndex: 1})
	h, err := c.hongguo()
	if err != nil {
		t.Fatal(err)
	}
	// A phone can lose its catalog cache in the background. The report already identifies the episode.
	h.Trim()
	episodes := svc.episodesByID
	svc.episodesByID = nil
	report := ProgressReport{
		Source: ModeHongguo, ID: series.ID, SessionID: s.SessionID, EpisodeIndex: 1, EpisodeID: "two",
		DurationSec: 90, PositionSec: 43, Flush: true, Card: MediaCard{Title: series.Title, TotalEpisodes: 2},
	}
	if code := call(t, c, "POST", "/api/v1/play/progress", report, nil); code != http.StatusOK {
		t.Fatalf("report HTTP %d", code)
	}
	store, err := hg.NewHistoryStore(filepath.Join(c.env.profileDir, "hongguo-history.json"))
	if err != nil {
		t.Fatal(err)
	}
	if e, _ := store.Get(series.ID); e.EpisodeID != "two" || e.Position != 43*time.Second {
		t.Fatalf("after flush on disk: %s at %v, want two at 43s", e.EpisodeID, e.Position)
	}
	svc.episodesByID = episodes
	if err := h.syncCloudHistory(context.Background(), true); err != nil {
		t.Fatal(err)
	}
	var history struct {
		Items []MediaCard `json:"items"`
	}
	call(t, c, "GET", "/api/v1/hub/history", nil, &history)
	if len(history.Items) != 1 || history.Items[0].Episode != 2 || history.Items[0].ProgressSec != 43 || history.Items[0].TotalEpisodes != 2 {
		t.Fatalf("continue watching: %+v", history.Items)
	}
	var d Detail
	call(t, c, "GET", "/api/v1/modes/hongguo/detail?id=843", nil, &d)
	s, _ = playAndFetch(t, c, PlayRequest{Source: ModeHongguo, ID: series.ID, EpisodeIndex: d.ResumeEpisodeIndex})
	if d.ResumeEpisodeIndex != 1 || d.ResumePositionSec != 43 || s.ResumePositionSec != 43 {
		t.Fatalf("detail episode %d at %ds, play at %ds", d.ResumeEpisodeIndex, d.ResumePositionSec, s.ResumePositionSec)
	}
	report.PositionSec = 0
	call(t, c, "POST", "/api/v1/play/progress", report, nil)
	call(t, c, "GET", "/api/v1/hub/history", nil, &history)
	if len(history.Items) != 1 || history.Items[0].ProgressSec != 0 {
		t.Fatalf("seek to start: %+v", history.Items)
	}
}

func TestHongguoResumeEachEpisode(t *testing.T) {
	svc := &fakeHGMultiSeasonService{
		cdn:          fakeCDN(t).URL,
		seriesByID:   map[string]hg.Series{"839": {ID: "839", EpisodeCount: 2}},
		episodesByID: map[string][]hg.Episode{"839": {{ID: "one", Index: 1}, {ID: "two", Index: 2}}},
	}
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	c := startCore(t, Config{})
	h, err := c.mode(ModeHongguo)
	if err != nil {
		t.Fatal(err)
	}
	for idx, sec := range []int{23, 87} {
		r := ProgressReport{ID: "839", Source: ModeHongguo, EpisodeIndex: idx, PositionSec: sec, DurationSec: 90}
		if err := h.Report(context.Background(), r); err != nil {
			t.Fatal(err)
		}
	}
	var d Detail
	if code := call(t, c, "GET", "/api/v1/modes/hongguo/detail?id=839", nil, &d); code != http.StatusOK {
		t.Fatalf("detail HTTP %d", code)
	}
	if d.ResumeEpisodeIndex != 1 || d.ResumePositionSec != 0 || !d.Routes[0].Episodes[1].Watched {
		t.Errorf("detail resume = episode %d at %ds, want watched second episode at 0s", d.ResumeEpisodeIndex, d.ResumePositionSec)
	}
	for idx, want := range []int{23, 0} {
		s, _ := playAndFetch(t, c, PlayRequest{Source: ModeHongguo, ID: "839", EpisodeIndex: idx})
		if s.ResumePositionSec != want {
			t.Errorf("episode %d at %ds, want %ds", idx+1, s.ResumePositionSec, want)
		}
	}
}

// #505 D-1, D-2, D-5: cloud history hydrates Detail/Play resume point (ep 30
// instead of ep 1), writes back to hongguo-history.json on disk, and surfaces
// in unified /api/v1/hub/history.
func TestHongguoCloudSyncHydratesDetailPlayHubHistoryAndPersists(t *testing.T) {
	cdn := fakeCDN(t)
	eps := make([]hg.Episode, 30)
	for i := range eps {
		eps[i] = hg.Episode{ID: fmt.Sprintf("ep-%d", i+1), Index: i + 1, Duration: 90 * time.Second}
	}
	svc := &fakeHGMultiSeasonService{
		cdn: cdn.URL,
		seriesByID: map[string]hg.Series{
			"7300001": {ID: "7300001", Title: "跨设备续播剧", EpisodeCount: 30},
		},
		episodesByID: map[string][]hg.Episode{"7300001": eps},
	}
	acct := &fakeHGSyncAccount{
		cloudHistory: []hg.CloudProgress{{
			Series:       hg.Series{ID: "7300001", Title: "跨设备续播剧", EpisodeCount: 30},
			EpisodeID:    "ep-30",
			EpisodeIndex: 30,
			Position:     47 * time.Second,
			Duration:     90 * time.Second,
			UpdatedAt:    time.Now().Add(-5 * time.Minute),
			EpisodeCount: 30,
		}},
	}
	acct.signedIn.Store(true)

	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	swap(t, &newHGAccount, func(hg.Service, string) hgAccount { return acct })
	c := startCore(t, Config{ConfigDir: t.TempDir()})

	// Entering Detail while signed in hydrates ep 30 @ 47s from cloud into local history.
	var d Detail
	if code := call(t, c, "GET", "/api/v1/modes/hongguo/detail?id=7300001", nil, &d); code != http.StatusOK {
		t.Fatalf("detail HTTP %d", code)
	}
	if d.ResumeEpisodeIndex != 29 || d.ResumePositionSec != 47 {
		t.Fatalf("detail resume = ep %d @ %ds, want ep 29 (第30集) @ 47s", d.ResumeEpisodeIndex, d.ResumePositionSec)
	}

	// Play on ep 30 also picks up the hydrated 47s resume position.
	sess, _ := playAndFetch(t, c, PlayRequest{Source: ModeHongguo, ID: "7300001", EpisodeIndex: 29})
	if sess.ResumePositionSec != 47 {
		t.Fatalf("play ResumePositionSec = %d, want 47", sess.ResumePositionSec)
	}

	// Unified /api/v1/hub/history includes the cloud-synced Hongguo series.
	var hubHist struct {
		Items []MediaCard `json:"items"`
	}
	if code := call(t, c, "GET", "/api/v1/hub/history?limit=10", nil, &hubHist); code != http.StatusOK {
		t.Fatalf("hub/history HTTP %d", code)
	}
	found := false
	for _, it := range hubHist.Items {
		if it.Source == ModeHongguo && it.ID == "7300001" && it.Episode == 30 && it.ProgressSec == 47 && it.DurationSec == 90 {
			found = true
			break
		}
	}
	if !found {
		t.Fatalf("hub/history missing cloud-synced Hongguo series: %+v", hubHist.Items)
	}

	// Local hongguo-history.json on disk now contains the merged record.
	reopened, err := hg.NewHistoryStore(filepath.Join(c.env.profileDir, "hongguo-history.json"))
	if err != nil {
		t.Fatal(err)
	}
	entry, ok := reopened.Get("7300001")
	if !ok || entry.EpisodeIndex != 30 || entry.Position != 47*time.Second {
		t.Fatalf("persisted hongguo-history.json entry = %+v, ok=%v", entry, ok)
	}
}

// #505 U-1 & U-2: Report persists to disk promptly and never silently drops
// latest progress across throttle or ErrReportCooling cooldown windows.
func TestHongguoReportRetriesThrottledAndCoolingUploadsAndPersistsDisk(t *testing.T) {
	cdn := fakeCDN(t)
	svc := &fakeHGMultiSeasonService{
		cdn: cdn.URL,
		seriesByID: map[string]hg.Series{
			"7300002": {ID: "7300002", Title: "上报重试剧", EpisodeCount: 10},
		},
		episodesByID: map[string][]hg.Episode{
			"7300002": {{ID: "ep-1", Index: 1, Duration: 90 * time.Second}},
		},
	}
	var failCooling atomic.Bool
	acct := &fakeHGSyncAccount{
		cooldownRem: 25 * time.Millisecond,
		uploadErrFn: func(hg.CloudProgress) error {
			if failCooling.Load() {
				return hg.ErrReportCooling
			}
			return nil
		},
	}
	acct.signedIn.Store(true)

	swap(t, &hgUploadEvery, 40*time.Millisecond)
	swap(t, &hgUploadRetryDelay, 25*time.Millisecond)
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	swap(t, &newHGAccount, func(hg.Service, string) hgAccount { return acct })
	c := startCore(t, Config{ConfigDir: t.TempDir()})

	adapter, err := c.mode(ModeHongguo)
	if err != nil {
		t.Fatal(err)
	}
	h := adapter.(*hongguoMode)

	// 1. First report uploads immediately; second report inside throttle window
	// is retained and flushed after hgUploadEvery expires.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300002", EpisodeIndex: 0, PositionSec: 10, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300002", EpisodeIndex: 0, PositionSec: 25, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}

	// Disk already has 25s synchronously before Close().
	reopened, err := hg.NewHistoryStore(filepath.Join(c.env.profileDir, "hongguo-history.json"))
	if err != nil {
		t.Fatal(err)
	}
	if e, ok := reopened.Get("7300002"); !ok || e.Position != 25*time.Second {
		t.Fatalf("disk entry immediately after Report = %+v, ok=%v; want 25s", e, ok)
	}

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		ups := acct.uploadList()
		if len(ups) >= 2 && ups[len(ups)-1].Position == 25*time.Second {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	ups := acct.uploadList()
	if len(ups) < 2 || ups[len(ups)-1].Position != 25*time.Second {
		t.Fatalf("throttled progress 25s was never uploaded: %+v", ups)
	}

	// 2. Next report hits ErrReportCooling, then succeeds once cooldown clears.
	time.Sleep(50 * time.Millisecond)
	failCooling.Store(true)
	err = h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300002", EpisodeIndex: 0, PositionSec: 60, DurationSec: 90})
	if !errors.Is(err, hg.ErrReportCooling) {
		t.Fatalf("expected ErrReportCooling, got %v", err)
	}
	// Clear cooldown failure before retry timer fires.
	failCooling.Store(false)
	acct.mu.Lock()
	acct.cooldownRem = 0
	acct.mu.Unlock()

	deadline = time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		ups = acct.uploadList()
		if ups[len(ups)-1].Position == 60*time.Second {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	ups = acct.uploadList()
	if ups[len(ups)-1].Position != 60*time.Second {
		t.Fatalf("cooling progress 60s was never retried: %+v", ups)
	}
}

func TestHongguoReservationDeleteSyncFlushAndHistoryRemoval(t *testing.T) {
	cdn := fakeCDN(t)
	svc := &fakeHGMultiSeasonService{
		cdn: cdn.URL,
		seriesByID: map[string]hg.Series{
			"7300010": {ID: "7300010", EpisodeCount: 2},
		},
		episodesByID: map[string][]hg.Episode{
			"7300010": {
				{ID: "ep-1", Index: 1, Duration: 90 * time.Second},
				{ID: "ep-2", Index: 2, Duration: 95 * time.Second},
			},
		},
	}
	acct := &fakeHGSyncAccount{
		resvOnline: []hg.CloudReservation{
			{ItemID: "990010", Series: hg.Series{ID: "7300010", Title: "已上线完播剧", EpisodeCount: 2}, Online: true, Playable: true},
		},
		resvUpcoming: []hg.CloudReservation{
			{ItemID: "990011", Series: hg.Series{ID: "reservation:990011", Title: "待播剧", ReleaseStatus: hg.ReleaseUpcoming}, PublishText: "下月上线"},
		},
		cloudFavs: []hg.CloudFavorite{
			{Series: hg.Series{ID: "7300099", Title: "云端追剧"}},
		},
	}
	acct.signedIn.Store(true)

	swap(t, &hgUploadEvery, 10*time.Second)
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	swap(t, &newHGAccount, func(hg.Service, string) hgAccount { return acct })
	c := startCore(t, Config{ConfigDir: t.TempDir()})

	adapter, err := c.mode(ModeHongguo)
	if err != nil {
		t.Fatal(err)
	}
	h := adapter.(*hongguoMode)

	// 1. Report with Flush: true bypasses the 10s throttle immediately and backfills Title/Cover from Card.
	card := MediaCard{Source: ModeHongguo, ID: "7300010", Title: "已上线完播剧", Cover: "https://p.example/10.jpg"}
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300010", EpisodeIndex: 0, PositionSec: 15, DurationSec: 90, Card: card}); err != nil {
		t.Fatal(err)
	}
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300010", EpisodeIndex: 0, PositionSec: 40, DurationSec: 90, Flush: true, Card: card}); err != nil {
		t.Fatal(err)
	}
	ups := acct.uploadList()
	if len(ups) != 2 || ups[1].Position != 40*time.Second || ups[1].Series.Title != "已上线完播剧" || ups[1].Series.CoverURL != "https://p.example/10.jpg" {
		t.Fatalf("flush report uploads = %+v", ups)
	}

	// 2. Last episode Finished: true with PositionSec: 0 marks local Finished and uploads full episode duration.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300010", EpisodeIndex: 1, PositionSec: 0, DurationSec: 95, Finished: true, Card: card}); err != nil {
		t.Fatal(err)
	}
	ups = acct.uploadList()
	if len(ups) != 3 || ups[2].EpisodeIndex != 2 || ups[2].Position != 95*time.Second {
		t.Fatalf("finished last-ep upload = %+v", ups)
	}
	if e, ok := h.hist.Get("7300010"); !ok || !e.Finished {
		t.Fatalf("local entry after last-ep finish = %+v, ok=%v", e, ok)
	}

	// 3. Reservations tab exposes isReservation, reservationOnline, subscribeItemId, and 已看完 subtitle.
	var resPage FeedPage
	if code := call(t, c, "GET", "/api/v1/modes/hongguo/feed?channel=track&filter=track%3Dreservations", nil, &resPage); code != http.StatusOK {
		t.Fatalf("reservations feed HTTP %d", code)
	}
	if len(resPage.Items) != 2 {
		t.Fatalf("reservations len = %d, want 2", len(resPage.Items))
	}
	onlineCard := resPage.Items[0]
	if onlineCard.Subtitle != "已看完" || onlineCard.Extra["isReservation"] != true || onlineCard.Extra["reservationOnline"] != true || onlineCard.Extra["subscribeItemId"] != "990010" {
		t.Fatalf("online reservation card = %+v", onlineCard)
	}

	// 4. DELETE /api/v1/hongguo/reservations removes online and upcoming reservations.
	if code := call(t, c, "DELETE", "/api/v1/hongguo/reservations?itemId=990010&seriesId=7300010&online=true", nil, nil); code != http.StatusOK {
		t.Fatalf("delete online reservation HTTP %d", code)
	}
	if code := call(t, c, "DELETE", "/api/v1/hongguo/reservations?itemId=990011&seriesId=reservation:990011&online=false", nil, nil); code != http.StatusOK {
		t.Fatalf("delete upcoming reservation HTTP %d", code)
	}
	acct.mu.Lock()
	dels := append([]struct {
		itemIDs []string
		online  bool
	}(nil), acct.resvDeletes...)
	acct.mu.Unlock()
	if len(dels) != 2 || !dels[0].online || dels[0].itemIDs[0] != "990010" || dels[1].online || dels[1].itemIDs[0] != "990011" {
		t.Fatalf("resvDeletes = %+v", dels)
	}

	// 5. POST /api/v1/hongguo/sync flushes throttled upload and refreshes cloud favorites.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300010", EpisodeIndex: 0, PositionSec: 55, DurationSec: 90, Card: card}); err != nil {
		t.Fatal(err)
	}
	if code := call(t, c, "POST", "/api/v1/hongguo/sync", nil, nil); code != http.StatusOK {
		t.Fatalf("hongguo sync HTTP %d", code)
	}
	ups = acct.uploadList()
	if ups[len(ups)-1].Position != 55*time.Second {
		t.Fatalf("sync did not flush throttled progress 55s: %+v", ups)
	}
	if !h.isFavorited("7300099") {
		t.Fatal("sync did not refresh cloud favorites")
	}

	// 6. DELETE /api/v1/hub/history removes Hongguo history from h.hist too.
	if code := call(t, c, "DELETE", "/api/v1/hub/history?source=hongguo&id=7300010", nil, nil); code != http.StatusOK {
		t.Fatalf("delete hub history HTTP %d", code)
	}
	if rec := h.hist.Recent(); len(rec) != 0 {
		t.Fatalf("hongguo local recent history not removed on hub delete: %+v", rec)
	}
}

func TestHongguoFlushPendingUploadsRequeueRescheduleAndSerialize(t *testing.T) {
	cdn := fakeCDN(t)
	svc := &fakeHGMultiSeasonService{
		cdn: cdn.URL,
		seriesByID: map[string]hg.Series{
			"7300020": {ID: "7300020", Title: "同步重试测试剧", EpisodeCount: 5},
		},
		episodesByID: map[string][]hg.Episode{
			"7300020": {{ID: "ep-1", Index: 1, Duration: 90 * time.Second}},
		},
	}

	var (
		failMode   atomic.Int32 // 0=ok, 1=cooling, 2=transient, 3=block, 4=logout-and-fail
		inFlight   atomic.Int32
		maxInFlt   atomic.Int32
		enteredBlk = make(chan struct{}, 1)
		releaseBlk = make(chan struct{})
	)
	var acct *fakeHGSyncAccount
	acct = &fakeHGSyncAccount{
		uploadErrFn: func(p hg.CloudProgress) error {
			cur := inFlight.Add(1)
			for {
				prev := maxInFlt.Load()
				if cur <= prev || maxInFlt.CompareAndSwap(prev, cur) {
					break
				}
			}
			defer inFlight.Add(-1)

			switch failMode.Load() {
			case 1:
				return hg.ErrReportCooling
			case 2:
				return errors.New("temporary network error")
			case 3:
				if p.Position == 10*time.Second {
					select {
					case enteredBlk <- struct{}{}:
					default:
					}
					<-releaseBlk
				}
				return nil
			case 4:
				_ = acct.Logout()
				return errors.New("session expired")
			default:
				return nil
			}
		},
	}
	acct.signedIn.Store(true)

	swap(t, &hgUploadEvery, 25*time.Millisecond)
	swap(t, &hgUploadRetryDelay, 25*time.Millisecond)
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	swap(t, &newHGAccount, func(hg.Service, string) hgAccount { return acct })
	c := startCore(t, Config{ConfigDir: t.TempDir()})

	adapter, err := c.mode(ModeHongguo)
	if err != nil {
		t.Fatal(err)
	}
	h := adapter.(*hongguoMode)

	waitForPos := func(want time.Duration, timeout time.Duration) {
		t.Helper()
		deadline := time.Now().Add(timeout)
		for time.Now().Before(deadline) {
			ups := acct.uploadList()
			if len(ups) > 0 && ups[len(ups)-1].Position == want {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for uploaded position %v; uploads=%+v", want, acct.uploadList())
	}

	// 1. flushPendingUploads requeues and reschedules when UploadCloudProgress hits ErrReportCooling.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300020", EpisodeIndex: 0, PositionSec: 5, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	// Inside hgUploadEvery: queued as pending.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300020", EpisodeIndex: 0, PositionSec: 20, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	failMode.Store(1)
	h.flushPendingUploads(context.Background())

	h.mu.Lock()
	_, stillPending := h.pendingUpload["7300020"]
	timerArmed := h.uploadTimer != nil
	busyAfterFlush := h.uploadBusy
	h.mu.Unlock()
	if !stillPending || !timerArmed || busyAfterFlush {
		t.Fatalf("after cooling flush: pending=%v timerArmed=%v busy=%v; want true, true, false", stillPending, timerArmed, busyAfterFlush)
	}
	failMode.Store(0)
	waitForPos(20*time.Second, 2*time.Second)

	// 2. flushPendingUploads requeues and reschedules on transient error and canceled context.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300020", EpisodeIndex: 0, PositionSec: 30, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	failMode.Store(2)
	h.flushPendingUploads(context.Background())
	failMode.Store(0)
	waitForPos(30*time.Second, 2*time.Second)

	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300020", EpisodeIndex: 0, PositionSec: 40, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	canceledCtx, cancel := context.WithCancel(context.Background())
	cancel()
	h.flushPendingUploads(canceledCtx)
	waitForPos(40*time.Second, 2*time.Second)

	// 3. Serialization with uploadBusy + urgent flag preservation across non-urgent tick.
	swap(t, &hgUploadEvery, 10*time.Second)
	h.mu.Lock()
	clear(h.lastUpload)
	h.mu.Unlock()

	failMode.Store(3)
	reportDone := make(chan error, 1)
	go func() {
		reportDone <- h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300020", EpisodeIndex: 0, PositionSec: 10, DurationSec: 90})
	}()
	select {
	case <-enteredBlk:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for in-flight upload to block")
	}

	// Queue an urgent flush report while uploadBusy is true, then overwrite with a non-urgent tick.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300020", EpisodeIndex: 0, PositionSec: 50, DurationSec: 90, Flush: true}); err != nil {
		t.Fatal(err)
	}
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300020", EpisodeIndex: 0, PositionSec: 55, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	h.mu.Lock()
	queued := h.pendingUpload["7300020"]
	h.mu.Unlock()
	if queued.progress.Position != 55*time.Second || !queued.urgent {
		t.Fatalf("queued pending = %+v, want pos=55s urgent=true", queued)
	}

	// Concurrent flushPendingUploads must NOT run UploadCloudProgress concurrently or steal pendingUpload.
	h.flushPendingUploads(context.Background())
	h.mu.Lock()
	stillQueued := h.pendingUpload["7300020"]
	h.mu.Unlock()
	if stillQueued.progress.Position != 55*time.Second || !stillQueued.urgent {
		t.Fatalf("flushPendingUploads stole pending while uploadBusy: %+v", stillQueued)
	}

	// Unblock first upload: pos=55s must upload immediately (well under 10s hgUploadEvery) because urgent was preserved.
	close(releaseBlk)
	if err := <-reportDone; err != nil {
		t.Fatal(err)
	}
	waitForPos(55*time.Second, 1*time.Second)
	if got := maxInFlt.Load(); got != 1 {
		t.Fatalf("max concurrent UploadCloudProgress = %d, want 1", got)
	}

	// 4. Logout mid-flush must NOT requeue stale progress or re-arm uploadTimer.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300020", EpisodeIndex: 0, PositionSec: 70, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	failMode.Store(4)
	h.flushPendingUploads(context.Background())
	h.mu.Lock()
	pendingLen := len(h.pendingUpload)
	timerAfterLogout := h.uploadTimer
	h.mu.Unlock()
	if pendingLen != 0 || timerAfterLogout != nil {
		t.Fatalf("after logout mid-flush: pendingLen=%d timer=%v; want 0, nil", pendingLen, timerAfterLogout)
	}
}

func TestHongguoBulkDeleteHistoryClearsRecentAndPreservesFavorites(t *testing.T) {
	cdn := fakeCDN(t)
	svc := &fakeHGMultiSeasonService{
		cdn: cdn.URL,
		seriesByID: map[string]hg.Series{
			"7300101": {ID: "7300101", Title: "追剧且看过", EpisodeCount: 10},
			"7300102": {ID: "7300102", Title: "仅看过未追剧", EpisodeCount: 10},
			"7300103": {ID: "7300103", Title: "离线历史剧", EpisodeCount: 10},
			"7300104": {ID: "7300104", Title: "离线追剧收藏", EpisodeCount: 10},
		},
		episodesByID: map[string][]hg.Episode{
			"7300101": {{ID: "ep-101-1", Index: 1, Duration: 90 * time.Second}},
			"7300102": {{ID: "ep-102-1", Index: 1, Duration: 90 * time.Second}},
			"7300103": {{ID: "ep-103-1", Index: 1, Duration: 90 * time.Second}},
			"7300104": {{ID: "ep-104-1", Index: 1, Duration: 90 * time.Second}},
		},
	}
	older := time.Now().Add(-10 * time.Minute)
	acct := &fakeHGSyncAccount{
		cloudHistory: []hg.CloudProgress{
			{Series: svc.seriesByID["7300101"], EpisodeID: "ep-101-1", EpisodeIndex: 1, Position: 30 * time.Second, Duration: 90 * time.Second, UpdatedAt: older},
			{Series: svc.seriesByID["7300102"], EpisodeID: "ep-102-1", EpisodeIndex: 1, Position: 45 * time.Second, Duration: 90 * time.Second, UpdatedAt: older},
		},
	}
	acct.signedIn.Store(true)

	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	swap(t, &newHGAccount, func(hg.Service, string) hgAccount { return acct })
	c := startCore(t, Config{ConfigDir: t.TempDir()})

	adapter, err := c.mode(ModeHongguo)
	if err != nil {
		t.Fatal(err)
	}
	h := adapter.(*hongguoMode)

	// Record watch history for two Hongguo series and favorite one of them; also add a Bili hub entry.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300101", EpisodeIndex: 0, PositionSec: 30, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300102", EpisodeIndex: 0, PositionSec: 45, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	if _, err := h.Interact(context.Background(), Interaction{Source: ModeHongguo, ID: "7300101", Action: "collect", On: true}); err != nil {
		t.Fatal(err)
	}
	call(t, c, "POST", "/api/v1/play/progress", ProgressReport{
		Card: MediaCard{Source: ModeBili, ID: "BV1bulktest", Title: "B站记录"}, PositionSec: 50, DurationSec: 300,
	}, nil)

	// 1. Bulk clear all (DELETE /api/v1/hub/history) clears Hongguo recent history, records HiddenAt,
	// preserves Hongguo favorites, and clears non-Hongguo hub items too.
	if code := call(t, c, "DELETE", "/api/v1/hub/history", nil, nil); code != http.StatusOK {
		t.Fatalf("DELETE /api/v1/hub/history HTTP %d", code)
	}
	if rec := h.hist.Recent(); len(rec) != 0 {
		t.Fatalf("hongguo recent after bulk clear = %+v, want empty", rec)
	}
	if !h.hist.IsFavorited("7300101") {
		t.Fatal("bulk clear dropped Hongguo favorite 7300101")
	}
	if _, ok := h.hist.HiddenAt("7300101"); !ok {
		t.Fatal("HiddenAt not recorded for 7300101 after bulk clear")
	}
	if _, ok := h.hist.HiddenAt("7300102"); !ok {
		t.Fatal("HiddenAt not recorded for 7300102 after bulk clear")
	}

	// Cloud history with older timestamps must NOT resurrect cleared entries when refreshing track=recent.
	var recentPage FeedPage
	if code := call(t, c, "GET", "/api/v1/modes/hongguo/feed?channel=track&filter=track%3Drecent", nil, &recentPage); code != http.StatusOK {
		t.Fatalf("hongguo track=recent HTTP %d", code)
	}
	if len(recentPage.Items) != 0 {
		t.Fatalf("cloud history resurrected cleared items: %+v", recentPage.Items)
	}
	var hubHist struct {
		Items []MediaCard `json:"items"`
	}
	if code := call(t, c, "GET", "/api/v1/hub/history", nil, &hubHist); code != http.StatusOK {
		t.Fatalf("GET /api/v1/hub/history HTTP %d", code)
	}
	if len(hubHist.Items) != 0 {
		t.Fatalf("hub/history after bulk clear = %+v, want empty", hubHist.Items)
	}

	// 2. Source-scoped bulk clear (DELETE /api/v1/hub/history?source=hongguo) works even when
	// ModeHongguo has not yet been lazily loaded in a fresh Core instance, leaving other sources intact.
	configDir := t.TempDir()
	profileDir := filepath.Join(configDir, "Douyin")
	seedStore, err := hg.NewHistoryStore(filepath.Join(profileDir, "hongguo-history.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := seedStore.RecordProgress(svc.seriesByID["7300103"], svc.episodesByID["7300103"][0], 20*time.Second); err != nil {
		t.Fatal(err)
	}
	if err := seedStore.RecordProgress(svc.seriesByID["7300104"], svc.episodesByID["7300104"][0], 35*time.Second); err != nil {
		t.Fatal(err)
	}
	if _, err := seedStore.ToggleFavorite(svc.seriesByID["7300104"]); err != nil {
		t.Fatal(err)
	}
	if err := seedStore.Flush(); err != nil {
		t.Fatal(err)
	}

	c2, err := Start(t.TempDir(), t.TempDir(), Config{ConfigDir: configDir})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(c2.Stop)

	call(t, c2, "POST", "/api/v1/play/progress", ProgressReport{
		Card: MediaCard{Source: ModeBili, ID: "BV1keepme", Title: "保留的B站记录"}, PositionSec: 80, DurationSec: 300,
	}, nil)
	if l := c2.lazyModeOf(ModeHongguo); l != nil && l.loaded() != nil {
		t.Fatal("expected ModeHongguo to be unloaded before source-scoped bulk clear")
	}

	if code := call(t, c2, "DELETE", "/api/v1/hub/history?source=hongguo", nil, nil); code != http.StatusOK {
		t.Fatalf("DELETE /api/v1/hub/history?source=hongguo HTTP %d", code)
	}

	reopened, err := hg.NewHistoryStore(filepath.Join(profileDir, "hongguo-history.json"))
	if err != nil {
		t.Fatal(err)
	}
	if rec := reopened.Recent(); len(rec) != 0 {
		t.Fatalf("reopened hongguo recent after source-scoped clear = %+v, want empty", rec)
	}
	if !reopened.IsFavorited("7300104") {
		t.Fatal("source-scoped clear dropped Hongguo favorite 7300104")
	}
	if _, ok := reopened.HiddenAt("7300103"); !ok {
		t.Fatal("HiddenAt not persisted for 7300103")
	}
	if _, ok := reopened.HiddenAt("7300104"); !ok {
		t.Fatal("HiddenAt not persisted for 7300104")
	}

	hubHist.Items = nil
	if code := call(t, c2, "GET", "/api/v1/hub/history", nil, &hubHist); code != http.StatusOK {
		t.Fatalf("GET /api/v1/hub/history on c2 HTTP %d", code)
	}
	if len(hubHist.Items) != 1 || hubHist.Items[0].Source != ModeBili || hubHist.Items[0].ID != "BV1keepme" {
		t.Fatalf("hub/history after hongguo-only clear = %+v, want only BV1keepme", hubHist.Items)
	}
}

func TestHongguoDeleteAndClearHistoryPurgeQueuedAndInFlightPendingUploads(t *testing.T) {
	cdn := fakeCDN(t)
	svc := &fakeHGMultiSeasonService{
		cdn: cdn.URL,
		seriesByID: map[string]hg.Series{
			"7300201": {ID: "7300201", Title: "删除测试剧A", EpisodeCount: 10},
			"7300202": {ID: "7300202", Title: "删除测试剧B", EpisodeCount: 10},
		},
		episodesByID: map[string][]hg.Episode{
			"7300201": {{ID: "ep-a1", Index: 1, Duration: 90 * time.Second}},
			"7300202": {{ID: "ep-b1", Index: 1, Duration: 90 * time.Second}},
		},
	}

	var (
		hookMu   sync.Mutex
		onUpload func(hg.CloudProgress) error
	)
	acct := &fakeHGSyncAccount{
		uploadErrFn: func(p hg.CloudProgress) error {
			hookMu.Lock()
			fn := onUpload
			hookMu.Unlock()
			if fn != nil {
				return fn(p)
			}
			return nil
		},
	}
	acct.signedIn.Store(true)

	swap(t, &hgUploadEvery, 10*time.Second)
	swap(t, &hgUploadRetryDelay, 10*time.Second)
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	swap(t, &newHGAccount, func(hg.Service, string) hgAccount { return acct })
	c := startCore(t, Config{ConfigDir: t.TempDir()})

	adapter, err := c.mode(ModeHongguo)
	if err != nil {
		t.Fatal(err)
	}
	h := adapter.(*hongguoMode)

	// 1. RemoveHistory purges queued pendingUpload and stops/nils uploadTimer when empty.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300201", EpisodeIndex: 0, PositionSec: 10, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300201", EpisodeIndex: 0, PositionSec: 25, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	if err := h.RemoveHistory("7300201"); err != nil {
		t.Fatal(err)
	}
	h.mu.Lock()
	_, hasA := h.pendingUpload["7300201"]
	timerAfterRemove := h.uploadTimer
	h.mu.Unlock()
	if hasA || timerAfterRemove != nil {
		t.Fatalf("after RemoveHistory(A): hasA=%v timer=%v; want false, nil", hasA, timerAfterRemove)
	}

	// 2. RemoveHistory(A) while B is also queued only purges A and preserves B + uploadTimer.
	h.mu.Lock()
	clear(h.lastUpload)
	h.mu.Unlock()
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300201", EpisodeIndex: 0, PositionSec: 12, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300202", EpisodeIndex: 0, PositionSec: 14, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	// Queue throttled updates for both A and B.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300201", EpisodeIndex: 0, PositionSec: 22, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300202", EpisodeIndex: 0, PositionSec: 24, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	if err := h.RemoveHistory("7300201"); err != nil {
		t.Fatal(err)
	}
	h.mu.Lock()
	_, hasA = h.pendingUpload["7300201"]
	_, hasB := h.pendingUpload["7300202"]
	timerWithB := h.uploadTimer
	h.mu.Unlock()
	if hasA || !hasB || timerWithB == nil {
		t.Fatalf("after RemoveHistory(A) with B queued: hasA=%v hasB=%v timer=%v; want false, true, non-nil", hasA, hasB, timerWithB)
	}

	// 3. ClearHistory purges all pendingUpload, stops/nils uploadTimer, and preserves favorites.
	if _, err := h.Interact(context.Background(), Interaction{Source: ModeHongguo, ID: "7300202", Action: "collect", On: true}); err != nil {
		t.Fatal(err)
	}
	if err := h.ClearHistory(); err != nil {
		t.Fatal(err)
	}
	h.mu.Lock()
	pendingAfterClear := len(h.pendingUpload)
	timerAfterClear := h.uploadTimer
	h.mu.Unlock()
	if pendingAfterClear != 0 || timerAfterClear != nil {
		t.Fatalf("after ClearHistory: pending=%d timer=%v; want 0, nil", pendingAfterClear, timerAfterClear)
	}
	if !h.hist.IsFavorited("7300202") {
		t.Fatal("ClearHistory dropped favorite 7300202")
	}

	// 4. In-flight Report failure after mid-flight RemoveHistory must NOT requeue or re-arm timer.
	h.mu.Lock()
	clear(h.lastUpload)
	h.mu.Unlock()
	entered := make(chan struct{}, 1)
	release := make(chan struct{})
	hookMu.Lock()
	onUpload = func(hg.CloudProgress) error {
		select {
		case entered <- struct{}{}:
		default:
		}
		<-release
		return errors.New("network blip")
	}
	hookMu.Unlock()

	repErrCh := make(chan error, 1)
	go func() {
		repErrCh <- h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300201", EpisodeIndex: 0, PositionSec: 35, DurationSec: 90})
	}()
	select {
	case <-entered:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for in-flight Report upload")
	}
	if err := h.RemoveHistory("7300201"); err != nil {
		t.Fatal(err)
	}
	close(release)
	if err := <-repErrCh; err == nil {
		t.Fatal("expected in-flight Report to return upload error")
	}
	h.mu.Lock()
	pendingAfterInFlight := len(h.pendingUpload)
	timerAfterInFlight := h.uploadTimer
	h.mu.Unlock()
	if pendingAfterInFlight != 0 || timerAfterInFlight != nil {
		t.Fatalf("after mid-flight RemoveHistory: pending=%d timer=%v; want 0, nil", pendingAfterInFlight, timerAfterInFlight)
	}

	// 5. In-flight flushPendingUploads batch with mid-flight ClearHistory: failed item is not
	// requeued, remaining batch items are skipped before UploadCloudProgress, and timer stays nil.
	hookMu.Lock()
	onUpload = nil
	hookMu.Unlock()
	h.mu.Lock()
	clear(h.lastUpload)
	h.mu.Unlock()
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300201", EpisodeIndex: 0, PositionSec: 10, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300202", EpisodeIndex: 0, PositionSec: 10, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	// Queue throttled updates for both A and B.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300201", EpisodeIndex: 0, PositionSec: 40, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300202", EpisodeIndex: 0, PositionSec: 50, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}

	flushEntered := make(chan struct{}, 1)
	flushRelease := make(chan struct{})
	var flushUploadAttempts atomic.Int32
	hookMu.Lock()
	onUpload = func(hg.CloudProgress) error {
		if flushUploadAttempts.Add(1) == 1 {
			select {
			case flushEntered <- struct{}{}:
			default:
			}
			<-flushRelease
			return hg.ErrReportCooling
		}
		return nil
	}
	hookMu.Unlock()

	flushDone := make(chan struct{})
	go func() {
		defer close(flushDone)
		h.flushPendingUploads(context.Background())
	}()
	select {
	case <-flushEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for flushPendingUploads to start first item")
	}
	if err := h.ClearHistory(); err != nil {
		t.Fatal(err)
	}
	close(flushRelease)
	<-flushDone

	if attempts := flushUploadAttempts.Load(); attempts != 1 {
		t.Fatalf("flushPendingUploads attempted %d uploads after ClearHistory, want 1 (second item skipped)", attempts)
	}
	h.mu.Lock()
	pendingAfterFlush := len(h.pendingUpload)
	timerAfterFlush := h.uploadTimer
	h.mu.Unlock()
	if pendingAfterFlush != 0 || timerAfterFlush != nil {
		t.Fatalf("after mid-flush ClearHistory: pending=%d timer=%v; want 0, nil", pendingAfterFlush, timerAfterFlush)
	}

	// 6. In-flight drainPendingUploads failure after mid-flight RemoveHistory must NOT requeue or re-arm timer.
	hookMu.Lock()
	onUpload = nil
	hookMu.Unlock()
	h.mu.Lock()
	clear(h.lastUpload)
	h.mu.Unlock()
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300201", EpisodeIndex: 0, PositionSec: 15, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	// Put an urgent pending entry ready for immediate drainPendingUploads pick.
	h.mu.Lock()
	h.pendingUpload["7300201"] = hgPendingProgress{
		progress: hg.CloudProgress{
			Series: svc.seriesByID["7300201"], EpisodeID: "ep-a1", EpisodeIndex: 1,
			Position: 60 * time.Second, Duration: 90 * time.Second, UpdatedAt: time.Now(),
		},
		urgent: true,
	}
	h.mu.Unlock()
	drainEntered := make(chan struct{}, 1)
	drainRelease := make(chan struct{})
	hookMu.Lock()
	onUpload = func(hg.CloudProgress) error {
		select {
		case drainEntered <- struct{}{}:
		default:
		}
		<-drainRelease
		return errors.New("drain upload failed")
	}
	hookMu.Unlock()
	drainDone := make(chan struct{})
	go func() {
		defer close(drainDone)
		h.drainPendingUploads()
	}()
	select {
	case <-drainEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for drainPendingUploads to start")
	}
	if err := h.RemoveHistory("7300201"); err != nil {
		t.Fatal(err)
	}
	close(drainRelease)
	<-drainDone
	h.mu.Lock()
	pendingAfterDrain := len(h.pendingUpload)
	timerAfterDrain := h.uploadTimer
	h.mu.Unlock()
	if pendingAfterDrain != 0 || timerAfterDrain != nil {
		t.Fatalf("after mid-drain RemoveHistory: pending=%d timer=%v; want 0, nil", pendingAfterDrain, timerAfterDrain)
	}

	// 7. Pre-delete cloud history must NOT resurrect cleared series on subsequent syncCloudHistory.
	acct.mu.Lock()
	acct.cloudHistory = []hg.CloudProgress{
		{Series: svc.seriesByID["7300201"], EpisodeID: "ep-a1", EpisodeIndex: 1, Position: 40 * time.Second, UpdatedAt: time.Now().Add(-time.Minute)},
		{Series: svc.seriesByID["7300202"], EpisodeID: "ep-b1", EpisodeIndex: 1, Position: 50 * time.Second, UpdatedAt: time.Now().Add(-time.Minute)},
	}
	acct.mu.Unlock()
	if err := h.syncCloudHistory(context.Background(), true); err != nil {
		t.Fatal(err)
	}
	if rec := h.hist.Recent(); len(rec) != 0 {
		t.Fatalf("deleted series resurrected after syncCloudHistory: %+v", rec)
	}
}

func TestHongguoNonUrgentReportPreservesUrgentFlushScheduleInDrainWindow(t *testing.T) {
	cdn := fakeCDN(t)
	svc := &fakeHGMultiSeasonService{
		cdn: cdn.URL,
		seriesByID: map[string]hg.Series{
			"7300301": {ID: "7300301", Title: "紧急刷新剧A", EpisodeCount: 10},
			"7300302": {ID: "7300302", Title: "常规上报剧B", EpisodeCount: 10},
		},
		episodesByID: map[string][]hg.Episode{
			"7300301": {{ID: "ep-a1", Index: 1, Duration: 90 * time.Second}},
			"7300302": {{ID: "ep-b1", Index: 1, Duration: 90 * time.Second}},
		},
	}
	acct := &fakeHGSyncAccount{}
	acct.signedIn.Store(true)

	// Long throttle/retry bounds: if urgent flush regresses to throttle wait, the 1s wait will fail deterministically.
	swap(t, &hgUploadEvery, 10*time.Second)
	swap(t, &hgUploadRetryDelay, 10*time.Second)
	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	swap(t, &newHGAccount, func(hg.Service, string) hgAccount { return acct })
	c := startCore(t, Config{ConfigDir: t.TempDir()})

	adapter, err := c.mode(ModeHongguo)
	if err != nil {
		t.Fatal(err)
	}
	h := adapter.(*hongguoMode)

	waitForUpload := func(seriesID string, want time.Duration, timeout time.Duration) {
		t.Helper()
		deadline := time.Now().Add(timeout)
		for time.Now().Before(deadline) {
			for _, u := range acct.uploadList() {
				if u.Series.ID == seriesID && u.Position == want {
					return
				}
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for %s @ %v; uploads=%+v", seriesID, want, acct.uploadList())
	}

	// 1. Same-series non-urgent tick in the 10ms post-upload drain window (uploadBusy=false, throttled=true, prev.urgent=true).
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300301", EpisodeIndex: 0, PositionSec: 10, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	// Simulate the exact post-upload 10ms drain window: uploadBusy is false, lastUpload is recent,
	// and an urgent pending item awaits the 10ms drain timer.
	h.mu.Lock()
	h.pendingUpload["7300301"] = hgPendingProgress{
		progress: hg.CloudProgress{
			Series: svc.seriesByID["7300301"], EpisodeID: "ep-a1", EpisodeIndex: 1,
			Position: 50 * time.Second, Duration: 90 * time.Second, UpdatedAt: time.Now(),
		},
		urgent: true,
	}
	h.mu.Unlock()

	// Non-urgent Report arrives before the 10ms drain fires; must preserve urgent 10ms schedule, not stall 10s.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300301", EpisodeIndex: 0, PositionSec: 55, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	waitForUpload("7300301", 55*time.Second, 1*time.Second)

	// 2. Cross-series non-urgent throttled tick must also NOT overwrite another series's urgent 10ms drain timer.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300302", EpisodeIndex: 0, PositionSec: 10, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	h.mu.Lock()
	h.pendingUpload["7300301"] = hgPendingProgress{
		progress: hg.CloudProgress{
			Series: svc.seriesByID["7300301"], EpisodeID: "ep-a1", EpisodeIndex: 1,
			Position: 70 * time.Second, Duration: 90 * time.Second, UpdatedAt: time.Now(),
		},
		urgent: true,
	}
	h.mu.Unlock()

	// Non-urgent throttled report for series B arrives during A's drain window.
	if err := h.Report(context.Background(), ProgressReport{Source: ModeHongguo, ID: "7300302", EpisodeIndex: 0, PositionSec: 20, DurationSec: 90}); err != nil {
		t.Fatal(err)
	}
	// Urgent series A must still drain promptly (well under 10s), while non-urgent series B stays throttled.
	waitForUpload("7300301", 70*time.Second, 1*time.Second)
	for _, u := range acct.uploadList() {
		if u.Series.ID == "7300302" && u.Position == 20*time.Second {
			t.Fatalf("throttled non-urgent series B was uploaded prematurely: %+v", acct.uploadList())
		}
	}
}

func TestHongguoLogoutGuardsStaleCloudSyncWritesAndEmptyFavoriteID(t *testing.T) {
	cdn := fakeCDN(t)
	svc := &fakeHGMultiSeasonService{
		cdn: cdn.URL,
		seriesByID: map[string]hg.Series{
			"old-series": {ID: "old-series", Title: "旧账号剧", EpisodeCount: 20},
			"new-series": {ID: "new-series", Title: "新账号剧", EpisodeCount: 20},
		},
		episodesByID: map[string][]hg.Episode{
			"old-series": {{ID: "old-ep1", Index: 1, Duration: 90 * time.Second}},
			"new-series": {{ID: "new-ep1", Index: 1, Duration: 90 * time.Second}},
		},
	}
	acct := &fakeHGSyncAccount{}
	acct.signedIn.Store(true)

	swap(t, &newHGService, func(hg.Config) (hg.Service, error) { return svc, nil })
	swap(t, &newHGAccount, func(hg.Service, string) hgAccount { return acct })
	c := startCore(t, Config{ConfigDir: t.TempDir()})

	adapter, err := c.mode(ModeHongguo)
	if err != nil {
		t.Fatal(err)
	}
	h := adapter.(*hongguoMode)

	// 1. In-flight syncCloudHistory across Logout + re-login must NOT merge stale history or set cloudSyncedAt.
	histEntered := make(chan struct{}, 1)
	histRelease := make(chan struct{})
	acct.mu.Lock()
	acct.historyFn = func() ([]hg.CloudProgress, error) {
		select {
		case histEntered <- struct{}{}:
		default:
		}
		<-histRelease
		return []hg.CloudProgress{{
			Series:       hg.Series{ID: "old-series", Title: "旧账号剧", EpisodeCount: 20},
			EpisodeID:    "old-ep1",
			EpisodeIndex: 1,
			Position:     33 * time.Second,
			Duration:     90 * time.Second,
			UpdatedAt:    time.Now(),
		}}, nil
	}
	acct.mu.Unlock()

	staleHistDone := make(chan error, 1)
	go func() {
		staleHistDone <- h.syncCloudHistory(context.Background(), true)
	}()
	select {
	case <-histEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for in-flight syncCloudHistory")
	}

	// Logout account 1 and re-login as account 2 while account 1's CloudHistory is still in flight.
	if err := h.Logout(context.Background()); err != nil {
		t.Fatal(err)
	}
	acct.mu.Lock()
	acct.historyFn = nil
	acct.cloudHistory = []hg.CloudProgress{{
		Series:       hg.Series{ID: "new-series", Title: "新账号剧", EpisodeCount: 20},
		EpisodeID:    "new-ep1",
		EpisodeIndex: 1,
		Position:     18 * time.Second,
		Duration:     90 * time.Second,
		UpdatedAt:    time.Now(),
	}}
	acct.mu.Unlock()
	acct.signedIn.Store(true)

	close(histRelease)
	if err := <-staleHistDone; err != nil {
		t.Fatalf("stale syncCloudHistory err = %v", err)
	}

	h.mu.Lock()
	syncedAtAfterStale := h.cloudSyncedAt
	h.mu.Unlock()
	if !syncedAtAfterStale.IsZero() {
		t.Fatalf("stale syncCloudHistory overwrote cloudSyncedAt = %v, want zero", syncedAtAfterStale)
	}
	if _, ok := h.hist.Get("old-series"); ok {
		t.Fatal("stale syncCloudHistory merged old account history after Logout")
	}

	// Non-forced syncCloudHistory for account 2 must run immediately (not suppressed by stale cloudSyncedAt).
	if err := h.syncCloudHistory(context.Background(), false); err != nil {
		t.Fatalf("account 2 syncCloudHistory err = %v", err)
	}
	if e, ok := h.hist.Get("new-series"); !ok || e.Position != 18*time.Second {
		t.Fatalf("account 2 history not synced: %+v, ok=%v", e, ok)
	}

	// 2. In-flight syncCloudFavorites across Logout + re-login must NOT contaminate cloudFavs,
	// and syncCloudFavorites must skip empty Series.ID.
	favEntered := make(chan struct{}, 1)
	favRelease := make(chan struct{})
	acct.mu.Lock()
	acct.favsFn = func() ([]hg.CloudFavorite, error) {
		select {
		case favEntered <- struct{}{}:
		default:
		}
		<-favRelease
		return []hg.CloudFavorite{{Series: hg.Series{ID: "old-fav", Title: "旧追剧"}}}, nil
	}
	acct.mu.Unlock()

	staleFavDone := make(chan error, 1)
	go func() {
		staleFavDone <- h.syncCloudFavorites(context.Background())
	}()
	select {
	case <-favEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for in-flight syncCloudFavorites")
	}

	if err := h.Logout(context.Background()); err != nil {
		t.Fatal(err)
	}
	acct.mu.Lock()
	acct.favsFn = nil
	acct.cloudFavs = []hg.CloudFavorite{
		{Series: hg.Series{ID: "", Title: "空ID脏数据"}},
		{Series: hg.Series{ID: "new-fav", Title: "新账号追剧"}},
	}
	acct.mu.Unlock()
	acct.signedIn.Store(true)

	close(favRelease)
	if err := <-staleFavDone; err != nil {
		t.Fatalf("stale syncCloudFavorites err = %v", err)
	}
	if h.isFavorited("old-fav") {
		t.Fatal("stale syncCloudFavorites leaked old-fav into new session")
	}

	if err := h.syncCloudFavorites(context.Background()); err != nil {
		t.Fatalf("account 2 syncCloudFavorites err = %v", err)
	}
	if !h.isFavorited("new-fav") {
		t.Fatal("account 2 syncCloudFavorites missing new-fav")
	}
	h.mu.Lock()
	_, hasEmptyFav := h.cloudFavs[""]
	h.mu.Unlock()
	if hasEmptyFav {
		t.Fatal("syncCloudFavorites stored empty Series.ID in cloudFavs")
	}

	// 3. In-flight trackFavorites across Logout + re-login must NOT contaminate cloudFavs or return old cloud items.
	trackEntered := make(chan struct{}, 1)
	trackRelease := make(chan struct{})
	acct.mu.Lock()
	acct.favsFn = func() ([]hg.CloudFavorite, error) {
		select {
		case trackEntered <- struct{}{}:
		default:
		}
		<-trackRelease
		return []hg.CloudFavorite{{Series: hg.Series{ID: "old-track-fav", Title: "旧追剧列表"}}}, nil
	}
	acct.mu.Unlock()

	type trackRes struct {
		cards []MediaCard
		err   error
	}
	staleTrackDone := make(chan trackRes, 1)
	go func() {
		cards, _, err := h.trackFavorites(context.Background(), true, "")
		staleTrackDone <- trackRes{cards: cards, err: err}
	}()
	select {
	case <-trackEntered:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for in-flight trackFavorites")
	}

	if err := h.Logout(context.Background()); err != nil {
		t.Fatal(err)
	}
	acct.mu.Lock()
	acct.favsFn = nil
	acct.mu.Unlock()
	acct.signedIn.Store(true)

	close(trackRelease)
	res := <-staleTrackDone
	if res.err != nil {
		t.Fatalf("stale trackFavorites err = %v", res.err)
	}
	if h.isFavorited("old-track-fav") {
		t.Fatal("stale trackFavorites leaked old-track-fav into new session")
	}
	for _, card := range res.cards {
		if card.ID == "old-track-fav" {
			t.Fatalf("stale trackFavorites returned logged-out account card: %+v", card)
		}
	}
}

type hgDiscoverService struct {
	hg.Service
	channels *[]string
}

func (s hgDiscoverService) Discover(_ context.Context, channel, cursor string) (hg.Page[hg.Series], error) {
	*s.channels = append(*s.channels, channel)
	return hg.Page[hg.Series]{Items: []hg.Series{{ID: "s1", Title: channel + "剧"}}, Cursor: "c2", HasMore: true}, nil
}

// 刷剧保留手机端原有的滑动频道 ID，推荐用独立 ID 展示同一数据源的海报。
func TestHongguoChannelsBingeSwipesAndRecommendShowsPosters(t *testing.T) {
	var asked []string
	h := hongguoMode{svc: hgDiscoverService{channels: &asked}}
	tabs, err := h.Channels(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	for _, tab := range tabs {
		got = append(got, tab.ID+"|"+tab.Title+"|"+tab.Kind)
	}
	want := []string{"recommend|刷剧|short_feed", "discover|推荐|grid", "live_action|真人剧|grid", "comic|漫剧|grid", "rank|榜单|grid", "track|追剧|mine"}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("Channels = %v, want %v", got, want)
	}
	for _, ch := range []string{hgChRecommend, hgChDiscover} {
		page, err := h.Feed(t.Context(), FeedQuery{Channel: ch})
		if err != nil || len(page.Items) != 1 || page.Items[0].ID != "s1" || page.NextCursor != "c2" || !page.HasMore {
			t.Fatalf("Feed(%s) = %+v, %v", ch, page, err)
		}
	}
	if fmt.Sprint(asked) != "[推荐 推荐]" {
		t.Fatalf("Discover channels = %v, want both from 推荐", asked)
	}
}
