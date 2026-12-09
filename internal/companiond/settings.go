package companiond

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"douyin/internal/netproxy"
)

const (
	defaultTikTokRegion = "US"
	defaultTTSProvider  = "openai"
	clearSecretSentinel = "__clear__"
)

// TTSSettingsView is the public JSON view of OpenAI-compatible TTS settings.
// The raw API key is never returned by GET /admin/api/settings.
type TTSSettingsView struct {
	Provider  string `json:"provider"`
	APIURL    string `json:"apiUrl"`
	APIKeySet bool   `json:"apiKeySet"`
	Model     string `json:"model"`
	Voice     string `json:"voice"`
}

// SettingsView is the JSON payload returned by GET and PUT /admin/api/settings.
type SettingsView struct {
	ServerName   string          `json:"serverName"`
	ProxyURL     string          `json:"proxyUrl"`
	TikTokRegion string          `json:"tiktokRegion"`
	DanmakuBlock []string        `json:"danmakuBlock"`
	TTS          TTSSettingsView `json:"tts"`
}

// TTSSettingsPatch is the optional TTS patch inside PUT /admin/api/settings.
type TTSSettingsPatch struct {
	Provider *string `json:"provider"`
	APIURL   *string `json:"apiUrl"`
	APIKey   *string `json:"apiKey"`
	Model    *string `json:"model"`
	Voice    *string `json:"voice"`
}

// SettingsPatch is the JSON request body accepted by PUT /admin/api/settings.
type SettingsPatch struct {
	ServerName   *string           `json:"serverName"`
	ProxyURL     *string           `json:"proxyUrl"`
	TikTokRegion *string           `json:"tiktokRegion"`
	DanmakuBlock *[]string         `json:"danmakuBlock"`
	TTS          *TTSSettingsPatch `json:"tts"`
}

type persistedTTS struct {
	Provider string `json:"provider"`
	APIURL   string `json:"apiUrl"`
	APIKey   string `json:"apiKey,omitempty"`
	Model    string `json:"model"`
	Voice    string `json:"voice"`
}

type persistedFQTTSMirror struct {
	Provider      string `json:"provider,omitempty"`
	OpenAIBaseURL string `json:"openAIBaseURL,omitempty"`
	OpenAIModel   string `json:"openAIModel,omitempty"`
	OpenAIVoice   string `json:"openAIVoice,omitempty"`
}

type settingsState struct {
	ServerName   string
	ProxyURL     string
	TikTokRegion string
	DanmakuBlock []string
	TTS          persistedTTS
}

type settingsStore struct {
	path        string
	defaultName string
	mu          sync.RWMutex
	cur         settingsState
	extra       map[string]json.RawMessage
}

func openSettingsStore(path, defaultServerName string) (*settingsStore, error) {
	st := &settingsStore{
		path:        path,
		defaultName: strings.TrimSpace(defaultServerName),
		cur: settingsState{
			ServerName:   strings.TrimSpace(defaultServerName),
			TikTokRegion: defaultTikTokRegion,
			DanmakuBlock: []string{},
			TTS:          persistedTTS{Provider: defaultTTSProvider},
		},
		extra: map[string]json.RawMessage{},
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return st, nil
		}
		return nil, err
	}
	if len(strings.TrimSpace(string(raw))) == 0 {
		return st, nil
	}
	var all map[string]json.RawMessage
	if err := json.Unmarshal(raw, &all); err != nil {
		return st, nil
	}
	var disk struct {
		ServerName   string                `json:"serverName"`
		ProxyURL     string                `json:"proxyUrl"`
		TikTokRegion string                `json:"tiktokRegion"`
		DanmakuBlock []string              `json:"danmakuBlock"`
		TTS          *persistedTTS         `json:"tts"`
		FQTTS        *persistedFQTTSMirror `json:"fqTTS"`
	}
	_ = json.Unmarshal(raw, &disk)

	if v := strings.TrimSpace(disk.ServerName); v != "" {
		st.cur.ServerName = v
	}
	if v := strings.TrimSpace(disk.ProxyURL); v != "" {
		if _, perr := netproxy.Parse(v); perr == nil {
			st.cur.ProxyURL = v
		}
	}
	if v := strings.ToUpper(strings.TrimSpace(disk.TikTokRegion)); v != "" {
		st.cur.TikTokRegion = v
	}
	st.cur.DanmakuBlock = cleanStringList(disk.DanmakuBlock)
	if disk.TTS != nil {
		st.cur.TTS = normalizePersistedTTS(*disk.TTS)
	} else if disk.FQTTS != nil {
		st.cur.TTS = normalizePersistedTTS(persistedTTS{
			Provider: disk.FQTTS.Provider,
			APIURL:   disk.FQTTS.OpenAIBaseURL,
			Model:    disk.FQTTS.OpenAIModel,
			Voice:    disk.FQTTS.OpenAIVoice,
		})
	}
	delete(all, "serverName")
	delete(all, "proxyUrl")
	delete(all, "tiktokRegion")
	delete(all, "danmakuBlock")
	delete(all, "tts")
	delete(all, "fqTTS")
	st.extra = all
	return st, nil
}

