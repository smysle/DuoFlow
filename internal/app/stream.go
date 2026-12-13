package app

import (
	"errors"
	"io"
	"log"
	"time"

	"douyin/internal/media"
	"github.com/egoist/mygo/ui"
)

type videoPlayer interface {
	Play()
	Pause()
	Playing() bool
	Close()
	Err() error
	Size() (int, int)
}

// Both Media Foundation and the Source Reader presenter report the pictures
// they actually show to the same stall watchdog.
type streamEngine interface {
	videoPlayer
	Position() time.Duration
	Duration() time.Duration
	PictureCount() uint64
	Ready() bool
	Ended() bool
	Buffering() bool
	Muted() bool
}

// AVPlayer already schedules frames. Drawing its current one on the UI thread
// needs one RGBA buffer, without VideoPlayer's copied first/ahead/free frames.
// On Windows, the native player uses D3D11 shared textures. Source Reader
// supplies CPU pictures when the native player cannot decode the stream.
type streamPlayer struct {
	live                 *media.Live
	engine               streamEngine
	bitmap               *ui.Bitmap
	layer                *media.Layer
	native               bool
	width, height        int
	loop, paused, closed bool
	err                  error
	// lastUpdate is when the player last moved on, waitFrom since when it
	// has played with no new picture.
	lastUpdate, waitFrom time.Time
	lastPos              time.Duration
	hasPos               bool
	room                 bool // Douyin live room with automatic reconnection
	lastPictures         uint64
	// MYDOUYIN_VIDEO_DIAG: whether the picture was ready, and when the
	// position last moved on.
	diagReady bool
	diagMoved time.Time

	// Upstream byte progress while waiting for a picture (#408).
	// progressFn overrides live.BytesProgress in unit tests.
	progressFn func() (int64, time.Time)
	lastBytes  int64
	lastByteAt time.Time
}

// diagStall is the shortest stall MYDOUYIN_VIDEO_DIAG logs: a few frames.
const diagStall = 80 * time.Millisecond

// noPictureFor is how long a playing stream may show no new picture.
const noPictureFor = 20 * time.Second

var errNoPicture = errors.New("media: the stream sent no picture for 20 s")

// vodStallReload is how long an on-demand video may show no new picture
// before the feed opens it again: past the slowest start on a working line,
// 9.9 s in 36 (#121). vodReloadGap keeps a reopened stream to its own
// noPictureFor. vodSlowMaxWait caps how long a slow VOD actively receiving
// upstream bytes may wait for a picture before reload / error kicks in (#408).
const (
	vodStallReload = 10 * time.Second
	vodReloadGap   = 30 * time.Second
	vodSlowMaxWait = 60 * time.Second
)

const livePictureTimeout = 5 * time.Second

var errLivePictureStalled = errors.New("media: live picture stopped advancing for 5 s")

func newStreamPlayer(live *media.Live, loop bool) (*streamPlayer, error) {
	if vp := streamEngineFor(live); vp != nil {
		live.SetLoop(loop) // through live, which a cancel may be closing
		return &streamPlayer{live: live, engine: vp, loop: loop}, nil
	}
	f, err := live.Next()
	if err != nil {
		return nil, err
	}
	return &streamPlayer{live: live, bitmap: ui.NewBitmap(f.Image), loop: loop, width: f.Image.Bounds().Dx(), height: f.Image.Bounds().Dy()}, nil
}

// newNativePlayer is for media.OpenNative: AVPlayerLayer draws the first
// picture itself, so only wait until the item can play.
func newNativePlayer(live *media.Live, loop bool) (*streamPlayer, error) {
	w, h, err := live.WaitReady()
	if err != nil {
		return nil, err
	}
	return &streamPlayer{live: live, native: true, loop: loop, width: w, height: h}, nil
}

