package app

import (
	"bytes"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"runtime/debug"
	"strings"
	"sync"

	"douyin/internal/media"
	"github.com/egoist/mygo"
)

// The app's log keeps what happened for a report to bring: log.Printf's
// lines, each toast, each error a page or player shows, and a crash's
// stack. The Windows build has no console and a toast is gone in seconds,
// so without it a report had only what its writer remembered (#87's crash,
// #52's HEVC failure).
const (
	logRotateAt = 2 << 20   // bytes app.log grows to before it becomes app.1.log
	crashKeep   = 512 << 10 // bytes crash.log keeps before a start moves it to crash.1.log
)

// logDir is where the log files go, beside the settings; "" without a
// config folder.
func logDir() string {
	if f := settingsFile(); f != "" {
		return filepath.Join(filepath.Dir(f), "logs")
	}
	return ""
}

// LogFile is the path to app.log, or "" without a config folder.
func LogFile() string {
	if dir := logDir(); dir != "" {
		return filepath.Join(dir, "app.log")
	}
	return ""
}

// setCrashLog routes Go runtime crash output into dir/crash.log.
func setCrashLog(dir string) {
	if dir == "" {
		return
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return
	}
	crash := filepath.Join(dir, "crash.log")
	if fi, err := os.Stat(crash); err == nil && fi.Size() > crashKeep {
		os.Rename(crash, filepath.Join(dir, "crash.1.log"))
	}
	if f, err := os.OpenFile(crash, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644); err == nil {
		if err := debug.SetCrashOutput(f, debug.CrashOptions{}); err != nil {
			log.Printf("douyin: crash log: %v", err)
		}
		f.Close() // SetCrashOutput holds its own copy
	}
}

// startLog sends the log package's lines to dir/app.log as well as stderr,
// and a crash's stack to dir/crash.log.
func startLog(dir string) {
	if dir == "" {
		return
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		log.Printf("douyin: log folder: %v", err)
		return
	}
	l := &logFile{path: filepath.Join(dir, "app.log")}
	if err := l.open(); err != nil {
		log.Printf("douyin: log: %v", err)
		return
	}
	// The file first: io.MultiWriter stops at the first error, and a
	// Windows GUI's stderr may be no handle at all.
	log.SetOutput(io.MultiWriter(l, os.Stderr))
	log.SetFlags(log.LstdFlags | log.Lmicroseconds)

	setCrashLog(dir)
	log.Printf("douyin: start %s, %s %s/%s", appVersion(), osVersion(), runtime.GOOS, runtime.GOARCH)
}

// logFile is app.log, which becomes app.1.log at logRotateAt bytes, so the
// two hold the latest 4 MB at most. Each line is redacted on its way in.
type logFile struct {
	mu   sync.Mutex
	path string
	f    *os.File
	size int64
}

func (l *logFile) open() error {
	f, err := os.OpenFile(l.path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	fi, err := f.Stat()
	if err != nil {
		f.Close()
		return err
	}
	l.f, l.size = f, fi.Size()
	return nil
}

func (l *logFile) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.f == nil {
		return len(p), nil
	}
	if l.size+int64(len(p)) > logRotateAt {
		l.f.Close()
		os.Rename(l.path, strings.TrimSuffix(l.path, ".log")+".1.log")
		if err := l.open(); err != nil {
			l.f = nil
			return len(p), err
		}
	}
	n, err := l.f.WriteString(redactLog(string(p)))
	l.size += int64(n)
	return len(p), err
}

// urlQuery is a URL's query or fragment, where signatures, tokens and
// device ids ride.
var urlQuery = regexp.MustCompile(`(https?://[^\s"'<>?#]+)[?#][^\s"'<>]*`)

var homeDir = sync.OnceValue(func() string {
	h, _ := os.UserHomeDir()
	return h
})

// redactLog drops what a log line should not carry into a public issue:
// URLs' queries, and the user's name in their home folder's path.
func redactLog(s string) string {
	s = urlQuery.ReplaceAllString(s, "$1?…")
	if h := homeDir(); len(h) > 3 {
		s = strings.ReplaceAll(s, h, "~")
	}
	return s
}

