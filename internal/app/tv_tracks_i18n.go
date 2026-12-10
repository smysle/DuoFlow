package app

// Register English translations for MyTV MKV audio-track and embedded-subtitle
// UI strings without touching i18n_en.go.
func init() {
	entries := map[string]string{
		"音轨":      "Audio",
		"音轨：%s":   "Audio: %s",
		"音轨 %d":   "Audio %d",
		"内嵌":      "Embedded",
		"内嵌 · %s": "Embedded · %s",
		"简体中文":    "Simplified Chinese",
		"繁体中文":    "Traditional Chinese",
		"中文":      "Chinese",
		"国语":      "Mandarin",
		"粤语":      "Cantonese",
		"自定义 User-Agent（可选，直播源需要时填写）": "Custom User-Agent (optional, for live sources)",
		"自定义 User-Agent（留空使用默认）":      "Custom User-Agent (leave blank for default)",
		"设置 UA":               "Set UA",
		"编辑 UA":               "Edit UA",
		"UA":                  "UA",
		"User-Agent 已更新":      "User-Agent updated",
		"已清除自定义 User-Agent":   "Custom User-Agent cleared",
		"更新 User-Agent 失败：%s": "Failed to update User-Agent: %s",
	}
	for zh, en := range entries {
		if _, exists := enText[zh]; !exists {
			enText[zh] = en
		}
	}
}
