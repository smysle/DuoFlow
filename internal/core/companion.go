package core

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"douyin/internal/companion"
	"douyin/internal/fq"
	"douyin/internal/hub"
	"douyin/internal/live"
)

// companionState is the TV's side of the desktop companion: the client, its
// event stream, and the offloader the modes reach the desktop through.
type companionState struct {
	c         *Core
	client    *companion.Client
	probeHost func(context.Context, string, time.Duration) (companion.Peer, error)

	loopMu     sync.Mutex // serializes startLoop / stopLoop transitions
	mu         sync.Mutex
	closed     bool
	runCtx     context.Context
	runCancel  context.CancelFunc
	runDone    chan struct{}
	caps       []string
	lastSyncAt string
	syncTime   *time.Timer // a pending history sync

	// syncMu runs one desktop sync at a time, export through import, so a
	// sync that exported an older snapshot cannot land after a newer one.
	syncMu sync.Mutex
}

// externalEngine is MyTV's hook for the desktop's TVBox T3 engine.
type externalEngine interface {
	SetExternalEngine(engineURL string) error
}

func newCompanionState(c *Core) *companionState {
	id := c.cfg.DeviceID
	if id == "" {
		id = "tv-" + randHex(6)
	}
	name := c.cfg.DeviceName
	if name == "" {
		name = "MyDouyin TV"
	}
	s := &companionState{
		c:         c,
		client:    companion.NewClient(filepath.Join(c.env.dataDir, "companion.json"), id, name),
		probeHost: companion.ProbeHost,
	}
	c.env.setOffload(offloadClient{s.client})
	c.env.built = s.built
	c.env.paired = func() bool { _, ok := s.client.Paired(); return ok }
	s.startLoop()
	return s
}

