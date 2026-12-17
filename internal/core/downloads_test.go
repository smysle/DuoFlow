package core

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"douyin/internal/bili"
)

// streamBili is B站 whose every video plays streamURL.
type streamBili struct {
	fakeBili
	streamURL string
}

func (f *streamBili) PlayURL(_ context.Context, _ string, cid int64, _ int) (bili.Playback, error) {
	return bili.Playback{CID: cid, Quality: 80, URL: f.streamURL, Duration: 10 * time.Second}, nil
}

// startStreamCore starts a core whose B站 plays streamURL; stop stops it
// before the test ends.
func startStreamCore(t *testing.T, dataDir, streamURL string) (c *Core, stop func()) {
	t.Helper()
	swap(t, &newBiliService, func(bili.Config) tvBiliService { return &streamBili{streamURL: streamURL} })
	c, err := Start(dataDir, t.TempDir(), Config{})
	if err != nil {
		t.Fatal(err)
	}
	stop = sync.OnceFunc(c.Stop)
	t.Cleanup(stop)
	return c, stop
}

func listDownloads(t *testing.T, c *Core) []DownloadItem {
	t.Helper()
	var l DownloadList
	if code := call(t, c, "GET", "/api/v1/downloads", nil, &l); code != http.StatusOK {
		t.Fatalf("list HTTP %d", code)
	}
	return l.Items
}

// waitOffline waits for job to reach a status other than queued or
// downloading.
func waitOffline(t *testing.T, c *Core, job string) DownloadItem {
	t.Helper()
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		for _, it := range listDownloads(t, c) {
			if it.JobID == job && it.Status != DownloadQueued && it.Status != DownloadDownloading {
				return it
			}
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("download %s did not finish", job)
	return DownloadItem{}
}

func addDownload(t *testing.T, c *Core) DownloadItem {
	t.Helper()
	var it DownloadItem
	req := DownloadRequest{Source: ModeBili, ID: fakeBV, Title: "首页视频", EpisodeIndex: 1}
	if code := call(t, c, "POST", "/api/v1/downloads", req, &it); code != http.StatusOK || it.JobID == "" {
		t.Fatalf("add HTTP %d %+v", code, it)
	}
	return it
}

func TestDownloadProgressiveFileAndDelete(t *testing.T) {
	cdn := fakeCDN(t)
	c, _ := startStreamCore(t, t.TempDir(), cdn.URL+"/ok/movie.mp4")

	it := waitOffline(t, c, addDownload(t, c).JobID)
	if it.Status != DownloadCompleted || it.StreamType != "progressive" || it.MediaType != "video" || it.Progress != 1 || !strings.HasSuffix(it.FilePath, ".mp4") {
		t.Fatalf("item = %+v", it)
	}
	if body := httpGet(t, it.FileURL); body != "FAKE-VIDEO:/ok/movie.mp4" {
		t.Fatalf("saved %q", body)
	}
	if again := addDownload(t, c); again.JobID != it.JobID {
		t.Fatalf("same item queued twice: %s and %s", it.JobID, again.JobID)
	}
	if code := call(t, c, "DELETE", "/api/v1/downloads/"+it.JobID, nil, nil); code != http.StatusOK {
		t.Fatalf("delete HTTP %d", code)
	}
	if _, err := os.Stat(it.FilePath); !os.IsNotExist(err) {
		t.Fatalf("file left after delete: %v", err)
	}
	if items := listDownloads(t, c); len(items) != 0 {
		t.Fatalf("list after delete = %+v", items)
	}
}

// hlsCDN serves the playlists of tests below and their segments, each
// segment's bytes its own name.
func hlsCDN(t *testing.T) *httptest.Server {
	t.Helper()
	pls := map[string]string{
		"/fmp4/index.m3u8": "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:4\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:4,\nseg1.m4s\n#EXTINF:4,\nseg2.m4s\n#EXT-X-ENDLIST\n",
		"/ts/master.m3u8": "#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"main\",DEFAULT=YES,URI=\"audio/index.m3u8\"\n" +
			"#EXT-X-STREAM-INF:BANDWIDTH=500000,AUDIO=\"aud\"\nlow/index.m3u8\n" +
			"#EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO=\"aud\"\nhigh/index.m3u8\n",
		"/ts/high/index.m3u8":  "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nv1.ts\n#EXTINF:4,\nv2.ts\n#EXT-X-ENDLIST\n",
		"/ts/low/index.m3u8":   "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nlow.ts\n#EXT-X-ENDLIST\n",
		"/ts/audio/index.m3u8": "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\na1.aac\n#EXT-X-ENDLIST\n",
		"/live/index.m3u8":     "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nl1.ts\n",
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if pl, ok := pls[r.URL.Path]; ok {
			w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
			fmt.Fprint(w, pl)
			return
		}
		fmt.Fprint(w, strings.ToUpper(path.Base(r.URL.Path)))
	}))
	t.Cleanup(srv.Close)
	return srv
}

