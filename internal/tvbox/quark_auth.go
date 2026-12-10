package tvbox

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// QuarkAuthService provides native Quark web QR login + direct cookie push
// into the running TVBox companion's local config center (port 9978).
type QuarkAuthService interface {
	QuarkQRGenerate(ctx context.Context) (token, qrURL string, err error)
	QuarkQRPoll(ctx context.Context, token string) (status, cookie string, err error)
	PushCompanionPanCookie(ctx context.Context, provider, cookie string) error
	ClearCompanionPanCookie(ctx context.Context, provider string) error
}

// SpiderPanCookieService pushes or clears a netdisk cookie/token through a
// spider's interactive Spider.action() + /ui/events dialog flow (used by
// csp_FishConfig and similar spiders that encrypt credentials internally
// instead of exposing a port-9978 cookie-write route).
type SpiderPanCookieService interface {
	PushSpiderPanCookie(ctx context.Context, site Site, provider, cookie string) error
	ClearSpiderPanCookie(ctx context.Context, site Site, provider string) error
}

// CompanionPanConfigURLProvider resolves the active companion's port-9978 web
// config center URL (accounting for external LAN/paired companions).
type CompanionPanConfigURLProvider interface {
	CompanionPanConfigURL() string
}

const (
	quarkClientID = "532"
	quarkUOPBase  = "https://uop.quark.cn/cas/ajax"
	quarkPanBase  = "https://pan.quark.cn"
	quarkDrivePC  = "https://drive-pc.quark.cn"
)

