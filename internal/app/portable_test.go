package app

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/egoist/mygo"
)

func TestPortablePathsBootstrapAndRedirects(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("WEBVIEW2_USER_DATA_FOLDER", "")

	exeDir := t.TempDir()
	if resolved, err := filepath.EvalSymlinks(exeDir); err == nil {
		exeDir = resolved
	}
	fakeExe := filepath.Join(exeDir, "MyDouyin")
	if err := os.WriteFile(fakeExe, []byte("bin"), 0o755); err != nil {
		t.Fatal(err)
	}
	flagPath := filepath.Join(exeDir, portableFlagFileName)
	if err := os.WriteFile(flagPath, []byte("portable=1\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	origExe := portableExecutablePath
	origSetPath := portableSetMygoPath
	origState := portableState.Load()
	t.Cleanup(func() {
		portableExecutablePath = origExe
		portableSetMygoPath = origSetPath
		portableState.Store(origState)
	})

	portableExecutablePath = func() (string, error) { return fakeExe, nil }
	setPaths := map[mygo.PathName]string{}
	portableSetMygoPath = func(name mygo.PathName, path string) {
		setPaths[name] = path
	}

	st := initPortablePaths()
	if !st.active {
		t.Fatalf("expected portable mode active, got %+v", st)
	}
	wantData := filepath.Join(exeDir, portableDataDirName)
	if st.dataDir != wantData {
		t.Fatalf("dataDir = %q, want %q", st.dataDir, wantData)
	}
	if got := settingsFile(); got != filepath.Join(wantData, "config", "Douyin", "settings.json") {
		t.Fatalf("settingsFile() = %q", got)
	}
	if got, err := appUserCacheDir(); err != nil || got != filepath.Join(wantData, "cache") {
		t.Fatalf("appUserCacheDir() = %q, %v", got, err)
	}
	if setPaths[mygo.PathUserData] != filepath.Join(wantData, "userdata") {
		t.Fatalf("PathUserData = %q", setPaths[mygo.PathUserData])
	}
	if setPaths[mygo.PathCache] != filepath.Join(wantData, "cache") {
		t.Fatalf("PathCache = %q", setPaths[mygo.PathCache])
	}
	if setPaths[mygo.PathLogs] != filepath.Join(wantData, "logs") {
		t.Fatalf("PathLogs = %q", setPaths[mygo.PathLogs])
	}
	if got := os.Getenv("WEBVIEW2_USER_DATA_FOLDER"); got != filepath.Join(wantData, "WebView2") {
		t.Fatalf("WEBVIEW2_USER_DATA_FOLDER = %q", got)
	}
}

func TestPortableMacAppBundleAnchorAndReadOnlyGuard(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	parent := t.TempDir()
	if resolved, err := filepath.EvalSymlinks(parent); err == nil {
		parent = resolved
	}
	bundleExe := filepath.Join(parent, "MyDouyin.app", "Contents", "MacOS", "MyDouyin")
	if err := os.MkdirAll(filepath.Dir(bundleExe), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(bundleExe, []byte("bin"), 0o755); err != nil {
		t.Fatal(err)
	}
	if got := portableAnchorDir(bundleExe); got != parent {
		t.Fatalf("portableAnchorDir(macOS bundle) = %q, want %q", got, parent)
	}

	for _, ro := range []string{
		"/Applications",
		"/Applications/MyDouyin",
		"/usr/local/bin",
		`C:\Program Files\MyDouyin`,
		`C:\Program Files (x86)\MyDouyin`,
	} {
		if !isReadOnlyInstallDir(ro) {
			t.Fatalf("expected %q to be treated as read-only install dir", ro)
		}
	}

	origExe := portableExecutablePath
	origState := portableState.Load()
	t.Cleanup(func() {
		portableExecutablePath = origExe
		portableState.Store(origState)
	})
	portableExecutablePath = func() (string, error) {
		return "/Applications/MyDouyin.app/Contents/MacOS/MyDouyin", nil
	}
	if st := initPortablePaths(); st.active {
		t.Fatalf("portable mode must not activate under /Applications: %+v", st)
	}
	if msg, err := setPortableModeFlag(true); err == nil || !strings.Contains(msg, "只读目录") {
		t.Fatalf("expected read-only refusal, got msg=%q err=%v", msg, err)
	}
}

func TestPortableModeFlagToggle(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	exeDir := t.TempDir()
	if resolved, err := filepath.EvalSymlinks(exeDir); err == nil {
		exeDir = resolved
	}
	fakeExe := filepath.Join(exeDir, "MyDouyin")
	if err := os.WriteFile(fakeExe, []byte("bin"), 0o755); err != nil {
		t.Fatal(err)
	}

	origExe := portableExecutablePath
	origState := portableState.Load()
	t.Cleanup(func() {
		portableExecutablePath = origExe
		portableState.Store(origState)
	})
	portableExecutablePath = func() (string, error) { return fakeExe, nil }
	portableState.Store(nil)

	msg, err := setPortableModeFlag(true)
	if err != nil {
		t.Fatalf("enable portable mode: %v (%s)", err, msg)
	}
	if !onDiskFile(filepath.Join(exeDir, portableFlagFileName)) {
		t.Fatal("expected portable.flag created")
	}
	msg, err = setPortableModeFlag(false)
	if err != nil {
		t.Fatalf("disable portable mode: %v (%s)", err, msg)
	}
	if onDiskFile(filepath.Join(exeDir, portableFlagFileName)) {
		t.Fatal("expected portable.flag removed")
	}
}

func TestDevProfileIsolationDoesNotModifyReleaseConfig(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("AppData", filepath.Join(home, "AppData"))
	t.Setenv("LocalAppData", filepath.Join(home, "LocalAppData"))
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(home, "config"))
	t.Setenv("XDG_CACHE_HOME", filepath.Join(home, "cache"))
	t.Setenv("WEBVIEW2_USER_DATA_FOLDER", "")
	t.Setenv("MYGO_DEV", "")

	baseConfig, err := os.UserConfigDir()
	if err != nil {
		t.Fatal(err)
	}
	baseCache, err := os.UserCacheDir()
	if err != nil {
		t.Fatal(err)
	}
	releaseSettingsPath := filepath.Join(baseConfig, "Douyin", "settings.json")
	if err := os.MkdirAll(filepath.Dir(releaseSettingsPath), 0o755); err != nil {
		t.Fatal(err)
	}
	releaseOrig := `{"autoNext": true, "volume": 0.42}`
	if err := os.WriteFile(releaseSettingsPath, []byte(releaseOrig), 0o644); err != nil {
		t.Fatal(err)
	}

	exeDir := t.TempDir()
	fakeExe := filepath.Join(exeDir, "MyDouyin")
	if err := os.WriteFile(fakeExe, []byte("bin"), 0o755); err != nil {
		t.Fatal(err)
	}

	origExe := portableExecutablePath
	origSetPath := portableSetMygoPath
	origPortable := portableState.Load()
	origDev := devProfileState.Load()
	origIsDev := devBuildIsDev
	origVer := devBuildVersion
	t.Cleanup(func() {
		portableExecutablePath = origExe
		portableSetMygoPath = origSetPath
		portableState.Store(origPortable)
		devProfileState.Store(origDev)
		devBuildIsDev = origIsDev
		devBuildVersion = origVer
	})

	portableExecutablePath = func() (string, error) { return fakeExe, nil }
	setPaths := map[mygo.PathName]string{}
	portableSetMygoPath = func(name mygo.PathName, path string) {
		setPaths[name] = path
	}
	devBuildIsDev = func() bool { return true }
	devBuildVersion = func() string { return "" }
	portableState.Store(nil)
	devProfileState.Store(nil)

	initRuntimePaths()

	wantCfgRoot := filepath.Join(baseConfig, devProfileDirName)
	wantCacheRoot := filepath.Join(baseCache, devProfileDirName)
	wantSettings := filepath.Join(wantCfgRoot, "Douyin", "settings.json")
	if got := settingsFile(); got != wantSettings {
		t.Fatalf("settingsFile() = %q, want %q", got, wantSettings)
	}
	if got, err := appUserCacheDir(); err != nil || got != wantCacheRoot {
		t.Fatalf("appUserCacheDir() = %q, %v; want %q", got, err, wantCacheRoot)
	}
	if setPaths[mygo.PathUserData] != filepath.Join(wantCfgRoot, "userdata") {
		t.Fatalf("PathUserData = %q", setPaths[mygo.PathUserData])
	}
	if setPaths[mygo.PathCache] != wantCacheRoot {
		t.Fatalf("PathCache = %q", setPaths[mygo.PathCache])
	}
	if setPaths[mygo.PathLogs] != filepath.Join(wantCfgRoot, "logs") {
		t.Fatalf("PathLogs = %q", setPaths[mygo.PathLogs])
	}
	if got := os.Getenv("WEBVIEW2_USER_DATA_FOLDER"); got != filepath.Join(wantCacheRoot, "WebView2") {
		t.Fatalf("WEBVIEW2_USER_DATA_FOLDER = %q", got)
	}

	// Idempotent re-init does not nest Douyin-dev/Douyin-dev.
	st2 := initDevProfilePaths()
	if st2.configRoot != wantCfgRoot || st2.cacheRoot != wantCacheRoot {
		t.Fatalf("re-init nested dev profile: %+v", st2)
	}

	// Running and saving settings in the debug build leaves the release settings untouched.
	a := withRoots(&app{pages: []*page{stub("推荐", 1)}})
	a.loadSettings(settingsFile())
	a.autoNext = false
	a.setVolume(0.85, false)
	if err := a.flushSettings(); err != nil {
		t.Fatalf("flushSettings: %v", err)
	}
	gotRelease, err := os.ReadFile(releaseSettingsPath)
	if err != nil {
		t.Fatalf("read release settings: %v", err)
	}
	if string(gotRelease) != releaseOrig {
		t.Fatalf("release settings modified by debug build:\ngot:  %s\nwant: %s", gotRelease, releaseOrig)
	}
	if !onDiskFile(wantSettings) {
		t.Fatalf("expected dev settings file created at %s", wantSettings)
	}
}

func TestDevProfileDetectionAndPortablePrecedence(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("AppData", filepath.Join(home, "AppData"))
	t.Setenv("LocalAppData", filepath.Join(home, "LocalAppData"))
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(home, "config"))
	t.Setenv("XDG_CACHE_HOME", filepath.Join(home, "cache"))
	t.Setenv("WEBVIEW2_USER_DATA_FOLDER", "")
	t.Setenv("MYGO_DEV", "")

	baseConfig, err := os.UserConfigDir()
	if err != nil {
		t.Fatal(err)
	}

	exeDir := t.TempDir()
	if resolved, err := filepath.EvalSymlinks(exeDir); err == nil {
		exeDir = resolved
	}
	fakeExe := filepath.Join(exeDir, "MyDouyin")
	if err := os.WriteFile(fakeExe, []byte("bin"), 0o755); err != nil {
		t.Fatal(err)
	}

	origExe := portableExecutablePath
	origSetPath := portableSetMygoPath
	origPortable := portableState.Load()
	origDev := devProfileState.Load()
	origIsDev := devBuildIsDev
	origVer := devBuildVersion
	t.Cleanup(func() {
		portableExecutablePath = origExe
		portableSetMygoPath = origSetPath
		portableState.Store(origPortable)
		devProfileState.Store(origDev)
		devBuildIsDev = origIsDev
		devBuildVersion = origVer
	})

	portableExecutablePath = func() (string, error) { return fakeExe, nil }
	portableSetMygoPath = func(mygo.PathName, string) {}

	// Packaged production release uses normal Douyin config directory.
	devBuildIsDev = func() bool { return false }
	devBuildVersion = func() string { return "0.3.4" }
	portableState.Store(nil)
	devProfileState.Store(nil)
	if isDevBuild() {
		t.Fatal("packaged release 0.3.4 should not be detected as dev build")
	}
	initRuntimePaths()
	if got, want := settingsFile(), filepath.Join(baseConfig, "Douyin", "settings.json"); got != want {
		t.Fatalf("release settingsFile() = %q, want %q", got, want)
	}

	// -dev prerelease tag triggers dev build detection.
	devBuildVersion = func() string { return "0.3.5-dev" }
	if !isDevBuild() {
		t.Fatal("0.3.5-dev version should be detected as dev build")
	}

	// MYGO_DEV env triggers dev build detection.
	devBuildVersion = func() string { return "0.3.4" }
	t.Setenv("MYGO_DEV", "1")
	if !isDevBuild() {
		t.Fatal("MYGO_DEV=1 should be detected as dev build")
	}
	t.Setenv("MYGO_DEV", "")

	// mygo dev (IsDev() == true even with package version) triggers dev build detection.
	devBuildIsDev = func() bool { return true }
	if !isDevBuild() {
		t.Fatal("mygo.IsDev() == true should be detected as dev build")
	}

	// Portable mode takes precedence over dev profile isolation when portable.flag is present.
	if err := os.WriteFile(filepath.Join(exeDir, portableFlagFileName), []byte("portable=1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	portableState.Store(nil)
	devProfileState.Store(nil)
	initRuntimePaths()
	wantPortableSettings := filepath.Join(exeDir, portableDataDirName, "config", "Douyin", "settings.json")
	if got := settingsFile(); got != wantPortableSettings {
		t.Fatalf("portable precedence settingsFile() = %q, want %q", got, wantPortableSettings)
	}
}
