package core

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"sync"
)

// Short-video display scale modes for touch/mobile playback (Settings.ShortVideoScale).
const (
	VideoScaleFitCenter   = "fit_center"
	VideoScaleFitTop      = "fit_top"
	VideoScaleCropZoom    = "crop_zoom"
	VideoScaleStretchFill = "stretch_fill"
)

func validShortVideoScale(v string) bool {
	switch v {
	case VideoScaleFitCenter, VideoScaleFitTop, VideoScaleCropZoom, VideoScaleStretchFill:
		return true
	default:
		return false
	}
}

// Keep in sync with PlaybackController.SPEEDS on Android.
var playbackSpeeds = []float64{0.5, 0.75, 1, 1.25, 1.5, 2}

// Settings are the TV's own (GET/PUT /api/v1/settings).
type Settings struct {
	Theme             string   `json:"theme"` // dark oled
	ProxyURL          string   `json:"proxyUrl"`
	TVBoxUseProxy     bool     `json:"tvboxUseProxy"`
	SkipLive          bool     `json:"skipLive"`
	HideDouyinPicks   bool     `json:"hideDouyinPicks,omitempty"`
	AutoNext          bool     `json:"autoNext"`
	Danmaku           bool     `json:"danmaku"`
	DanmakuDensity    float64  `json:"danmakuDensity"` // 0..1 share of comments shown
	DanmakuSize       float64  `json:"danmakuSize"`    // scale, 1 standard
	DanmakuOpacity    float64  `json:"danmakuOpacity"`
	DanmakuArea       float64  `json:"danmakuArea"` // share of the screen's height from the top
	DanmakuBlock      []string `json:"danmakuBlock"`
	Subtitles         bool     `json:"subtitles"`
	SubtitleBilingual bool     `json:"subtitleBilingual"`
	SubtitleSize      float64  `json:"subtitleSize"`
	OLEDBlack         bool     `json:"oledBlack"`       // pure black instead of the blurred ambience beside 9:16
	ShortVideoScale   string   `json:"shortVideoScale"` // fit_center | fit_top | crop_zoom | stretch_fill
	SkipIntroOutro    bool     `json:"skipIntroOutro"`
	LoudnessNorm      bool     `json:"loudnessNorm"`
	DefaultSpeed      float64  `json:"defaultSpeed"`
	TikTokRegion      string   `json:"tiktokRegion"`
	DefaultMode       Mode     `json:"defaultMode"`
	// PreferredQuality is the definition (a qualityRank name) a Douyin or
	// TikTok video plays in unless picked in the player; empty is 智能.
	// TVBox lines, 人人视频 and live rooms have qualities of their own.
	PreferredQuality string `json:"preferredQuality"`
	// HiddenModes lists platforms the user chose to hide; at least one mode in
	// AllModes always remains visible.
	HiddenModes []Mode `json:"hiddenModes,omitempty"`
	// NewModesDisabled hides newly added modes (not yet in KnownModes) by
	// default when upgrading to a version that adds new platforms.
	NewModesDisabled bool `json:"newModesDisabled,omitempty"`
	// KnownModes tracks which modes this installation has already seen.
	KnownModes []Mode `json:"knownModes,omitempty"`
}

var defaultSettings = Settings{
	Theme: "dark", AutoNext: true, Danmaku: true, DanmakuDensity: 1, DanmakuSize: 1,
	DanmakuOpacity: 0.85, DanmakuArea: 0.35, Subtitles: true, SubtitleBilingual: true,
	SubtitleSize: 1, ShortVideoScale: VideoScaleFitCenter, SkipIntroOutro: true, LoudnessNorm: true,
	DefaultSpeed: 1, DefaultMode: ModeTVBox, TikTokRegion: "US",
}

// settingsStore keeps Settings in a file, written whole on each change.
type settingsStore struct {
	path string
	mu   sync.Mutex
	s    Settings
	all  []Mode
}

func openSettings(path string) *settingsStore {
	st := &settingsStore{path: path, s: defaultSettings, all: append([]Mode(nil), AllModes...)}
	if b, err := os.ReadFile(path); err == nil {
		_ = json.Unmarshal(b, &st.s) // a damaged file leaves the defaults
	}
	if st.s.TikTokRegion == "" { // saved empty before it had a default
		st.s.TikTokRegion = defaultSettings.TikTokRegion
	}
	if !validShortVideoScale(st.s.ShortVideoScale) {
		st.s.ShortVideoScale = defaultSettings.ShortVideoScale
	}
	if !slices.Contains(playbackSpeeds, st.s.DefaultSpeed) {
		st.s.DefaultSpeed = defaultSettings.DefaultSpeed
	}
	reconcileModes(&st.s, st.all)
	return st
}

func (st *settingsStore) updateAllModes(all []Mode) {
	if st == nil || len(all) == 0 {
		return
	}
	st.mu.Lock()
	defer st.mu.Unlock()
	st.all = append([]Mode(nil), all...)
	reconcileModes(&st.s, st.all)
}

