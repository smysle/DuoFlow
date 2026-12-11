package app

import (
	"fmt"
	"time"

	"github.com/egoist/mygo/ui"
)

type rotationTarget struct {
	item any
	part int
}

type videoRotation struct {
	target     rotationTarget
	player     videoPlayer
	turns      int
	keep       bool
	pressSince time.Time
	pressFired bool
}

func (r *videoRotation) show(target rotationTarget, player videoPlayer) {
	if target != r.target || player != r.player {
		r.pressSince = time.Time{}
		r.pressFired = false
	}
	if target != r.target && !r.keep {
		r.turns = 0
	}
	r.target, r.player = target, player
}

func (r *videoRotation) rotate(reset bool) {
	if r.player == nil {
		return
	}
	if reset {
		r.turns = 0
		return
	}
	r.turns = (r.turns + 1) % 4
}

func (r *videoRotation) angle(p videoPlayer) int {
	if p != nil && p == r.player {
		return r.turns
	}
	return 0
}

func (a *app) rotationVideo() (rotationTarget, videoPlayer) {
	switch {
	case a.hgPlaying() && a.hg.player != nil:
		p := a.hg.player
		vp := p.pl.vp
		if a.pipOn {
			vp = nil
		}
		return rotationTarget{p, p.epIdx}, vp
	case a.biliPlaying() && a.bili.player != nil:
		p := a.bili.player
		vp := p.pl.vp
		if a.pipOn { // 小窗 plays it: no button over 小窗播放中 (#297)
			vp = nil
		}
		if p.pgc != nil {
			return rotationTarget{p, p.pgcEpIdx}, vp
		}
		return rotationTarget{p, p.partIdx}, vp
	case a.biliLivePlaying() && a.bili.live != nil:
		p := a.bili.live
		if a.pipOn {
			return rotationTarget{p, 0}, nil
		}
		return rotationTarget{p, 0}, p.pl.vp
	case a.ytPlaying() && a.yt.player != nil:
		p := a.yt.player
		return rotationTarget{p, 0}, p.pl.vp
	case a.rrPlaying() && a.rr.player != nil:
		p := a.rr.player
		return rotationTarget{p, p.epIdx}, p.pl.vp
	case (a.tvPlaying() || a.tvLivePlaying()) && a.tv.player != nil:
		p := a.tv.player
		return rotationTarget{p, p.epIdx}, p.pl.vp
	case a.pluginPlaying():
		if p := a.activePlugin(); p != nil && p.player != nil {
			pl := p.player
			if pl.isAudioStage() {
				return rotationTarget{}, nil
			}
			return rotationTarget{pl, pl.epIdx}, pl.pl.vp
		}
	}
	if s := a.shownVideo(); s != nil && !s.v.IsAlbum() {
		if a.listen || a.pipOn {
			return rotationTarget{s, 0}, nil
		}
		return rotationTarget{s, 0}, s.vp
	}
	return rotationTarget{}, nil
}

func rotatedVideoSize[T int | float32](w, h T, turns int) (T, T) {
	if turns%2 != 0 {
		return h, w
	}
	return w, h
}

func rotatedVideo(c *ui.Context, player videoPlayer, turns int, fit ui.Fit) ui.Element {
	if turns == 0 {
		return video(c, player).Fit(fit)
	}
	if turns == 2 {
		return video(c, player).Fit(fit).Rotate(180)
	}
	stage := ui.Box(c.Key("rotated-video")).Clip()
	last := stage.LayoutBounds()
	stage.Draw(func(p *ui.Painter, r ui.Rect) {
		if r.W != last.W || r.H != last.H {
			p.After(0)
		}
	})
	stage.Children(func() {
		w, h := rotatedVideoSize(last.W, last.H, turns)
		video(c, player).Absolute().Left((last.W-w)/2).Top((last.H-h)/2).Size(w, h).Fit(fit).Rotate(float32(turns * 90))
	})
	return stage
}

const (
	rotationVODBottom  float32 = 64
	rotationButtonSize         = 32
	rotationHoldDelay          = 500 * time.Millisecond
)

var iconRotateVideo = strokeIcon(`<rect x="4" y="8" width="12" height="12" rx="2"/><path d="M10 4h5a5 5 0 0 1 5 5v3m-3-3 3 3 3-3"/>`)
var iconRotationLock = strokeIcon(`<path d="M16 10a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v8a2 2 0 0 0 2 2h3M10 4h5a5 5 0 0 1 5 5v3m-3-3 3 3 3-3"/><rect x="12" y="17" width="9" height="5" rx="1"/><path d="M14 17v-1a2.5 2.5 0 0 1 5 0v1"/>`)

func (a *app) canShowRotateButton() bool {
	return a.videoRotation.target.item != nil && !a.pipOn && !a.listen
}

func (a *app) rotateVideoButton(c *ui.Context) {
	r := &a.videoRotation
	if !a.canShowRotateButton() {
		r.pressSince = time.Time{}
		r.pressFired = false
		return
	}
	disabled := r.player == nil
	color := onOff(r.keep, vid.accent, white)
	if disabled {
		color = vid.faint
	}
	tip := onOff(r.keep, "旋转画面 · %d°（已锁定，长按解锁）", "旋转画面 · %d°（长按锁定角度）")
	b := iconButton(c.Key("rotate-video"), onOff(r.keep, iconRotationLock, iconRotateVideo), rotationButtonSize-16, color, "旋转画面").
		Tooltip(tl(fmt.Sprintf(tip, r.turns*90)))
	if disabled {
		b.Disabled(true)
		r.pressSince = time.Time{}
		r.pressFired = false
		return
	}
	clicked := b.Clicked()
	btn, down := b.PressedButton()
	primaryDown := down && btn == 0
	if b.Pressed() {
		if r.pressSince.IsZero() {
			r.pressSince = c.Now()
		}
		if !r.pressFired {
			remaining := rotationHoldDelay - c.Now().Sub(r.pressSince)
			if remaining > 0 {
				c.After(remaining)
			} else {
				r.keep = !r.keep
				r.pressFired = true
				c.After(0)
			}
		}
		return
	}
	if primaryDown {
		r.pressSince = time.Time{}
		return
	}
	if clicked && !r.pressFired {
		r.rotate(false)
	}
	r.pressSince = time.Time{}
	r.pressFired = false
}
