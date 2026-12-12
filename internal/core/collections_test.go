package core

import (
	"context"
	"fmt"
	"net/url"
	"slices"
	"testing"
	"time"

	"douyin/internal/bili"
	"douyin/internal/dy"
	"douyin/internal/hub"
)

type mixAPI struct {
	fakeDYAPI
	cdn string
}

func (a *mixAPI) CollectedMixes() dy.Pager[dy.CollectedMix] {
	page := 0
	return func() ([]dy.CollectedMix, error) {
		page++
		if page > 2 {
			return nil, nil
		}
		return []dy.CollectedMix{{Mix: dy.Mix{ID: fmt.Sprint(page), Name: "短剧", Updated: 3}, Author: "演员", Cover: "https://example.org/poster"}}, nil
	}
}

func (a *mixAPI) MixVideos(id string) dy.Pager[dy.Video] {
	var vs []dy.Video
	for i := 1; i <= 3; i++ {
		vs = append(vs, dy.Video{ID: id + fmt.Sprint(i), Desc: fmt.Sprintf("片段%d", i), Mix: dy.Mix{ID: id, Name: "短剧", Episode: i, Updated: 3}, PlayURL: fmt.Sprintf("%s/ok/%d.mp4", a.cdn, i)})
	}
	return slicePager([][]dy.Video{{vs[2], vs[1]}, {vs[1], vs[0]}}, nil)
}

func TestDouyinMineCollectionPlayback(t *testing.T) {
	c := startCore(t, Config{})
	m := newTestDYMode(t, &mixAPI{cdn: fakeCDN(t).URL}, true)
	c.modes[ModeDouyin].a = m
	const path = "/api/v1/modes/douyin/feed?channel=mine&filter=tab%3Dmix"
	var p FeedPage
	call(t, c, "GET", path, nil, &p)
	if len(p.Filters) != 1 || !slices.ContainsFunc(p.Filters[0].Options, func(o FilterOption) bool { return o.Value == "mix" && o.Label == "合集" }) {
		t.Fatalf("mix filter: %+v", p.Filters)
	}
	if len(p.Items) != 1 || p.Items[0].ID != "mix:1" || p.Items[0].Badge != "合集 · 更新至3集" || p.Items[0].Author != "演员" || p.Items[0].Cover == "" || !p.HasMore {
		t.Fatalf("mix page: %+v", p)
	}
	var second FeedPage
	call(t, c, "GET", path+"&cursor="+url.QueryEscape(p.NextCursor), nil, &second)
	if len(second.Items) != 1 || second.Items[0].ID != "mix:2" {
		t.Fatalf("second: %+v", second)
	}
	checkCollectionPlayback(t, c, second.Items[0], []string{"21", "22", "23"})
	var d Detail
	call(t, c, "GET", "/api/v1/modes/douyin/detail?id=23", nil, &d)
	if d.Card.ID != "mix:2" || len(d.Routes) != 1 || len(d.Routes[0].Episodes) != 3 {
		t.Fatalf("single video detail: %+v", d)
	}
	s, _ := playAndFetch(t, c, PlayRequest{Source: ModeDouyin, ID: "23"})
	if len(s.Routes) != 1 || s.Routes[0].ID != "mix:2" {
		t.Fatalf("single video: %+v", s.Routes)
	}
	s, body := playAndFetch(t, c, PlayRequest{Source: ModeDouyin, ID: "23", RouteID: s.Routes[0].ID})
	if s.CurrentEpisodeIndex != 2 || len(s.Episodes) != 3 || body != "FAKE-VIDEO:/ok/3.mp4" {
		t.Fatalf("play from current: %+v %q", s.Episodes, body)
	}
}

type collectionBili struct{ fakeBili }