// reconcileModes normalizes HiddenModes, reconciles newly introduced modes
// against KnownModes / NewModesDisabled, and guarantees DefaultMode is visible.
func reconcileModes(s *Settings, all []Mode) {
	if len(all) == 0 {
		return
	}
	s.HiddenModes = dedupKnownModes(s.HiddenModes, all)
	if len(s.HiddenModes) >= len(all) {
		// Corrupted or hand-edited file hid everything: keep the first mode visible.
		s.HiddenModes = slices.DeleteFunc(s.HiddenModes, func(m Mode) bool { return m == all[0] })
	}
	known := dedupKnownModes(s.KnownModes, all)
	if len(known) == 0 {
		// Fresh install or upgrade from pre-#414: mark all current modes as seen
		// without hiding any existing platform.
		s.KnownModes = append([]Mode(nil), all...)
	} else {
		for _, m := range all {
			if slices.Contains(known, m) {
				continue
			}
			known = append(known, m)
			if s.NewModesDisabled && !slices.Contains(s.HiddenModes, m) && len(s.HiddenModes)+1 < len(all) {
				s.HiddenModes = append(s.HiddenModes, m)
			}
		}
		s.KnownModes = known
	}
	if s.DefaultMode == "" || !slices.Contains(all, s.DefaultMode) || slices.Contains(s.HiddenModes, s.DefaultMode) {
		s.DefaultMode = firstVisibleMode(all, s.HiddenModes)
	}
}

func dedupKnownModes(list, all []Mode) []Mode {
	if len(list) == 0 {
		return nil
	}
	out := make([]Mode, 0, len(list))
	for _, m := range list {
		if slices.Contains(all, m) && !slices.Contains(out, m) {
			out = append(out, m)
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func firstVisibleMode(all, hidden []Mode) Mode {
	for _, m := range all {
		if !slices.Contains(hidden, m) {
			return m
		}
	}
	return all[0]
}

func cloneSettings(s Settings) Settings {
	s.DanmakuBlock = append([]string(nil), s.DanmakuBlock...)
	s.HiddenModes = append([]Mode(nil), s.HiddenModes...)
	s.KnownModes = append([]Mode(nil), s.KnownModes...)
	return s
}

func (st *settingsStore) Get() Settings {
	st.mu.Lock()
	defer st.mu.Unlock()
	return cloneSettings(st.s)
}

// Patch applies the fields patch names over the current settings, saves,
// and returns the old and new.
func (st *settingsStore) Patch(patch []byte) (old, cur Settings, err error) {
	st.mu.Lock()
	defer st.mu.Unlock()
	all := st.all
	if len(all) == 0 {
		all = AllModes
	}
	old = cloneSettings(st.s)
	next := cloneSettings(st.s)
	if err := json.Unmarshal(patch, &next); err != nil {
		return old, old, errBadRequest("设置格式不对：" + err.Error())
	}
	if next.DefaultMode != "" {
		if _, ok := parseModeIn(string(next.DefaultMode), all); !ok {
			return old, old, errBadRequest("未知模式：" + string(next.DefaultMode))
		}
	}
	if _, ok := qualityRank[next.PreferredQuality]; next.PreferredQuality != "" && !ok {
		return old, old, errBadRequest("未知分辨率：" + next.PreferredQuality)
	}
	if next.DefaultSpeed == 0 {
		next.DefaultSpeed = defaultSettings.DefaultSpeed
	} else if !slices.Contains(playbackSpeeds, next.DefaultSpeed) {
		return old, old, errBadRequest("未知播放倍速")
	}
	if next.ShortVideoScale == "" {
		next.ShortVideoScale = defaultSettings.ShortVideoScale
	} else if !validShortVideoScale(next.ShortVideoScale) {
		return old, old, errBadRequest("未知画面缩放模式：" + next.ShortVideoScale)
	}
	if len(next.HiddenModes) > 0 {
		dedup := make([]Mode, 0, len(next.HiddenModes))
		for _, m := range next.HiddenModes {
			valid, ok := parseModeIn(string(m), all)
			if !ok {
				return old, old, errBadRequest("未知模式：" + string(m))
			}
			if !slices.Contains(dedup, valid) {
				dedup = append(dedup, valid)
			}
		}
		if len(dedup) >= len(all) {
			return old, old, errBadRequest("至少保留一个启用的平台")
		}
		next.HiddenModes = dedup
	} else {
		next.HiddenModes = nil
	}
	known := dedupKnownModes(next.KnownModes, all)
	if len(known) == 0 {
		known = append([]Mode(nil), all...)
	}
	next.KnownModes = known
	if next.DefaultMode == "" || slices.Contains(next.HiddenModes, next.DefaultMode) {
		next.DefaultMode = firstVisibleMode(all, next.HiddenModes)
	}
	if err := st.write(next); err != nil {
		return old, old, err
	}
	st.s = next
	return old, cloneSettings(next), nil
}

func (st *settingsStore) write(s Settings) error {
	if st.path == "" {
		return nil
	}
	b, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(st.path, b)
}

func writeFileAtomic(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return errors.Join(err, os.Remove(tmp))
	}
	return nil
}
