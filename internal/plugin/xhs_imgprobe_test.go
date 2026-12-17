package plugin

import (
	"context"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestXHSImageProbe(t *testing.T) {
	if os.Getenv("XHS_LIVE_TEST") != "1" {
		t.Skip("set XHS_LIVE_TEST=1")
	}
	pluginsDir := filepath.Join(t.TempDir(), "plugins")
	profileDir := filepath.Join(t.TempDir(), "profile")
	reg, err := NewRegistry(RegistryOptions{PluginsDir: pluginsDir, ProfileDir: profileDir})
	if err != nil {
		t.Fatal(err)
	}
	defer reg.Close()
	b, ok := BuiltinBundle("xhs")
	if !ok {
		t.Fatal("未找到内置小红书插件")
	}
	if _, err := reg.Install(b); err != nil {
		t.Fatal(err)
	}
	inst, err := reg.Open("xhs")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Second)
	defer cancel()

	feed, err := inst.HomeFeed(ctx, "")
	if err != nil {
		t.Fatal(err)
	}
	checked, failed := 0, 0
	seen := 0
	client := &http.Client{Timeout: 12 * time.Second}
probe:
	for _, s := range feed.Sections {
		for i := range s.Cards {
			if s.Cards[i].ContentKind != ContentKindGallery {
				continue
			}
			seen++
			if seen > 3 {
				break probe
			}
			d, err := inst.Detail(ctx, s.Cards[i].ID)
			if err != nil {
				t.Logf("detail err: %v", err)
				continue
			}
			t.Logf("图集 %.30s 共 %d 张", s.Cards[i].ID, len(d.Images))
			for j, img := range d.Images {
				if checked >= 12 {
					break probe
				}
				checked++
				req, err := http.NewRequestWithContext(ctx, http.MethodGet, img.URL, nil)
				if err != nil {
					t.Fatal(err)
				}
				req.Header.Set("User-Agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Safari/537.36")
				req.Header.Set("Referer", "https://www.xiaohongshu.com/")
				resp, err := client.Do(req)
				if err != nil {
					t.Logf("img fetch err: %v url=%q", err, img.URL)
					failed++
					continue
				}
				body, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
				ct := resp.Header.Get("Content-Type")
				ok := resp.StatusCode == 200 && len(body) > 100
				if !ok {
					failed++
				}
				t.Logf("  [%d] http=%d ct=%q jpeg=%v url=%.90q", j, resp.StatusCode, ct, len(body) > 4 && body[0] == 0xff && body[1] == 0xd8, img.URL)
				resp.Body.Close()
			}
		}
	}
	t.Logf("已检查 %d 张，失败 %d 张", checked, failed)
	if checked == 0 {
		t.Fatal("no images checked")
	}
	if failed > 0 {
		t.Fatalf("%d/%d images failed to load", failed, checked)
	}
}
