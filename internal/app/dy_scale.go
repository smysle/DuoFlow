package app

import (
	"fmt"
	"math"
	"sync"

	"github.com/egoist/mygo/ui"
)

// dyScaleMode controls how a Douyin/TikTok live stream or video fills its stage (#455).
type dyScaleMode uint8

const (
	dyScaleFit dyScaleMode = iota
	dyScaleCover
	dyScaleStretch
	dyScale125
	dyScale150
	dyScale175
	dyScale200
)

const (
	dyZoomMin  float32 = 1.0
	dyZoomMax  float32 = 3.0
	dyZoomStep float32 = 0.1
)

type dyZoomState struct {
	zoom     float32
	panX     float32
	panY     float32
	dragX    float32
	dragY    float32
	dragging bool
}

var (
	dyZoomMu     sync.Mutex
	dyZoomStates = map[*app]*dyZoomState{}
)

func (a *app) dyZoom() *dyZoomState {
	dyZoomMu.Lock()
	defer dyZoomMu.Unlock()
	st := dyZoomStates[a]
	if st == nil {
		st = &dyZoomState{zoom: dyZoomMin}
		dyZoomStates[a] = st
	}
	return st
}

func (a *app) hasCustomZoom() bool {
	return a.dyZoom().zoom > 1.005
}

func (a *app) effectiveVideoZoom() float32 {
	if st := a.dyZoom(); st.zoom > 1.005 {
		return st.zoom
	}
	return a.dyScale.option().zoom
}

func (a *app) resetVideoZoom() {
	st := a.dyZoom()
	st.zoom = dyZoomMin
	st.panX, st.panY = 0, 0
	st.dragging = false
}

func (a *app) setVideoZoom(z float32) {
	st := a.dyZoom()
	z = max(dyZoomMin, min(dyZoomMax, z))
	if z <= 1.01 {
		z = dyZoomMin
		st.panX, st.panY = 0, 0
		if a.dyScale.option().zoom > 1 {
			a.dyScale = dyScaleFit
		}
	}
	st.zoom = float32(math.Round(float64(z)*100) / 100)
	pct := int(math.Round(float64(st.zoom) * 100))
	a.toast = fmt.Sprintf("画面缩放：%d%%", pct)
}

// handleVideoZoomInput intercepts Ctrl/Cmd+Wheel and trackpad pinch gestures
// over the Douyin/TikTok video stage so they zoom the video instead of stepping
// to the previous/next feed item (#484).
func (a *app) handleVideoZoomInput(ev ui.InputEvent) bool {
	switch ev.Kind {
	case ui.InputZoom:
		if ev.Scale <= 0 {
			return false
		}
		a.setVideoZoom(a.effectiveVideoZoom() * ev.Scale)
		return true
	case ui.InputScroll:
		if ev.Mods&(ui.Ctrl|ui.Super) == 0 {
			return false
		}
		if ev.Momentum || ev.DY == 0 {
			return true
		}
		var delta float32
		if ev.Precise {
			delta = -ev.DY / 160
		} else {
			delta = onOff(ev.DY < 0, dyZoomStep, -dyZoomStep)
		}
		a.setVideoZoom(a.effectiveVideoZoom() + delta)
		return true
	default:
		return false
	}
}

type dyScaleOption struct {
	mode  dyScaleMode
	label string
	fit   ui.Fit
	zoom  float32
}

var dyScaleOptions = []dyScaleOption{
	{mode: dyScaleFit, label: "适应", fit: ui.Contain, zoom: 1},
	{mode: dyScaleCover, label: "铺满", fit: ui.Cover, zoom: 1},
	{mode: dyScaleStretch, label: "拉伸", fit: ui.FillBox, zoom: 1},
	{mode: dyScale125, label: "125%", fit: ui.Contain, zoom: 1.25},
	{mode: dyScale150, label: "150%", fit: ui.Contain, zoom: 1.5},
	{mode: dyScale175, label: "175%", fit: ui.Contain, zoom: 1.75},
	{mode: dyScale200, label: "200%", fit: ui.Contain, zoom: 2},
}

func (m dyScaleMode) option() dyScaleOption {
	if int(m) < len(dyScaleOptions) {
		return dyScaleOptions[m]
	}
	return dyScaleOptions[0]
}

func (m dyScaleMode) fit() ui.Fit     { return m.option().fit }
func (m dyScaleMode) isDefault() bool { return m == dyScaleFit }

// renderStageVideo paints the stage video using the active dyScale mode and
// any Ctrl/Cmd+Wheel zoom & pan (#455, #484), strictly clipping enlarged frames
// to the stage bounds.
func (a *app) renderStageVideo(c *ui.Context, vp videoPlayer, viewport ui.Element, radius float32) {
	st := a.dyZoom()
	zoom := a.effectiveVideoZoom()
	renderScaledVideoWithPan(c, &a.mainVideo, vp, a.dyScale.fit(), zoom, &st.panX, &st.panY, viewport, radius)
}

