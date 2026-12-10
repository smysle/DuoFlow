package app

import (
	"log"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
)

const (
	portableFlagFileName = "portable.flag"
	portableDataDirName  = "data"
	devProfileDirName    = "Douyin-dev"
)

type portablePaths struct {
	active     bool
	anchorDir  string
	flagPath   string
	dataDir    string
	configRoot string
	cacheRoot  string
	webviewDir string
}

type devProfilePaths struct {
	active     bool
	configRoot string
	cacheRoot  string
	userData   string
	logsDir    string
	webviewDir string
}

var (
	portableState          atomic.Pointer[portablePaths]
	devProfileState        atomic.Pointer[devProfilePaths]
	portableExecutablePath = os.Executable
	portableSetMygoPath    = func(name mygo.PathName, path string) {
		mygo.App.SetPath(name, path)
	}
	devBuildIsDev   = mygo.IsDev
	devBuildVersion = func() string {
		return mygo.App.Version()
	}
)

// portableAnchorDir resolves the directory next to the executable (or next to
// the .app bundle on macOS) where portable.flag and data/ live (#479).
func portableAnchorDir(exePath string) string {
	if exePath == "" {
		return ""
	}
	if resolved, err := filepath.EvalSymlinks(exePath); err == nil && resolved != "" {
		exePath = resolved
	}
	dir := filepath.Clean(filepath.Dir(exePath))
	// On macOS, an app bundle runs from <parent>/MyDouyin.app/Contents/MacOS/MyDouyin.
	// Place portable.flag & data beside MyDouyin.app rather than inside the signed bundle.
	norm := strings.ReplaceAll(dir, `\`, "/")
	if strings.HasSuffix(norm, ".app/Contents/MacOS") {
		appBundle := filepath.Dir(filepath.Dir(dir))
		return filepath.Clean(filepath.Dir(appBundle))
	}
	return dir
}

// isReadOnlyInstallDir reports whether dir is a system-managed read-only
// installation directory where portable data must not be created (#479).
func isReadOnlyInstallDir(dir string) bool {
	if strings.TrimSpace(dir) == "" {
		return true
	}
	norm := strings.ToLower(strings.TrimRight(strings.ReplaceAll(filepath.Clean(dir), `\`, "/"), "/"))
	if norm == "" || norm == "/" {
		return true
	}
	prefixes := []string{
		"/applications",
		"/system",
		"/usr",
		"/library",
		"c:/program files",
		"c:/program files (x86)",
		"c:/windows",
	}
	for _, envKey := range []string{"ProgramFiles", "ProgramFiles(x86)", "SystemRoot"} {
		if v := strings.TrimSpace(os.Getenv(envKey)); v != "" {
			p := strings.ToLower(strings.TrimRight(strings.ReplaceAll(filepath.Clean(v), `\`, "/"), "/"))
			if p != "" {
				prefixes = append(prefixes, p)
			}
		}
	}
	for _, p := range prefixes {
		if norm == p || strings.HasPrefix(norm, p+"/") {
			return true
		}
	}
	return false
}

func portableDirWritable(dir string) bool {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return false
	}
	f, err := os.CreateTemp(dir, ".mydouyin-portable-*")
	if err != nil {
		return false
	}
	name := f.Name()
	_ = f.Close()
	_ = os.Remove(name)
	return true
}

// initPortablePaths runs at the very start of app.Run() before any config,
// cache, logger, or WebView initialization (#479). When portable.flag exists
// beside the executable in a writable non-system directory, all app config,
// cache, mygo paths, and Windows WebView2 data are redirected into <dir>/data.
func initPortablePaths() portablePaths {
	exe, err := portableExecutablePath()
	if err != nil || strings.TrimSpace(exe) == "" {
		st := portablePaths{}
		portableState.Store(&st)
		return st
	}
	anchor := portableAnchorDir(exe)
	st := portablePaths{
		anchorDir: anchor,
		flagPath:  filepath.Join(anchor, portableFlagFileName),
		dataDir:   filepath.Join(anchor, portableDataDirName),
	}
	if isReadOnlyInstallDir(anchor) || !onDiskFile(st.flagPath) {
		portableState.Store(&st)
		return st
	}
	if !portableDirWritable(st.dataDir) {
		log.Printf("portable: %s is not writable; falling back to default paths", st.dataDir)
		portableState.Store(&st)
		return st
	}

	st.active = true
	st.configRoot = filepath.Join(st.dataDir, "config")
	st.cacheRoot = filepath.Join(st.dataDir, "cache")
	userData := filepath.Join(st.dataDir, "userdata")
	logsDir := filepath.Join(st.dataDir, "logs")
	st.webviewDir = filepath.Join(st.dataDir, "WebView2")

	applyRedirectedPaths(st.configRoot, st.cacheRoot, userData, logsDir, st.webviewDir)

	portableState.Store(&st)
	return st
}

func applyRedirectedPaths(configRoot, cacheRoot, userData, logsDir, webviewDir string) {
	for _, d := range []string{
		filepath.Join(configRoot, "Douyin"),
		filepath.Join(cacheRoot, "Douyin"),
		userData,
		logsDir,
	} {
		_ = os.MkdirAll(d, 0o755)
	}

	portableSetMygoPath(mygo.PathUserData, userData)
	portableSetMygoPath(mygo.PathCache, cacheRoot)
	portableSetMygoPath(mygo.PathLogs, logsDir)

	switch runtime.GOOS {
	case "windows":
		_ = os.Setenv("AppData", configRoot)
		_ = os.Setenv("LocalAppData", cacheRoot)
	case "linux":
		_ = os.Setenv("XDG_CONFIG_HOME", configRoot)
		_ = os.Setenv("XDG_CACHE_HOME", cacheRoot)
	}
	if webviewDir != "" && strings.TrimSpace(os.Getenv("WEBVIEW2_USER_DATA_FOLDER")) == "" {
		_ = os.Setenv("WEBVIEW2_USER_DATA_FOLDER", webviewDir)
	}
}

// isDevBuild reports whether the current binary is a debug/development build
// rather than a packaged production release (#504).
func isDevBuild() bool {
	if strings.TrimSpace(os.Getenv("MYGO_DEV")) != "" {
		return true
	}
	v := strings.TrimSpace(devBuildVersion())
	if v == "" || strings.Contains(strings.ToLower(v), "-dev") {
		return true
	}
	return devBuildIsDev()
}

// initDevProfilePaths isolates debug/development builds into their own profile
// directory (Douyin-dev) so running a debug build never modifies or resets the
// installed release build's configuration (#504).
func initDevProfilePaths() devProfilePaths {
	if cur := devProfileState.Load(); cur != nil && cur.active {
		return *cur
	}
	baseConfig, err := os.UserConfigDir()
	if err != nil || strings.TrimSpace(baseConfig) == "" {
		st := devProfilePaths{}
		devProfileState.Store(&st)
		return st
	}
	configRoot := filepath.Clean(baseConfig)
	if filepath.Base(configRoot) != devProfileDirName {
		configRoot = filepath.Join(configRoot, devProfileDirName)
	}
	var cacheRoot string
	if baseCache, err := os.UserCacheDir(); err == nil && strings.TrimSpace(baseCache) != "" {
		cacheRoot = filepath.Clean(baseCache)
		if filepath.Base(cacheRoot) != devProfileDirName {
			cacheRoot = filepath.Join(cacheRoot, devProfileDirName)
		}
	} else {
		cacheRoot = filepath.Join(configRoot, "cache")
	}
	st := devProfilePaths{
		active:     true,
		configRoot: configRoot,
		cacheRoot:  cacheRoot,
		userData:   filepath.Join(configRoot, "userdata"),
		logsDir:    filepath.Join(configRoot, "logs"),
		webviewDir: filepath.Join(cacheRoot, "WebView2"),
	}
	applyRedirectedPaths(st.configRoot, st.cacheRoot, st.userData, st.logsDir, st.webviewDir)
	devProfileState.Store(&st)
	return st
}

// initRuntimePaths resolves portable mode first and falls back to dev profile
// isolation for debug/dev builds (#479, #504).
func initRuntimePaths() {
	if st := initPortablePaths(); st.active {
		devProfileState.Store(nil)
		return
	}
	if isDevBuild() {
		initDevProfilePaths()
		return
	}
	devProfileState.Store(nil)
}

func currentPortablePaths() portablePaths {
	if p := portableState.Load(); p != nil {
		return *p
	}
	exe, err := portableExecutablePath()
	if err != nil || strings.TrimSpace(exe) == "" {
		return portablePaths{}
	}
	anchor := portableAnchorDir(exe)
	return portablePaths{
		anchorDir: anchor,
		flagPath:  filepath.Join(anchor, portableFlagFileName),
		dataDir:   filepath.Join(anchor, portableDataDirName),
	}
}

func portableConfigRoot() string {
	if p := portableState.Load(); p != nil && p.active {
		return p.configRoot
	}
	return ""
}

func portableCacheRoot() string {
	if p := portableState.Load(); p != nil && p.active {
		return p.cacheRoot
	}
	return ""
}

func devProfileConfigRoot() string {
	if p := devProfileState.Load(); p != nil && p.active {
		return p.configRoot
	}
	return ""
}

func devProfileCacheRoot() string {
	if p := devProfileState.Load(); p != nil && p.active {
		return p.cacheRoot
	}
	return ""
}

func activeConfigRoot() string {
	if dir := portableConfigRoot(); dir != "" {
		return dir
	}
	return devProfileConfigRoot()
}

func activeCacheRoot() string {
	if dir := portableCacheRoot(); dir != "" {
		return dir
	}
	return devProfileCacheRoot()
}

func appUserConfigDir() (string, error) {
	if dir := activeConfigRoot(); dir != "" {
		return dir, nil
	}
	return os.UserConfigDir()
}

func appUserCacheDir() (string, error) {
	if dir := activeCacheRoot(); dir != "" {
		return dir, nil
	}
	return os.UserCacheDir()
}

func setPortableModeFlag(enable bool) (string, error) {
	st := currentPortablePaths()
	if st.anchorDir == "" || isReadOnlyInstallDir(st.anchorDir) || !portableDirWritable(st.anchorDir) {
		return "程序位于只读目录，请先将 MyDouyin 移至可写文件夹后再开启便携模式", os.ErrPermission
	}
	if enable {
		if err := os.MkdirAll(st.dataDir, 0o755); err != nil {
			return "无法创建便携数据目录：" + err.Error(), err
		}
		if err := os.WriteFile(st.flagPath, []byte("portable=1\n"), 0o644); err != nil {
			return "无法写入便携模式标记：" + err.Error(), err
		}
		return "已开启便携数据模式，重启 MyDouyin 后生效", nil
	}
	if err := os.Remove(st.flagPath); err != nil && !os.IsNotExist(err) {
		return "无法关闭便携模式：" + err.Error(), err
	}
	return "已关闭便携数据模式，重启 MyDouyin 后恢复默认数据目录", nil
}

// portableModeRow renders the 便携数据模式 row in 设置 (#479).
func (a *app) portableModeRow(c *ui.Context, row func(string, string, func())) {
	st := currentPortablePaths()
	enabled := st.flagPath != "" && onDiskFile(st.flagPath)
	sub := "开启后在程序目录创建 data 文件夹存放配置与缓存，重启生效"
	if st.active {
		sub = "当前数据目录：" + st.dataDir + "（重启生效）"
	} else if enabled && st.dataDir != "" {
		sub = "已开启，重启后将使用：" + st.dataDir
	}
	row("便携数据模式", sub, func() {
		on := enabled
		if ui.Switch(c.Key("portableMode"), &on).Label(tl("便携数据模式开关")).Changed() {
			msg, _ := setPortableModeFlag(on)
			if msg != "" {
				a.toast = msg
			}
		}
	})
}
