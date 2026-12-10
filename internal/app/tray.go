package app

import (
	_ "embed"
	"log"
	"time"

	"github.com/egoist/mygo"
)

// tray.png is logo.png at 32 pixels, the size a tray icon is drawn at.
//
//go:embed tray.png
var trayPNG []byte

// keepInTray decides what closing the main window does: with 关闭窗口时缩到
// 托盘 on it keeps the app (true), the video paused unless 缩到托盘时继续播放
// is on; off, or once a quit is under way, the window closes and the app
// with it.
func (a *app) keepInTray() bool {
	if !a.closeToTray || a.quitting {
		return false
	}
	a.pauseForTray()
	return true
}

// pauseForTray pauses what plays as the window goes to the tray, unless
// 缩到托盘时继续播放 keeps it playing, as for music (#362).
func (a *app) pauseForTray() {
	if !a.trayKeepsPlaying {
		a.pausePlayback()
	}
	a.syncFollowAway()
}

// minimizedToTray runs as the main window is minimized: with 最小化窗口时缩
// 到托盘 on (#362) the window goes on to the tray, as a close does with 关闭
// 窗口时缩到托盘. 小窗 minimizes the window itself, and 老板键 and a quit
// hide it their own way. Without a tray the window stays minimized.
func (a *app) minimizedToTray() {
	if !a.minimizeToTray || a.pipOn || a.bossHidden || a.quitting || a.inTray {
		return
	}
	if a.hideToTray() {
		a.pauseForTray()
	}
}

// pausePlayback pauses the player showing, if it plays, and returns what
// plays it on again; nil when nothing played.
func (a *app) pausePlayback() func() {
	toggle := a.playToggle()
	if toggle != nil {
		toggle()
	}
	return toggle
}

// playToggle is what pauses the player showing, nil while none plays.
func (a *app) playToggle() func() {
	var toggle func()
	switch {
	case a.isShortVideo():
		if !a.paused {
			toggle = a.toggle
		}
	case a.hgPlaying():
		if hp := a.hg.player; hp != nil && !hp.paused && !hp.finished {
			toggle = a.hgTogglePlay
		}
	case a.biliPlaying():
		if bp := a.bili.player; bp != nil && !bp.paused && !bp.finished {
			toggle = a.biliTogglePlay
		}
	case a.biliLivePlaying():
		if lp := a.bili.live; lp != nil && !lp.paused {
			toggle = a.biliToggleLivePlay
		}
	case a.ytPlaying():
		if yp := a.yt.player; yp != nil && !yp.paused && !yp.finished {
			toggle = a.ytTogglePlay
		}
	case a.rrPlaying():
		if rp := a.rr.player; rp != nil && !rp.paused && !rp.finished {
			toggle = a.rrTogglePlay
		}
	case a.tvPlaying() || a.tvLivePlaying():
		if tp := a.tv.player; tp != nil && !tp.paused && !tp.finished {
			toggle = a.tvTogglePlay
		}
	case a.pluginPlaying():
		if p := a.activePlugin(); p != nil && p.player != nil && !p.player.paused && !p.player.finished {
			toggle = a.pluginTogglePlay
		}
	}
	if toggle == nil && a.xmActivelyPlaying() {
		toggle = a.xmTogglePlay
	}
	return toggle
}

// What leaving the app for another's window does to what plays, as
// 切走窗口时 chooses (#220): nothing, a pause, or 小窗.
const (
	blurKeep  = ""
	blurPause = "pause"
	blurPip   = "pip"
)

var blurActions = []struct{ value, label string }{{blurKeep, "不处理"}, {blurPause, "自动暂停"}, {blurPip, "自动小窗播放"}}

// blurSettle is how long after the main window loses the keyboard the app
// looks whether it is still the active one: a window or a menu of its own
// that took the keyboard is not leaving it.
const blurSettle = 150 * time.Millisecond

// blurResumeClickWindow is how long after cameBack auto-resumes playback that
// the window-activating pointer click on a video surface or play/pause button
// is absorbed instead of immediately pausing playback again (#510).
const blurResumeClickWindow = 200 * time.Millisecond

// blurResumeDoubleWindow bounds how long after an absorbed click 1 on a
// long-video surface its paired click 2 (ev.Clicks == 2) skips videoInput's
// undo-toggle so double-clicking an unfocused video enters full screen while
// staying playing.
const blurResumeDoubleWindow = time.Second

// blurResumeClick tracks the single window-activating click paired with
// cameBack's auto-resume across both OS event orderings (focus-before-press and
// press-before-focus).
const (
	blurPressNone uint8 = iota
	blurPressPending
	blurPressAbsorbed
)

