# MyDouyin 客厅伴侣服务 Docker 与 NAS 部署指南

`mydouyin-companion` 是面向 Linux 服务器、家庭 NAS 与软路由的无头客厅伴侣服务端，同时支持 `linux/amd64`（x86_64 NAS / 软路由）与 `linux/arm64`（ARM64 NAS / 树莓派 / 电视盒子）。部署后无需保持 macOS 或 Windows 桌面客户端开机，Android TV 即可 24 小时同步配置、账号登录态、观看历史并调用 TVBox T3 源引擎。

## 功能范围与边界

服务端由纯 Go 静态编译二进制与 Eclipse Temurin JRE 21 运行时组成，具体能力边界如下：

- 配置与订阅源同步：集中管理 HTTP / SOCKS5 代理、TikTok 地区、弹幕屏蔽词、TVBox 订阅源列表、当前激活源与 TMDB API Key，配对后自动同步至 Android TV。
- 全平台账号导入与扫码登录：支持哔哩哔哩、喜马拉雅、虎牙直播、斗鱼直播、抖音、TikTok、番茄小说、YouTube、红果短剧、人人视频共 10 个平台的 Cookie 或会话导入；哔哩哔哩、喜马拉雅、虎牙直播、斗鱼直播支持网页端直接生成高清二维码扫码登录，可由手机 A 打开管理网页亮出二维码、手机 B 对应 App 扫码完成双手机配合登录。
- 观看历史跨端同步：集中持久化播放记录（`/data/hub.json`），多台 Android TV 之间双向合并续播进度。
- 内置 JRE 21 运行 TVBox T3 源引擎：镜像预装 Java 21，可在管理台一键下载安装、启停无头 TVBox T3 引擎（`companion-service.jar`），供 Android TV 远程调用 Jar 爬虫源。
- OpenAI 兼容 TTS 参数同步：统一维护番茄小说听书的 OpenAI 兼容语音合成接口地址、API Key、模型与音色参数。
- 浏览器签名能力边界：为保持镜像轻量稳定，容器不捆绑 Chromium 或 WebView 等重型浏览器组件，不提供桌面端 `WebEval`（抖音/TikTok 页面脚本求值）与 `YTPrepare`（桌面端 YouTube 签名辅助）两项能力。Android TV 端检测到伴侣未声明这两项能力时，会自动回退至 TV 本机签名与直连解析流程，不影响日常播放。

## 快速部署

适用于群晖（Container Manager）、飞牛 fnOS、Unraid、极空间、绿联 UGOS Pro、OpenWrt 软路由及各类标准 Linux 发行版。

### 方式一：Docker Compose 部署（推荐）

在仓库根目录（或将 `docker-compose.yml` 复制到 NAS 共享目录并把 `build: .` 替换为已构建镜像名）执行以下步骤：

1. 创建持久化数据目录并赋权给容器非特权用户（UID/GID `10001`）：

```bash
mkdir -p data
chown 10001:10001 data
```

如果在群晖或飞牛 fnOS 图形界面中不方便执行 `chown`，也可以在 `docker-compose.yml` 中添加 `user: "1000:1000"`（替换为该共享目录所属宿主机用户的实际 `UID:GID`）。

2. 构建并启动容器：

```bash
docker compose up -d --build
```

3. 检查服务健康状态：

```bash
curl -fsS http://127.0.0.1:43221/healthz
```

返回 `{"ok":true,...}` 即代表伴侣服务与管理台已就绪。

> Linux 零配置局域网自动发现提示：Docker 默认 `bridge` 桥接网络会隔离 mDNS 组播包（`224.0.0.251:5353`）。若 NAS 运行在 Linux 宿主机且希望电视免输 IP 自动发现伴侣，可编辑 `docker-compose.yml` 取消 `network_mode: host` 注释并注释掉 `ports:` 段，随后执行 `docker compose up -d`。

### 方式二：`docker run` 单命令部署

使用 Docker 命名数据卷（自动继承镜像内 `10001:10001` 目录权限，无需手动 `chown`）：

```bash
# 如从源码本地构建镜像
docker build -t mydouyin-companion:latest .

# 启动容器
docker run -d \
	--name mydouyin-companion \
	--restart unless-stopped \
	-p 43220:43220/tcp \
	-p 43219:43219/udp \
	-p 43221:43221/tcp \
	-e TZ=Asia/Shanghai \
	-e MYDOUYIN_SERVER_NAME="MyDouyin NAS" \
	-v mydouyin-data:/data \
	mydouyin-companion:latest
```

