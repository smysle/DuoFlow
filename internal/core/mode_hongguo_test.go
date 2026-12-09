package core

import (
	"context"
	"errors"
	"net/http"
	"testing"
	"time"

	"douyin/internal/hg"
)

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
	return hg.Playback{
		EpisodeID: epID,
		Duration:  90 * time.Second,
		Streams: []hg.Stream{
			{Definition: "720p", Codec: "h264", URL: f.cdn + "/ok/hg-" + epID + ".mp4", Width: 720, Height: 1280},
		},
	}, nil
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