func quarkReqID() string {
	var b [8]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

// QuarkQRGenerate requests an official pan.quark.cn web-login QR token and
// returns the token and scannable URL.
func (c *Client) QuarkQRGenerate(ctx context.Context) (string, string, error) {
	u := fmt.Sprintf("%s/getTokenForQrcodeLogin?client_id=%s&v=1.2&request_id=%s", quarkUOPBase, quarkClientID, quarkReqID())
	data, _, err := c.do(ctx, http.MethodGet, u, nil, nil, DefaultUserAgent, 1<<20)
	if err != nil {
		return "", "", fmt.Errorf("夸克二维码获取失败：%w", err)
	}
	var resp struct {
		Status  int    `json:"status"`
		Message string `json:"message"`
		Data    struct {
			Members struct {
				Token string `json:"token"`
			} `json:"members"`
		} `json:"data"`
	}
	if err := json.Unmarshal(data, &resp); err != nil {
		return "", "", fmt.Errorf("夸克二维码响应解析失败：%w", err)
	}
	tok := strings.TrimSpace(resp.Data.Members.Token)
	if resp.Status != 2000000 || tok == "" {
		return "", "", fmt.Errorf("夸克二维码生成失败（%d）：%s", resp.Status, resp.Message)
	}
	qrURL := fmt.Sprintf("https://su.quark.cn/4_eMHBJ?token=%s&client_id=%s&ssb=weblogin&uc_param_str=&uc_biz_str=S%%3Acustom%%7COPT%%3ASAREA%%400%%7COPT%%3AIMMERSIVE%%401%%7COPT%%3ABACK_BTN_STYLE%%400",
		url.QueryEscape(tok), quarkClientID)
	return tok, qrURL, nil
}

// QuarkQRPoll checks whether the QR token has been confirmed.
// Status is one of "waiting", "expired", or "ok" (with a non-empty cookie).
func (c *Client) QuarkQRPoll(ctx context.Context, token string) (string, string, error) {
	u := fmt.Sprintf("%s/getServiceTicketByQrcodeToken?client_id=%s&v=1.2&token=%s&request_id=%s",
		quarkUOPBase, quarkClientID, url.QueryEscape(token), quarkReqID())
	data, _, err := c.do(ctx, http.MethodGet, u, nil, nil, DefaultUserAgent, 1<<20)
	if err != nil {
		return "waiting", "", err
	}
	var resp struct {
		Status  int    `json:"status"`
		Message string `json:"message"`
		Data    struct {
			Members struct {
				ServiceTicket string `json:"service_ticket"`
			} `json:"members"`
		} `json:"data"`
	}
	if err := json.Unmarshal(data, &resp); err != nil {
		return "waiting", "", err
	}
	switch resp.Status {
	case 50004001:
		return "waiting", "", nil
	case 50004002:
		return "expired", "", nil
	case 2000000:
		st := strings.TrimSpace(resp.Data.Members.ServiceTicket)
		if st == "" {
			return "waiting", "", nil
		}
		cookie, cerr := c.quarkExchangeTicket(ctx, st)
		if cerr != nil {
			return "", "", cerr
		}
		return "ok", cookie, nil
	default:
		return "waiting", "", fmt.Errorf("夸克扫码状态异常（%d）：%s", resp.Status, resp.Message)
	}
}

func (c *Client) quarkExchangeTicket(ctx context.Context, st string) (string, error) {
	jar, _ := cookiejar.New(nil)
	hc := &http.Client{
		Transport: c.api.Transport,
		Jar:       jar,
		Timeout:   15 * time.Second,
	}
	doGet := func(target string) error {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
		if err != nil {
			return err
		}
		req.Header.Set("User-Agent", DefaultUserAgent)
		req.Header.Set("Referer", quarkPanBase+"/")
		resp, err := hc.Do(req)
		if err != nil {
			return err
		}
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<20))
		resp.Body.Close()
		return nil
	}
	if err := doGet(quarkPanBase + "/account/info?st=" + url.QueryEscape(st) + "&lw=scan"); err != nil {
		return "", fmt.Errorf("夸克换取 Cookie 失败：%w", err)
	}
	// Touch drive-pc so __puus is issued alongside __pus.
	_ = doGet(quarkDrivePC + "/1/clouddrive/config?pr=ucpro&fr=pc")

	seen := map[string]string{}
	var order []string
	for _, raw := range []string{quarkPanBase, quarkDrivePC} {
		pu, _ := url.Parse(raw)
		for _, ck := range jar.Cookies(pu) {
			if ck.Name == "" || ck.Value == "" {
				continue
			}
			if _, ok := seen[ck.Name]; !ok {
				order = append(order, ck.Name)
			}
			seen[ck.Name] = ck.Value
		}
	}
	if len(order) == 0 {
		return "", errors.New("夸克授权成功但未返回有效 Cookie")
	}
	parts := make([]string, 0, len(order))
	for _, name := range order {
		parts = append(parts, name+"="+seen[name])
	}
	return strings.Join(parts, "; "), nil
}

