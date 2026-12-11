// Copyright 2026 MyDouyin Authors
// SPDX-License-Identifier: Apache-2.0

package app

// Register English translations for Fanqie motion-comic bookshelf and
// cross-mode Hongguo watchlist merge UI (#542) without modifying i18n_en.go.
func init() {
	entries := map[string]string{
		"小说":      "Novels",
		"小说 (%d)": "Novels (%d)",
		"漫剧 (%d)": "Animated dramas (%d)",
		"去红果看漫剧":  "Browse animated dramas in Hongguo",
		"登录番茄小说账号后可同步云端漫剧收藏": "Sign in to Fanqie Novel to sync your cloud animated drama favorites",
		"正在同步番茄漫剧收藏…":        "Syncing Fanqie animated drama favorites…",
		"暂无番茄漫剧收藏":           "No Fanqie animated drama favorites yet",
		"番茄收藏":               "Fanqie favorite",
		"去红果观看":              "Watch in Hongguo",
		"云端漫剧收藏同步失败：%s":      "Cloud animated drama sync failed: %s",
		"云书架及漫剧收藏部分同步失败：%s":  "Cloud shelf and animated drama sync partially failed: %s",
		"两端":      "Both",
		"来源":      "Source",
		"红果 (%d)": "Hongguo (%d)",
		"番茄 (%d)": "Fanqie (%d)",
		"加入红果追剧":  "Add to Hongguo watchlist",
	}
	for zh, en := range entries {
		if _, exists := enText[zh]; !exists {
			enText[zh] = en
		}
	}
}
