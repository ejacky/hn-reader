# HN Reader 测试环境（h43）

目标：`https://test.hn-reader.whoareyou.ren` → `43.142.113.109`（腾讯云 CVM，Rocky Linux 9.4）。

用途：在改动进入正式环境之前做端到端验证——预加载修复、英文构建、任何只有面对真实 LLM 提供商和真实 PostgreSQL 才会暴露的问题。它本来就是一次性的：数据库丢了也不心疼。

## 拓扑

```
互联网 ──80/443──▶ edge（独立项目，/root/edge）
                      │  sites/hn-reader-test.caddy  ← 由 deploy.sh 安装
                      │  reverse_proxy hn-reader-test-server:8080
                      ▼
                    hn-reader-test-server ── hn-reader-test-db（PostgreSQL 16）
                      │  共享 `edge` 网络（边缘 Caddy 才能解析它）
                      │  回环 127.0.0.1:8083（冒烟测试用，不走白名单）
```

| | 正式环境 | 测试环境（staging） |
|---|---|---|
| compose 项目 | `hn-reader` | `hn-reader-test` |
| 容器 | `hn-reader-server` / `hn-reader-db` | `hn-reader-test-server` / `hn-reader-test-db` |
| 数据卷 | `hn-reader_pgdata` | `hn-reader-test_pgdata` |
| 回环端口 | `127.0.0.1:8082` | `127.0.0.1:8083` |
| 站点 | `hn-reader.whoareyou.ren` | `test.hn-reader.whoareyou.ren` |
| 访问控制 | 公开（限流 + 配额） | IP 白名单 |
| 生命周期 | 发布 GitHub Release 后由 `promote-production` 从 staging 提升 | `push` 到 `main` → GitHub Actions 跑测试后自动部署（超时由本机 watcher 兜底） |

两边只共享一样东西：`edge` 网络。测试环境的部署不可能重启、替换或重新配置正式环境的容器。

compose 服务名叫 `web` 而不是 `server`：服务名会成为它在每个所加入网络上的 DNS 别名，而正式环境的 `hn-reader-server` 在 `edge` 网络上已经应答 `server`。所以边缘 Caddy 直接代理到容器名。

## 前置条件

- DNS：`test.hn-reader.whoareyou.ren A 43.142.113.109`（已就位）。
- 边缘 Caddy 已安装并占用 80/443（`/root/edge`，容器 `edge-caddy`）。
- 端口 80/443 可达；CI 部署密钥已经固定了 h43 的主机密钥。

## 一次性初始化

CI 不会创建测试环境，也从不写 `.env`（密钥在那里）。在工作站上执行一次：

```bash
ssh h43 'install -d -m 755 /root/hn-reader-test'

scp deploy/h43-test/{docker-compose.yml,Caddyfile.site,.env.example,.dockerignore,deploy.sh,smoke.sh} \
    h43:/root/hn-reader-test/
scp deploy/h43/Dockerfile h43:/root/hn-reader-test/Dockerfile

# .env：随机数据库密码，LLM 设置从正式环境的 .env 复制
ssh h43 'set -e; cd /root/hn-reader-test; umask 077
  pw=$(openssl rand -hex 24)
  key=$(grep -m1 "^LLM_API_KEY=" /root/hn-reader/.env | cut -d= -f2-)
  base=$(grep -m1 "^LLM_BASE_URL=" /root/hn-reader/.env | cut -d= -f2-)
  model=$(grep -m1 "^LLM_MODEL=" /root/hn-reader/.env | cut -d= -f2-)
  sed -e "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=$pw|" \
      -e "s|^LLM_API_KEY=.*|LLM_API_KEY=$key|" \
      -e "s|^LLM_BASE_URL=.*|LLM_BASE_URL=$base|" \
      -e "s|^LLM_MODEL=.*|LLM_MODEL=$model|" \
      .env.example > .env
  chmod 600 .env'
```

然后部署一次：

```bash
# CI 路径（首选：顺便证明整条流水线是通的）
gh workflow run deploy-staging.yml --ref <branch>
gh run watch
```

## 部署

### 自动部署（GitHub Actions）

`.github/workflows/deploy-staging.yml` 在以下情况触发：

- `push` 到 `main`，且改动涉及 `server/**`、
  `deploy/h43-test/**`、`deploy/h43/Dockerfile` 或该 workflow 文件本身。
  强调 `main` 是因为合并结果才是最终要发布的；合并时解决冲突的提交还没有
  在任何地方跑过；