// Play and Pause leave live to the caller, which sets its sound first.
func (p *streamPlayer) Play() {
	if p.paused {
		p.lastUpdate = time.Time{}
	}
	p.paused = false
}
func (p *streamPlayer) Pause()        { p.paused = true }
func (p *streamPlayer) Playing() bool { return !p.paused && !p.closed && p.Err() == nil }
func (p *streamPlayer) Err() error {
	if p.err != nil {
		return p.err
	}
	if p.engine == nil {
		return nil
	}
	if p.live == nil {
		return p.engine.Err()
	}
	_, err := p.live.Frame()
	if err == io.EOF {
		return nil // engine playback handles the end separately
	}
	return err
}
func (p *streamPlayer) Size() (int, int) {
	if p.engine != nil {
		return p.engine.Size()
	}
	return p.width, p.height
}
func (p *streamPlayer) Close() {
	p.closed = true
	if p.layer != nil {
		p.layer.Close()
		p.layer = nil
	}
	p.bitmap = nil
	if p.live != nil {
		p.live.Close()
	}
}

func (p *streamPlayer) enableNative() {
	if !p.native || p.layer != nil || p.closed {
		return
	}
	var err error
	p.layer, err = p.live.NewLayer()
	if err != nil {
		p.fallback(err)
	}
}

func (p *streamPlayer) fallback(reason error) {
	log.Printf("native video unavailable, using pixels: %v", reason)
	if p.layer != nil {
		p.layer.Close()
		p.layer = nil
	}
	p.native = false
	if err := p.live.UsePixels(); err != nil {
		p.err = err
		return
	}
	if p.loop {
		p.live.Seek(p.live.Position())
	}
	p.waitFrom = time.Now()
}

// update also runs while listening with the picture hidden, so loops still happen.
func (p *streamPlayer) update() {
	if p.closed || (p.err != nil && !errors.Is(p.err, errNoPicture)) {
		return
	}
	if p.engine != nil {
		p.syncEngine()
		return
	}
	now := time.Now()
	if p.paused || now.Sub(p.lastUpdate) > time.Second {
		p.waitFrom = now
		p.resetByteProgress()
	}
	p.lastUpdate = now
	f, err := p.live.Frame()
	if err == io.EOF && p.loop {
		err = p.live.Rewind()
		p.waitFrom = now
		p.resetByteProgress()
	}
	if err != nil {
		p.err = err
		return
	}
	if f.Image != nil {
		if p.bitmap == nil {
			p.bitmap = ui.NewBitmap(f.Image)
		} else {
			p.bitmap.Update(f.Image)
		}
		p.waitFrom = now
		p.resetByteProgress()
		if errors.Is(p.err, errNoPicture) {
			p.err = nil
		}
	} else if (p.native && (p.layer == nil || p.layer.Ready() || p.layer.Hidden())) ||
		(!p.room && p.width == 0 && p.height == 0 && p.audioOnlyAdvancing()) { // no pixels to wait for before mounting, while hidden, or for audio-only playback
		p.waitFrom = now
		p.resetByteProgress()
		if errors.Is(p.err, errNoPicture) {
			p.err = nil
		}
	} else {
		p.noteByteProgress(now)
		if p.noPictureWait(now) > noPictureFor {
			p.err = errNoPicture
		}
	}
}

func (p *streamPlayer) audioOnlyAdvancing() bool {
	if p.live == nil {
		return false
	}
	pos := p.live.Position()
	advancing := p.hasPos && pos != p.lastPos && pos > 0
	p.lastPos, p.hasPos = pos, true
	return advancing
}

// watch fails an engine's player that has played where it shows with no
// picture for noPictureFor: none yet, a stream stuck buffering, or a video
// with sound that stands still. MyGo
// learns both only as it draws the player, so watch runs as video does.
func (p *streamPlayer) watch(c *ui.Context) {
	e, now := p.engine, c.Now()
	// MyGo holds a muted video still while it is out of sight or the
	// desktop asks for less motion, so only one with sound must move on.
	ready, buffering, playing, pos := e.Ready(), e.Buffering(), e.Playing(), e.Position()
	// Live owns an asynchronous replacement after Media Engine fails. The
	// failed engine cannot produce a picture during the bounded download.
	if !playing && p.live != nil && e.Err() != nil && p.Err() == nil {
		p.waitFrom, p.lastUpdate = now, now
		c.After(100 * time.Millisecond)
		return
	}
	mustAdvance := playing && !e.Muted()
	if media.VideoDiag() {
		p.diag(now, ready, buffering, mustAdvance, pos)
	}
	p.watchState(now, ready, buffering, mustAdvance, pos, e.PictureCount())
	if !p.paused {
		if ready && !playing && !e.Ended() && e.Err() == nil {
			c.After(time.Second / 30) // No MF wakeups while the picture waits for sound.
		} else {
			c.After(500 * time.Millisecond)
		}
	}
}

