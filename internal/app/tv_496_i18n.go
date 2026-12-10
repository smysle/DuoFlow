package app

// Register English translations for MyTV T3 netdisk auth & FishConfig dialog
// strings without touching i18n_en.go.
func init() {
	entries := map[string]string{
		"网盘设置":  "Netdisk Settings",
		"请输入内容": "Enter value",
		"二维码":   "QR Code",
		"加载中…":  "Loading...",
		"保存":    "Save",
		"取消":    "Cancel",
		"操作":    "Action",
		"开关":    "Toggle",
		"天翼":    "Tianyi Cloud",
		"移动":    "China Mobile Cloud",
		"迅雷":    "Thunder Cloud",
		"光鸭":    "Guangya Cloud",
		"夸克":    "Quark",
		"百度":    "Baidu",
		"阿里":    "Aliyun Drive",
	}
	for zh, en := range entries {
		if _, exists := enText[zh]; !exists {
			enText[zh] = en
		}
	}
}