func TestDownloadFMP4PlaylistBecomesOneFile(t *testing.T) {
	cdn := hlsCDN(t)
	c, _ := startStreamCore(t, t.TempDir(), cdn.URL+"/fmp4/index.m3u8")
	it := waitOffline(t, c, addDownload(t, c).JobID)
	if it.Status != DownloadCompleted || it.StreamType != "progressive" || !strings.Contains(it.FileURL, "/file?token=") {
		t.Fatalf("item = %+v", it)
	}
	if body := httpGet(t, it.FileURL); body != "INIT.MP4SEG1.M4SSEG2.M4S" {
		t.Fatalf("saved %q, want init then segments", body)
	}
}

func TestDownloadHLSByteRange(t *testing.T) {
	const playlist = `#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:4
#EXT-X-MAP:URI="init.mp4"
#EXTINF:4,
#EXT-X-BYTERANGE:4@0
shared.m4s
#EXTINF:4,
#EXT-X-BYTERANGE:4
shared.m4s
#EXT-X-ENDLIST
`
	for _, tc := range []struct {
		name                        string
		status                      int
		contentRange, body, wantErr string
	}{
		{"共享资源连续两段", 206, "bytes 4-7/8", "BBBB", ""},
		{"资源总长未知", 206, "bytes 4-7/*", "BBBB", ""},
		{"忽略范围", 200, "", "AAAABBBB", "HTTP 200"},
		{"缺少范围", 206, "", "BBBB", "Content-Range"},
		{"重复首段", 206, "bytes 0-3/8", "AAAA", "Content-Range"},
		{"终点错误", 206, "bytes 4-6/8", "BBBB", "Content-Range"},
		{"总长不足", 206, "bytes 4-7/7", "BBBB", "Content-Range"},
		{"响应过短", 206, "bytes 4-7/8", "BBB", "长度"},
		{"响应过长", 206, "bytes 4-7/8", "BBBBB", "长度"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cdn := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.Path {
				case "/index.m3u8":
					w.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
					fmt.Fprint(w, playlist)
				case "/init.mp4":
					if rg := r.Header.Get("Range"); rg != "" {
						t.Errorf("完整初始化文件不应指定 Range，收到 %q", rg)
					}
					fmt.Fprint(w, "INIT")
				case "/shared.m4s":
					if tc.status == http.StatusOK {
						fmt.Fprint(w, tc.body)
						return
					}
					switch r.Header.Get("Range") {
					case "bytes=0-3":
						w.Header().Set("Content-Range", "bytes 0-3/8")
						w.WriteHeader(http.StatusPartialContent)
						fmt.Fprint(w, "AAAA")
					case "bytes=4-7":
						if tc.contentRange != "" {
							w.Header().Set("Content-Range", tc.contentRange)
						}
						w.WriteHeader(tc.status)
						w.(http.Flusher).Flush() // 不发送 Content-Length，必须核对实际字节数。
						fmt.Fprint(w, tc.body)
					default:
						t.Errorf("请求范围错误：%q", r.Header.Get("Range"))
						w.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
					}
				default:
					http.NotFound(w, r)
				}
			}))
			t.Cleanup(cdn.Close)
			c, _ := startStreamCore(t, t.TempDir(), cdn.URL+"/index.m3u8")
			it := waitOffline(t, c, addDownload(t, c).JobID)
			if tc.wantErr != "" {
				if it.Status != DownloadFailed || !strings.Contains(it.Error, tc.wantErr) || it.FileURL != "" || it.FilePath != "" {
					t.Fatalf("应下载失败且不发布文件，实际为 %+v", it)
				}
				return
			}
			if it.Status != DownloadCompleted || it.BytesDone != 12 {
				t.Fatalf("下载结果异常：%+v", it)
			}
			if got := httpGet(t, it.FileURL); got != "INITAAAABBBB" {
				t.Fatalf("合并内容错误：%q", got)
			}
		})
	}
}

func TestDownloadInvalidHLSByteRange(t *testing.T) {
	base, _ := url.Parse("https://example.com/index.m3u8")
	for _, br := range []string{"0", "bad", "4@-1", "4@bad", "4@9223372036854775806"} {
		text := "#EXTM3U\n#EXT-X-BYTERANGE:" + br + "\nshared.ts\n#EXT-X-ENDLIST\n"
		if _, err := parseMediaPlaylist(base, text, "s"); err == nil {
			t.Errorf("应拒绝无效范围 %q", br)
		}
	}
}

