package app

import (
	"context"
	"fmt"
	"sync"
	"testing"
	"time"

	"douyin/internal/bili"
)

type favBatchTestStore struct {
	mu        sync.Mutex
	folders   []bili.FavFolder
	items     map[int64][]bili.Video
	delCalls  [][]int64
	moveCalls []struct {
		src, dst int64
		aids     []int64
	}
	cleanCalls []int64
}

func newFavBatchTestService(store *favBatchTestStore) *stubBiliService {
	byBVID := map[string]bili.Video{}
	for _, list := range store.items {
		for _, v := range list {
			if v.BVID != "" {
				byBVID[v.BVID] = v
			}
		}
	}
	return &stubBiliService{
		loggedIn: true,
		account:  bili.Account{MID: 42, Name: "测试用户"},
		navFn: func(context.Context) (bili.Account, bool, error) {
			return bili.Account{MID: 42, Name: "测试用户"}, true, nil
		},
		favFoldersFn: func(context.Context, int64) ([]bili.FavFolder, error) {
			store.mu.Lock()
			defer store.mu.Unlock()
			out := make([]bili.FavFolder, len(store.folders))
			for i, f := range store.folders {
				f.Count = len(store.items[f.ID])
				out[i] = f
			}
			return out, nil
		},
		favResourcesFn: func(_ context.Context, folderID int64, page int) ([]bili.Video, bool, error) {
			store.mu.Lock()
			defer store.mu.Unlock()
			if page > 1 {
				return nil, false, nil
			}
			return append([]bili.Video(nil), store.items[folderID]...), false, nil
		},
		batchDelFavFn: func(_ context.Context, folderID int64, aids []int64) error {
			store.mu.Lock()
			defer store.mu.Unlock()
			store.delCalls = append(store.delCalls, append([]int64(nil), aids...))
			rm := map[int64]bool{}
			for _, id := range aids {
				rm[id] = true
			}
			var kept []bili.Video
			for _, v := range store.items[folderID] {
				if !rm[v.AID] {
					kept = append(kept, v)
				}
			}
			store.items[folderID] = kept
			return nil
		},
		moveFavFn: func(_ context.Context, srcFolderID, dstFolderID int64, aids []int64) error {
			store.mu.Lock()
			defer store.mu.Unlock()
			store.moveCalls = append(store.moveCalls, struct {
				src, dst int64
				aids     []int64
			}{src: srcFolderID, dst: dstFolderID, aids: append([]int64(nil), aids...)})
			mv := map[int64]bool{}
			for _, id := range aids {
				mv[id] = true
			}
			var kept []bili.Video
			for _, v := range store.items[srcFolderID] {
				if mv[v.AID] {
					store.items[dstFolderID] = append(store.items[dstFolderID], v)
				} else {
					kept = append(kept, v)
				}
			}
			store.items[srcFolderID] = kept
			return nil
		},
		cleanInvalidFn: func(_ context.Context, folderID int64) error {
			store.mu.Lock()
			defer store.mu.Unlock()
			store.cleanCalls = append(store.cleanCalls, folderID)
			var kept []bili.Video
			for _, v := range store.items[folderID] {
				if !v.Invalid {
					kept = append(kept, v)
				}
			}
			store.items[folderID] = kept
			return nil
		},
		detailFn: func(_ context.Context, bvid string) (bili.VideoDetail, error) {
			v := byBVID[bvid]
			if v.BVID == "" {
				v = bili.Video{AID: 9999, BVID: bvid, CID: 9999, Title: bvid, Duration: time.Minute}
			}
			return bili.VideoDetail{
				Video: v,
				Pages: []bili.Page{{CID: v.CID, Index: 1, Part: "正片", Duration: v.Duration}},
			}, nil
		},
	}
}

