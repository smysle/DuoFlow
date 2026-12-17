// Package core is DuoFlow's headless core for mobile and TV apps (Android TV
// and iOS / iPhone Duo): the modes' pure-Go clients behind an authenticated
// HTTP/WebSocket API on 127.0.0.1, the loopback media proxy, the optional LAN
// web remote, and the paired desktop/NAS companion. Wire types and routes are
// verified by internal/core/contract_test.go and mobile contract test suites.
package core

import (
	"context"
	"crypto/subtle"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"douyin/internal/companion"
	"douyin/internal/hub"
	"douyin/internal/media"
	"douyin/internal/netproxy"
	"douyin/internal/plugin"
)

// Config is startCore's configJson.
type Config struct {
	DeviceID        string           `json:"deviceId"`
	DeviceName      string           `json:"deviceName"`
	AppVersion      string           `json:"appVersion"`
	SystemProxy     string           `json:"systemProxy"`
	EnableRemoteWeb bool             `json:"enableRemoteWeb"`
	APIPort         int              `json:"apiPort"`
	RemotePort      int              `json:"remotePort"`
	SupportsAV1     bool             `json:"supportsAV1,omitempty"`
	ConfigDir       string           `json:"-"`
	Plugins         *plugin.Registry `json:"-"`
}

// Info is what startCore returns.
type Info struct {
	APIBaseURL          string `json:"apiBaseUrl"`
	MediaBaseURL        string `json:"mediaBaseUrl"`
	RemoteWebURL        string `json:"remoteWebUrl"`
	Token               string `json:"token"`
	Error               string `json:"error"`
	PortsChanged        bool   `json:"portsChanged,omitempty"`
	SessionsInvalidated bool   `json:"sessionsInvalidated,omitempty"`
}

// Core is one running core.
type Core struct {
	cfg         Config
	env         *env
	plugins     *plugin.Registry
	ownsPlugins bool

	marketMu sync.Mutex
	market   []plugin.MarketItem // the last market fetched, for installs by id

	modesMu     sync.Mutex
	modes       map[Mode]*lazyMode
	pluginModes map[Mode]plugin.Manifest
	modeList    []Mode
	info        Info

	// profileMu keeps users of an adapter's profile files out of a companion
	// import, from the old adapters' final flush through the last file write.
	profileMu sync.RWMutex

	lifeMu                 sync.Mutex
	suspended              bool
	stopped                atomic.Bool
	pendingLiveInvalidated bool
	apiAddr                string // remembered across Suspend so Resume rebinds the same port first
	api                    *http.Server
	apiLn                  net.Listener
	apiCancel              context.CancelFunc // cancels hijacked WS connections on Suspend/Stop
	remote                 *http.Server
	remoteLn               net.Listener
	// remotePort is the phone remote's port on every interface.
	remotePort string
	// remoteKey is the phone remote's secret, in the URL its QR code holds.
	remoteKey string
	comp      *companionState
	hidden    *hiddenStore
	update    tvUpdater
	downloads *downloads

	mu       sync.Mutex
	sessions []*PlayScope // newest last; the oldest beyond keepSessions are released

	diagMu       sync.RWMutex
	diagSnapshot DiagnosticsSnapshot
}

// keepSessions is how many play sessions keep their streams: the one
// playing, the one before (a quick back), and one preloaded.
const keepSessions = 3

// maxKeepSessions returns the session retention budget for the current OS.
// The iOS and Android phone apps keep 4 sessions so [prev, current, next1,
// next2] coexist during 3-slot warm preloading without evicting one another.
func maxKeepSessions() int {
	if runtime.GOOS == "ios" || runtime.GOOS == "android" {
		return 4
	}
	return keepSessions
}

// maxMultiLiveSessions is how many live sessions a KeepLive play keeps
// pulling at once: the iOS app's 1+2 and 2x2 live grids.
const maxMultiLiveSessions = 4

