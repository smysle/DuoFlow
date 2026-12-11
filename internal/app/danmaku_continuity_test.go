package app

import (
	"fmt"
	"math"
	"testing"
	"time"

	"douyin/internal/bili"
	"douyin/internal/dy"
)

func indexFlyingByText(flying []dmFlying) map[string]dmFlying {
	m := make(map[string]dmFlying, len(flying))
	for _, fl := range flying {
		m[fl.bullet.Text] = fl
	}
	return m
}

func assertNearX(t *testing.T, label string, got, want, tol float32) {
	t.Helper()
	if diff := float32(math.Abs(float64(got - want))); diff > tol {
		t.Fatalf("%s: x=%.3f, want %.3f (diff=%.3f > %.3f)", label, got, want, diff, tol)
	}
}

// #511: entering 2x speed (and returning to 1x, or stepping 1x -> 1.5x -> 0.75x)
// must preserve every in-flight bullet's exact lane and pixel position with
// zero layout rebuild, zero resurrected already-exited bullets, smooth
// continued movement, and collision-free lane tails for subsequent bullets.
func TestDanmakuSpeedChangeContinuityDouyinAndBili(t *testing.T) {
	t.Parallel()
	const (
		w float32 = 1280
		h float32 = 720
	)

	t.Run("Douyin_1x_2x_1x_and_no_resurrection", func(t *testing.T) {
		t.Parallel()
		a := &app{mode: modeDouyin, speeds: [modeCount]float64{1}}
		s := &slot{
			danmaku: []dy.Danmaku{
				{At: 1 * time.Second, Text: "早已飞完弹幕"}, // exits at 9s under 1x
				{At: 6 * time.Second, Text: "老弹幕一"},   // 50% across at 10s
				{At: 6500 * time.Millisecond, Text: "重复刷屏"},
				{At: 6700 * time.Millisecond, Text: "重复刷屏"},
				{At: 8 * time.Second, Text: "老弹幕二"}, // 25% across at 10s
				{At: 10500 * time.Millisecond, Text: "二倍速新弹幕"},
				{At: 13500 * time.Millisecond, Text: "切回一倍速新弹幕"},
			},
		}

		// Play at 1x up to 10s so "早已飞完弹幕" crosses and exits while the rest are mid-flight.
		for _, at := range []time.Duration{2 * time.Second, 7 * time.Second, 10 * time.Second} {
			flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, at, w, h, dmPointer{})
		}
		before2x, _ := flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 10*time.Second, w, h, dmPointer{})
		mBefore := indexFlyingByText(before2x)
		if _, leaked := mBefore["早已飞完弹幕"]; leaked {
			t.Fatalf("at 10s (1x): already-exited bullet still visible: %+v", mBefore["早已飞完弹幕"])
		}
		for _, name := range []string{"老弹幕一", "重复刷屏", "老弹幕二"} {
			if _, ok := mBefore[name]; !ok {
				t.Fatalf("at 10s (1x): missing expected active bullet %q in %+v", name, mBefore)
			}
		}
		if mBefore["重复刷屏"].n != 2 {
			t.Fatalf("at 10s (1x): expected 重复刷屏×2, got %+v", mBefore["重复刷屏"])
		}

		// Switch to 2x at 10s: zero lane change, <0.5px position continuity, zero resurrection.
		a.speeds[modeDouyin] = 2
		at2xSameFrame, _ := flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 10*time.Second, w, h, dmPointer{})
		m2x := indexFlyingByText(at2xSameFrame)
		if _, resurrected := m2x["早已飞完弹幕"]; resurrected {
			t.Fatalf("1x -> 2x resurrected already-exited bullet: %+v", m2x["早已飞完弹幕"])
		}
		if len(m2x) != len(mBefore) {
			t.Fatalf("1x -> 2x bullet count changed: before=%d after=%d (%+v)", len(mBefore), len(m2x), m2x)
		}
		for name, prev := range mBefore {
			cur, ok := m2x[name]
			if !ok {
				t.Fatalf("1x -> 2x dropped active bullet %q", name)
			}
			if cur.y != prev.y {
				t.Fatalf("1x -> 2x changed lane of %q: y %.1f -> %.1f", name, prev.y, cur.y)
			}
			assertNearX(t, "1x -> 2x "+name, cur.x, prev.x, 0.5)
			if cur.n != prev.n {
				t.Fatalf("1x -> 2x lost repeat count of %q: %d -> %d", name, prev.n, cur.n)
			}
		}

		// Advance 3s video time at 2x (= 1.5s real time) -> 13s: bullets move smoothly left
		// at exact 2x-compensated real speed and "二倍速新弹幕" enters cleanly.
		at13, _ := flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 13*time.Second, w, h, dmPointer{})
		m13 := indexFlyingByText(at13)
		for _, name := range []string{"老弹幕一", "老弹幕二"} {
			cur, ok := m13[name]
			if !ok {
				t.Fatalf("at 13s (2x): active bullet %q vanished prematurely", name)
			}
			if cur.y != mBefore[name].y {
				t.Fatalf("at 13s (2x): %q changed lane: %.1f -> %.1f", name, mBefore[name].y, cur.y)
			}
			tw := a.danmakuText(name).w
			wantX := mBefore[name].x - float32(3*time.Second)/float32(16*time.Second)*(w+tw)
			assertNearX(t, "at 13s (2x) "+name, cur.x, wantX, 0.5)
		}
		if _, ok := m13["二倍速新弹幕"]; !ok {
			t.Fatalf("at 13s (2x): 二倍速新弹幕 did not enter: %+v", m13)
		}

		// Switch back 2x -> 1x at 13s AND prune expired source entries:
		// Note "老弹幕一" has original b.At=6s <= 13s - 8s (5s) -> would vanish if scan relied on b.At!
		// Wait: at 13s its progress is 50% + 3/16 = 68.75% (still 31.25% left = 2.5s at 1x).
		a.speeds[modeDouyin] = 1
		s.pruneDanmaku(13*time.Second, a.dmVideoFlight())
		at1xBack, _ := flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 13*time.Second, w, h, dmPointer{})
		m1xBack := indexFlyingByText(at1xBack)
		for name, prev := range m13 {
			cur, ok := m1xBack[name]
			if !ok {
				t.Fatalf("2x -> 1x dropped active bullet %q (even after pruneDanmaku)", name)
			}
			if cur.y != prev.y {
				t.Fatalf("2x -> 1x changed lane of %q: %.1f -> %.1f", name, prev.y, cur.y)
			}
			assertNearX(t, "2x -> 1x "+name, cur.x, prev.x, 0.5)
		}

		// Advance 1s at 1x (13s -> 14s): continues moving smoothly and exits naturally later.
		at14, _ := flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 14*time.Second, w, h, dmPointer{})
		m14 := indexFlyingByText(at14)
		for _, name := range []string{"老弹幕一", "老弹幕二", "二倍速新弹幕"} {
			cur, ok := m14[name]
			if !ok {
				t.Fatalf("at 14s (1x): bullet %q vanished early", name)
			}
			if cur.y != m13[name].y {
				t.Fatalf("at 14s (1x): %q changed lane: %.1f -> %.1f", name, m13[name].y, cur.y)
			}
			tw := a.danmakuText(name).w
			wantX := m13[name].x - float32(time.Second)/float32(8*time.Second)*(w+tw)
			assertNearX(t, "at 14s (1x) "+name, cur.x, wantX, 0.5)
		}
		if _, ok := m14["切回一倍速新弹幕"]; !ok {
			t.Fatalf("at 14s (1x): 切回一倍速新弹幕 did not enter")
		}

		// After all bullets finish crossing (25s), rescaled maps clean up completely.
		at25, _ := flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 25*time.Second, w, h, dmPointer{})
		if len(at25) != 0 || len(s.dm.start) != 0 {
			t.Fatalf("at 25s: expected all bullets exited and f.start drained, got flying=%d start=%d", len(at25), len(s.dm.start))
		}
	})

	t.Run("Bili_1x_1.5x_0.75x_scroll_and_pinned_and_tail_spacing", func(t *testing.T) {
		t.Parallel()
		a := &app{mode: modeBili, dmMergeOff: true}
		a.speeds[modeBili] = 1
		var f dmField

		bullets := []dmBullet{
			{At: 1 * time.Second, Text: "已过旧弹幕", Mode: dmModeScroll, Seq: 1},
			{At: 6 * time.Second, Text: "滚动弹幕A", Mode: dmModeScroll, Seq: 2},
			{At: 8 * time.Second, Text: "滚动弹幕B", Mode: dmModeScroll, Seq: 3},
			{At: 8500 * time.Millisecond, Text: "顶部置顶", Mode: dmModeTop, Seq: 4},
			{At: 9 * time.Second, Text: "底部置顶", Mode: dmModeBottom, Seq: 5},
			// Arrives right after 1x -> 1.5x at 10s, immediately behind 滚动弹幕B if tail were lost:
			{At: 10100 * time.Millisecond, Text: "紧随其后的长长长长长长长长弹幕", Mode: dmModeScroll, Seq: 6},
		}

		// Advance at 1x to 10s.
		flyDanmakuBullets(a, &f, bullets, 2*time.Second, w, h, dmPointer{})
		before, _ := flyDanmakuBullets(a, &f, bullets, 10*time.Second, w, h, dmPointer{})
		mBefore := indexFlyingByText(before)
		if _, leaked := mBefore["已过旧弹幕"]; leaked {
			t.Fatalf("at 10s: 已过旧弹幕 should have exited")
		}
		if len(mBefore) != 4 {
			t.Fatalf("at 10s: want 4 active bullets, got %d: %+v", len(mBefore), mBefore)
		}

		// Step 1x -> 1.5x at 10s.
		a.speeds[modeBili] = 1.5
		at15x, _ := flyDanmakuBullets(a, &f, bullets, 10*time.Second, w, h, dmPointer{})
		m15x := indexFlyingByText(at15x)
		if _, resurrected := m15x["已过旧弹幕"]; resurrected {
			t.Fatal("1x -> 1.5x resurrected 已过旧弹幕")
		}
		for name, prev := range mBefore {
			cur, ok := m15x[name]
			if !ok {
				t.Fatalf("1x -> 1.5x dropped %q", name)
			}
			if cur.y != prev.y {
				t.Fatalf("1x -> 1.5x changed lane of %q: %.1f -> %.1f", name, prev.y, cur.y)
			}
			assertNearX(t, "1x -> 1.5x "+name, cur.x, prev.x, 0.5)
		}

		// At 10.2s (1.5x): check new long bullet respects lane tails and never overlaps existing bullets on the same lane.
		at102, _ := flyDanmakuBullets(a, &f, bullets, 10200*time.Millisecond, w, h, dmPointer{})
		m102 := indexFlyingByText(at102)
		newB, ok := m102["紧随其后的长长长长长长长长弹幕"]
		if !ok {
			t.Fatal("new bullet after 1.5x change did not spawn")
		}
		for _, prevName := range []string{"滚动弹幕A", "滚动弹幕B"} {
			prev := m102[prevName]
			if prev.y == newB.y {
				prevRight := prev.x + a.danmakuText(prevName).w
				if prevRight+dmGap > newB.x+0.5 {
					t.Fatalf("new bullet overlapped %q in lane y=%.0f: prevRight=%.1f newX=%.1f", prevName, prev.y, prevRight, newB.x)
				}
			}
		}

		// Step 1.5x -> 0.75x at 10.2s: pinned and scrolling bullets keep exact lanes & x.
		a.speeds[modeBili] = 0.75
		at075x, _ := flyDanmakuBullets(a, &f, bullets, 10200*time.Millisecond, w, h, dmPointer{})
		m075x := indexFlyingByText(at075x)
		for name, prev := range m102 {
			cur, ok := m075x[name]
			if !ok {
				t.Fatalf("1.5x -> 0.75x dropped %q", name)
			}
			if cur.y != prev.y {
				t.Fatalf("1.5x -> 0.75x changed lane of %q: %.1f -> %.1f", name, prev.y, cur.y)
			}
			assertNearX(t, "1.5x -> 0.75x "+name, cur.x, prev.x, 0.5)
		}

		// Advance 0.5s at 0.75x (flightDur=6s): scrolling bullets move smoothly left, pinned stay centered.
		at107, _ := flyDanmakuBullets(a, &f, bullets, 10700*time.Millisecond, w, h, dmPointer{})
		m107 := indexFlyingByText(at107)
		for _, name := range []string{"滚动弹幕A", "滚动弹幕B"} {
			tw := a.danmakuText(name).w
			wantX := m075x[name].x - float32(500*time.Millisecond)/float32(6*time.Second)*(w+tw)
			assertNearX(t, "at 10.7s (0.75x) "+name, m107[name].x, wantX, 0.5)
		}
		for _, pin := range []string{"顶部置顶", "底部置顶"} {
			if m107[pin].y != m075x[pin].y || m107[pin].x != m075x[pin].x {
				t.Fatalf("pinned %q jumped after 0.75x: %+v -> %+v", pin, m075x[pin], m107[pin])
			}
		}
	})

	t.Run("BiliFly_1x_to_2x_frame_stepping_no_stall", func(t *testing.T) {
		t.Parallel()
		vp := &fakeHGVideoPlayer{dur: 2 * time.Minute, pos: 10 * time.Second}
		bp := &biliPlayer{
			video: bili.Video{BVID: "BV1speed"},
			pl:    players{vp: vp},
			danmaku: []bili.Danmaku{
				{At: 6 * time.Second, Text: "B站连续弹幕1"},
				{At: 7 * time.Second, Text: "B站连续弹幕2"},
			},
		}
		a := withRoots(&app{mode: modeBili, pages: []*page{stub("推荐", 1)}, bili: &biliApp{player: bp}})
		a.speeds[modeBili] = 1

		f0, _ := a.biliFly(bp, w, h, 0, dmPointer{})
		m0 := indexFlyingByText(f0)
		if len(m0) != 2 {
			t.Fatalf("initial biliFly: got %d bullets, want 2", len(m0))
		}

		// Enter 2x speed and step 3 frames (16.7ms real = 33.3ms video per frame).
		a.speeds[modeBili] = 2
		prev := m0
		for frame := 1; frame <= 3; frame++ {
			vp.setPos(10*time.Second + time.Duration(frame)*33*time.Millisecond)
			curList, _ := a.biliFly(bp, w, h, 0, dmPointer{})
			cur := indexFlyingByText(curList)
			for name, p := range prev {
				c, ok := cur[name]
				if !ok {
					t.Fatalf("frame %d dropped %q", frame, name)
				}
				if c.y != p.y {
					t.Fatalf("frame %d changed lane of %q: %.1f -> %.1f", frame, name, p.y, c.y)
				}
				// Every frame advances strictly left by ~16.5ms/8s*(w+tw) (~2.8px), never stalled or jumping.
				step := p.x - c.x
				if step <= 0.5 || step > 8 {
					t.Fatalf("frame %d %q abnormal step dx=%.3f (prev=%.2f cur=%.2f)", frame, name, step, p.x, c.x)
				}
			}
			prev = cur
		}
	})

	t.Run("DanmakuStyleSpeedSlider_smooth_without_reset", func(t *testing.T) {
		t.Parallel()
		a := &app{mode: modeDouyin, speeds: [modeCount]float64{1}}
		var f dmField
		list := make([]dy.Danmaku, 4)
		for i := range list {
			list[i] = dy.Danmaku{At: time.Duration(4+i) * time.Second, Text: fmt.Sprintf("调速弹幕-%d", i)}
		}
		before, _ := flyDanmakuArea(a, &f, list, sameDanmaku, 8*time.Second, w, h, dmPointer{})
		mBefore := indexFlyingByText(before)
		st := a.danmakuStyle()
		st.Speed = 1.5
		a.setDanmakuStyle(st)
		after, _ := flyDanmakuArea(a, &f, list, sameDanmaku, 8*time.Second, w, h, dmPointer{})
		mAfter := indexFlyingByText(after)
		if len(mAfter) != len(mBefore) {
			t.Fatalf("danmaku speed slider changed active count: %d -> %d", len(mBefore), len(mAfter))
		}
		for name, prev := range mBefore {
			cur := mAfter[name]
			if cur.y != prev.y {
				t.Fatalf("danmaku speed slider changed lane of %q: %.1f -> %.1f", name, prev.y, cur.y)
			}
			assertNearX(t, "danmaku speed slider "+name, cur.x, prev.x, 0.5)
		}
	})
}