func TestBiliFavInvalidVideoBadgeAndPlaybackSkip(t *testing.T) {
	t.Parallel()
	store := &favBatchTestStore{
		folders: []bili.FavFolder{{ID: 501, Title: "默认收藏夹"}},
		items: map[int64][]bili.Video{
			501: {
				{AID: 1001, BVID: "", Title: "已失效视频", Invalid: true},
				{AID: 1002, BVID: "BV1fv0000002", CID: 2002, Title: "正常视频甲", Duration: time.Minute, Owner: bili.Author{MID: 88, Name: "测试UP"}},
				{AID: 1003, BVID: "BV1fv0000003", CID: 2003, Title: "带BVID的失效视频", Invalid: true},
			},
		},
	}
	svc := newFavBatchTestService(store)
	a, tt, _ := newBiliTestApp(t, svc)
	a.switchMode(modeBili)
	tt.Frame()
	waitUntil(t, a, tt, "auth checked", func() bool { return a.bili.authChecked && a.bili.signedIn })

	a.biliSelectRoot(biliRootMine)
	a.bili.mine.tab = biliMineTabFavorites
	tt.Frame()
	waitUntil(t, a, tt, "fav folder loaded", func() bool {
		return a.bili.mine.activeFolderID == 501 && a.bili.mine.favList(501).loaded
	})
	tt.Frame()

	if !tt.HasText("已失效") || !tt.HasText("已失效视频") || !tt.HasText("正常视频甲") {
		t.Fatalf("expected invalid badge and videos in grid, texts=%q", tt.Texts())
	}

	// Clicking an expired video outside batch mode shows toast and does not open player.
	if err := tt.Click("已失效视频"); err != nil {
		t.Fatalf("click expired video 1: %v", err)
	}
	tt.Frame()
	if a.bili.player != nil || !tt.HasText("该视频已失效") {
		t.Fatalf("expired click 1: player=%v texts=%q, want nil / 该视频已失效", a.bili.player, tt.Texts())
	}

	if err := tt.Click("带BVID的失效视频"); err != nil {
		t.Fatalf("click expired video 2: %v", err)
	}
	tt.Frame()
	if a.bili.player != nil || !tt.HasText("该视频已失效") {
		t.Fatalf("expired click 2: player=%v texts=%q, want nil / 该视频已失效", a.bili.player, tt.Texts())
	}

	// Play All skips all invalid videos and plays only the valid video.
	if err := tt.Click("播放全部"); err != nil {
		t.Fatalf("click 播放全部: %v", err)
	}
	waitUntil(t, a, tt, "playing valid fav video", func() bool {
		return a.biliPlaying() && a.bili.player.video.BVID == "BV1fv0000002"
	})
	if len(a.bili.player.playlist.queue) != 1 {
		t.Fatalf("playlist queue len = %d, want 1 (invalid videos skipped)", len(a.bili.player.playlist.queue))
	}
}

