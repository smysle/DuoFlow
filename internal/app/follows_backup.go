package app

import (
	"errors"

	"github.com/egoist/mygo"

	"douyin/internal/hg"
)

func (a *app) exportFollowsDialog(title, prefix, success string, filters []mygo.FileFilter, export func() ([]byte, error)) {
	opts := mygo.SaveDialogOptions{
		Parent: a.win, Title: title, Filters: filters,
		DefaultPath: prefix + "-" + a.clockNow().Format("20060102-1504") + ".json",
	}
	go func() {
		dest, err := mygo.Dialog.Save(opts)
		if err == nil && dest == "" {
			return
		}
		if err == nil {
			var data []byte
			data, err = export()
			if err == nil && len(data) > hg.MaxBackupBytes {
				err = errors.New("备份超过 4 MiB")
			}
			if err == nil {
				err = writeFileAtomicSynced(dest, data, 0o644)
			}
		}
		a.post(func() {
			if err != nil {
				a.toast = "导出失败：" + err.Error()
				return
			}
			a.toast = success
		})
	}()
}

func importFollowsDialog[T any](a *app, title string, filters []mygo.FileFilter, apply func([]byte) (T, error), done func(T)) {
	opts := mygo.OpenDialogOptions{Parent: a.win, Title: title, Filters: filters}
	go func() {
		paths, err := mygo.Dialog.Open(opts)
		if err == nil && len(paths) == 0 {
			return
		}
		var result T
		if err == nil {
			var data []byte
			data, err = readFileBounded(paths[0], hg.MaxBackupBytes, errors.New("备份文件过大"))
			if err == nil {
				result, err = apply(data)
			}
		}
		a.post(func() {
			if err != nil {
				a.toast = "导入失败：" + err.Error()
				return
			}
			done(result)
		})
	}()
}
