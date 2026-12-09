package app

// Register English translations for Douyin playback acceleration UI strings
// without modifying i18n_en.go.
func init() {
	entries := map[string]string{
		"正在缓冲…": "Buffering…",
	}
	for zh, en := range entries {
		if _, exists := enText[zh]; !exists {
			enText[zh] = en
		}
	}
}
