package media

import (
	"context"
	"io"
	"sync"
	"time"

	"github.com/egoist/mygo/audio"
)

var playback = newPlaybackGroup()

type playbackGroup struct {
	mu      sync.Mutex
	active  map[any]func()
	jobs    sync.WaitGroup
	mtaOnce sync.Once
	stopMTA func()
	drained chan struct{}
}

func newPlaybackGroup() *playbackGroup {
	return &playbackGroup{active: make(map[any]func()), drained: make(chan struct{})}
}

func (g *playbackGroup) add(key any, stop func()) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.active == nil {
		return false
	}
	g.jobs.Add(1)
	g.active[key] = stop
	return true
}

func (g *playbackGroup) done(key any) {
	g.mu.Lock()
	delete(g.active, key)
	g.mu.Unlock()
	g.jobs.Done()
}

// The opener stays counted until the fully initialized player has its own
// slot. A queued window update may never run once WM_CLOSE arrives.
func (g *playbackGroup) opening(parent context.Context) (context.Context, func()) {
	ctx, cancel := context.WithCancel(parent)
	if !g.add(&cancel, cancel) {
		cancel()
		return ctx, nil
	}
	return ctx, func() {
		cancel()
		g.done(&cancel)
	}
}

func trackLive(l *Live, err error) (*Live, error) {
	if err != nil {
		return nil, err
	}
	l.group = playback
	if !l.group.add(l, func() { l.Close() }) {
		l.group = nil
		l.Close()
		return nil, context.Canceled
	}
	return l, nil
}

func ShutdownPlayback(timeout time.Duration) bool {
	g := playback
	g.mu.Lock()
	active := g.active
	g.active = nil
	g.mu.Unlock()
	if active != nil {
		for _, stop := range active {
			go stop()
		}
		go func() {
			g.jobs.Wait()
			g.mtaOnce.Do(func() {})
			if g.stopMTA != nil {
				g.stopMTA()
			}
			close(g.drained)
		}()
	}
	select {
	case <-g.drained:
		return true
	case <-time.After(timeout):
		return false
	}
}

type audioSource interface {
	audio.Decoder
	io.Closer
}

type playbackAudio struct {
	audioSource
	group *playbackGroup
}

func newAudioPlayer(d audioSource) *audio.Player {
	playback.jobs.Add(1)
	return audio.NewPlayer(&playbackAudio{d, playback})
}

// mygo/audio calls this on its decoder goroutine after its last Read.
func (d *playbackAudio) Close() error {
	defer d.group.jobs.Done()
	return d.audioSource.Close()
}
