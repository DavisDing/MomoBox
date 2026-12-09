# MomoBox NAS Docker 部署契约

- 更新时间：2026-12-09（源码 `295b646`）
- 适用范围：Go NAS 后端和 PostgreSQL

## 1. 仓库目录隔离

后端和 Flutter 位于同一个 Git 仓库，但使用独立工具链：

```text
MomoBox/
├── backend/                 # Go module 和后端 Docker 构建上下文
│   ├── go.mod
│   ├── go.sum
│   ├── Dockerfile
│   ├── .dockerignore
│   ├── cmd/
│   ├── internal/
│   ├── migrations/
│   └── tests/
├── deploy/
│   └── nas/
│       ├── docker-compose.yaml              # 生产环境：拉取 GHCR 镜像
│       ├── docker-compose.local-build.yaml  # 开发环境：本地构建 override
│       ├── .env.example
│       ├── README.md
│       └── scripts/
│           ├── deployment-lock.sh     # update/backup/restore 共享互斥锁
│           ├── backend-isolation.sh   # 全项目后端状态核验
│           ├── update.sh
│           ├── backup.sh
│           ├── restore.sh
│           ├── self-test.sh
│           └── test-safety.py         # 无Docker故障注入，仅测试需Python3
├── lib/                     # Flutter 客户端
├── test/                    # Flutter 测试
├── android/
├── ios/
└── pubspec.yaml
```

禁止在仓库根目录放后端 Dockerfile，禁止用仓库根目录作为后端镜像的构建上下文。

后端构建上下文固定为：

```text
/Users/dinghao/Downloads/MomoBox/backend
```

Compose 位于：

```text
/Users/dinghao/Downloads/MomoBox/deploy/nas/docker-compose.yaml
```

生产 NAS 的 Compose 使用 GHCR 镜像，而非在 NAS 从源码构建：

```yaml
services:
  momo-backend:
    image: ${MOMO_BACKEND_IMAGE:?set MOMO_BACKEND_IMAGE to a pinned GHCR tag or digest in .env}
```

`MOMO_BACKEND_IMAGE` 和 `APP_VERSION` 必须由 `.env` 显式提供，生产不得依赖可变的 `latest`。推荐使用 `vX.Y.Z`、`sha-<commit>` 或 digest；版本标签供排障和回退。开发机如需本地构建，显式叠加 `docker-compose.local-build.yaml`；该 override 的构建上下文固定为 `../../backend`。这样 Flutter、Android、iOS、`.dart_tool` 和本地资源不会进入后端镜像。

## 2. 服务拓扑

标准 Compose 包含以下两个服务。外部库与绿联单 YAML 模板只启动 `momo-backend`，经已有 Docker 网络访问专属 PostgreSQL 19 数据库。

```text
momo-backend
    │
    └── postgres
```

Home Assistant 是外部服务，不由 Compose 安装、升级或管理：

```text
momo-backend ──HTTP/HTTPS──> 用户自行部署的 Home Assistant
```

部署者可独立配置兼容模型网关。NAS 核验用户、家庭、设备和模型别名，再调用网关。OCR 在后端镜像内执行。

```text
Flutter ──已认证的模型请求──> momo-backend ──> 外部 AI 网关
```

Compose 不包含：

```text
ollama
独立 AI 网关
barcode-proxy
home-assistant
```

## 3. 服务职责

### momo-backend

负责：

- 认证和家庭成员；
- 同步设备；
- 商品、批次、库存和采购；
- PostgreSQL 迁移入口；
- Home Assistant 连接、发现、权限和控制；
- 图片、Tesseract OCR 和受控模型请求；
- 健康检查和 API。

不负责：

- 模型运行或网关生命周期；
- Home Assistant 安装；
- 移动端构建；
- PostgreSQL 自动备份的长期存储。

### postgres

负责服务端数据持久化。必须挂载命名卷：

```text
postgres19_data:/var/lib/postgresql
```

自带 PostgreSQL 19 使用新的命名卷，不挂载或迁移旧版本数据库卷。使用外部 PostgreSQL 的模板不声明数据库服务或数据库卷。

## 4. 环境变量

`.env.example` 只包含变量名和安全示例，不包含真实 Secret：

```text
APP_ENV=production
MOMO_BACKEND_IMAGE=ghcr.io/davisding/momobox-backend:v0.1.0
APP_VERSION=v0.1.0
MOMO_BACKEND_PORT=18473
DATABASE_URL=postgres://momo:change-me@postgres:5432/momo?sslmode=disable
JWT_SECRET=replace-with-long-random-secret
REFRESH_TOKEN_PEPPER=replace-with-long-random-secret
HA_TOKEN_ENCRYPTION_KEY=change-this-key-to-exactly-32byt
REGISTRATION_MODE=first_setup
ACCESS_TOKEN_TTL=15m
REFRESH_TOKEN_TTL=720h
MAX_REQUEST_BODY_BYTES=1048576
LOG_LEVEL=info
```

