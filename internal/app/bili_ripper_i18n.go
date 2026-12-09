package app

// English for MyBili's 加速 (#453), kept apart from i18n_en.go.
func init() {
	for zh, en := range map[string]string{
		"加速":    "Boost",
		"多线程加速": "Multi-thread boost",
		"多条连接、多个节点同时下载，海外播放不再卡顿": "Downloads over several connections and CDN nodes at once, so playback outside mainland China stops stalling",
		"大陆 CDN 节点扩展":                 "Extra mainland CDN nodes",
		"加入 B 站官方镜像节点，冷门视频更快":         "Adds Bilibili's official mirror nodes, so rarely watched videos load faster",
		"开始播放后显示实时数据":                 "Live figures show once playback starts",
		"%d 条连接 · %d 个节点 · %.1f Mbps": "%d connections · %d nodes · %.1f Mbps",
		"已预取 %d 段":                    "%d segments fetched ahead",
		"%s  冷却中":                     "%s  cooling down",
		"%s  测速中":                     "%s  measuring",
	} {
		if _, ok := enText[zh]; !ok {
			enText[zh] = en
		}
	}
}
