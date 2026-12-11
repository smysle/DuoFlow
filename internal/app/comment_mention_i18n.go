package app

// Register English translations for the Douyin comment @friend mention
// composer UI (#543) without modifying i18n_en.go.
func init() {
	entries := map[string]string{
		"@好友":       "Mention friend",
		"选择好友":      "Choose friend",
		"选择要 @ 的好友": "Mention a friend",
		"暂无可 @ 的好友": "No friends available to mention",
		"正在加载好友…":   "Loading friends…",
		"没有匹配的好友":   "No matching friends",
	}
	for zh, en := range entries {
		if _, exists := enText[zh]; !exists {
			enText[zh] = en
		}
	}
}
