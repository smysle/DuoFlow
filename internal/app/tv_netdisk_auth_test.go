package app

import (
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"sync"
	"testing"

	"douyin/internal/tvbox"
)

// fakeFishUI extends fakeTVService with full /ui/input payload capture and
// scriptable SpiderAction responses for testing csp_FishConfig and FongMi
// JSON action flows end to end.
type fakeFishUI struct {
	*fakeTVService
	mu            sync.Mutex
	rawInputs     []map[string]any
	actions       []string
	actionReplies map[string]string
	spiderPushes  []string
	spiderClears  []string
	panConfigURL  string
	playErr       error
}

func (f *fakeFishUI) Play(ctx context.Context, s tvbox.Site, flag, u string) (*tvbox.PlayResult, error) {
	f.mu.Lock()
	err := f.playErr
	f.mu.Unlock()
	if err != nil {
		return nil, err
	}
	return f.fakeTVService.Play(ctx, s, flag, u)
}

func (f *fakeFishUI) CompanionUIEvents(context.Context, int64, int) (*tvbox.CompanionUIEventsResp, error) {
	return nil, nil
}
func (f *fakeFishUI) SendCompanionUIInput(_ context.Context, p map[string]any) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	cp := make(map[string]any, len(p))
	for k, v := range p {
		cp[k] = v
	}
	f.rawInputs = append(f.rawInputs, cp)
	return nil
}
func (f *fakeFishUI) SpiderAction(_ context.Context, s tvbox.Site, action string) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.actions = append(f.actions, s.Key+":"+action)
	if f.actionReplies != nil {
		if rep, ok := f.actionReplies[action]; ok {
			return rep, nil
		}
	}
	return "", nil
}
func (f *fakeFishUI) QuarkQRGenerate(context.Context) (string, string, error)      { return "", "", nil }
func (f *fakeFishUI) QuarkQRPoll(context.Context, string) (string, string, error)  { return "", "", nil }
func (f *fakeFishUI) PushCompanionPanCookie(context.Context, string, string) error { return nil }
func (f *fakeFishUI) ClearCompanionPanCookie(context.Context, string) error        { return nil }
func (f *fakeFishUI) PushSpiderPanCookie(_ context.Context, s tvbox.Site, prov, ck string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.spiderPushes = append(f.spiderPushes, s.Key+":"+prov+"="+ck)
	return nil
}
func (f *fakeFishUI) ClearSpiderPanCookie(_ context.Context, s tvbox.Site, prov string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.spiderClears = append(f.spiderClears, s.Key+":"+prov)
	return nil
}
func (f *fakeFishUI) CompanionPanConfigURL() string { return f.panConfigURL }

func (f *fakeFishUI) lastInput() map[string]any {
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.rawInputs) == 0 {
		return nil
	}
	return f.rawInputs[len(f.rawInputs)-1]
}

func (f *fakeFishUI) actionLog() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return strings.Join(f.actions, ",")
}

