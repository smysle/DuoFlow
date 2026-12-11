package app

func init() {
	for zh, en := range map[string]string{
		"第%d章：":  "Ch %d: ",
		"第%d章":   "Ch %d",
		"下一章":    "Next",
		"已是最后一章": "Last chapter",
		"关闭章节列表": "Close chapters",
	} {
		if _, exists := enText[zh]; !exists {
			enText[zh] = en
		}
	}
}
