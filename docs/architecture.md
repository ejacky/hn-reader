# HN Reader 技术架构说明

> 目标：不读完全部代码，也能回答五个问题——**请求从哪来、到哪去、数据存哪、为什么这么设计、出问题先看哪里**。
> 适用版本：v1.3.4（2026-12-17 发布；云服务仍为 1.3.2）。代码变更后请同步本文，并在 `docs/releases/` 记录当次变化。

---

## 0. 一分钟版本

HN Reader 由三部分组成：**Chrome 扩展**、**Go 后端**、**一个 LLM**。

后端是同一套代码的两种形态：

- **云模式**：Postgres，公众服务，匿名账户 + 月度配额；
- **本地模式**：SQLite，单机自用，无账户、无限流（单用户信任本机）。

扩展只做三件事：在 HN 页面上注入入口、把用户动作变成 JSON 请求、把结果渲染回页面。配置、鉴权、配额、缓存、画像、错误处理全在后端。

通信是**纯 HTTP + JSON，无 WebSocket、无推送**。唯一的"异步"是预加载队列，扩展靠轮询 `preload-status` 拿结果。

关键数字：免费 **50 次/月**；单篇摘要输入上限 **10 KB**；LLM 并发 **4**、日预算 **2000** 次、超时 **90 秒**；预加载队列 **200**、每用户挂起上限 **20**。

---

## 1. 源码地图

| 路径 | 是什么 | 什么时候看 |
|---|---|---|
| `extension/manifest.json` | MV3 清单：权限、注入点、版本号 | 加页面入口、改权限、发版 |
| `extension/background.js` | 唯一的网络出口：路由 action → API、自动建号、401 重试 | 加接口、排查"请求没发出去" |
| `extension/content-list.js` | 列表页：`[summary]` 按钮、高亮、预加载、引导浮层 | 改列表页交互 |
| `extension/content-item.js` | 详情页：评论摘要、fave 信号采集 | 改详情页交互 |
| `extension/popup.js` / `popup.html` | 设置、配额、导出/删除 | 改设置或账户功能 |
| `extension/config.js` / `i18n.js` | 模式与地址解析、i18n 加载 | 改存储键、语言 |
| `server/cmd/hn-reader/` | 本地入口：SQLite、后台运行（旧 Windows 服务入口仅留给迁移） | 本地发行 |
| `server/cmd/hn-reader-cloud/` | 云入口：Postgres、CORS、body 限制 | 云部署 |
| `server/internal/api/` | 路由、Handler、限流、鉴权、画像与匹配 | 加接口、排查 4xx/5xx |
| `server/internal/summarizer/` | LLM 调用、重试阶梯、预算与并发 | 改 prompt、排查摘要质量 |
| `server/internal/fetcher/` | HN Firebase 拉取、正文抽取、SSRF 防护 | 抓取失败、安全 |
| `server/internal/preloader/` | 后台队列、singleflight、配额退款 | 预加载不生效 |
| `server/internal/storage/` | 接口 + SQLite / Postgres 两实现 | 改表、改查询 |
| `server/internal/site/` | 内嵌落地页（`static/`） | 改官网文案 |
| `deploy/h43/` | 生产 compose / Caddy 片段 / Dockerfile | 部署、改环境变量 |
| `deploy/h43-test/` | staging（同机不同项目） | 上线前验证 |
| `.github/workflows/` | 测试、镜像、staging、发版、关 issue | CI 变红 |

---

## 2. 系统全景

### 云模式（生产）

```
┌─────────────────────────────┐
│ Chrome（MV3 扩展）           │
│  content-list/item.js        │
│  background.js（唯一出口）    │
│  popup.js                    │
└──────────────┬──────────────┘
               │ HTTPS + JSON，Authorization: Bearer <api_key>
               ▼
┌─────────────────────────────┐
│ Caddy（edge 网络，终止 TLS）  │  hn-reader.whoareyou.ren
└──────────────┬──────────────┘
               │ reverse_proxy hn-reader-server:8080
               ▼
┌─────────────────────────────┐        ┌──────────────────┐
│ hn-reader-cloud（Go/Gin）    │───────▶│ PostgreSQL 16     │
│  路由 / 限流 / 配额 / 缓存    │        │ hn-reader-db     │
└──────┬───────────────┬──────┘        └──────────────────┘
       │               │
       ▼               ▼
 HN Firebase API   LLM（OpenAI 兼容）
```

### 本地模式

```
Chrome 扩展 ──HTTP──▶ hn-reader.exe（Gin，:8080）──▶ 本地 SQLite
                            │
                            ├──▶ HN Firebase API
                            └──▶ LLM（用户自己的 Key）
```

两套形态**共用** `server/internal/api` 以下的全部逻辑，差异只在两个文件（`auth_local.go` / `auth_cloud.go`）和存储实现的选择。

---

## 3. 两种模式对比