func (*collectionBili) LoggedIn() bool { return true }
func (*collectionBili) History(context.Context, bili.HistoryCursor) (bili.HistoryPage, error) {
	return bili.HistoryPage{}, nil
}
func (*collectionBili) WatchLater(context.Context) ([]bili.Video, error)            { return nil, nil }
func (*collectionBili) FavFolders(context.Context, int64) ([]bili.FavFolder, error) { return nil, nil }
func (*collectionBili) VideoRelation(context.Context, string) (bili.VideoRelation, error) {
	return bili.VideoRelation{}, nil
}
func (*collectionBili) AuthorRelation(context.Context, int64) (bool, error) { return false, nil }
func (*collectionBili) CollectedFolders(context.Context) ([]bili.Collection, error) {
	return []bili.Collection{{ID: 42, Season: true, Title: "系列", Count: 3, Owner: bili.Author{Name: "UP"}}, {ID: 42, Title: "订阅"}}, nil
}
func (*collectionBili) CollectionVideos(_ context.Context, f bili.Collection) (bili.Collection, []bili.Video, error) {
	if f.ID != 42 {
		return f, nil, fmt.Errorf("wrong collection: %+v", f)
	}
	if !f.Season {
		return f, []bili.Video{{AID: 1, BVID: "BV1"}, {AID: 2, BVID: "BV2"}}, nil
	}
	f.Title = "系列"
	return f, []bili.Video{{AID: 1, BVID: "BV1", Title: "第一集"}, {AID: 2, BVID: "BV2", Title: "第二集"}, {AID: 3, BVID: "BV3", Title: "第三集"}}, nil
}
func (a *collectionBili) PlayURL(_ context.Context, bv string, cid int64, _ int) (bili.Playback, error) {
	if cid != 11 {
		return bili.Playback{}, fmt.Errorf("played P2 instead of P1 for %s", bv)
	}
	return bili.Playback{URL: a.cdn + "/ok/" + bv[2:] + ".mp4", CID: cid}, nil
}

func TestBiliMineCollectionPlayback(t *testing.T) {
	a := &collectionBili{fakeBili{cdn: fakeCDN(t).URL}}
	swap(t, &newBiliService, func(bili.Config) tvBiliService { return a })
	c := startCore(t, Config{})
	var p FeedPage
	call(t, c, "GET", "/api/v1/modes/bili/feed?channel=mine", nil, &p)
	if len(p.Shelves) != 2 || p.Shelves[1].Title != "收藏的合集与订阅" {
		t.Fatalf("mine: %+v", p)
	}
	cards := p.Shelves[1].Items
	if len(cards) != 2 || cards[0].ID != "ugc_season:42" || cards[1].ID != "fav_folder:42" || cards[0].Author != "UP" || cards[0].TotalEpisodes != 3 {
		t.Fatalf("cards: %+v", cards)
	}
	checkCollectionPlayback(t, c, cards[0], []string{"BV1", "BV2", "BV3"})
	checkCollectionPlayback(t, c, cards[1], []string{"BV1", "BV2"})
}

func checkCollectionPlayback(t *testing.T, c *Core, card MediaCard, ids []string) {
	t.Helper()
	path := "/api/v1/modes/" + string(card.Source) + "/detail?id=" + card.ID
	var d Detail
	call(t, c, "GET", path, nil, &d)
	if d.Card.ID != card.ID || len(d.Routes) != 1 || len(d.Routes[0].Episodes) != len(ids) {
		t.Fatalf("detail: %+v", d)
	}
	for i, id := range ids {
		ep := d.Routes[0].Episodes[i]
		if ep.ID != id || ep.Index != i {
			t.Fatalf("episode %d: %+v", i, ep)
		}
		req := PlayRequest{Source: card.Source, ID: card.ID}
		if i > 0 {
			req.RouteID = d.Routes[0].ID
			req.EpisodeIndex = i
			req.EpisodeID = id
		}
		s, body := playAndFetch(t, c, req)
		if s.ID != card.ID || s.CurrentEpisodeIndex != i || len(s.Episodes) != len(ids) || s.Episodes[i].ID != id || body != fmt.Sprintf("FAKE-VIDEO:/ok/%d.mp4", i+1) {
			t.Fatalf("play %s: %d %+v %q", id, s.CurrentEpisodeIndex, s.Episodes, body)
		}
	}
	c.env.hub.Record(hub.Item{Source: hubSource(card.Source), ID: card.ID, Ref: d.Routes[0].Episodes[1].Ref, Episode: 2, Progress: 19 * time.Second, WatchedAt: time.Now()})
	var resume Detail
	call(t, c, "GET", path, nil, &resume)
	if resume.ResumeEpisodeIndex != 1 || resume.ResumePositionSec != 19 {
		t.Fatalf("resume: %+v", resume)
	}
}
