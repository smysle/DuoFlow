package app

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestParseAndFilterChangelogFormats(t *testing.T) {
	t.Setenv("HOME", t.TempDir())

	sample := `# 更新说明

## [0.3.2] - 2026-12-10

- 播放器「隐身模式」与画面缩放：
  - **隐身模式自动暂停**：隐身模式隐藏窗口期间自动暂停播放
  - **画面比例缩放**：支持 7 档比例缩放
- 纯 Go 下载增强：
  - **封面与弹幕字幕**：保存 poster.jpg 与 .xml 弹幕

## 0.3.1

### 新增
- **单进程独立副窗口**：分屏栏新增「弹出独立窗口」按钮
- **无损倍速调节**：支持按模式记住播放倍速

## v0.2.97 (2026-10-01)

- 自定义下载位置与播放器「隐身模式」
`

	rels := parseChangelog(sample)
	if len(rels) != 3 {
		t.Fatalf("parsed %d releases, want 3: %+v", len(rels), rels)
	}
	if rels[0].Version != "0.3.2" || rels[0].Date != "2026-12-10" || len(rels[0].Items) != 2 {
		t.Fatalf("release 0 = %+v", rels[0])
	}
	if len(rels[0].Items[0].Details) != 2 {
		t.Fatalf("release 0 item 0 details = %+v", rels[0].Items[0].Details)
	}
	if rels[1].Version != "0.3.1" || rels[1].Date != "" || !strings.HasPrefix(rels[1].Items[0].Summary, "新增：") {
		t.Fatalf("release 1 = %+v", rels[1])
	}
	if rels[2].Version != "0.2.97" || rels[2].Date != "2026-10-01" {
		t.Fatalf("release 2 = %+v", rels[2])
	}

	// Keyword filter narrows across versions and trims non-matching sub-items.
	stealthRels, stealthHits := filterChangelog(rels, "", "隐身")
	if len(stealthRels) != 2 || stealthRels[0].Version != "0.3.2" || stealthRels[1].Version != "0.2.97" || stealthHits < 2 {
		t.Fatalf("filter 隐身 = %+v (hits=%d)", stealthRels, stealthHits)
	}

	splitRels, splitHits := filterChangelog(rels, "", "分屏")
	if len(splitRels) != 1 || splitRels[0].Version != "0.3.1" || splitHits != 1 {
		t.Fatalf("filter 分屏 = %+v (hits=%d)", splitRels, splitHits)
	}

	// Sub-item only match keeps parent summary + only the matching detail.
	subOnly, subHits := filterChangelog(rels, "", "poster.jpg")
	if len(subOnly) != 1 || len(subOnly[0].Items) != 1 || len(subOnly[0].Items[0].Details) != 1 || subHits != 1 {
		t.Fatalf("filter poster.jpg = %+v (hits=%d)", subOnly, subHits)
	}

	// Version filter combined with empty query returns only that release.
	only31, _ := filterChangelog(rels, "0.3.1", "")
	if len(only31) != 1 || only31[0].Version != "0.3.1" {
		t.Fatalf("filter version 0.3.1 = %+v", only31)
	}
}

