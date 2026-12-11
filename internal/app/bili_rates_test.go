package app

import (
	"context"
	"errors"
	"testing"
	"time"

	"douyin/internal/bili"
	"douyin/internal/media"
)

// A B 站 DASH video opens at once, as HLS, and opens again where it is to
// play above 2×, which on macOS waits for its tracks to be read whole
// (#303, #284).
func TestBiliDASHOpensFastAndReopensAbove2x(t *testing.T) {
	if !hlsRateCap {
		t.Skip("only macOS plays DASH as HLS")
	}
	t.Parallel()
	svc := &stubBiliService{playURLFn: func(_ context.Context, bvid string, cid int64, _ int) (bili.Playback, error) {
		return bili.Playback{BVID: bvid, CID: cid, Quality: 80, Duration: 31 * time.Minute, DASH: &bili.DASHStream{
			Video: bili.DASHMedia{ID: 80, URLs: []string{"https://cdn.example/1080p.m4s"}, InitRange: "0-99", IndexRange: "100-199", Codecs: "avc1.640032"},
		}}, nil
	}}
	a, tt, opened := newBiliTestApp(t, svc)
	a.switchMode(modeBili)
	a.biliOpenVideo(bili.Video{BVID: "BV1MFCgzKEcs", CID: 1, Title: "31 分钟长片", Duration: 31 * time.Minute})
	waitUntil(t, a, tt, "opened", func() bool { return opened.len() == 1 && a.bili.player.pl.vp != nil && !a.bili.player.loading })
	if opened.at(0).opts.FastRates {
		t.Fatal("opened at 1× waiting for whole tracks")
	}
	bp := a.bili.player
	opened.at(0).setPos(time.Minute)

	a.setSpeed(modeBili, 3)
	waitUntil(t, a, tt, "opened again", func() bool { return opened.len() == 2 && bp.pl.vp != nil && !bp.loading })
	again := opened.at(1)
	again.mu.Lock()
	seeks := again.seeks
	again.mu.Unlock()
	if !again.opts.FastRates || len(seeks) == 0 || seeks[0] != time.Minute {
		t.Fatalf("3× reopened with FastRates %v, seeking %v", again.opts.FastRates, seeks)
	}
	a.setSpeed(modeBili, 1.5)
	tt.Frame()
	if opened.len() != 2 {
		t.Fatal("back under 2× opened again")
	}
}

