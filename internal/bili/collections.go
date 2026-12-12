package bili

import (
	"context"
	"encoding/json"
	"errors"
	"strconv"
	"strings"
)

type rawCollection struct {
	ID       flexInt64 `json:"id"`
	SeasonID flexInt64 `json:"season_id"`
	Type     flexInt64 `json:"type"`
	Title    string    `json:"title"`
	Cover    string    `json:"cover"`
	Count    flexInt64 `json:"media_count"`
	Upper    struct {
		MID  flexInt64 `json:"mid"`
		Name string    `json:"name"`
	} `json:"upper"`
}

func (r rawCollection) collection() Collection {
	c := Collection{ID: int64(r.ID), Season: r.Type == 21 || r.SeasonID > 0,
		Title: cleanHTMLText(r.Title), Cover: NormalizeImageURL(r.Cover), Count: int(r.Count),
		Owner: Author{MID: int64(r.Upper.MID), Name: strings.TrimSpace(r.Upper.Name)}}
	if r.SeasonID > 0 {
		c.ID = int64(r.SeasonID)
	}
	return c
}

func (c *Client) CollectedFolders(ctx context.Context) ([]Collection, error) {
	if err := c.requireLogin(); err != nil {
		return nil, err
	}
	mid, err := c.signedInMID(ctx)
	if err != nil {
		return nil, err
	}
	params := map[string]string{"up_mid": strconv.FormatInt(mid, 10), "ps": "20", "platform": "web"}
	var out []Collection
	type key struct {
		id     int64
		season bool
	}
	seen := make(map[key]bool)
	for page := 1; ; page++ {
		params["pn"] = itoa(page)
		data, _, err := c.getAPI(ctx, "/x/v3/fav/folder/collected/list", params, false, defaultReferer)
		if err != nil {
			return nil, err
		}
		var p struct {
			List    []rawCollection `json:"list"`
			Count   flexInt64       `json:"count"`
			HasMore *flexBool       `json:"has_more"`
		}
		if err := json.Unmarshal(data, &p); err != nil {
			return nil, err
		}
		before := len(out)
		for _, raw := range p.List {
			f := raw.collection()
			k := key{f.ID, f.Season}
			if f.ID > 0 && !seen[k] {
				out = append(out, f)
				seen[k] = true
			}
		}
		more := len(out) < int(p.Count)
		if p.HasMore != nil {
			more = bool(*p.HasMore)
		}
		if len(out) == before || !more {
			return out, nil
		}
	}
}

func (c *Client) collectionPage(ctx context.Context, f Collection, mid int64, page int) (favPage, error) {
	params := map[string]string{"pn": itoa(page), "ps": "20", "platform": "web"}
	path := "/x/v3/fav/resource/list"
	if f.Season {
		path = "/x/space/fav/season/list"
		params["season_id"] = strconv.FormatInt(f.ID, 10)
		params["mid"] = strconv.FormatInt(mid, 10)
	} else {
		params["media_id"] = strconv.FormatInt(f.ID, 10)
	}
	data, _, err := c.getAPI(ctx, path, params, false, defaultReferer)
	if err != nil {
		return favPage{}, err
	}
	var p favPage
	err = json.Unmarshal(data, &p)
	return p, err
}

func (p favPage) more(read int) bool {
	if len(p.Medias) == 0 {
		return false
	}
	if p.HasMore != nil {
		return bool(*p.HasMore)
	}
	return read < int(p.Info.Count)
}

// CollectionVideos preserves the publisher's order. Some seasons return all
// videos in one response regardless of ps, including unavailable entries.
func (c *Client) CollectionVideos(ctx context.Context, f Collection) (Collection, []Video, error) {
	if err := c.requireLogin(); err != nil {
		return f, nil, err
	}
	if f.ID <= 0 {
		return f, nil, errors.New("bili: missing collection id")
	}
	var mid int64
	if f.Season {
		var err error
		mid, err = c.signedInMID(ctx)
		if err != nil {
			return f, nil, err
		}
	}
	var out []Video
	seen := make(map[string]bool)
	for page := 1; ; page++ {
		p, err := c.collectionPage(ctx, f, mid, page)
		if err != nil {
			return f, nil, err
		}
		if page == 1 {
			info := p.Info.collection()
			info.ID, info.Season = f.ID, f.Season
			f = info
		}
		before := len(seen)
		for _, v := range p.videos() {
			key := v.BVID
			if key == "" {
				key = strconv.FormatInt(v.AID, 10)
			}
			if seen[key] {
				continue
			}
			seen[key] = true
			if !v.Invalid {
				out = append(out, v)
			}
		}
		if p.Info.Count == 0 {
			p.Info.Count = flexInt64(f.Count)
		}
		if !p.more(len(seen)) || len(seen) == before {
			return f, out, nil
		}
	}
}
