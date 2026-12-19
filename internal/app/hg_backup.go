package app

import (
	"fmt"

	mygo "github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"

	"douyin/internal/hg"
)

var hgBackupFilters = []mygo.FileFilter{{Name: "红果追剧备份", Extensions: []string{"json"}}}

// hgBackupButtons are 追剧's 导出追剧 and 导入追剧 (#1110): without an
// account, 追剧 and watch progress go to and from the phones by file.
func (a *app) hgBackupButtons(c *ui.Context, h *hgApp) {
	if h.hist == nil {
		return
	}
	if ui.Button(c.Key("hg-backup-export"), tl("导出追剧")).Clicked() {
		a.exportFollowsDialog(tl("导出追剧"), "MyHongguo-track", "已导出红果追剧备份", hgBackupFilters, h.hist.ExportBackup)
	}
	if ui.Button(c.Key("hg-backup-import"), tl("导入追剧")).Clicked() {
		importFollowsDialog(a, tl("导入追剧"), hgBackupFilters, h.hist.ImportBackup, func(res hg.BackupResult) {
			h.trackRev++
			a.toast = fmt.Sprintf("已导入红果追剧：新增 %d 部，更新进度 %d 部", res.Added, res.Updated)
		})
	}
}
