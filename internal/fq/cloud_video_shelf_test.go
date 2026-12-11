// Copyright 2026 MyDouyin Authors
// SPDX-License-Identifier: Apache-2.0

package fq

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestCloudVideoShelfPaginationAndListMerge(t *testing.T) {
	var infoOffsets []string
	var listQueries []string

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("x-tt-agw-login", "1")

		switch r.URL.Path {
		case "/reading/bookapi/bookshelf/video/info/v1/":
			q := r.URL.Query()
			if q.Get("aid") != "1967" || q.Get("version_code") != "74732" || q.Get("update_version_code") != "74732" || q.Get("count") != "100" {
				t.Errorf("unexpected video/info query: %q", r.URL.RawQuery)
			}
			off := q.Get("offset")
			infoOffsets = append(infoOffsets, off)
			switch off {
			case "0":
				_, _ = io.WriteString(w, `{
					"code": 0,
					"message": "SUCCESS",
					"data": {
						"has_more": true,
						"next_offset": 100,
						"video_shelf_info": [
							{
								"series_id": "7300000000000000001",
								"series_title": "<b>第一漫剧</b>",
								"series_cover_url": "https://img.example.com/v1.jpg",
								"series_intro": "<i>精彩简介</i>",
								"content_type": 1004,
								"collect_time": 1764000100,
								"modify_time": 1764000150000,
								"video_data": {
									"series_id": "7300000000000000001",
									"episode_cnt": 68
								}
							},
							{
								"video_data": {
									"series_id": "7300000000000000002",
									"title": "短剧二",
									"cover": "https://img.example.com/v2.jpg",
									"video_desc": "短剧简介",
									"episode_count": 40,
									"content_type": 1
								},
								"collect_time": 1764000050
							}
						]
					}
				}`)
			case "100":
				_, _ = io.WriteString(w, `{
					"code": 0,
					"message": "SUCCESS",
					"data": {
						"has_more": false,
						"next_offset": 101,
						"video_shelf_info": [
							{
								"book_id": "7300000000000000003",
								"book_name": "专辑三",
								"thumb_url": "https://img.example.com/v3.jpg",
								"collect_time": 1764000200
							}
						]
					}
				}`)
			default:
				t.Errorf("unexpected video/info offset: %q", off)
				http.NotFound(w, r)
			}
		case "/reading/bookapi/bookshelf/video/list/v1/":
			listQueries = append(listQueries, r.URL.RawQuery)
			_, _ = io.WriteString(w, `{
				"code": 0,
				"message": "SUCCESS",
				"data": {
					"video_shelf_info": [
						{
							"series_id": "7300000000000000001",
							"book_type": 2,
							"content_type": 1004,
							"collect_time": 1764000100
						},
						{
							"series_id": "7300000000000000003",
							"book_type": 3,
							"content_type": 1003,
							"collect_time": 1764000200
						},
						{
							"series_id": "7300000000000000004",
							"book_type": 2,
							"content_type": 1007,
							"collect_time": 1764000300,
							"last_operate_time": 1764000350
						}
					]
				}
			}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	svc := newTestCloudService(t, srv, nil)
	if _, err := svc.SetAuthCookieString("sessionid=valid-sess"); err != nil {
		t.Fatal(err)
	}

	got, err := svc.SyncCloudVideoShelf(context.Background())
	if err != nil {
		t.Fatalf("SyncCloudVideoShelf: %v", err)
	}
	if strings.Join(infoOffsets, ",") != "0,100" {
		t.Fatalf("video/info offsets = %v, want [0 100]", infoOffsets)
	}
	if len(listQueries) != 1 || listQueries[0] != cloudVideoShelfCommonQuery {
		t.Fatalf("video/list queries = %v, want [%q]", listQueries, cloudVideoShelfCommonQuery)
	}
	if len(got) != 4 {
		t.Fatalf("len(got) = %d, want 4: %+v", len(got), got)
	}

	// Sorted by latest(CollectedAt, UpdatedAt) descending: 004 (350) -> 003 (200) -> 001 (150) -> 002 (50).
	if got[0].SeriesID != "7300000000000000004" || !got[0].IsComic() || got[0].ContentType != VideoContentUnrealComic || got[0].UpdatedAt.Unix() != 1764000350 {
		t.Fatalf("got[0] = %+v", got[0])
	}
	// 003 keeps rich title/cover from info/v1 and merges book_type=3 + content_type=1003 from list/v1.
	if got[1].SeriesID != "7300000000000000003" || got[1].Title != "专辑三" || got[1].CoverURL != "https://img.example.com/v3.jpg" || got[1].BookType != cloudBookTypeAlbum || got[1].ContentType != VideoContentAlbum || got[1].IsComic() {
		t.Fatalf("got[1] = %+v", got[1])
	}
	// 001 keeps rich fields from info/v1 and IsComic() == true for content_type=1004.
	if got[2].SeriesID != "7300000000000000001" || got[2].Title != "第一漫剧" || got[2].Abstract != "精彩简介" || got[2].EpisodeCount != 68 || !got[2].IsComic() || got[2].UpdatedAt.UnixMilli() != 1764000150000 {
		t.Fatalf("got[2] = %+v", got[2])
	}
	// 002 has content_type=1 (not comic) and defaults book_type to Watch (2).
	if got[3].SeriesID != "7300000000000000002" || got[3].Title != "短剧二" || got[3].EpisodeCount != 40 || got[3].IsComic() || got[3].BookType != cloudBookTypeWatch {
		t.Fatalf("got[3] = %+v", got[3])
	}
}

func TestCloudVideoShelfInfoDataNullUsesList(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("x-tt-agw-login", "1")
		switch r.URL.Path {
		case "/reading/bookapi/bookshelf/info/v:version/":
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"book_shelf_info":[]}}`)
		case "/reading/bookapi/read_history/list/v:version/":
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"data_list":[],"has_more":false}}`)
		case "/reading/bookapi/bookshelf/video/info/v1/":
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":null}`)
		case "/reading/bookapi/bookshelf/video/list/v1/":
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"video_shelf_info":[`+
				`{"series_id":"7300000000000000010","book_type":2,"content_type":1004,"collect_time":1764001000}`+
				`]}}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	svc := newTestCloudService(t, srv, nil)
	if _, err := svc.SetAuthCookieString("sessionid=valid-sess"); err != nil {
		t.Fatal(err)
	}
	res, err := svc.SyncCloudShelf(context.Background())
	if err != nil {
		t.Fatalf("SyncCloudShelf: %v", err)
	}
	if len(res.Warnings) != 0 || res.VideoTotal != 1 {
		t.Fatalf("res = %+v, want VideoTotal=1 and no warnings", res)
	}
	favs := svc.ListVideoFavorites()
	if len(favs) != 1 || favs[0].SeriesID != "7300000000000000010" || !favs[0].IsComic() {
		t.Fatalf("ListVideoFavorites = %+v", favs)
	}
}