// FishConfig (y456y.com's 🍼┆设置┆中心) is recognized as a config center, its
// clickable group rows fire /ui/input click events, and its EditText input
// sub-dialog delivers the typed Cookie in "inputs" when 保存 is clicked.
func TestTVFishConfigClickableGroupAndCookieInput(t *testing.T) {
	t.Parallel()
	svc := &fakeFishUI{fakeTVService: newFakeTVService()}
	fishSite := tvbox.Site{Key: "FishConfig", Name: "🍼┆设置┆中心", Type: tvbox.SiteSpider, API: "csp_FishConfig"}
	svc.cfg.Sites = append(slices.Clone(tvTestSites), fishSite)
	svc.home.Categories = []tvbox.Category{{ID: "10", Name: "控制台"}, {ID: "1", Name: "夸克网盘"}}
	svc.pages["10"] = []tvbox.Vod{
		{ID: "config_health", Title: "配置检查", Action: "config_health"},
		{ID: "scan_config", Title: "登录导入", Action: "scan_config"},
	}

	a, tt, _ := newTVTestApp(t, svc)
	a.switchMode(modeTVBox)
	a.tvAddSubscription("", "http://www.y456y.com/")
	waitTV(t, a, tt, "config loaded", func() bool { return a.tv.loaded != nil })
	tv := a.tv

	// 1. 片源管理 shows 网盘扫码登录 for csp_FishConfig and runs scan_config.
	a.tvOpenSubDialog()
	tvFrames(a, tt, 1)
	if err := tt.Click("扫码登录"); err != nil {
		t.Fatalf("FishConfig not recognized in 片源管理: %v", err)
	}
	waitTV(t, a, tt, "scan_config invoked", func() bool { return svc.actionLog() == "FishConfig:scan_config" })

	// 2. FishConfig pushes a dialog whose login options are clickable group nodes.
	methodDlg := &tvbox.CompanionUIDialog{
		ID: 1,
		Buttons: []tvbox.CompanionUIButton{
			{Which: -2, Text: "取消", Enabled: true},
		},
		Content: &tvbox.CompanionUINode{
			ID: 23, Kind: "group", Axis: "v", Scroll: true,
			Children: []*tvbox.CompanionUINode{
				{
					ID: 13, Kind: "group", Axis: "h", Clickable: true, Enabled: true,
					Children: []*tvbox.CompanionUINode{
						{ID: 15, Kind: "text", Text: "扫码登录", Bold: true},
						{ID: 16, Kind: "text", Text: "  无APP或跨设备扫码登录"},
						{ID: 17, Kind: "text", Text: "›"},
					},
				},
				{
					ID: 18, Kind: "group", Axis: "h", Clickable: true, Enabled: true,
					Children: []*tvbox.CompanionUINode{
						{ID: 20, Kind: "text", Text: "手动输入Cookie", Bold: true},
						{ID: 21, Kind: "text", Text: "  粘贴或扫码填入"},
						{ID: 22, Kind: "text", Text: "›"},
					},
				},
			},
		},
	}
	a.tvApplyCompanionUIEvent(tv, tvbox.CompanionUIEvent{Type: "show", Dialog: methodDlg})
	tvFrames(a, tt, 1)
	if err := tt.Click("手动输入Cookie 粘贴或扫码填入"); err != nil {
		t.Fatalf("clicking FishConfig clickable group row failed: %v", err)
	}
	waitTV(t, a, tt, "click view 18 sent", func() bool {
		in := svc.lastInput()
		return in != nil && in["type"] == "click" && in["view"] == 18 && in["dialog"] == 1
	})

	// 3. FishConfig swaps to the EditText cookie input dialog; typing & clicking 保存
	// sends "inputs": {"35": "<cookie>"} with button which=-1.
	a.tvApplyCompanionUIEvent(tv, tvbox.CompanionUIEvent{Type: "dismiss", ID: 1})
	inputDlg := &tvbox.CompanionUIDialog{
		ID: 2,
		Buttons: []tvbox.CompanionUIButton{
			{Which: -2, Text: "关闭", Enabled: true},
			{Which: -1, Text: "保存", Enabled: true},
		},
		Content: &tvbox.CompanionUINode{
			ID: 33, Kind: "group", Axis: "v",
			Children: []*tvbox.CompanionUINode{
				{ID: 34, Kind: "text", Text: "Cookie"},
				{ID: 35, Kind: "input", Text: "", Hint: "粘贴夸克网盘 Cookie", Enabled: true},
			},
		},
	}
	a.tvApplyCompanionUIEvent(tv, tvbox.CompanionUIEvent{Type: "show", Dialog: inputDlg})
	tvFrames(a, tt, 1)
	top := tv.topDialog()
	if top == nil || top.inputs == nil {
		t.Fatal("input dialog state not initialized")
	}
	// Simulate remote phone update first, then user edit.
	inputDlgUpdated := *inputDlg
	inputDlgUpdated.Content = &tvbox.CompanionUINode{
		ID: 33, Kind: "group", Axis: "v",
		Children: []*tvbox.CompanionUINode{
			{ID: 35, Kind: "input", Text: "__pus=from_phone", Hint: "粘贴夸克网盘 Cookie", Enabled: true},
		},
	}
	a.tvApplyCompanionUIEvent(tv, tvbox.CompanionUIEvent{Type: "update", Dialog: &inputDlgUpdated})
	if top.inputs[35] != "__pus=from_phone" {
		t.Fatalf("remote update not applied: got %q", top.inputs[35])
	}
	top.inputs[35] = "__pus=typed_cookie; __puus=ok"
	tvFrames(a, tt, 1)
	if err := tt.Click("保存"); err != nil {
		t.Fatalf("click 保存 failed: %v", err)
	}
	waitTV(t, a, tt, "inputs delivered with button -1", func() bool {
		in := svc.lastInput()
		if in == nil || in["type"] != "button" || in["which"] != -1 {
			return false
		}
		inputs, _ := in["inputs"].(map[string]string)
		return inputs["35"] == "__pus=typed_cookie; __puus=ok"
	})
}

