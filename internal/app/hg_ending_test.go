package app

import (
	"context"
	"testing"
	"time"

	"douyin/internal/hg"
	"douyin/internal/media"
)

// fakeHGEndingPlayer extends fakeHGVideoPlayer with an explicit Ended() signal
// so tests can distinguish real engine completion from metadata duration (#398).
type fakeHGEndingPlayer struct {
	fakeHGVideoPlayer
	ended bool
}

func (f *fakeHGEndingPlayer) Ended() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.ended
}

func (f *fakeHGEndingPlayer) setEnded(v bool) {
	f.mu.Lock()
	f.ended = v
	f.mu.Unlock()
}

// #398: Hongguo episodes often carry whole-second metadata (e.g. 01:17 = 77s)
// while the actual audio dialogue runs slightly longer (e.g. 77.35s). At 1.5x
// speed, cutting off at dur-300ms swallows the final syllable both when
// auto-advancing and on the final episode. Playback must continue as long as
// the stream is advancing until the underlying player actually reports Ended.
func TestHGEndingDoesNotCutOffTrailingAudioPastRoundedMetadataDuration(t *testing.T) {
	t.Parallel()
	const metaDur = 77 * time.Second

	svc := &playerStubHGService{
		resolveFn: func(_ context.Context, epID string) (hg.Playback, error) {
			return hg.Playback{
				EpisodeID: epID,
				Duration:  metaDur,
				ExpiresAt: time.Now().Add(10 * time.Minute),
				Streams: []hg.Stream{
					{Definition: "720p", Codec: "h264", URL: "https://cdn.example/" + epID + ".mp4", Height: 720},
				},
			}, nil
		},
	}

	a, tt, _, _ := newHGPlayerTestEnv(t, svc, 0)
	var opened []*fakeHGEndingPlayer
	a.openHGStream = func(_ context.Context, rawURL string, opts media.StreamOptions, _ bool) (players, error) {
		vp := &fakeHGEndingPlayer{fakeHGVideoPlayer: fakeHGVideoPlayer{url: rawURL, opts: opts, dur: 0}}
		opened = append(opened, vp)
		return players{vp: vp}, nil
	}

	a.switchMode(modeHongguo)
	a.setSpeed(modeHongguo, 1.5)
	tt.Frame()

	series := hg.Series{ID: "ser-ending-398", Title: "片尾尾音测试剧", EpisodeCount: 2}
	eps := []hg.Episode{
		{ID: "ep-1", Index: 1, Duration: metaDur},
		{ID: "ep-2", Index: 2, Duration: metaDur},
	}
	a.hgOpenPlayer(series, eps, 0)
	tt.Frame()
	waitUntil(t, a, tt, "ep-1 playing", func() bool {
		return a.hg.player != nil && a.hg.player.pl.vp != nil && !a.hg.player.loading
	})

	vp1 := opened[0]
	if got := a.hg.player.duration(); got != metaDur {
		t.Fatalf("ep-1 duration() = %v, want rounded metadata %v", got, metaDur)
	}

	// Advance past dur-300ms (76.7s), past metadata dur (77.0s), and through
	// trailing dialogue up to 77.3s across > 2s of wall time while position
	// keeps advancing: must neither cut off nor auto-advance early.
	for _, pos := range []time.Duration{
		76*time.Second + 700*time.Millisecond,
		76*time.Second + 850*time.Millisecond,
		77 * time.Second,
		77*time.Second + 100*time.Millisecond,
		77*time.Second + 200*time.Millisecond,
		77*time.Second + 300*time.Millisecond,
	} {
		vp1.setPos(pos)
		tt.Advance(400 * time.Millisecond)
		tt.Frame()
		hp := a.hg.player
		if hp.finished || hp.paused || hp.epIdx != 0 || !vp1.Playing() {
			t.Fatalf("ep-1 cut off early at %v (metaDur=%v): finished=%v paused=%v epIdx=%d playing=%v",
				pos, metaDur, hp.finished, hp.paused, hp.epIdx, vp1.Playing())
		}
	}

	// Real completion at 77.35s advances to episode 2.
	vp1.setPos(77*time.Second + 350*time.Millisecond)
	vp1.setEnded(true)
	tt.Frame()
	waitUntil(t, a, tt, "auto-advanced to ep-2 after real Ended", func() bool {
		return a.hg.player.epIdx == 1 && a.hg.player.pl.vp != nil && !a.hg.player.loading
	})

	// On the final episode (no auto-next), trailing dialogue past 76.7s..77.2s
	// must also keep playing without pausing the player early.
	vp2 := opened[len(opened)-1]
	for _, pos := range []time.Duration{
		76*time.Second + 700*time.Millisecond,
		77 * time.Second,
		77*time.Second + 200*time.Millisecond,
	} {
		vp2.setPos(pos)
		tt.Advance(300 * time.Millisecond)
		tt.Frame()
		hp := a.hg.player
		if hp.finished || hp.paused || !vp2.Playing() {
			t.Fatalf("final episode paused early at %v: finished=%v paused=%v playing=%v",
				pos, hp.finished, hp.paused, vp2.Playing())
		}
	}

	// Real Ended at 77.35s cleanly finishes and pauses the final episode.
	vp2.setPos(77*time.Second + 350*time.Millisecond)
	vp2.setEnded(true)
	tt.Frame()
	if !a.hg.player.finished || !a.hg.player.paused || vp2.Playing() {
		t.Fatalf("final episode did not stop after real Ended: finished=%v paused=%v playing=%v",
			a.hg.player.finished, a.hg.player.paused, vp2.Playing())
	}
	if !tt.HasText("全剧播放完毕") && a.toast != "全剧播放完毕" {
		t.Fatalf("final episode toast = %q texts = %q, want 全剧播放完毕", a.toast, tt.Texts())
	}
}