func (s *companionState) startLoop() {
	s.loopMu.Lock()
	defer s.loopMu.Unlock()

	s.mu.Lock()
	if s.closed || s.runCancel != nil {
		s.mu.Unlock()
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	s.runCtx = ctx
	s.runCancel = cancel
	s.runDone = done
	s.mu.Unlock()
	go func() {
		defer close(done)
		s.client.Run(ctx, s.onEvent, s.onStatus)
	}()
}

func (s *companionState) stopLoop(closing bool) {
	s.loopMu.Lock()
	defer s.loopMu.Unlock()

	s.mu.Lock()
	if closing {
		s.closed = true
	}
	cancel := s.runCancel
	done := s.runDone
	s.runCtx = nil
	s.runCancel = nil
	s.runDone = nil
	if s.syncTime != nil {
		s.syncTime.Stop()
		s.syncTime = nil
	}
	s.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if done != nil {
		<-done
	}
}

func (s *companionState) suspend() { s.stopLoop(false) }
func (s *companionState) resume()  { s.startLoop() }
func (s *companionState) close()   { s.stopLoop(true) }

// built points MyTV at the desktop's engine as it is built.
func (s *companionState) built(m Mode, a adapter) {
	if e, ok := a.(externalEngine); ok {
		_ = e.SetExternalEngine(s.client.EngineURL())
	}
}

func (s *companionState) updateEngine() {
	s.c.profileMu.RLock()
	defer s.c.profileMu.RUnlock()
	if l := s.c.lazyModeOf(ModeTVBox); l != nil {
		if a := l.loaded(); a != nil {
			s.built(ModeTVBox, a)
		}
	}
}

func (s *companionState) onStatus(online bool) {
	peer, paired := s.client.Paired()
	s.c.env.events.Emit(EvCompanionStatus, map[string]any{"paired": paired, "online": online, "peerName": peer.Name})
	if !online {
		return
	}
	s.updateEngine()
	s.mu.Lock()
	parent := s.runCtx
	s.mu.Unlock()
	if parent == nil {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(parent, 15*time.Second)
		defer cancel()
		if p, err := s.client.Ping(ctx); err == nil {
			s.mu.Lock()
			s.caps = p.Capabilities
			s.mu.Unlock()
		}
		_, _ = s.syncHistory(ctx)
	}()
}

func (s *companionState) onEvent(ev companion.Event) {
	if ev.Type != companion.EvHandoff {
		return
	}
	var h companion.Handoff
	if json.Unmarshal(ev.Payload, &h) != nil || h.Item.ID == "" {
		return
	}
	if _, ok := s.c.parseMode(string(h.Item.Source)); !ok {
		return
	}
	s.c.env.events.Emit(EvHandoff, map[string]any{
		"card": s.c.itemCard(h.Item), "positionSec": h.PositionSec, "episode": h.Episode,
	})
}

// historyChanged syncs the timeline with the desktop 10 s after the last
// change, so a playing video's progress reports make one sync.
func (s *companionState) historyChanged() {
	if !s.client.Online() {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.runCtx == nil {
		return
	}
	parent := s.runCtx
	if s.syncTime != nil {
		s.syncTime.Stop()
	}
	s.syncTime = time.AfterFunc(10*time.Second, func() {
		ctx, cancel := context.WithTimeout(parent, 20*time.Second)
		defer cancel()
		_, _ = s.syncHistory(ctx)
	})
}

// syncHistory sends the TV's timeline and records the desktop's merged one:
// both sides keep each item's latest play (hub.Log.Record is LWW by
// WatchedAt), so repeating a sync changes nothing.
func (s *companionState) syncHistory(ctx context.Context) (int, error) {
	merged, err := s.client.SyncHistory(ctx, s.c.env.hub.Recent(0))
	if err != nil {
		return 0, err
	}
	items := slices.DeleteFunc(merged, func(it hub.Item) bool { return it.WatchedAt.IsZero() })
	s.c.env.hub.RecordBatch(items)
	return len(merged), nil
}

// offloadClient is the companion client as the modes' offloader.
type offloadClient struct{ c *companion.Client }

func (o offloadClient) Online() bool { return o.c.Online() }

func (o offloadClient) WebEval(ctx context.Context, platform, op, pageURL, js string) (WebResult, error) {
	r, err := o.c.WebEval(ctx, companion.WebEvalRequest{Platform: platform, Op: op, URL: pageURL, JS: js})
	if err != nil {
		return WebResult{}, err
	}
	out := WebResult{Value: r.Value}
	for _, ck := range r.Cookies {
		out.Cookies = append(out.Cookies, webCookie{Name: ck.Name, Value: ck.Value, Domain: ck.Domain, Path: ck.Path})
	}
	return out, nil
}

func (o offloadClient) YTPrepare(ctx context.Context, req YTPrepare) (YTPrepared, error) {
	r, err := o.c.YTPrepare(ctx, companion.YTPrepareRequest(req))
	if err != nil {
		return YTPrepared{}, err
	}
	return YTPrepared(r), nil
}

func (c *Core) compDiscover(r *http.Request) (any, error) {
	peers, err := companion.Discover(r.Context(), 1500*time.Millisecond)
	if err != nil {
		return nil, ErrUpstream(err)
	}
	if p, ok := c.comp.client.Paired(); ok {
		for _, f := range peers {
			if f.ID == p.ID {
				c.comp.client.Rehost(f) // the desktop's address changed
			}
		}
	}
	if peers == nil {
		peers = []companion.Peer{}
	}
	return map[string]any{"peers": peers}, nil
}

func (c *Core) compPair(r *http.Request) (any, error) {
	var body struct {
		Host string `json:"host"`
		Port int    `json:"port"`
		Code string `json:"code"`
	}
	if err := decodeBody(r, &body); err != nil {
		return nil, err
	}
	body.Code = strings.TrimSpace(body.Code)
	host, port, err := parseCompanionAddr(body.Host, body.Port)
	if err != nil {
		return nil, errBadRequest(err.Error())
	}
	if len(body.Code) != 6 {
		return nil, errBadRequest("需要电脑的地址和 6 位配对码")
	}
	if port == 0 {
		probe := c.comp.probeHost
		if probe == nil {
			probe = companion.ProbeHost
		}
		probed, err := probe(r.Context(), host, 2*time.Second)
		if err != nil || probed.Port <= 0 {
			return nil, &Error{
				Status:  http.StatusBadGateway,
				Code:    "pair_failed",
				Message: "连不上这台电脑，请填写电脑上显示的完整 IP:端口，并确认防火墙已放行",
				Action:  ActionRetry,
			}
		}
		port = probed.Port
	}
	peer, err := c.comp.client.Pair(r.Context(), host, port, body.Code)
	if err != nil {
		return nil, &Error{Status: http.StatusForbidden, Code: "pair_failed", Message: err.Error(), Action: ActionRetry}
	}
	go func() { // bring the desktop's setup over at once
		ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
		defer cancel()
		if res, err := c.syncCompanion(ctx); err != nil {
			c.env.events.Emit(EvToast, map[string]string{"message": "同步电脑配置失败：" + err.Error(), "level": "warn"})
		} else {
			c.env.events.Emit(EvToast, map[string]string{"message": res.summary(), "level": "info"})
		}
	}()
	return map[string]any{"paired": true, "peerId": peer.ID, "peerName": peer.Name}, nil
}

// parseCompanionAddr parses a desktop host with an optional inline ":port".
// A resulting port of 0 means the caller should probe DiscoveryPort via UDP.
func parseCompanionAddr(rawHost string, rawPort int) (string, int, error) {
	if rawPort < 0 || rawPort > 65535 {
		return "", 0, errors.New("端口应为 1-65535 之间的数字")
	}
	s := strings.NewReplacer("：", ":", "。", ".").Replace(strings.TrimSpace(rawHost))
	for _, prefix := range []string{"http://", "https://"} {
		if len(s) >= len(prefix) && strings.EqualFold(s[:len(prefix)], prefix) {
			s = s[len(prefix):]
			break
		}
	}
	s = strings.TrimRight(s, "/")
	if s == "" {
		return "", 0, errors.New("需要电脑的地址和 6 位配对码")
	}
	host, port := s, rawPort
	if strings.Contains(s, ":") {
		if h, pStr, err := net.SplitHostPort(s); err == nil {
			p, err := strconv.Atoi(pStr)
			if err != nil || p <= 0 || p > 65535 {
				return "", 0, errors.New("端口应为 1-65535 之间的数字")
			}
			host, port = h, p
		} else if strings.HasPrefix(s, "[") && strings.HasSuffix(s, "]") && net.ParseIP(s[1:len(s)-1]) != nil {
			host = s[1 : len(s)-1]
		} else if net.ParseIP(s) != nil {
			host = s
		} else {
			return "", 0, errors.New("电脑地址格式不对，请填写 IP 或 IP:端口")
		}
	}
	host = strings.TrimSpace(host)
	if host == "" || strings.ContainsAny(host, " \t\r\n/?#") {
		return "", 0, errors.New("电脑地址格式不对，请填写 IP 或 IP:端口")
	}
	return host, port, nil
}

func (s *companionState) setLastSyncAt(ts string) {
	s.mu.Lock()
	s.lastSyncAt = ts
	s.mu.Unlock()
}

func (c *Core) compUnpair(*http.Request) (any, error) {
	if err := c.comp.client.Unpair(); err != nil {
		return nil, err
	}
	c.comp.setLastSyncAt("")
	c.env.events.Emit(EvCompanionStatus, map[string]any{"paired": false, "online": false, "peerName": ""})
	c.comp.updateEngine()
	return map[string]bool{"ok": true}, nil
}

func (c *Core) compStatus(*http.Request) (any, error) {
	peer, paired := c.comp.client.Paired()
	c.comp.mu.Lock()
	caps := append([]string{}, c.comp.caps...)
	lastSyncAt := c.comp.lastSyncAt
	c.comp.mu.Unlock()
	return map[string]any{
		"paired": paired, "online": c.comp.client.Online(), "peerId": peer.ID, "peerName": peer.Name,
		"host": peer.Host, "port": peer.Port, "capabilities": caps, "lastSyncAt": lastSyncAt,
	}, nil
}

func (c *Core) compSync(r *http.Request) (any, error) {
	if _, ok := c.comp.client.Paired(); !ok {
		return nil, ErrNeedCompanion("还没有配对电脑")
	}
	res, err := c.syncCompanion(r.Context())
	if err != nil {
		return nil, ErrUpstream(err)
	}
	return res, nil
}

type syncResult struct {
	Files   int `json:"files"`
	History int `json:"history"`
}

func (r syncResult) summary() string {
	return "已从电脑同步 " + strconv.Itoa(r.Files) + " 项配置与登录、" + strconv.Itoa(r.History) + " 条观看记录"
}

// syncCompanion brings the desktop's config, sessions and history over:
// its files land under the TV's config dir as on the desktop, the modes
// using them are rebuilt, and its proxy, TikTok region and blocked words
// go into the TV's settings.
func (c *Core) syncCompanion(ctx context.Context) (syncResult, error) {
	c.comp.syncMu.Lock()
	defer c.comp.syncMu.Unlock()
	exp, err := c.comp.client.Export(ctx, companion.PartConfig, companion.PartSessions)
	if err != nil {
		return syncResult{}, err
	}
	n, err := c.importFiles(exp.Files)
	if err != nil {
		return syncResult{}, err
	}
	h, _ := c.comp.syncHistory(ctx)
	c.comp.setLastSyncAt(time.Now().UTC().Format(time.RFC3339))
	c.emitCompanionSynced(ctx, exp.Files)
	return syncResult{Files: n, History: h}, nil
}

func (c *Core) emitCompanionSynced(ctx context.Context, files []companion.File) {
	if c.stopped.Load() {
		return
	}
	peer, paired := c.comp.client.Paired()
	c.env.events.Emit(EvCompanionStatus, map[string]any{
		"paired": paired, "online": c.comp.client.Online(), "peerName": peer.Name,
	})
	authModes := c.syncedAuthModes(files)
	if len(authModes) == 0 {
		return
	}
	type authTarget struct {
		mode    Mode
		adapter adapter
	}
	targets := make([]authTarget, 0, len(authModes))
	c.profileMu.RLock()
	if c.stopped.Load() {
		c.profileMu.RUnlock()
		return
	}
	for _, m := range authModes {
		var a adapter
		if _, isPlugin := c.pluginManifest(m); isPlugin {
			// Skip unloaded plugins to avoid eagerly spinning up JS VMs during
			// companion sync (Jetsam risk on iOS); /api/v1/auth/status hydrates
			// unloaded plugins lazily on demand.
			if l := c.lazyModeOf(m); l != nil {
				a = l.loaded()
			}
		} else {
			a = c.signInMode(m)
		}
		if a != nil {
			targets = append(targets, authTarget{mode: m, adapter: a})
		}
	}
	c.profileMu.RUnlock()

	for _, t := range targets {
		if c.stopped.Load() || ctx.Err() != nil {
			return
		}
		st := t.adapter.Auth(ctx)
		if c.stopped.Load() {
			return
		}
		c.env.events.Emit(EvAuthUpdated, map[string]any{
			"mode": t.mode, "signedIn": st.SignedIn, "account": st.Account,
		})
	}
}

func (c *Core) syncedAuthModes(files []companion.File) []Mode {
	if len(files) == 0 {
		return nil
	}
	byPath := make(map[string]Mode, len(sessionFiles)+4)
	for m, rel := range sessionFiles {
		byPath[rel] = m
	}
	byPath["Douyin/huya-cookies.json"] = ModeLive
	byPath["Douyin/douyu-cookies.json"] = ModeLive
	for _, m := range c.allModes() {
		if pm, ok := c.pluginManifest(m); ok {
			byPath["Douyin/"+pm.SessionFileName()] = m
		}
	}
	seen := map[Mode]bool{}
	var out []Mode
	for _, f := range files {
		rel, ok := importPath(f.Path)
		if !ok {
			continue
		}
		if m, ok := byPath[rel]; ok && !seen[m] {
			seen[m] = true
			out = append(out, m)
		}
	}
	return out
}

func (c *Core) importFiles(files []companion.File) (int, error) {
	root := filepath.Dir(c.env.profileDir) // the TV's os.UserConfigDir()
	n := 0
	for _, f := range files {
		rel, ok := importPath(f.Path)
		if !ok {
			continue
		}
		if n == 0 {
			// Close may flush local state. Do it before the first importable file.
			c.profileMu.Lock()
			defer func() {
				if c.plugins != nil {
					_ = c.plugins.Close()
					_ = c.plugins.Reload()
					c.syncPluginModes()
					c.env.settings.updateAllModes(c.allModes())
				}
				c.profileMu.Unlock()
			}()
			c.resetModes()
		}
		if rel == "Douyin/settings.json" {
			if err := c.importDesktopSettings(f.Data); err != nil {
				return n, err
			}
			n++
			continue
		}
		if rel == "Douyin/live-follows.json" {
			if err := c.importLiveFollows(filepath.Join(root, filepath.FromSlash(rel)), f.Data); err != nil {
				return n, err
			}
			n++
			continue
		}
		if rel == "Douyin/fanqie/fanqie-shelf.json" {
			if err := c.importFanqieShelf(filepath.Join(root, filepath.FromSlash(rel)), f.Data); err != nil {
				return n, err
			}
			n++
			continue
		}
		if err := writeFileAtomic(filepath.Join(root, filepath.FromSlash(rel)), f.Data); err != nil {
			return n, err
		}
		n++
	}
	return n, nil
}

// importPath allows only the desktop's own data: a clean relative path in
// its Douyin or TikTok directory.
func importPath(p string) (string, bool) {
	clean := path.Clean(p)
	if clean != p || path.IsAbs(clean) || strings.HasPrefix(clean, "../") || clean == ".." {
		return "", false
	}
	if !strings.HasPrefix(clean, "Douyin/") && !strings.HasPrefix(clean, "TikTok/") {
		return "", false
	}
	return clean, true
}

// importDesktopSettings takes from the desktop's settings what the TV
// shares with it.
func (c *Core) importDesktopSettings(raw []byte) error {
	var d struct {
		ProxyURL     string   `json:"proxyUrl"`
		TikTokRegion string   `json:"tiktokRegion"`
		DanmakuBlock []string `json:"danmakuBlock"`
	}
	if err := json.Unmarshal(raw, &d); err != nil {
		return errors.New("电脑设置读不出来")
	}
	patch := map[string]any{}
	if d.ProxyURL != "" {
		patch["proxyUrl"] = d.ProxyURL
	}
	if d.TikTokRegion != "" {
		patch["tiktokRegion"] = d.TikTokRegion
	}
	if len(d.DanmakuBlock) > 0 {
		patch["danmakuBlock"] = d.DanmakuBlock
	}
	if len(patch) == 0 {
		return nil
	}
	oldProxy := c.env.settings.Get().ProxyURL
	b, _ := json.Marshal(patch)
	cur, err := c.applySettings(b)
	if err == nil && cur.ProxyURL != oldProxy {
		c.env.events.Emit(EvRemoteProxy, map[string]any{"proxyUrl": cur.ProxyURL})
	}
	return err
}

// importFanqieShelf merges desktop Fanqie shelf and reading progress into the
// TV's fanqie-shelf.json without discarding newer TV-local reading progress.
func (c *Core) importFanqieShelf(shelfPath string, raw []byte) error {
	st, err := fq.NewStore(filepath.Dir(shelfPath), nil)
	if err != nil {
		return err
	}
	_, _, err = st.ImportJSON(raw)
	return err
}

// importLiveFollows merges desktop live subscriptions additively into the TV's
// live-follows.json so TV-local follows, remarks and custom groups are kept.
func (c *Core) importLiveFollows(followsPath string, raw []byte) error {
	if l := c.lazyModeOf(ModeLive); l != nil {
		if a := l.loaded(); a != nil {
			if lm, ok := a.(*liveMode); ok && lm.hub != nil && lm.hub.Follows() != nil {
				_, err := lm.hub.Follows().ImportBackup(raw)
				return err
			}
		}
	}
	st, err := live.NewFollowStore(followsPath)
	if err != nil {
		return err
	}
	if _, err := st.ImportBackup(raw); err != nil {
		return err
	}
	if _, statErr := os.Stat(followsPath); errors.Is(statErr, os.ErrNotExist) {
		return st.Save()
	}
	return nil
}
