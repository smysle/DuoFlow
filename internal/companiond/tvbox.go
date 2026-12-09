package companiond

import (
	"bytes"
	"context"
	"errors"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"douyin/internal/tvbox"
)

const tvboxInspectTimeout = 10 * time.Second

var javaVersionRe = regexp.MustCompile(`version\s+"([^"]+)"|openjdk\s+([0-9][^\s"]*)`)

// TVBoxSourceView describes one subscription source in /admin/api/tvbox.
type TVBoxSourceView struct {
	Name      string `json:"name"`
	URL       string `json:"url"`
	Active    bool   `json:"active"`
	SiteCount int    `json:"siteCount"`
}

// TVBoxLiveView describes one live playlist entry from the active subscription.
type TVBoxLiveView struct {
	Name string `json:"name"`
	URL  string `json:"url"`
}

// TVBoxEngineView describes the headless T3 JVM engine state.
type TVBoxEngineView struct {
	Installed   bool   `json:"installed"`
	Running     bool   `json:"running"`
	JavaFound   bool   `json:"javaFound"`
	JavaVersion string `json:"javaVersion"`
	BaseURL     string `json:"baseUrl"`
	Error       string `json:"error"`
}

// TVBoxView is the JSON payload returned by /admin/api/tvbox and source mutations.
type TVBoxView struct {
	ActiveSourceURL string            `json:"activeSourceUrl"`
	Sources         []TVBoxSourceView `json:"sources"`
	Lives           []TVBoxLiveView   `json:"lives"`
	TMDBAPIKeySet   bool              `json:"tmdbApiKeySet"`
	Engine          TVBoxEngineView   `json:"engine"`
}

type tvboxManager struct {
	dir    string
	store  *tvbox.Store
	client *tvbox.Client

	mu          sync.Mutex
	siteCounts  map[string]int
	activeURL   string
	activeLives []TVBoxLiveView
	javaPathVer map[string]string
}

func newTVBoxManager(dataDir, proxyURL string) *tvboxManager {
	dir := filepath.Join(dataDir, "Douyin", "tvbox")
	client := tvbox.New(tvbox.Config{
		ProfileDir: dir,
		ProxyURL:   strings.TrimSpace(proxyURL),
	})
	st := tvbox.NewStore(dir)
	saved := st.LoadState()
	if saved.CompanionDir != "" || saved.CompanionJavaPath != "" || saved.CompanionURL != "" {
		client.ConfigureCompanion(saved.CompanionDir, saved.CompanionJavaPath, saved.CompanionURL)
	}
	return &tvboxManager{
		dir:         dir,
		store:       st,
		client:      client,
		siteCounts:  map[string]int{},
		activeLives: []TVBoxLiveView{},
		javaPathVer: map[string]string{},
	}
}

func (m *tvboxManager) Close() {
	if m != nil && m.client != nil {
		_ = m.client.Close()
	}
}

func (m *tvboxManager) SetProxy(raw string) error {
	return m.client.SetProxy(strings.TrimSpace(raw))
}

func (m *tvboxManager) EngineURL(ctx context.Context) (string, error) {
	st, err := m.client.StartCompanion(ctx)
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(st.BaseURL) == "" {
		return "", errors.New("安卓源引擎未运行")
	}
	return st.BaseURL, nil
}

func (m *tvboxManager) View(ctx context.Context) TVBoxView {
	state := m.store.LoadState()
	var activeSub *tvbox.Subscription
	for i := range state.Subscriptions {
		if state.Subscriptions[i].ID == state.ActiveSubID {
			activeSub = &state.Subscriptions[i]
			break
		}
	}
	if activeSub == nil && len(state.Subscriptions) > 0 {
		activeSub = &state.Subscriptions[0]
	}

	if activeSub != nil {
		m.mu.Lock()
		_, known := m.siteCounts[activeSub.URL]
		sameActive := m.activeURL == activeSub.URL
		m.mu.Unlock()
		if !known || !sameActive {
			m.inspectSource(ctx, activeSub.URL, state.ActiveDepotURL, true)
		}
	}

	m.mu.Lock()
	sources := make([]TVBoxSourceView, 0, len(state.Subscriptions))
	activeURL := ""
	if activeSub != nil {
		activeURL = activeSub.URL
	}
	for _, sub := range state.Subscriptions {
		isActive := activeSub != nil && sub.ID == activeSub.ID
		sources = append(sources, TVBoxSourceView{
			Name:      sub.Name,
			URL:       sub.URL,
			Active:    isActive,
			SiteCount: m.siteCounts[sub.URL],
		})
	}
	lives := []TVBoxLiveView{}
	if activeURL != "" && m.activeURL == activeURL && len(m.activeLives) > 0 {
		lives = append(lives, m.activeLives...)
	}
	m.mu.Unlock()

	return TVBoxView{
		ActiveSourceURL: activeURL,
		Sources:         sources,
		Lives:           lives,
		TMDBAPIKeySet:   strings.TrimSpace(state.TMDBKey) != "",
		Engine:          m.engineView(m.client.CompanionStatus(), nil),
	}
}