- 推送 `v*` tag 也会部署测试环境（tag 推送不受 paths 过滤），这样在 GitHub
  Release 把它提升到正式环境之前，测试环境上跑的正是精确的 `vX.Y.Z` 版本；
  也可以手动部署一个 tag：`gh workflow run deploy-staging.yml --ref v1.3.2`；
- 在任意**已推送**的分支或 tag 上 `workflow_dispatch`（该 ref 上必须有这个
  workflow 文件；`--ref` 不接受原始 SHA）。

流水线：`go test`（两套 build tag）→ 交叉编译 linux/amd64，注入
`-X main.version=<last tag>+<sha7> -X main.Commit=<full sha>`（干净的 `vX.Y.Z`
tag 推送构建出来的版本是 `X.Y.Z`）→ 上传二进制和部署文件 → 在主机上跑
`deploy.sh`（健康门同时比对 `/health.commit`、精确的预期 `version` 和
`env=staging`）。任何一步变红都会在碰主机之前停下；健康门失败会自动回滚镜像。

版本规则（tag 是唯一真相）：在干净的 `vX.Y.Z` tag 上构建注入
`version=X.Y.Z`；`main` / 分支构建注入 `version=<last tag>+<sha7>`（不带 `dev`）；
每次构建还注入完整的 40 位 `commit`。`/health` 返回
`{status, db, version, commit, env}`。`env` 是运行时值：测试环境的 compose 设置
`APP_ENV: staging`，所以 `/health`（以及测试环境的落地页）会报告 `staging`；
正式环境没有设置 `APP_ENV`，默认 `production`。这里故意不用 ldflags 把它编进
二进制，因为 `promote.sh` 会把测试环境构建的二进制复制到正式环境。发布之后两个
环境的 version 和 commit 可能完全相同，所以扩展把官方环境身份锚定在配置的
HTTPS origin 上，再用 `/health.env` 确认或标出不一致。云服务的版本号也因此不再是
手工改的常量：`cloud-server.yml` 负责推导，把它写进二进制和 Docker build args，
`release-artifacts` workflow 构建打 tag 的云镜像（`:X.Y.Z` 和 `:COMMIT`），同时
构建 Windows 安装包和扩展 zip。

GitHub runner → h43 的链路很慢（实测 5 分钟 3.9 MB），所以上传步骤上限
**5 分钟**；完整上传前先发一个 256 KiB 的测速片段，按预计耗时超过上限就直接在
约 20–30 秒内失败（不必干等 5 分钟）。这是预期行为：工作站的本地 git `pre-push`
钩子（`.githooks/pre-push`）会为**可能触发 deploy-staging 的推送**在后台启动
`scripts/staging-fallback.ps1`——`v*` tag 总是启动；`main` 只有在净 diff 涉及
`server/**`、`deploy/h43-test/**`、`deploy/h43/Dockerfile` 或 workflow 文件时
才启动。它把被推送的 ref 以 `-RefName` / `-RefKind` 传进去；watcher 只接受
`event=push`、`headSha` 相同且 `headBranch == RefName` 的 run（所以 main 的
watcher 不会认领 tag 的 run）。取消一个 run 后，它会等该 run 到 `completed`；
降级之前还要等没有其它 deploy-staging run 处于 queued/in_progress（因为
concurrency group 是全局的）。

Actions 和本机 watcher 都会把文件上传到各自唯一的 incoming 目录
（`/root/hn-reader-test/.incoming/run-<run_id>-<attempt>/` 或
`.incoming/local-<timestamp>-<pid>/`），然后运行该目录里的
`deploy.sh --incoming-dir ... --sha --sha256 --version --ref-kind main|tag --generation`。
`deploy.sh` 是主机上唯一的部署入口：它在整个「安装 → 构建 → compose up →
健康门 → 回滚」流程里持有 `/root/hn-reader-test/.deploy.lock` 上的独占
`/usr/bin/flock`。拿到锁之后，只有当 `/health` 是 `status=ok`、commit 前缀与
目标相同且精确等于预期 version 时才会幂等跳过；测试环境部署还要求 `env=staging`
（幂等跳过和健康门都要求；同 version 但没有 env 的容器会被重建而不是跳过）。
它还会跳过过期的 `main` 构建：其 `git rev-list --count` 得到的 generation 不比
上一次已部署的新；**tag 构建绝不会因为更旧而被跳过**，并且必须产出精确的
`version=X.Y.Z`（`promote-production` 需要）。`--force`（手工
`-ForceLocal`）会绕过跳过检查，但仍要等锁。h43 除 SSH、Docker 和已有的
`flock` 之外不需要其它东西——不用装 git、裸仓库或 registry。

