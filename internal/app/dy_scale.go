package app

import "github.com/egoist/mygo/ui"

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

// renderStageVideo paints the stage video using the active dyScale mode,
// strictly clipping enlarged zoom frames to the stage bounds.
func (a *app) renderStageVideo(c *ui.Context, vp videoPlayer, viewport ui.Element, radius float32) {
	renderScaledVideo(c, &a.mainVideo, vp, a.dyScale, viewport, radius)
}

func renderScaledVideo(c *ui.Context, surface *nativeSurface, vp videoPlayer, mode dyScaleMode, viewport ui.Element, radius float32) {
	opt := mode.option()
	if opt.zoom <= 1 {
		surface.videoFit(c, vp, opt.fit, ui.Element{}, radius).Fill().Fit(opt.fit)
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
		el := surface.videoFit(c, vp, opt.fit, stage, radius).Fit(opt.fit)
		if last.W > 0 && last.H > 0 {
			zw, zh := last.W*opt.zoom, last.H*opt.zoom
			el.Absolute().Left((last.W - zw) / 2).Top((last.H - zh) / 2).Size(zw, zh)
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
// Douyin/TikTok player bar for both live streams and VOD videos (#455).
func (a *app) scaleMenu(c *ui.Context, w float32, live bool) {
	opt := a.dyScale.option()
	active := !a.dyScale.isDefault()
	compact := dyScaleCompact(w, live)
	shown := "画面"
	if active && !compact {
		shown = "画面 · " + opt.label
	}
	b := ui.ButtonBase(c.Key("scale")).Height(28).PaddingX(10).Radius(8).Center().FocusRing(false).Label(tl("画面：" + opt.label))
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
		for _, o := range dyScaleOptions {
			if choice(c, o.label, o.mode == a.dyScale).Clicked() {
				a.dyScale = o.mode
				a.scaleOpen = false
			}
		}
	})
}
