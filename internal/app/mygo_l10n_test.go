package app

import (
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"testing"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/i18n"
	"github.com/egoist/mygo/ui"
)

func expectedTextInputContextMenu(english bool) []string {
	if english {
		switch runtime.GOOS {
		case "darwin":
			return []string{"Cut", "Copy", "Paste", "-", "Select All"}
		case "windows":
			return []string{"Undo", "-", "Cut", "Copy", "Paste", "Delete", "-", "Select All"}
		default:
			return []string{"Cut", "Copy", "Paste", "Delete", "-", "Select All"}
		}
	}
	switch runtime.GOOS {
	case "darwin":
		return []string{"剪切", "复制", "粘贴", "-", "全选"}
	case "windows":
		return []string{"撤销", "-", "剪切", "复制", "粘贴", "删除", "-", "全选"}
	default:
		return []string{"剪切", "复制", "粘贴", "删除", "-", "全选"}
	}
}

// #501: MyGo's built-in text-input right-click menu and built-in controls must
// follow MyDouyin's UI language: Simplified Chinese by default (even before
// loadSettings or with lang:"" on an English OS) and English when switched.
func TestTextInputContextMenuLocalization(t *testing.T) {
	t.Cleanup(func() { setUILang("") })

	// Before loadSettings or any setUILang call, default Chinese mode must
	// already configure mygo for zh-Hans.
	if got := i18n.Locale(); got != "zh-Hans" {
		t.Fatalf("default i18n.Locale() = %q, want %q", got, "zh-Hans")
	}

	// Ensure syncing locale does not write a locale file under PathUserData.
	userData := t.TempDir()
	mygo.App.SetPath(mygo.PathUserData, userData)
	t.Cleanup(func() { mygo.App.SetPath(mygo.PathUserData, "") })

	val := "hello"
	openFind := true
	query := "missing"
	curMatch := 0
	tt := ui.NewTester(func(c *ui.Context) {
		ui.Column(c).Fill().Padding(16).Gap(8).Children(func() {
			ui.TextInput(c, &val).Width(240).Label("输入框")
			ui.FindBar(c, &openFind, &query, 0, &curMatch)
		})
	}, 600, 240)

	// Chinese mode: right-click the TextInput and verify localized menu + controls.
	setUILang("")
	if got := i18n.Locale(); got != "zh-Hans" {
		t.Fatalf("Chinese i18n.Locale() = %q, want %q", got, "zh-Hans")
	}
	tt.SetLocale(i18n.Locale())
	if err := tt.RightClick("输入框"); err != nil {
		t.Fatalf("right-click in Chinese: %v", err)
	}
	wantZh := expectedTextInputContextMenu(false)
	if got := tt.Menu(); !slices.Equal(got, wantZh) {
		t.Fatalf("Chinese TextInput context menu = %q, want %q", got, wantZh)
	}
	if !tt.HasText("无匹配项") || !tt.HasText("完成") {
		t.Errorf("Chinese FindBar texts missing: %q", tt.Texts())
	}
	if err := tt.ChooseMenuItem("全选"); err != nil {
		t.Fatalf("choose 全选: %v", err)
	}

	// Switch to English mode: context menu and built-in controls switch to English.
	setUILang(langEnglish)
	if got := i18n.Locale(); got != "en" {
		t.Fatalf("English i18n.Locale() = %q, want %q", got, "en")
	}
	tt.SetLocale(i18n.Locale())
	if err := tt.RightClick("输入框"); err != nil {
		t.Fatalf("right-click in English: %v", err)
	}
	wantEn := expectedTextInputContextMenu(true)
	if got := tt.Menu(); !slices.Equal(got, wantEn) {
		t.Fatalf("English TextInput context menu = %q, want %q", got, wantEn)
	}
	if !tt.HasText("No matches") || !tt.HasText("Done") {
		t.Errorf("English FindBar texts missing: %q", tt.Texts())
	}
	if err := tt.ChooseMenuItem("Select All"); err != nil {
		t.Fatalf("choose Select All: %v", err)
	}

	// Switch back to Chinese via settings load with empty lang (default Chinese).
	settingsPath := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(settingsPath, []byte(`{"lang":""}`), 0o644); err != nil {
		t.Fatal(err)
	}
	a := withRoots(&app{pages: []*page{stub("推荐", 1)}})
	a.loadSettings(settingsPath)
	if got := i18n.Locale(); got != "zh-Hans" {
		t.Fatalf("after loadSettings(lang:\"\"), i18n.Locale() = %q, want %q", got, "zh-Hans")
	}
	tt.SetLocale(i18n.Locale())
	if err := tt.RightClick("输入框"); err != nil {
		t.Fatalf("right-click after switching back to Chinese: %v", err)
	}
	if got := tt.Menu(); !slices.Equal(got, wantZh) {
		t.Fatalf("Chinese TextInput context menu after reload = %q, want %q", got, wantZh)
	}
	tt.CloseMenu()

	// Also verify zh-CN and zh resolve to Simplified Chinese built-in menu labels.
	for _, tag := range []string{"zh-CN", "zh"} {
		tt.SetLocale(tag)
		if err := tt.RightClick("输入框"); err != nil {
			t.Fatalf("right-click with %q: %v", tag, err)
		}
		if got := tt.Menu(); !slices.Equal(got, wantZh) {
			t.Errorf("TextInput context menu for %q = %q, want %q", tag, got, wantZh)
		}
		tt.CloseMenu()
	}

	// Verify no locale file was created in PathUserData during tests.
	if _, err := os.Stat(filepath.Join(userData, "locale")); !os.IsNotExist(err) {
		t.Errorf("expected no locale file in PathUserData, stat err = %v", err)
	}
}