func TestParseRealRepoChangelogAndSettingsUI(t *testing.T) {
	t.Setenv("HOME", t.TempDir())

	raw, err := os.ReadFile(filepath.Join("..", "..", "CHANGELOG.md"))
	if err != nil {
		t.Fatalf("read repo CHANGELOG.md: %v", err)
	}
	prev := embeddedChangelogStore.raw
	SetEmbeddedChangelog(string(raw))
	t.Cleanup(func() { SetEmbeddedChangelog(prev) })

	mygoRaw, err := os.ReadFile(filepath.Join("..", "..", "mygo.json"))
	if err != nil {
		t.Fatalf("read repo mygo.json: %v", err)
	}
	var mygoCfg struct {
		Version string `json:"version"`
	}
	if err := json.Unmarshal(mygoRaw, &mygoCfg); err != nil || strings.TrimSpace(mygoCfg.Version) == "" {
		t.Fatalf("parse mygo.json version: err=%v ver=%q", err, mygoCfg.Version)
	}
	wantVer := strings.TrimSpace(mygoCfg.Version)

	rels := embeddedChangelogReleases()
	if len(rels) < 20 {
		t.Fatalf("expected many releases from real CHANGELOG.md, got %d", len(rels))
	}
	if rels[0].Version != wantVer {
		t.Fatalf("top release = %q, want %s", rels[0].Version, wantVer)
	}
	for _, kw := range []string{"隐身", "分屏", "下载", "倍速"} {
		hits, count := filterChangelog(rels, "", kw)
		if len(hits) == 0 || count == 0 {
			t.Fatalf("real CHANGELOG.md keyword %q yielded no matches", kw)
		}
	}

	// Verify Settings About entry, Settings global search discovery, and interactive viewer.
	a := withRoots(&app{pages: []*page{stub("推荐", 1)}})
	tt := newTester(a)
	tt.SetSize(1280, 820)

	// 1. Discoverable via Settings global search.
	a.openSettings(settingsModes)
	a.settingsQuery = "更新日志"
	tt.Frame()
	if !tt.HasText("历史更新日志") || !tt.HasText("查看更新日志") {
		t.Fatalf("settings search missing changelog entry: %q", tt.Texts())
	}

	// 2. Clicking 查看更新日志 opens the historical changelog viewer inside Settings.
	if err := tt.Click("查看更新日志"); err != nil {
		t.Fatalf("click 查看更新日志: %v", err)
	}
	tt.Frame()
	if !a.upd.changelogOpen || !tt.HasText("历史更新日志") || !tt.HasText("全部版本") || !tt.HasText("v"+wantVer) {
		t.Fatalf("changelog viewer did not open properly: open=%v texts=%q", a.upd.changelogOpen, tt.Texts())
	}

	// 3. Filtering by keyword narrows versions and items live.
	a.upd.changelogQuery = "隐身"
	tt.Frame()
	if !tt.HasText("匹配") || !tt.HasText("v0.2.97") {
		t.Fatalf("keyword filter in UI did not show matching releases: %q", tt.Texts())
	}

	// 4. Selecting a specific version from the sidebar filters to that version.
	if err := tt.Click("v0.2.97"); err != nil {
		t.Fatalf("click version v0.2.97: %v", err)
	}
	tt.Frame()
	if a.upd.changelogVersion != "0.2.97" || !tt.HasText("查看全部匹配版本") {
		t.Fatalf("selecting version did not stick: ver=%q texts=%q", a.upd.changelogVersion, tt.Texts())
	}

	// 5. Clicking 返回设置 returns to normal Settings dialog.
	if err := tt.Click("返回设置"); err != nil {
		t.Fatalf("click 返回设置: %v", err)
	}
	tt.Frame()
	if a.upd.changelogOpen || !a.settingsOpen {
		t.Fatalf("back from changelog should keep settings open: changelogOpen=%v settingsOpen=%v", a.upd.changelogOpen, a.settingsOpen)
	}

	// 6. Opening from updateDialog ("历史更新日志") jumps straight to changelog viewer.
	a.settingsOpen = false
	a.upd.found = &release{Version: "9.9.9", Notes: "- 测试更新"}
	a.upd.dialogOpen = true
	tt.Frame()
	if err := tt.Click("历史更新日志"); err != nil {
		t.Fatalf("click update dialog changelog button: %v", err)
	}
	tt.Frame()
	if a.upd.dialogOpen || !a.settingsOpen || !a.upd.changelogOpen {
		t.Fatalf("update dialog jump failed: dialog=%v settings=%v changelog=%v", a.upd.dialogOpen, a.settingsOpen, a.upd.changelogOpen)
	}
}
