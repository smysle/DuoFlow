package app

import (
	"context"
	"io"
	"testing"
	"time"

	"douyin/internal/hg"
)

func drainPostedUntil(t *testing.T, a *app, timeout time.Duration, until func() bool) {
	t.Helper()
	deadline := time.After(timeout)
	for !until() {
		select {
		case fn := <-a.posted:
			fn()
		case <-deadline:
			t.Fatal("timed out waiting for background condition")
		}
	}
}

// #439: Hongguo episode auto-next must continue playing Episode 2 and Episode 3
// without requiring any UI frame while minimized or occluded in the background
// (even with all window blur/tray behaviors left off).
func TestHongguoBackgroundAndMinimizedAutoNextMultiEpisode(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name      string
		awaySetup func(a *app)
	}{
		{
			name:      "minimized",
			awaySetup: func(a *app) { a.awayMainMin = true },
		},
		{
			name: "background_occluded",
			awaySetup: func(a *app) {
				a.blurAction = blurKeep
				a.awayMainOff = true
			},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			const epDur = 90 * time.Second
			svc := &playerStubHGService{
				resolveFn: func(_ context.Context, epID string) (hg.Playback, error) {
					return hg.Playback{
						EpisodeID: epID,
						Duration:  epDur,
						ExpiresAt: time.Now().Add(10 * time.Minute),
						Streams: []hg.Stream{{
							Definition: "720p",
							Codec:      "h264",
							URL:        "https://cdn.example/" + epID + ".mp4",
							Height:     720,
						}},
					}, nil
				},
			}
			a, tt, opened, mu := newHGPlayerTestEnv(t, svc, epDur)
			t.Cleanup(func() { a.followAway(false) })

			a.switchMode(modeHongguo)
			tt.Frame()
			a.hgOpenPlayer(
				hg.Series{ID: "bg-s1", Title: "后台连播测试剧", EpisodeCount: 3},
				[]hg.Episode{{ID: "ep-1", Index: 1}, {ID: "ep-2", Index: 2}, {ID: "ep-3", Index: 3}},
				0,
			)
			tt.Frame()
			waitUntil(t, a, tt, "episode 1 playing", func() bool {
				return a.hg.player != nil && a.hg.player.pl.vp != nil && !a.hg.player.loading && !a.hg.player.paused
			})

			// Move window away (minimized or occluded in background). No more UI frames.
			tc.awaySetup(a)
			a.syncFollowAway()
			if a.awayStop == nil {
				t.Fatal("followAway did not start when window moved away with active playback")
			}

			finishCurrentEpisode := func(wantNextIdx int) *fakeHGVideoPlayer {
				t.Helper()
				mu.Lock()
				cur := (*opened)[len(*opened)-1].player
				prevCount := len(*opened)
				mu.Unlock()
				cur.mu.Lock()
				cur.pos = epDur
				cur.err = io.EOF
				cur.mu.Unlock()

				a.followVideo()
				drainPostedUntil(t, a, 2*time.Second, func() bool {
					mu.Lock()
					n := len(*opened)
					mu.Unlock()
					hp := a.hg.player
					return hp != nil && hp.epIdx == wantNextIdx && n > prevCount && !hp.loading && hp.pl.vp != nil
				})
				mu.Lock()
				next := (*opened)[len(*opened)-1].player
				mu.Unlock()
				return next
			}

			// Episode 1 ends -> Episode 2 opens and actively starts playing with no UI frame.
			ep2 := finishCurrentEpisode(1)
			if !ep2.Playing() || a.hg.player.paused || a.hg.player.finished {
				t.Fatalf("episode 2 not actively playing in background: playing=%v paused=%v finished=%v",
					ep2.Playing(), a.hg.player.paused, a.hg.player.finished)
			}

			// Episode 2 ends -> Episode 3 opens and actively starts playing with no UI frame.
			ep3 := finishCurrentEpisode(2)
			if !ep3.Playing() || a.hg.player.paused || a.hg.player.finished {
				t.Fatalf("episode 3 not actively playing in background: playing=%v paused=%v finished=%v",
					ep3.Playing(), a.hg.player.paused, a.hg.player.finished)
			}

			// Final episode ends -> playback finishes and followAway stops cleanly.
			ep3.mu.Lock()
			ep3.pos = epDur
			ep3.err = io.EOF
			ep3.mu.Unlock()
			a.followVideo()
			if !a.hg.player.finished || !a.hg.player.paused {
				t.Fatalf("after final episode: finished=%v paused=%v, want true/true",
					a.hg.player.finished, a.hg.player.paused)
			}
			a.followVideo()
			if a.awayStop != nil {
				t.Fatal("followAway stayed running after series finished")
			}
		})
	}
}

