package dy

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"time"
)

type LivePartition struct {
	ID    string `json:"id_str"`
	Type  int    `json:"type"`
	Title string `json:"title"`
}

type LiveCategory struct {
	Partition LivePartition  `json:"partition"`
	Children  []LiveCategory `json:"sub_partition"`
}

// DefaultLiveCategories keeps the navigation usable while the homepage loads
// and if Douyin stops embedding categoryData in its scripts.
func DefaultLiveCategories() []LiveCategory {
	return []LiveCategory{
		{Partition: LivePartition{"101", 4, "聊天"}},
		{Partition: LivePartition{"102", 4, "音乐"}},
		{Partition: LivePartition{"103", 4, "游戏"}, Children: []LiveCategory{
			{Partition: LivePartition{"1011032", 1, "三角洲行动"}},
			{Partition: LivePartition{"1010045", 1, "王者荣耀"}},
			{Partition: LivePartition{"1010032", 1, "和平精英"}},
			{Partition: LivePartition{"1010017", 1, "无畏契约"}},
			{Partition: LivePartition{"1010014", 1, "英雄联盟"}},
			{Partition: LivePartition{"1010146", 1, "QQ飞车端游"}},
			{Partition: LivePartition{"1010042", 1, "火影忍者手游"}},
			{Partition: LivePartition{"1010055", 1, "金铲铲之战"}},
		}},
		{Partition: LivePartition{"104", 4, "二次元"}},
		{Partition: LivePartition{"105", 4, "舞蹈"}},
		{Partition: LivePartition{"106", 4, "文化"}},
		{Partition: LivePartition{"107", 4, "生活"}},
		{Partition: LivePartition{"108", 4, "运动"}},
	}
}

func (c *Client) LiveCategories(ctx context.Context) []LiveCategory {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://live.douyin.com/", nil)
	if err != nil {
		return DefaultLiveCategories()
	}
	req.Header.Set("User-Agent", ua)
	resp, err := c.http.Do(req)
	if err != nil {
		return DefaultLiveCategories()
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return DefaultLiveCategories()
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return DefaultLiveCategories()
	}
	return parseLiveCategories(body)
}

func parseLiveCategories(body []byte) []LiveCategory {
	// The SSR payload may itself be a quoted JavaScript string.
	for _, key := range []string{`"categoryData"`, `\"categoryData\"`} {
		_, tail, ok := bytes.Cut(body, []byte(key))
		if !ok {
			continue
		}
		tail = bytes.TrimSpace(bytes.TrimPrefix(bytes.TrimSpace(tail), []byte(":")))
		if key[0] == '\\' {
			tail = bytes.ReplaceAll(tail, []byte(`\"`), []byte(`"`))
		}
		var tree []LiveCategory
		if json.NewDecoder(bytes.NewReader(tail)).Decode(&tree) != nil || len(tree) == 0 {
			continue
		}
		for _, node := range tree {
			if !node.Partition.valid() || (node.Partition.ID == "103" && len(node.Children) == 0) {
				return DefaultLiveCategories()
			}
			for _, sub := range node.Children {
				if !sub.Partition.valid() {
					return DefaultLiveCategories()
				}
			}
		}
		return tree
	}
	return DefaultLiveCategories()
}

func (p LivePartition) valid() bool { return p.ID != "" && p.Type > 0 && p.Title != "" }

// LivePartitionRooms uses the parent for the category URL even when the
// selected stream belongs to a game. The zero partition is the home feed.
func (c *Client) LivePartitionRooms(parent, sub LivePartition) Pager[Video] {
	if parent.ID == "" {
		return c.LiveRooms()
	}
	partition := parent
	ref := fmt.Sprintf("categorynew/%d_%s", parent.Type, url.PathEscape(parent.ID))
	if sub.ID != "" {
		partition = sub
		ref += fmt.Sprintf("_%d_%s", sub.Type, url.PathEscape(sub.ID))
	}
	const path = "/webcast/web/partition/detail/room/v2/"
	seen := make(map[string]bool)
	offset, stale := 0, 0
	return pager(func() ([]Video, bool, error) {
		q := fmt.Sprintf("%s&count=15&offset=%d&partition=%s&partition_type=%d&req_from=2", liveWebQuery, offset, url.QueryEscape(partition.ID), partition.Type)
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		defer cancel()
		b, err := c.liveWebGet(ctx, path, q, ref)
		if err != nil {
			return nil, false, err
		}
		var r struct {
			StatusCode int `json:"status_code"`
			Data       struct {
				Offset int
				Data   []struct {
					Room   json.RawMessage
					WebRID string `json:"web_rid"`
				}
			}
		}
		if err := json.Unmarshal(b, &r); err != nil {
			return nil, false, fmt.Errorf("dy: %s: %w", path, err)
		}
		if r.StatusCode != 0 {
			return nil, false, fmt.Errorf("dy: %s: status %d", path, r.StatusCode)
		}
		var out []Video
		for _, card := range r.Data.Data {
			v, ok := room(card.Room, true)
			if !ok || seen[v.ID] {
				continue
			}
			if v.Live.WebRID == "" {
				v.Live.WebRID = card.WebRID
			}
			seen[v.ID] = true
			out = append(out, v)
		}
		if len(out) == 0 {
			stale++
		} else {
			stale = 0
		}
		more := len(r.Data.Data) > 0 && r.Data.Offset > offset && stale < 3
		offset = r.Data.Offset
		return out, more, nil
	})
}
