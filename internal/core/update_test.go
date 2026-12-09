package core

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"douyin/internal/netproxy"
)

// The names v0.2.91 published, as SHA256SUMS lists them.
var releasedAPKs = []string{
	"mydouyin-tv-0.2.91-arm64-v8a.apk", "mydouyin-tv-0.2.91-armeabi-v7a.apk", "mydouyin-tv-0.2.91-universal.apk",
	"mydouyin-tv-api22-0.2.91-arm64-v8a.apk", "mydouyin-tv-api22-0.2.91-armeabi-v7a.apk", "mydouyin-tv-api22-0.2.91-universal.apk",
}

func sumsOf(names ...string) map[string]string {
	m := map[string]string{"mydouyin-0.2.91-linux-amd64.tar.gz": strings.Repeat("0", 64)}
	for _, n := range names {
		m[n] = strings.Repeat("a", 64)
	}
	return m
}

func TestVersionsCompareByNumber(t *testing.T) {
	for _, tc := range []struct {
		a, b string
		want int
	}{
		{"0.2.91", "0.2.91-tv", 0},
		{"v0.2.91", "0.2.91-tv-api22", 0},
		{"0.2.100", "0.2.99", 1},
		{"0.2.9", "0.2.10", -1},
		{"1.0.0", "0.9.99", 1},
	} {
		if got := compareVersions(tc.a, tc.b); got != tc.want {
			t.Errorf("compareVersions(%q, %q) = %d, want %d", tc.a, tc.b, got, tc.want)
		}
	}
	if _, ok := parseVersion("1.0.61"); !ok {
		t.Error("1.0.61 did not parse")
	}
	for _, bad := range []string{"", "0.2", "0.2.x", "latest"} {
		if _, ok := parseVersion(bad); ok {
			t.Errorf("parseVersion(%q) parsed", bad)
		}
	}
}

func TestLatestTVVersionReadsTheVariantsAPKNames(t *testing.T) {
	sums := sumsOf(append(releasedAPKs, "mydouyin-tv-0.2.100-universal.apk", "mydouyin-tv-api22-0.2.95-universal.apk")...)
	if got := latestTVVersion(sums, false); got != "0.2.100" {
		t.Errorf("standard latest = %s", got)
	}
	if got := latestTVVersion(sums, true); got != "0.2.95" {
		t.Errorf("api22 latest = %s", got)
	}
	if got := latestTVVersion(sumsOf(), false); got != "" {
		t.Errorf("no APK: %s", got)
	}
}

func TestPickTVAssetFollowsTheDevicesABIsAndTheInstalledVariant(t *testing.T) {
	all := sumsOf(releasedAPKs...)
	for _, tc := range []struct {
		name   string
		sums   map[string]string
		legacy bool
		abis   []string
		want   string
	}{
		{"64-bit box, API 34", all, false, []string{"arm64-v8a", "armeabi-v7a", "armeabi"}, "mydouyin-tv-0.2.91-arm64-v8a.apk"},
		{"64-bit chip on a 32-bit system, API 28", all, false, []string{"armeabi-v7a", "armeabi"}, "mydouyin-tv-0.2.91-armeabi-v7a.apk"},
		{"Android 5.1 box, API 22", all, true, []string{"armeabi-v7a", "armeabi"}, "mydouyin-tv-api22-0.2.91-armeabi-v7a.apk"},
		{"api22 package on a newer system keeps its variant", all, true, []string{"arm64-v8a", "armeabi-v7a"}, "mydouyin-tv-api22-0.2.91-arm64-v8a.apk"},
		{"x86 box", all, false, []string{"x86_64", "x86"}, "mydouyin-tv-0.2.91-universal.apk"},
		{"no ABIs reported", all, false, nil, "mydouyin-tv-0.2.91-universal.apk"},
		{"missing split falls to the next ABI", sumsOf("mydouyin-tv-0.2.91-armeabi-v7a.apk"), false, []string{"arm64-v8a", "armeabi-v7a"}, "mydouyin-tv-0.2.91-armeabi-v7a.apk"},
		{"nothing this box runs", sumsOf("mydouyin-tv-0.2.91-arm64-v8a.apk"), false, []string{"armeabi-v7a"}, ""},
	} {
		if got := pickTVAsset(tc.sums, "0.2.91", tc.legacy, tc.abis); got != tc.want {
			t.Errorf("%s: got %q, want %q", tc.name, got, tc.want)
		}
	}
}

