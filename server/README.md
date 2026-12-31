# Moodiary NAS 伴侣服务（定制版）

这是基于 [ZhuJHua/moodiary](https://github.com/ZhuJHua/moodiary) `develop` 分支做的个人定制版服务，运行在飞牛 NAS（x86_64 Docker）上，让 **DSH / Hermes 等 Agent 能直接搜索、读取、写入你的缩写日记**，并附带一个轻量网页做**随机回顾**。数据同步仍然走官方的 WebDAV 增量同步引擎（含端到端加密）。

> 项目遵循 **AGPL-3.0**，修改后的源码保存在本 Fork：<https://github.com/xcvg661/moodiary>。

## 它由什么组成

```text
    DSH / Hermes ──MCP:8765 / REST:8787──┐
    浏览器（手机也可）──Web UI:8787───────┤
                                         ▼
                          Moodiary NAS（Docker，常驻）
                    官方 SQLite + Repository + DiaryWrites
                    官方 IncrementalSyncEngine + RemoteLease + E2EE
                                         │  读写 WebDAV 的 moodiary/
                                         ▼
                         你的飞牛 WebDAV（与手机同一个目录）
                                         ▲
                                         │ 照常同步
                          手机「Moodiary 定制版」APK
```

- **不另造数据格式**：写日记、Tiptap 富文本、标签/分类/心情、全文索引、WebDAV `sync.lock` 租约、端到端加密（`MD-ENC-V2`）全部复用官方代码。
- **不是直接改 WebDAV 文件**：服务有自己的 SQLite（位于 `/data/app/database/moodiary.db`），像另一台“常驻在线的设备”一样与手机双向同步。
- **不需要手机时刻在线**：Agent 随时写进 NAS，服务立刻推上 WebDAV；手机下次打开/同步即可看到。
- **不做自动总结调度**：总结由你的 NAS Agent 自己触发；本服务只负责把它的读写请求安全落到日记里。

## 功能一览

| 能力 | 入口 |
|---|---|
| 让 Agent 搜索/读取/创建/追加/修改日记 | MCP Streamable HTTP `http://<NAS>:8765/mcp`；REST `/api/v1/*` |
| 给 Agent 看的 Markdown 使用说明 | `GET /api/v1/guide`（需 token） |
| OpenAPI 概览 | `GET /openapi.json` |
| 轻量网页：随机回顾、搜索、阅读、写日记、手动同步 | `http://<NAS>:8787/` |
| 随机抽一篇旧日记 | 网页「🎲 换一篇」；REST `GET /api/v1/diaries/random`；MCP 工具 `get_random_diary` |
| 随机回顾（手机原生） | 定制 APK「我的 → 回顾 → 随机回顾」 |
| WebDAV 双向同步 | 默认每 30 秒；每次写入后立即触发一次；`POST /api/v1/sync` 可手动触发 |
| 端到端加密 | 填 `MOODIARY_SYNC_PASSPHRASE`，用官方 `SyncCipher` 解密/加密 |

## 先看这里：手机端与同步协议

官方公开发布的 v2.10.1 使用 **manifest v4 + MD-ENC-V1**；我们的定制版基于 `develop`，使用 **manifest v5 + MD-ENC-V2**。因此切换顺序很重要：

1. 手机打开官方版，完成一次同步，确认云端是最新的。
2. 安装 **Moodiary 定制版 APK**（包名 `cn.yooss.moodiary.alpha`，与官方版 `cn.yooss.moodiary` **不同，可同时安装**，不会覆盖官方数据）。
3. 在定制版里配置同一个 WebDAV 地址/账号/密码，以及同一个同步加密口令，先同步一次。
   - 如果原云端使用旧的 v1 加密，定制版会提示把同步加密升级到新版；按提示确认完成（这是一次性的）。
   - 完成后云端是 v5 / V2，定制版即可正常使用。
4. **这时再去启动 NAS 服务**（或启动后它会在下一轮自动识别到已升级的云端）。
5. 以后只用定制版同步这个 WebDAV 目录。旧官方 v2.10.1 无法读取 v5 清单（会报版本错误），不要再拿它和定制版同时同步同一个目录。

> 如果你不记得有没有开启同步加密：先留空 `MOODIARY_SYNC_PASSPHRASE` 启动，查看 `GET /api/v1/info` 里 `sync.phase / sync.message`。提示需要口令就填上并重启容器即可。**口令、WebDAV 密码、API token 都只放在 NAS 的 `.env` 里，不需要发给任何人。**

## 飞牛 NAS 部署

### 方式 A：Docker Compose（推荐）

镜像由 GitHub Actions 构建：`ghcr.io/xcvg661/moodiary-nas:latest`。

1. 在飞牛文件管理里新建目录，例如 `/vol1/1000/docker/moodiary-nas/`。
2. 把本目录的 [`docker-compose.yml`](docker-compose.yml) 和 [`.env.example`](.env.example) 拷进去，把 `.env.example` 改名为 `.env` 并填写：

   ```dotenv
   MOODIARY_PORT=8787
   MOODIARY_MCP_PORT=8765

   # 生成：openssl rand -hex 24
   MOODIARY_API_TOKEN=请替换为很长的随机字符串

   MOODIARY_WEBDAV_URL=https://你的飞牛地址:端口/你的webdav路径/
   MOODIARY_WEBDAV_USERNAME=你的WebDAV用户名
   MOODIARY_WEBDAV_PASSWORD=你的WebDAV密码
   # 手机端开启了同步加密才填；未开启留空
   MOODIARY_SYNC_PASSPHRASE=

   # 仅通过局域网 IP 访问时可不填下面这些；走反向代理域名时再填
   # MOODIARY_PUBLIC_URL=https://diary.example.com
   # MOODIARY_PUBLIC_HOSTS=diary.example.com
   # MOODIARY_ALLOWED_ORIGINS=https://diary.example.com
   ```

   - `MOODIARY_WEBDAV_URL` 填 App 同步页里那个**服务器地址**（不用自己加 `moodiary/`，服务端会自动使用同目录）。
   - 同步协议要求 WebDAV 支持基本 WebDAV 方法（飞牛自带 WebDAV 可以）；启用了 HTTPS 请确保 NAS 信任该证书，否则把 URL 的 https 改 http 或给容器配证书。
3. 在飞牛的 Docker「Compose 项目」里选这个目录的 `docker-compose.yml` 启动（或在 SSH 里 `docker compose up -d`）。
4. 打开 `http://<NAS局域网IP>:8787/`，输入 `MOODIARY_API_TOKEN` 进入网页。

> 如果 `docker compose pull` 提示无权限读取镜像：GHCR 包默认可能是私有的。在 GitHub 的 Packages 页面把 `moodiary-nas` 设为 Public，或者在 NAS 上先 `docker login ghcr.io`（用户名 GitHub 用户名，密码用有 `read:packages` 权限的 token）。也可以从 GitHub Actions 的 Artifact 下载镜像 tar 后用 `docker load` 导入（见 Release）。

### 方式 B：自己构建镜像（可选）

需要 Flutter 3.50.1 + Rust 1.99.1 + Linux 桌面构建依赖（见 [`.github/workflows/custom-server.yml`](../.github/workflows/custom-server.yml)）。

```bash
flutter pub get
cd server
flutter build linux --release --target lib/main.dart
docker build -t moodiary-nas .
```

### 数据与备份

`./data` 会挂载为容器 `/data`，包含：

- `app/database/moodiary.db`：本机 SQLite（会与 WebDAV 双向同步）
- `secure.json`：WebDAV 账号密码与同步 DEK（文件权限 600）
- `kv.json` / `idempotency.json`：同步运行状态和幂等记录

请把整个 `data` 目录视为隐私数据定期备份；不要把 `.env`、`secure.json` 上传到公开仓库。

### 反向代理 / 外网访问

- 觉得不安全就不要把 8787/8765 直接暴露到公网。在飞牛「反向代理」里用 HTTPS 域名转发到 `127.0.0.1:8787`（网页/REST）和 `127.0.0.1:8765`（MCP），并**保留原始 Host 头**。
- 然后设置 `MOODIARY_PUBLIC_HOSTS=你的域名`（MCP 的 Host 白名单；REST 没有 Host 限制）。如果要从浏览器直接调用 MCP（多数 CLI Agent 不需要），加 `MOODIARY_ALLOWED_ORIGINS=https://你的域名`。
- 如果想用网页里生成的 Markdown 链接，设置 `MOODIARY_PUBLIC_URL=https://你的域名`，`/api/v1/guide` 里的示例地址会用它。
- 容器内是局域网明文 HTTP，TLS 由飞牛反代终止。

## 接入 DSH / Hermes 等 Agent

### 方式 1：MCP（推荐，Agent 原生支持 Streamable HTTP 时）

- URL：`http://<NAS局域网IP>:8765/mcp`
- 认证：`Authorization: Bearer <MOODIARY_API_TOKEN>`
- 传输：Streamable HTTP（有状态或无状态均可；官方 `mcp_dart` 实现）
- 常用工具：`create_diary`（默认 Markdown 自动转富文本）、`update_diary`（`append`/`prepend` 只追加不改原文）、`search_diaries`、`get_diary`、`get_random_diary`、`list_tags`、`list_categories`、`get_stats`、媒体相关工具等。完整列表见 `GET /api/v1/info` 的 `tools`。

DSH 的 MCP 客户端（`@deepseek-ai/dsh-mcp-client`，`transport: streamable-http`）配置示例（`cordis.patch.yml`，插入到一个私有 bundle 里）：

```yaml
- insert:
    - id: moodiary-mcp
      name: '@deepseek-ai/dsh-mcp-client'
      config:
        serverName: moodiary
        transport: streamable-http
        url: http://192.168.x.x:8765/mcp
        failOnStartupError: true
        # 如果当前版本的 mcp-client 支持自定义请求头，在此添加：
        # headers:
        #   Authorization: 'Bearer <MOODIARY_API_TOKEN>'
```

> 不同 DSH / Hermes 版本的 MCP 配置字段名略有差异（`headers` / `env` 等）。把「URL + `Authorization: Bearer <token>` 请求头」填进对应的 MCP HTTP 服务器配置即可。连接成功后，Agent 的工具列表里会出现 `mcp__moodiary__create_diary`、`mcp__moodiary__search_diaries` 等。

### 方式 2：REST（最通用，任何会 `curl` 的 Agent 都能用）

对 Agent 说：

> 这是我在 NAS 上的日记服务。先执行：
> `curl -s -H "Authorization: Bearer $MOODIARY_TOKEN" http://192.168.x.x:8787/api/v1/guide`
> 阅读返回的使用说明，然后按里面的接口帮我写日记 / 搜索日记。token 从环境变量 `MOODIARY_TOKEN` 取。

`GET /api/v1/guide` 会返回完整的中文接口说明（搜索、读全文、新建、追加、随机回顾、错误处理），Agent 读完即可自主调用。常用示例：

```bash
BASE=http://192.168.x.x:8787
AUTH="Authorization: Bearer $MOODIARY_TOKEN"

# 搜索
curl -s -H "$AUTH" "$BASE/api/v1/diaries?query=跑步&limit=10"

# 读全文（Markdown）
curl -s -H "$AUTH" "$BASE/api/v1/diaries/<id>?contentFormat=markdown"

# 新建（建议带 Idempotency-Key，重试不会重复写）
curl -s -X POST "$BASE/api/v1/diaries" \
  -H "$AUTH" -H 'Content-Type: application/json' -H 'Idempotency-Key: summary-2026-12-31' \
  -d '{"markdown":"# 2026-12-31 总结\n\n今天……","mood":"good","tags":["AI总结"]}'

# 追加到某篇已有日记末尾
curl -s -X POST "$BASE/api/v1/diaries/<id>/append" \
  -H "$AUTH" -H 'Content-Type: application/json' \
  -d '{"markdown":"\n---\n\n## 晚间总结\n……"}'

# 随机抽一篇旧日记
curl -s -H "$AUTH" "$BASE/api/v1/diaries/random?olderThanDays=365"
```

完整 REST 摘要：

| 方法与路径 | 说明 |
|---|---|
| `GET /health` | 无需鉴权的存活检查 |
| `GET /api/v1/info` | 同步状态、MCP 状态、工具列表 |
| `GET /api/v1/guide` | 给 AI 的 Markdown 使用指南 |
| `GET /api/v1/diaries` | `query,limit,offset,startDate,endDate,tag,mood,categoryId,sort,mode,excerpt` |
| `POST /api/v1/diaries` | 新建（单个或 `items` 批量）；支持 `Idempotency-Key` 或 `requestId` |
| `GET /api/v1/diaries/{id}` | 读全文（`contentFormat=markdown|text|document`） |
| `PATCH /api/v1/diaries/{id}` | 修改字段 / `append` / `prepend` / 全文 `content` |
| `POST /api/v1/diaries/{id}/append` | 追加 Markdown |
| `DELETE /api/v1/diaries/{id}` | 移入回收站（彻底删除只能在 App 里做） |
| `GET /api/v1/diaries/random` | 随机一篇：`excludeIds`、`olderThanDays`、`onThisDay` |
| `GET /api/v1/tags` / `categories` / `stats` | 标签 / 分类 / 统计 |
| `POST /api/v1/sync` | 立即执行一次“先拉取再推送”的 WebDAV 同步 |
| `POST /api/v1/tools/{name}` | 用通用 JSON 调任意 MCP 工具（高级用法） |

写入成功响应里带 `sync` 字段：`sync.ok=true` 表示已经推送到 WebDAV；若暂时 `false`（例如 WebDAV 暂时不可达），日记仍已落在 NAS SQLite，会在下一轮 30 秒定时同步重试，不会丢。

### 让 Agent 定时写总结

本服务按要求**不包含内部 LLM 调度器**。让你的 Agent（Hermes / DSH 的定时任务/计划任务）在触发时：

1. 调 `GET /api/v1/diaries?startDate=今天&endDate=今天` 或 MCP `search_diaries` 获取当天日记；
2. 自己生成总结；
3. 调 `POST /api/v1/diaries` 新建总结，或 `POST /api/v1/diaries/<id>/append` 追加到当天日记；
4. 用固定的 `Idempotency-Key`（如 `daily-summary-YYYY-MM-DD`）避免重试重复。

这样总结由你的 Agent 管，而写入、加密、同步由本服务负责。

## 随机回顾

- **网页**：打开首页即见「随机回顾」大卡片；「🎲 换一篇」会排除本次已看过的 id，看过一轮会自动重置；可勾「往年今日」「只看一年前」。
- **Agent / API**：MCP 工具 `get_random_diary`（参数 `excludeIds`、`olderThanDays`、`onThisDay`）或 REST `GET /api/v1/diaries/random`。
- **手机 App**：安装定制版 APK 后，在「我的 → 回顾」分组里点「随机回顾」；页面里可以「换一篇」「查看原文」。

## 同步状态与排查

`GET /api/v1/info` 的 `sync` 字段示例：

```json
{"enabled":true,"configured":true,"ready":true,"phase":"ready","encrypted":true,
 "intervalSeconds":30,"lastSuccessAt":"2026-12-31T08:30:00.000Z","message":null}
```

- `phase=blocked`，message 提到 `MOODIARY_SYNC_PASSPHRASE`：云端已加密，在 `.env` 填入口令并重启。
- `phase=blocked`，message 提到 `legacy (v1 … v4)`：先用定制版手机 App 完成一次同步/加密升级（见上文），服务下一轮会自动恢复，不用重启也可。
- `phase=error`：查看 `docker logs moodiary-nas`；通常是 WebDAV 地址/账号错误或网络不通。
- 不要同时运行两个指向同一个 `/data` 的容器，也不要让别的程序手改那个 WebDAV 的 `moodiary/manifest.json`。
- 服务端没有桌面端本地向量索引，因此 `search_diaries` 的 `mode=auto` 会退化为**关键词全文搜索**（中文 + 拼音），返回 `semanticAvailable:false`；对日记搜索足够用。

## 安全提醒

- 访问令牌（`MOODIARY_API_TOKEN`）同时保护有写权限的 REST 与 MCP。务必使用长随机值，不要在聊天、日志、截图里泄露；怀疑泄露就改 `.env` 后重启容器。
- 局域网直连是明文 HTTP（与原版 App 的 LAN MCP 相同）；离开可信局域网请走飞牛 HTTPS 反向代理。
- `.env`、`data/secure.json` 含 WebDAV 密码与同步密钥，只保存在 NAS 本地。
- 手机安装定制版之后，官方版的旧协议客户端不要再同步同一个 WebDAV 目录，以免协议冲突。

## 关键源码位置

- `server/lib/src/runtime.dart`：无头启动（自定义 KV/SecureKV、数据库、Repository、ProviderContainer）
- `server/lib/src/sync_coordinator.dart`：官方 `IncrementalSyncEngine` 调度、同步锁、口令解锁
- `server/lib/src/api_server.dart`：REST 路由、鉴权、静态网页、MCP 端口
- `server/assets/web/`：无依赖的单页 Web UI（随机回顾 / 搜索 / 写作 / 同步）
- `packages/feature/moodiary_sync/lib/server.dart`、`packages/feature/moodiary_mcp/lib/server.dart`：给无头服务用的公开导出
- `.github/workflows/custom-server.yml`、`.github/workflows/custom-apk.yml`：Ubuntu 测试、Docker 镜像、定制 APK 自动构建

## 许可证

AGPL-3.0，与原仓库一致。基于 ZhuJHua/moodiary 修改；源码、修改和构建脚本均在本 Fork 公开。