// diag logs, for MYDOUYIN_VIDEO_DIAG, the picture becoming ready and each
// stall of a video that must move on: no frame built for dt, which Media
// Foundation asks for at each new picture, or the position standing still.
// It runs before watchState, so lastUpdate and lastPos are the last frame's.
func (p *streamPlayer) diag(now time.Time, ready, buffering, mustAdvance bool, pos time.Duration) {
	if ready != p.diagReady {
		p.diagReady = ready
		media.VideoDiagf("player ready=%v pos=%v", ready, pos)
	}
	if !mustAdvance || p.lastUpdate.IsZero() {
		p.diagMoved = now
		return
	}
	if dt := now.Sub(p.lastUpdate); dt > diagStall {
		media.VideoDiagf("player no frame for %v: pos=%v ready=%v buffering=%v", dt, pos, ready, buffering)
	}
	if pos != p.lastPos {
		if dt := now.Sub(p.diagMoved); dt > diagStall {
			media.VideoDiagf("player position stood %v at %v: ready=%v buffering=%v", dt, p.lastPos, ready, buffering)
		}
		p.diagMoved = now
	}
}

// watchState takes whether the video must be moving on: Media Foundation
// reports no buffering while it waits on a stream that stopped sending,
// so a video that must move on and does not is not playing, whatever the
// engine reports. pictures is how many pictures the engine has shown: a
// new one is playing, though the position stands where a seek Media
// Foundation never confirmed holds it (#310).
func (p *streamPlayer) watchState(now time.Time, ready, buffering, mustAdvance bool, pos time.Duration, pictures uint64) {
	advancing := p.hasPos && pos != p.lastPos
	p.lastPos, p.hasPos = pos, true
	newPicture := pictures != p.lastPictures
	p.lastPictures = pictures
	playing := ready && (advancing || newPicture || !buffering && !mustAdvance)
	if !p.room && !ready && advancing && pos > 0 {
		// Audio-only streams never deliver a video frame so ready stays false (#437).
		playing = true
	}
	timeout, stall := noPictureFor, errNoPicture
	if p.room && ready && !p.engine.Muted() {
		// MF's audio clock can advance while it presents the same texture.
		playing = newPicture
		timeout, stall = livePictureTimeout, errLivePictureStalled
	}
	if p.paused || now.Sub(p.lastUpdate) > time.Second || playing {
		p.waitFrom = now
		p.resetByteProgress()
		if (p.err == errNoPicture || p.err == errLivePictureStalled) && playing {
			p.err = nil
		}
	} else {
		p.noteByteProgress(now)
	}
	p.lastUpdate = now
	if p.err == nil && p.noPictureWait(now) >= timeout {
		p.err = stall
	}
}

func (p *streamPlayer) bytesProgress() (int64, time.Time) {
	if p.progressFn != nil {
		return p.progressFn()
	}
	if p.live != nil {
		return p.live.BytesProgress()
	}
	return 0, time.Time{}
}

func (p *streamPlayer) resetByteProgress() {
	p.lastBytes, _ = p.bytesProgress()
	p.lastByteAt = time.Time{}
}

func (p *streamPlayer) noteByteProgress(now time.Time) {
	if p.room {
		return
	}
	if b, _ := p.bytesProgress(); b > p.lastBytes {
		p.lastBytes = b
		p.lastByteAt = now
	}
}

