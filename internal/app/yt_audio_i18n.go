package app

// Register English translations for MyYouTube audio-track UI strings without
// touching i18n_en.go.
func init() {
	entries := map[string]string{
		"音轨":      "Audio",
		"%s (原声)": "%s (Original)",
	}
	for zh, en := range entries {
		if _, exists := enText[zh]; !exists {
			enText[zh] = en
		}
	}
}
