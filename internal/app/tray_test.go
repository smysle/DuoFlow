package app

import (
	"path/filepath"
	"slices"
	"testing"

	"github.com/egoist/mygo"
)

type fakeTray struct {
	onClick      func()
	onRightClick func()
	menu         *mygo.Menu
	popUps       int
	destroyed    bool
}

func (f *fakeTray) OnClick(fn func()) func() {
	f.onClick = fn
	return func() { f.onClick = nil }
}

func (f *fakeTray) OnRightClick(fn func()) func() {
	f.onRightClick = fn
	return func() { f.onRightClick = nil }
}

func (f *fakeTray) SetMenu(m *mygo.Menu) { f.menu = m }
func (f *fakeTray) PopUpMenu()           { f.popUps++ }
func (f *fakeTray) Destroy()             { f.destroyed = true }

func fakeTrayFactory() (func() (trayHandle, error), *[]*fakeTray) {
	var created []*fakeTray
	return func() (trayHandle, error) {
		tr := &fakeTray{}
		created = append(created, tr)
		return tr, nil
	}, &created
}

func TestAlwaysShowTrayLifecycle(t *testing.T) {
	factory, created := fakeTrayFactory()
	a := withRoots(&app{
		pages:   []*page{stub("推荐", 1)},
		newTray: factory,
	})

	// Default (alwaysShowTray == false): launch sync creates no tray icon.
	a.syncTray()
	if len(*created) != 0 || a.tray != nil {
		t.Fatalf("expected no tray by default, got created=%d tray=%v", len(*created), a.tray)
	}

	// Hide to tray creates an icon; restore removes it when alwaysShowTray is off.
	if !a.hideToTray() {
		t.Fatal("hideToTray() returned false")
	}
	if len(*created) != 1 || a.tray == nil || !a.inTray {
		t.Fatalf("after hideToTray: created=%d tray=%v inTray=%v", len(*created), a.tray, a.inTray)
	}
	first := (*created)[0]
	a.showFromTray()
	if a.inTray || a.tray != nil || !first.destroyed {
		t.Fatalf("restore with alwaysShowTray=false should remove tray: inTray=%v tray=%v destroyed=%v", a.inTray, a.tray, first.destroyed)
	}

	// Live toggle ON creates tray icon immediately while window is visible.
	a.setAlwaysShowTray(true)
	if len(*created) != 2 || a.tray == nil {
		t.Fatalf("setAlwaysShowTray(true) did not create tray: created=%d tray=%v", len(*created), a.tray)
	}
	resident := (*created)[1]

	// Hide and restore keep the resident tray icon intact.
	if !a.hideToTray() {
		t.Fatal("hideToTray() failed with resident tray")
	}
	if len(*created) != 2 || resident.destroyed {
		t.Fatalf("hideToTray should reuse resident tray: created=%d destroyed=%v", len(*created), resident.destroyed)
	}
	resident.onClick()
	if a.inTray || a.tray != resident || resident.destroyed {
		t.Fatalf("tray click restore with alwaysShowTray=true failed: inTray=%v sameTray=%v destroyed=%v", a.inTray, a.tray == resident, resident.destroyed)
	}

	// Disabling alwaysShowTray while hidden in tray keeps tray until restore.
	if !a.hideToTray() {
		t.Fatal("second hideToTray() failed")
	}
	a.setAlwaysShowTray(false)
	if a.tray != resident || resident.destroyed {
		t.Fatalf("disabling alwaysShowTray while hidden must keep tray: sameTray=%v destroyed=%v", a.tray == resident, resident.destroyed)
	}
	a.showFromTray()
	if a.tray != nil || !resident.destroyed {
		t.Fatalf("restoring after disabling alwaysShowTray should destroy tray: tray=%v destroyed=%v", a.tray, resident.destroyed)
	}

	// Live toggle ON then OFF while visible destroys tray immediately.
	a.setAlwaysShowTray(true)
	if len(*created) != 3 || a.tray == nil {
		t.Fatalf("re-enabling alwaysShowTray failed: created=%d tray=%v", len(*created), a.tray)
	}
	third := (*created)[2]
	a.setAlwaysShowTray(false)
	if a.tray != nil || !third.destroyed {
		t.Fatalf("setAlwaysShowTray(false) while visible should destroy tray: tray=%v destroyed=%v", a.tray, third.destroyed)
	}

	// Quit tears down resident tray cleanly and refuses creating a new one.
	a.setAlwaysShowTray(true)
	if len(*created) != 4 || a.tray == nil {
		t.Fatalf("enable before quit failed: created=%d tray=%v", len(*created), a.tray)
	}
	fourth := (*created)[3]
	a.quitting = true
	a.syncTray()
	if a.tray != nil || !fourth.destroyed {
		t.Fatalf("quit should destroy resident tray: tray=%v destroyed=%v", a.tray, fourth.destroyed)
	}
	if a.makeTray() || len(*created) != 4 {
		t.Fatalf("makeTray while quitting should fail: created=%d", len(*created))
	}
}