// PushCompanionPanCookie writes a netdisk cookie into all supported T3 spider
// local config endpoints on the active companion's port 9978:
//   - 王二小 / PanConfig: /proxy?do=pan&action=set<Provider>Cookie&value=...
//   - 饭太硬 / MDrive:    /proxy?do=<quark|baidu|UC|ali>&type=input&推送=...
//
// Pushing to every active endpoint unifies netdisk logins across subscriptions.
func (c *Client) PushCompanionPanCookie(ctx context.Context, provider, cookie string) error {
	cookie = strings.TrimSpace(cookie)
	if cookie == "" {
		return errors.New("Cookie 不能为空")
	}
	prov := strings.ToLower(strings.TrimSpace(provider))
	wexMap := map[string]string{
		"quark":  "setQuarkCookie",
		"baidu":  "setBaiduCookie",
		"uc":     "setUcCookie",
		"pan115": "setPan115Cookie",
		"ali":    "setAliToken",
		"tianyi": "setTianyiCookie",
		"yidong": "setYidongCookie",
	}
	fanMap := map[string]string{
		"quark": "quark",
		"baidu": "baidu",
		"uc":    "UC",
		"ali":   "ali",
	}
	wexAct := wexMap[prov]
	fanDo := fanMap[prov]
	if wexAct == "" && fanDo == "" {
		return fmt.Errorf("不支持的网盘类型：%s", provider)
	}

	bases := c.companionPanProxyBases()
	var targets []string
	for _, base := range bases {
		if wexAct != "" {
			targets = append(targets, fmt.Sprintf("%s/proxy?do=pan&action=%s&value=%s", base, wexAct, url.QueryEscape(cookie)))
		}
		if fanDo != "" {
			// 饭太硬's /proxy?do=input&csp=drive double-encodes the cookie value.
			doubleEnc := url.QueryEscape(url.QueryEscape(cookie))
			targets = append(targets, fmt.Sprintf("%s/proxy?do=%s&type=input&%%E6%%8E%%A8%%E9%%80%%81=%s", base, fanDo, doubleEnc))
		}
	}

	var okCount int
	var lastErr error
	for _, target := range targets {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
		if err != nil {
			lastErr = err
			continue
		}
		resp, err := c.companionHTTP().Do(req)
		if err != nil {
			lastErr = fmt.Errorf("写入本地网盘配置失败（请确认 T3 引擎已运行）：%w", err)
			continue
		}
		data, _ := io.ReadAll(io.LimitReader(resp.Body, 256<<10))
		resp.Body.Close()
		if resp.StatusCode >= 400 {
			lastErr = fmt.Errorf("写入 Cookie 失败（HTTP %d）", resp.StatusCode)
			continue
		}
		var out struct {
			Code int    `json:"code"`
			Msg  string `json:"msg"`
		}
		if json.Unmarshal(data, &out) == nil && out.Code != 0 {
			lastErr = errors.New(firstNonEmpty(out.Msg, "写入 Cookie 失败"))
			continue
		}
		okCount++
	}
	if okCount == 0 && lastErr != nil {
		return lastErr
	}
	return nil
}

// ClearCompanionPanCookie clears a saved netdisk cookie in the running T3
// companion so the user can cleanly switch accounts.
func (c *Client) ClearCompanionPanCookie(ctx context.Context, provider string) error {
	actionMap := map[string]string{
		"quark":  "clearQuarkCookie",
		"baidu":  "clearBaiduCookie",
		"uc":     "clearUc",
		"pan115": "clearPan115Cookie",
		"ali":    "clearAliToken",
		"tianyi": "clearTianyiCookie",
		"yidong": "clearYidongCookie",
	}
	act := actionMap[strings.ToLower(strings.TrimSpace(provider))]
	if act == "" {
		return nil
	}
	var okCount int
	var lastErr error
	for _, base := range c.companionPanProxyBases() {
		target := fmt.Sprintf("%s/proxy?do=pan&action=%s", base, act)
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
		if err != nil {
			lastErr = err
			continue
		}
		resp, err := c.companionHTTP().Do(req)
		if err != nil {
			lastErr = err
			continue
		}
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
		resp.Body.Close()
		if resp.StatusCode < 400 {
			okCount++
		} else {
			lastErr = fmt.Errorf("清除 Cookie 失败（HTTP %d）", resp.StatusCode)
		}
	}
	if okCount == 0 && lastErr != nil {
		return lastErr
	}
	return nil
}

type fishConfigProviderActions struct {
	login string
	clean string
}

var fishConfigActions = map[string]fishConfigProviderActions{
	"quark":  {login: "quark_scan", clean: "quark_clean"},
	"uc":     {login: "uc_scan", clean: "uc_clean"},
	"baidu":  {login: "baidu_scan", clean: "baidu_clean"},
	"pan115": {login: "pan115_login", clean: "pan115_clean"},
	"ali":    {login: "ali_token", clean: "ali_clean"},
	"yidong": {login: "yidong_login", clean: "yidong_clean"},
	"tianyi": {login: "tianyi_login", clean: "tianyi_clean"},
}