// FongMi / OK Spider.action() JSON responses (menu -> input -> toast) execute
// interactively inside the companion dialog overlay without treating them as
// playable video URLs.
func TestTVFongMiJSONActionMenuAndInput(t *testing.T) {
	t.Parallel()
	svc := &fakeFishUI{
		fakeTVService: newFakeTVService(),
		actionReplies: map[string]string{
			"open_cfg":   `{"type":"menu","title":"网盘配置","option":[{"name":"设置夸克","action":"edit_quark"}]}`,
			"edit_quark": `{"actionId":"save_quark","type":"input","title":"输入夸克Cookie","tip":"粘贴Cookie"}`,
		},
	}
	site := tvbox.Site{Key: "OkConfig", Name: "配置中心", Type: tvbox.SiteSpider, API: "csp_OkConfig"}
	svc.cfg.Sites = append(slices.Clone(tvTestSites), site)

	a, tt, _ := newTVTestApp(t, svc)
	a.switchMode(modeTVBox)
	a.tvAddSubscription("", "http://ok.example/tv.json")
	waitTV(t, a, tt, "config loaded", func() bool { return a.tv.loaded != nil })
	tv := a.tv

	a.tvOpenVodAt("OkConfig", tvbox.Vod{SiteKey: "OkConfig", ID: "open_cfg", Title: "网盘配置", Action: "open_cfg"}, -1, "", 0)
	waitTV(t, a, tt, "menu dialog shown", func() bool { return tv.topDialog() != nil && tv.topDialog().d.Title == "网盘配置" })
	tvFrames(a, tt, 1)

	if err := tt.Click("设置夸克"); err != nil {
		t.Fatalf("click menu option failed: %v", err)
	}
	waitTV(t, a, tt, "input dialog shown", func() bool { return tv.topDialog() != nil && tv.topDialog().d.Title == "输入夸克Cookie" })
	tv.topDialog().inputs[1] = "__pus=fongmi_ok"
	svc.mu.Lock()
	svc.actionReplies[`{"actionId":"save_quark","value":"__pus=fongmi_ok"}`] = `{"msg":"夸克Cookie保存成功"}`
	svc.mu.Unlock()
	tvFrames(a, tt, 1)

	if err := tt.Click("保存"); err != nil {
		t.Fatalf("click 保存 failed: %v", err)
	}
	waitTV(t, a, tt, "toast received", func() bool {
		return a.toast == "夸克Cookie保存成功" || tt.HasText("夸克Cookie保存成功")
	})

	// Verify the submitted SpiderAction JSON payload.
	svc.mu.Lock()
	lastAct := svc.actions[len(svc.actions)-1]
	svc.mu.Unlock()
	var submitted map[string]string
	raw := strings.TrimPrefix(lastAct, "OkConfig:")
	if err := json.Unmarshal([]byte(raw), &submitted); err != nil {
		t.Fatalf("submitted action %q not JSON: %v", raw, err)
	}
	if submitted["actionId"] != "save_quark" || submitted["value"] != "__pus=fongmi_ok" {
		t.Fatalf("submitted = %v", submitted)
	}
}

// tvPushPanCookie on a FishConfig subscription pushes captured WebView cookies
// into FishConfig via SpiderPanCookieService in addition to port-9978 endpoints.
func TestTVPushPanCookieForwardsToFishConfig(t *testing.T) {
	t.Parallel()
	svc := &fakeFishUI{fakeTVService: newFakeTVService()}
	fishSite := tvbox.Site{Key: "FishConfig", Name: "🍼┆设置┆中心", Type: tvbox.SiteSpider, API: "csp_FishConfig"}
	svc.cfg.Sites = append(slices.Clone(tvTestSites), fishSite)

	a, tt, _ := newTVTestApp(t, svc)
	a.switchMode(modeTVBox)
	a.tvAddSubscription("", "http://www.y456y.com/")
	waitTV(t, a, tt, "config loaded", func() bool { return a.tv.loaded != nil })

	a.tvPushPanCookie(tvPanProviderByID("quark"), "__pus=wv1; __puus=wv2")
	waitTV(t, a, tt, "pushed to FishConfig", func() bool {
		svc.mu.Lock()
		defer svc.mu.Unlock()
		return len(svc.spiderPushes) == 1 && svc.spiderPushes[0] == "FishConfig:quark=__pus=wv1; __puus=wv2"
	})
}

