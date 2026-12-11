package app

// Register English translations for the search history chip expand/collapse
// controls (#545) without modifying i18n_en.go.
func init() {
	entries := map[string]string{
		"展开更多搜索历史": "Show more search history",
		"收起搜索历史":   "Collapse search history",
	}
	for zh, en := range entries {
		if _, exists := enText[zh]; !exists {
			enText[zh] = en
		}
	}
}