func renderScaledVideo(c *ui.Context, surface *nativeSurface, vp videoPlayer, mode dyScaleMode, viewport ui.Element, radius float32) {
	opt := mode.option()
	renderScaledVideoWithPan(c, surface, vp, opt.fit, opt.zoom, nil, nil, viewport, radius)
}

func renderScaledVideoWithPan(c *ui.Context, surface *nativeSurface, vp videoPlayer, fit ui.Fit, zoom float32, panX, panY *float32, viewport ui.Element, radius float32) {
	if zoom <= 1 {
		if panX != nil {
			*panX = 0
		}
		if panY != nil {
			*panY = 0
		}
		surface.videoFit(c, vp, fit, ui.Element{}, radius).Fill().Fit(fit)
		return
	}
	stage := ui.Box(c.Key("dy-scale-stage")).Fill().Clip().PassThrough()
	last := stage.LayoutBounds()
	if (last.W <= 0 || last.H <= 0) && viewport.Valid() {
		if b := viewport.Bounds(); b.W > 0 && b.H > 0 {
			last = b
		}
	}
	stage.Draw(func(p *ui.Painter, r ui.Rect) {
		if r.W != last.W || r.H != last.H {
			p.After(0)
		}
	})
	stage.Children(func() {
		el := surface.videoFit(c, vp, fit, stage, radius).Fit(fit)
		if last.W > 0 && last.H > 0 {
			zw, zh := last.W*zoom, last.H*zoom
			var ox, oy float32
			if panX != nil && panY != nil {
				limitX, limitY := max(0, (zw-last.W)/2), max(0, (zh-last.H)/2)
				*panX = max(-limitX, min(*panX, limitX))
				*panY = max(-limitY, min(*panY, limitY))
				ox, oy = *panX, *panY
			}
			el.Absolute().Left((last.W-zw)/2 + ox).Top((last.H-zh)/2 + oy).Size(zw, zh)
		} else {
			el.Fill()
		}
	})
}

// dyScaleCompact reports whether the 画面 chip should use its short label so it
// fits alongside sibling controls on narrower stages (live bars have a wider
// base because of the live viewer badge, 弹幕, and 互动 chips).
func dyScaleCompact(w float32, live bool) bool {
	if w <= 0 {
		return false
	}
	if live {
		return w < 900
	}
	return w < 700
}

// scaleMenu renders the 画面 scale/aspect/zoom selector chip and popover in the
// Douyin/TikTok player bar for both live streams and VOD videos (#455, #484).
func (a *app) scaleMenu(c *ui.Context, w float32, live bool) {
	opt := a.dyScale.option()
	customZoom := a.hasCustomZoom()
	activeLabel := opt.label
	if customZoom {
		activeLabel = fmt.Sprintf("%d%%", int(math.Round(float64(a.effectiveVideoZoom())*100)))
	}
	active := !a.dyScale.isDefault() || customZoom
	compact := dyScaleCompact(w, live)
	shown := "画面"
	if active && !compact {
		shown = "画面 · " + activeLabel
	}
	b := ui.ButtonBase(c.Key("scale")).Height(28).PaddingX(10).Radius(8).Center().FocusRing(false).Label(tl("画面：" + activeLabel))
	if b.Hovered() || a.scaleOpen {
		b.Background(ui.RGBA(255, 255, 255, 0.12))
	}
	color := ui.RGBA(255, 255, 255, 0.55)
	if active || a.scaleOpen {
		color = white
	}
	b.Children(func() {
		ui.Text(c, tl(shown)).FontSize(12.5).FontWeight(600).TextColor(color).SingleLine()
	})
	if b.Clicked() {
		a.scaleOpen = !a.scaleOpen
		if a.scaleOpen {
			a.qualityOpen, a.speedOpen, a.volumeOpen, a.dmSettingsOpen, a.chaptersOpen, a.subtitleOpen = false, false, false, false, false, false
		}
	}
	barMenu(c, "scale-menu", b, &a.scaleOpen, 96, func() {
		if customZoom {
			if choice(c, "重置缩放", false).Clicked() {
				a.resetVideoZoom()
				a.dyScale = dyScaleFit
				a.scaleOpen = false
			}
		}
		for _, o := range dyScaleOptions {
			if choice(c, o.label, !customZoom && o.mode == a.dyScale).Clicked() {
				a.resetVideoZoom()
				a.dyScale = o.mode
				a.scaleOpen = false
			}
		}
	})
}