每个 clone 启用一次 fallback 钩子：

```powershell
git config core.hooksPath .githooks
```

Fallback 日志：`.gotmp/staging-fallback.log`。手工在本机部署某个提交：
`pwsh -File scripts/staging-fallback.ps1 -Commit <full sha> -ForceLocal`
（强制 tag 构建时加上 `-RefKind tag -RefName vX.Y.Z`）。本机文件锁
`.gotmp/staging-fallback.lock` 串行化本机降级构建；等锁有超时上限，超时非零
退出（绝不静默跳过）。

并发是串行化的（`cancel-in-progress: false`），所以连续推两次会一个接一个
部署，不会互相打架。

需要的仓库 secrets / variables：

| 名称 | 类型 | 值 |
|---|---|---|
| `H43_SSH_KEY` | secret | ed25519 私钥，其公钥在 h43 的 `authorized_keys` 里（带 `restrict`） |
| `H43_SSH_KNOWN_HOSTS` | secret | `ssh-keyscan -t ed25519 43.142.113.109` 的输出，供 runner 固定主机密钥 |
| `H43_HOST` | variable | `43.142.113.109` |

部署密钥在公网主机上拥有 root 权限，泄露要按事故处理（从 `authorized_keys`
删掉那行、轮换 secret）。注意一个历史遗留问题：h43 的 sshd 仍允许密码登录。

### 手动部署

```bash
# 在工作站上：在临时 worktree 里构建，上传到唯一的 incoming 目录，
# 运行主机上带锁的 deploy.sh（和 watcher 走同一代码路径）
pwsh -File scripts/staging-fallback.ps1 -Commit "$(git rev-parse HEAD)" -ForceLocal
```

`deploy.sh` 拒绝在 `/root/hn-reader-test` 之外运行，会获取主机 `flock`、校验
incoming 二进制的 checksum、只在站点片段变化时安装它（先校验再 reload）、替换
二进制、构建镜像、**只**重建 `web`，然后轮询 `http://127.0.0.1:8083/health`，
要求预期 version、commit 前缀和 `env=staging` 全部匹配。失败时会重建之前记录的
镜像，并明确说明服务是否已恢复。

## IP 白名单

`Caddyfile.site` 是挡在真实 LLM key 之前的唯一一道门：

```caddyfile
@blocked not remote_ip 171.88.165.161
respond @blocked "hn-reader staging: source IP not allowlisted" 403
```

添加或替换地址：

1. 编辑 `deploy/h43-test/Caddyfile.site`；
2. 走正常部署流程（push 到 `main` / `v*` tag 由 CI 或本机 watcher 部署；也可以
   `pwsh -File scripts/staging-fallback.ps1 -Commit <sha> -ForceLocal`）——
   `deploy.sh` 的站点片段步骤会对比、校验并重载 edge；
3. 如果浏览器仍然收到 403，查看实际连过来的地址：

   ```bash
   docker logs edge-caddy --since 10m 2>&1 | grep test.hn-reader.whoareyou.ren | tail -5
   ```

   然后把那个 `remote_ip` 加进去。浏览器走 `127.0.0.1:7897` 代理时，出口是代理的
   地址而不是本机地址；要么把代理出口加进白名单，要么给 `*.whoareyou.ren` 加
   直连规则。

尽量保留单地址。`/24` 会让陌生人也能花测试环境的预算。

## 把本机扩展连到测试环境（staging）

可以用**已安装扩展**的 `chrome.storage.local` 覆盖键 `hn_reader_cloud_url`，把
本机扩展从正式环境切到官方测试环境。注意：

- 覆盖键只在扩展的“云服务”模式生效；切到“本地服务”模式后不会使用它。
- 正式账户的匿名 token 只存在扩展存储里，是**唯一凭证**。清掉之前必须先备份；
  清掉后再无恢复途径。不想动正式账户的话，用独立的 Chrome 配置，或在
  `chrome://extensions` 开发者模式加载一份 unpacked 扩展副本（ID 与存储互相独立）。

### 前置条件