// logShown logs msg once when it starts to show for the player of mode's
// id: a frame that shows the same error again writes nothing, and a frame
// with none ("") clears it, so a retry that fails again is logged again.
func (p *players) logShown(mode, id, msg string) {
	if p.shownErr == msg {
		return
	}
	p.shownErr = msg
	if msg != "" {
		log.Printf("%s: play %s: %s", mode, id, msg)
	}
}

func appVersion() string {
	if v := mygo.App.Version(); v != "" {
		return v
	}
	return "开发版"
}

// Lines of each file 复制诊断信息 brings, few enough that the whole fits
// GitHub's 65536-character issue body.
const (
	diagLogLines   = 150
	diagStackLines = 60
	diagLineChars  = 300
)

// diagnostics is what 复制诊断信息 copies for an issue's 诊断信息: the app,
// the machine, the log's last lines, the last crash's stack and where the
// main thread last stalled.
func (a *app) diagnostics() string {
	var b strings.Builder
	fmt.Fprintf(&b, "版本：%s\n", appVersion())
	fmt.Fprintf(&b, "系统：%s（%s/%s）\n", osVersion(), runtime.GOOS, runtime.GOARCH)
	if g := gpuNames(); len(g) > 0 {
		fmt.Fprintf(&b, "显卡：%s\n", strings.Join(g, "；"))
	}
	fmt.Fprintf(&b, "渲染模式：%s\n", a.renderModeSummary())
	for _, line := range displayDiagnostics() {
		fmt.Fprintln(&b, line)
	}
	fmt.Fprintf(&b, "HEVC 硬解：%s\n", onOff(media.SupportsHEVCHardware(), "支持", "不支持"))
	fmt.Fprintf(&b, "当前模式：%s\n", a.mode)
	if res := processResources(); res != "" {
		fmt.Fprintf(&b, "进程资源：%s\n", res)
	}
	section := func(title, file string, pick func([]byte) []byte) {
		data, err := os.ReadFile(file)
		if err != nil || len(bytes.TrimSpace(data)) == 0 {
			return
		}
		when := ""
		if fi, err := os.Stat(file); err == nil {
			when = "（" + fi.ModTime().Format("2006-01-02 15:04") + "）"
		}
		fmt.Fprintf(&b, "\n--- %s%s\n%s\n", title, when, redactLog(string(pick(data))))
	}
	if dir := logDir(); dir != "" {
		section("最近日志", filepath.Join(dir, "app.log"), func(d []byte) []byte { return lastLines(d, diagLogLines) })
		section("上次闪退", filepath.Join(dir, "crash.log"), lastCrash)
	}
	if f := stallFile(); f != "" {
		section("主线程卡住", f, mainGoroutine)
	}
	return b.String()
}

func goAndPlayerResources() string {
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	active, total := media.LiveCounts()
	return fmt.Sprintf("Go 堆 %.1f MiB，协程 %d，播放器 活跃 %d / 累计 %d",
		float64(ms.HeapAlloc)/(1<<20), runtime.NumGoroutine(), active, total)
}

// stallFile is where watchMainThread writes the stacks of a stall; ""
// without a config folder.
func stallFile() string {
	if f := settingsFile(); f != "" {
		return filepath.Join(filepath.Dir(f), "main-thread-stall.txt")
	}
	return ""
}

// lastLines is d's last n lines, each cut to diagLineChars.
func lastLines(d []byte, n int) []byte {
	lines := strings.Split(strings.TrimRight(string(d), "\n"), "\n")
	if len(lines) > n {
		lines = lines[len(lines)-n:]
	}
	for i, l := range lines {
		if r := []rune(l); len(r) > diagLineChars {
			lines[i] = string(r[:diagLineChars]) + "…"
		}
	}
	return []byte(strings.Join(lines, "\n"))
}

// lastCrash is crash.log's last crash, from its panic or fatal error line,
// cut to diagStackLines.
func lastCrash(d []byte) []byte {
	at := max(bytes.LastIndex(d, []byte("\npanic: ")), bytes.LastIndex(d, []byte("\nfatal error: ")))
	if at >= 0 {
		d = d[at+1:]
	} else if !bytes.HasPrefix(d, []byte("panic: ")) && !bytes.HasPrefix(d, []byte("fatal error: ")) {
		return lastLines(d, diagStackLines)
	}
	return firstLines(d, diagStackLines)
}

