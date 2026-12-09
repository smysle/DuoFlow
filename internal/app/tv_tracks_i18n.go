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
	}
	for zh, en := range entries {
		if _, exists := enText[zh]; !exists {
			enText[zh] = en
		}
	}
}