| 维度 | 云模式 | 本地模式 |
|---|---|---|
| 入口 | `cmd/hn-reader-cloud`，**必须 `-tags cloud`** | `cmd/hn-reader`，per-user 安装；`-background` 后台运行（HKCU Run 自启）。`-install` / `-run-service` 仅保留给旧的 Windows 服务版 |
| 存储 | PostgreSQL（多租户，`user_id` 外键） | SQLite（单用户，无 `user_id`），位于 `%LOCALAPPDATA%\HN Reader\hn-reader.db` |
| 鉴权 | `Authorization: Bearer <api_key>`，对应 `users.api_key` | 无；`getUserID` 恒为 `""` |
| 配额 | 50 次/月，按用户 | 无 |
| 限流 | 有（IP + 用户两级） | 全部跳过 |
| 配置来源 | 环境变量（`.env` / compose） | `.env`，按数据目录 → exe 目录 → `./.env` → `server/.env` → `~/.hn-reader/.env` 顺序找；`HN_READER_DATA_DIR` 覆盖数据目录 |
| 日志 | stdout（Docker json-file 10m×3） | 前台写 stdout；`-background` / `-run-service` 写数据目录 `hn-reader.log` |
| 数据导出 | `GET /api/account/export` | **不支持**（`ErrNotSupported`） |