type blurResumeClick struct {
	armedAt  time.Time // non-zero while cameBack's auto-resume can still absorb a click
	press    uint8     // active primary press state on a video surface
	doubleAt time.Time // when videoInput absorbed click 1 so click 2 skips its undo-toggle
}

func (b *blurResumeClick) reset() { *b = blurResumeClick{} }

// cancelArmed clears an unused post-focus window (for example after a keyboard
// toggle) without disturbing a pointer press already held before cameBack.
func (b *blurResumeClick) cancelArmed() {
	b.armedAt = time.Time{}
	b.doubleAt = time.Time{}
}

func blurWithin(now, since time.Time, limit time.Duration) bool {
	if since.IsZero() {
		return false
	}
	d := now.Sub(since)
	return d >= 0 && d <= limit
}

func (b *blurResumeClick) arm(now time.Time) {
	b.doubleAt = time.Time{}
	if b.press == blurPressPending {
		b.press = blurPressAbsorbed
		b.armedAt = time.Time{}
		return
	}
	b.armedAt = now
}

func (b *blurResumeClick) onPointerDown(now time.Time, clicks int, blurPaused bool) {
	if clicks <= 1 {
		b.doubleAt = time.Time{}
	}
	b.press = blurPressNone
	if !b.armedAt.IsZero() {
		within := blurWithin(now, b.armedAt, blurResumeClickWindow)
		b.armedAt = time.Time{}
		if within && clicks <= 1 {
			b.press = blurPressAbsorbed
			return
		}
	}
	if blurPaused && clicks <= 1 {
		b.press = blurPressPending
	}
}

func (b *blurResumeClick) onPointerUp(now time.Time, clicks int, canceled, trackDouble bool) bool {
	absorbed := b.press == blurPressAbsorbed
	b.press = blurPressNone
	if absorbed {
		if !canceled && trackDouble {
			b.doubleAt = now
		}
		return true
	}
	if !canceled && trackDouble && clicks == 2 && blurWithin(now, b.doubleAt, blurResumeDoubleWindow) {
		b.doubleAt = time.Time{}
		return true
	}
	return false
}

func (b *blurResumeClick) consumeClick(now time.Time) bool {
	if b.armedAt.IsZero() {
		return false
	}
	within := blurWithin(now, b.armedAt, blurResumeClickWindow)
	b.armedAt = time.Time{}
	return within
}

// leftApp runs as the user goes to another app (#220): with 自动暂停 it
// pauses what plays, with 自动小窗播放 it plays it on in 小窗, where
// there is one. 小窗 open already, 老板键 and a quit are left alone.
func (a *app) leftApp() {
	// The tray has its own say on what plays (缩到托盘时继续播放).
	if a.pipOn || a.bossHidden || a.inTray || a.quitting {
		return
	}
	a.blurClick.reset()
	switch a.blurAction {
	case blurPause:
		if a.blurResume == nil && (!a.isShortVideo() || a.cur().plays()) {
			a.blurResume = a.pausePlayback()
		}
	case blurPip:
		pip := a.isShortVideo() && a.cur().plays() || a.hgPlaying() || a.biliPlaying() || a.biliLivePlaying() // what 小窗 plays
		if pip && a.playToggle() != nil {
			a.setPip(true)
			a.blurPip = a.pipOn
		}
	}
	a.syncFollowAway()
}

// cameBack undoes leftApp as the main window has the keyboard again: what
// it paused plays on, unless it plays already, and the 小窗 it opened
// closes, the video back in the main window. What the user paused stays.
func (a *app) cameBack() {
	if resume := a.blurResume; resume != nil {
		a.blurResume = nil
		if a.playToggle() == nil {
			resume()
			a.blurClick.arm(a.clockNow())
		}
	}
	if a.blurPip {
		a.blurPip = false
		a.setPip(false)
	}
	a.syncFollowAway()
}

func (a *app) pauseOnScreenLock() {
	a.screenLocked = true
	a.screenLocks++
	if !a.isShortVideo() || a.cur().plays() {
		a.pausePlayback()
	}
	if sp, ok := a.sidePlayback(); ok && !sp.paused && sp.vp != nil && sp.vp.Playing() {
		sp.toggle()
	}
	a.syncFollowAway()
	a.syncAwake()
	a.redraw()
}

// pauseOnOpen captures whether playback should start paused when a stream
// finishes opening, even if the screen has unlocked by then.
func (a *app) pauseOnOpen() func() bool {
	locked, locks := a.screenLocked, a.screenLocks
	return func() bool { return locked || locks != a.screenLocks }
}