func TestSyncCloudShelfFallbackBookTypesExcludesAudiobooks(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("x-tt-agw-login", "1")
		switch r.URL.Path {
		case "/reading/bookapi/bookshelf/info/v:version/":
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"book_shelf_info":[`+
				`{"book_id":"7100000001","book_type":0,"add_shelf_time":1764000001},`+
				`{"book_id":"7100000002","book_type":1,"add_shelf_time":1764000002},`+
				`{"book_id":"7100000003","book_type":2,"add_shelf_time":1764000003},`+
				`{"book_id":"7100000004","book_type":3,"add_shelf_time":1764000004},`+
				`{"book_id":"7100000005","book_type":4,"add_shelf_time":1764000005}`+
				`]}}`)
		case "/api/bookshelf/multidetail":
			_, _ = io.WriteString(w, `{"code":0,"message":"success","data":{"detail_list":[{"book_id":"7100000001","book_name":"小说一","author":"作者一","thumb_url":"https://img.example.com/n1.jpg"}]}}`)
		case "/reading/bookapi/read_history/list/v:version/":
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"data_list":[],"has_more":false}}`)
		default:
			// Video endpoints return 404 to exercise bookshelf/info fallback.
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	svc := newTestCloudService(t, srv, nil)
	if _, err := svc.SetAuthCookieString("sessionid=valid-sess"); err != nil {
		t.Fatal(err)
	}
	res, err := svc.SyncCloudShelf(context.Background())
	if err != nil {
		t.Fatalf("SyncCloudShelf: %v", err)
	}
	if len(res.Warnings) != 0 || res.Total != 1 || res.VideoTotal != 3 {
		t.Fatalf("res = %+v, want Total=1 VideoTotal=3 Warnings=0", res)
	}
	favs := svc.ListVideoFavorites()
	if len(favs) != 3 {
		t.Fatalf("ListVideoFavorites len = %d, want 3: %+v", len(favs), favs)
	}
	if favs[0].SeriesID != "7100000005" || favs[0].BookType != cloudBookTypePUGC ||
		favs[1].SeriesID != "7100000004" || favs[1].BookType != cloudBookTypeAlbum ||
		favs[2].SeriesID != "7100000003" || favs[2].BookType != cloudBookTypeWatch {
		t.Fatalf("unexpected fallback video favorites: %+v", favs)
	}
	for _, f := range favs {
		if f.SeriesID == "7100000002" {
			t.Fatal("book_type=1 audiobook leaked into video favorites")
		}
	}
}