// PushSpiderPanCookie saves cookie/token into a csp_FishConfig-style spider by
// driving its Spider.action() -> manual Cookie/Token input dialog via /ui/events
// and /ui/input so the spider encrypts and persists the credential itself.
func (c *Client) PushSpiderPanCookie(ctx context.Context, site Site, provider, cookie string) error {
	cookie = strings.TrimSpace(cookie)
	if cookie == "" {
		return errors.New("Cookie 不能为空")
	}
	acts, ok := fishConfigActions[strings.ToLower(strings.TrimSpace(provider))]
	if !ok {
		return fmt.Errorf("不支持的网盘类型：%s", provider)
	}
	cursor := int64(0)
	if ev, err := c.CompanionUIEvents(ctx, 0, 1); err == nil && ev != nil {
		cursor = ev.Cursor
	}
	if _, err := c.SpiderAction(ctx, site, acts.login); err != nil {
		return err
	}
	dlg, nextCursor, err := c.waitCompanionDialog(ctx, cursor, 4*time.Second)
	if err != nil {
		return err
	}
	cursor = nextCursor

	// Either the first dialog already has an input field, or it is a login-method
	// chooser containing a clickable "手动输入Cookie" / "手动输入Token" / "导入凭证" row.
	inp := findCompanionInputNode(dlg.Content)
	if inp == nil {
		manual := findCompanionManualInputNode(dlg.Content)
		if manual == nil {
			_ = c.SendCompanionUIInput(ctx, map[string]any{"dialog": dlg.ID, "type": "cancel"})
			return fmt.Errorf("当前源的 %s 不支持自动写入 Cookie，请在设置中心扫码登录", provider)
		}
		if err := c.SendCompanionUIInput(ctx, map[string]any{
			"dialog": dlg.ID,
			"type":   "click",
			"view":   manual.ID,
		}); err != nil {
			return err
		}
		dlg2, next2, err := c.waitCompanionDialog(ctx, cursor, 4*time.Second)
		if err != nil {
			return err
		}
		cursor = next2
		dlg = dlg2
		inp = findCompanionInputNode(dlg.Content)
		if inp == nil {
			_ = c.SendCompanionUIInput(ctx, map[string]any{"dialog": dlg.ID, "type": "cancel"})
			return errors.New("未找到网盘凭证输入框")
		}
	}

	which := companionConfirmButton(dlg.Buttons)
	if err := c.SendCompanionUIInput(ctx, map[string]any{
		"dialog": dlg.ID,
		"type":   "button",
		"which":  which,
		"inputs": map[string]string{strconv.Itoa(inp.ID): cookie},
	}); err != nil {
		return err
	}

	// Wait briefly for confirmation dismiss/toast so we catch spider validation errors.
	deadline := time.Now().Add(2500 * time.Millisecond)
	dismissed := false
	for time.Now().Before(deadline) && ctx.Err() == nil {
		waitMs := int(time.Until(deadline).Milliseconds())
		if waitMs <= 0 {
			break
		}
		if waitMs > 800 {
			waitMs = 800
		}
		resp, err := c.CompanionUIEvents(ctx, cursor, waitMs)
		if err != nil || resp == nil {
			break
		}
		if resp.Cursor > cursor {
			cursor = resp.Cursor
		}
		for _, ev := range resp.Events {
			if ev.Type == "dismiss" && (ev.ID == dlg.ID || ev.ID == 0) {
				dismissed = true
			}
			if ev.Type == "toast" {
				msg := strings.TrimSpace(ev.Text)
				if isSpiderSaveError(msg) {
					if !dismissed {
						_ = c.SendCompanionUIInput(ctx, map[string]any{"dialog": dlg.ID, "type": "cancel"})
					}
					return errors.New(msg)
				}
				if msg != "" && dismissed {
					return nil
				}
			}
		}
		if dismissed {
			return nil
		}
	}
	return nil
}

// ClearSpiderPanCookie clears a saved netdisk credential inside a
// csp_FishConfig-style spider by invoking its clean action and confirming any
// confirmation dialog.
func (c *Client) ClearSpiderPanCookie(ctx context.Context, site Site, provider string) error {
	acts, ok := fishConfigActions[strings.ToLower(strings.TrimSpace(provider))]
	if !ok {
		return nil
	}
	cursor := int64(0)
	if ev, err := c.CompanionUIEvents(ctx, 0, 1); err == nil && ev != nil {
		cursor = ev.Cursor
	}
	if _, err := c.SpiderAction(ctx, site, acts.clean); err != nil {
		return err
	}
	dlg, _, err := c.waitCompanionDialog(ctx, cursor, 2*time.Second)
	if err != nil || dlg == nil {
		return nil
	}
	which := companionConfirmButton(dlg.Buttons)
	return c.SendCompanionUIInput(ctx, map[string]any{
		"dialog": dlg.ID,
		"type":   "button",
		"which":  which,
	})
}