// #475: Bilibili VOD streams enable Windows split audio (SplitAudio for DASH,
// SplitMP4Audio for single-file durl) across primary opens and runtime
// fallbacks, matching Douyin/Hongguo/TVBox so +5s seeks and hold-boost speed
// changes do not stall Media Foundation.
func TestBiliStreamOptionsEnableSplitAudio(t *testing.T) {
	t.Parallel()

	t.Run("dash-and-fallback", func(t *testing.T) {
		t.Parallel()
		svc := &stubBiliService{playURLFn: func(_ context.Context, bvid string, cid int64, _ int) (bili.Playback, error) {
			return bili.Playback{
				BVID: bvid, CID: cid, Quality: 80, Duration: 5 * time.Minute,
				DurlURL: "https://cdn.example/fallback.mp4",
				DASH: &bili.DASHStream{
					Video: bili.DASHMedia{ID: 80, URLs: []string{"https://cdn.example/1080p.m4s"}, InitRange: "0-99", IndexRange: "100-199", Codecs: "avc1.640033"},
					Audio: &bili.DASHMedia{ID: 30280, URLs: []string{"https://cdn.example/audio.m4s"}, InitRange: "0-99", IndexRange: "100-199", Codecs: "mp4a.40.2"},
				},
				FallbackDASH: []*bili.DASHStream{
					{
						Video: bili.DASHMedia{ID: 64, URLs: []string{"https://cdn.example/720p.m4s"}, InitRange: "0-99", IndexRange: "100-199", Codecs: "avc1.64001f"},
						Audio: &bili.DASHMedia{ID: 30280, URLs: []string{"https://cdn.example/audio.m4s"}, InitRange: "0-99", IndexRange: "100-199", Codecs: "mp4a.40.2"},
					},
				},
			}, nil
		}}
		a, tt, opened := newBiliTestApp(t, svc)
		a.switchMode(modeBili)
		a.biliOpenVideo(bili.Video{BVID: "BV1split475a", CID: 1, Title: "DASH Split"})
		waitUntil(t, a, tt, "dash opened", func() bool { return opened.len() == 1 && a.bili.player.pl.vp != nil && !a.bili.player.loading })

		first := opened.at(0).opts
		if !first.SplitAudio || first.SplitMP4Audio {
			t.Fatalf("primary DASH SplitAudio=%v SplitMP4Audio=%v, want true/false", first.SplitAudio, first.SplitMP4Audio)
		}

		// Runtime fallback to FallbackDASH preserves SplitAudio and FastRates.
		bp := a.bili.player
		bp.fastRates = true
		a.biliTryFallbackDASH(bp)
		waitUntil(t, a, tt, "fallback dash opened", func() bool { return opened.len() == 2 && bp.pl.vp != nil && !bp.loading })
		second := opened.at(1).opts
		if !second.SplitAudio || second.SplitMP4Audio || !second.FastRates {
			t.Fatalf("fallback DASH SplitAudio=%v SplitMP4Audio=%v FastRates=%v, want true/false/true",
				second.SplitAudio, second.SplitMP4Audio, second.FastRates)
		}

		// Final fallback to DurlURL switches to SplitMP4Audio.
		a.biliTryFallbackDASH(bp)
		waitUntil(t, a, tt, "fallback durl opened", func() bool { return opened.len() == 3 && bp.pl.vp != nil && !bp.loading })
		third := opened.at(2).opts
		if third.SplitAudio || !third.SplitMP4Audio {
			t.Fatalf("fallback durl SplitAudio=%v SplitMP4Audio=%v, want false/true", third.SplitAudio, third.SplitMP4Audio)
		}
	})

	t.Run("dash-fail-to-durl-and-direct-durl", func(t *testing.T) {
		t.Parallel()
		svc := &stubBiliService{playURLFn: func(_ context.Context, bvid string, cid int64, _ int) (bili.Playback, error) {
			if bvid == "BV1direct475" {
				return bili.Playback{
					BVID: bvid, CID: cid, Quality: 64, Duration: 2 * time.Minute,
					URL: "https://cdn.example/direct.mp4",
				}, nil
			}
			return bili.Playback{
				BVID: bvid, CID: cid, Quality: 80, Duration: 2 * time.Minute,
				DurlURL: "https://cdn.example/durl-last-resort.mp4",
				DASH: &bili.DASHStream{
					Video: bili.DASHMedia{ID: 80, URLs: []string{"https://cdn.example/broken.m4s"}, InitRange: "0-99", IndexRange: "100-199", Codecs: "avc1.640033"},
				},
			}, nil
		}}
		a, tt, opened := newBiliTestApp(t, svc)
		baseOpen := a.openBiliStream
		a.openBiliStream = func(ctx context.Context, u string, opts media.StreamOptions, native bool) (players, error) {
			if opts.DASH != nil {
				return players{}, errors.New("dash unavailable")
			}
			return baseOpen(ctx, u, opts, native)
		}
		a.switchMode(modeBili)
		a.biliOpenVideo(bili.Video{BVID: "BV1durlfb475", CID: 1, Title: "Durl fallback"})
		waitUntil(t, a, tt, "durl fallback opened", func() bool { return opened.len() == 1 && a.bili.player.pl.vp != nil && !a.bili.player.loading })
		if o := opened.at(0).opts; o.SplitAudio || !o.SplitMP4Audio {
			t.Fatalf("last-resort durl SplitAudio=%v SplitMP4Audio=%v, want false/true", o.SplitAudio, o.SplitMP4Audio)
		}

		a.biliOpenVideo(bili.Video{BVID: "BV1direct475", CID: 2, Title: "Direct durl"})
		waitUntil(t, a, tt, "direct durl opened", func() bool { return opened.len() == 2 && a.bili.player.pl.vp != nil && !a.bili.player.loading })
		if o := opened.at(1).opts; o.SplitAudio || !o.SplitMP4Audio {
			t.Fatalf("direct durl SplitAudio=%v SplitMP4Audio=%v, want false/true", o.SplitAudio, o.SplitMP4Audio)
		}
	})
}

// #475: Hold-boosting above 2× on hlsRateCap reopens once and keeps fastRates
// set across release and subsequent boosts so releasing/re-holding never loops.
func TestBiliHoldBoostAbove2xRemembersFastRates(t *testing.T) {
	if !hlsRateCap {
		t.Skip("only macOS reopens DASH streams above 2×")
	}
	t.Parallel()
	svc := &stubBiliService{playURLFn: func(_ context.Context, bvid string, cid int64, _ int) (bili.Playback, error) {
		return bili.Playback{BVID: bvid, CID: cid, Quality: 80, Duration: 10 * time.Minute, DASH: &bili.DASHStream{
			Video: bili.DASHMedia{ID: 80, URLs: []string{"https://cdn.example/1080p.m4s"}, InitRange: "0-99", IndexRange: "100-199", Codecs: "avc1.640032"},
		}}, nil
	}}
	a, tt, opened := newBiliTestApp(t, svc)
	a.setBoostRate(3)
	a.switchMode(modeBili)
	a.biliOpenVideo(bili.Video{BVID: "BV1boost475x", CID: 1, Title: "3x Boost"})
	waitUntil(t, a, tt, "opened", func() bool { return opened.len() == 1 && a.bili.player.pl.vp != nil && !a.bili.player.loading })

	bp := a.bili.player
	opened.at(0).setPos(20 * time.Second)
	a.fwd.boosted = true
	a.applyRate()
	waitUntil(t, a, tt, "reopened for 3x boost", func() bool { return opened.len() == 2 && bp.pl.vp != nil && !bp.loading })
	if !bp.fastRates || !opened.at(1).opts.FastRates {
		t.Fatalf("after 3x boost: bp.fastRates=%v opened.opts.FastRates=%v, want true/true", bp.fastRates, opened.at(1).opts.FastRates)
	}

	// Release back to 1x and hold boost a second time: zero extra reopens.
	a.fwd.boosted = false
	a.applyRate()
	a.fwd.boosted = true
	a.applyRate()
	tt.Frame()
	if opened.len() != 2 {
		t.Fatalf("release + second 3x boost reopened stream: opened=%d, want 2", opened.len())
	}
}
