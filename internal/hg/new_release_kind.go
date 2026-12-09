package hg

import (
	"context"
	"encoding/json"
	"net/url"
	"strconv"
	"strings"
)

type newReleaseCTKey struct{}

type newReleaseCTCapture struct {
	byID map[string]int
}

func withNewReleaseCTCapture(ctx context.Context) (context.Context, *newReleaseCTCapture) {
	cap := &newReleaseCTCapture{byID: map[string]int{}}
	return context.WithValue(ctx, newReleaseCTKey{}, cap), cap
}

func captureNewReleaseContentTypes(ctx context.Context, reqURL string, body []byte) {
	if !strings.Contains(reqURL, "/reading/user/subscribe/list/") {
		return
	}
	cap, ok := ctx.Value(newReleaseCTKey{}).(*newReleaseCTCapture)
	if !ok || cap == nil {
		return
	}
	for id, ct := range extractNewReleaseContentTypes(body) {
		if id != "" && ct != 0 {
			cap.byID[id] = ct
		}
	}
}

// extractNewReleaseContentTypes reads each subscribe item's content_type from
// Hongguo's raw /reading/user/subscribe/list/ payload. Released entries carry
// subscribe_data.content_type (1 = live-action short drama, 1004 = motion
// comic), while upcoming trailer entries expose video_content_type inside
// detail_schema.
func extractNewReleaseContentTypes(raw []byte) map[string]int {
	var env struct {
		Data struct {
			Items []struct {
				ItemID       json.RawMessage `json:"item_id"`
				ContentType  int             `json:"content_type"`
				DetailSchema string          `json:"detail_schema"`
				Row          *struct {
					ID          json.RawMessage `json:"series_id"`
					ContentType int             `json:"content_type"`
				} `json:"subscribe_data"`
			} `json:"subscribe_items"`
		} `json:"data"`
	}
	if err := json.Unmarshal(raw, &env); err != nil {
		return nil
	}
	out := make(map[string]int, len(env.Data.Items))
	for _, it := range env.Data.Items {
		id := parseRawID(it.ItemID)
		ct := it.ContentType
		if it.Row != nil {
			if rid := parseRawID(it.Row.ID); rid != "" && rid != "0" {
				id = rid
			}
			if it.Row.ContentType != 0 {
				ct = it.Row.ContentType
			}
		}
		if ct == 0 && it.DetailSchema != "" {
			if u, err := url.Parse(it.DetailSchema); err == nil {
				if vct, err := strconv.Atoi(strings.TrimSpace(u.Query().Get("video_content_type"))); err == nil && vct > 0 {
					ct = vct
				}
			}
		}
		if id != "" && id != "0" && ct != 0 {
			out[id] = ct
		}
	}
	return out
}

func parseRawID(raw json.RawMessage) string {
	s := strings.TrimSpace(string(raw))
	if s == "" || s == "null" {
		return ""
	}
	if len(s) >= 2 && s[0] == '"' && s[len(s)-1] == '"' {
		var str string
		if err := json.Unmarshal(raw, &str); err == nil {
			return strings.TrimSpace(str)
		}
	}
	return s
}