⚠️ **构建标签陷阱**：`auth_local.go` 是 `//go:build !cloud`，`auth_cloud.go` 是 `//go:build cloud`。不带 tag 构建云入口会静默链接"空鉴权"——任何人无需 token 即可调用。CI 专门有一条检查会让这种构建失败（[cloud-server.yml:57](.github/workflows/cloud-server.yml#L57)）。

---

## 4. 组件详解

### 4.1 扩展

- **注入范围**：`https://news.ycombinator.com/*`，`document_end`，三个脚本按 `i18n.js → content-list.js → content-item.js` 顺序加载。
- **权限**：只有 `storage`。`host_permissions` 是 HN 与生产云域名；本地模式靠服务端 CORS（`Access-Control-Allow-Origin: *`）放行。
- **唯一网络出口**是 `background.js` 的 `apiRequest()`：负责端口地址解析（cloud/local）、token 注入、20 秒超时、401 自动重建匿名账户并**重试一次**。

消息协议（content/popup → background）：

| action | 对应后端 |
|---|---|
| `summarizeArticle` | `POST /api/summarize/article` |
| `summarizeComment` | `POST /api/summarize/comment` |
| `sendSignal` | `POST /api/signal` |
| `batchMatch` | `POST /api/match/batch` |
| `preloadArticles` / `preloadStatus` | `POST /api/summarize/article/preload`、`GET .../preload-status` |
| `getConfig` / `setConfig` | 本地 `chrome.storage` |
| `ensureCloudToken` | `POST /auth/anonymous` |
| `probeConnection` | `GET /health`（3 秒超时，匿名、不带 Authorization、`cache: no-store`；非 2xx 视为未连接） |

存储键（`chrome.storage.local`）：`hn_reader_mode`、`hn_reader_cloud_token`、`hn_reader_cloud_url`（staging 覆盖）、`hn_reader_server_url`、`hn_reader_language`、`hn_reader_ui_language`、`hn_reader_language_open`、`hn_reader_auto_preload`、`hn_reader_cloud_auto_auth_failed`。

建号策略：首次调用任一接口时自动 `POST /auth/anonymous`；失败写冷却时间戳，**60 秒内不重试**，避免被限流打成死循环。

本地模式的版本可见性：popup 在本地模式、连接成功时显示本地服务版本；扩展比服务端新时给出 `releases/latest` 下载入口（1.3.4 起）。

云端环境可见性：`config.js` 的 `classifyCloudEnvironment(baseUrl, serverEnv)` 以地址 origin 为官方身份锚点（`https://hn-reader.whoareyou.ren` 正式、`https://test.hn-reader.whoareyou.ren` 测试，须 https/无凭据/默认端口/根路径）；`/health.env` 只作运行证据：缺失（旧服务端）按地址兜底，矛盾显示“环境标识不一致”，官方地址 + 未知值显示“未知环境”，其他地址显示“自定义云端”。popup 连接条与欢迎页共用 `env-badge.js` 的 `renderEnvironmentBadge`；**官方正式环境（env=production 或旧服务端无 env）与 local 模式都不显示徽章**——正式是默认状态，不常驻“Production”标签；只有 staging（橙色“测试环境”，title 说明数据可能清空）、custom、unknown、mismatch 才显示。Caddy 的 `X-Env: staging` 头只作边缘标记（扩展无 test 域 host permission、CORS 未暴露该头，不读它）。

### 4.2 HTTP 层

启动流程（云）：`config.LoadCloud()` → `storage.NewPostgres()`（启动即迁移）→ `api.NewCloud()` → `RegisterRoutes` → `site.Register(r, server.Environment())`（落地页）→ 监听 `:8080`。

中间件顺序：`gin.Logger` → `gin.Recovery` → `CORS(*)` → `bodyLimit(256KB)` → `authMiddleware` → `apiLimit` → 各端点限流。

服务端超时：读头 5s、读 15s、写 150s、空闲 60s（写超时留足 LLM 的 90 秒）。

### 4.3 路由全表

| 方法 | 路径 | 限流 | 说明 |
|---|---|---|---|
| GET | `/health` | — | `{status, version, commit, db, env}`，DB 不通返回 503（同样带 env）；`version` 来自 tag（tag 构建 `X.Y.Z`，main 构建 `<last tag>+<sha7>`），`commit` 是 40 位提交 sha，`env` 是运行时环境：cloud 读 `APP_ENV`（默认 `production`，未知值→`unknown`），local 恒为 `local`——**不是** ldflags（promote 会把 staging 同一二进制复制到生产）；version/commit 在发布后两个环境可能相同，不能用来区分环境 |
| POST | `/auth/anonymous` | 5/时、20/天（按 IP） | 建匿名用户，返回 `token` |
| GET | `/auth/me` | — | 当前用户与配额 |
| POST | `/api/summarize/article` | 20/分 | 文章摘要（三级缓存） |
| POST | `/api/summarize/comment` | 20/分 | 评论摘要 |
| POST | `/api/summarize/article/preload` | 10/分 | 批量入队，单次 ≤20 |
| GET | `/api/summarize/article/preload-status` | — | 返回 `ready_ids` |
| POST | `/api/signal` | 120/分 | 行为信号，append-only |
| GET | `/api/signal/stats` | — | 旧版扩展兼容的只读计数（新扩展已移除 Stats 面板，不再调用；保留给商店旧版本） |
| GET | `/api/preference/profile` | — | 画像（topics） |
| POST | `/api/match/batch` | — | 标题匹配，单次 ≤100 |
| GET | `/api/recommendations` | — | 旧版扩展兼容的 Top stories 关键词过滤推荐（新扩展已移除 popup Recommendations，不再调用） |
| GET | `/api/account/export` | 5/分 | 导出 JSON（仅云） |
| DELETE | `/api/account` | 5/分 | 删号，级联删数据（仅云） |
| GET | `/`、`/assets/*`、`/favicon.ico` | — | 内嵌落地页 |

`/api` 分组全部要求鉴权（云模式）；本地模式鉴权是空实现。

### 4.4 摘要器（`internal/summarizer`）

- **无可用正文**：正文为空、或去掉标题（含重复标题/站点后缀）后剩余实质文字不足 40 个字母/数字时返回 `ErrNoContent`，**不再用标题冒充正文调用 LLM**。`POST /api/summarize/article` 返回 422 `content_unavailable`（不扣配额、不写用户缓存与全局缓存）；预加载路径同样退款且不写缓存。扩展对 `content_unavailable` 显示 `[无正文]` 和“未生成摘要，也未扣除额度”的提示。
- **输入截断**：文章正文 10 KB、评论 3 KB（按字节切）。
- **Prompt**：要求输出 `Summary: ...` + `Key Points: - ...`，语言由 `lang` 决定（`zh`/`en`）。
- **解析**：容忍 JSON 对象、Markdown 标题、中英文标签（`摘要/要点/关键点`）、有序/无序列表；全失败时退化为原文。
- **重试阶梯**（最多 6 次请求）：
  - 429 / 5xx：退避 500ms，只重试 **1** 次；
  - 空内容且 `finish_reason=length`：输出预算翻倍（上限 8000），针对推理模型把预算耗尽的情况；
  - 其他空内容：同预算重试 **1** 次；
  - 剩余日预算 < 20 时放弃重试，把额度留给别的请求。
- **成本闸门**：每天首次调用按 UTC 日期重置计数；并发用信号量（默认 4），等不到槽位 30 秒后返回 `ErrBusy`。
- `reasoning_effort`：云默认 `none`（摘要不需要思维链，省 token 且避免空内容），本地默认不传；设成 `off` 则完全省略该字段。

### 4.5 抓取器（`internal/fetcher`）

- **HN 元数据**：`FetchStory(hnID)` 拿权威 `title`/`url`，进程内缓存 5 分钟；`FetchHNTopStories` 只供旧版扩展兼容的推荐端点使用（新 popup 不再调用）。
- **自帖正文**：`FetchStory` 也读取 HN item 的 `text`（Ask HN / 文本帖，HTML 片段转纯文本）；文章抓取失败或没有 URL 时可用它作为正文，仍无可用正文则走 422 `content_unavailable`。
- **正文抽取**：优先 `article, main, .post, .entry, [role=main]`，取不到再退 `p, h1-h4, li`；响应上限 12 MiB、只收 `text/html|text/plain`，结果截 12 KB。上限按 live blog 留足（CNN 6.9 MB 页面正文在 2.4 MB 之后）；读取时多读 1 字节判断**截断/超限直接报错**，不再把半截 DOM 的导航/反馈当作正文送审。
- **纯文本归档**：两档都没抽到东西（或只抽到标题 + 导航）时，若某个 `<pre>` 块超过 200 字符且比已抽到的文本更长，就把它当作正文——Mailman/pipermail、LKML 一类邮件列表归档把邮件正文放在 `<pre>` 里。
- **SSRF 防护（两层）**：
  1. `ValidateURL`：校验 scheme/端口，解析 DNS 后拒绝回环、私网、链路本地、保留地址；
  2. `safeDialContext`：真正建连时再校一次解析结果，防 DNS rebinding。
- 被拦截的错误转成 HTTP 400 `invalid_url`。

### 4.6 预加载器（`internal/preloader`）

设计目标：用户翻列表页时，后台把可能点开的文章摘要先做好，点开即秒出。

- **队列**：全局 200，3 个 worker；每用户挂起上限 20，单请求最多 20 篇。
- **去重**：`singleflight` 按 `hnID|lang` 合并并发请求——两个用户同时预加载同一篇，只调一次 LLM。
- **流程**：用户缓存 → 全局缓存（命中则复制到用户表并**退配额**）→ `FetchStory` → 抓正文 → LLM → 写全局（仅 canonical）→ 写用户。
- **配额**：入口处预扣 1 次；命中缓存、抓取失败、LLM 失败、队列拒绝都会退款。
- **状态**：`pending` 是**进程内 map**，重启即丢；扩展靠超时把 stale 任务收敛为失败（`expirePendingPreloads`）。

### 4.7 存储层

`storage.Repository` 是唯一抽象，SQLite 与 Postgres 各实现一份；方法不适用时返回 `ErrNotSupported`（例如本地模式的导出）。

细节见 [第 6 节](#6-数据模型)。

### 4.8 画像与匹配

- `buildProfile()`：取最近 **100** 条信号，从 `context.title` 里用固定关键词表抽取主题，按信号 `strength` 累加权重，取前 20 个词作为 `topics`。
- `match/batch`：标题做**子串包含**匹配，命中 1 个 → `medium`，2 个及以上 → `high`；返回 `match_tags` 与 `match_reason`。
- 扩展据此给列表项加橙色边框。
- **当前局限**（重要，别当成"语义匹配"）：
  - `topicFreq` 从未排序，`topTopics` 取的是 **map 随机顺序**的前 20 个；
  - `tech_stacks` / `authors` 恒为空数组，所以只有 `topics` 生效；
  - 只匹配标题、纯子串、关键词表写死（英文技术词）；
  - 没有用户画像就返回空匹配，属正常。

### 4.9 落地页

`internal/site` 把 `static/` 通过 `go:embed` 打进云二进制，只注册 `/`、`/assets/*`、`/favicon.ico`。改文案需要重新构建镜像——这是刻意的取舍：Caddy 只认容器名，不必改边缘配置。

---

## 5. 关键数据流

### 5.1 首次安装 → 第一次摘要

```
装扩展 → 打开 HN → content-list 注入 [summary]
      → 点击 → background.apiRequest()
      → 无 token → POST /auth/anonymous → 存 token
      → POST /api/summarize/article
      → 后端三级缓存全 miss → 抓正文 → LLM → 存库
      → 返回摘要 → 渲染卡片
```

### 5.2 点 `[summary]` 的三级缓存

```
① 用户缓存 GetArticle(user, hn, lang)  ── 命中 → 直接返回，不扣配额
② 全局缓存 GetGlobalArticle(hn, lang)  ── 命中 → 复制到用户表，不扣配额
③ 都没有 → 校验 URL → 抓正文 → 扣配额 → LLM
                                   ├─ 成功 → 写用户表（canonical 时也写全局表）
                                   └─ 失败 → 退配额 → 返回 service_busy / llm_unavailable
```

### 5.3 预加载

```
列表页可见项 → POST /preload（单次 ≤20）
  → 逐篇：用户缓存/全局缓存命中则跳过并退款
  → 其余预扣配额后入队（队列满/超每用户上限 → 退款 + 状态 skipped）
  → worker：全局缓存 → FetchStory → singleflight → 抓正文 → LLM → 落库
  → 扩展轮询 preload-status 拿 ready_ids，逐步替换按钮状态
```

### 5.4 信号 → 高亮

```
点击文章/评论、摘要渲染、点收藏
  → sendSignal（fire-and-forget，失败只打 console）
  → POST /api/signal → user_signals
  → 下次列表页：POST /api/match/batch（标题 + 最近 100 条信号算出的 topics）
  → 命中 → 加橙色边框
```

### 5.5 配额生命周期

```
GET /auth/me 或任何 ReserveQuota → 若 quota_reset_at 早于本月 1 号：quota_used=0, reset_at=now
摘要/预加载开始 → ReserveQuota(+1)（原子，超限返回 429 quota_exceeded）
LLM 或抓取失败 → ReleaseQuota(-1)
成功 → 保持扣减
```

---

## 6. 数据模型

### 本地（SQLite，3 张表）

| 表 | 关键列 | 身份约束 |
|---|---|---|
| `articles` | `hn_id, url, title, fetched_content, summary, key_points, lang, created_at, updated_at` | `UNIQUE(hn_id, lang)` |
| `comments` | `hn_id, article_id, author, raw_text, summary, lang, created_at` | `UNIQUE(hn_id, lang)` |
| `user_signals` | `target_type, target_id, signal_type, strength, context, created_at` | 无（append-only） |

`fetched_content`、`raw_text` **只存在于本地**，云模式不落原始正文。

### 云（PostgreSQL，5 张表）

| 表 | 关键列 | 身份约束 |
|---|---|---|
| `users` | `id UUID, email, api_key UNIQUE, plan, quota_used, quota_limit, quota_reset_at, created_at` | — |
| `articles` | `id UUID, user_id FK CASCADE, hn_id, url, title, summary, key_points JSONB, lang` | `UNIQUE(user_id, hn_id, lang)` |
| `comments` | 同上 + `author, article_id` | `UNIQUE(user_id, hn_id, lang)` |
| `user_signals` | `id UUID, user_id FK CASCADE, target_type, target_id, signal_type, strength, context JSONB` | 无 |
| `global_articles` | `hn_id, lang, url, title, summary, key_points, created_at, updated_at` | `PRIMARY KEY(hn_id, lang)` |

### 写入时机

| 表 | 什么时候写 |
|---|---|
| `users` | 匿名注册 INSERT；每次摘要/预加载 `+1`；失败 `-1`；**读配额时可能跨月归零**；删号 DELETE |
| `articles` | 缓存命中复制、LLM 成功、预加载完成；upsert |
| `global_articles` | 仅当 `FetchStory` 成功（canonical）且刚生成完；缓存命中不写 |
| `comments` | `POST /api/summarize/comment` 成功后 |
| `user_signals` | `POST /api/signal`，只增不改 |

### 迁移策略

没有版本号、没有 migration 文件。启动时执行一遍 `CREATE TABLE IF NOT EXISTS`；改列要靠手写"探测列是否存在 → 建新表 → 拷数据 → 改名"（`migrateArticlesLang` / `migrateCommentsLang`）。加表只需往 `migrate()` 追加语句。

---

## 7. 配置项

### 云模式

| 变量 | 默认 | 作用 |
|---|---|---|
| `PORT` | `8080` | 监听端口 |
| `DATABASE_URL` | **必填** | Postgres DSN，缺失直接退出 |
| `LLM_BASE_URL` | `https://api.openai.com/v1` | OpenAI 兼容端点 |
| `LLM_API_KEY` | **必填** | 缺失直接退出 |
| `LLM_MODEL` | `gpt-4o-mini` | 生产 compose 覆盖为 `deepseek-v4-pro` |
| `LLM_DAILY_BUDGET` | `2000` | 每进程每日 LLM 调用上限 |
| `LLM_MAX_CONCURRENCY` | `4` | 同时进行的 LLM 调用 |
| `LLM_TIMEOUT_SECONDS` | `90` | 单次调用超时 |
| `LLM_MAX_OUTPUT_TOKENS` | `1500` | 首轮输出预算 |
| `LLM_REASONING_EFFORT` | `none` | `off` 表示不传该字段 |
| `FREE_QUOTA_LIMIT` | `50` | 每月免费额度 |
| `MAX_BODY_BYTES` | `262144` | 请求体上限（Caddy 也是 256KB） |
| `TRUSTED_PROXIES` | `127.0.0.1,172.16.0.0/12` | 取真实 IP 用 |
| `SIGNUP_RATE_PER_HOUR` / `_PER_DAY` | `5` / `20` | 按 IP 建号限流 |
| `API_RATE_PER_MIN` | `120` | 每用户总限流 |
| `SUMMARIZE_RATE_PER_MIN` | `20` | 摘要限流 |
| `PRELOAD_RATE_PER_MIN` | `10` | 预加载限流 |
| `PRELOAD_MAX_PER_REQUEST` | `20` | 单次预加载条目 |
| `PRELOAD_MAX_PENDING_PER_USER` | `20` | 每用户挂起任务 |
| `PRELOAD_QUEUE_SIZE` | `200` | 全局队列长度 |
| `HN_BASE_URL` | `https://hacker-news.firebaseio.com/v0` | HN API（测试用） |

### 本地模式

`PORT`、`LLM_BASE_URL`、`LLM_API_KEY`、`LLM_MODEL`、`LLM_REASONING_EFFORT`、`DB_PATH`（默认数据目录下 `hn-reader.db`；相对路径也相对数据目录）、`HN_READER_DATA_DIR`（覆盖数据目录；Windows 默认 `%LOCALAPPDATA%\HN Reader`，其他平台默认 exe 所在目录）。

---

## 8. 错误码与前端行为

| HTTP | `error` | 含义 | 扩展表现 |
|---|---|---|---|
| 400 | `invalid_json` / `invalid_request` / `invalid_context` | 参数不合法 | 控制台报错 |
| 400 | `invalid_hn_id` | HN id 不是 story | `[失败]` |
| 400 | `invalid_url` | SSRF 拦截或 scheme 不允许 | `[失败]` |
| 429 | `quota_exceeded` | 月度额度用完 | 按钮变红，提示 `quota_reset_at` |
| 429 | `rate_limited` | 触发限流 | 按 `Retry-After` 提示 |
| 503 | `service_busy` | LLM 并发满或日预算耗尽 | `[服务繁忙]`，5 秒后恢复文案 |
| 502 | `llm_unavailable` | LLM 鉴权/上游错误 | `[服务繁忙]` |
| 500 | `internal_error` | 服务端异常（看日志） | 通用失败 |
| 501 | `not_supported` | 本地模式调用了云专用接口 | — |
| 401 | — | token 失效 | 自动清 token、重建号、重试一次 |

---

## 9. 部署

### 生产（h43，`43.142.113.109`）

- 目录 `/root/hn-reader/`：`docker-compose.yml`、`Dockerfile`、交叉编译好的 `hn-reader-cloud`（`CGO_ENABLED=0 GOOS=linux GOARCH=amd64`，`-tags cloud`）、`.env`（600）。
- 两个容器：`hn-reader-server`（alpine，非 root uid 10001，HEALTHCHECK 打 `/health`）、`hn-reader-db`（postgres:16-alpine，固定 digest）。
- 网络：`internal`（server↔db）+ 外部 `edge`（Caddy 可达）。**服务不暴露公网**，`127.0.0.1:8082` 仅供本机 smoke/备份。
- 边缘：`deploy/h43/Caddyfile.site` 手工装到 `/root/edge/sites/hn-reader.caddy`，`caddy validate` 后 `caddy reload`；TLS 自动签发，HSTS 1 年，body 256KB。
- 数据：`pgdata` 卷；备份流程见 `deploy/h43/README.md`。

### staging（同机，独立项目）

`hn-reader-test` 项目，域名 `test.hn-reader.whoareyou.ren`，`127.0.0.1:8083`，IP 白名单，数据库可随时丢弃。push 到 `main` 或 `v*` tag 后触发两条线：① GitHub Actions 的 `deploy-staging.yml` 先跑两套 `go test` 与 `go vet`，通过后交叉编译 linux/amd64 云二进制（main：`-X main.version=<last tag>+<sha7> -X main.Commit=<full sha>`；tag：`main.version=X.Y.Z`）；上传前先发 256 KiB 测速片段，按 285 秒预算推算，速度不够则在约 20–30 秒内直接失败，**上传步骤本身上限 5 分钟**（runner→h43 实测 5 分钟约 3.9 MB，通常会超时）；② 工作站本地 git `pre-push` 钩子（`.githooks/pre-push`，需 `git config core.hooksPath .githooks`）只为**会触发 deploy-staging 的 push**启动 `scripts/staging-fallback.ps1`：`v*` tag 总是；`main` 只有净改动命中 `server/**`、`deploy/h43-test/**`、`deploy/h43/Dockerfile`、`.github/workflows/deploy-staging.yml` 才启动（diff 失败 fail-open，删除 ref 跳过），并传 `-RefName main|<tag>` / `-RefKind main|tag`。watcher 只认 `event=push && headSha==Commit && headBranch==RefName` 的 run；取消 run 后先等它 `completed`，且没有其他 queued/in_progress 的 deploy-staging run 才降级：在临时 `git worktree` 里构建同一 commit，把二进制与部署文件 `scp` 到唯一的 `.incoming/local-<ts>-<pid>/`，再调用该目录的 `deploy.sh`。Actions 也上传到唯一的 `.incoming/run-<id>-<attempt>/` 后调用同一脚本。`deploy.sh` 用 h43 已有的 `/usr/bin/flock` 对 `.deploy.lock` 加锁，锁内依次做：校验 sha256 → 检查 `/health`（status ok + commit 前缀 + **精确 version** + **`env=staging`** 相同才幂等跳过；`main` 还按客户端算的 `git rev-list --count` generation 跳过过期构建，**tag 构建不因较旧而跳过**，必须得到精确 `X.Y.Z`）→ 安装 incoming 文件 → `docker build` → 只重建 `web` → 健康门（commit + version + `env=staging`）→ 失败回滚（旧镜像没有 env 仍可回滚）。staging compose 显式设置 `APP_ENV: staging`；生产依赖默认 `production`（仓库模板也显式声明）。Actions、本机 watcher、其他 clone、手动运行因此共用同一把主机锁。本机 `.gotmp/staging-fallback.lock` 文件锁只做本地构建减负且争用时等待（有超时，不静默跳过）。h43 上不需要 git、裸仓库或 registry，只有原有的 SSH + Docker + `flock` + `/root/hn-reader-test`。

### 本地发行

`cmd/hn-reader` 交叉编译成 Windows 二进制（`-ldflags "-s -w -H windowsgui -X main.Version=<version>"`），NSIS 打成 `HNReader-Setup-<version>.exe`。

- **per-user 安装（1.3.4 起）**：程序在 `%LOCALAPPDATA%\Programs\HN Reader`，数据在 `%LOCALAPPDATA%\HN Reader`（`hn-reader.db`、`.env`、`hn-reader.log`、`backups\`）；安装器是 `RequestExecutionLevel user`，装完立即启动，登录自启靠 `HKCU\...\Run\HNReader` 调 `hn-reader.exe -background`。安装器不签名。
- **旧服务版迁移**：检测到 HKLM 卸载键或 `HNReader` 服务时，主安装器用 `ExecShell runas` 启动内嵌的 `legacy-cleanup.exe`（一次 UAC）：停服务、等进程退出、复制 db（含 WAL/SHM）与 `.env` 并校验，成功后才 `sc delete` 并删旧目录；失败写 `%TEMP%\hn-reader-migrate.log` 并尝试恢复旧服务，主安装器中止。
- **升级/卸载**：升级前自动备份到 `backups\`；卸载默认保留数据，`/DELETE_DATA=1` 才删除。
- **配置目录**：`LoadLocal` 的数据目录由 `HN_READER_DATA_DIR` 覆盖；Windows 默认 `%LOCALAPPDATA%\HN Reader`（回退 `%PROGRAMDATA%\HN Reader`），其他平台是 exe 所在目录。缺少新库时会把旧 exe 目录的库、`.env` 复制过来。

### 发版

推 `v*` tag → `deploy-staging` 以精确 tag 版本 `X.Y.Z` 重新部署 staging（不触发 `Release artifacts`）→ 在 GitHub 发布 Release（published）→ `release-artifacts.yml` 在 `windows-latest` 构建安装包 + `HNReader-extension-<v>.zip` + `SHA256SUMS` 上传 Release、构建推送打 tag 版本的云镜像 → `promote-production` job 通过 SSH 在 h43 上运行 `deploy/h43/promote.sh`：校验 staging `/health` 的 version/commit 等于 tag 且 `env=staging`，复制 staging 的 `hn-reader-cloud` 与 `Dockerfile` 到 `/root/hn-reader`（不复制 `.env`/compose/Caddy 等 staging 专属文件），构建 `hn-reader-cloud:<X.Y.Z>`、切换生产 compose image、只重建 `server`、健康门校验 `/health` version+commit+`env=production`（回滚旧镜像只要求 status ok，旧二进制没有 env），失败回滚旧镜像 → `mark-release` 把区间内 `Done #N` 的 issue 归入同名 milestone → 手工上传商店、等审核。

---

## 10. CI/CD

| workflow | 触发 | 做什么 |
|---|---|---|
| `cloud-server.yml` | server/deploy/docs/README 变更 | `go test ./...`（本地模式）、`go test -tags cloud ./...`、`go vet`、构建云二进制、**强制校验不带 tag 不能构建**、push 时推镜像到 GHCR |
| `extension-i18n.yml` | extension 变更 | `node scripts/check-i18n.mjs` 校验两套语言包 key 一致；`node scripts/check-cloud-env.mjs` 校验环境分类/徽章真值表；`node scripts/check-popup.mjs` 用 headless Chrome 校验 popup 版本行和环境徽章 |
| `installer-smoke.yml` | installer / 本地入口 / config / manifest 变更 | 在 `windows-latest` 跑 `scripts/installer-smoke.ps1` 的 `fresh` 与 `legacy` 两条路径 |
| `deploy-staging.yml` | `push` 到 main / `push` `v*` tag / 手动 dispatch | 测试 → 交叉编译 → 上传到 h43 唯一 `.incoming/run-<id>-<attempt>/`（上传步骤 5 分钟上限）→ `deploy.sh` 在主机 `flock` 内幂等/过期检查、部署 staging（健康门 commit+version+env=staging、失败回滚）；超时/失败后由本机 pre-push 钩子启动的 `scripts/staging-fallback.ps1` 按 ref 精确匹配 run、等活跃 run 结束后上传到 `.incoming/local-*` 并调用同一锁内 `deploy.sh` 降级 |
| `release-artifacts.yml` | GitHub Release `published`（及手动 dispatch）；**push tag 不触发** | package：安装包、扩展 zip、`SHA256SUMS` 上传 Release；cloud-image：打 tag 版本云镜像推 GHCR；promote-production：调 `deploy/h43/promote.sh` 把 staging 验证过的程序文件复制到生产并健康门/回滚；`mark-release` 归集 milestone（仅非 prerelease） |
| `close-issues.yml` | 被上面两个复用 | 检查绿后按 `Done #N` 关 issue |

**关闭规则**：只在提交信息里写 `Done #N`，并且等这次推送的检查全绿，CI 才会关。**禁止** `Closes`/`Fixes`/`Resolves`——GitHub 会在推送瞬间关闭，抢在测试前面。

---

## 11. 安全与隐私

- **SSRF**：两层防护（见 4.5），被拦截一律 400。
- **缓存投毒**：云模式只信 `FetchStory` 返回的 canonical `url/title` 写全局缓存；客户端传的 url 只在抓取时用，不进共享缓存。
- **密钥**：`LLM_API_KEY` 只存在于服务端环境变量；扩展不含任何模型 Key。
- **数据最小化**：云模式不存原始正文；只存摘要、信号、账户与配额。
- **CORS**：`*`。因为鉴权靠 Bearer token 且没有 Cookie，跨域放开不会带来 CSRF。
- **身份**：匿名 `api_key` 即身份，无过期、无刷新、无邮箱验证；删号后旧 token 立即失效。
- **日志**：所有错误走 `log.Printf`，含 hn_id 与用户 ID；不打印 token、不打印正文。

---

## 12. 已知局限与技术债

按"踩到的概率 × 影响"排序：

1. **画像不排序**：`buildProfile` 里 `topicFreq` 建好但从未 sort，`topTopics` 取 map 随机顺序的前 20 个 → 同样信号可能算出不同高亮。`tech_stacks`/`authors` 恒空，匹配只剩 topics。
2. **配额与缓存不同步**：`SaveArticle` 失败只打日志，`reserved` 仍置 false → 用户拿到摘要、额度已扣、库里没缓存，下次重新生成再扣一次。
3. **`IncrementQuotaUsed` 死代码**：接口与两套实现都在，全仓库无调用点。
4. **`global_articles` 无 TTL**：模型换代后旧摘要会一直被命中，只能靠换 `lang` 或手工清表。
5. **预加载状态不持久**：`pending` 在内存，进程重启后扩展只能等超时收敛。
6. **信号 fire-and-forget**：发送失败只 `console.error`，画像会静默缺样本。
7. **按字节截断**：`content[:10000]`、`result[:12000]` 可能切断多字节字符，产生乱码或非法 UTF-8。
8. **限流在进程内**：多副本部署时每个副本各算各的，实际额度是 N 倍。
9. **`comments.article_id` 命名误导**：存的是 HN 文章 id，不是 `articles.id`，无外键。
10. **本地模式无导出**：与 README 里"支持导出数据"的表述不一致（云模式才有）。
11. **可观测性只有日志**：没有 metrics、没有 trace、没有结构化日志字段，排查只能靠 grep。

---

## 13. 排障速查

| 症状 | 先看什么 |
|---|---|
| popup 显示未连接 | `curl https://域名/health`；云模式看 Caddy 是否 200、容器是否 healthy；本地模式确认 `localhost:8080` 起了没 |
| 点 `[summary]` 一直 loading | 后端日志有没有 `llm`；90 秒超时；`service_busy` 说明并发满或日预算用尽 |
| `quota_exceeded` | `GET /auth/me` 看 `quota_used/quota_reset_at`；跨月未重置时检查 `quota_reset_at` 是否早于本月 1 号 |
| 突然 401 | token 对应的 user 被删；扩展会自动重建号（历史数据不会迁移） |
| 预加载一直 pending | 队列是否满（日志 `preload skipped`）；进程是否重启过；`preload-status` 是否返回 |
| 高亮不出现 | 信号是否带 `context.title`；是否真的命中关键词表；画像是否为空 |
| 摘要乱码 | 是否触发了 10 KB 字节截断 |
| CI 红在 "Ensure cloud build requires the cloud tag" | 有人改动了 build tag，别绕，修回去 |

日志位置：云 → `docker logs hn-reader-server`（json-file，10m×3）；本地模式 → `%LOCALAPPDATA%\HN Reader\hn-reader.log`（旧服务版在 exe 同目录）；迁移失败另有 `%TEMP%\hn-reader-migrate.log`。

---

## 14. 术语

| 术语 | 含义 |
|---|---|
| 信号（signal） | 用户行为记录：点击、摘要查看、收藏、评论点击 |
| 画像（profile） | 从最近 100 条信号汇总出的主题词列表 |
| 匹配（match） | 用画像词对列表标题做子串匹配，决定是否高亮 |
| canonical | 由 HN API 返回的权威 title/url，区别于客户端上报值 |
| 预加载 | 后台提前生成摘要，用户点击时直接命中 |
| 全局缓存 | 所有用户共享的摘要表（`global_articles`），不含用户数据 |
| 本地/云模式 | 同一套代码的两种部署形态，差异在鉴权与存储实现 |
