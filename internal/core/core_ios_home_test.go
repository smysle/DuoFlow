package core

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"douyin/internal/dy"
	"douyin/internal/tiktok"
)

// LiveContainer 可能不设置 HOME。原目录和 DuoFlow 的嵌套目录应推导出同一个容器。
func TestIOSDataDirWithoutHOME(t *testing.T) {
	if runtime.GOOS != "darwin" && runtime.GOOS != "ios" {
		t.Skip("os.UserConfigDir() follows HOME only on darwin and ios")
	}
	container := t.TempDir()
	support := filepath.Join(container, "Library", "Application Support")
	duo := filepath.Join(support, "DuoFlowCore", "data")
	if err := os.MkdirAll(duo, 0o700); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{support, duo} {
		t.Setenv("HOME", "")
		if err := checkIOSDataDir(dir); err != nil || os.Getenv("HOME") != container {
			t.Fatalf("从 %q 推导的 HOME 为 %q，预期 %q，错误 %v", dir, os.Getenv("HOME"), container, err)
		}
	}
	got, err := os.UserConfigDir()
	if err != nil {
		t.Fatalf("os.UserConfigDir after start: %v", err)
	}
	if got != support {
		t.Fatalf("os.UserConfigDir = %q, want %q", got, support)
	}
	if _, err := dy.New(); err != nil {
		t.Fatalf("dy.New: %v", err)
	}
	if _, err := tiktok.New(); err != nil {
		t.Fatalf("tiktok.New: %v", err)
	}
}

func TestIOSDataDirWithoutHOMERejectsOtherDir(t *testing.T) {
	if runtime.GOOS != "darwin" && runtime.GOOS != "ios" {
		t.Skip("os.UserConfigDir() follows HOME only on darwin and ios")
	}
	other := filepath.Join(t.TempDir(), "Documents")
	if err := os.MkdirAll(other, 0o700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", "")
	if err := checkIOSDataDir(other); err == nil {
		t.Fatal("dataDir outside Application Support accepted without HOME")
	}
	if os.Getenv("HOME") != "" {
		t.Fatal("拒绝数据路径时不应修改 HOME")
	}
}