// bossKey is 老板键 (#48): it pauses and hides the window and its Dock or
// taskbar icon at once, behind the tray; pressed again, it brings the
// window back and plays on what it paused.
func (a *app) bossKey() {
	if a.bossHidden {
		resume := a.bossResume
		a.showFromTray()
		mygo.App.Focus() // the app was in the background as the key came
		if resume != nil {
			resume()
		}
		a.redraw()
		return
	}
	a.bossHidden, a.bossResume = true, a.pausePlayback()
	if !a.hideToTray() {
		a.bossHidden, a.bossResume = false, nil
	}
}

// applyBossKey takes 老板键's key system wide, as bound, in place of the
// one it took before.
func (a *app) applyBossKey() {
	if a.win == nil {
		return
	}
	want := ""
	if ks := a.bound(actBoss).combos; len(ks) > 0 {
		want = ks[0].accelerator()
	}
	if want == a.bossAcc && a.bossErr == "" {
		return
	}
	if a.bossAcc != "" {
		mygo.GlobalShortcut.Unregister(a.bossAcc)
	}
	a.bossAcc, a.bossErr = "", ""
	if want == "" {
		return
	}
	if err := mygo.GlobalShortcut.Register(want, a.bossKey); err != nil {
		log.Printf("douyin: 老板键 %s: %v", want, err)
		a.bossErr = "这个键被别的程序占用了，换一个"
		return
	}
	a.bossAcc = want
}

// trayHandle is the subset of *mygo.Tray used by desktop tray lifecycle and
// menu management, allowing deterministic unit tests without a native GUI loop.
type trayHandle interface {
	OnClick(fn func()) func()
	OnRightClick(fn func()) func()
	SetMenu(m *mygo.Menu)
	PopUpMenu()
	Destroy()
}

func defaultNewTray() (trayHandle, error) {
	return mygo.NewTray(mygo.TrayOptions{Icon: trayPNG, ToolTip: "MyDouyin"})
}

// syncTray reconciles the system tray icon with alwaysShowTray, inTray, and
// quitting: the icon stays visible while hidden in tray or while 托盘图标常驻
// is enabled, and is removed otherwise or once a quit is under way (#503).
func (a *app) syncTray() {
	if a.quitting || (!a.alwaysShowTray && !a.inTray) {
		a.destroyTray()
		return
	}
	a.makeTray()
}

func (a *app) setAlwaysShowTray(on bool) {
	a.alwaysShowTray = on
	a.syncTray()
}

func (a *app) destroyTray() {
	if a.tray == nil {
		return
	}
	tray := a.tray
	a.tray = nil
	tray.Destroy()
}

// hideWindowToTray hides a visible main window into the tray and pauses
// playback unless 缩到托盘时继续播放 is enabled (#503).
func (a *app) hideWindowToTray() {
	if a.inTray || a.quitting {
		return
	}
	if a.hideToTray() {
		a.pauseForTray()
	}
}

// onTrayClick handles left-clicking the tray icon: it restores a hidden window
// or focuses an already-visible window without removing a resident tray icon.
func (a *app) onTrayClick() {
	a.showFromTray()
}

// hideToTray hides the window, and its Dock icon, behind a tray icon whose
// click brings them back and whose menu quits, and reports whether it did:
// without a tray nothing could bring the window back, which stays. What
// plays there is followed as in a minimized window.
func (a *app) hideToTray() bool {
	if !a.makeTray() {
		return false
	}
	a.setPip(false)
	if a.win != nil {
		a.win.Hide()
		mygo.App.Dock.Hide()
	}
	a.inTray = true
	a.releaseIdleWebViews()
	a.scheduleHeapTrim()
	a.syncFollowAway()
	return true
}

// makeTray makes the tray icon once, and reports whether there is one.
func (a *app) makeTray() bool {
	if a.tray != nil {
		return true
	}
	if a.quitting {
		return false
	}
	create := a.newTray
	if create == nil {
		if a.win == nil {
			return false
		}
		create = defaultNewTray
	}
	tray, err := create()
	if err != nil {
		log.Printf("douyin: tray: %v", err)
		return false
	}
	a.tray = tray
	tray.OnClick(a.onTrayClick)
	tray.OnRightClick(func() {
		tray.SetMenu(mygo.NewMenu(a.trayMenuItems()))
		defer tray.SetMenu(nil)
		tray.PopUpMenu()
	})
	return true
}

