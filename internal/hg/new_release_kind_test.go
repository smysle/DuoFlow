package hg

import "testing"

func TestExtractNewReleaseContentTypes(t *testing.T) {
	t.Parallel()
	raw := []byte(`{
		"code": 0,
		"data": {
			"subscribe_items": [
				{
					"is_online": true,
					"item_id": "0",
					"subscribe_data": {
						"series_id": "7715039361833634878",
						"title": "真人剧示例",
						"content_type": 1
					}
				},
				{
					"is_online": true,
					"item_id": "0",
					"subscribe_data": {
						"series_id": 7715039361833634999,
						"title": "漫剧示例",
						"content_type": 1004
					}
				},
				{
					"is_online": false,
					"item_id": "7708235485277064254",
					"detail_schema": "dragon8662://shortSeriesDetail?series_id=7708235485277064254&detail_type=1&video_content_type=1004"
				},
				{
					"is_online": false,
					"item_id": "7684225725011872792",
					"detail_schema": "dragon8662://shortSeriesDetail?series_id=7684225725011872792&detail_type=1&video_content_type=1002"
				}
			]
		}
	}`)

	got := extractNewReleaseContentTypes(raw)
	want := map[string]int{
		"7715039361833634878": ContentTypeShortSeries,
		"7715039361833634999": ContentTypeMotionComic,
		"7708235485277064254": ContentTypeMotionComic,
		"7684225725011872792": ContentTypeUnrealShortPlay,
	}
	for id, w := range want {
		if got[id] != w {
			t.Fatalf("content_type[%s] = %d, want %d", id, got[id], w)
		}
	}
}