func normalizePersistedTTS(in persistedTTS) persistedTTS {
	p := strings.ToLower(strings.TrimSpace(in.Provider))
	if p == "" {
		p = defaultTTSProvider
	}
	return persistedTTS{
		Provider: p,
		APIURL:   strings.TrimSpace(in.APIURL),
		APIKey:   strings.TrimSpace(in.APIKey),
		Model:    strings.TrimSpace(in.Model),
		Voice:    strings.TrimSpace(in.Voice),
	}
}

func cleanStringList(in []string) []string {
	out := make([]string, 0, len(in))
	seen := make(map[string]struct{}, len(in))
	for _, s := range in {
		v := strings.TrimSpace(s)
		if v == "" {
			continue
		}
		if _, dup := seen[v]; dup {
			continue
		}
		seen[v] = struct{}{}
		out = append(out, v)
	}
	return out
}

func (st *settingsStore) View() SettingsView {
	st.mu.RLock()
	defer st.mu.RUnlock()
	return stateToView(st.cur)
}

func (st *settingsStore) ServerName() string {
	st.mu.RLock()
	defer st.mu.RUnlock()
	return st.cur.ServerName
}

func (st *settingsStore) ProxyURL() string {
	st.mu.RLock()
	defer st.mu.RUnlock()
	return st.cur.ProxyURL
}

func stateToView(s settingsState) SettingsView {
	blocks := append([]string{}, s.DanmakuBlock...)
	if blocks == nil {
		blocks = []string{}
	}
	prov := s.TTS.Provider
	if prov == "" {
		prov = defaultTTSProvider
	}
	return SettingsView{
		ServerName:   s.ServerName,
		ProxyURL:     s.ProxyURL,
		TikTokRegion: s.TikTokRegion,
		DanmakuBlock: blocks,
		TTS: TTSSettingsView{
			Provider:  prov,
			APIURL:    s.TTS.APIURL,
			APIKeySet: s.TTS.APIKey != "",
			Model:     s.TTS.Model,
			Voice:     s.TTS.Voice,
		},
	}
}

func (st *settingsStore) Apply(patch SettingsPatch) (SettingsView, string, error) {
	st.mu.Lock()
	defer st.mu.Unlock()

	next := st.cur
	next.DanmakuBlock = append([]string{}, st.cur.DanmakuBlock...)

	if patch.ServerName != nil {
		name := strings.TrimSpace(*patch.ServerName)
		if name == "" {
			name = st.defaultName
		}
		next.ServerName = name
	}
	if patch.ProxyURL != nil {
		rawProxy := strings.TrimSpace(*patch.ProxyURL)
		if _, err := netproxy.Parse(rawProxy); err != nil {
			return SettingsView{}, "", err
		}
		next.ProxyURL = rawProxy
	}
	if patch.TikTokRegion != nil {
		reg := strings.ToUpper(strings.TrimSpace(*patch.TikTokRegion))
		if reg == "" {
			reg = defaultTikTokRegion
		}
		next.TikTokRegion = reg
	}
	if patch.DanmakuBlock != nil {
		next.DanmakuBlock = cleanStringList(*patch.DanmakuBlock)
	}
	if patch.TTS != nil {
		if patch.TTS.Provider != nil {
			p := strings.ToLower(strings.TrimSpace(*patch.TTS.Provider))
			if p == "" {
				p = defaultTTSProvider
			}
			next.TTS.Provider = p
		}
		if patch.TTS.APIURL != nil {
			next.TTS.APIURL = strings.TrimSpace(*patch.TTS.APIURL)
		}
		if patch.TTS.Model != nil {
			next.TTS.Model = strings.TrimSpace(*patch.TTS.Model)
		}
		if patch.TTS.Voice != nil {
			next.TTS.Voice = strings.TrimSpace(*patch.TTS.Voice)
		}
		if patch.TTS.APIKey != nil {
			k := strings.TrimSpace(*patch.TTS.APIKey)
			switch {
			case k == clearSecretSentinel:
				next.TTS.APIKey = ""
			case k != "":
				next.TTS.APIKey = k
			}
		}
	}
	next.TTS = normalizePersistedTTS(next.TTS)

	if err := st.writeLocked(next); err != nil {
		return SettingsView{}, "", err
	}
	st.cur = next
	return stateToView(next), next.ProxyURL, nil
}

func (st *settingsStore) writeLocked(s settingsState) error {
	if st.path == "" {
		return nil
	}
	doc := make(map[string]any, len(st.extra)+6)
	for k, v := range st.extra {
		doc[k] = v
	}
	blocks := s.DanmakuBlock
	if blocks == nil {
		blocks = []string{}
	}
	doc["serverName"] = s.ServerName
	doc["proxyUrl"] = s.ProxyURL
	doc["tiktokRegion"] = s.TikTokRegion
	doc["danmakuBlock"] = blocks
	doc["tts"] = s.TTS
	if s.TTS.APIURL != "" || s.TTS.Model != "" || s.TTS.Voice != "" {
		doc["fqTTS"] = persistedFQTTSMirror{
			Provider:      s.TTS.Provider,
			OpenAIBaseURL: s.TTS.APIURL,
			OpenAIModel:   s.TTS.Model,
			OpenAIVoice:   s.TTS.Voice,
		}
	}
	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	return writeAtomic0600(st.path, raw)
}

func writeAtomic0600(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmp)
		}
	}()
	if err := f.Chmod(0o600); err != nil {
		_ = f.Close()
		return err
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}
