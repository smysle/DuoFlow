package core

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"testing"
)

func TestOpenSettingsLegacyAndFreshPopulateKnownModesWithoutHiding(t *testing.T) {
	// Fresh install (no file on disk).
	fresh := openSettings(filepath.Join(t.TempDir(), "tv-settings.json")).Get()
	if len(fresh.HiddenModes) != 0 {
		t.Fatalf("fresh HiddenModes = %v, want empty", fresh.HiddenModes)
	}
	if fresh.NewModesDisabled {
		t.Fatal("fresh NewModesDisabled = true, want false")
	}
	if fresh.TVBoxUseProxy {
		t.Fatal("fresh TVBoxUseProxy = true, want false")
	}
	if !slices.Equal(fresh.KnownModes, AllModes) {
		t.Fatalf("fresh KnownModes = %v, want %v", fresh.KnownModes, AllModes)
	}

	// Pre-#414 settings.json without hiddenModes / knownModes / newModesDisabled.
	legacyPath := filepath.Join(t.TempDir(), "tv-settings.json")
	if err := os.WriteFile(legacyPath, []byte(`{"theme":"dark","defaultMode":"bili","tiktokRegion":"JP"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	legacy := openSettings(legacyPath).Get()
	if legacy.DefaultMode != ModeBili || legacy.TikTokRegion != "JP" {
		t.Fatalf("legacy fields lost: %+v", legacy)
	}
	if legacy.TVBoxUseProxy {
		t.Fatal("legacy TVBoxUseProxy = true, want false")
	}
	if len(legacy.HiddenModes) != 0 {
		t.Fatalf("legacy upgrade hid modes unexpectedly: %v", legacy.HiddenModes)
	}
	if !slices.Equal(legacy.KnownModes, AllModes) {
		t.Fatalf("legacy KnownModes = %v, want %v", legacy.KnownModes, AllModes)
	}
}

func TestOpenSettingsNewModesDisabledReconcilesUnseenModes(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "tv-settings.json")

	// Simulate an installation that previously knew 8 modes and enabled NewModesDisabled.
	previousKnown := AllModes[:8]
	unseen := AllModes[8:] // ModeFanqie, ModeXimalaya
	raw, err := json.Marshal(Settings{
		DefaultMode:      ModeBili,
		HiddenModes:      []Mode{ModeTikTok},
		NewModesDisabled: true,
		KnownModes:       previousKnown,
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		t.Fatal(err)
	}

	got := openSettings(path).Get()
	for _, m := range unseen {
		if !slices.Contains(got.HiddenModes, m) {
			t.Errorf("unseen mode %s should be auto-hidden when NewModesDisabled=true, got %v", m, got.HiddenModes)
		}
		if !slices.Contains(got.KnownModes, m) {
			t.Errorf("unseen mode %s should be recorded in KnownModes, got %v", m, got.KnownModes)
		}
	}
	if !slices.Contains(got.HiddenModes, ModeTikTok) {
		t.Errorf("existing hidden mode tiktok lost: %v", got.HiddenModes)
	}
	if got.DefaultMode != ModeBili {
		t.Errorf("DefaultMode = %s, want bili", got.DefaultMode)
	}

	// When NewModesDisabled=false, unseen modes are added to KnownModes but remain enabled.
	rawEnabled, err := json.Marshal(Settings{
		DefaultMode:      ModeBili,
		HiddenModes:      []Mode{ModeTikTok},
		NewModesDisabled: false,
		KnownModes:       previousKnown,
	})
	if err != nil {
		t.Fatal(err)
	}
	pathEnabled := filepath.Join(dir, "tv-settings-enabled.json")
	if err := os.WriteFile(pathEnabled, rawEnabled, 0o600); err != nil {
		t.Fatal(err)
	}
	gotEnabled := openSettings(pathEnabled).Get()
	for _, m := range unseen {
		if slices.Contains(gotEnabled.HiddenModes, m) {
			t.Errorf("unseen mode %s should stay enabled when NewModesDisabled=false, got %v", m, gotEnabled.HiddenModes)
		}
		if !slices.Contains(gotEnabled.KnownModes, m) {
			t.Errorf("unseen mode %s should be recorded in KnownModes, got %v", m, gotEnabled.KnownModes)
		}
	}

	// Never auto-hide the last remaining visible mode even if every previously known mode was hidden.
	allPrevHidden := make([]Mode, len(previousKnown))
	copy(allPrevHidden, previousKnown)
	rawAllPrev, err := json.Marshal(Settings{
		DefaultMode:      ModeTVBox,
		HiddenModes:      allPrevHidden,
		NewModesDisabled: true,
		KnownModes:       previousKnown,
	})
	if err != nil {
		t.Fatal(err)
	}
	pathGuard := filepath.Join(dir, "tv-settings-guard.json")
	if err := os.WriteFile(pathGuard, rawAllPrev, 0o600); err != nil {
		t.Fatal(err)
	}
	gotGuard := openSettings(pathGuard).Get()
	if len(gotGuard.HiddenModes) >= len(AllModes) {
		t.Fatalf("all modes hidden after reconciliation: %v", gotGuard.HiddenModes)
	}
	if slices.Contains(gotGuard.HiddenModes, gotGuard.DefaultMode) {
		t.Fatalf("DefaultMode %s is hidden in %v", gotGuard.DefaultMode, gotGuard.HiddenModes)
	}
}

func TestSettingsPatchHiddenModesValidationAndDefaultFallback(t *testing.T) {
	c := startCore(t, Config{})

	// Deduplicates HiddenModes and falls back DefaultMode when DefaultMode is hidden.
	var s Settings
	st := call(t, c, "PUT", "/api/v1/settings", map[string]any{
		"hiddenModes":      []string{"tvbox", "tiktok", "tvbox"},
		"newModesDisabled": true,
	}, &s)
	if st != 200 {
		t.Fatalf("status = %d, want 200", st)
	}
	wantHidden := []Mode{ModeTVBox, ModeTikTok}
	if !slices.Equal(s.HiddenModes, wantHidden) {
		t.Fatalf("HiddenModes = %v, want %v", s.HiddenModes, wantHidden)
	}
	if !s.NewModesDisabled {
		t.Fatal("NewModesDisabled = false, want true")
	}
	if s.DefaultMode == ModeTVBox || slices.Contains(s.HiddenModes, s.DefaultMode) {
		t.Fatalf("DefaultMode %s should have moved to first visible mode, hidden=%v", s.DefaultMode, s.HiddenModes)
	}
	if s.DefaultMode != ModeBili {
		t.Fatalf("DefaultMode = %s, want bili", s.DefaultMode)
	}

	// Rejects unknown mode in hiddenModes.
	var env struct{ Error Error }
	if st := call(t, c, "PUT", "/api/v1/settings", map[string]any{
		"hiddenModes": []string{"bogus"},
	}, &env); st != 400 || env.Error.Code != "bad_request" {
		t.Fatalf("unknown hidden mode: status=%d err=%+v", st, env.Error)
	}

	// Rejects hiding all 10 modes.
	allIDs := make([]string, len(AllModes))
	for i, m := range AllModes {
		allIDs[i] = string(m)
	}
	if st := call(t, c, "PUT", "/api/v1/settings", map[string]any{
		"hiddenModes": allIDs,
	}, &env); st != 400 || env.Error.Code != "bad_request" {
		t.Fatalf("hiding all modes: status=%d err=%+v", st, env.Error)
	}

	// Stored settings remain untouched after rejected patches.
	var afterReject Settings
	call(t, c, "GET", "/api/v1/settings", nil, &afterReject)
	if !slices.Equal(afterReject.HiddenModes, wantHidden) {
		t.Fatalf("HiddenModes mutated after rejected patch: %v", afterReject.HiddenModes)
	}

	// Clearing hiddenModes re-enables all platforms.
	var cleared Settings
	if st := call(t, c, "PUT", "/api/v1/settings", map[string]any{
		"hiddenModes": []string{},
	}, &cleared); st != 200 || len(cleared.HiddenModes) != 0 {
		t.Fatalf("clearing hiddenModes: status=%d hidden=%v", st, cleared.HiddenModes)
	}
	var fetched Settings
	call(t, c, "GET", "/api/v1/settings", nil, &fetched)
	if len(fetched.HiddenModes) != 0 {
		t.Fatalf("GET after clearing hiddenModes: %v", fetched.HiddenModes)
	}
}