// #398: If a decoder freezes near the end (e.g. 76.95s / 77s) without ever
// reporting EOF/Ended, the stall fallback ends the episode after hgEndStallTimeout
// without deadlocking, while mid-episode stalls never trigger early completion.
func TestHGEndingStalledDecoderFallback(t *testing.T) {
	t.Parallel()
	const dur = 77 * time.Second

	svc := &playerStubHGService{
		resolveFn: func(_ context.Context, epID string) (hg.Playback, error) {
			return hg.Playback{
				EpisodeID: epID,
				Duration:  dur,
				ExpiresAt: time.Now().Add(10 * time.Minute),
				Streams: []hg.Stream{
					{Definition: "720p", Codec: "h264", URL: "https://cdn.example/" + epID + ".mp4", Height: 720},
				},
			}, nil
		},
	}

	a, tt, opened, mu := newHGPlayerTestEnv(t, svc, dur)
	a.switchMode(modeHongguo)
	tt.Frame()

	series := hg.Series{ID: "ser-stall-398", Title: "兜底停滞测试剧", EpisodeCount: 1}
	eps := []hg.Episode{{ID: "ep-1", Index: 1, Duration: dur}}
	a.hgOpenPlayer(series, eps, 0)
	tt.Frame()
	waitUntil(t, a, tt, "ep-1 ready", func() bool {
		return a.hg.player != nil && a.hg.player.pl.vp != nil && !a.hg.player.loading
	})

	mu.Lock()
	vp := (*opened)[0].player
	mu.Unlock()

	// Mid-episode stall (40s / 77s for 3s) must never trigger completion.
	vp.setPos(40 * time.Second)
	tt.Frame()
	tt.Advance(3 * time.Second)
	tt.Frame()
	if a.hg.player.finished || a.hg.player.paused {
		t.Fatalf("mid-episode stall triggered completion: finished=%v paused=%v", a.hg.player.finished, a.hg.player.paused)
	}

	// Freeze at 76.95s (within 50ms of dur) with no EOF/Ended: must stay alive
	// before hgEndStallTimeout, then finish cleanly once the timeout elapses.
	vp.setPos(76*time.Second + 950*time.Millisecond)
	tt.Frame()
	tt.Advance(hgEndStallTimeout - 100*time.Millisecond)
	tt.Frame()
	if a.hg.player.finished || a.hg.player.paused {
		t.Fatalf("stalled decoder ended before timeout: finished=%v paused=%v", a.hg.player.finished, a.hg.player.paused)
	}

	tt.Advance(200 * time.Millisecond)
	tt.Frame()
	if !a.hg.player.finished || !a.hg.player.paused {
		t.Fatalf("stalled decoder near end did not finish after timeout: finished=%v paused=%v", a.hg.player.finished, a.hg.player.paused)
	}
}