// Start starts a core over dataDir and cacheDir. It points the process's
// config, cache and temp directories there, as the packages find their
// files through os.UserConfigDir (Douyin's and TikTok's cookies). iOS is
// the exception: see checkIOSDataDir.
func Start(dataDir, cacheDir string, cfg Config) (*Core, error) {
	if dataDir == "" || cacheDir == "" {
		return nil, errors.New("core: dataDir and cacheDir are required")
	}
	for _, d := range []string{dataDir, cacheDir} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			return nil, err
		}
	}
	// An update APK has served its purpose once the core starts again (#304).
	_ = os.RemoveAll(filepath.Join(cacheDir, "update"))
	if runtime.GOOS == "ios" {
		if err := checkIOSDataDir(dataDir); err != nil {
			return nil, err
		}
	} else {
		for k, v := range map[string]string{"HOME": dataDir, "XDG_CONFIG_HOME": dataDir, "XDG_CACHE_HOME": cacheDir} {
			os.Setenv(k, v)
		}
	}
	if runtime.GOOS == "android" { // its default, /data/local/tmp, is not the app's to write
		os.Setenv("TMPDIR", cacheDir)
	}
	media.SetAV1Hardware(cfg.SupportsAV1)
	if err := netproxy.SetRuntimeSystemProxy(cfg.SystemProxy); err != nil {
		return nil, err
	}
	configDir := strings.TrimSpace(cfg.ConfigDir)
	if configDir == "" {
		if runtime.GOOS == "ios" {
			// 配置保存在独立数据目录，保留宿主已有的 HOME。
			configDir = dataDir
		} else if profile, err := os.UserConfigDir(); err == nil {
			configDir = profile
		} else {
			configDir = dataDir
		}
	}
	profileDir := filepath.Join(configDir, "Douyin")
	log, err := hub.OpenLog(filepath.Join(dataDir, "hub.json"))
	if err != nil {
		return nil, err
	}
	settings := openSettings(filepath.Join(dataDir, "tv-settings.json"))
	reg := cfg.Plugins
	ownsPlugins := false
	if reg == nil {
		reg, err = plugin.NewRegistry(plugin.RegistryOptions{
			PluginsDir: plugin.DefaultPluginsDir(configDir),
			ProfileDir: profileDir,
			ProxyURL:   strings.TrimSpace(settings.Get().ProxyURL),
		})
		if err != nil {
			return nil, err
		}
		ownsPlugins = true
	}
	c := &Core{
		cfg:         cfg,
		plugins:     reg,
		ownsPlugins: ownsPlugins,
		modes:       map[Mode]*lazyMode{},
		pluginModes: map[Mode]plugin.Manifest{},
		remoteKey:   randHex(6),
		hidden:      openHidden(filepath.Join(dataDir, "hub-hidden.json")),
	}
	c.env = &env{
		dataDir:    dataDir,
		cacheDir:   cacheDir,
		profileDir: profileDir,
		token:      randHex(32),
		settings:   settings,
		plugins:    reg,
		hub:        log,
		events:     &events{},
		bridge:     &bridge{},
	}
	for _, m := range builtinModes {
		c.modes[m] = &lazyMode{mode: m}
	}
	c.syncPluginModes()
	c.env.settings.updateAllModes(c.allModes())
	registerEnvCore(c.env, c)
	c.downloads = openDownloads(c)
	if err := c.listen(); err != nil {
		c.Stop()
		return nil, err
	}
	c.comp = newCompanionState(c)
	return c, nil
}