// #440: Douyin with 连播 and 缩到托盘时继续播放 enabled must advance across
// multiple videos and keep each new video actively playing while hidden in the
// tray with no UI frames rendered.
func TestDouyinTrayAutoNextMultiVideo(t *testing.T) {
	t.Parallel()
	p := stub("推荐", 3)
	a := withRoots(&app{
		pages:            []*page{p},
		autoNext:         true,
		closeToTray:      true,
		trayKeepsPlaying: true,
		posted:           make(chan func(), 64),
	})
	t.Cleanup(func() { a.followAway(false) })

	ready(t, p.list[0])
	t.Cleanup(func() {
		for _, s := range p.list {
			if s.vp != nil {
				s.vp.Close()
			}
		}
	})
	a.sync()

	// Scale to tray keeping playback on.
	if !a.keepInTray() || a.paused {
		t.Fatalf("keepInTray with trayKeepsPlaying: paused=%v", a.paused)
	}
	a.inTray = true
	a.syncFollowAway()
	if a.awayStop == nil {
		t.Fatal("followAway did not start in tray with trayKeepsPlaying enabled")
	}

	advanceVideo := func(wantIdx int) {
		t.Helper()
		cur := p.list[p.idx]
		cur.resume = 12 * time.Second
		a.followVideo()
		cur.resume = 100 * time.Millisecond
		a.followVideo()

		drainPostedUntil(t, a, 2*time.Second, func() bool {
			return p.idx == wantIdx
		})

		// Simulate the newly selected video finishing prepare() in the background.
		next := p.list[wantIdx]
		if next.vp == nil {
			ready(t, next)
			a.fill()
		}
		if next.vp == nil || !next.vp.Playing() || a.paused {
			t.Fatalf("video %d not actively playing after tray auto-next: vp=%v playing=%v paused=%v",
				wantIdx, next.vp != nil, next.vp != nil && next.vp.Playing(), a.paused)
		}
	}

	// Video 1 loops -> advances to Video 2 and plays; Video 2 loops -> Video 3 and plays.
	advanceVideo(1)
	advanceVideo(2)

	// Disabling trayKeepsPlaying pauses on tray hide and stops followAway.
	a.trayKeepsPlaying = false
	a.pauseForTray()
	if !a.paused {
		t.Fatal("pauseForTray did not pause when trayKeepsPlaying is off")
	}
	if a.awayStop != nil {
		t.Fatal("followAway stayed running after pauseForTray paused playback")
	}
}

// Verify followAway runs only while a window is away AND playback is active,
// stops its ticker goroutine cleanly on focus/pause/blurPause/restore, and
// avoids wasted ticks while focused or paused.
func TestFollowAwayLifecycleAndCleanup(t *testing.T) {
	t.Parallel()
	p := stub("推荐", 2)
	a := withRoots(&app{
		pages:  []*page{p},
		posted: make(chan func(), 64),
	})
	ready(t, p.list[0])
	t.Cleanup(func() {
		a.followAway(false)
		if p.list[0].vp != nil {
			p.list[0].vp.Close()
		}
	})
	a.sync()

	// Focused and visible: no background ticker.
	if a.awayStop != nil {
		t.Fatal("followAway started while window was focused and visible")
	}

	// Losing focus while playing starts followAway.
	a.awayMainOff = true
	a.syncFollowAway()
	stop1 := a.awayStop
	if stop1 == nil {
		t.Fatal("followAway did not start when focused window blurred while playing")
	}

	// Pausing while blurred stops followAway cleanly.
	a.toggle()
	if a.awayStop != nil {
		t.Fatal("followAway stayed running while paused and blurred")
	}
	select {
	case <-stop1:
	default:
		t.Fatal("first followAway stop channel was not closed on pause")
	}

	// Resuming while still blurred restarts followAway.
	a.toggle()
	stop2 := a.awayStop
	if stop2 == nil {
		t.Fatal("followAway did not restart when resumed while blurred")
	}

	// blurAction=pause pauses playback and stops followAway.
	a.blurAction = blurPause
	a.leftApp()
	if !a.paused || a.awayStop != nil {
		t.Fatalf("after blurPause leftApp: paused=%v awayStop=%v", a.paused, a.awayStop != nil)
	}
	select {
	case <-stop2:
	default:
		t.Fatal("second followAway stop channel was not closed on blurPause")
	}

	// Returning focus resumes playback and keeps followAway stopped.
	a.awayMainOff = false
	a.cameBack()
	if a.paused {
		t.Fatal("cameBack did not resume playback paused by blurPause")
	}
	if a.awayStop != nil {
		t.Fatal("followAway running after window regained focus")
	}

	// Minimizing starts followAway; restoring stops it cleanly.
	a.awayMainMin = true
	a.syncFollowAway()
	stop3 := a.awayStop
	if stop3 == nil {
		t.Fatal("followAway did not start on minimize")
	}
	a.awayMainMin = false
	a.syncFollowAway()
	if a.awayStop != nil {
		t.Fatal("followAway stayed running after restore")
	}
	select {
	case <-stop3:
	default:
		t.Fatal("third followAway stop channel was not closed on restore")
	}
}
