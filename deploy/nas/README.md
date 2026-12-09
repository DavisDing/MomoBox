# MomoBox NAS 部署

本目录只部署 `momo-backend` 和 PostgreSQL。生产 NAS 从 GitHub Container Registry（GHCR）拉取由 `.env` 明确指定的、可追溯的版本标签或 digest；不再默认使用可变的 `latest`。Home Assistant 是外部服务，由后端通过家庭管理员配置的地址和加密 Token 访问；模型运行器不在本 Compose 中，NAS 后端连接部署者配置的外部 AI 网关；手机只选择 NAS 提供的模型。

**自带数据库模板固定 PostgreSQL 19.0。** 新卷 `postgres19_data` 挂到 `/var/lib/postgresql`，首次启动是空库。已有数据的 PostgreSQL 大版本迁移需另行备份和验证。复用已有 PostgreSQL 19 时，可选需 `.env` 的 [外部库模板](variants/README.md)，或直接在 UGOS 导入 [绿联单 YAML 模板](ugreen-v0.12.67/README.md)。

## 镜像与版本策略

生产 Compose **不提供 `latest` 默认值**。必须在 `.env` 中显式设置镜像和应用版本，例如：

```dotenv
MOMO_BACKEND_IMAGE=ghcr.io/davisding/momobox-backend:vX.Y.Z
APP_VERSION=vX.Y.Z
```

也可以使用 CI 生成的不可变提交标签，或更严格地使用 digest：

```dotenv
MOMO_BACKEND_IMAGE=ghcr.io/davisding/momobox-backend:sha-abc1234
# 或 ghcr.io/davisding/momobox-backend@sha256:<完整摘要>
APP_VERSION=sha-abc1234
```

CI 仍可发布 `latest` 作为人工选择的便利别名，但生产部署必须在 `.env` 中固定到版本标签或 digest。镜像支持 `linux/amd64` 与 `linux/arm64`，Docker 会按 NAS CPU 架构自动选择正确的镜像。

版本化 Release 对应同版本后端镜像。回退前先核对旧镜像能否读取当前迁移台账。公开的 GHCR 包允许 NAS 匿名拉取。

## 绿联 NAS（UGOS）Docker Compose

本节为自带数据库的标准部署。若绿联已有 PostgreSQL 19，单 YAML 模板只启动后端，初始化和备份说明见 [绿联外部库部署](ugreen-v0.12.67/README.md)。备份、候选恢复与更新使用显式 `ugreen` 模式，见 [NAS 运维入口](OPERATIONS.md)。

`docker-compose.yaml` 使用标准 Compose 规范，可直接在绿联 NAS 的 **Docker → 项目 → 创建项目** 中导入或粘贴。请将 `docker-compose.yaml` 与 `.env` 放在同一个项目目录；如果 UGOS 页面不自动读取 `.env`，就在项目的环境变量设置中逐项填写同名变量。不要把 `docker-compose.local-build.yaml` 导入 NAS，它只用于开发机本地构建。

导入前必须设置以下变量：

```dotenv
MOMO_BACKEND_IMAGE=ghcr.io/davisding/momobox-backend:vX.Y.Z
APP_VERSION=vX.Y.Z
POSTGRES_PASSWORD=替换为随机密码
DATABASE_URL=postgres://momo:替换为URL编码后的密码@postgres:5432/momo?sslmode=disable
JWT_SECRET=至少32字节随机值
REFRESH_TOKEN_PEPPER=至少32字节随机值
HA_TOKEN_ENCRYPTION_KEY=恰好32个ASCII字符
```

其中 `MOMO_BACKEND_IMAGE` 和 `APP_VERSION` 必须对应同一个已发布版本；生产环境不要使用 `latest`。绿联 NAS 需要能够访问 GHCR，且 `momo-backend` 镜像必须支持 NAS 的 CPU 架构（当前发布镜像为 `linux/amd64` 和 `linux/arm64`）。

创建项目后，先在 UGOS 的 Compose 编辑器中检查配置。包含2026-11-10自动启动改动的镜像默认执行 `start`：专属空库自动初始化，后续启动保留数据并只执行缺失迁移，校验通过后才监听 HTTP，无需在 Compose 添加初始化命令。旧镜像仍须显式 `migrate`；仅导入 YAML 不代表已部署新入口。已有业务数据升级继续按 `scripts/update.sh` 的备份、隔离和迁移流程处理。健康检查通过后访问 `http://NAS地址:映射端口/api/v1/health`。

## 两种独立模板

如需全新 PostgreSQL 19 部署或复用 LiteLLM 已有 PostgreSQL 19，参见 [变体说明](variants/README.md) 和对应的 `with-postgres`（自带）或 `external-postgres`（仅后端）模板。每套有独立 `.env.example`。