func (a *app) trayPlayControl() (toggle func(), playing bool, ok bool) {
	if a.isShortVideo() {
		if p := a.cur(); p == nil || !p.plays() {
			return nil, false, false
		}
		return a.toggle, !a.paused, true
	}
	toggle = a.playPause(false, false)
	if toggle == nil {
		return nil, false, false
	}
	return toggle, a.trayIsPlaying(), true
}

func (a *app) trayIsPlaying() bool {
	if a.playToggle() != nil {
		return true
	}
	if a.mode == modeLive && a.livePlaying() && a.ml != nil {
		slotIdx := a.ml.focusedPlaySlot()
		if slotIdx >= 0 && slotIdx < len(a.ml.cells) {
			return !a.ml.cells[slotIdx].paused
		}
	}
	return false
}

func (a *app) trayIsMuted() bool {
	if a.mode == modeLive && a.livePlaying() && a.ml != nil {
		slotIdx := a.ml.focusedPlaySlot()
		if slotIdx >= 0 && slotIdx < len(a.ml.cells) {
			return a.liveEffectiveCellMuted(a.ml, slotIdx)
		}
	}
	return a.muted
}

func (a *app) trayMenuItems() []*mygo.MenuItem {
	var items []*mygo.MenuItem
	if a.xmPlaying() {
		pl := &a.xm.player
		title := xmFirstNonEmpty(pl.track.Title, pl.album.Title, tl("喜马拉雅"))
		subtitle := ""
		if pl.track.Title != "" {
			subtitle = xmFirstNonEmpty(pl.album.Title, pl.track.Author)
		}
		items = append(items, &mygo.MenuItem{
			Label:    rawStr(title),
			Subtitle: rawStr(subtitle),
			Disabled: true,
		})
		playLabel := "播放"
		if a.xmActivelyPlaying() {
			playLabel = "暂停"
		}
		items = append(items, &mygo.MenuItem{
			Label: tl(playLabel),
			Click: func(*mygo.MenuItem, *mygo.Window) {
				a.xmTogglePlay()
				a.redraw()
			},
		})
		if pl.canStep(-1) {
			items = append(items, &mygo.MenuItem{
				Label: tl("上一集"),
				Click: func(*mygo.MenuItem, *mygo.Window) {
					a.xmStepTrack(-1)
					a.redraw()
				},
			})
		}
		if pl.canStep(1) {
			items = append(items, &mygo.MenuItem{
				Label: tl("下一集"),
				Click: func(*mygo.MenuItem, *mygo.Window) {
					a.xmStepTrack(1)
					a.redraw()
				},
			})
		}
		items = append(items, &mygo.MenuItem{
			Label: tl("停止"),
			Click: func(*mygo.MenuItem, *mygo.Window) {
				a.xmStopAudio()
				a.redraw()
			},
		})
	} else if toggle, playing, ok := a.trayPlayControl(); ok {
		playLabel := "播放"
		if playing {
			playLabel = "暂停"
		}
		items = append(items, &mygo.MenuItem{
			Label: tl(playLabel),
			Click: func(*mygo.MenuItem, *mygo.Window) {
				toggle()
				a.redraw()
			},
		})
	}
	muteLabel := "静音"
	if a.trayIsMuted() {
		muteLabel = "取消静音"
	}
	items = append(items,
		&mygo.MenuItem{
			Label: tl(muteLabel),
			Click: func(*mygo.MenuItem, *mygo.Window) {
				a.cliMute()
				a.redraw()
			},
		},
		mygo.Separator(),
		&mygo.MenuItem{Label: tl("打开 MyDouyin"), Click: func(*mygo.MenuItem, *mygo.Window) { a.showFromTray() }},
	)
	if !a.inTray && !a.bossHidden {
		items = append(items, &mygo.MenuItem{
			Label: tl("隐藏到托盘"),
			Click: func(*mygo.MenuItem, *mygo.Window) { a.hideWindowToTray() },
		})
	}
	items = append(items,
		mygo.Separator(),
		&mygo.MenuItem{Label: tl("退出"), Click: func(*mygo.MenuItem, *mygo.Window) {
			if a.quit != nil {
				a.quit()
			}
		}},
	)
	return items
}

// showFromTray brings the window back from the tray, restored if it went
// there minimized, and tears down the tray icon unless 托盘图标常驻 is on.
func (a *app) showFromTray() {
	a.bossHidden, a.bossResume, a.inTray = false, nil, false
	if a.win != nil {
		mygo.App.Dock.Show()
		a.win.Show()
		a.win.Restore()
		mygo.App.Focus()
		a.win.Focus()
	}
	a.awayMainOff = false
	a.awayMainMin = a.win != nil && a.win.IsMinimized()
	a.syncFollowAway()
	a.syncTray()
}