生产环境必须替换：

- `DATABASE_URL` 中的密码；
- `JWT_SECRET`；
- `REFRESH_TOKEN_PEPPER`；
- `HA_TOKEN_ENCRYPTION_KEY`。

推荐使用 `openssl rand -hex 32` 生成 JWT Secret 和 Refresh Token Pepper，使用 `openssl rand -hex 16` 生成 HA Token 加密密钥。后者输出恰好 32 个 ASCII 字符，满足后端“32 bytes”校验；不要把换行或引号计入变量值。`POSTGRES_PASSWORD` 与 `DATABASE_URL` 中的密码必须一致，特殊字符必须进行 URL 编码。Compose 内服务固定监听 `0.0.0.0:18473`，默认映射 `18473:18473`；宿主机映射端口通过 `MOMO_BACKEND_PORT` 调整，内置健康检查读取同一 `HTTP_ADDR`。更新现有部署时同步调整旧 `.env` 及 NAS 保存的端口映射。

生产 Compose 不设置 `MOMO_BACKEND_IMAGE` 默认值。每次升级前应把 `MOMO_BACKEND_IMAGE` 与 `APP_VERSION` 一起固定到目标版本，然后使用同版本 `scripts/update.sh`；脚本获取锁、在线预备份、拉取镜像、核验停机、最终备份、migration、schema-check后才启动并等待health。拉取失败不停止旧服务，停机后失败保持隔离；未知数据库任务/无法核验隔离时保留锁。回退应用镜像不自动回退数据库schema；旧镜像缺少schema-check时失败关闭，不绕过核验。

不提供以下后端变量：

```text
AI_API_KEY
AI_BASE_URL
OLLAMA_BASE_URL
OLLAMA_MODEL
AI_PROXY_URL
```

## 5. 镜像要求

`backend/Dockerfile` 必须：

- 使用多阶段构建；
- 最终镜像不包含 Go 工具链；
- 默认使用 root（UID 0）运行（2026-11-10 用户确认，替代此前非 root 默认），无需在 Compose 中另设 `user`；镜像内 `/data` 由 root 持有且权限 `0700`，运行时挂载目录保留宿主权限，不自动修改已有密钥；
- 不复制 Flutter、Android、iOS 或仓库根目录内容；
- 使用固定 Go 基础镜像版本；
- 构建产物支持 `linux/amd64` 和 `linux/arm64`；
- 不使用 `latest` 作为生产基础镜像标签；
- 使用 `backend/.dockerignore` 排除测试缓存和本地构建产物；
- 由 GitHub Actions 构建并推送至 `ghcr.io/davisding/momobox-backend`；
- 每次默认分支的后端变更通过 CI 后发布不可变的 `sha-<commit>` 标签；可选地同步更新 `latest` 便利别名；
- 正式产品 Release 额外发布不可变的 `vX.Y.Z` 标签；
- 工作流按 Git ref 串行执行且不取消进行中的发布，避免首次发布或连续 push 竞争同一版本；
- 首次发布后必须在 GitHub Packages 将镜像包显式设为 Public，公开 NAS 才能匿名拉取。

`latest` 只能作为显式选择的便利别名，不是 NAS 的默认部署标签，也不得作为 Dockerfile 的基础镜像标签。Compose 中的 `momo-backend` 使用只读根文件系统，删除全部 Linux capabilities，启用 `no-new-privileges`，并只提供受限的 `/tmp` tmpfs。

## 6. 启动与迁移

后端必须提供明确的迁移命令：

```text
momo-backend migrate
momo-backend schema-check
momo-backend serve
momo-backend start
```

首次启动流程：

```text
# 先固定包含 start 入口的新镜像，并配置专属库连接
docker compose up -d
```

2026-11-10 用户要求容器内自动判断首次部署：镜像默认 `start`，复用现有 migration runner 初始化空库或执行缺失迁移，成功后进入 `serve`。已有表却缺迁移记录、历史缺口、未知版本和名称/checksum异常拒绝自动处理；不创建数据库/账号、不重新初始化已有数据或密钥。镜像要重新构建发布后生效。已有库升级继续先备份、停止其他同库后端；不要并发执行备份、恢复或更新。

已有数据按 [NAS 运维入口](../../deploy/nas/OPERATIONS.md) 选择默认、`managed`、`external` 或 `ugreen` 模式并执行更新。脚本的核心顺序如下。

```text
scripts/update.sh
# lock → online backup → pull → verify stopped → final backup → migrate → schema-check → start → wait healthy
```