func TestBiliFavBatchManagementSelectDeleteMoveAndClean(t *testing.T) {
	t.Parallel()
	store := &favBatchTestStore{
		folders: []bili.FavFolder{
			{ID: 501, Title: "默认收藏夹"},
			{ID: 502, Title: "技术精选"},
		},
		items: map[int64][]bili.Video{
			501: {
				{AID: 101, BVID: "BV1bm0000101", CID: 301, Title: "视频一", Duration: time.Minute, Owner: bili.Author{MID: 88, Name: "UP1"}},
				{AID: 102, BVID: "BV1bm0000102", CID: 302, Title: "视频二", Duration: time.Minute, Owner: bili.Author{MID: 89, Name: "UP2"}},
				{AID: 103, BVID: "", Title: "已失效视频", Invalid: true},
			},
			502: {
				{AID: 201, BVID: "BV1bm0000201", CID: 401, Title: "精选视频", Duration: time.Minute, Owner: bili.Author{MID: 90, Name: "UP3"}},
			},
		},
	}
	svc := newFavBatchTestService(store)
	a, tt, _ := newBiliTestApp(t, svc)
	a.switchMode(modeBili)
	tt.Frame()
	waitUntil(t, a, tt, "auth checked", func() bool { return a.bili.authChecked && a.bili.signedIn })

	a.biliSelectRoot(biliRootMine)
	a.bili.mine.tab = biliMineTabFavorites
	tt.Frame()
	waitUntil(t, a, tt, "fav folder 501 loaded", func() bool {
		return a.bili.mine.activeFolderID == 501 && a.bili.mine.favList(501).loaded
	})
	tt.Frame()

	// Enter batch management mode.
	if err := tt.Click("批量管理"); err != nil {
		t.Fatalf("click 批量管理: %v", err)
	}
	tt.Frame()
	if !a.bili.mine.favBatch.active || !tt.HasText("已选 0 项") {
		t.Fatalf("batch mode not active: %+v texts=%q", a.bili.mine.favBatch, tt.Texts())
	}
	if delNode, ok := tt.Access("取消收藏"); !ok || !delNode.Disabled {
		t.Fatalf("取消收藏 should be disabled when 0 selected: ok=%v node=%+v", ok, delNode)
	}
	if moveNode, ok := tt.Access("移动到…"); !ok || !moveNode.Disabled {
		t.Fatalf("移动到… should be disabled when 0 selected: ok=%v node=%+v", ok, moveNode)
	}

	// Clicking a card toggles selection without opening player.
	if err := tt.Click("视频一"); err != nil {
		t.Fatalf("select 视频一: %v", err)
	}
	tt.Frame()
	if a.bili.player != nil || !tt.HasText("已选 1 项") {
		t.Fatalf("after selecting 视频一: player=%v texts=%q", a.bili.player, tt.Texts())
	}
	if err := tt.Click("视频一"); err != nil {
		t.Fatalf("deselect 视频一: %v", err)
	}
	tt.Frame()
	if !tt.HasText("已选 0 项") {
		t.Fatalf("after deselecting 视频一: texts=%q", tt.Texts())
	}

	// Select All -> Deselect All.
	if err := tt.Click("全选"); err != nil {
		t.Fatalf("click 全选: %v", err)
	}
	tt.Frame()
	if !tt.HasText("已选 3 项") {
		t.Fatalf("after 全选: texts=%q", tt.Texts())
	}
	if err := tt.Click("取消全选"); err != nil {
		t.Fatalf("click 取消全选: %v", err)
	}
	tt.Frame()
	if !tt.HasText("已选 0 项") {
		t.Fatalf("after 取消全选: texts=%q", tt.Texts())
	}

	// Switching folder resets batch mode & selection.
	if err := tt.Click("视频一"); err != nil {
		t.Fatalf("select 视频一 before folder switch: %v", err)
	}
	tt.Frame()
	if err := tt.Click("技术精选 (1)"); err != nil {
		t.Fatalf("switch to folder 502: %v", err)
	}
	waitUntil(t, a, tt, "folder 502 loaded", func() bool {
		return a.bili.mine.activeFolderID == 502 && a.bili.mine.favList(502).loaded
	})
	tt.Frame()
	if a.bili.mine.favBatch.active || len(a.bili.mine.favBatch.selected) != 0 {
		t.Fatalf("switching folder must reset batch state: %+v", a.bili.mine.favBatch)
	}

	// Switch back to folder 501, move 视频一 to 技术精选.
	if err := tt.Click("默认收藏夹 (3)"); err != nil {
		t.Fatalf("switch back to folder 501: %v", err)
	}
	tt.Frame()
	if err := tt.Click("批量管理"); err != nil {
		t.Fatalf("click 批量管理: %v", err)
	}
	tt.Frame()
	if err := tt.Click("视频一"); err != nil {
		t.Fatalf("select 视频一: %v", err)
	}
	tt.Frame()
	if err := tt.Click("移动到…"); err != nil {
		t.Fatalf("click 移动到…: %v", err)
	}
	tt.Frame()
	if err := tt.Click("技术精选"); err != nil {
		t.Fatalf("click target folder 技术精选: %v", err)
	}
	waitUntil(t, a, tt, "move completed", func() bool {
		store.mu.Lock()
		n := len(store.moveCalls)
		store.mu.Unlock()
		return n == 1 && !a.bili.mine.favBatch.busy && a.bili.mine.foldersLoaded && a.bili.mine.favList(501).loaded
	})
	tt.Frame()
	if !tt.HasText("已移动 1 个视频") {
		t.Fatalf("missing move toast, texts=%q", tt.Texts())
	}
	if !tt.HasText("默认收藏夹 (2)") || !tt.HasText("技术精选 (2)") || tt.HasText("视频一") {
		t.Fatalf("unexpected UI after move: texts=%q", tt.Texts())
	}

	// Batch unfav 视频二 from folder 501.
	if err := tt.Click("视频二"); err != nil {
		t.Fatalf("select 视频二: %v", err)
	}
	tt.Frame()
	if err := tt.Click("取消收藏"); err != nil {
		t.Fatalf("click 取消收藏: %v", err)
	}
	waitUntil(t, a, tt, "batch delete completed", func() bool {
		store.mu.Lock()
		n := len(store.delCalls)
		store.mu.Unlock()
		return n == 1 && !a.bili.mine.favBatch.busy && a.bili.mine.foldersLoaded && a.bili.mine.favList(501).loaded
	})
	tt.Frame()
	if !tt.HasText("已取消收藏 1 个视频") {
		t.Fatalf("missing delete toast, texts=%q", tt.Texts())
	}
	if !tt.HasText("默认收藏夹 (1)") || tt.HasText("视频二") || !tt.HasText("已失效视频") {
		t.Fatalf("unexpected UI after batch delete: texts=%q", tt.Texts())
	}

	// Clean invalid videos from folder 501.
	if err := tt.Click("清除失效视频"); err != nil {
		t.Fatalf("click 清除失效视频: %v", err)
	}
	waitUntil(t, a, tt, "clean invalid completed", func() bool {
		store.mu.Lock()
		n := len(store.cleanCalls)
		store.mu.Unlock()
		return n == 1 && !a.bili.mine.favBatch.busy && a.bili.mine.foldersLoaded && a.bili.mine.favList(501).loaded
	})
	tt.Frame()
	if !tt.HasText("已清除失效视频") {
		t.Fatalf("missing clean toast, texts=%q", tt.Texts())
	}
	if !tt.HasText("默认收藏夹 (0)") || !tt.HasText("该收藏夹暂无视频") {
		t.Fatalf("unexpected UI after clean invalid: texts=%q", tt.Texts())
	}

	// Exit batch mode, switch to 技术精选 and verify moved 视频一 is present.
	if err := tt.Click("退出管理"); err != nil {
		t.Fatalf("click 退出管理: %v", err)
	}
	tt.Frame()
	if a.bili.mine.favBatch.active {
		t.Fatalf("expected batch mode exited")
	}
	if err := tt.Click("技术精选 (2)"); err != nil {
		t.Fatalf("switch to 技术精选 (2): %v", err)
	}
	waitUntil(t, a, tt, "folder 502 reloaded with moved item", func() bool {
		return a.bili.mine.activeFolderID == 502 && a.bili.mine.favList(502).loaded
	})
	tt.Frame()
	if !tt.HasText("视频一") || !tt.HasText("精选视频") {
		t.Fatalf("folder 502 missing moved video: texts=%q", tt.Texts())
	}
}