func (c *Core) listen() error {
	ln, err := net.Listen("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(c.cfg.APIPort)))
	if err != nil {
		return err
	}
	mediaAddr, _, _, err := media.ResumeLoopback()
	if err != nil {
		_ = ln.Close()
		return err
	}

	var rl net.Listener
	var remotePort string
	if c.cfg.EnableRemoteWeb {
		rl, err = net.Listen("tcp", net.JoinHostPort("", strconv.Itoa(c.cfg.RemotePort)))
		if err != nil {
			_ = ln.Close()
			return err
		}
		_, remotePort, _ = net.SplitHostPort(rl.Addr().String())
	}

	apiCtx, apiCancel := context.WithCancel(context.Background())
	apiSrv := &http.Server{
		Handler:           c.routes(),
		ReadHeaderTimeout: 10 * time.Second,
		BaseContext:       func(net.Listener) context.Context { return apiCtx },
	}
	var remoteSrv *http.Server
	if rl != nil {
		remoteSrv = &http.Server{Handler: c.remoteRoutes(), ReadHeaderTimeout: 10 * time.Second}
	}

	c.lifeMu.Lock()
	c.apiAddr = ln.Addr().String()
	apiBase := "http://" + c.apiAddr
	c.env.setAPIBase(apiBase)
	c.api = apiSrv
	c.apiLn = ln
	c.apiCancel = apiCancel
	c.remote = remoteSrv
	c.remoteLn = rl
	c.remotePort = remotePort
	c.info = Info{APIBaseURL: apiBase, MediaBaseURL: "http://" + mediaAddr, Token: c.env.token}
	if remoteSrv != nil {
		go remoteSrv.Serve(rl)
	}
	go apiSrv.Serve(ln)
	c.lifeMu.Unlock()

	if remoteSrv != nil {
		remoteURL := c.remoteWebURLFor(remotePort)
		c.lifeMu.Lock()
		if c.remote == remoteSrv {
			c.info.RemoteWebURL = remoteURL
		}
		c.lifeMu.Unlock()
	}
	return nil
}

// Suspend pauses background networking, closes loopback listeners and hijacked
// WebSockets, cancels active puller/live media routes (live FLV/TS/SABR,
// endless live streams, and incomplete FLV scans), and drops idle upstream
// connections before OS suspension (iOS). Bound port numbers and remaining
// media routes are preserved for Resume.
func (c *Core) Suspend() {
	c.lifeMu.Lock()
	defer c.lifeMu.Unlock()
	if c.suspended || c.stopped.Load() {
		return
	}
	c.suspended = true
	api := c.api
	apiLn := c.apiLn
	apiCancel := c.apiCancel
	remote := c.remote
	remoteLn := c.remoteLn
	c.api = nil
	c.apiLn = nil
	c.apiCancel = nil
	c.remote = nil
	c.remoteLn = nil

	if c.comp != nil {
		c.comp.suspend()
	}
	if apiCancel != nil {
		apiCancel()
	}
	if apiLn != nil {
		_ = apiLn.Close()
	}
	if remoteLn != nil {
		_ = remoteLn.Close()
	}
	if api != nil {
		_ = api.Close()
	}
	if remote != nil {
		_ = remote.Close()
	}
	media.SuspendLoopback()
	closeCoreIdleConnections()
	if c.env.hub != nil {
		_ = c.env.hub.Flush()
	}
}

// Resume re-binds the loopback API and media proxy listeners after Suspend,
// attempting to reuse the previous loopback ports first and falling back to
// ephemeral ports if the OS reassigned them. Info.PortsChanged reports whether
// either loopback address changed, and Info.SessionsInvalidated reports whether
// active playback sessions were invalidated (by port changes or canceled puller
// routes) so the client can update URLs and replay.
func (c *Core) Resume() (Info, error) {
	c.lifeMu.Lock()
	if c.stopped.Load() {
		c.lifeMu.Unlock()
		return Info{}, errors.New("core: stopped")
	}
	if !c.suspended {
		info := c.info
		info.PortsChanged = false
		info.SessionsInvalidated = false
		c.lifeMu.Unlock()
		return info, nil
	}

	mediaAddr, proxyChanged, proxyLiveInvalidated, err := media.ResumeLoopback()
	if err != nil {
		c.lifeMu.Unlock()
		return Info{}, err
	}
	liveInvalidated := c.pendingLiveInvalidated || proxyLiveInvalidated
	media.DropIdleConnections()
	closeCoreIdleConnections()

	prevAPIAddr := c.apiAddr
	prevMediaURL := c.info.MediaBaseURL
	var ln net.Listener
	if prevAPIAddr != "" {
		ln, err = net.Listen("tcp", prevAPIAddr)
	}
	if ln == nil {
		ln, err = net.Listen("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(c.cfg.APIPort)))
		if err != nil {
			c.pendingLiveInvalidated = liveInvalidated
			media.SuspendLoopback()
			c.lifeMu.Unlock()
			return Info{}, err
		}
	}
	c.pendingLiveInvalidated = false

	var rl net.Listener
	var remotePort string
	if c.cfg.EnableRemoteWeb {
		bindPort := strconv.Itoa(c.cfg.RemotePort)
		if c.cfg.RemotePort == 0 && c.remotePort != "" {
			bindPort = c.remotePort
		}
		if tryLn, rerr := net.Listen("tcp", net.JoinHostPort("", bindPort)); rerr == nil {
			rl = tryLn
		} else if c.cfg.RemotePort == 0 && c.remotePort != "" {
			if tryLn, rerr = net.Listen("tcp", net.JoinHostPort("", strconv.Itoa(c.cfg.RemotePort))); rerr == nil {
				rl = tryLn
			}
		}
		if rl != nil {
			_, remotePort, _ = net.SplitHostPort(rl.Addr().String())
		}
	}

	apiCtx, apiCancel := context.WithCancel(context.Background())
	apiSrv := &http.Server{
		Handler:           c.routes(),
		ReadHeaderTimeout: 10 * time.Second,
		BaseContext:       func(net.Listener) context.Context { return apiCtx },
	}
	var remoteSrv *http.Server
	if rl != nil {
		remoteSrv = &http.Server{Handler: c.remoteRoutes(), ReadHeaderTimeout: 10 * time.Second}
	}

	c.apiAddr = ln.Addr().String()
	apiChanged := prevAPIAddr != "" && c.apiAddr != prevAPIAddr
	newMediaURL := "http://" + mediaAddr
	mediaChanged := proxyChanged || (prevMediaURL != "" && newMediaURL != prevMediaURL)
	apiBase := "http://" + c.apiAddr
	c.env.setAPIBase(apiBase)
	c.api = apiSrv
	c.apiLn = ln
	c.apiCancel = apiCancel
	c.remote = remoteSrv
	c.remoteLn = rl
	if remotePort != "" {
		c.remotePort = remotePort
	}

	sessionsInvalidated := false
	if mediaChanged {
		c.mu.Lock()
		sessions := c.sessions
		c.sessions = nil
		c.mu.Unlock()
		for _, s := range sessions {
			s.release()
		}
		sessionsInvalidated = liveInvalidated || len(sessions) > 0
	} else if liveInvalidated {
		c.mu.Lock()
		kept := c.sessions[:0]
		var dropped []*PlayScope
		for _, s := range c.sessions {
			if s.invalidated() {
				dropped = append(dropped, s)
			} else {
				kept = append(kept, s)
			}
		}
		clear(c.sessions[len(kept):])
		c.sessions = kept
		c.mu.Unlock()
		for _, s := range dropped {
			s.release()
		}
		sessionsInvalidated = true
	}

	c.info = Info{
		APIBaseURL:          apiBase,
		MediaBaseURL:        newMediaURL,
		Token:               c.env.token,
		PortsChanged:        apiChanged || mediaChanged,
		SessionsInvalidated: sessionsInvalidated,
	}
	c.suspended = false
	if remoteSrv != nil {
		go remoteSrv.Serve(rl)
	}
	go apiSrv.Serve(ln)
	if c.comp != nil {
		c.comp.resume()
	}
	info := c.info
	c.lifeMu.Unlock()

	if remoteSrv != nil {
		remoteURL := c.remoteWebURLFor(remotePort)
		c.lifeMu.Lock()
		if c.remote == remoteSrv {
			c.info.RemoteWebURL = remoteURL
			info.RemoteWebURL = remoteURL
		}
		c.lifeMu.Unlock()
	}
	return info, nil
}

// remoteWebURL is the phone remote's address for the QR code, found again
// on each call: a TV that started before its Wi-Fi came up, or moved to
// another network, still shows one the phone can reach.
func (c *Core) remoteWebURL() string {
	c.lifeMu.Lock()
	hasRemote := c.remote != nil
	port := c.remotePort
	c.lifeMu.Unlock()
	if !hasRemote || port == "" {
		return ""
	}
	return c.remoteWebURLFor(port)
}

func (c *Core) remoteWebURLFor(port string) string {
	if port == "" {
		return ""
	}
	return "http://" + net.JoinHostPort(lanIP(), port) + "/remote?k=" + c.remoteKey
}

// lanIP finds the IPv4 address to advertise in the phone remote's QR code.
func lanIP() string {
	return pickLANIP(companion.RouteIPv4(), companion.LocalInterfaces())
}

func virtualRemoteInterface(name string) bool {
	name = strings.ToLower(name)
	if strings.TrimRight(name, "0123456789") == "lo" { // lo, lo0, etc.
		return true
	}
	for _, prefix := range []string{
		"tun", "utun", "tap", "wg", "wintun", "wireguard", "tailscale", "ppp", "zt",
		"docker", "veth", "bridge", "loopback", "clash", "mihomo", "surge", "sing-box", "singbox",
	} {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}

var (
	benchmarkPrefix = netip.MustParsePrefix("198.18.0.0/15")
	homeLANPrefix   = netip.MustParsePrefix("192.168.0.0/16")
	cgnatPrefix     = netip.MustParsePrefix("100.64.0.0/10")
)

func pickLANIP(routeIP net.IP, ifaces []companion.LANInterface) string {
	best, bestRank := "127.0.0.1", -1
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 {
			continue
		}
		virtual := virtualRemoteInterface(iface.Name)
		for _, n := range iface.IPv4 {
			ip, ok := netip.AddrFromSlice(n.IP.To4())
			if !ok || !ip.IsGlobalUnicast() || benchmarkPrefix.Contains(ip) {
				continue
			}
			onRoute := ip.IsPrivate() && n.IP.Equal(routeIP)
			if virtual && !onRoute {
				continue
			}
			rank := 1
			switch {
			case virtual:
				rank = 0
			case onRoute:
				return ip.String()
			case homeLANPrefix.Contains(ip):
				rank = 4
			case ip.IsPrivate():
				rank = 3
			case cgnatPrefix.Contains(ip):
				rank = 2
			}
			if rank > bestRank {
				best, bestRank = ip.String(), rank
			}
		}
	}
	return best
}

// Info is the running core's addresses and token.
func (c *Core) Info() Info {
	c.lifeMu.Lock()
	info := c.info
	c.lifeMu.Unlock()
	return info
}

func closeCoreIdleConnections() {
	if tr, ok := http.DefaultTransport.(*http.Transport); ok && tr != nil {
		tr.CloseIdleConnections()
	}
	closePluginCoreDirectIdleConnections()
	closeIdleImageConnections()
	downloadClient.CloseIdleConnections()
}

// Plugins returns the core's dynamic plugin registry.
func (c *Core) Plugins() *plugin.Registry { return c.plugins }

// Close is an alias for Stop.
func (c *Core) Close() error {
	c.Stop()
	return nil
}

// Stop saves state and closes the listeners and every mode.
func (c *Core) Stop() {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	c.lifeMu.Lock()
	if c.stopped.Load() {
		c.lifeMu.Unlock()
		return
	}
	c.stopped.Store(true)
	c.suspended = false
	api := c.api
	apiLn := c.apiLn
	apiCancel := c.apiCancel
	remote := c.remote
	remoteLn := c.remoteLn
	c.api = nil
	c.apiLn = nil
	c.apiCancel = nil
	c.remote = nil
	c.remoteLn = nil
	c.lifeMu.Unlock()
	if c.comp != nil {
		c.comp.close()
	}
	if apiCancel != nil {
		apiCancel()
	}
	for _, s := range []*http.Server{api, remote} {
		if s != nil {
			_ = s.Shutdown(ctx)
		}
	}
	for _, ln := range []net.Listener{apiLn, remoteLn} {
		if ln != nil {
			_ = ln.Close()
		}
	}
	if c.downloads != nil {
		c.downloads.close()
	}
	c.mu.Lock()
	sessions := c.sessions
	c.sessions = nil
	c.mu.Unlock()
	for _, s := range sessions {
		s.release()
	}
	c.profileMu.Lock()
	c.resetModes()
	if c.plugins != nil {
		_ = c.plugins.Close()
	}
	c.profileMu.Unlock()
	unregisterEnvCore(c.env)
	closeCoreIdleConnections()
	if c.env.hub != nil {
		_ = c.env.hub.Flush()
	}
}

// syncPluginModes reconciles c.modes, c.modeList, and hub sources with c.plugins.Manifests().
// It never opens plugin instances so unloaded plugins stay lazy.
func (c *Core) syncPluginModes() {
	if c.plugins == nil {
		return
	}
	manifests := c.plugins.Manifests()
	var stale []*lazyMode

	c.modesMu.Lock()
	nextList := make([]Mode, 0, len(builtinModes)+len(manifests))
	nextList = append(nextList, builtinModes...)
	seen := make(map[Mode]bool, len(manifests))
	for _, m := range manifests {
		id := strings.TrimSpace(m.ID)
		if id == "" {
			continue
		}
		mode := Mode(id)
		if constructors[mode] != nil {
			continue
		}
		seen[mode] = true
		c.pluginModes[mode] = m
		if l, exists := c.modes[mode]; !exists || l == nil {
			pid := id
			c.modes[mode] = &lazyMode{
				mode: mode,
				newFn: func(e *env) (adapter, error) {
					return newPluginMode(e, c.plugins, pid)
				},
			}
		} else if a := l.loaded(); a != nil {
			if pm, ok := a.(*pluginMode); ok {
				if cur := c.plugins.Loaded(id); cur == nil || cur != pm.inst {
					stale = append(stale, l)
				}
			}
		}
		nextList = append(nextList, mode)
		hub.RegisterSource(hub.Source(id), m.Label)
	}
	for oldMode := range c.pluginModes {
		if !seen[oldMode] {
			delete(c.pluginModes, oldMode)
			if l := c.modes[oldMode]; l != nil {
				stale = append(stale, l)
				delete(c.modes, oldMode)
			}
			hub.UnregisterSource(hub.Source(oldMode))
		}
	}
	c.modeList = nextList
	c.modesMu.Unlock()

	for _, l := range stale {
		l.reset()
	}
}

func (c *Core) allModes() []Mode {
	c.syncPluginModes()
	c.modesMu.Lock()
	defer c.modesMu.Unlock()
	if len(c.modeList) == 0 {
		if len(c.modes) > 0 {
			out := make([]Mode, 0, len(c.modes))
			for _, m := range AllModes {
				if c.modes[m] != nil {
					out = append(out, m)
				}
			}
			for m := range c.modes {
				if !slices.Contains(out, m) {
					out = append(out, m)
				}
			}
			return out
		}
		return append([]Mode(nil), AllModes...)
	}
	out := make([]Mode, len(c.modeList))
	copy(out, c.modeList)
	return out
}

func (c *Core) parseMode(s string) (Mode, bool) {
	return parseModeIn(s, c.allModes())
}

func (c *Core) lazyModeOf(m Mode) *lazyMode {
	c.syncPluginModes()
	c.modesMu.Lock()
	l := c.modes[m]
	c.modesMu.Unlock()
	return l
}

func (c *Core) pluginManifest(m Mode) (plugin.Manifest, bool) {
	c.modesMu.Lock()
	pm, ok := c.pluginModes[m]
	c.modesMu.Unlock()
	if ok {
		return pm, true
	}
	c.syncPluginModes()
	c.modesMu.Lock()
	pm, ok = c.pluginModes[m]
	c.modesMu.Unlock()
	return pm, ok
}

func (c *Core) modeMetaOf(m Mode) ModeInfo {
	if pm, ok := c.pluginManifest(m); ok {
		return pluginModeInfo(pm)
	}
	return modeMeta[m]
}

func (c *Core) snapshotLazyModes() []*lazyMode {
	c.modesMu.Lock()
	out := make([]*lazyMode, 0, len(c.modes))
	for _, l := range c.modes {
		out = append(out, l)
	}
	c.modesMu.Unlock()
	return out
}

// Trim answers mobile memory pressure (Android onTrimMemory / iOS
// didReceiveMemoryWarning): older inactive play sessions, mode caches, VOD/MKV/
// SABR caches, and idle plugin workers drop their memory back to the OS.
func (c *Core) Trim(level int) {
	c.TrimKeeping(level, "")
}

// TrimKeeping 优先保留界面正在播放的会话。预热下一条时，最后建立的会话还没有播放。
func (c *Core) TrimKeeping(level int, playingID string) {
	c.mu.Lock()
	var stale []*PlayScope
	if len(c.sessions) > 1 {
		keep := len(c.sessions) - 1
		if playingID != "" {
			for i, s := range c.sessions {
				if s.id == playingID {
					keep = i
					break
				}
			}
		}
		active := c.sessions[keep]
		stale = slices.Delete(c.sessions, keep, keep+1)
		c.sessions = []*PlayScope{active}
	}
	c.mu.Unlock()
	for _, s := range stale {
		s.release()
	}

	c.profileMu.RLock()
	for _, l := range c.snapshotLazyModes() {
		if a := l.loaded(); a != nil {
			a.Trim()
		}
	}
	c.profileMu.RUnlock()
	media.TrimCaches()
	closeCoreIdleConnections()
	if c.plugins != nil {
		c.plugins.Trim()
	}
	debug.FreeOSMemory()
}

// mode builds m for callers that only read its profile state.
func (c *Core) mode(m Mode) (adapter, error) {
	c.profileMu.RLock()
	defer c.profileMu.RUnlock()
	return c.modeLocked(m)
}

// modeLocked builds m on first use. The caller holds profileMu for as
// long as the operation can write through the adapter.
func (c *Core) modeLocked(m Mode) (adapter, error) {
	l := c.lazyModeOf(m)
	if l == nil {
		return nil, errNotFound("未知模式：" + string(m))
	}
	return l.get(c.env)
}

// resetModes closes all loaded adapters while the caller holds profileMu for writing.
func (c *Core) resetModes() {
	for _, l := range c.snapshotLazyModes() {
		l.reset()
	}
}

// signInMode is m's adapter for reporting its login: the built one, else
// one built now if m has a login saved, else nil. After a restart only the
// mode opened is built, and the others still show their logins.
func (c *Core) signInMode(m Mode) adapter {
	l := c.lazyModeOf(m)
	if l == nil {
		return nil
	}
	if a := l.loaded(); a != nil {
		return a
	}
	if m == ModeLive {
		if !hasLiveCookieFiles(c.env.profileDir) {
			return nil
		}
		a, _ := c.modeLocked(m)
		return a
	}
	if pm, ok := c.pluginManifest(m); ok {
		if _, err := os.Stat(filepath.Join(c.env.profileDir, pm.SessionFileName())); err != nil &&
			(m != ModeWeread || legacyWereadProfile(c.env.profileDir) == "") {
			return nil
		}
		a, _ := c.modeLocked(m)
		return a
	}
	f, ok := sessionFiles[m]
	if !ok {
		return nil
	}
	if _, err := os.Stat(filepath.Join(filepath.Dir(c.env.profileDir), filepath.FromSlash(f))); err != nil {
		return nil
	}
	a, _ := c.modeLocked(m)
	return a
}

var envCores sync.Map // *env -> *Core

func registerEnvCore(e *env, c *Core) {
	if e != nil && c != nil {
		envCores.Store(e, c)
	}
}

func unregisterEnvCore(e *env) {
	if e != nil {
		envCores.Delete(e)
	}
}

// peerMode returns another mode's adapter on the same Core so ModeLive shares
// Bilibili's and Douyin's configured clients without duplicating sessions.
func (e *env) peerMode(m Mode) (adapter, error) {
	v, ok := envCores.Load(e)
	if !ok {
		return nil, errors.New("core not registered")
	}
	return v.(*Core).modeLocked(m)
}

// loadedPeerMode returns another mode's adapter on the same Core only if it is
// already initialized, without triggering lazy construction.
func (e *env) loadedPeerMode(m Mode) adapter {
	v, ok := envCores.Load(e)
	if !ok {
		return nil
	}
	l := v.(*Core).lazyModeOf(m)
	if l == nil {
		return nil
	}
	return l.loaded()
}

// addSession keeps s and releases the sessions it pushes out. When s is a live
// session, older live sessions are released immediately so background FLV/TS/SABR
// live pullers never stack up across channel switches (#468). A keepLive live
// session joins a live grid instead: the older live sessions stay, up to
// maxMultiLiveSessions with s, and do not count against keepSessions.
func (c *Core) addSession(s *PlayScope, keepLive bool) {
	c.mu.Lock()
	var drop []*PlayScope
	live := s.isLive()
	grid := live && keepLive
	if live {
		older := 0 // older live sessions s keeps beside it
		if grid {
			older = maxMultiLiveSessions - 1
		}
		lives := 0
		for _, old := range c.sessions {
			if old.isLive() {
				lives++
			}
		}
		kept := make([]*PlayScope, 0, len(c.sessions))
		for _, old := range c.sessions { // oldest first
			if lives > older && old.isLive() {
				drop = append(drop, old)
				lives--
			} else {
				kept = append(kept, old)
			}
		}
		c.sessions = kept
	}
	c.sessions = append(c.sessions, s)
	if n := len(c.sessions) - maxKeepSessions(); n > 0 && !grid {
		drop = append(drop, c.sessions[:n]...)
		c.sessions = append([]*PlayScope(nil), c.sessions[n:]...)
	}
	c.mu.Unlock()
	for _, old := range drop {
		old.release()
	}
}

// 宿主未提供 HOME 时，从 Foundation 给出的目录推导容器。先校验真实路径，再设置环境。
func checkIOSDataDir(dataDir string) error {
	root, err := os.UserConfigDir()
	var home string
	if os.Getenv("HOME") == "" {
		root = filepath.Clean(dataDir)
		if filepath.Base(root) == "data" && filepath.Base(filepath.Dir(root)) == "DuoFlowCore" {
			root = filepath.Dir(filepath.Dir(root))
		}
		home = filepath.Dir(filepath.Dir(root))
		if !filepath.IsAbs(root) || root != filepath.Join(home, "Library", "Application Support") {
			return errors.New("core: iOS data directory must be under Application Support")
		}
	} else if err != nil {
		return err
	}
	root, err = filepath.EvalSymlinks(root)
	if err != nil {
		return err
	}
	dir, err := filepath.EvalSymlinks(dataDir)
	if err != nil {
		return err
	}
	if rel, err := filepath.Rel(root, dir); err != nil || !filepath.IsLocal(rel) {
		return errors.New("core: iOS data directory must be under Application Support")
	}
	if home != "" {
		return os.Setenv("HOME", home)
	}
	return nil
}

// closeSession removes and releases the play session with id (#468).
func (c *Core) closeSession(id string) bool {
	c.mu.Lock()
	var target *PlayScope
	for i, s := range c.sessions {
		if s.id == id {
			target = s
			c.sessions = slices.Delete(c.sessions, i, i+1)
			break
		}
	}
	c.mu.Unlock()
	if target != nil {
		target.release()
		return true
	}
	return false
}

// authorized checks the Bearer token, or the token query a WebSocket, an
// image loader or a subtitle fetch carries.
func (c *Core) authorized(r *http.Request) bool {
	got := r.URL.Query().Get("token")
	if h := r.Header.Get("Authorization"); len(h) > 7 && h[:7] == "Bearer " {
		got = h[7:]
	}
	return got != "" && subtle.ConstantTimeCompare([]byte(got), []byte(c.env.token)) == 1
}
