package app

// Register English translations for Douyin external playback and composable
// mpv TV enhancements (super resolution, picture enhancement, 60/90/120fps
// interpolation, #546) without modifying i18n_en.go.
func init() {
	entries := map[string]string{
		"抖音、TikTok、红果、B 站、YouTube、人人与 MyTV 的「外部播放」共用":   "Shared by \"External playback\" across Douyin, TikTok, Hongguo, Bilibili, YouTube, Renren, and MyTV",
		"MyTV 默认外部打开、mpv 超分 / 画面增强 / 60·90·120 补帧与启动参数": "MyTV default external player, mpv super resolution / picture enhancement / 60/90/120fps interpolation, and launch options",
		"超分（mpv）": "Super resolution (mpv)",
		"自动为外部 mpv 附加超分参数，支持内置画质超分、Windows RTX 超分与 Anime4K": "Automatically passes super-resolution flags to mpv (built-in high-quality scaling, Windows RTX VSR, or Anime4K)",
		"mpv 超分模式选择": "mpv super resolution choice",
		"画质超分":       "High quality",
		"画面增强（mpv）":  "Picture enhancement (mpv)",
		"锐化、对比度、饱和度与去色带增强；Windows RTX 显卡可选 RTX HDR": "Sharpness, contrast, saturation, and debanding enhancement; Windows RTX GPUs also support RTX HDR",
		"mpv 画面增强模式选择": "mpv picture enhancement choice",
		"清晰增强":         "Crisp",
		"鲜艳影院":         "Vivid cinema",
		"RTX HDR":      "RTX HDR",
		"补帧（mpv）":      "Frame interpolation (mpv)",
		"使用 mpv 时间插值将画面平滑至 60 / 90 / 120 帧，或接入 SVP 4 运动补帧": "Uses mpv temporal interpolation to smooth video to 60 / 90 / 120 fps, or connects to SVP 4 motion interpolation",
		"mpv 补帧模式选择": "mpv frame interpolation choice",
		"60 帧":       "60 fps",
		"90 帧":       "90 fps",
		"120 帧":      "120 fps",
		"SVP 4":      "SVP 4",
		"%s 直播":      "%s live",
	}
	for zh, en := range entries {
		if _, exists := enText[zh]; !exists {
			enText[zh] = en
		}
	}
}