- 当前网络出口 IP 在 [IP 白名单](#ip-白名单)里；否则测试站连 `/health` 都是 403。
  浏览器走 `127.0.0.1:7897` 时代理出口才是被检查的 IP。
- 扩展已安装，并且当前处于“云服务”模式。

### 第 1 步：备份正式账户凭证

打开 `chrome://extensions` → 找到 HN Reader → 打开 Service Worker 的
**Inspect / 检查视图**（DevTools），在 Console 里执行：

```js
const backup = await chrome.storage.local.get(['hn_reader_cloud_token', 'hn_reader_cloud_email']);
copy(JSON.stringify(backup));
```

`copy(...)` 会把内容写进剪贴板；把它粘贴到密码管理器或本地临时文件里。token 就是
正式账户的 bearer 凭证，不要贴到 issue、聊天或截图里。没有 `copy` 时用
`console.log(JSON.stringify(backup))` 手动复制。

如果 `backup` 里没有 `hn_reader_cloud_token`，先确认当前是否真的是正式账户（例如
之前已经切过测试或清过存储）；不要在没有备份的情况下继续执行下一步。

### 第 2 步：切到测试环境

仍在同一个 Service Worker 的 Console 里执行：

```js
await chrome.storage.local.set({ hn_reader_cloud_url: 'https://test.hn-reader.whoareyou.ren' });
await chrome.storage.local.remove([
  'hn_reader_cloud_token',
  'hn_reader_cloud_email',
  'hn_reader_cloud_auto_auth_failed'
]);
```

刷新 Hacker News 页面，点击一次 `[summary]`（或触发任意一次 API 请求）。没有
token 的扩展会自动向测试环境的 `/auth/anonymous` 注册一个**新的匿名测试账户**，
并把新 token 存回扩展存储。测试环境的账户、数据和额度与正式环境完全独立。

### 第 3 步：确认连的是测试环境

- 带环境徽章的扩展版本：popup 连接栏和欢迎页会显示橙色的
  **测试环境 / Staging**；官方正式环境是默认状态，不显示环境徽章（切回正式后徽章消失）。
- 更旧的扩展版本（没有环境徽章功能）：在 Service Worker 的 Console 里检查

  ```js
  await chrome.storage.local.get('hn_reader_cloud_url');
  ```

  应返回 `{ hn_reader_cloud_url: 'https://test.hn-reader.whoareyou.ren' }`；
  在 Service Worker DevTools 的 Network 面板里，请求 host 应为
  `test.hn-reader.whoareyou.ren`。
- 也可以直接看服务端：

  ```bash
  curl -sS https://test.hn-reader.whoareyou.ren/health
  ```

  白名单内的出口会得到带 `"env":"staging"` 的 JSON（包含 `status`、`version`、
  `commit`、`db`）；不在白名单会得到 403。

### 第 4 步：切回正式环境

在 Service Worker 的 Console 里执行：

```js
await chrome.storage.local.remove([
  'hn_reader_cloud_url',
  'hn_reader_cloud_token',
  'hn_reader_cloud_email',
  'hn_reader_cloud_auto_auth_failed'
]);
await chrome.storage.local.set(backup);
```

如果 Console 已经关掉、`backup` 变量不在了，把第 1 步保存的 JSON 粘回来：

```js
const saved = JSON.parse(`<粘贴第 1 步备份的 JSON>`);
await chrome.storage.local.set(saved);
```

只写回备份里实际有的字段（没有 `hn_reader_cloud_email` 就不用管）。然后重新打开
popup 或刷新 Hacker News 页面，环境徽章应消失（官方正式环境默认不显示徽章），
账号、额度、画像和收藏都回到原来的正式账户。

**如果备份丢了或没有备份**：不能再访问原正式匿名账户，它的额度、画像和收藏无法
恢复；测试环境的新账户也不能访问正式环境的数据。不要用
`chrome.storage.local.clear()` 清理——它会一并清掉语言、预加载等设置。

### 常见坑

- 403：当前出口 IP 不在白名单；代理场景要看代理出口。
- 只设了 `hn_reader_cloud_url` 却没删旧 token：下一次请求会带正式 token 去测试
  环境得到 401，扩展才清 token 并重建号。上面的步骤会先删 token，避免依赖这个
  兜底流程。
- 处于“本地服务”模式：不显示云端环境徽章，`hn_reader_cloud_url` 也不生效。
- 不要把 `hn_reader_cloud_url` 写进 `extension/config.js` 的默认值——正式发布的
  扩展必须默认连正式环境，staging 只通过本机 storage 覆盖。

## 为什么这些值和正式环境不同

| 变量 | 测试环境 | 正式环境 | 原因 |
|---|---|---|---|
| `LLM_DAILY_BUDGET` | 500 | 2000 | 实测每次调用成本约 $0.00003，500 次/天约 $0.015；这个上限是防止滥用，不是省钱 |
| `LLM_MAX_CONCURRENCY` | 2 | 4 | 不和正式环境争同一个提供商账号的并发 |
| `FREE_QUOTA_LIMIT` | 200 | 50 | 方便反复跑 15 篇预加载；改成 5 再重建容器可验证配额分支 |
| `SIGNUP_RATE_*` | 20/时，100/天 | 5/时，20/天 | 白名单本身已经限制了注册 |
| `LLM_MAX_OUTPUT_TOKENS` | 1500 | 1500（待部署） | 测试环境是这项改动的验证环境，值必须一致 |
| `LLM_REASONING_EFFORT` | `none` | `none`（待部署） | 同上 |
| `PRELOAD_*`、`API_RATE_PER_MIN`、`MAX_BODY_BYTES`、`TRUSTED_PROXIES`、`HN_BASE_URL` | 相同 | 相同 | 15/20 挂起加 200 条队列的配置，正是暴露“有些文章永远加载不出来” bug 的配置 |

测试环境和正式环境用的是同一把 LLM key；预算计数是按进程的，所以测试环境的花费
不会用尽正式环境的额度。要分开计费，只改测试环境的 `LLM_API_KEY` 即可。

## 运维

```bash
# 查看健康状态，绕过白名单和边缘 Caddy
curl -sS http://127.0.0.1:8083/health

# 冒烟测试（5 篇预加载 + 1 次摘要；消耗一点 LLM 预算）
/root/hn-reader-test/smoke.sh

# 日志
docker logs -f hn-reader-test-server
docker logs --since 10m edge-caddy | grep test.hn-reader.whoareyou.ren
```

这个目录里每条 `docker compose` 命令都需要 `IMAGE_TAG`；它由 `deploy.sh` 导出，
并没有存进 `.env`。可以从 `.last-good-image` 读回来，或者在每个 shell 里先导出：

```bash
cd /root/hn-reader-test
export IMAGE_TAG="$(cat .last-good-image)"
docker compose ps

# 只重建应用，保留数据库（也会重置进程内的每日 LLM 计数）
docker compose up -d --force-recreate web

# 清空数据库重新开始（schema 在启动时创建）
docker compose down -v && docker compose up -d
```

回滚：

- 健康门失败时自动回滚（回到 `.last-good-image` 记录的镜像）；
- 在主机上执行 `./deploy.sh --rollback`，不需要 CI；
- 回到某个具体提交：`gh run list --workflow deploy-staging.yml`，然后对最近一次
  绿灯 run 执行 `gh run rerun <id>`。

彻底拆除：

```bash
cd /root/hn-reader-test
IMAGE_TAG="$(cat .last-good-image)" docker compose down -v
rm -f /root/edge/sites/hn-reader-test.caddy
docker compose -f /root/edge/docker-compose.yml exec caddy \
  caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
cd / && rm -rf /root/hn-reader-test
```

## 容易踩的坑

| 现象 | 原因 |
|---|---|
| `https://...` 握手失败（`000`） | 证书还没签发，或 DNS 指到别处：`docker logs edge-caddy \| grep -i acme` |
| 403 且提示“not allowlisted” | 当前出口 IP 不在站点片段里 |
| 站点能打开，但测试域名上的 `/health` 报告 `env=production` | 测试环境的 compose 缺了 `APP_ENV: staging`（或者还是旧镜像在跑）；现在测试环境健康门会要求 `env=staging`，不满足就部署失败 |
| `docker compose` 抱怨 `IMAGE_TAG` | 它由 `deploy.sh` 导出，没有存进 `.env` |
| 推送到 `dev` 没有部署任何东西 | `deploy-staging.yml` 只监听 `main` 和 `v*` tag（见上方触发规则） |
| 预加载报 `daily LLM budget exceeded` | 500 次调用的上限：`IMAGE_TAG=$(cat .last-good-image) docker compose up -d --force-recreate web` 重置进程内计数，或者等 UTC 日期翻篇 |
| `gh workflow run --ref <sha>` 说找不到 workflow | `--ref` 只接受分支或 tag，不接受 commit id |

## 这里没有实现的东西

没有备份、监控、告警、自动数据库快照——测试环境的数据可以随时丢弃。正式环境有
自己的 cron 备份；正式环境的部署由 GitHub Release 的 `promote-production` 流程
负责（从测试环境提升），不在本目录手工执行。
