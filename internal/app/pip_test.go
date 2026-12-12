package app

import (
	"math"
	"path/filepath"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"douyin/internal/dy"
	livepkg "douyin/internal/live"
)

func TestPipTooltip(t *testing.T) {
	a := withRoots(&app{pages: []*page{stub("推荐", 2)}})
	ready(t, a.feed.list[0])
	a.setPip(true)
	var bg, fg ui.Color
	pt := ui.NewTester(func(c *ui.Context) {
		a.pipView(c)
		bg, fg = c.Theme().Inverse, c.Theme().InverseText
	}, 480, 270)
	pt.Move(100, 80)
	pt.Frame()
	r, ok := pt.Find("取消置顶")
	if !ok {
		t.Fatal("pin button missing")
	}
	pt.Move(r.X+r.W/2, r.Y+r.H/2)
	pt.Advance(time.Second)
	pt.Frame()
	if !pt.HasText("取消置顶") {
		t.Fatal("hovering the pin did not show its tooltip")
	}
	brightness := func(c ui.Color) int { return (299*int(c.R) + 587*int(c.G) + 114*int(c.B)) / 1000 }
	if bg.A != 255 || fg.A != 255 || math.Abs(float64(brightness(bg)-brightness(fg))) < 150 {
		t.Fatalf("unreadable tooltip: background %v, text %v", bg, fg)
	}
}

func TestPipLoadingVideo(t *testing.T) {
	for _, mode := range []appMode{modeDouyin, modeTikTok} {
		t.Run(mode.String(), func(t *testing.T) {
			p := stub("推荐", 3)
			a := withRoots(&app{mode: mode, pages: []*page{p}})
			a.setPip(true)
			pt := newPipTester(a, 480, 270)
			pt.Move(240, 100)
			pt.Frame()
			if pt.HasText("在主窗口里") || !pt.HasText("正在加载…") {
				t.Fatalf("waiting for video: %q", pt.Texts())
			}
			if err := pt.Click("下一个"); err != nil || p.idx != 1 {
				t.Fatalf("next while loading: index %d, click: %v", p.idx, err)
			}
			pt.Key(0, ui.KeyDown)
			if p.idx != 2 {
				t.Fatal("↓ could not skip a loading video")
			}
			p.list = nil
			pt.Frame()
			if !pt.HasText("在主窗口里选一个视频播放") {
				t.Fatalf("empty feed: %q", pt.Texts())
			}
		})
	}
}

func TestPipSpeed(t *testing.T) {
	p := stub("推荐", 2)
	ready(t, p.list[0])
	a := withRoots(&app{pages: []*page{p}})
	a.setPip(true)
	pt := newPipTester(a, 270, 480)
	pt.Move(100, 100)
	pt.Frame()
	if r, ok := pt.Find("关闭小窗"); !ok || r.X+r.W > 270 {
		t.Fatalf("close button outside portrait window: %+v", r)
	}
	if err := pt.Click("倍速：1.0x"); err != nil || a.playSpeed() != 1.25 {
		t.Fatalf("short video speed %g, click: %v", a.playSpeed(), err)
	}
	a.setSpeed(a.mode, 2)
	pt.Frame()
	if err := pt.Click("倍速：2.0x"); err != nil || a.playSpeed() != 1 {
		t.Fatalf("speed after wrapping %g, click: %v", a.playSpeed(), err)
	}
	p.list[0].v.Live = &dy.Live{}
	pt.Frame()
	if _, ok := pt.Find("倍速：1.0x"); ok {
		t.Fatal("speed control on live video")
	}
}

func TestBiliPipSpeed(t *testing.T) {
	a, _ := biliPipApp(t)
	bp := a.bili.player
	a.setPip(true)
	a.biliSetSpeedFor(bp, 1.25)
	pt := newPipTester(a, 480, 270)
	pt.Move(240, 100)
	pt.Frame()
	if err := pt.Click("倍速：1.25x"); err != nil || a.biliSpeedFor(bp) != 1.5 {
		t.Fatalf("B 站 speed %g, click: %v", a.biliSpeedFor(bp), err)
	}
}

func TestMyLivePipVolume(t *testing.T) {
	env := newMyLiveTestEnv(t)
	a := env.a
	a.switchMode(modeLive)
	a.liveOpenRoomInSlot(0, livepkg.PlatformHuya, "1001", "", "", "", "")
	env.settle()
	a.liveTogglePip(0)
	a.liveSetCellVolume(a.ml, 0, 0.5)
	pt := newPipTester(a, 480, 270)
	pt.Move(240, 100)
	pt.Frame()
	if _, ok := pt.Find("倍速：1.0x"); ok {
		t.Fatal("speed control on MyLive")
	}
	pt.HoldModifiers(ui.Alt)
	pt.Wheel(240, 100, 0, 40)
	if v := a.ml.cells[0].volume; v != 0.4 || a.volume != 1 {
		t.Fatalf("Alt+wheel in a single room: cell %g, main %g", v, a.volume)
	}
}