func (c *Client) waitCompanionDialog(ctx context.Context, cursor int64, timeout time.Duration) (*CompanionUIDialog, int64, error) {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if err := ctx.Err(); err != nil {
			return nil, cursor, err
		}
		waitMs := int(time.Until(deadline).Milliseconds())
		if waitMs <= 0 {
			break
		}
		if waitMs > 1000 {
			waitMs = 1000
		}
		resp, err := c.CompanionUIEvents(ctx, cursor, waitMs)
		if err != nil {
			return nil, cursor, err
		}
		if resp == nil {
			return nil, cursor, errors.New("T3 引擎未运行")
		}
		if resp.Cursor > cursor {
			cursor = resp.Cursor
		}
		for i := len(resp.Events) - 1; i >= 0; i-- {
			ev := resp.Events[i]
			if (ev.Type == "show" || ev.Type == "update") && ev.Dialog != nil {
				return ev.Dialog, cursor, nil
			}
		}
	}
	return nil, cursor, errors.New("等待网盘配置弹窗超时")
}

func companionNodeText(n *CompanionUINode) string {
	if n == nil {
		return ""
	}
	var parts []string
	if s := strings.TrimSpace(n.Text); s != "" {
		parts = append(parts, s)
	}
	for _, ch := range n.Children {
		if s := companionNodeText(ch); s != "" {
			parts = append(parts, s)
		}
	}
	return strings.Join(parts, " ")
}

func findCompanionInputNode(n *CompanionUINode) *CompanionUINode {
	if n == nil {
		return nil
	}
	if n.Kind == "input" {
		return n
	}
	for _, ch := range n.Children {
		if hit := findCompanionInputNode(ch); hit != nil {
			return hit
		}
	}
	return nil
}

func findCompanionManualInputNode(n *CompanionUINode) *CompanionUINode {
	var fallback *CompanionUINode
	var walk func(*CompanionUINode) *CompanionUINode
	walk = func(cur *CompanionUINode) *CompanionUINode {
		if cur == nil {
			return nil
		}
		if cur.Clickable {
			txt := companionNodeText(cur)
			lower := strings.ToLower(txt)
			if strings.Contains(txt, "手动输入") || strings.Contains(txt, "导入凭证") {
				return cur
			}
			if fallback == nil && (strings.Contains(lower, "cookie") || strings.Contains(lower, "token")) &&
				!strings.Contains(txt, "扫码") {
				fallback = cur
			}
		}
		for _, ch := range cur.Children {
			if hit := walk(ch); hit != nil {
				return hit
			}
		}
		return nil
	}
	if hit := walk(n); hit != nil {
		return hit
	}
	return fallback
}

func companionConfirmButton(btns []CompanionUIButton) int {
	for _, b := range btns {
		if b.Which == -1 {
			return -1
		}
	}
	for _, b := range btns {
		if strings.Contains(b.Text, "保存") || strings.Contains(b.Text, "确认") || strings.Contains(b.Text, "确定") {
			return b.Which
		}
	}
	return -1
}

func isSpiderSaveError(msg string) bool {
	if msg == "" {
		return false
	}
	for _, kw := range []string{"失败", "无效", "错误", "不能为空", "不正确", "出错"} {
		if strings.Contains(msg, kw) {
			return true
		}
	}
	return false
}

var (
	_ QuarkAuthService              = (*Client)(nil)
	_ SpiderPanCookieService        = (*Client)(nil)
	_ CompanionPanConfigURLProvider = (*Client)(nil)
)