func (m *tvboxManager) inspectSource(ctx context.Context, subURL, depotURL string, isActive bool) {
	subURL = strings.TrimSpace(subURL)
	if subURL == "" {
		return
	}
	ictx, cancel := context.WithTimeout(ctx, tvboxInspectTimeout)
	defer cancel()
	cfg, err := m.client.LoadConfig(ictx, subURL, depotURL)
	if err != nil || cfg == nil {
		if isActive {
			m.mu.Lock()
			if m.activeURL != subURL {
				m.activeURL = subURL
				m.activeLives = []TVBoxLiveView{}
			}
			m.mu.Unlock()
		}
		return
	}
	lives := make([]TVBoxLiveView, 0, len(cfg.Lives))
	for _, l := range cfg.Lives {
		if strings.TrimSpace(l.URL) == "" && len(l.Channels) == 0 {
			continue
		}
		lives = append(lives, TVBoxLiveView{Name: l.Name, URL: l.URL})
	}
	m.mu.Lock()
	m.siteCounts[subURL] = len(cfg.Sites)
	if isActive {
		m.activeURL = subURL
		m.activeLives = lives
	}
	m.mu.Unlock()
}

func (m *tvboxManager) AddSource(ctx context.Context, name, rawURL string, activate bool) (TVBoxView, error) {
	rawURL = strings.TrimSpace(rawURL)
	if rawURL == "" {
		return TVBoxView{}, errBadInput("请填写订阅源地址")
	}
	sub, st, err := m.store.AddSubscription(name, rawURL)
	if err != nil {
		return TVBoxView{}, errBadInput(err.Error())
	}
	if activate && st.ActiveSubID != sub.ID {
		st.ActiveSubID = sub.ID
		st.ActiveDepotURL = ""
		st.ActiveSiteKey = ""
		if err := m.store.SaveState(st); err != nil {
			return TVBoxView{}, err
		}
	}
	isActive := st.ActiveSubID == sub.ID
	m.inspectSource(ctx, sub.URL, "", isActive)
	return m.View(ctx), nil
}

func (m *tvboxManager) ActivateSource(ctx context.Context, rawURL string) (TVBoxView, error) {
	rawURL = strings.TrimSpace(rawURL)
	if rawURL == "" {
		return TVBoxView{}, errBadInput("请填写要激活的订阅源地址")
	}
	st := m.store.LoadState()
	var target *tvbox.Subscription
	for i := range st.Subscriptions {
		if st.Subscriptions[i].URL == rawURL {
			target = &st.Subscriptions[i]
			break
		}
	}
	if target == nil {
		return TVBoxView{}, errNotFoundInput("未找到该订阅源")
	}
	st.ActiveSubID = target.ID
	st.ActiveDepotURL = ""
	st.ActiveSiteKey = ""
	if err := m.store.SaveState(st); err != nil {
		return TVBoxView{}, err
	}
	m.inspectSource(ctx, target.URL, "", true)
	return m.View(ctx), nil
}

func (m *tvboxManager) RemoveSource(ctx context.Context, rawURL string) (TVBoxView, error) {
	rawURL = strings.TrimSpace(rawURL)
	if rawURL == "" {
		return TVBoxView{}, errBadInput("请填写要删除的订阅源地址")
	}
	st := m.store.LoadState()
	targetID := ""
	for _, sub := range st.Subscriptions {
		if sub.URL == rawURL {
			targetID = sub.ID
			break
		}
	}
	if targetID == "" {
		return TVBoxView{}, errNotFoundInput("未找到该订阅源")
	}
	if _, err := m.store.RemoveSubscription(targetID); err != nil {
		return TVBoxView{}, err
	}
	m.mu.Lock()
	delete(m.siteCounts, rawURL)
	if m.activeURL == rawURL {
		m.activeURL = ""
		m.activeLives = []TVBoxLiveView{}
	}
	m.mu.Unlock()
	return m.View(ctx), nil
}

func (m *tvboxManager) SetTMDBKey(key string) error {
	_, err := m.store.SetTMDBKey(key)
	return err
}

func (m *tvboxManager) EngineAction(ctx context.Context, action string) (TVBoxEngineView, error) {
	switch strings.ToLower(strings.TrimSpace(action)) {
	case "start":
		st, err := m.client.StartCompanion(ctx)
		return m.engineView(st, err), err
	case "stop":
		err := m.client.StopCompanion()
		return m.engineView(m.client.CompanionStatus(), err), err
	case "install":
		st, err := m.client.InstallCompanion(ctx, "", nil)
		return m.engineView(st, err), err
	default:
		return TVBoxEngineView{}, errBadInput("未知引擎操作：" + action)
	}
}

func (m *tvboxManager) engineView(st tvbox.CompanionStatus, actionErr error) TVBoxEngineView {
	javaPath := strings.TrimSpace(st.JavaPath)
	javaVer := strings.TrimSpace(st.JavaVersion)
	if javaPath != "" && javaVer == "" {
		javaVer = m.probeJavaVersion(javaPath)
	}
	errStr := strings.TrimSpace(st.Err)
	if actionErr != nil && errStr == "" {
		errStr = actionErr.Error()
	}
	return TVBoxEngineView{
		Installed:   st.Installed,
		Running:     st.Running,
		JavaFound:   javaPath != "",
		JavaVersion: javaVer,
		BaseURL:     st.BaseURL,
		Error:       errStr,
	}
}

func (m *tvboxManager) probeJavaVersion(javaPath string) string {
	m.mu.Lock()
	if v, ok := m.javaPathVer[javaPath]; ok {
		m.mu.Unlock()
		return v
	}
	m.mu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, javaPath, "-version")
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	ver := ""
	if err := cmd.Run(); err == nil {
		raw := out.String()
		if sub := javaVersionRe.FindStringSubmatch(raw); len(sub) >= 3 {
			ver = firstNonEmpty(sub[1], sub[2])
		} else if line, _, _ := strings.Cut(strings.TrimSpace(raw), "\n"); line != "" {
			ver = strings.TrimSpace(line)
		}
	}

	m.mu.Lock()
	m.javaPathVer[javaPath] = ver
	m.mu.Unlock()
	return ver
}
