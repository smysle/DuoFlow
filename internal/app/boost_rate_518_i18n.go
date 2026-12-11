package app

// Register English translations for the configurable hold-forward boost speed
// setting (#518) without modifying i18n_en.go. The boost badge itself uses the
// existing "%g 倍速播放中 ▸▸" -> "Playing at %g× ▸▸" template in i18n_en.go.
func init() {
	entries := map[string]string{
		"长按前进倍速":      "Hold-forward speed",
		"按住 → 时的临时倍速": "Temporary speed while holding →",
		"长按前进倍速选择":    "Hold-forward speed choice",
	}
	for zh, en := range entries {
		if _, exists := enText[zh]; !exists {
			enText[zh] = en
		}
	}
}