不得使用自动重启型镜像更新器绕过 migration。迁移执行必须：

- 使用 PostgreSQL advisory lock 或等价锁；
- 记录已执行迁移；
- 失败时返回非零退出码；
- 不在每个 HTTP 请求中执行迁移；
- 迁移失败时不启动可写业务服务。

开发期使用新的专属空库验证当前 schema。如遇 `3D000`，核对 `DATABASE_URL` 的 PostgreSQL 实例与库名，在同一实例预建该库并授权。如遇迁移 checksum 不匹配，可切换到新的专属空开发库，由镜像启动入口初始化。需要保留的库先备份再处理。

`serve`监听前以有界只读snapshot核对migration ledger与镜像文件的版本/名称/checksum，缺表/缺版本/未知版本/不匹配拒绝服务。`schema-check`提供同一核验而不migration、不写ledger。默认 `start` 先执行受保护的 migration，再进入此只读门禁；显式执行 `serve` 不自动迁移。它们仅证明记录身份，不证明物理schema、恢复历史或epoch。

## 7. 健康检查

后端提供：

```http
GET /api/v1/health
```

健康响应至少区分：

```json
{
  "status": "ok",
  "database": "ok"
}
```

数据库无法连接或迁移台账与当前生产镜像不一致时返回 HTTP 503。错误响应不包含连接串、用户名或内部堆栈。

自带数据库时，Compose 等待 PostgreSQL 的 TCP 健康检查通过后启动后端。使用外部库时，先在原 PostgreSQL 项目准备数据库、专属角色及外部网络。

## 8. Home Assistant 外部连接

HA 配置由家庭 owner/admin 通过 API 写入数据库。其 Token 使用 `HA_TOKEN_ENCRYPTION_KEY` 加密后保存。

Compose 不需要知道具体的：

```text
HA_BASE_URL
HA_ACCESS_TOKEN
```

夜间门磁可通过 `MOMO_HA_NIGHT_DOORS` 配置。程序耗材规则在 App 中由家庭创建者或管理员设置，命令可用性由实体能力和当前角色的授权共同决定。见 [HA 联动配置](07-home-assistant-linkage.md)。

如果没有家庭配置 HA：

- 后端正常启动；
- `/api/v1/health` 仍可健康；
- HA API 返回 `HOME_ASSISTANT_NOT_CONFIGURED`；
- 认证、库存和同步不受影响。

## 9. 备份与恢复

备份使用 PostgreSQL custom format。默认模式复用数据库容器内的工具，显式模式使用固定 PG19 client。默认模式命令如下。

```bash
./deploy/nas/scripts/backup.sh --output-dir /volume1/backups/momobox
./deploy/nas/scripts/restore.sh /volume1/backups/momobox/momobox-postgres-YYYYMMDDTHHMMSSZ-PID.dump
```

默认恢复会覆盖目标库的业务对象，要求交互确认或显式 `--yes`。显式模式只向通过身份检查的独立空候选库恢复。恢复过程使用单事务和只读台账检查，完成后保留隔离标记并保持候选后端停止。旧会话、同步游标、离线待同步操作和生产切换仍须另行审阅。部署模式和证明参数见 [NAS 运维入口](../../deploy/nas/OPERATIONS.md)。

更新、备份和恢复在选中的部署目录共用 `.momobox-deployment.lock`。未知任务或隔离核验失败时保留锁。

备份脚本位于：

```text
deploy/nas/scripts/backup.sh
deploy/nas/scripts/restore.sh
```

PostgreSQL dump 包含 NAS 图片、OCR、AI 回执、家庭资料、采购价格和 HA 记录。还需配套保存数据库权限与应用密钥，绿联单 YAML 使用 `data/secrets.json`。App 核心 JSON 的覆盖范围见 [后端处理说明](06-backend-processing.md)。

## 10. 网络与公网

- 默认监听 NAS 局域网端口；
- 不内置公网证书和域名服务；
- 公网使用由用户自行配置 HTTPS 反向代理或 VPN；
- Compose 不自动暴露 PostgreSQL 到宿主机公网；
- 只暴露后端 API 端口；
- 外部 HA 地址必须由 NAS 后端可达；
- 手机直连 Ollama 时，Ollama 地址必须由手机可达；MomoBox 不负责打通该网络。

## 11. 验收命令

在后端和部署文件完成后至少执行：

```bash
go test ./...
go vet ./...
docker build --platform linux/amd64 -t momo-backend:test backend/
docker build --platform linux/arm64 -t momo-backend:test-arm64 backend/
docker compose -f deploy/nas/docker-compose.yaml config
./deploy/nas/scripts/self-test.sh
```

如果本机未安装 Go 或 Docker，必须标记为 `NOT_EXECUTED`，不能声称镜像或 NAS 部署已经验证通过。