func TestAlwaysShowTrayStartupPersistence(t *testing.T) {
	file := filepath.Join(t.TempDir(), "settings.json")
	a := withRoots(&app{pages: []*page{stub("推荐", 1)}})
	a.loadSettings(file)
	a.setAlwaysShowTray(true)
	if err := a.flushSettings(); err != nil {
		t.Fatalf("flushSettings: %v", err)
	}

	factory, created := fakeTrayFactory()
	reloaded := withRoots(&app{
		pages:   []*page{stub("推荐", 1)},
		newTray: factory,
	})
	reloaded.loadSettings(file)
	if !reloaded.alwaysShowTray {
		t.Fatal("alwaysShowTray did not persist across reload")
	}
	if len(*created) != 1 || reloaded.tray == nil || (*created)[0].destroyed {
		t.Fatalf("expected tray created on launch with alwaysShowTray=true: created=%d tray=%v", len(*created), reloaded.tray)
	}
}

func TestTrayMenuActionsVisibleAndHidden(t *testing.T) {
	factory, created := fakeTrayFactory()
	p := stub("推荐", 1)
	ready(t, p.list[0])
	quitCalled := false
	a := withRoots(&app{
		pages:   []*page{p},
		volume:  0.8,
		newTray: factory,
		quit:    func() { quitCalled = true },
	})
	a.setAlwaysShowTray(true)

	findItem := func(label string) *mygo.MenuItem {
		for _, item := range a.trayMenuItems() {
			if item.Label == label {
				return item
			}
		}
		return nil
	}
	menuLabels := func() []string {
		var out []string
		for _, item := range a.trayMenuItems() {
			if item.Label != "" {
				out = append(out, item.Label)
			}
		}
		return out
	}

	// Visible window: menu offers play/pause, mute, show, hide to tray, and quit.
	labels := menuLabels()
	for _, want := range []string{tl("暂停"), tl("静音"), tl("打开 MyDouyin"), tl("隐藏到托盘"), tl("退出")} {
		if !slices.Contains(labels, want) {
			t.Fatalf("visible trayMenuItems() = %v, missing %q", labels, want)
		}
	}

	// Play/pause toggles playback state and updates menu label.
	findItem(tl("暂停")).Click(nil, nil)
	if !a.paused {
		t.Fatal("clicking tray 暂停 did not pause playback")
	}
	if findItem(tl("播放")) == nil {
		t.Fatalf("expected tray 播放 after pause, got %v", menuLabels())
	}
	findItem(tl("播放")).Click(nil, nil)
	if a.paused {
		t.Fatal("clicking tray 播放 did not resume playback")
	}

	// Mute toggles audio state and updates menu label.
	findItem(tl("静音")).Click(nil, nil)
	if !a.muted {
		t.Fatal("clicking tray 静音 did not mute")
	}
	if findItem(tl("取消静音")) == nil {
		t.Fatalf("expected tray 取消静音 after mute, got %v", menuLabels())
	}
	findItem(tl("取消静音")).Click(nil, nil)
	if a.muted {
		t.Fatal("clicking tray 取消静音 did not unmute")
	}

	// Hide to tray hides window, pauses playback, and omits 隐藏到托盘 while hidden.
	findItem(tl("隐藏到托盘")).Click(nil, nil)
	if !a.inTray || !a.paused {
		t.Fatalf("隐藏到托盘 failed: inTray=%v paused=%v", a.inTray, a.paused)
	}
	if findItem(tl("隐藏到托盘")) != nil {
		t.Fatalf("hidden tray menu should omit 隐藏到托盘: %v", menuLabels())
	}

	// Show restores window and keeps resident tray icon.
	findItem(tl("打开 MyDouyin")).Click(nil, nil)
	if a.inTray || a.tray == nil || (*created)[0].destroyed {
		t.Fatalf("打开 MyDouyin failed: inTray=%v tray=%v destroyed=%v", a.inTray, a.tray, (*created)[0].destroyed)
	}

	// Quit invokes app.quit cleanly.
	findItem(tl("退出")).Click(nil, nil)
	if !quitCalled {
		t.Fatal("clicking tray 退出 did not call quit")
	}
}