func TestDownloadMasterPlaylistMirrorsBestVariantAndAudio(t *testing.T) {
	cdn := hlsCDN(t)
	c, _ := startStreamCore(t, t.TempDir(), cdn.URL+"/ts/master.m3u8")
	it := waitOffline(t, c, addDownload(t, c).JobID)
	if it.Status != DownloadCompleted || it.StreamType != "hls" || filepath.Base(it.FilePath) != "master.m3u8" || !strings.Contains(it.FileURL, "/hls/master.m3u8?token=") {
		t.Fatalf("item = %+v", it)
	}
	master := httpGet(t, it.FileURL)
	tok := "?token=" + url.QueryEscape(c.Info().Token)
	if !strings.Contains(master, "video.m3u8"+tok) || !strings.Contains(master, `URI="audio.m3u8`+tok+`"`) || strings.Contains(master, "low") {
		t.Fatalf("master = %q", master)
	}
	base, _ := url.Parse(it.FileURL)
	get := func(rel string) string {
		u, _ := base.Parse(rel)
		return httpGet(t, u.String())
	}
	video := get("video.m3u8" + tok)
	if !strings.Contains(video, "v_00001.ts"+tok) || !strings.Contains(video, "v_00002.ts"+tok) {
		t.Fatalf("video playlist = %q", video)
	}
	if seg := get("v_00002.ts" + tok); seg != "V2.TS" {
		t.Fatalf("segment = %q", seg)
	}
	if seg := get("a_00001.aac" + tok); seg != "A1.AAC" {
		t.Fatalf("audio segment = %q", seg)
	}
	resp, err := http.Get(strings.Replace(it.FileURL, "master.m3u8", "..%2F..%2Findex.json", 1))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode == http.StatusOK {
		t.Fatalf("path traversal answered HTTP %d", resp.StatusCode)
	}
}

func TestDownloadLivePlaylistFails(t *testing.T) {
	cdn := hlsCDN(t)
	c, _ := startStreamCore(t, t.TempDir(), cdn.URL+"/live/index.m3u8")
	it := waitOffline(t, c, addDownload(t, c).JobID)
	if it.Status != DownloadFailed || it.Error != "直播不支持离线下载" {
		t.Fatalf("item = %+v", it)
	}
}

func TestDownloadCanceledAfterRename(t *testing.T) {
	for _, action := range []string{"取消", "删除"} {
		t.Run(action, func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			j := &dlJob{Item: DownloadItem{JobID: "dl-final", Status: DownloadDownloading}, cancel: cancel, done: make(chan struct{})}
			d := &downloads{c: &Core{env: &env{events: &events{}}}, dir: t.TempDir(), jobs: []*dlJob{j}}
			res := dlResult{file: j.Item.JobID + ".mp4", streamType: "progressive"}
			file := filepath.Join(d.dir, res.file)
			if err := os.WriteFile(file, []byte("视频"), 0o600); err != nil {
				t.Fatal(err)
			}
			// 模拟文件已改名，但工作协程还没来得及登记完成。
			go func() {
				<-ctx.Done()
				d.finish(j, res, nil)
				close(j.done)
			}()
			if action == "删除" {
				if err := d.remove(j.Item.JobID); err != nil {
					t.Fatal(err)
				}
			} else {
				if _, err := d.cancel(j.Item.JobID); err != nil {
					t.Fatal(err)
				}
				<-j.done
				if j.Item.Status != DownloadCanceled || j.File != "" {
					t.Fatalf("取消后状态为 %s，文件为 %q", j.Item.Status, j.File)
				}
			}
			if _, err := os.Stat(file); !os.IsNotExist(err) {
				t.Fatalf("任务结束后成品文件未回收，检查结果为 %v", err)
			}
		})
	}
}

// A download running when the core stops is offered for a retry at the
// next start, whose token the finished one's URL carries.
func TestDownloadCancelRetryAndRestart(t *testing.T) {
	release := make(chan struct{})
	slow := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", "8")
		fmt.Fprint(w, "SLOW")
		w.(http.Flusher).Flush()
		select {
		case <-release:
			fmt.Fprint(w, "DONE")
		case <-r.Context().Done():
		}
	}))
	t.Cleanup(slow.Close)
	data := t.TempDir()
	c, stop := startStreamCore(t, data, slow.URL+"/movie.mp4")

	job := addDownload(t, c).JobID
	waitStatus := func(c *Core, want string) {
		t.Helper()
		for range 500 {
			for _, it := range listDownloads(t, c) {
				if it.JobID == job && it.Status == want {
					return
				}
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatalf("download never %s", want)
	}
	waitStatus(c, DownloadDownloading)
	var it DownloadItem
	if call(t, c, "POST", "/api/v1/downloads/"+job+"/cancel", nil, &it); it.Status != DownloadCanceled {
		t.Fatalf("cancel = %+v", it)
	}
	if call(t, c, "POST", "/api/v1/downloads/"+job+"/retry", nil, &it); it.Status != DownloadQueued {
		t.Fatalf("retry = %+v", it)
	}
	waitStatus(c, DownloadDownloading)
	stop()

	c2, _ := startStreamCore(t, data, slow.URL+"/movie.mp4")
	items := listDownloads(t, c2)
	if len(items) != 1 || items[0].Status != DownloadFailed || items[0].Error != downloadInterrupted {
		t.Fatalf("after restart = %+v", items)
	}
	close(release)
	call(t, c2, "POST", "/api/v1/downloads/"+job+"/retry", nil, &it)
	it = waitOffline(t, c2, job)
	if it.Status != DownloadCompleted || !strings.Contains(it.FileURL, url.QueryEscape(c2.Info().Token)) {
		t.Fatalf("retried = %+v", it)
	}
	if body := httpGet(t, it.FileURL); body != "SLOWDONE" {
		t.Fatalf("saved %q", body)
	}
}