下文无参数命令指本目录的默认 PG19 Compose。独立模板使用同一套 `scripts/`，但须按 [运维说明](OPERATIONS.md) 显式传入部署目录、project、模式、库/角色和固定 PG client digest。PG19、外部库及 UGOS 的现场运行仍待验证。

## 首次部署

1. 将本目录复制到 NAS，例如 `/volume1/docker/momobox-nas`。生产 NAS 不需要克隆整个源码仓库，也不需要安装 Go 或 Flutter。

2. 复制 `.env.example` 为 `.env`，替换所有 `change-me`/`replace-with` 值，并把模板中的 `MOMO_BACKEND_IMAGE`/`APP_VERSION` 改为要部署的同一版本（不能保留 `latest`）。推荐生成方式：

```sh
openssl rand -hex 32  # JWT_SECRET
openssl rand -hex 32  # REFRESH_TOKEN_PEPPER
openssl rand -hex 16  # HA_TOKEN_ENCRYPTION_KEY：输出恰好 32 个 ASCII 字符
```

`POSTGRES_PASSWORD` 与 `DATABASE_URL` 中的密码必须一致；密码包含特殊字符时，需要在 `DATABASE_URL` 中进行 URL 编码。生产 Compose 要求显式设置 `MOMO_BACKEND_IMAGE` 和 `APP_VERSION`，不得留空；默认映射 `18473:18473`，容器内后端监听 `18473`，宿主机端口通过 `MOMO_BACKEND_PORT` 修改。更新现有部署时同步检查旧 `.env` 的宿主端口及 NAS 中保存的映射。

3. 在 NAS 的部署目录启动服务：

```sh
docker compose up -d
```

4. Compose 启动 PostgreSQL 19 并等待正式实例监听 TCP。配套后端镜像的 `start` 入口会初始化空库。等待 `momo-backend` 变为 `healthy`，访问 `GET /api/v1/health`，确认 HTTP 200 且 `database` 为 `ok`。已有数据库更新按下节运维流程执行。

## 安全更新到指定镜像

每次要部署新的已审核版本时，先在 `.env` 更新 `MOMO_BACKEND_IMAGE` 与 `APP_VERSION`，再在 NAS 执行：

```sh
./scripts/update.sh
```

脚本复用项目已有的 PostgreSQL 19 容器和挂载。更新末尾只启动 `momo-backend`。修改数据库服务的镜像、卷或配置时，通过 Compose 单独应用变更。

该脚本会按顺序：获取部署互斥锁、在线预备份、拉取 `MOMO_BACKEND_IMAGE`、停止并核对本项目全部后端容器（含 restarting）、**停写后最终备份**、migration、只读 `schema-check`、启动新后端并等待全部容器 healthcheck。先拉取再停机，拉取失败不影响原服务；最终备份失败不回退到在线 dump 继续迁移。输出的最终备份才是本项目停写后的升级恢复点，NAS 上其他项目、手工进程或外部数据库写入者仍须单独隔离。

停机后的任何失败都保持后端隔离；容器状态无法确认、迁移失败或信号打断导致数据库任务结果未知时，**保留部署锁**等待人工核对。脚本与镜像必须来自支持 `schema-check` 的同版本；旧镜像不支持该命令时拒绝启动，不跳过检查。`backup.sh`、`restore.sh` 与更新流程共享同一锁，不能并发操作数据库。

仅当你已在部署目录外保留了当前且已验证的备份时，才可跳过自动备份：

```sh
./scripts/update.sh --skip-backup
```

### 回退到版本化镜像

编辑 `.env`：

```dotenv
MOMO_BACKEND_IMAGE=ghcr.io/davisding/momobox-backend:vX.Y.Z
APP_VERSION=vX.Y.Z
```

然后再次执行：

```sh
./scripts/update.sh
```

镜像回退要求目标镜像与数据库已应用的迁移台账匹配。旧镜像遇到新增迁移或 checksum 不一致时会拒绝启动。需要恢复旧结构时按 [NAS 运维入口](OPERATIONS.md) 使用配套备份验证候选库。

## 本地源码构建（仅开发）

生产 NAS 不使用源码构建。若在开发机调试后端，可叠加本地 override：

```sh
docker compose \
  -f deploy/nas/docker-compose.yaml \
  -f deploy/nas/docker-compose.local-build.yaml \
  up --build
```

这会以 `backend/` 作为独立 Docker 构建上下文，并使用本地镜像 `momo-backend:local`；不会影响生产 Compose 的 GHCR 镜像配置。

## 备份与恢复

脚本可从任意工作目录调用，默认将 PostgreSQL custom-format dump 写入 `deploy/nas/backups/`（已由该目录的 `.gitignore` 排除）：

```sh
./deploy/nas/scripts/backup.sh
./deploy/nas/scripts/backup.sh --output-dir /volume1/backups/momobox
```

恢复会覆盖目标数据库中的现有对象。脚本默认要求交互确认，并在恢复期间停止 `momo-backend`：

