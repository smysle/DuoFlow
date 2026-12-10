# 插件生态与懂片帝（Dongpian）指南

[返回 README 总览](../README.md) · [English](en/plugins.md)

从 `v0.3.1` 起，MyDouyin 在桌面端、无头伴侣服务端与 Android TV 同步引入了纯 Go TypeScript 插件运行时（基于 [`moejs`](https://github.com/MoeForge/moejs)）与按需安装的 **插件市场**。未安装的第三方站点插件不会在本地运行，也不会产生任何网络请求。

---

## 插件市场与按需管理

- **图形界面管理**：在桌面端顶栏品牌切换菜单或「设置 → 插件市场」中可浏览可用插件、一键安装、隐藏或卸载第三方站点插件。
- **后台更新红点与一键升级**：应用自动检查已安装插件的新版本，顶栏与设置页显示更新红点提示，支持一键全部更新并自动覆盖本地旧版。
- **分组归属**：已安装的插件按清单声明自动归入对应内容分组（例如影视类插件归入「影视剧集」分组，按 `⌘4` / `Ctrl+4` 即可切入），并接入统一跨源搜索、跨平台全局历史与 AI 字幕。

---

## 首批上线：懂片帝（Dongpian）插件

**懂片帝**（插件 ID `dongpian`，CLI 别名 `dp` / `mydongpian`）是首批通过插件市场提供的影视站点插件，能力包括：

- **秒开起播与无缝切线**：首屏快速起播，支持播放页行内展开选集与多线路自动切线回退。
- **毫秒级全量弹幕**：支持毫秒级时间轴全量弹幕解析与原生画面叠加渲染。
- **独立历史与会话**：插件观看记录与会话保存在本机配置目录（如 `dongpian-history.json`、`dongpian-session.json`），同步汇入跨平台全局历史（`hub.json`）。
- **直链识别与 AI 字幕**：搜索框可直接粘贴 `dongpian.ai/watch/...` 链接直开播放，并接入桌面全局 AI 字幕管线。

---

## 命令行管理插件

除了图形界面外，也可以通过桌面 CLI 管理插件市场与本地插件目录：

```sh
# 查看插件市场可用插件列表与安装状态
mydouyin plugin market

# 列出当前已安装的插件
mydouyin plugin list

# 从插件市场、远程直链 / GitHub 或本地目录一键安装插件
mydouyin plugin install dongpian
mydouyin plugin install <URL或本地目录>

# 卸载已安装插件
mydouyin plugin remove dongpian

# 校验插件清单、频道与生命周期（可选 --probe 探测首页）
mydouyin plugin verify dongpian --probe

# 通过 CLI 直接切到懂片帝并搜索
mydouyin dp 凡人修仙传
```
