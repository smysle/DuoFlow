package app

func init() {
	enText["未知选项: %s"] = "unknown option: %s"
	enText["未知命令: %s"] = "unknown command: %s"
	enText["播放控制命令不接受额外参数: %s"] = "playback control command does not accept extra arguments: %s"
	enText["未知选项: %s（若关键词以 - 开头，请放在 -- 之后）"] = "unknown option: %s (put keywords starting with - after --)"
	enText["search 需要提供搜索关键词"] = "search requires a query"
	enText["%s 需要指定集数（如 --ep 3）"] = "%s requires an episode number (e.g. --ep 3)"
	enText["--ep 需要配合剧名关键词使用"] = "--ep requires a drama search query"
	enText["集数必须为正整数: %q"] = "episode number must be a positive integer: %q"
}