```sh
./deploy/nas/scripts/restore.sh /volume1/backups/momobox/momobox-postgres-YYYYMMDDTHHMMSSZ-PID.dump
# 自动化环境必须显式确认：
./deploy/nas/scripts/restore.sh --yes /path/to/momobox.dump
```

**恢复成功、失败或中断后都不会自动重启后端。** 成功仅代表原库单事务恢复及镜像 migration 身份核对完成，不是安全重开服务的许可。旧 dump 可能恢复旧账号权限、会话、cursor和库存历史；外部 restore epoch、App 离线意图审阅、配套密钥及独立候选库切换尚未实现。不要直接运行更新脚本或在 UGOS 点击启动来绕过恢复后的隔离；需先按 `docs/NAS_RECOVERY_PLAN_2026-10-07.md` 单独制定并验证恢复准入方案。

恢复会写入`.momobox-restored`隔离标记，后续`update`拒绝自动重开；删除标记不代表灾备已完成。新模式只支持独立空候选库恢复，详见[OPERATIONS.md](OPERATIONS.md)。

更新、备份、恢复使用 `deploy/nas/.momobox-deployment.lock` 互斥。发现锁存在时不要直接删除：先检查 owner 元信息、本项目所有容器（含 one-off）、PostgreSQL 活动及仍可能运行的迁移/恢复进程，证明任务已终止后再按运维流程处理；删除锁不代表数据库或同步历史已安全。恢复仍是破坏性原库操作，执行前必须另存当前库备份、验证来源与目标；本脚本不等于完整灾备方案。

后端 `schema-check` 和 `serve` 启动门禁只验证 ledger 的版本、名称、checksum，不修复记录、不验证物理表结构或数据/历史完整性；镜像默认 `start` 在此门禁前执行受保护的自动初始化/迁移。已有对象却缺台账、版本缺口或校验异常会停止启动。`/api/v1/health` 在生产接线中同时验证数据库连接及当前镜像的 migration ledger；异常返回503且不泄漏底层错误。它不验证物理表/数据完整性或 restore epoch。

## 明确不包含的服务

- Ollama
- 独立AI网关/模型运行器（如LiteLLM、Ollama）
- barcode proxy
- Home Assistant

这些服务的生命周期和网络可达性由用户自行管理。

三套 Compose 均有 `json-file` 日志上限（每容器10m×3），自带 PostgreSQL 使用只读根文件系统、有界临时目录及最小启动 capabilities，镜像固定官方 manifest digest。`.env.example` 用同一份 POSTGRES_PASSWORD 展开 DATABASE_URL（推荐十六进制密码）；已有凭据不能直接重置。备份默认保留30份未固定归档，长期恢复点需 `.dump.keep`，参数和边界见 OPERATIONS。真实 Docker/UGOS 仍待验收。


### 图片/OCR与AI后端处理（2026-11-02）

新后端提供普通操作历史分页、图片上传/存储、Tesseract中英文OCR和受控AI模型调用；App须登录并确认相同NAS/账号/家庭。通过本目录`.env.example`的`AI_ENDPOINT`、`AI_MODEL`、`AI_MODELS`、`AI_API_KEY`、`AI_PROTOCOL`及可选副/兜底配置启用后端AI，更改后重建容器。手机AI密钥不会自动迁入NAS。默认请求上限12MiB，单图JPEG/PNG上限8MiB；代理需相应放行体积和处理超时。图片/OCR及AI回执存PG，随现有数据库备份，不需新增媒体卷。完整契约、故障恢复及未验收边界见[后端处理说明](../../docs/nas/06-backend-processing.md)。


### NAS必选与LiteLLM模型（2026-11-13）

App先填写NAS地址并登录/注册，首位使用者自动创建家庭，后续成员使用邀请码；无需手动注册设备、选择bootstrap模式或配置同步队列。HA只在需要家居控制时配置。NAS断网时已初始化的原归属缓存只读，前台恢复连接后自动同步。

AI在Compose设置AI_ENDPOINT（如 http://litellm:4000/v1）、AI_API_KEY（可用该网关虚拟Key）即可自动获取目录，AI_MODEL可留空或指定默认别名，可选AI_MODELS逗号分隔允许列表。留空列表时NAS尝试读取网关/models，配置固定模型可兼容无目录接口的服务；目录内容仅以别名返回手机。App助手只选择模型，不填写上游地址/密钥。网关地址必须从MomoBox容器可达，localhost表示容器本身。参考：[LiteLLM客户端配置](https://docs.litellm.ai/docs/proxy/client_setup/overview)、[虚拟Key](https://docs.litellm.ai/docs/proxy/virtual_keys)。

以上新增家庭初始化和模型目录API需配套更新App/后端镜像；本轮仅源码与本地验证，未发布，旧固定镜像不会自动获得新行为。