func TestBiliFavBatchMoveDisabledWithSingleFolderAndResetOnLeave(t *testing.T) {
	t.Parallel()
	store := &favBatchTestStore{
		folders: []bili.FavFolder{{ID: 501, Title: "唯一收藏夹"}},
		items: map[int64][]bili.Video{
			501: {{AID: 101, BVID: "BV1sg0000101", CID: 301, Title: "唯一视频", Duration: time.Minute}},
		},
	}
	svc := newFavBatchTestService(store)
	a, tt, _ := newBiliTestApp(t, svc)
	a.switchMode(modeBili)
	tt.Frame()
	waitUntil(t, a, tt, "auth checked", func() bool { return a.bili.authChecked && a.bili.signedIn })

	a.biliSelectRoot(biliRootMine)
	a.bili.mine.tab = biliMineTabFavorites
	tt.Frame()
	waitUntil(t, a, tt, "fav folder loaded", func() bool {
		return a.bili.mine.activeFolderID == 501 && a.bili.mine.favList(501).loaded
	})
	tt.Frame()

	if err := tt.Click("批量管理"); err != nil {
		t.Fatalf("click 批量管理: %v", err)
	}
	tt.Frame()
	if err := tt.Click("唯一视频"); err != nil {
		t.Fatalf("select 唯一视频: %v", err)
	}
	tt.Frame()
	if moveNode, ok := tt.Access("移动到…"); !ok || !moveNode.Disabled {
		t.Fatalf("移动到… must remain disabled with <2 folders: ok=%v node=%+v", ok, moveNode)
	}

	// Leaving favorites tab resets batch mode & selection.
	if err := tt.Click(fmt.Sprintf("%s", "历史记录")); err != nil {
		t.Fatalf("switch to 历史记录: %v", err)
	}
	tt.Frame()
	if a.bili.mine.favBatch.active || len(a.bili.mine.favBatch.selected) != 0 {
		t.Fatalf("leaving favorites tab must reset batch state: %+v", a.bili.mine.favBatch)
	}
}