// mainGoroutine is a stall's header and goroutine 1's stack, the main
// thread's, which is what stalled.
func mainGoroutine(d []byte) []byte {
	head, _, _ := bytes.Cut(d, []byte("\n"))
	_, g1, ok := bytes.Cut(d, []byte("\ngoroutine 1 ["))
	if !ok {
		return firstLines(d, diagStackLines)
	}
	g1, _, _ = bytes.Cut(g1, []byte("\n\n"))
	return firstLines(append(append(head, "\n\ngoroutine 1 ["...), g1...), diagStackLines)
}

func firstLines(d []byte, n int) []byte {
	lines := strings.SplitN(string(d), "\n", n+1)
	if len(lines) > n {
		lines = lines[:n]
	}
	return []byte(strings.TrimRight(strings.Join(lines, "\n"), "\n"))
}

// copyDiagnostics puts diagnostics on the clipboard, saying so in a toast.
func (a *app) copyDiagnostics() {
	mygo.Clipboard.WriteText(a.diagnostics())
	a.toast = "诊断信息已复制，粘贴到 issue 的「诊断信息」一栏"
}

func (a *app) renderModeSummary() string {
	var parts []string
	if os.Getenv("MYGO_GPU") == "0" {
		parts = append(parts, "软件渲染（MYGO_GPU=0）")
	} else {
		parts = append(parts, "GPU 加速")
	}
	if os.Getenv("MYGO_PARTIAL") == "0" {
		parts = append(parts, "全量重绘（MYGO_PARTIAL=0）")
	}
	if a.softwareRender && os.Getenv("MYGO_GPU") != "0" {
		parts = append(parts, "兼容渲染待重启生效")
	}
	return strings.Join(parts, "，")
}

// applySoftwareRenderEnv activates MyGo's software UI renderer (MYGO_GPU=0) on
// Windows when the user enabled compatibility rendering and did not set
// MYGO_GPU explicitly in the process environment.
func applySoftwareRenderEnv(goos string, enabled bool) bool {
	if goos != "windows" || !enabled {
		return false
	}
	if _, set := os.LookupEnv("MYGO_GPU"); set {
		return false
	}
	_ = os.Setenv("MYGO_GPU", "0")
	return true
}

func formatDXGIColorSpace(cs uint32) string {
	switch cs {
	case 0: // DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709
		return "SDR (sRGB)"
	case 1: // DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709
		return "HDR (scRGB)"
	case 12: // DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020
		return "HDR10 (PQ/BT.2020)"
	default:
		return fmt.Sprintf("ColorSpace(%d)", cs)
	}
}

func formatDXGIDisplay(primary bool, w, h int, bits, colorSpace uint32, maxLuminance float32) string {
	label := "副屏"
	if primary {
		label = "主屏"
	}
	var parts []string
	if w > 0 && h > 0 {
		parts = append(parts, fmt.Sprintf("%dx%d", w, h))
	}
	if bits > 0 {
		parts = append(parts, fmt.Sprintf("%dbit", bits))
		parts = append(parts, formatDXGIColorSpace(colorSpace))
	}
	if (colorSpace == 1 || colorSpace == 12) && maxLuminance > 0 {
		parts = append(parts, fmt.Sprintf("Max %.0f nits", maxLuminance))
	}
	if len(parts) == 0 {
		return label
	}
	return label + " " + strings.Join(parts, " ")
}

// overlayDLLPrefixes identifies well-known DXGI/D3D11 OSD, capture, and
// post-processing hook DLLs by lowercase basename prefix.
var overlayDLLPrefixes = []string{
	"rtsshooks",
	"rivatuner",
	"gamepp",
	"gpphook",
	"gpp_hook",
	"gpp64",
	"gpp32",
	"gpp_osd",
	"gppdx",
	"reshade",
	"specialk",
	"nvcamera",
	"nvspcap",
	"nvpresent",
	"discordhook",
	"gameoverlayrenderer",
	"graphics-hook",
	"owclient",
	"overwolf",
	"nahimicosd",
	"fraps",
	"d3dgear",
	"bandicam",
	"bdcap",
}

func matchOverlayDLL(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	if !strings.HasSuffix(lower, ".dll") {
		return false
	}
	for _, p := range overlayDLLPrefixes {
		if strings.HasPrefix(lower, p) {
			return true
		}
	}
	return false
}