func TestPipPictureDoubleClick(t *testing.T) {
	p := stub("推荐", 2)
	ready(t, p.list[0])
	a := withRoots(&app{pages: []*page{p}})
	a.setPip(true)
	pt := newPipTester(a, 480, 270)
	pt.Frame()
	pt.Press(240, 100)
	pt.Move(260, 100)
	pt.Release(240, 100)
	pt.ClickAt(240, 100)
	if !a.paused || !a.pipOn {
		t.Fatal("first click after dragging did not pause in PiP")
	}
	pt.Press(240, 100)
	pt.Move(260, 100)
	pt.Release(240, 100)
	if !a.paused || !a.pipOn {
		t.Fatal("drag after a click resumed playback or left PiP")
	}
	pt.Advance(time.Second)
	pt.ClickAt(240, 100)
	pt.ClickAt(240, 100)
	if !a.paused || a.pipOn {
		t.Fatalf("double click: paused %v, PiP %v", a.paused, a.pipOn)
	}
}

// #371: in 小窗 the wheel and ↑/↓ go to the next or previous video as its
// 上一个 and 下一个 do, at most once in 400 ms, and the player's keys work
// there: → seeks, ⇧= turns the sound up.
func TestPipWheelAndKeys(t *testing.T) {
	t.Parallel()
	p := stub("推荐", 4)
	for _, s := range p.list {
		ready(t, s)
	}
	now := time.Unix(1000, 0)
	a := withRoots(&app{pages: []*page{p}, now: func() time.Time { return now }})
	a.setPip(true)
	pt := newPipTester(a, 480, 270)
	pt.Frame()

	pt.Wheel(240, 120, 0, 40)
	pt.Frame()
	if p.idx != 1 {
		t.Fatalf("the wheel down in 小窗: playing %d, want 1", p.idx)
	}
	pt.Wheel(240, 120, 0, 40) // the same turn's next notch
	pt.Frame()
	if p.idx != 1 {
		t.Fatalf("a second notch within 400 ms went on to %d", p.idx)
	}
	now = now.Add(500 * time.Millisecond)
	pt.Key(0, ui.KeyDown)
	pt.Frame()
	if p.idx != 2 {
		t.Fatalf("↓ in 小窗: playing %d, want 2", p.idx)
	}
	now = now.Add(500 * time.Millisecond)
	pt.Wheel(240, 120, 0, -40)
	pt.Frame()
	if p.idx != 1 {
		t.Fatalf("the wheel up in 小窗: playing %d, want 1", p.idx)
	}

	now = now.Add(500 * time.Millisecond)
	a.setVolume(0.5, false)
	pt.HoldModifiers(ui.Alt)
	pt.Wheel(240, 120, 0, 40)
	pt.HoldModifiers(0)
	if p.idx != 1 || math.Abs(a.volume-0.4) > 0.001 {
		t.Fatalf("Alt+wheel: index %d, volume %g", p.idx, a.volume)
	}
	a.setVolume(0.5, false)
	pt.Key(ui.Shift, ui.KeyEqual)
	pt.Frame()
	if a.volume < 0.55 {
		t.Fatalf("⇧= in 小窗 left the volume at %v", a.volume)
	}
}

// #371: 小窗方向 fixed to 竖屏 or 横屏 keeps 小窗 9:16 or 16:9 as videos of
// either shape play; 自动 shapes it to each. 小窗's bar goes through them,
// and the choice is kept across a restart.
func TestPipShape(t *testing.T) {
	t.Parallel()
	file := filepath.Join(t.TempDir(), "settings.json")
	p := stub("推荐", 2)
	ready(t, p.list[0])
	a := withRoots(&app{pages: []*page{p}})
	a.loadSettings(file)
	a.setPip(true)
	pt := newPipTester(a, 480, 270)
	pt.Move(240, 100)
	pt.Frame()

	shapedTo := func(vw, vh int) float64 {
		a.fitPip(vw, vh)
		return a.pipRatio
	}
	if r := shapedTo(1080, 1920); math.Abs(r-9.0/16) > 0.01 {
		t.Fatalf("自动, a portrait video: 小窗 %.3f", r)
	}
	if r := shapedTo(1920, 1080); math.Abs(r-16.0/9) > 0.01 {
		t.Fatalf("自动, a landscape video: 小窗 %.3f", r)
	}
	for _, want := range []struct {
		shape string
		ratio float64
	}{{"portrait", 9.0 / 16}, {"landscape", 16.0 / 9}} {
		if err := pt.Click("小窗方向：" + map[string]string{"portrait": "自动", "landscape": "竖屏"}[want.shape]); err != nil {
			t.Fatal(err)
		}
		pt.Frame()
		if a.pipShape != want.shape {
			t.Fatalf("小窗方向 is %q, want %q", a.pipShape, want.shape)
		}
		for _, v := range [][2]int{{1920, 1080}, {1080, 1920}, {1280, 720}} {
			if r := shapedTo(v[0], v[1]); math.Abs(r-want.ratio) > 0.01 {
				t.Fatalf("%s, a %d×%d video: 小窗 %.3f, want %.3f", want.shape, v[0], v[1], r, want.ratio)
			}
		}
	}

	flushTestSettings(t, a)
	next := &app{}
	next.loadSettings(file)
	if next.pipShape != "landscape" {
		t.Fatalf("after a restart 小窗方向 is %q", next.pipShape)
	}
}
