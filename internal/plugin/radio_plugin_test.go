package plugin

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestRadioPluginSeedInstallBrowseAndResolve(t *testing.T) {
	t.Setenv("HOME", t.TempDir())

	// 1. SeedMarketItems exposes official radio card and BuiltinBundle installs cleanly.
	var foundSeed *MarketItem
	for _, it := range SeedMarketItems() {
		if it.ID == "radio" {
			cp := it
			foundSeed = &cp
			break
		}
	}
	if foundSeed == nil {
		t.Fatal("SeedMarketItems missing official radio plugin")
	}
	if foundSeed.Group != GroupReadListen || !foundSeed.Official || len(foundSeed.IconPNG) == 0 {
		t.Fatalf("unexpected radio SeedMarketItem: %+v", *foundSeed)
	}

	bundle, ok := BuiltinBundle("radio")
	if !ok {
		t.Fatal("BuiltinBundle(radio) returned false")
	}

	var clickPings atomic.Int32
	var srvURL string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if ua := r.Header.Get("User-Agent"); !strings.Contains(ua, "MyDouyin-Radio") {
			t.Errorf("unexpected User-Agent %q on %s", ua, r.URL.Path)
		}
		switch {
		case r.URL.Path == "/stream/station.pls":
			w.Header().Set("Content-Type", "audio/x-scpls")
			_, _ = w.Write([]byte("[playlist]\nNumberOfEntries=2\nFile1=" + srvURL + "/live/extracted-primary.aac\nFile2=" + srvURL + "/live/extracted-backup.mp3\n"))
			return
		case r.URL.Path == "/stream/station.m3u":
			w.Header().Set("Content-Type", "audio/x-mpegurl")
			_, _ = w.Write([]byte("#EXTM3U\n#EXTINF:-1,Backup Station\n" + srvURL + "/live/from-m3u.mp3\n"))
			return
		case strings.HasPrefix(r.URL.Path, "/json/url/"):
			clickPings.Add(1)
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"message":"retrieved station url"}`))
			return
		case r.URL.Path == "/json/stations/topvote/16":
			if r.URL.Query().Get("hidebroken") != "true" {
				t.Errorf("topvote missing hidebroken=true: %s", r.URL.RawQuery)
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode([]map[string]any{
				{
					"stationuuid":  "11111111-1111-4111-8111-111111111111",
					"name":         "Radio Paradise 320k",
					"url":          srvURL + "/live/rp-fallback.aac",
					"url_resolved": srvURL + "/live/rp-primary.aac",
					"country":      "United States",
					"countrycode":  "US",
					"language":     "english",
					"tags":         "rock,eclectic,music",
					"codec":        "AAC",
					"bitrate":      320,
					"votes":        9500,
					"clickcount":   420,
					"hls":          0,
					"homepage":     "https://radioparadise.com",
				},
				{
					"stationuuid":  "dead-station-no-url",
					"name":         "Broken Station",
					"url":          "",
					"url_resolved": "",
				},
			})
			return
		case r.URL.Path == "/json/stations/byuuid":
			uuid := r.URL.Query().Get("uuids")
			w.Header().Set("Content-Type", "application/json")
			switch uuid {
			case "11111111-1111-4111-8111-111111111111":
				_ = json.NewEncoder(w).Encode([]map[string]any{{
					"stationuuid":  uuid,
					"name":         "Radio Paradise 320k",
					"url":          srvURL + "/live/rp-fallback.aac",
					"url_resolved": srvURL + "/live/rp-primary.aac",
					"country":      "United States",
					"countrycode":  "US",
					"language":     "english",
					"tags":         "rock,eclectic",
					"codec":        "AAC",
					"bitrate":      320,
					"votes":        9500,
					"clickcount":   420,
					"hls":          0,
					"homepage":     "https://radioparadise.com",
				}})
			case "22222222-2222-4222-8222-222222222222":
				_ = json.NewEncoder(w).Encode([]map[string]any{{
					"stationuuid":  uuid,
					"name":         "CCTV-13 新闻伴音",
					"url":          srvURL + "/live/cctv13.m3u8",
					"url_resolved": srvURL + "/live/cctv13.m3u8",
					"country":      "China",
					"countrycode":  "CN",
					"language":     "chinese",
					"tags":         "news",
					"codec":        "AAC",
					"bitrate":      128,
					"hls":          1,
				}})
			case "33333333-3333-4333-8333-333333333333":
				_ = json.NewEncoder(w).Encode([]map[string]any{{
					"stationuuid":  uuid,
					"name":         "PLS Wrapped FM",
					"url":          srvURL + "/stream/station.m3u",
					"url_resolved": srvURL + "/stream/station.pls",
					"countrycode":  "GB",
					"codec":        "AAC",
					"bitrate":      192,
					"hls":          0,
				}})
			default:
				_, _ = w.Write([]byte(`[]`))
			}
			return
		case r.URL.Path == "/json/stations/search":
			if r.URL.Query().Get("hidebroken") != "true" {
				t.Errorf("search missing hidebroken=true: %s", r.URL.RawQuery)
			}
			w.Header().Set("Content-Type", "application/json")
			q := r.URL.Query()
			if q.Get("name") == "Jazz" {
				_ = json.NewEncoder(w).Encode([]map[string]any{{
					"stationuuid":  "44444444-4444-4444-8444-444444444444",
					"name":         "Smooth Jazz 247",
					"url":          srvURL + "/live/jazz.mp3",
					"url_resolved": srvURL + "/live/jazz.mp3",
					"countrycode":  "US",
					"codec":        "MP3",
					"bitrate":      128,
					"tags":         "jazz,smooth",
				}})
				return
			}
			if q.Get("tag") == "jazz" {
				_ = json.NewEncoder(w).Encode([]map[string]any{{
					"stationuuid":  "55555555-5555-4555-8555-555555555555",
					"name":         "Tokyo Jazz FM",
					"url":          srvURL + "/live/tokyo-jazz.mp3",
					"url_resolved": srvURL + "/live/tokyo-jazz.mp3",
					"countrycode":  "JP",
					"codec":        "MP3",
					"bitrate":      192,
					"tags":         "jazz",
				}})
				return
			}
			_ = json.NewEncoder(w).Encode([]map[string]any{
				{
					"stationuuid":  "22222222-2222-4222-8222-222222222222",
					"name":         "中国之声",
					"url":          srvURL + "/live/cnr1.mp3",
					"url_resolved": srvURL + "/live/cnr1.mp3",
					"country":      "China",
					"countrycode":  "CN",
					"language":     "chinese",
					"tags":         "news,china",
					"codec":        "MP3",
					"bitrate":      128,
					"votes":        12000,
					"clickcount":   500,
				},
			})
			return
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	srvURL = srv.URL

	reg, err := NewRegistry(RegistryOptions{
		PluginsDir: filepath.Join(t.TempDir(), "plugins"),
		ProfileDir: filepath.Join(t.TempDir(), "profile"),
	})
	if err != nil {
		t.Fatalf("NewRegistry: %v", err)
	}
	defer reg.Close()

	// Radio is a market seed bundle, not pre-mounted before install.
	if _, exists := reg.Manifest("radio"); exists {
		t.Fatal("radio should not be auto-mounted before install")
	}

	m, err := reg.Install(bundle)
	if err != nil {
		t.Fatalf("Install(radio): %v", err)
	}
	if m.ID != "radio" || m.EffectiveGroup() != GroupReadListen || !m.MatchesAlias("电台") || !m.MatchesAlias("fm") {
		t.Fatalf("unexpected installed radio manifest: %+v", m)
	}
	if itemID, _, _, matched := m.MatchOpen("https://www.radio-browser.info/history/11111111-1111-4111-8111-111111111111"); !matched || itemID != "11111111-1111-4111-8111-111111111111" {
		t.Fatalf("MatchOpen radio-browser URL = (%q, %v)", itemID, matched)
	}

	inst, err := reg.NewInstance("radio", RuntimeConfig{BaseURL: srv.URL, Direct: true})
	if err != nil {
		t.Fatalf("NewInstance(radio): %v", err)
	}
	defer inst.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	// Home shelves filter out empty-URL stations.
	hf, err := inst.HomeFeed(ctx, "")
	if err != nil {
		t.Fatalf("HomeFeed: %v", err)
	}
	if len(hf.Sections) != 5 {
		t.Fatalf("HomeFeed sections = %d, want 5", len(hf.Sections))
	}
	for _, sec := range hf.Sections {
		for _, c := range sec.Cards {
			if c.ID == "dead-station-no-url" {
				t.Fatalf("broken empty-url station leaked into shelf %s", sec.ID)
			}
			if c.ContentKind != "radio" {
				t.Fatalf("card %s content_kind = %q, want radio", c.ID, c.ContentKind)
			}
		}
	}

	// Search merges name + tag matches on page 1.
	bp, err := inst.BrowseCatalog(ctx, BrowseQuery{Query: "Jazz", Page: 1, Limit: 10})
	if err != nil {
		t.Fatalf("BrowseCatalog(Jazz): %v", err)
	}
	if len(bp.Cards) != 2 {
		t.Fatalf("BrowseCatalog(Jazz) len = %d, want 2: %+v", len(bp.Cards), bp.Cards)
	}

	// Suggest: empty prefix returns curated defaults; prefix returns playable stations.
	defSug, err := inst.Suggest(ctx, "")
	if err != nil || len(defSug) == 0 {
		t.Fatalf("Suggest('') = %v, %v", defSug, err)
	}
	liveSug, err := inst.Suggest(ctx, "Jazz")
	if err != nil || len(liveSug) == 0 || liveSug[0].VariantID != "44444444-4444-4444-8444-444444444444" || !liveSug[0].Playable {
		t.Fatalf("Suggest('Jazz') = %+v, err=%v", liveSug, err)
	}

	// Detail & single live episode.
	det, err := inst.Detail(ctx, "11111111-1111-4111-8111-111111111111")
	if err != nil {
		t.Fatalf("Detail: %v", err)
	}
	if det.EpisodeProgressText != "正在直播" || !strings.Contains(det.Description, "320 kbps") {
		t.Fatalf("unexpected Detail: %+v", det)
	}
	eps, err := inst.AllEpisodes(ctx, "11111111-1111-4111-8111-111111111111")
	if err != nil || len(eps) != 1 || eps[0].Title != "正在直播" {
		t.Fatalf("AllEpisodes = %+v, err=%v", eps, err)
	}

	// Direct live_audio station: primary + fallback lines, IsLive=true, click ping fired.
	stream, err := inst.ResolvePlayable(ctx, "11111111-1111-4111-8111-111111111111", "")
	if err != nil {
		t.Fatalf("ResolvePlayable(direct): %v", err)
	}
	if !stream.IsLiveStream() || !stream.IsAudioOnly() || stream.URLKind != "live_audio" {
		t.Fatalf("unexpected direct stream flags: %+v", stream)
	}
	if stream.StreamURL != srv.URL+"/live/rp-primary.aac" || len(stream.Lines) != 2 {
		t.Fatalf("unexpected direct stream lines: %+v", stream)
	}
	if clickPings.Load() < 1 {
		t.Fatalf("expected radio-browser click ping on ResolvePlayable")
	}

	// Fallback line preference selection.
	fbStream, err := inst.ResolvePlayable(ctx, "11111111-1111-4111-8111-111111111111", "fallback")
	if err != nil || fbStream.StreamURL != srv.URL+"/live/rp-fallback.aac" {
		t.Fatalf("ResolvePlayable(fallback) = %+v, err=%v", fbStream, err)
	}

	// HLS station -> live_hls.
	hlsStream, err := inst.ResolvePlayable(ctx, "22222222-2222-4222-8222-222222222222", "")
	if err != nil {
		t.Fatalf("ResolvePlayable(hls): %v", err)
	}
	if !hlsStream.IsLiveStream() || hlsStream.URLKind != "live_hls" {
		t.Fatalf("unexpected hls stream: %+v", hlsStream)
	}

	// .pls / .m3u wrapper expansion extracts actual stream URLs.
	plsStream, err := inst.ResolvePlayable(ctx, "33333333-3333-4333-8333-333333333333", "")
	if err != nil {
		t.Fatalf("ResolvePlayable(pls): %v", err)
	}
	if plsStream.StreamURL != srv.URL+"/live/extracted-primary.aac" || len(plsStream.Lines) != 3 {
		t.Fatalf("unexpected pls expanded stream: url=%q lines=%+v", plsStream.StreamURL, plsStream.Lines)
	}
}

func TestRadioPluginRepairsQingtingURLsAndMergesDuplicateStations(t *testing.T) {
	t.Setenv("HOME", t.TempDir())

	var sawLastCheckOK atomic.Bool
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/json/stations/search":
			if r.URL.Query().Get("lastcheckok") == "1" {
				sawLastCheckOK.Store(true)
			}
			_ = json.NewEncoder(w).Encode([]map[string]any{
				{
					"stationuuid":  "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
					"name":         "CNR-1 中国之声",
					"url":          "https://lhttp.qtfm.cn/live/15318317/64k.mp3",
					"url_resolved": "https://lhttp.qtfm.cn/live/15318317/64k.mp3",
					"favicon":      "",
					"countrycode":  "CN",
					"codec":        "MP3",
					"bitrate":      64,
					"clickcount":   900,
				},
				{
					"stationuuid":  "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
					"name":         "CNR-1  中国之声",
					"url":          "http://ngcdn002.cnr.cn/live/zgzs/index.m3u8",
					"url_resolved": "http://ngcdn002.cnr.cn/live/zgzs/index.m3u8",
					"favicon":      "https://cnvod.cnr.cn/logo.jpg",
					"countrycode":  "CN",
					"codec":        "AAC",
					"hls":          1,
					"clickcount":   500,
				},
				{
					"stationuuid":  "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
					"name":         "怀集音乐之声",
					"url":          "https://lhttp.qingting.fm/live/4804/64k.mp3",
					"url_resolved": "https://lhttp.qingting.fm/live/4804/64k.mp3",
					"favicon":      "http://www.hj0758.cn/favicon.ico",
					"countrycode":  "CN",
					"codec":        "MP3",
					"bitrate":      64,
				},
			})
		case "/json/stations/byuuid":
			switch r.URL.Query().Get("uuids") {
			case "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa":
				_ = json.NewEncoder(w).Encode([]map[string]any{{
					"stationuuid":  "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
					"name":         "CNR-1 中国之声",
					"url":          "https://lhttp.qtfm.cn/live/15318317/64k.mp3",
					"url_resolved": "https://lhttp.qtfm.cn/live/15318317/64k.mp3",
					"countrycode":  "CN",
					"codec":        "MP3",
					"bitrate":      64,
				}})
			case "cccccccc-cccc-4ccc-8ccc-cccccccccccc":
				_ = json.NewEncoder(w).Encode([]map[string]any{{
					"stationuuid":  "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
					"name":         "怀集音乐之声",
					"url":          "https://lhttp.qingting.fm/live/4804/64k.mp3",
					"url_resolved": "https://lhttp.qingting.fm/live/4804/64k.mp3",
					"countrycode":  "CN",
					"codec":        "MP3",
					"bitrate":      64,
				}})
			default:
				_, _ = w.Write([]byte(`[]`))
			}
		default:
			_, _ = w.Write([]byte(`[]`))
		}
	}))
	defer srv.Close()

	reg, err := NewRegistry(RegistryOptions{
		PluginsDir: filepath.Join(t.TempDir(), "plugins"),
		ProfileDir: filepath.Join(t.TempDir(), "profile"),
	})
	if err != nil {
		t.Fatal(err)
	}
	defer reg.Close()
	bundle, ok := BuiltinBundle("radio")
	if !ok {
		t.Fatal("BuiltinBundle(radio) missing")
	}
	if _, err := reg.Install(bundle); err != nil {
		t.Fatal(err)
	}
	inst, err := reg.NewInstance("radio", RuntimeConfig{BaseURL: srv.URL, Direct: true})
	if err != nil {
		t.Fatal(err)
	}
	defer inst.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	bp, err := inst.BrowseCatalog(ctx, BrowseQuery{Kind: "cn", Page: 1, Limit: 10})
	if err != nil {
		t.Fatalf("BrowseCatalog: %v", err)
	}
	if !sawLastCheckOK.Load() {
		t.Fatal("expected lastcheckok=1 on search query")
	}
	if len(bp.Cards) != 2 {
		t.Fatalf("merged card count = %d, want 2 (deduped CNR-1 + 怀集): %+v", len(bp.Cards), bp.Cards)
	}
	if bp.Cards[0].PosterURL != "https://cnvod.cnr.cn/logo.jpg" {
		t.Fatalf("merged CNR-1 poster = %q, want inherited logo.jpg", bp.Cards[0].PosterURL)
	}

	cnr, err := inst.ResolvePlayable(ctx, "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", "")
	if err != nil {
		t.Fatalf("ResolvePlayable(CNR-1): %v", err)
	}
	if cnr.StreamURL != "http://lhttp.qtfm.cn/live/15318317/64k.mp3" {
		t.Fatalf("CNR-1 repaired primary = %q, want http://lhttp.qtfm.cn/...", cnr.StreamURL)
	}
	if len(cnr.Lines) < 2 || cnr.Lines[1].URL != "http://ngcdn002.cnr.cn/live/zgzs/index.m3u8" || cnr.Lines[1].URLKind != "live_hls" {
		t.Fatalf("CNR-1 merged backup lines = %+v", cnr.Lines)
	}

	huaiji, err := inst.ResolvePlayable(ctx, "cccccccc-cccc-4ccc-8ccc-cccccccccccc", "")
	if err != nil {
		t.Fatalf("ResolvePlayable(怀集): %v", err)
	}
	if huaiji.StreamURL != "http://lhttp.qtfm.cn/live/4804/64k.mp3" {
		t.Fatalf("怀集 migrated primary = %q, want http://lhttp.qtfm.cn/live/4804/64k.mp3", huaiji.StreamURL)
	}
	if len(huaiji.Lines) < 2 || huaiji.Lines[1].URL != "https://lhttp.qingting.fm/live/4804/64k.mp3" {
		t.Fatalf("怀集 fallback lines = %+v", huaiji.Lines)
	}
}
