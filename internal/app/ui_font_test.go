package app

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestUIFontResolveAndFallback(t *testing.T) {
	t.Parallel()
	if got := resolveUIFont(""); got != appFont {
		t.Fatalf("resolveUIFont(\"\") = %q, want %q", got, appFont)
	}
	for _, tc := range []struct {
		choice string
		prefix string
	}{
		{"HarmonyOS Sans SC", "HarmonyOS Sans SC"},
		{"harmonyos sans sc", "HarmonyOS Sans SC"},
		{"MiSans", "MiSans"},
		{"LXGW WenKai", "LXGW WenKai, 霞鹜文楷, LXGW WenKai Screen"},
		{"Noto Sans SC", "Noto Sans SC, Source Han Sans SC, 思源黑体"},
		{"PingFang SC", "PingFang SC, 苹方-简, Hiragino Sans GB"},
		{"Microsoft YaHei UI", "Microsoft YaHei UI, Microsoft YaHei"},
		{"  Sarasa Gothic SC  ", "Sarasa Gothic SC"},
		{"Maple Mono NF CN, Segoe UI", "Maple Mono NF CN, Segoe UI"},
	} {
		got := resolveUIFont(tc.choice)
		if !strings.HasPrefix(got, tc.prefix) {
			t.Errorf("resolveUIFont(%q) = %q, want prefix %q", tc.choice, got, tc.prefix)
		}
		if !strings.Contains(got, "system-ui") {
			t.Errorf("resolveUIFont(%q) = %q, missing system-ui fallback", tc.choice, got)
		}
	}
}

func TestUIFontSettingsPersistence(t *testing.T) {
	t.Parallel()
	file := filepath.Join(t.TempDir(), "settings.json")

	a := withRoots(&app{pages: []*page{stub("推荐", 1)}})
	a.loadSettings(file)
	if a.uiFont != "" || a.uiFontSelectLabel() != "默认" {
		t.Fatalf("initial font = %q label=%q", a.uiFont, a.uiFontSelectLabel())
	}

	// Preset round-trip
	a.setUIFont("HarmonyOS Sans SC")
	if err := a.flushSettings(); err != nil {
		t.Fatal(err)
	}
	b := withRoots(&app{pages: []*page{stub("推荐", 1)}})
	b.loadSettings(file)
	if b.uiFont != "HarmonyOS Sans SC" || b.uiFontCustom || b.uiFontSelectLabel() != "HarmonyOS Sans SC" {
		t.Fatalf("reloaded preset = %q custom=%v label=%q", b.uiFont, b.uiFontCustom, b.uiFontSelectLabel())
	}
	if !strings.HasPrefix(b.effectiveUIFont(), "HarmonyOS Sans SC") {
		t.Fatalf("effectiveUIFont = %q", b.effectiveUIFont())
	}

	// Custom font round-trip
	b.applyCustomUIFont("Sarasa Gothic SC")
	if err := b.flushSettings(); err != nil {
		t.Fatal(err)
	}
	c := withRoots(&app{pages: []*page{stub("推荐", 1)}})
	c.loadSettings(file)
	if c.uiFont != "Sarasa Gothic SC" || !c.uiFontCustom || c.uiFontDraft != "Sarasa Gothic SC" || c.uiFontSelectLabel() != uiFontCustomLabel {
		t.Fatalf("reloaded custom = %q draft=%q custom=%v label=%q", c.uiFont, c.uiFontDraft, c.uiFontCustom, c.uiFontSelectLabel())
	}
	if !strings.HasPrefix(c.effectiveUIFont(), "Sarasa Gothic SC") {
		t.Fatalf("custom effectiveUIFont = %q", c.effectiveUIFont())
	}

	// Reset to default round-trip
	c.applyCustomUIFont("   ")
	if err := c.flushSettings(); err != nil {
		t.Fatal(err)
	}
	d := withRoots(&app{pages: []*page{stub("推荐", 1)}})
	d.loadSettings(file)
	if d.uiFont != "" || d.uiFontCustom || d.uiFontSelectLabel() != "默认" || d.effectiveUIFont() != appFont {
		t.Fatalf("reloaded default = %q custom=%v label=%q eff=%q", d.uiFont, d.uiFontCustom, d.uiFontSelectLabel(), d.effectiveUIFont())
	}
}

func TestUIFontSettingsUIAndCustomInput(t *testing.T) {
	p := stub("推荐", 1)
	a := withRoots(&app{pages: []*page{p}, settingsOpen: true})
	tt := newTester(a)
	if err := tt.Click("外观与窗口"); err != nil {
		t.Fatalf("open 外观与窗口: %v", err)
	}
	tt.Frame()
	if !tt.HasText("界面字体") {
		t.Fatalf("Appearance settings missing 界面字体: %q", tt.Texts())
	}

	// Pick curated preset from dropdown.
	if err := tt.Click("界面字体选择"); err != nil {
		t.Fatalf("open font select: %v", err)
	}
	tt.Frame()
	if err := tt.Click("霞鹜文楷"); err != nil {
		t.Fatalf("pick 霞鹜文楷: %v; texts=%q", err, tt.Texts())
	}
	tt.Frame()
	if a.uiFont != "LXGW WenKai" || a.uiFontCustom || !strings.HasPrefix(a.effectiveUIFont(), "LXGW WenKai") {
		t.Fatalf("after preset pick: font=%q custom=%v eff=%q", a.uiFont, a.uiFontCustom, a.effectiveUIFont())
	}

	// Switch to 自定义字体 and apply a custom installed family.
	if err := tt.Click("界面字体选择"); err != nil {
		t.Fatalf("reopen font select: %v", err)
	}
	tt.Frame()
	if err := tt.Click("自定义字体"); err != nil {
		t.Fatalf("pick 自定义字体: %v; texts=%q", err, tt.Texts())
	}
	tt.Frame()
	if !a.uiFontCustom {
		t.Fatal("selecting 自定义字体 did not enable custom font input")
	}
	a.uiFontDraft = "Sarasa Gothic SC"
	tt.Frame()
	if err := tt.Click("应用"); err != nil {
		t.Fatalf("click 应用: %v; texts=%q", err, tt.Texts())
	}
	tt.Frame()
	if a.uiFont != "Sarasa Gothic SC" || !strings.HasPrefix(a.effectiveUIFont(), "Sarasa Gothic SC") {
		t.Fatalf("after custom apply: font=%q eff=%q", a.uiFont, a.effectiveUIFont())
	}
	if !tt.HasText("界面字体已切换：Sarasa Gothic SC") {
		t.Fatalf("missing custom font toast: %q", tt.Texts())
	}

	// Blank input resets to default.
	a.uiFontDraft = ""
	tt.Frame()
	if err := tt.Click("应用"); err != nil {
		t.Fatalf("click 应用 reset: %v", err)
	}
	tt.Frame()
	if a.uiFont != "" || a.uiFontCustom || a.effectiveUIFont() != appFont {
		t.Fatalf("after reset: font=%q custom=%v eff=%q", a.uiFont, a.uiFontCustom, a.effectiveUIFont())
	}
	if !tt.HasText("界面字体已恢复默认") {
		t.Fatalf("missing reset toast: %q", tt.Texts())
	}
}