// #512: seeking forward (+5s), backward (-5s), or rapid repeated +5s in both
// Douyin (a.seek) and Bilibili (dmField.seek / biliSeek) carries visibly flying
// bullets across the seek in their exact lanes & X positions without plastering
// historical [target - flightDur, target) comments mid-screen, respects lane
// tails for incoming >= target bullets, keeps Douyin segment reloads duplicate-
// free, and still clears all danmaku when switching/releasing videos.
func TestDanmakuSeekContinuityDouyinAndBili(t *testing.T) {
	t.Parallel()
	const (
		w float32 = 1280
		h float32 = 720
	)

	t.Run("Douyin_seek_plus5_minus5_rapid_and_video_switch_clear", func(t *testing.T) {
		t.Parallel()
		a := &app{mode: modeDouyin, speeds: [modeCount]float64{1}}
		s := &slot{
			v:      dy.Video{ID: "v-seek", Duration: 3 * time.Minute},
			dec:    &paced{},
			dmFrom: 0,
			dmTo:   32 * time.Second,
			danmaku: []dy.Danmaku{
				{At: 6 * time.Second, Text: "飞行中弹幕A"},
				{At: 9500 * time.Millisecond, Text: "靠右弹幕B"},    // right edge at 10s, guards lane tail
				{At: 12 * time.Second, Text: "跳过区历史弹幕"},         // in [7s, 15s), must NOT plaster on +5s seek
				{At: 15100 * time.Millisecond, Text: "新位置紧跟弹幕"}, // enters after +5s seek to 15s
				{At: 25300 * time.Millisecond, Text: "连跳后进场弹幕"},
			},
		}

		// Play at 10s: A and B are visibly flying.
		before, _ := flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 10*time.Second, w, h, dmPointer{})
		mBefore := indexFlyingByText(before)
		if len(mBefore) != 2 {
			t.Fatalf("at 10s: got %d bullets, want 2: %+v", len(mBefore), mBefore)
		}

		// Seek +5s (10s -> 15s) via Douyin a.seek(s, t).
		a.seek(s, 15*time.Second)
		// Already-loaded window [0, 32s) stays intact without wiping s.danmaku.
		if s.dmTo != 32*time.Second || len(s.danmaku) != 5 {
			t.Fatalf("a.seek(+5s) unnecessarily cleared loaded window: dmTo=%v len=%d", s.dmTo, len(s.danmaku))
		}
		at15, _ := flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 15*time.Second, w, h, dmPointer{})
		m15 := indexFlyingByText(at15)
		if _, plastered := m15["跳过区历史弹幕"]; plastered {
			t.Fatalf("+5s seek plastered historical [7s, 15s) comment mid-screen: %+v", m15)
		}
		for _, name := range []string{"飞行中弹幕A", "靠右弹幕B"} {
			got, ok := m15[name]
			if !ok {
				t.Fatalf("+5s seek dropped carried bullet %q", name)
			}
			if got.y != mBefore[name].y {
				t.Fatalf("+5s seek changed lane of %q: %.1f -> %.1f", name, mBefore[name].y, got.y)
			}
			assertNearX(t, "+5s "+name, got.x, mBefore[name].x, 0.5)
		}

		// Advance 0.2s to 15.2s: "新位置紧跟弹幕" enters from right edge and must NOT collide with carried "靠右弹幕B".
		at152, _ := flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 15200*time.Millisecond, w, h, dmPointer{})
		m152 := indexFlyingByText(at152)
		newB, ok := m152["新位置紧跟弹幕"]
		if !ok {
			t.Fatalf("at 15.2s: 新位置紧跟弹幕 did not enter from right edge: %+v", m152)
		}
		if newB.x < w*0.9 {
			t.Fatalf("at 15.2s: 新位置紧跟弹幕 entered at x=%.1f, want near right edge %.0f", newB.x, w)
		}
		carriedB := m152["靠右弹幕B"]
		if newB.y == carriedB.y {
			bRight := carriedB.x + a.danmakuText("靠右弹幕B").w
			if bRight+dmGap > newB.x+0.5 {
				t.Fatalf("incoming bullet collided with carried 靠右弹幕B on lane y=%.0f: carriedRight=%.1f newX=%.1f", carriedB.y, bRight, newB.x)
			}
		}

		// Repeated rapid +5s +5s seeks (15.2s -> 20.2s -> 25.2s) with no frame painted between the two seeks!
		a.seek(s, 20200*time.Millisecond)
		a.seek(s, 25200*time.Millisecond)
		at252, _ := flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 25200*time.Millisecond, w, h, dmPointer{})
		m252 := indexFlyingByText(at252)
		for _, name := range []string{"飞行中弹幕A", "靠右弹幕B", "新位置紧跟弹幕"} {
			got, ok := m252[name]
			if !ok {
				t.Fatalf("rapid +5s +5s dropped active bullet %q", name)
			}
			if got.y != m152[name].y {
				t.Fatalf("rapid +5s +5s changed lane of %q: %.1f -> %.1f", name, m152[name].y, got.y)
			}
			assertNearX(t, "rapid +5s +5s "+name, got.x, m152[name].x, 0.5)
		}
		// Advance 0.5s to 25.7s: "连跳后进场弹幕" enters cleanly and carried bullets keep moving left.
		at257, _ := flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 25700*time.Millisecond, w, h, dmPointer{})
		m257 := indexFlyingByText(at257)
		if _, ok := m257["连跳后进场弹幕"]; !ok {
			t.Fatalf("at 25.7s: 连跳后进场弹幕 did not enter")
		}
		if m257["飞行中弹幕A"].x >= m252["飞行中弹幕A"].x {
			t.Fatalf("carried 飞行中弹幕A did not move left after rapid seeks")
		}

		// Backward -5s seek (25.7s -> 20.7s): still-flying bullets carry over and eventually exit cleanly.
		a.seek(s, 20700*time.Millisecond)
		at207, _ := flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 20700*time.Millisecond, w, h, dmPointer{})
		m207 := indexFlyingByText(at207)
		for _, name := range []string{"靠右弹幕B", "新位置紧跟弹幕", "连跳后进场弹幕"} {
			got, ok := m207[name]
			if !ok {
				t.Fatalf("-5s seek dropped active bullet %q", name)
			}
			if got.y != m257[name].y {
				t.Fatalf("-5s seek changed lane of %q", name)
			}
			assertNearX(t, "-5s "+name, got.x, m257[name].x, 0.5)
		}
		// Advance 9s (to 29.7s): all carried bullets have flown completely off the left edge.
		flyDanmakuArea(a, &s.dm, s.danmaku, sameDanmaku, 29700*time.Millisecond, w, h, dmPointer{})
		if len(s.dm.carried) != 0 {
			t.Fatalf("carried bullets did not drain after crossing off left edge: %+v", s.dm.carried)
		}

		// Switching / releasing the video still performs a full clear of danmaku and carried bullets.
		flyDanmakuArea(a, &s.dm, []dy.Danmaku{{At: 28 * time.Second, Text: "切视频前弹幕"}}, sameDanmaku, 29700*time.Millisecond, w, h, dmPointer{})
		a.seek(s, 35*time.Second)
		if len(s.dm.carried) == 0 {
			t.Fatal("expected carried bullet before release")
		}
		a.release(s)
		if len(s.danmaku) != 0 || len(s.dm.carried) != 0 || len(s.dm.lastActive) != 0 || len(s.dm.lane) != 0 {
			t.Fatalf("release(s) did not fully clear danmaku on video switch: danmaku=%d carried=%d lastActive=%d lane=%d",
				len(s.danmaku), len(s.dm.carried), len(s.dm.lastActive), len(s.dm.lane))
		}
	})

	t.Run("Douyin_mergeDanmakuSegment_no_duplicates_on_backward_seek", func(t *testing.T) {
		t.Parallel()
		existing := []dy.Danmaku{
			{At: 18 * time.Second, Text: "段1旧"},
			{At: 25 * time.Second, Text: "段1尾"},
			{At: 35 * time.Second, Text: "段2首"},
		}
		incoming := []dy.Danmaku{
			{At: 5 * time.Second, Text: "段1新"},
			{At: 18 * time.Second, Text: "段1旧"},
			{At: 25 * time.Second, Text: "段1尾"},
		}
		merged := mergeDanmakuSegment(existing, 0, 32*time.Second, incoming)
		if len(merged) != 4 {
			t.Fatalf("mergeDanmakuSegment produced %d items (want 4, no duplicates): %+v", len(merged), merged)
		}
		wantAt := []time.Duration{5 * time.Second, 18 * time.Second, 25 * time.Second, 35 * time.Second}
		for i, want := range wantAt {
			if merged[i].At != want {
				t.Fatalf("merged[%d].At = %v, want %v (%+v)", i, merged[i].At, want, merged)
			}
		}
	})

	t.Run("Bili_seek_plus5_minus5_pinned_and_speed_change_composition", func(t *testing.T) {
		t.Parallel()
		a := &app{mode: modeBili, dmMergeOff: true}
		a.speeds[modeBili] = 1
		var f dmField
		bullets := []dmBullet{
			{At: 6 * time.Second, Text: "B站滚动A", Mode: dmModeScroll, Seq: 1},
			{At: 8500 * time.Millisecond, Text: "B站顶置", Mode: dmModeTop, Seq: 2},
			{At: 13 * time.Second, Text: "跳过历史", Mode: dmModeScroll, Seq: 3},
			{At: 15500 * time.Millisecond, Text: "新进场弹幕", Mode: dmModeScroll, Seq: 4},
		}

		// Play at 10s (1x): A has 4s age (50% across), top pin has 1.5s dwell elapsed (2.5s left).
		at10, _ := flyDanmakuBullets(a, &f, bullets, 10*time.Second, w, h, dmPointer{})
		m10 := indexFlyingByText(at10)
		if len(m10) != 2 {
			t.Fatalf("at 10s: want 2 bullets, got %+v", m10)
		}

		// Seek +5s to 15s.
		if !f.seek(15 * time.Second) {
			t.Fatal("expected seek(+5s) to return true")
		}
		at15, _ := flyDanmakuBullets(a, &f, bullets, 15*time.Second, w, h, dmPointer{})
		m15 := indexFlyingByText(at15)
		if _, plastered := m15["跳过历史"]; plastered {
			t.Fatalf("Bili +5s seek plastered historical comment: %+v", m15)
		}
		for _, name := range []string{"B站滚动A", "B站顶置"} {
			if m15[name].y != m10[name].y {
				t.Fatalf("Bili +5s seek changed lane of %q", name)
			}
			assertNearX(t, "Bili +5s "+name, m15[name].x, m10[name].x, 0.5)
		}

		// Switch to 2x speed while carried bullets are STILL flying at 16s:
		// zero pixel jump and smooth 2x-compensated motion thereafter.
		at16, _ := flyDanmakuBullets(a, &f, bullets, 16*time.Second, w, h, dmPointer{})
		m16 := indexFlyingByText(at16)
		a.speeds[modeBili] = 2
		at16_2x, _ := flyDanmakuBullets(a, &f, bullets, 16*time.Second, w, h, dmPointer{})
		m16_2x := indexFlyingByText(at16_2x)
		for _, name := range []string{"B站滚动A", "B站顶置", "新进场弹幕"} {
			if m16_2x[name].y != m16[name].y {
				t.Fatalf("2x change while carried changed lane of %q", name)
			}
			assertNearX(t, "2x while carried "+name, m16_2x[name].x, m16[name].x, 0.5)
		}

		// Advance 2s at 2x (16s -> 18s): carried scrolling A moves smoothly left; top pin (dwell 1.5s + 1s + 2s = 4.5s > 4s) exits naturally!
		at18, _ := flyDanmakuBullets(a, &f, bullets, 18*time.Second, w, h, dmPointer{})
		m18 := indexFlyingByText(at18)
		if _, stillPinned := m18["B站顶置"]; stillPinned {
			t.Fatalf("carried pinned bullet did not expire after remaining dwell finished: %+v", m18["B站顶置"])
		}
		twA := a.danmakuText("B站滚动A").w
		wantAX := m16["B站滚动A"].x - float32(2*time.Second)/float32(16*time.Second)*(w+twA)
		assertNearX(t, "carried A at 18s (2x)", m18["B站滚动A"].x, wantAX, 0.5)

		// Seek -5s backward to 13s (re-crossing 15.5s later): carried 新进场弹幕 must NOT collide with fresh 新进场弹幕!
		if !f.seek(13 * time.Second) {
			t.Fatal("expected seek(-5s) to return true")
		}
		at13, _ := flyDanmakuBullets(a, &f, bullets, 13*time.Second, w, h, dmPointer{})
		m13 := indexFlyingByText(at13)
		assertNearX(t, "Bili -5s carried A", m13["B站滚动A"].x, m18["B站滚动A"].x, 0.5)
		assertNearX(t, "Bili -5s carried 新进场弹幕", m13["新进场弹幕"].x, m18["新进场弹幕"].x, 0.5)
		// Advance past 15.5s (to 16s): both carried and fresh 新进场弹幕 can coexist cleanly without key collision.
		at16Again, _ := flyDanmakuBullets(a, &f, bullets, 16*time.Second, w, h, dmPointer{})
		countNew := 0
		for _, fl := range at16Again {
			if fl.bullet.Text == "新进场弹幕" {
				countNew++
			}
		}
		if countNew != 2 {
			t.Fatalf("after -5s seek and re-passing 15.5s: expected 2 instances (carried + fresh) of 新进场弹幕, got %d (%+v)", countNew, at16Again)
		}
	})

	// #475: When a Bilibili +5s seek lands on a keyframe slightly before the
	// requested target (< dmSeekJump) or frame-latency shifts the first post-seek
	// timestamp just below seekTo, carried bullets keep their exact positions and
	// never blink out, and bullets sitting on target do not duplicate.
	t.Run("Bili_keyframe_landing_before_seek_target_and_child_window_boost", func(t *testing.T) {
		t.Parallel()
		a := &app{mode: modeBili, dmMergeOff: true}
		a.speeds[modeBili] = 1
		vp := &fakeHGVideoPlayer{pos: 10 * time.Second, dur: 2 * time.Minute}
		bp := &biliPlayer{
			pl: players{vp: vp},
			danmaku: []bili.Danmaku{
				{At: 6 * time.Second, Text: "已飞一半A"},
				{At: 9800 * time.Millisecond, Text: "刚进场B"},
				{At: 13 * time.Second, Text: "跳过区旧弹幕"},
				{At: 15 * time.Second, Text: "目标点弹幕C"},
				{At: 15500 * time.Millisecond, Text: "新位置弹幕D"},
			},
		}

		// Play at 10s: A (age 4s) and B (age 0.2s) are active.
		before, _ := a.biliFly(bp, w, h, 0, dmPointer{})
		mBefore := indexFlyingByText(before)
		if len(mBefore) != 2 {
			t.Fatalf("at 10s: got %d bullets, want 2: %+v", len(mBefore), mBefore)
		}

		// Tap +5s (10s -> 15s) while player reports seeking.
		vp.mu.Lock()
		vp.seeking = true
		vp.mu.Unlock()
		a.biliSeek(bp, 15*time.Second)

		// While seeking, biliFly draws at seekTo (15s) and keeps A/B in place.
		during, _ := a.biliFly(bp, w, h, 0, dmPointer{})
		mDuring := indexFlyingByText(during)
		for _, name := range []string{"已飞一半A", "刚进场B"} {
			assertNearX(t, "seeking "+name, mDuring[name].x, mBefore[name].x, 0.5)
			if mDuring[name].y != mBefore[name].y {
				t.Fatalf("seeking changed lane of %q", name)
			}
		}

		// Seek lands on a keyframe 0.6s BEFORE 15s (at 14.4s, < dmSeekJump).
		vp.mu.Lock()
		vp.seeking = false
		vp.pos = 14400 * time.Millisecond
		vp.mu.Unlock()
		landed, _ := a.biliFly(bp, w, h, 0, dmPointer{})
		mLanded := indexFlyingByText(landed)
		if _, plastered := mLanded["跳过区旧弹幕"]; plastered {
			t.Fatalf("keyframe landing before target plastered historical bullet: %+v", mLanded)
		}
		for _, name := range []string{"已飞一半A", "刚进场B"} {
			got, ok := mLanded[name]
			if !ok {
				t.Fatalf("keyframe landing at 14.4s blinked out carried bullet %q: %+v", name, mLanded)
			}
			if got.y != mBefore[name].y {
				t.Fatalf("keyframe landing changed lane of %q", name)
			}
			assertNearX(t, "keyframe landing "+name, got.x, mBefore[name].x, 0.5)
		}

		// Advance past 15.0s to 15.6s: carried bullets move left, 目标点弹幕C
		// appears exactly once (no duplicate from seek freeze frame), and D enters.
		vp.setPos(15600 * time.Millisecond)
		at156, _ := a.biliFly(bp, w, h, 0, dmPointer{})
		countC := 0
		for _, fl := range at156 {
			if fl.bullet.Text == "目标点弹幕C" {
				countC++
			}
		}
		if countC != 1 {
			t.Fatalf("at 15.6s: 目标点弹幕C count = %d, want 1 (%+v)", countC, at156)
		}
		m156 := indexFlyingByText(at156)
		if _, ok := m156["新位置弹幕D"]; !ok {
			t.Fatalf("at 15.6s: 新位置弹幕D did not enter: %+v", m156)
		}
		if m156["已飞一半A"].x >= mLanded["已飞一半A"].x {
			t.Fatalf("after keyframe landing, carried 已飞一半A did not advance left")
		}

		// Hold-boost 1x -> 3x -> 1x on a child biliWindow while main window stays 1x:
		// biliFly must scale and detect implicit seeks using bw.rate() (3x), NOT a.rate() (1x).
		bw := &biliWindow{app: a, speed: 1}
		bp.owner = bw
		a.setBoostRate(3)
		now := time.Now()
		a.dmSprites.layerNow = now
		a.dmSprites.layerMoving = true

		beforeBoost, _ := a.biliFly(bp, w, h, 0, dmPointer{})
		mBB := indexFlyingByText(beforeBoost)

		bw.fwd.boosted = true
		atBoostStart, _ := a.biliFly(bp, w, h, 0, dmPointer{})
		mBS := indexFlyingByText(atBoostStart)
		for name, want := range mBB {
			got, ok := mBS[name]
			if !ok {
				t.Fatalf("3x child-window boost dropped %q", name)
			}
			if got.y != want.y {
				t.Fatalf("3x child-window boost changed lane of %q", name)
			}
			assertNearX(t, "3x child-window boost "+name, got.x, want.x, 0.5)
		}

		// 1.0s wall time at 3x advances video by 3.0s (>= dmSeekJump=1.5s, delta-expected(1x)=2.0s >= 1.5s!):
		// with rate=3x passed to flyDanmakuAreaForRate, expected=3.0s so implicitSeek MUST stay false.
		a.dmSprites.layerNow = now.Add(time.Second)
		vp.setPos(18600 * time.Millisecond)
		after1sBoost, _ := a.biliFly(bp, w, h, 0, dmPointer{})
		mAfter3x := indexFlyingByText(after1sBoost)
		gotD, ok := mAfter3x["新位置弹幕D"]
		if !ok {
			t.Fatalf("at 18.6s (3x): 新位置弹幕D missing")
		}
		if gotD.y != mBS["新位置弹幕D"].y {
			t.Fatalf("at 18.6s (3x): false implicitSeek reset lane of 新位置弹幕D")
		}
		// At 3x, 3s of video time is 1/8 of the 24s video flight -> bullet advances left smoothly.
		twD := a.danmakuText("新位置弹幕D").w
		wantDX := mBS["新位置弹幕D"].x - float32(3*time.Second)/float32(24*time.Second)*(w+twD)
		assertNearX(t, "3x child-window advance D", gotD.x, wantDX, 0.5)

		// Release 3x -> 1x: exact position preserved, no lane change, no exited bullet resurrected.
		bw.fwd.boosted = false
		afterRelease, _ := a.biliFly(bp, w, h, 0, dmPointer{})
		mRel := indexFlyingByText(afterRelease)
		assertNearX(t, "3x->1x release D", mRel["新位置弹幕D"].x, mAfter3x["新位置弹幕D"].x, 0.5)
		if _, resurrected := mRel["已飞一半A"]; resurrected && mAfter3x["已飞一半A"].bullet.Text == "" {
			t.Fatalf("3x->1x release resurrected exited bullet 已飞一半A")
		}
	})
}
