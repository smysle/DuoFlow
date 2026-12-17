package companiond

import (
	"encoding/json"
	"path/filepath"
	"testing"
)

func TestBackupInvalidSectionKeepsSettings(t *testing.T) {
	for name, archive := range map[string]BackupArchive{
		"电视状态":   {TVBoxState: json.RawMessage(`[]`)},
		"喜马拉雅订阅": {XimalayaSubs: json.RawMessage(`{}`)},
	} {
		t.Run(name, func(t *testing.T) {
			store, err := openSettingsStore(filepath.Join(t.TempDir(), "settings.json"), "原名称")
			if err != nil {
				t.Fatal(err)
			}
			s := &Server{settings: store}
			archive.Settings = json.RawMessage(`{"serverName":"新名称"}`)
			restored, err := s.applyBackupArchive(archive)
			if err == nil || len(restored) != 0 || store.ServerName() != "原名称" {
				t.Fatalf("错误分项导致设置被写入，当前名称 %q，已处理 %v，错误 %v", store.ServerName(), restored, err)
			}
		})
	}
}
