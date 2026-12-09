package app

func init() {
	for zh, en := range map[string]string{
		"章节":       "Chapters",
		"章节要点":     "Chapters",
		"章节要点 (O)": "Chapters (O)",
		"共 %d 章":   "%d chapters",
		"第 %d 章":   "Chapter %d",
	} {
		if _, exists := enText[zh]; !exists {
			enText[zh] = en
		}
	}
}
