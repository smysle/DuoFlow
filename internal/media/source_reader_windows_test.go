//go:build windows

package media

import (
	"context"
	"errors"
	"testing"
	"testing/synctest"
	"time"

	"github.com/egoist/mygo/ui"
)

// Model an error event after a successful open. Seek makes ui.VideoPlayer
// expose the failure through Err, just as mygo's Media Engine callback does.
type rejectedVideo struct{ reenteringDecoder }

func (*rejectedVideo) Seek(time.Duration) (time.Duration, error) {
	return 0, errors.New("video: Media Foundation could not play the video (error 4, 0xc00d5212)")
}

func TestWindowsSourceReaderLateRejection(t *testing.T) {
	for _, action := range []string{"play", "cancel", "fail"} {
		t.Run(action, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				isolatePlayback(t)
				vp, err := ui.NewVideoPlayer(&rejectedVideo{})
				if err != nil {
					t.Fatal(err)
				}
				l := newLive(vp, nil, true, StreamOptions{})
				defer l.Close()
				resume := make(chan struct{})
				failed := errors.New("reader download failed")
				calls := 0
				l.fallback = &readerFallback{open: func(ctx context.Context) (*Live, error) {
					calls++
					select {
					case <-ctx.Done():
						return nil, ctx.Err()
					case <-resume:
					}
					if action == "fail" {
						return nil, failed
					}
					p, err := NewSourcePlayer(&reenteringDecoder{})
					if err != nil {
						return nil, err
					}
					p.Pause()
					return newLive(p, nil, true, StreamOptions{}), nil
				}}
				l.SetMuted(false)
				l.SetSpeed(2)
				l.SetLoop(true)
				l.Play()
				l.Seek(time.Second)
				if _, err := l.Frame(); err != nil {
					t.Fatal(err)
				}
				l.Sync()
				l.Sync()
				synctest.Wait()
				if calls != 1 || l.UsedSourceReader() {
					t.Fatalf("pending retry: opens=%d, switched=%v", calls, l.UsedSourceReader())
				}
				if action == "cancel" {
					l.Close()
					if !ShutdownPlayback(time.Second) || l.Player() != nil {
						t.Fatal("reader download survived Close")
					}
					return
				}
				close(resume)
				synctest.Wait()
				l.Sync()
				if action == "fail" {
					if _, err := l.Frame(); err != failed {
						t.Fatalf("reader failure: %v", err)
					}
					return
				}
				l.Sync()
				p := l.SourcePlayer()
				if p == nil || !l.UsedSourceReader() || !p.Playing() || p.Muted() || !p.Loop() || p.Rate() != 2 || l.Position() != time.Second {
					t.Fatalf("reader did not inherit playback at %v", l.Position())
				}
			})
		})
	}
}
