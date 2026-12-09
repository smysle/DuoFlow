package main

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"runtime/debug"
	"testing"

	"douyin/internal/core"
)

func TestIOSCoreBridgeLifecycle(t *testing.T) {
	t.Cleanup(func() {
		stopCore()
		_ = debug.SetCrashOutput(nil, debug.CrashOptions{})
	})

	root := t.TempDir()
	dataDir := filepath.Join(root, "data")
	cacheDir := filepath.Join(root, "cache")

	// Invalid configJSON must fail before touching crash.log.
	badRaw := startCore(dataDir, cacheDir, "{bad-json")
	var badInfo core.Info
	if err := json.Unmarshal([]byte(badRaw), &badInfo); err != nil {
		t.Fatalf("unmarshal bad config result: %v", err)
	}
	if badInfo.Error == "" {
		t.Fatalf("expected error on invalid configJSON, got %+v", badInfo)
	}
	if _, err := os.Stat(filepath.Join(dataDir, "crash.log")); !os.IsNotExist(err) {
		t.Fatalf("crash.log should not be created on invalid configJSON (stat err=%v)", err)
	}

	cfgJSON := `{"deviceId":"ios-test-1","deviceName":"iPhone Duo Test","appVersion":"0.3.2-ios","enableRemoteWeb":false,"supportsAV1":true}`
	raw := startCore(dataDir, cacheDir, cfgJSON)
	var info core.Info
	if err := json.Unmarshal([]byte(raw), &info); err != nil {
		t.Fatalf("unmarshal startCore result: %v (%s)", err, raw)
	}
	if info.Error != "" {
		t.Fatalf("startCore error: %s", info.Error)
	}
	if info.APIBaseURL == "" || info.MediaBaseURL == "" || info.Token == "" {
		t.Fatalf("incomplete startCore info: %+v", info)
	}

	// Idempotent second start returns same endpoint.
	raw2 := startCore(dataDir, cacheDir, cfgJSON)
	var info2 core.Info
	if err := json.Unmarshal([]byte(raw2), &info2); err != nil {
		t.Fatalf("unmarshal second startCore result: %v", err)
	}
	if info2.APIBaseURL != info.APIBaseURL || info2.Token != info.Token {
		t.Fatalf("expected idempotent info, got %+v vs %+v", info2, info)
	}

	checkHealth := func(base, token string) {
		t.Helper()
		req, err := http.NewRequest(http.MethodGet, base+"/api/v1/health", nil)
		if err != nil {
			t.Fatalf("new request: %v", err)
		}
		req.Header.Set("Authorization", "Bearer "+token)
		resp, err := (&http.Client{}).Do(req)
		if err != nil {
			t.Fatalf("health request failed: %v", err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("health status = %d, want 200", resp.StatusCode)
		}
	}

	checkHealth(info.APIBaseURL, info.Token)

	// Calling startCore while suspended resumes listeners cleanly.
	suspendCore()
	restartedRaw := startCore(dataDir, cacheDir, cfgJSON)
	var restarted core.Info
	if err := json.Unmarshal([]byte(restartedRaw), &restarted); err != nil {
		t.Fatalf("unmarshal startCore-after-suspend: %v", err)
	}
	if restarted.Error != "" {
		t.Fatalf("startCore-after-suspend error: %s", restarted.Error)
	}
	checkHealth(restarted.APIBaseURL, restarted.Token)

	// Suspend -> Resume should rebind cleanly and serve /health again.
	suspendCore()
	resumedRaw := resumeCore()
	var resumed core.Info
	if err := json.Unmarshal([]byte(resumedRaw), &resumed); err != nil {
		t.Fatalf("unmarshal resumeCore result: %v (%s)", err, resumedRaw)
	}
	if resumed.Error != "" {
		t.Fatalf("resumeCore error: %s", resumed.Error)
	}
	checkHealth(resumed.APIBaseURL, resumed.Token)

	// Suspend -> Stop -> Start must resume loopback proxy and succeed cleanly.
	suspendCore()
	stopCore()
	afterSuspendStopRaw := startCore(dataDir, cacheDir, cfgJSON)
	var afterSuspendStop core.Info
	if err := json.Unmarshal([]byte(afterSuspendStopRaw), &afterSuspendStop); err != nil {
		t.Fatalf("unmarshal startCore-after-suspend-stop: %v (%s)", err, afterSuspendStopRaw)
	}
	if afterSuspendStop.Error != "" {
		t.Fatalf("startCore after suspend->stop error: %s", afterSuspendStop.Error)
	}
	checkHealth(afterSuspendStop.APIBaseURL, afterSuspendStop.Token)

	// Trim and stop cleanly.
	trimMemory(1)
	stopCore()

	// Resume after stop returns explicit error.
	afterStopRaw := resumeCore()
	var afterStop core.Info
	if err := json.Unmarshal([]byte(afterStopRaw), &afterStop); err != nil {
		t.Fatalf("unmarshal resumeCore-after-stop: %v", err)
	}
	if afterStop.Error == "" {
		t.Fatalf("expected error from resumeCore after stopCore, got %+v", afterStop)
	}

	// Verify infoJSON preserves sessionsInvalidated and portsChanged wire fields.
	encoded := infoJSON(core.Info{
		APIBaseURL:          "http://127.0.0.1:43210",
		MediaBaseURL:        "http://127.0.0.1:43211",
		Token:               "tok",
		PortsChanged:        true,
		SessionsInvalidated: true,
	})
	var wire map[string]any
	if err := json.Unmarshal([]byte(encoded), &wire); err != nil {
		t.Fatalf("unmarshal infoJSON: %v", err)
	}
	if wire["portsChanged"] != true || wire["sessionsInvalidated"] != true {
		t.Fatalf("infoJSON missing lifecycle flags: %s", encoded)
	}
}