// On a FishConfig subscription, a netdisk error for a provider without WebView
// cookie auth (e.g. 天翼网盘) routes 打开内置配置中心 straight into FishConfig's
// interactive login dialog and auto-selects 天翼网盘 in the clickable group list.
func TestTVFishConfigErrorRoutesToInteractiveProvider(t *testing.T) {
	t.Parallel()
	svc := &fakeFishUI{fakeTVService: newFakeTVService()}
	fishSite := tvbox.Site{Key: "FishConfig", Name: "🍼┆设置┆中心", Type: tvbox.SiteSpider, API: "csp_FishConfig"}
	vodSite := tvbox.Site{Key: "FishMuou", Name: "木偶4K", Type: tvbox.SiteSpider, API: "csp_FishCloud"}
	svc.cfg.Sites = append(slices.Clone(tvTestSites), fishSite, vodSite)
	svc.home.Categories = []tvbox.Category{{ID: "10", Name: "控制台"}}
	svc.pages["10"] = []tvbox.Vod{{ID: "scan_config", Title: "登录导入", Action: "scan_config"}}
	svc.playErr = fmt.Errorf("%w: 天翼网盘未登录，请先配置", tvbox.ErrNoPlayableURL)

	a, tt, _ := newTVTestApp(t, svc)
	a.switchMode(modeTVBox)
	a.tvAddSubscription("", "http://www.y456y.com/")
	waitTV(t, a, tt, "config loaded", func() bool { return a.tv.loaded != nil })
	tv := a.tv

	a.tvOpenVod(tvbox.Vod{SiteKey: "FishMuou", ID: "v1", Title: "测试影片"})
	waitTV(t, a, tt, "play error", func() bool { return tv.player != nil && tv.player.errMsg != "" })
	tvFrames(a, tt, 1)

	if err := tt.Click("打开内置配置中心"); err != nil {
		t.Fatalf("click 打开内置配置中心 failed: %v", err)
	}
	waitTV(t, a, tt, "scan_config launched", func() bool { return svc.actionLog() == "FishConfig:scan_config" })

	scanDlg := &tvbox.CompanionUIDialog{
		ID: 12,
		Content: &tvbox.CompanionUINode{
			ID: 280, Kind: "group", Axis: "v", Scroll: true,
			Children: []*tvbox.CompanionUINode{
				{
					ID: 285, Kind: "group", Axis: "h", Clickable: true, Enabled: true,
					Children: []*tvbox.CompanionUINode{
						{ID: 287, Kind: "text", Text: "夸克网盘", Bold: true},
						{ID: 288, Kind: "text", Text: "  扫码登录夸克账号"},
					},
				},
				{
					ID: 295, Kind: "group", Axis: "h", Clickable: true, Enabled: true,
					Children: []*tvbox.CompanionUINode{
						{ID: 297, Kind: "text", Text: "天翼网盘", Bold: true},
						{ID: 298, Kind: "text", Text: "  扫码登录天翼账号"},
					},
				},
			},
		},
	}
	a.tvApplyCompanionUIEvent(tv, tvbox.CompanionUIEvent{Type: "show", Dialog: scanDlg})
	waitTV(t, a, tt, "天翼网盘 row auto-clicked", func() bool {
		in := svc.lastInput()
		return in != nil && in["type"] == "click" && in["view"] == 295 && in["dialog"] == 12
	})
}

func TestTVCompanionDialogMultiSelectAndSpinner(t *testing.T) {
	t.Parallel()
	svc := &fakeFishUI{
		fakeTVService: newFakeTVService(),
		panConfigURL:  "http://nas.lan:9978/proxy?do=pan&action=config",
	}
	a, tt, _ := newTVTestApp(t, svc)
	a.switchMode(modeTVBox)
	tv := a.tv
	if got := a.tvPanConfigURL(); got != "http://nas.lan:9978/proxy?do=pan&action=config" {
		t.Fatalf("tvPanConfigURL = %q", got)
	}

	dlg := &tvbox.CompanionUIDialog{
		ID:    9,
		Title: "启用网盘",
		List: &tvbox.CompanionUIList{
			Mode:         "multi",
			Items:        []string{"夸克网盘", "百度网盘"},
			CheckedMulti: []bool{true, false},
		},
		Content: &tvbox.CompanionUINode{
			ID: 50, Kind: "group", Axis: "v",
			Children: []*tvbox.CompanionUINode{
				{ID: 51, Kind: "select", Options: []string{"16线程", "32线程"}, Selected: 0},
			},
		},
	}
	a.tvApplyCompanionUIEvent(tv, tvbox.CompanionUIEvent{Type: "show", Dialog: dlg})
	tvFrames(a, tt, 1)
	if err := tt.Click("32线程"); err != nil {
		t.Fatalf("click spinner option failed: %v", err)
	}
	waitTV(t, a, tt, "select input sent", func() bool {
		in := svc.lastInput()
		return in != nil && in["type"] == "select" && in["view"] == 51 && in["index"] == 1
	})
}
