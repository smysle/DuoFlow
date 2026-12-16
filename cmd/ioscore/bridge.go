package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strings"
	"sync"

	"douyin/internal/core"
)

var (
	mu      sync.Mutex
	running *core.Core
)

func main() {}

func infoJSON(info core.Info) string {
	b, _ := json.Marshal(info)
	return string(b)
}

func startCore(dataDir, cacheDir, configJSON string) (out string) {
	defer func() {
		if r := recover(); r != nil {
			out = infoJSON(core.Info{Error: fmt.Sprint("core panic: ", r)})
		}
	}()
	mu.Lock()
	defer mu.Unlock()
	if running != nil {
		// If the process was suspended, ensure listeners are re-bound before
		// returning endpoint metadata instead of handing back dead URLs.
		info, err := running.Resume()
		if err != nil {
			return infoJSON(core.Info{Error: err.Error()})
		}
		return infoJSON(info)
	}
	var cfg core.Config
	if strings.TrimSpace(configJSON) != "" {
		if err := json.Unmarshal([]byte(configJSON), &cfg); err != nil {
			return infoJSON(core.Info{Error: "configJson: " + err.Error()})
		}
	}
	if dataDir != "" {
		_ = os.MkdirAll(dataDir, 0o700)
		if f, err := os.OpenFile(filepath.Join(dataDir, "crash.log"), os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600); err == nil {
			_ = debug.SetCrashOutput(f, debug.CrashOptions{})
			_ = f.Close()
			debug.SetTraceback("all")
		}
	}
	if runtime.GOOS == "ios" {
		// Keep Go's heap conservative under iOS Jetsam limits alongside AVPlayer
		// hardware decoders, WKWebView, and cover artwork caches.
		debug.SetGCPercent(25)
		debug.SetMemoryLimit(96 << 20)
	}
	c, err := core.Start(dataDir, cacheDir, cfg)
	if err != nil {
		return infoJSON(core.Info{Error: err.Error()})
	}
	running = c
	return infoJSON(c.Info())
}

func stopCore() {
	mu.Lock()
	defer mu.Unlock()
	c := running
	running = nil
	if c != nil {
		c.Stop()
	}
}

func trimMemory(level int) {
	trimKeeping(level, "")
}

func trimKeeping(level int, playingID string) {
	mu.Lock()
	c := running
	mu.Unlock()
	if c != nil {
		c.TrimKeeping(level, playingID)
	} else {
		debug.FreeOSMemory()
	}
}

func suspendCore() {
	mu.Lock()
	defer mu.Unlock()
	if running != nil {
		running.Suspend()
	}
}

func resumeCore() (out string) {
	defer func() {
		if r := recover(); r != nil {
			out = infoJSON(core.Info{Error: fmt.Sprint("core resume panic: ", r)})
		}
	}()
	mu.Lock()
	defer mu.Unlock()
	if running == nil {
		return infoJSON(core.Info{Error: "core not started"})
	}
	info, err := running.Resume()
	if err != nil {
		return infoJSON(core.Info{Error: err.Error()})
	}
	return infoJSON(info)
}