// noPictureWait returns how long p has waited without a new picture. For VOD
// streams actively receiving upstream bytes, only zero-byte idle time counts
// up to vodSlowMaxWait so 50-150 KB/s links are not killed by the 10 s stall
// reopen while genuinely dead connections still reopen at 10 s (#408).
func (p *streamPlayer) noPictureWait(now time.Time) time.Duration {
	if p.waitFrom.IsZero() || now.Before(p.waitFrom) {
		return 0
	}
	total := now.Sub(p.waitFrom)
	if p.room || p.lastByteAt.IsZero() || total >= vodSlowMaxWait {
		return total
	}
	if now.Before(p.lastByteAt) {
		return 0
	}
	return now.Sub(p.lastByteAt)
}

// pictureWait is how long p had played with no new picture when it last
// moved on: it does not grow while nothing shows it, nor while a slow VOD
// is actively downloading bytes up to vodSlowMaxWait.
func pictureWait(p videoPlayer) time.Duration {
	if s, ok := p.(*streamPlayer); ok {
		return s.noPictureWait(s.lastUpdate)
	}
	return 0
}

func streamEngineFor(live *media.Live) streamEngine {
	if source := live.SourcePlayer(); source != nil {
		return source
	}
	if vp := live.Player(); vp != nil {
		return vp
	}
	return nil
}

func (p *streamPlayer) syncEngine() {
	if p.live == nil {
		return
	}
	p.live.Sync()
	if vp := streamEngineFor(p.live); vp != nil && vp != p.engine {
		p.engine = vp
		p.lastUpdate, p.waitFrom = time.Time{}, time.Time{}
		p.hasPos = false
	}
}

func video(c *ui.Context, p videoPlayer) ui.Element {
	if s, ok := p.(*streamPlayer); ok {
		if s.engine != nil {
			s.syncEngine()
			var element ui.Element
			switch e := s.engine.(type) {
			case *media.SourcePlayer:
				element = e.Draw(c)
			case *ui.VideoPlayer:
				element = ui.Video(c, e)
			}
			s.watch(c)
			return element
		}
		s.update()
		if s.Playing() || s.live.Seeking() {
			c.AnimationFrame()
		}
		if s.bitmap == nil {
			return ui.Box(c)
		}
		return ui.Image(c, s.bitmap)
	}
	if vp, ok := p.(*ui.VideoPlayer); ok {
		return ui.Video(c, vp)
	}
	return ui.Box(c)
}

const (
	// seekSpinnerAfter is how long a seek may wait for its data before the
	// stage shows a spinner: a seek into what is buffered ends within it.
	seekSpinnerAfter = 250 * time.Millisecond
	seekPollEvery    = 100 * time.Millisecond
)

// seekWait is a seek waiting for its data, from the seek (seekMedia) until
// the video plays on from it.
type seekWait struct {
	waits bool
	since time.Time     // the frame that first saw the seek, or the play after it
	pos   time.Duration // the position last seen, -1 before one
}

func (s *seekWait) start() { *s = seekWait{waits: true, pos: -1} }

// spinning tells whether the stage shows the spinner, given whether the video
// plays and its position, and ends the wait once the position moves on as
// playback does. A paused video waits for nothing yet: the wait starts over
// on play. It asks c to look again while the wait lasts.
func (s *seekWait) spinning(c *ui.Context, playing bool, pos time.Duration) bool {
	if !s.waits {
		return false
	}
	now := c.Now()
	movedOn := s.pos >= 0 && pos > s.pos && pos-s.pos < time.Second
	s.pos = pos
	if !playing || s.since.IsZero() {
		s.since = now
	}
	if !playing {
		return false
	}
	if movedOn {
		*s = seekWait{}
		return false
	}
	if wait := seekSpinnerAfter - now.Sub(s.since); wait > 0 {
		c.After(wait)
		return false
	}
	c.After(seekPollEvery)
	return true
}

// seekSpinner shows, over a stage, that a seek waits for its data.
func seekSpinner(c *ui.Context, key string) {
	ui.Column(c.Key(key)).Absolute().Top(0).Left(0).Right(0).Bottom(0).Center().PassThrough().ZIndex(13).Children(func() {
		ui.Box(c).Size(56, 56).Radius(28).Background(ui.RGBA(0, 0, 0, 0.55)).Center().PassThrough().Children(func() {
			ui.Spinner(c).Size(26, 26).TextColor(white).Label(tl("正在缓冲"))
		})
	})
}