// fakeRelease serves SHA256SUMS, the notes manifest and the APKs; a name in
// corrupt is served with other bytes than its sum, one in stall never ends.
func fakeRelease(t *testing.T, version string, corrupt, stall string) {
	t.Helper()
	apk := map[string][]byte{}
	var sums strings.Builder
	for _, name := range releasedAPKs {
		name = strings.Replace(name, "0.2.91", version, 1)
		apk[name] = []byte(strings.Repeat(name, 2000))
		h := sha256.Sum256(apk[name])
		fmt.Fprintf(&sums, "%s  %s\n", hex.EncodeToString(h[:]), name)
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		name := strings.TrimPrefix(r.URL.Path, "/")
		switch {
		case name == "SHA256SUMS":
			fmt.Fprint(w, sums.String())
		case name == "update-linux-amd64.json":
			fmt.Fprintf(w, `{"version":%q,"notes":"- 电视版可以在设置里更新\n"}`, version)
		case name == stall:
			w.Header().Set("Content-Length", "1000000")
			w.Write(apk[name][:100])
			w.(http.Flusher).Flush()
			<-r.Context().Done()
		case apk[name] != nil && name == corrupt:
			w.Write([]byte("not the apk"))
		case apk[name] != nil:
			w.Write(apk[name])
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)
	old := releaseBase
	releaseBase = srv.URL + "/"
	t.Cleanup(func() { releaseBase = old })
}

func waitDownload(t *testing.T, c *Core, want string) TVDownload {
	t.Helper()
	var d TVDownload
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(20 * time.Millisecond) {
		call(t, c, "GET", "/api/v1/update/download", nil, &d)
		if d.State == want {
			return d
		}
	}
	t.Fatalf("download state = %+v, want %s", d, want)
	return d
}

func TestUpdateCheckDownloadsTheBoxsAPKAndChecksIt(t *testing.T) {
	fakeRelease(t, "0.2.92", "", "")
	c := startCore(t, Config{AppVersion: "0.2.91-tv"})
	var u TVUpdate
	if st := call(t, c, "GET", "/api/v1/update?abis=armeabi-v7a,armeabi", nil, &u); st != 200 {
		t.Fatalf("check = %d", st)
	}
	if !u.Newer || u.Current != "0.2.91" || u.Latest != "0.2.92" || u.Asset != "mydouyin-tv-0.2.92-armeabi-v7a.apk" || !strings.Contains(u.Notes, "设置里更新") {
		t.Fatalf("update = %+v", u)
	}
	// An APK of an earlier update is cleared.
	stale := c.updateDir() + "/0/old.apk"
	os.MkdirAll(c.updateDir()+"/0", 0o755)
	os.WriteFile(stale, []byte("x"), 0o644)

	call(t, c, "POST", "/api/v1/update/download", map[string]string{"asset": u.Asset}, nil)
	d := waitDownload(t, c, dlReady)
	data, err := os.ReadFile(d.Path)
	if err != nil || !strings.HasPrefix(string(data), u.Asset) || d.Done != int64(len(data)) || d.Total != d.Done {
		t.Fatalf("ready = %+v, %d bytes, %v", d, len(data), err)
	}
	if _, err := os.Stat(stale); !os.IsNotExist(err) {
		t.Errorf("stale APK kept: %v", err)
	}
	if _, err := os.Stat(d.Path + ".part"); !os.IsNotExist(err) {
		t.Errorf(".part left behind: %v", err)
	}
	if st := call(t, c, "POST", "/api/v1/update/download", map[string]string{"asset": "mydouyin-tv-9.9.9-universal.apk"}, nil); st != 400 {
		t.Errorf("unchecked asset = %d", st)
	}
}

func TestUpdateRejectsACorruptAPKAndCancelLeavesNothing(t *testing.T) {
	fakeRelease(t, "0.2.92", "mydouyin-tv-api22-0.2.92-universal.apk", "mydouyin-tv-api22-0.2.92-arm64-v8a.apk")
	c := startCore(t, Config{AppVersion: "0.2.91-tv-api22"})
	var u TVUpdate
	call(t, c, "GET", "/api/v1/update?abis=x86", nil, &u)
	if u.Asset != "mydouyin-tv-api22-0.2.92-universal.apk" {
		t.Fatalf("api22 x86 asset = %q", u.Asset)
	}
	call(t, c, "POST", "/api/v1/update/download", map[string]string{"asset": u.Asset}, nil)
	if d := waitDownload(t, c, dlFailed); !strings.Contains(d.Error, "SHA-256") || d.Path != "" {
		t.Fatalf("corrupt = %+v", d)
	}

	call(t, c, "GET", "/api/v1/update?abis=arm64-v8a", nil, &u)
	call(t, c, "POST", "/api/v1/update/download", map[string]string{"asset": u.Asset}, nil)
	for d := waitDownload(t, c, dlDownloading); d.Done == 0; time.Sleep(20 * time.Millisecond) {
		call(t, c, "GET", "/api/v1/update/download", nil, &d)
	}
	var d TVDownload
	call(t, c, "DELETE", "/api/v1/update/download", nil, &d)
	time.Sleep(100 * time.Millisecond)
	call(t, c, "GET", "/api/v1/update/download", nil, &d)
	if d.State != "" {
		t.Fatalf("after cancel = %+v", d)
	}
	if left, _ := filepath.Glob(c.updateDir() + "/*/*"); len(left) != 0 {
		t.Errorf("cancel left %v", left)
	}
}

func TestUpdateSaysWhenTheBoxIsCurrent(t *testing.T) {
	fakeRelease(t, "0.2.91", "", "")
	c := startCore(t, Config{AppVersion: "0.2.91-tv-api22"})
	var u TVUpdate
	call(t, c, "GET", "/api/v1/update?abis=armeabi-v7a", nil, &u)
	if u.Newer || u.Latest != "0.2.91" || u.Asset != "" {
		t.Fatalf("current box = %+v", u)
	}
}

func TestUpdateCheckFallsBackToGitHubWhenPrimaryR2Stalls(t *testing.T) {
	var sums strings.Builder
	for _, name := range releasedAPKs {
		name = strings.Replace(name, "0.2.91", "0.3.1", 1)
		fmt.Fprintf(&sums, "%s  %s\n", strings.Repeat("a", 64), name)
	}
	oldClient := updateClient
	updateClient = &http.Client{
		Transport: netproxy.WithReleaseMirror(roundTripFunc(func(req *http.Request) (*http.Response, error) {
			if req.URL.Host == "dl.imclawd.tech" {
				<-req.Context().Done()
				return nil, req.Context().Err()
			}
			switch strings.TrimPrefix(req.URL.Path, "/margbug01/MyDouyin/releases/latest/download/") {
			case "SHA256SUMS":
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(sums.String())), Request: req}, nil
			case "update-linux-amd64.json":
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"version":"0.3.1","notes":"- 修复更新\n"}`)), Request: req}, nil
			default:
				return &http.Response{StatusCode: 404, Body: io.NopCloser(strings.NewReader("")), Request: req}, nil
			}
		})),
	}
	t.Cleanup(func() { updateClient = oldClient })

	c := startCore(t, Config{AppVersion: "0.3.0-tv"})
	ctx, cancel := context.WithTimeout(context.Background(), 7*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, c.Info().APIBaseURL+"/api/v1/update?abis=armeabi-v7a,armeabi", nil)
	req.Header.Set("Authorization", "Bearer "+c.Info().Token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("checkUpdate request failed: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		b, _ := io.ReadAll(resp.Body)
		t.Fatalf("checkUpdate with stalled R2 primary = %d: %s", resp.StatusCode, b)
	}
	var u TVUpdate
	if err := json.NewDecoder(resp.Body).Decode(&u); err != nil || !u.Newer || u.Latest != "0.3.1" || u.Asset != "mydouyin-tv-0.3.1-armeabi-v7a.apk" {
		t.Fatalf("decoded update = %+v, err=%v", u, err)
	}
}