func TestSyncCloudShelfPreservesHydratedMetadataAndHydrateKeepsTimestamps(t *testing.T) {
	var syncRound atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("x-tt-agw-login", "1")
		switch r.URL.Path {
		case "/reading/bookapi/bookshelf/info/v:version/":
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"book_shelf_info":[]}}`)
		case "/reading/bookapi/read_history/list/v:version/":
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"data_list":[],"has_more":false}}`)
		case "/reading/bookapi/bookshelf/video/info/v1/":
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":null}`)
		case "/reading/bookapi/bookshelf/video/list/v1/":
			if syncRound.Load() == 0 {
				_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"video_shelf_info":[`+
					`{"series_id":"7300000000000000021","book_type":2,"collect_time":1764002000,"modify_time":1764002500000},`+
					`{"series_id":"7300000000000000022","book_type":2,"content_type":1004,"collect_time":1764001000}`+
					`]}}`)
				return
			}
			// Round 2 removes 022 and returns lightweight row for 021 without title/cover/content_type.
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"video_shelf_info":[`+
				`{"series_id":"7300000000000000021","book_type":2,"collect_time":1764002000,"modify_time":1764002500000}`+
				`]}}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	svc := newTestCloudService(t, srv, nil)
	if _, err := svc.SetAuthCookieString("sessionid=valid-sess"); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.SyncCloudShelf(context.Background()); err != nil {
		t.Fatalf("round 1 SyncCloudShelf: %v", err)
	}

	origCollected := time.Unix(1764002000, 0).UTC()
	origUpdated := time.UnixMilli(1764002500000).UTC()
	updated := svc.HydrateVideoFavorites([]CloudVideoFavorite{
		{
			SeriesID:     "7300000000000000021",
			Title:        "已补全漫剧",
			CoverURL:     "https://img.example.com/21.jpg",
			Abstract:     "完整简介",
			EpisodeCount: 80,
			ContentType:  VideoContentMotionComic,
			CollectedAt:  time.Unix(9999999999, 0).UTC(),
			UpdatedAt:    time.Unix(9999999999, 0).UTC(),
		},
		{
			SeriesID: "7300000000000000999", // absent entry is ignored
			Title:    "不应插入",
		},
	})
	if updated != 1 {
		t.Fatalf("HydrateVideoFavorites updated = %d, want 1", updated)
	}
	// Repeating identical hydration is a no-op.
	if again := svc.HydrateVideoFavorites([]CloudVideoFavorite{{SeriesID: "7300000000000000021", Title: "覆盖尝试"}}); again != 0 {
		t.Fatalf("second HydrateVideoFavorites updated = %d, want 0", again)
	}

	favs := svc.ListVideoFavorites()
	if len(favs) != 2 || favs[0].Title != "已补全漫剧" || favs[0].CoverURL != "https://img.example.com/21.jpg" ||
		favs[0].Abstract != "完整简介" || favs[0].EpisodeCount != 80 || favs[0].ContentType != VideoContentMotionComic {
		t.Fatalf("hydrated fav = %+v", favs)
	}
	if !favs[0].CollectedAt.Equal(origCollected) || !favs[0].UpdatedAt.Equal(origUpdated) {
		t.Fatalf("HydrateVideoFavorites mutated timestamps: collected=%v updated=%v", favs[0].CollectedAt, favs[0].UpdatedAt)
	}

	// Round 2 re-sync drops 022 and preserves hydrated metadata on 021.
	syncRound.Store(1)
	res2, err := svc.SyncCloudShelf(context.Background())
	if err != nil {
		t.Fatalf("round 2 SyncCloudShelf: %v", err)
	}
	if res2.VideoTotal != 1 {
		t.Fatalf("res2.VideoTotal = %d, want 1", res2.VideoTotal)
	}
	favs2 := svc.ListVideoFavorites()
	if len(favs2) != 1 || favs2[0].SeriesID != "7300000000000000021" || favs2[0].Title != "已补全漫剧" ||
		favs2[0].CoverURL != "https://img.example.com/21.jpg" || favs2[0].EpisodeCount != 80 || !favs2[0].IsComic() {
		t.Fatalf("re-sync lost hydrated metadata: %+v", favs2)
	}

	// Reload from disk verifies persistence.
	reloaded, err := NewStore(filepath.Dir(svc.store.path), nil)
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	rf := reloaded.ListVideoFavorites()
	if len(rf) != 1 || rf[0].Title != "已补全漫剧" || !rf[0].IsComic() {
		t.Fatalf("reloaded video favorites = %+v", rf)
	}
}

func TestClearAuthClearsCloudVideoFavoritesPreservesNovelShelf(t *testing.T) {
	svc := newTestCloudService(t, nil, nil)
	if _, err := svc.SetAuthCookieString("sessionid=tok"); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.AddToShelf(ShelfItem{BookID: "7100000099", Title: "本地小说"}); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.store.ReplaceCloudVideoFavorites([]CloudVideoFavorite{
		{SeriesID: "7300000000000000031", Title: "漫剧一", ContentType: VideoContentMotionComic},
	}); err != nil {
		t.Fatal(err)
	}

	if err := svc.ClearAuth(); err != nil {
		t.Fatalf("ClearAuth: %v", err)
	}
	if got := svc.ListVideoFavorites(); len(got) != 0 {
		t.Fatalf("ClearAuth did not clear video favorites: %+v", got)
	}
	if shelf := svc.ListShelf(); len(shelf) != 1 || shelf[0].BookID != "7100000099" {
		t.Fatalf("ClearAuth altered local novel shelf: %+v", shelf)
	}

	reloaded, err := NewStore(filepath.Dir(svc.store.path), nil)
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	if got := reloaded.ListVideoFavorites(); len(got) != 0 {
		t.Fatalf("cleared video favorites persisted on disk: %+v", got)
	}
}

func TestShelfExportImportRoundtripVideoFavorites(t *testing.T) {
	t1 := time.Date(2026, 12, 10, 10, 0, 0, 0, time.UTC)
	t2 := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)
	t3 := time.Date(2026, 12, 10, 14, 0, 0, 0, time.UTC)

	st1, err := NewStore(t.TempDir(), func() time.Time { return t2 })
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st1.AddToShelf(ShelfItem{BookID: "7100000001", Title: "书一"}); err != nil {
		t.Fatal(err)
	}
	if _, err := st1.ReplaceCloudVideoFavorites([]CloudVideoFavorite{
		{SeriesID: "7300000001", Title: "新漫剧", CoverURL: "https://img.example.com/1.jpg", ContentType: VideoContentMotionComic, BookType: cloudBookTypeWatch, CollectedAt: t2, UpdatedAt: t2},
		{SeriesID: "7300000002", BookType: cloudBookTypeWatch, CollectedAt: t3, UpdatedAt: t3}, // newer timestamp, empty metadata
		{SeriesID: "7300000003", Title: "旧版本", CollectedAt: t1, UpdatedAt: t1},
	}); err != nil {
		t.Fatal(err)
	}

	raw, err := st1.ExportJSON()
	if err != nil {
		t.Fatalf("ExportJSON: %v", err)
	}

	dir2 := t.TempDir()
	st2, err := NewStore(dir2, func() time.Time { return t2 })
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st2.ReplaceCloudVideoFavorites([]CloudVideoFavorite{
		{SeriesID: "7300000002", Title: "保留标题", CoverURL: "https://img.example.com/2.jpg", EpisodeCount: 50, ContentType: VideoContentMotionComic, CollectedAt: t1, UpdatedAt: t1},
		{SeriesID: "7300000003", Title: "更新版本", CollectedAt: t3, UpdatedAt: t3},
	}); err != nil {
		t.Fatal(err)
	}

	if _, _, err := st2.ImportJSON(raw); err != nil {
		t.Fatalf("ImportJSON: %v", err)
	}

	reloaded, err := NewStore(dir2, nil)
	if err != nil {
		t.Fatalf("reload st2: %v", err)
	}
	favs := reloaded.ListVideoFavorites()
	if len(favs) != 3 {
		t.Fatalf("imported video favorites len = %d, want 3: %+v", len(favs), favs)
	}
	byID := make(map[string]CloudVideoFavorite, len(favs))
	for _, f := range favs {
		byID[f.SeriesID] = f
	}
	if f := byID["7300000001"]; f.Title != "新漫剧" || !f.IsComic() {
		t.Fatalf("missing favorite not imported: %+v", f)
	}
	if f := byID["7300000002"]; f.Title != "保留标题" || f.EpisodeCount != 50 || !f.IsComic() || !f.UpdatedAt.Equal(t3) {
		t.Fatalf("newer import did not preserve empty metadata from existing: %+v", f)
	}
	if f := byID["7300000003"]; f.Title != "更新版本" || !f.UpdatedAt.Equal(t3) {
		t.Fatalf("older import overwrote newer favorite: %+v", f)
	}
}

func TestCloudVideoShelfSessionExpiredAndPartialErrors(t *testing.T) {
	var mode atomic.Int32 // 0=info HTTP 401, 1=list code 101119, 2=info 500 + list 200
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/reading/bookapi/bookshelf/info/v:version/":
			w.Header().Set("x-tt-agw-login", "1")
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"book_shelf_info":[]}}`)
		case "/reading/bookapi/read_history/list/v:version/":
			w.Header().Set("x-tt-agw-login", "1")
			_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"data_list":[],"has_more":false}}`)
		case "/reading/bookapi/bookshelf/video/info/v1/":
			switch mode.Load() {
			case 0:
				w.WriteHeader(http.StatusUnauthorized)
			case 1:
				w.Header().Set("x-tt-agw-login", "1")
				_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":null}`)
			case 2:
				w.Header().Set("x-tt-agw-login", "1")
				w.WriteHeader(http.StatusInternalServerError)
			}
		case "/reading/bookapi/bookshelf/video/list/v1/":
			switch mode.Load() {
			case 1:
				w.Header().Set("x-tt-agw-login", "0")
				_, _ = io.WriteString(w, `{"code":101119,"message":"BOOKSHELF_GET_ERROR","data":null}`)
			case 2:
				w.Header().Set("x-tt-agw-login", "1")
				_, _ = io.WriteString(w, `{"code":0,"message":"SUCCESS","data":{"video_shelf_info":[{"series_id":"7300000000000000051","content_type":1004,"collect_time":1764005000}]}}`)
			default:
				http.NotFound(w, r)
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	svc := newTestCloudService(t, srv, nil)
	if _, err := svc.store.ReplaceCloudVideoFavorites([]CloudVideoFavorite{
		{SeriesID: "7300000000000000050", Title: "已有缓存", ContentType: VideoContentMotionComic},
	}); err != nil {
		t.Fatal(err)
	}

	for _, tc := range []struct {
		name string
		mode int32
	}{
		{"video/info HTTP 401", 0},
		{"video/list code 101119", 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := svc.SetAuthCookieString("sessionid=tok-fresh"); err != nil {
				t.Fatal(err)
			}
			mode.Store(tc.mode)
			if _, err := svc.SyncCloudShelf(context.Background()); !errors.Is(err, ErrSessionExpired) {
				t.Fatalf("SyncCloudShelf err = %v, want ErrSessionExpired", err)
			}
			if !svc.AuthStatus().Expired {
				t.Fatal("expected AuthStatus().Expired == true")
			}
			if got := svc.ListVideoFavorites(); len(got) != 1 || got[0].SeriesID != "7300000000000000050" {
				t.Fatalf("cached video favorites mutated on ErrSessionExpired: %+v", got)
			}
		})
	}

	// One endpoint returning 500 while the other succeeds records a warning and persists available items.
	if _, err := svc.SetAuthCookieString("sessionid=tok-ok"); err != nil {
		t.Fatal(err)
	}
	mode.Store(2)
	res, err := svc.SyncCloudShelf(context.Background())
	if err != nil {
		t.Fatalf("SyncCloudShelf partial video error: %v", err)
	}
	if res.VideoTotal != 1 || len(res.Warnings) != 1 || !strings.Contains(res.Warnings[0], "video_shelf: video_info:") {
		t.Fatalf("unexpected partial result: %+v", res)
	}
	if got := svc.ListVideoFavorites(); len(got) != 1 || got[0].SeriesID != "7300000000000000051" {
		t.Fatalf("ListVideoFavorites = %+v", got)
	}
}