若挂载宿主机指定路径（例如 `/volume1/docker/mydouyin/data`），请先确认目录对 `10001:10001` 可写，或在 `docker run` 中追加 `--user $(id -u):$(id -g)`。

## 管理员口令获取与设置

Web 管理台（默认端口 `43221`）强制要求管理员口令鉴权，支持以下两种配置方式：

1. 环境变量固定口令（推荐）：在 `docker-compose.yml` 或 NAS 容器环境变量中设置高强度随机口令：

```yaml
environment:
  MYDOUYIN_ADMIN_TOKEN: "替换为你自己的高强度随机口令"
```

2. 自动生成与读取：当 `MYDOUYIN_ADMIN_TOKEN` 为空时，容器首次启动会自动生成 32 位随机十六进制口令，以 `0600` 权限持久化保存在 `/data/admin-token`，同时在容器启动日志中打印。可通过以下任一命令获取：

```bash
# 查看容器启动日志中的口令提示
docker logs mydouyin-companion

# 或直接读取持久化目录中的口令文件
cat ./data/admin-token
# 使用命名卷时：
docker exec mydouyin-companion cat /data/admin-token
```

获取口令后，在同一局域网用电脑或手机浏览器访问 `http://NAS_IP:43221`，输入口令即可登录管理台。

## 端口分工与安全建议

容器将「电视伴侣通信端口」与「Web 管理后台端口」严格物理分离，请按以下规则规划网络与防火墙：

| 端口与协议 | 环境变量 | 用途 | 暴露范围建议 |
| :--- | :--- | :--- | :--- |
| `43220/tcp` | `MYDOUYIN_COMPANION_PORT` | Android TV 伴侣配对、同步与引擎代理（X25519 密钥协商 + HMAC 签名 + AES-GCM 加密） | 局域网开放；异地电视连接时可单独在路由器做端口转发 |
| `43219/udp` | 固定协议端口 | 局域网 UDP 广播与单播探测响应 | 仅限局域网，无需也不应转发至公网 |
| `43221/tcp` | `MYDOUYIN_ADMIN_ADDR` | Web 管理界面、`/admin/api/*` 管理接口与 `/healthz` 健康检查 | 仅限受信任局域网或本机回环，严禁直接暴露到公网 WAN |

安全加固准则：

- 异地访问只转 `43220/tcp`：如需在父母家或异地电视连接家中 NAS 伴侣，路由器端口映射**只转发 `43220/tcp`**，切勿将 `43221/tcp` 映射至公网。
- 反向代理回环绑定：若通过本机 Nginx / Caddy / Lucky 反向代理访问管理台，请将 `docker-compose.yml` 中的管理端口改为 `"127.0.0.1:43221:43221/tcp"`，避免局域网明文直连。
- 异地运维推荐组网：如需在外网管理账号或扫码更新 Cookie，建议通过 Tailscale、ZeroTier 或 WireGuard 虚拟局域网访问 `http://虚拟内网IP:43221`。

## Android TV 配对步骤

1. 打开浏览器访问 `http://NAS_IP:43221` 并使用管理员口令登录。
2. 在默认打开的 **伴侣配对** 标签页中，确认当前 6 位数字配对码（单次有效，有效期 5 分钟；若已过期点击 **生成新配对码**）。
3. 根据你的容器网络模式，在 Android TV 端完成连接：
   - 同网段自动发现（适用于 Linux `network_mode: host` 或无网桥隔离环境）：打开 Android TV 端应用，进入 **设置 -> 客厅伴侣**，在自动发现列表中选择 `MyDouyin NAS`（或你设置的 `MYDOUYIN_SERVER_NAME`），输入 6 位配对码完成绑定。
   - 跨网段或 Docker 默认桥接模式（推荐通用方式）：打开 Android TV 端应用，进入 **设置 -> 客厅伴侣 -> 手动输入地址**，地址栏填写 `NAS_IP:43220`（将 `NAS_IP` 替换为 NAS 的实际局域网 IP 或异地域名/公网 IP，注意端口是 `43220` 而非 `43221`），再输入管理台上的 6 位配对码即可完成配对。
4. 配对成功后，管理台 **伴侣配对** 页会显示已绑定电视设备名称与在线状态，后续在管理台导入的平台 Cookie、添加的 TVBox 订阅源与修改的代理/TTS 配置都会自动同步至电视端。
