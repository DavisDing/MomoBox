# DESIGN

> Architecture Agent 维护。
> 2026-12-09 对照源码 `295b646` 更新。需求与验收见 [REQUIREMENT](REQUIREMENT.md)，长期现状见 [AI_CONTEXT](AI_CONTEXT.md)，运行证据见 [VALIDATION](VALIDATION.md)。
> 最初基于 PRD V3.0（2026-09-01）整理。第0节为当前入口；日期补充保留历史证据，同主题已批准的新决策优先。历史Phase/提案不自动构成下一期发布范围。

# 0. 当前设计基线与阅读入口

> 安全补齐见第17节，已确认的单工作区保护见第18节，发布签名阻塞及新密钥建议见第19节，新批次Actions修复见第21节（2026-10-12），AI操作与统一字号见第22节（2026-10-21）。第0节及此前按日期记录的CI结果是历史基线，不代表当前工作区或实机验收；执行结果见VALIDATION及对应批次说明。

## 0.1 历史诊断基线与当前变更入口

当前 NAS 接入与离线访问见第 47 节，家庭 AI 和流式回复见第 64～67 节，家居联动与提醒日历见第 68～69 节，批次和采购的同步行为见第 70 节。早期单机、手机 AI 与手动同步模式的方案仅供追溯。

以下为2026-10-08历史诊断范围：完善App与NAS/Docker的需求映射和技术边界，消除旧提案与已批准方案的矛盾，补齐已接入能力的异常/验收入口。不新增业务模块、依赖、表、API或UI，不执行migration、提交/推送、发布、恢复或部署。

本轮以main `0d52280`源码及已读取CI #25为诊断基线；这是证据快照，不是持续监测的最新流水线承诺。App analyze/iOS构建失败，后端PG配置下测试及vet通过；具体错误及修复见同日诊断节，尚未实施。设备、NAS/HA和灾备演练没有因此完成。

## 0.2 已批准选择、源码现状与提案

| 主题 | 已批准目标/边界 | 源码现状与限制 |
| --- | --- | --- |
| 核心模式 | NAS必选，Drift作为家庭缓存；整数件、FEFO、当天有效 | 本地schema 7不变；离线只读、恢复自动同步 |
| AI/HA | NAS部署AI网关/密钥，App选模型；HA可选且凭据仅在NAS | 无手机AI/本地OCR路径；白名单、逐次确认及真实回执保留 |
| 提醒 | 商品→家庭→默认30天，关闭不改库存事实 | app_settings作用域覆盖；非空opened_warning_days仍拒绝 |
| 同步 | 幂等库存命令、不丢本地意图、scope 静默才应用权威快照 | 前台自动接入复用工作区绑定、首次导入、快照和有界增量同步。已接入普通操作历史恢复，独立历史归档沿用原协议。多设备覆盖见验证记录。 |
| 媒体/备份 | NAS保存和处理图片/OCR，手机暂存及缓存 | 核心JSON排除媒体、身份、密钥、同步现场及已停用手机AI配置 |
| NAS部署 | Go+PG模块化单体，双服务、固定镜像、无AI服务容器 | docker-compose.yaml 和 local-build override；生产 health 检查数据库连接和当前镜像的迁移台账 |
| 工作区 | 单活跃工作区保护 | 归属不一致阻止接入旧缓存。可经二次确认重置本机工作区并同步当前家庭，见第 47 节。 |
| 灾备/时区 | 不假定已解决 | REQUIREMENT D-04/D-07与DR-01～07待确认；epoch/readiness/fencing未实现，D-06窄门禁见第17节 |

当前本地 Drift schema 7、PostgreSQL migration 0001～0013、wire schema/protocol 1/1 分别版本化。数据库启动门禁按实际迁移文件核对台账。

## 0.3 文档职责与索引

| 文档 | 负责内容 | 使用方式 |
| --- | --- | --- |
| REQUIREMENT 第 29、46～50 节 | 当前 NAS、助手、家居与日历行为 | 第 10～14 节保留早期范围和决策索引 |
| 本文第 5～9、47、64～70 节 | 模块、存储、API、页面与数据流 | 完整请求和响应字段见 OpenAPI |
| AI_CONTEXT | 长期技术栈、业务与视觉保护 | 历史未验收按commit理解；更新建议见15.6 |
| docs/nas/01-domain-sync-model.md、03-security.md、04-deployment.md | NAS领域、安全及部署契约 | 与源码有差异时记录，需求变化先确认 |
| APP_NAS_HARDENING_2026-10-07.md、NAS_OPERATIONS_REVIEW_2026-10-07.md | 加强批次及剩余运维风险 | 源码检查不是事故复现或部署验收 |
| NAS_RECOVERY_PLAN_2026-10-07.md | DR提案、恢复/回滚与epoch | 仅设计，不是现有可执行流程 |
| [设备聚合与 HomeKit Fusion](homekit-fusion/DESIGN.md) | [源码调研](homekit-fusion/RESEARCH.md)、[设备映射](homekit-fusion/DEVICE_MAPPING.md)与独立桥接 | [三端实现边界和待验证事项](homekit-fusion/MVP.md) |
| VALIDATION、具体CI/设备记录 | 执行证据 | 按commit/run/环境记录PASS、FAIL、SKIPPED、NOT_EXECUTED |

待决建议集中在REQUIREMENT第13节，本设计不另设相互矛盾的默认选择。

---

# 1. 需求摘要与范围

## 1.1 产品目标

「嬷嬷的小箱子」是一款本地优先的家庭物品效期与库存管理工具，解决以下问题：

- 物品、药品容易遗忘到期时间；
- 家庭成员不知道当前已有库存；
- 物品消耗后容易忘记补货；
- 包装或说明书丢失后无法快速找回信息。

核心策略是：**单机模式保证独立可用，NAS 模式提供可选的家庭共享与多设备同步，AI 只做辅助并且必须可降级**。

## 1.2 目标用户

- 家庭主力采购者：快速入库、库存查看、补货提醒；
- 有老人/小孩的家庭：药品分类、效期提醒、说明书查询；
- 减少浪费的用户：临期提醒、消耗记录；
- NAS 用户：自部署、家庭共享、数据自主。

## 1.3 核心使用场景

1. 购买后连续扫码/拍照/手动录入多件物品；
2. 搜索库存，查看某商品及其多个批次的效期；
3. 消耗或补充库存，自动生成记录；
4. 收到临期、过期、开封后临期、低库存提醒；
5. 查看历史批次并快速带入相同商品信息；
6. 管理采购清单；
7. 可选地上传说明书照片、OCR、基于说明书问答；
8. 连接 NAS 后与家庭成员共享库存并同步多设备。

## 1.4 版本边界建议

> 本节为历史里程碑划分，不重新缩减已接入能力。当前收尾与待确认正式范围见REQUIREMENT第10/13节。

PRD 当前同时包含 P0、P1、P2 和多个平台/后端能力，范围偏大。建议将第一个可交付版本限定为：

- 单机模式；
- 商品/批次手动录入；
- 到期日期计算；
- 库存列表、搜索、筛选；
- 消耗/补充；
- 本地通知；
- JSON 导入/导出；
- 默认主题和深色模式。

扫码、OCR、AI、NAS、说明书问答、AI 主题生成应在单机核心稳定后按里程碑增加，不应成为首个版本的发布阻塞项。

---

# 2. 历史现状审计

本节保留早期单机 MVP 审计，当前架构与源码入口见第 0、4、7、9 节。

## 2.1 当前仓库状态

当前仓库已经包含 Flutter 单机 MVP：

```text
MomoBox/
├── lib/                       # Flutter 客户端、领域规则、Drift 数据层和页面
├── test/                      # 领域规则、备份校验和事务回滚测试
├── scripts/ci/                # CI 生成平台壳和通知平台配置
├── .github/workflows/         # 单一 CI、打包与发布链路
└── docs/                      # 需求、设计、上下文和验证基线
```

当前已包含 NAS 后端工程、PostgreSQL 迁移、Dockerfile 和 Compose；同步基础骨架、说明书外部搜索、基于本地 OCR 片段的问答、统计图表和 Home Assistant 耗材联动基础也已落地。

当前仍未完整接入或完成：

- 社区共享模块；
- 多设备冲突解决结果的真实传播验证；
- NAS/HA 实机和端到端联调。

当前代码已实现、验证待执行的辅助能力：实时相机/拍照/相册条码识别、可选外部条码查询及本地缓存、商品和说明书图片、本地 OCR、用户自配兼容 OpenAI 服务后的 OCR 草稿解析与库存问答。它们均必须保留手动回退，不得阻塞单机库存核心流程。

Flutter 的 Android/iOS 原生壳和 Drift 生成文件不提交到仓库，由 GitHub Actions 在每次验证/发布时按脚本生成。

平台壳生成后必须由 `scripts/ci/prepare-flutter-platforms.sh` 注入兼容性基线：Android `minSdk` 为 API 36（Android 16），`compileSdk`/`targetSdk` 为 API 37（Android 17），iOS deployment target 为 27.0；Android 16 强制 edge-to-edge 后的系统栏/输入法 inset 与大屏布局由 Flutter Scaffold、SafeArea 和宽屏 NavigationRail 共同处理；未完成 CI 和真机验证前，不得把兼容性标记为已验证。

## 2.2 PRD 已明确的内容

- 双模式：本地 SQLite + 可选 NAS 后端；
- 商品、批次、消耗、采购、分类、提醒、历史、图片/OCR、AI 配置；
- NAS 侧包含账号、家庭组、角色权限和同步；
- Android 16.0+（API 36+）、iOS 27.0+、绿联 DX4600 Docker；
- 所有 AI 结果需要用户确认，且没有 AI 时仍可手动完成任务。

---

# 3. 需求问题、矛盾与建议

本章保留早期问题与决策背景；已有实现以第0/7/8/15节及日期修订为准，不把“建议”全部当作本次拟新增。仍标为 `NEEDS_CONFIRMATION` 的事项不能由实施者猜测。

## 3.1 高优先级问题

### Q-001 数据库选型与部署示例矛盾（已决策）

PRD 第 1、5 节描述 NAS 使用 PostgreSQL，但第 6.5 节 compose 使用 `DB_PATH=/data/momo.db`，实际更像 SQLite，且 compose 没有 PostgreSQL 服务。

**决策**：NAS 正式版采用独立 PostgreSQL 服务；后端保持模块化单体容器。Ollama、LLM 厂商 API 和代理均不内置在 NAS 后端：Flutter 客户端直接连接用户配置的 LLM 服务或用户在其他位置部署的 Ollama。原因是家庭组、多设备并发写入、事务和同步游标更适合 PostgreSQL，同时避免 NAS 保存 AI Key 或承担 AI 代理职责。部署复杂度通过 Docker Compose、健康检查、初始化迁移和备份说明控制。

V0.x 单机模式仍只使用手机本地 SQLite；不再规划“NAS 后端 SQLite 作为正式方案”，避免后续出现两套服务端数据库行为。

### Q-002 双模式连接后的数据合并规则缺失（已决策）

PRD 说明断开后本地数据保留、重新连接后增量同步，但首次连接时必须避免静默覆盖本地或家庭数据。

**决策**：首次连接由用户自主选择数据归属与合并方式，提供以下路径：

- 加入现有家庭：拉取家庭数据，并在确认后合并本机数据；
- 新增家庭：创建新的家庭组，将本机数据作为初始数据；
- 暂不合并：只保存连接配置，不改变现有本地数据。

默认展示“家庭/新增家庭”的选择入口；如果用户尚未加入任何家庭，默认推荐“新增家庭”，但不能代替用户确认。合并使用稳定 UUID、重复检测和冲突报告，禁止静默覆盖。

### Q-003 同步模型（历史问题，当前已采用outbox/change log）

`sync_meta(table_name, last_sync_at, last_sync_hash)` 不能可靠表达每条记录的新增、修改、删除，也无法解决同一条记录在多个设备上的并发更新。

**当前方案**：采用基于UUID的离线优先同步；下述为目标契约，实际实体覆盖与首次迁移须按当前缺口核对：

- 每条可同步记录包含 `id`、`created_at`、`updated_at`、`deleted_at`、`version`、`updated_by_device`；
- 客户端维护 outbox 变更队列；
- 服务端维护按游标递增的 change log；
- `push` 幂等，`pull` 使用 cursor 分页；
- 删除采用软删除，经过保留期后再清理；
- 消耗记录采用追加写入，避免直接覆盖历史。

PRD 的“服务端为准”可以作为 MVP 默认策略，但应返回冲突报告，不能让用户无感丢失修改。

### Q-004 过期日期字段与录入规则矛盾（已决策）

录入规则允许生产日期、到期日期都不填，但 `product_batches.expiry_date` 定义为 `NOT NULL`。同时“保质期天/月”的计算规则未说明月份如何计算、日期是否包含当天。

**决策**：允许无到期日期的商品入库。此类批次显示“未设置效期”，不参与临期/过期提醒，但仍参与库存、搜索、消耗和采购逻辑。`expiry_date` 必须改为可空。

同时补充以下规则：

- 本地业务日期按用户本地日历解释；NAS现有UTC传输与跨时区家庭规则尚需统一，见D-04，不因本条自动批准协议/旧数据转换；
- “保质期 N 个月”使用日历加月，目标月份没有对应日期时取该月最后一天；
- 到期日当天视为最后有效日，从本地日期的下一天开始视为过期；
- 记录 `date_source`（manual / calculated / ai）和 `date_precision`（day / month / unknown），避免 AI 或包装只给月份时被强制伪造具体日期；
- 只有明确存在到期日的批次才进入临期/过期状态计算。

### Q-005 凭据存储（历史问题，安全存储已接入，运行未验收）

`backend_connection.password_hash` 不应存在于手机端；客户端不需要保存密码哈希。`api_configs.api_key` 和 `ai_configs.api_key` 也不应仅依赖 SQLite 明文存储。

**建议**：

- NAS凭据和AI Key使用现有系统安全存储；NAS凭据绑定规范化endpoint、会话代次校验，旧无binding需重新登录；不保留客户端密码哈希；
- API Key 使用系统安全存储，SQLite 只保留配置元数据和引用标识；
- 后端使用现有bcrypt实现保存密码哈希，不因历史备选Argon2id描述引入算法迁移；
- HTTP 连接只允许用户明确配置的局域网场景并给出风险提示，正式远程使用要求 HTTPS 或反向代理。

## 3.2 中优先级问题

### Q-006 商品归并规则存在碰撞

“相同条码或相同名称”会把不同规格、品牌或口味错误合并，尤其是无条码商品。

**建议**：

- 有条码时以条码作为候选身份，但仍允许用户确认规格差异；
- 无条码时使用规范化名称 + 品牌 + 规格作为候选键；
- 候选归并只提示，不自动合并；
- 商品与批次严格分离，商品基本信息修改不应改写历史批次。

### Q-007 消耗、补充和状态转换不完整

原始需求只定义“每次消耗减 1”，未说明批量消耗、撤销、部分单位、负库存和过期批次能否继续消耗。

**当前单机 MVP**：统一以整数件为单位，消耗和批次补充均支持输入正整数；消耗默认按最早到期优先（FEFO），也支持明确选择未过期、未报废且库存充足的批次；任何路径均禁止负库存，并写入变动历史。已过期批次禁止消耗但允许报废；报废在界面须二次确认。撤销、重量/毫升等非整数单位仍留待后续阶段。

### Q-008 提醒的后台执行边界不明确

“每天 9:00 检查”在 iOS/Android 上不能简单依赖 App 进程常驻，NAS 模式也明确使用本地通知。

**建议**：在批次新增/编辑、设置变更和 App 启动时计算未来提醒并注册本地通知；App 启动时再做一次 reconciliation。提醒使用现有商品+类型稳定key与状态fingerprint去重（不是另建批次key方案），避免重复通知。后台能力受系统限制时，向用户说明并保证打开 App 可补检。

### Q-009 服务端领域数据表缺失

NAS 数据库只列出 users、families、family_members、sync_devices、sync_log，没有 products、batches、shopping_list、categories 等共享领域数据表。

**建议**：服务端需要同样的领域表（或等价的统一资源表），并通过 `family_id` 做租户隔离；客户端表不能直接替代服务端持久化。

### Q-010 图片与文件生命周期（本地media_assets已存在，NAS上传未实现）

`image_url`、`manual_image` 不足以描述本地文件、NAS 文件和云端上传状态。

**当前方案**：本地media_assets保存沙盒路径、MIME/尺寸/hash/关联与OCR，MediaService协调保存/清理；具体字段见第7节。NAS对象上传/上传状态未实现，不因历史建议新增。删除关联及文件清理按现有生命周期处理并回归验证。

### Q-011 AI 服务边界与安全约束不足

AI 解析输出可能格式错误、出现幻觉或包含说明书中的提示注入内容。医疗问答还涉及较高风险。

**建议**：

- 所有模型输出先做 JSON Schema 校验和字段范围校验；
- AI 结果只能填充草稿，用户确认后才写入正式数据；
- AI 不能决定药品用法、剂量或替代医生意见；回答需展示来源段落/“说明书未提及”；
- 视觉图片上传前显示授权和目的；
- 默认不上传原图，优先本地 OCR + 文本解析；
- provider adapter 统一不同厂商格式和超时/重试/取消逻辑。

### Q-012 主题资源与当前分发边界（当前私有使用已确认）

当前单机 MVP 内置三个主题配置：

- `default`：默认主题，首次安装后直接启用；
- `momo`：嬷嬷主题，在主题中心作为备选；
- `doraemon`：哆啦A梦主题，在主题中心作为备选。

主题不通过首屏强制展示，用户可在主题中心预览和切换。主题切换不能影响库存、提醒、同步等业务逻辑。

**当前边界**：截至 2026-09-02，用户确认主题仅供本人本地使用和私有设备安装验证，不上架、不公开分发；该边界不阻塞当前开发。

**未来发布门槛**：若公开发布、上架、商用或向第三方分发，必须重新完成主题名称、形象、文案和资源的授权/合规审查；未满足条件时须替换为原创或已获授权资源。

## 3.3 低优先级/产品决策问题

- `family_id`、`user_id` 在单机模式下的语义需要统一，建议使用 `local_workspace_id`；
- 系统分类、家庭分类、个人分类的可见性和删除规则需要写成明确的权限矩阵；
- CSV 导入字段映射、日期格式、时区和错误行报告尚未定义；
- SQLite 文件导出属于高级备份能力，应定义为“仅同版本/兼容版本恢复”，不要承诺跨平台直接打开；
- 外部说明书站点、条码 API 的服务条款、限流和可用性需在接入前确认；
- “AI 成本 1.5–3 元/月”是估算，不应作为产品承诺；不同模型、图片大小、上下文长度会显著影响费用。

---

# 4. 技术栈建议

## 4.1 客户端（已确认）

采用 **Flutter + Dart**：

- 一套代码最低覆盖 Android 16.0（API 36）和 iOS 27.0；Android 构建以 Android 17 API 37 编译并 target。
- 适合相机、扫码、本地通知和主题系统；
- 主题配置、页面结构和跨平台业务逻辑易于复用。

NAS 部署者配置 AI 网关、模型及密钥。客户端经家庭和设备认证获取模型目录，提交用户授权的文字或图片。AI 或 OCR 失败时仍可在 NAS 在线时手动填写。

已声明组件（具体依赖范围见 `pubspec.yaml`；声明不等于本次构建通过）：

- 状态管理：Riverpod；
- 路由：go_router；
- 本地数据库：SQLite + Drift；
- 扫码：mobile_scanner；
- 相机/图片：mobile_scanner、image_picker；
- OCR：NAS Tesseract，客户端暂存图片并缓存结果；
- 本地通知：flutter_local_notifications；
- 安全存储：flutter_secure_storage。

不为完善文档另加依赖。SDK约束、锁文件与CI实际解析版本须共同记录，不以文档版本猜测运行结果。

## 4.2 NAS 后端（已决策）

采用 **Go + 标准 HTTP 路由/轻量路由库 + PostgreSQL**，做一个模块化单体服务：

- 单个后端镜像，部署和升级简单；
- Go 适合 NAS 的低资源、长期运行场景；
- PostgreSQL 提供事务、并发和索引能力；
- 数据访问使用参数化 SQL（可用 pgx/sqlc），不引入重型 ORM。

后端目录入口如下。

```text
backend/cmd/momo-backend         # start/serve/migrate/schema-check/healthcheck
backend/internal/
├── auth、family、syncdevice     # 认证、家庭与设备授权
├── inventory、sync             # 库存命令、push/pull、checkpoint/冲突
├── homeassistant、securetoken  # 外部HA及凭据加密
├── processing                  # 图片、OCR、模型推理、家庭资料与小票
├── httpapi                     # HTTP解析/认证/业务路由
├── store                       # PostgreSQL repositories
└── platform                    # 配置、DB、migration、错误/健康检查
```

提醒/采购数据通过现有同步/持久化路径处理，不为形式完整拆新服务；客户端核心JSON不是后端全量备份接口。

---

## 4.3 部署

标准 Compose 启动 `momo-backend` 和固定镜像的 PostgreSQL 19。外部数据库模板只启动后端，通过既有 Docker 网络访问专属库。AI 网关与 Home Assistant 由部署者独立运行并配置。

```text
手机 App（Drift 家庭缓存）
  └─ Sync / API Client → momo-backend
                           ├─ PostgreSQL（家庭权威数据）
                           ├─ Tesseract（容器内 OCR）
                           ├─ AI 网关（外部，可选）
                           └─ Home Assistant（外部，可选）
```

镜像、网络、启动迁移与密钥配置见 [NAS 部署契约](nas/04-deployment.md)。标准、外部库和绿联单 YAML 的维护命令见 [NAS 运维入口](../deploy/nas/OPERATIONS.md)。

---

# 5. 系统结构与模块设计

## 5.1 客户端分层

```text
Presentation
  ↓
Application / Use Cases
  ↓
Domain
  ↓
Data
  ├── Local SQLite (source of truth for offline work)
  ├── File Storage
  ├── Sync Client
  ├── Barcode Client
  └── AI/OCR Client
```

### Presentation

负责页面、组件、路由、用户交互和展示状态，不直接写 SQL 或处理同步细节。

### Application

编排“扫码入库”“消耗”“导入”“连接 NAS”等用例，组合领域规则与数据仓库。

### Domain

负责商品归并候选、批次状态、效期计算、FEFO 消耗、低库存判断、提醒条件和导入去重规则。

### Data

负责 Drift DAO、文件资源、API 调用、token、outbox、同步游标和第三方适配。

### 提醒确认记录（单机 MVP）

提醒确认记录由本地 Drift 表 `reminder_acknowledgments` 持久化，字段为：

- `reminder_key`：稳定的商品 + 提醒类型标识，例如 `product-id:low-stock`；
- `fingerprint`：当前提醒状态指纹；低库存使用 `threshold:<阈值>`，效期提醒使用最近有效批次 ID + 到期日；低库存商品恢复到阈值以上时删除对应确认记录，使再次跌破阈值进入新的提醒周期；
- `acknowledged_at`：用户确认处理的时间。

提醒页支持单条和分组批量“标记已处理”。确认记录只影响提醒展示和本地通知调度，不会替代消耗、补充、报废或加入采购清单等库存/采购业务动作。重新计算提醒时必须同时匹配 `reminder_key` 和 `fingerprint`，状态指纹变化后重新显示；低库存从正常状态再次跌破阈值时必须进入新的提醒周期；同一 `reminder_key` 再次确认时更新原记录，避免无限增长。


## 5.2 领域模块

| 模块 | 职责 | P0/P1/P2 |
|---|---|---|
| Inventory | 商品、批次、库存搜索、状态 | P0 |
| Intake | 扫码、拍照、手动、连续录入草稿 | P0/P1 |
| Date Rules | 日期双向计算、日期精度 | P0 |
| Consumption | 消耗/补充/调整及审计记录 | P0 |
| Category | 系统/个人/家庭二级分类 | P0 |
| Reminder | 临期/过期/低库存；开封后规则当前不支持 | P0 |
| Shopping | 采购清单和来源 | P0 |
| History | 历史批次、常用商品 | P0 |
| Media/OCR | 图片压缩、OCR、资源生命周期 | P1 |
| Manual QA | 说明书 OCR 和问答 | P1 |
| Sync/Family | 账号、家庭成员、同步 | NAS P0 |
| Theme | 主题配置、文案和资源 | P0/P2 |
| AI | 日期解析、视觉识别、自然语言、建议 | P0-P2 |
| Import/Export | 核心JSON备份恢复；CSV为范围外 | P1 |

### 5.3 主题资源策略

主题采用“资源包 + 配置”的形式，核心业务只依赖语义 token，不依赖具体 IP：

- 安装包内置 `default`、`momo`、`doraemon` 三个主题资源包；
- `default` 为首次安装默认主题；
- `momo` 和 `doraemon` 在主题中心展示为可选主题，支持预览、启用和恢复默认；
- 主题包包含色彩、图标、空状态插画、吉祥物资源、文案映射和通知模板；
- 资源加载失败时回退到 `default`，不能阻塞主业务；
- 主题资源应带版本号，便于后续替换、授权更新或移除。

---

# 6. 前后端职责

## 6.1 前端负责

- 页面和交互；
- 本地 SQLite 读写和离线可用；
- 相机、扫码、图片压缩、可用的本地 OCR；
- 本地通知注册、去重和 App 启动补检；
- 表单即时校验、AI 草稿展示和用户确认；
- 本地安全存储 token/API Key；
- 同步状态、离线队列、重试和用户可见的冲突提示；
- 主题切换和主题资源加载。

## 6.2 后端负责

- 账号认证、refresh token 和家庭组权限；
- 家庭数据隔离和服务端参数校验；
- 领域数据持久化、事务和同步 change log；
- 同步幂等、游标、冲突记录、设备管理；
- 外部Home Assistant凭据、实体授权与typed control；
- 不运行/代理AI、Ollama或条码服务；NAS媒体上传未实现，capabilities明确为false；
- 健康检查、迁移、日志和备份说明。

## 6.3 必须由后端校验的内容

- JWT、家庭成员身份和角色；
- `family_id` 归属，禁止越权读写；
- 数量不能变为非法负数；
- 商品/批次关联存在；
- 邀请码有效期、使用次数和成员上限；
- 同步版本、幂等键和删除权限；
- 若未来批准文件上传，再设计类型/大小/授权；当前无上传接口，不能把预期校验当现有能力。

---

# 7. 数据设计：当前存储与未决迁移

## 7.1 本地已存在的存储

`lib/core/database/app_database.dart` 的 `schemaVersion` 为 7。`initial_import_schema.dart` 定义首次导入计划、归档和日期配套结构，`backend_processing_schema.dart` 定义后端媒体状态、改绑队列及历史来源。新库由 `onCreate` 初始化，生成的 `.g.dart` 由 `build_runner` 生成。

| 存储 | 当前职责 | 约束/边界 |
| --- | --- | --- |
| products / product_batches | 商品与批次；初始/剩余数量、日期来源/精度、报废与服务端版本 | UUID稳定；无expiry仍可参与库存；不预设已存在workspace_id分库隔离 |
| stock_movements / stock_movement_sources | 本机业务流水、从 NAS 恢复的普通操作历史 | 导入历史只用于展示，不再次修改批次数量。与原操作精确匹配后替换临时流水。 |
| shopping_entries | 采购目标、完成状态与同步元数据 | 确认购买打开草稿，不直接伪造入库 |
| reminder_acknowledgments | key+fingerprint+确认时间 | 独立于库存动作，低库存新周期重新出现 |
| app_settings | 普通配置、稳定local_workspace_id、AI会话、分类绑定/提醒覆盖、pending bootstrap/冲突结算与刷新revision | 密钥不写此处；家庭scope仅是特定设置隔离，不能声称整库已隔离 |
| sync_states / sync_outbox | bootstrap、双cursor、版本/错误/退避；待发送内容、ID/key、状态与回执 | scope范围；业务写入+outbox、receipt+安全cursor应原子；失败审计不删除 |
| sync_conflicts / sync_applied_changes | 冲突及本地结算、已应用change去重 | scope+change_id去重；resolved证据不冒充原命令accepted |
| media_assets / backend_media_state / backend_media_reassign | 本机图片暂存、后端上传和改绑待办、OCR 文本缓存 | NAS 保存原图及 OCR，说明书全文查找走 NAS。旧本地 OCR 全文索引已停用。 |
| barcode_lookup_cache / AI用量设置 | 可清理缓存/日志 | 不用缓存命中冒充实时上游可用 |
| 系统安全存储 | NAS 账号及设备凭据、来源绑定 | 核心 JSON 排除凭据和绑定。模型密钥由 NAS 配置管理。 |

仍使用单活跃工作区。家庭归属不匹配时，按第 47 节处理本地重置与再同步。

## 7.2 NAS已存在的数据与版本

`backend/migrations/` 当前包含 `0001`～`0013`。`backend/internal/store/` 与 `backend/internal/processing/` 按服务端认证的家庭身份读写业务记录。`0010` 定义 NAS 媒体、操作历史、家庭资料与小票，`0011` 定义门磁通知去重和事件/保养，`0012` 扩展 HA 控制日志的命令约束。`0013` 在 `product_media_sync` 回填每张商品图片的最新游标，包含已删除记录。草稿转为商品图片后才进入增量流。

- `0005`的新记录30天默认和全局change_log提交排序，`0006`的initial_quantity下界补修，遵守AC-014与后续决策记录；不改已应用checksum。
- 客户端收到权威quantity/serverVersion并不自动证明历史、分类和全部HA实体已完整映射。无法安全映射时失败并保留cursor。
- `start` 应用缺失迁移。`serve` 与生产健康检查只读核对当前镜像的迁移台账。部署前须核对镜像与库的 checksum，开发期修改过初始化 SQL 的库使用新的专属空库验证。见 [迁移说明](../backend/migrations/README.md)。

## 7.3 生命周期与备份范围

普通同步编辑/软删除保留稳定ID及版本；已接受/未知库存命令按原ID/key处理；冲突保存审计与精确结算证据，不清队列强行收敛。物理清理和跨设备保留期限未定，不新增默认删除任务。

商品图片删除时，App 在同一 SQLite 事务中写入删除待办和本机软删除标记，提交后再清理文件并通知 NAS。相同家庭的删除记录可补完本机清理，任何迟到的图片内容都不能覆盖删除状态。图片恢复期间，OCR 仍可更新文字，下载待办保留到缓存恢复或图片删除。分页、重试和时间限制见[后端处理说明](nas/06-backend-processing.md)。

核心JSON采用现有 `BackupFormat` v3、兼容v1/v2，先整体验证再事务补缺；coverage可选，不能改变旧格式解析。业务文本/AI会话可能含个人信息；凭据、NAS/HA绑定、outbox/cursor、媒体/OCR均排除，目标身份保留。媒体清理与保存仅同isolate协调，不构成跨进程保证。

NAS在线dump及现有restore不等于完整应用灾备。配套密钥、manifest、异地副本、epoch和隔离恢复仅按DR提案推进；不拿核心JSON代替完整本地恢复现场。

---

# 8. API契约与适配边界（已存在接口，非新增提案）

接口前缀固定 `/api/v1`。路由依据 `backend/internal/httpapi/handler.go` 和 `platform/server.go`；字段依据领域DTO和 `lib/domain/models/nas_*`，详细NAS契约引用 `docs/nas/`，不以历史示例覆盖源码。下述“有路由”不代表App端全部闭环或真实联调通过。

## 8.1 认证、家庭与设备

- `POST /auth/register`、`POST /auth/login`、`POST /auth/refresh`、`POST /auth/logout`。注册接受可选邀请码，带邀请码的账号创建和提交申请在同一事务中完成。手机会话凭据绑定规范化 NAS 地址。
- `GET /me` 读取用户和会话，`POST /families/initialize` 初始化首个家庭。邀请与申请分别使用 `POST /families/invites` 和 `POST /families/join`。成员及家庭详情见 [OpenAPI 契约](nas/02-api-contract.yaml)。
- `/devices`及`/devices/{device_id}`用于设备登记/列表/撤销，具体方法与角色按现有handler；不要因文档权限矩阵便假定已有成员删除/改名客户端入口。
- family/device归属由认证及后端资源校验决定。Token来源绑定不实现业务数据搬迁；成员/家庭切换见D-02。

## 8.2 同步操作与版本校验

| 方法与路径 | 关键契约 | 调用/落库边界 |
| --- | --- | --- |
| GET `/capabilities` | wire 版本、媒体上传、OCR、操作历史和 AI 能力。`backend_ai` 取决于模型网关配置。 | 按能力选择客户端流程。数据库连接和台账由健康检查核对。 |
| GET `/sync/bootstrap?device_id=…` | snapshot、server_cursor、checkpoint、available_modes、版本 | 一致读；暂存不是已合并，不因无snapshot清刷新要求 |
| POST `/sync/bootstrap/confirm` | mode/device_id/local_workspace_id/snapshot_cursor/checkpoint；accepted/next_action/回执 cursor | 正常入口自动以 `join_and_merge` 接入，客户端比较原 checkpoint 和模式。 |
| POST `/sync/push` | device_id/base_cursor、1～100 changes；四种operation，change_id/idempotency_key等 | accepted/replayed/conflict/rejected逐条匹配；pushAckCursor不是pullCursor |
| GET `/sync/pull?device_id=…&cursor=…&limit=…` | 1～500 limit；changes/next_cursor/has_more | 先整页校验，再业务/receipt/安全cursor提交；失败变化之前停止 |
| GET `/sync/conflicts`、GET `/sync/conflicts/{id}` | device范围、status/limit/offset、原resolution证据 | 最近记录不是完整历史归档；超出可恢复证据时保守阻塞 |
| POST `/sync/conflicts/{id}/resolve` | action/device等、服务端版本/权限及真实回执 | 接受后才能本地结算；人工解决不重排原幂等命令，要求新快照 |

operation为entity_upsert、entity_delete、inventory_command、home_assistant_command，不使用通用entity_upsert伪装库存增减/HA物理动作。传输超时未知结果与业务rejected不同；未知重试原ID/key，失败不丢审计。当前协议没有server_instance_id/restore_epoch，不能检测同URL旧库恢复；D-07批准后需另做wire兼容方案。

## 8.3 平台与Home Assistant

设置表单通过 `POST /home-assistant/connection-test` 请求 NAS 读取 HA 的 `/api/config`。地址与本次输入的令牌一起提交。仅在原地址且令牌留空时提交集成 ID，服务端按家庭读取并核对原地址，只向该集成的原地址发起请求。测试反馈留在当前表单，切换会话后丢弃。已保存集成的日常刷新仍通过 `/integrations/{integration_id}/test` 记录健康状态。

- `GET /health` 在 2 秒预算内检查数据库连接与生产迁移台账，返回 200 或 503。`GET /version` 返回 App、API 和 wire schema 版本。
- `/home-assistant/integrations`及单integration的test/discover；entities列表、单实体state/commands；permissions。实体目标需integration_id+entity_id与家庭权限同时匹配，commands只接受typed白名单。
- NAS 使用已配置集成的 WebSocket 订阅指定实体的状态变化。夜间门磁按家庭时区调用已配置的 Companion 通知动作，洗衣启动与完成复用耗材建议和库存确认流程。场景与脚本复用角色授权及命令回执，家居页或助手确认后调用。配置与实机验收见 [HA 联动说明](nas/07-home-assistant-linkage.md)。
- 模型目录与受控推理走 `/ai/models`、`/ai/analyze`。图片、OCR 和家庭资料接口见 [后端处理说明](nas/06-backend-processing.md)。外部条码查询沿用手机端配置。

## 8.4 错误、重试及隐私

现有错误包络使用error.code/message/details/request_id；App以 `NasApiError` 分辨网络、认证、权限、校验及非法响应。不展示上游原始Token/响应，request_id仅用于脱敏诊断；业务冲突可能是push回执的一部分，不能只以HTTP 2xx判断成功。

版本不兼容（SYNC_VERSION_INCOMPATIBLE）不自动claim/推送；无权限、业务拒绝、未支持字段/模式不应进入自动忙循环。可重试网络错误遵守引擎退避；认证刷新单飞、失效会话禁止回写。超时不能视为未执行，更不能给物理HA动作生成新key盲目重放。

---

# 9. 前端页面与状态

## 9.1 页面关系

一级入口顺序为助手、物品、今日、家居、我的。今日是默认页。进入页面前先经过 NAS 接入门禁。

```text
App Shell
├── 助手：对话、历史、模型、家庭资料、采购价格、家居事件与保养
├── 物品：搜索、筛选、商品详情和批次操作
├── 今日：关注物品、入库、采买、家务与家居快捷入口
├── 家居：环境、授权设备、场景与脚本、耗材建议
└── 我的：家庭与同步概览、设置、展示偏好和核心 JSON 备份
```

## 9.2 页面行为和状态

### 库存页

- 数据：商品卡片、批次汇总、连接状态；
- 操作：搜索、分类/状态筛选、排序、扫码入库；
- Loading：首屏骨架或局部加载；
- Empty：首次使用引导手动录入/扫码；
- Error：本地数据库异常或同步错误，不阻塞已缓存内容；
- Success：保存后刷新列表并显示同步状态。

### 入库页

- 模式：扫码、拍照、手动、连续录入；
- 状态：相机权限、扫描中、查询中、OCR 中、AI 解析中、草稿待确认、保存中、失败可重试；
- AI 结果必须以可编辑草稿呈现，不能直接入库；
- 外部 API 失败时可直接进入手动填写。

### 商品详情页

- 展示基本信息、批次列表、历史记录、说明书入口；
- 批次按到期日升序；无效期批次单独归类；
- 消耗/补充要求数量确认，失败时保留页面状态并提示原因；
- 删除商品/批次需要二次确认，并说明级联影响。

### 提醒页

- 当前分类：临期、过期、库存偏低；开封后仅为后续方向，不提供虚假规则；
- 排序：紧急程度、到期日期；
- Empty：明确“当前无待处理提醒”；
- 通知权限未开时提供设置引导。

### 采买单页

- 待采购、已购记录、手动新增、来源标记、备注；
- 同一商品自动触发项要去重或合并数量；
- AI 建议必须可解释、可拒绝、可手动加入。

### 我的页

- 显示 NAS 接入、登录、首次自动同步、缓存只读及失败信息；
- 「连接与服务」管理 NAS、Home Assistant 和外部条码 API，AI 网关配置由部署者在 NAS 管理；
- 主题预览失败应回退默认主题。

---

# 10. 关键业务规则

1. 商品和批次分离：同一商品可以有多个独立批次；
2. 无条码归并只做候选，不静默合并；
3. 批次数量不得小于 0；MVP 支持整数件，不支持小数单位；
4. 消耗默认采用 FEFO（最早到期优先），允许用户改选；
5. `used_up` 由数量为 0 触发；`expired` 由日期计算产生，但已用完/已丢弃状态优先保留；
6. 效期提醒排除已用完、已丢弃和未设置效期批次；无效期批次仍参与库存与低库存计算。确认只写独立记录，过滤匹配key和fingerprint；
7. 低库存按商品维度汇总所有有效批次的总量触发，不按单个批次触发；
8. AI入库提取只能进入草稿；授权库存建议须显示真实计划逐次确认，复用业务服务，不执行模型任意工具；
9. 本地模式所有核心功能不依赖网络；
10. NAS 不可用时，本地写入继续成功，变更进入 outbox，恢复后自动重试；
11. 家庭成员删除权限由后端强制执行，不能只靠前端隐藏按钮；
12. 导入默认不覆盖已有记录，输出成功、跳过、失败明细。

---

# 11. 测试关注点

## 11.1 正常流程

- 手动新增商品和多批次；
- 生产日期 + 保质期、到期日期 + 保质期的双向计算；
- 连续扫码/拍照录入；
- 消耗、补充、用完状态转换；
- 临期、过期、低库存与策略继承/关闭；开封后输入按未支持拒绝；
- 核心JSON v1～v3兼容、身份净化和SQL失败回滚；CSV为范围外；
- NAS 注册、建家庭、邀请码申请与复核、push/pull 同步。

## 11.2 边界与异常

- 无条码、同名不同规格、重复批次；
- 空日期、只填月份、闰年、月末加月、时区切换；
- 数量为 0、批量消耗、重复点击、离线重试；
- 相机/OCR/通知权限被拒绝；
- 条码 API 限流、超时、返回脏数据；
- AI 返回非法 JSON、低置信度、超时、取消、无 API Key；
- NAS 不可达、token 过期、首次合并、同步冲突、删除同步；
- 多设备同时修改同一批次；
- 导入文件过大、字段缺失、部分行失败；
- 图片损坏、超大图片、删除商品后的孤儿文件；
- 未授权用户访问其他家庭数据。

## 11.3 回归重点

- 单机模式不能依赖 NAS 或账号；
- 主题切换不能改变业务规则；
- 同步失败不能丢失本地已确认操作；
- 数据迁移必须兼容已发布的数据库 schema；
- 通知去重不能导致过期提醒完全消失；
- 药品问答不能被 UI 文案包装成医疗诊断。

---

# 12. 风险与待确认事项

## 12.1 真实风险

- 条码库覆盖率、免费 API 可用性和服务条款；
- iOS/Android 本地通知后台限制；
- NAS 用户部署 PostgreSQL 和反向代理的门槛；
- 离线同步冲突可能造成用户误解或数据丢失；
- API Key、商品图片和药品说明书的隐私风险；
- AI 幻觉、提示注入和医疗安全风险；
- 未来公开发布时，哆啦A梦/容嬷嬷等主题的版权/商标风险；
- 用户自建AI的可达性、费用和性能；NAS不托管Ollama，不将其资源指标作为NAS承诺。

## 12.2 NEEDS_CONFIRMATION

统一以REQUIREMENT第13节D-01～D-08及灾备DR表为准。说明书检索/统计已接入，不再笼统列为未开发；来源责任、社区共享与发布范围仍待确认。工作区/首次迁移/时区/网络/readiness/恢复方案不得从代码反推批准。

嬷嬷/哆啦A梦主题在当前个人本地使用与私有设备验证边界内已确认；未来公开发布前仍须按 Q-012 重新审查。

---

# 13. 历史实施顺序与后续能力（当前入口见15.5）

## Phase 0：工程基线

- 初始化 Flutter 工程、环境、路由、主题契约；
- 初始化本地 SQLite/Drift 和迁移机制；
- 建立领域模型、Repository、测试骨架；
- 暂不接入后端和 AI。

## Phase 1：单机核心（首个可发布版本）

- 手动录入、商品/批次、日期计算；
- 库存、搜索、分类、商品详情；
- 消耗/补充、历史、采购清单；
- 本地通知和导入导出；
- 默认主题、深色模式；
- 内置嬷嬷和哆啦A梦主题资源，并在主题中心作为备选。

## Phase 2：识别与图片（代码已实现，验证待执行）

- 条码扫描；
- 本地缓存和可选条码 API（预配免费 Open Food Facts 主服务，可选副服务和兜底服务）；
- 图片压缩、本地 OCR；
- AI 解析草稿和用户确认。

实现边界：条码查询仅为候选填充；图片和 OCR 默认留在本机；调用 AI 前只发送经用户确认的 OCR 文本，不发送原图，模型输出只可填入可编辑草稿。当前库存问答可基于本地库存快照调用用户自配 AI；说明书外部搜索与基于本地 OCR 片段的问答已接入商品详情页，7/30/90 天统计图表和采购建议基础也已接入。

## Phase 3：NAS 同步（代码已实现，验证待执行）

- 后端认证和家庭组；
- PostgreSQL schema 与迁移；
- bootstrap/snapshot、push/pull、outbox/change log；
- 冲突报告、远端 keep_local/keep_remote 最小闭环、设备管理、Docker Compose；
- NAS 不可用时离线继续工作；
- 网络恢复 debounce、自动重试和依赖阻塞排序。


### 13.1 AI三级降级机制（历史方案，当前配置测试/超时规则优先）

为保障 AI 能力（入库草稿提取与智能库存问答）在各种复杂网络与上游波动下的可用性，系统支持「主 API → 副 API → 兜底模型」三级自动降级机制：

1. **调用链链路**：
   - 优先尝试主 API（Primary）；
   - 主 API 失败时，无缝切换到副 API（Secondary）；
   - 主、副均不可用时，自动降级到轻量/备用兜底模型（Fallback）；
   - 降级流程对业务上层调用方（如 `AiDraftService`、`AiAssistantService`）透明，统一交付标准响应。
2. **失败判定标准**：
   - 网络异常/连接超时；当前默认单请求60秒（9月22日决策优先），不是整条降级链的固定总预算或5秒承诺；
   - HTTP 状态码非 2xx（如 429 限流、500/502/503 服务异常）；
   - 返回内容为空、格式解析失败或缺少必需字段；
   - 触发敏感/异常关键词校验。
3. **审计与容灾日志**：
   - 每次调用均在 `AiExecutionAttemptLog` 中记录：所用级别、生效模型、耗时（ms）与失败原因；
   - 若三级 API 均告失败，输出 error 级别日志并统一抛出 `AiFallbackException` 标准错误结构。

### 13.2 通用外部服务降级

- AI 与条码查询共用通用降级执行器，统一处理非空配置筛选、主 → 副 → 兜底的顺序、单次耗时及全链路失败；协议构造、响应解析和业务校验仍保留在各自服务内。
- 条码查询预配免费的 Open Food Facts 第三方接口，但默认关闭；启用后才发送条码。副服务和兜底服务均为可选项；确认“查无此商品”不是故障，不再继续切换服务。

## Phase 4：说明书与 AI 增强（代码已实现，验证待执行）

- 说明书 OCR 库与本地 FTS5 检索；
- 基于检索片段的问答；
- 采购建议和库存统计基础；
- Home Assistant 耗材组、配方、联动规则、事件和采购建议基础；
- AI 主题生成仍不实现，需先解决版权和资源安全问题，且不影响内置主题。

---

# 14. 结论

本节保留早期方案的结论。当前接入、部署及页面结构见第 0 节。

产品核心闭环为：**录入 → 管理批次 → 提醒 → 消耗 → 补货**。Flutter/PG、本地日期规则、整数件、用户自配AI和安全存储已有既定边界；当前阻塞是App编译/测试、同步覆盖与跨工作区/时区缺口、运维恢复门禁及真实验收，不能再笼统写为所有基础决策未收敛。

Flutter、NAS PostgreSQL、允许无到期日期商品入库、首次连接由用户选择家庭/新增家庭、整数件库存、按商品总量触发低库存、AI 始终由客户自行配置 Key，以及“default 默认启用、momo/doraemon 随包提供并在主题中心作为备选”均已确认。当前单机核心、条码扫描、图片/本地 OCR、说明书外部搜索/本地 OCR 问答、用户自配 AI 辅助能力、统计图表、采购建议基础、HA 耗材联动基础与 NAS 同步主要代码均已落地；社区共享数据、部分实体同步覆盖和真实环境联调仍需后续完成或验证。**superseded（snapshot 历史状态）**：当时跨实体全事务未完成，现已落盘事务应用/完成标记方案但尚未验收，不能认定完整同步完成。当前主题仅限个人本地使用和私有设备验证，未来公开发布前仍需重新完成授权/合规审查。

**历史状态（superseded）**：`implementation-complete-for-confirmed-scope`（当时按要求跳过测试、构建、验收和真实环境联调）。2026-10-07 工作区以文末“已批准，代码已落盘并完成源码复核，测试/验收未执行”为准，不能将该历史标记解读为当前完成或可发布。

## 14.1 CI 回归约束

- AI 会话请求必须绑定一次性请求令牌；删除或清空对应会话时立即使令牌失效，迟到的成功/失败结果均不得写回已重置的会话，也不得覆盖后续请求的 Loading 状态。
- 首页未接入能力的 SnackBar 采用“最新操作立即替换旧提示”，避免旧提示退出动画阻塞新提示，同时不得修改智能家居示例状态或伪报执行成功。

## 2026-09-22：AI 与首页实现修订

此节优先于历史只读助手与 5 秒超时方案：

- `AiConversationStore` 为应用级 Provider，使用现有 `app_settings` 的 `ai_conversations_v1` JSON 保存会话与当前选择；串行写入，发送前保存用户消息，弹窗关闭不销毁请求。无数据库 schema 变更，旧安装无历史记录时创建首个会话；损坏存档不覆盖。
- 模型只生成白名单库存建议。`AiInventoryActionService` 解析和校验真实 ID、正整数数量及权限，UI 展示真实库存生成的确认内容后调用既有 `InventoryService`。操作回执先保存“执行中”再写库存，成功后保存完成状态；进程中断的不确定结果不允许同一建议自动重试，须核实库存。
- 设置页连接测试使用当前编辑值及安全存储的已保存密钥，只尝试该配置，不借助副/兜底掩盖失败。测试可能产生少量费用并在界面说明。
- AI 默认请求 60 秒；不发送非必要的 temperature 参数以兼容限制采样参数的服务；Responses 遍历所有 message/text，Chat 支持文本片段数组；HTTP 正文按 UTF-8 解析，日志只保留脱敏错误分类。
- 用量存储保留既有最多 500 条上限；渲染仅构建当前页，不扩大日志存储或新增数据表。
- 条码独立测试绕过缓存与启用开关（仅用户主动点击发送）；Open Food Facts 请求限制返回字段，HTTP 404 且明确 status=0/found=false 作为未收录，其余 404 仍为故障。
- 首页整合重复入口，右侧按三行展示 NAS/HA 未接入、AI 未配置或已配置待验证；不使用 Mock 在线状态。
- NAS 认证、家庭/设备、同步网络层、Flutter 账号状态、同步业务 Repository 适配/Provider 组装、HA 客户端 Repository 和 HA 页面真实接入已按既定契约实现；应用启动/前台恢复/同步引擎可用时的 best-effort 调度骨架、手动同步入口与冲突记录去重已实现；本地业务写入与 outbox 原子组合、同步设置、bootstrap snapshot、冲突延迟游标和远端冲突最小解决 UI 已落地，网络状态监听、恢复 debounce、自动重试和依赖阻塞排序已接入。测试、构建、验收、Docker、PostgreSQL、NAS/HA 实机及端到端联调本轮未执行，未联调状态不得显示为在线/成功。

## 2026-09-26：同步设置与冲突入口修订

- **稳定本地工作区标识**：`sync_local_workspace_id` 保存在现有本地设置表中，由 `localWorkspaceIdProvider` 缺失时生成一次并跨重启复用；`syncEngineProvider` 将其传入 `SyncEngine`。该值不是每次同步临时生成的运行时 ID。
- **最小真实同步 UI**：设置页新增 `SyncSettingsScreen` 入口，展示 NAS 同步是否就绪、同步范围、local workspace ID、bootstrap/同步状态、最近成功与错误，并支持手动同步。bootstrap 区展示服务端返回的首次连接结果与可选模式，用户确认后才更新本地 bootstrap 状态；确认动作不等同于已完成快照合并。
- **冲突 UI 的能力边界**：页面同时读取本地和远端 open conflicts；“保留远端”以及普通实体的“保留本地”先调用远端 resolution API，服务端接受后才更新本地 `rejected`/`resolved` 记录。库存与 Home Assistant 冲突不伪造普通 `manual_merge`/`keep_local`。远端失败时不删除本地冲突。bootstrap 模式要求用户明确选择，不默认替用户选项。
- **调度与网络**：`SyncScheduler` 已监听应用启动/恢复、provider/引擎可用和网络恢复事件，负责 best-effort、合并重入请求，并使用开源 `connectivity_plus` 做网络状态去重、恢复 debounce 与自动重试；`onNetworkAvailable()` 保留为手动/兼容触发入口。
- **验证状态**：本轮按用户要求跳过 Flutter 测试、`flutter analyze`、构建、Go 检查、Docker、PostgreSQL、NAS/HA 实机和端到端联调。上述项目未执行前，不得把页面状态、bootstrap 结果、冲突本地标记或同步调度描述为在线、远端已成功或生产可用。


## 2026-10-03：并行可靠性加强

- Snapshot 改为固定依赖顺序预校验；business adapter 通过现有 Drift 全事务写入，pending bootstrap 清理在同一提交，冲突记录在回滚后仍可追踪。库存、采购、outbox repositories 必须共享数据库。
- 分类绑定与提醒低库存策略复用 app_settings；不新增 schema。无法安全映射字段显式失败，不默默存元数据当成业务已生效。**历史说明（superseded，2026-10-07）**：当时默认七天与本地三十天规则冲突、已有批次数量收敛仍待决策；现已批准并进入未验收实现，见下节。消费历史和出站分类映射仍未完成。
- 核心 JSON 备份过滤身份/同步状态并净化服务配置，coverage 为兼容的可选元数据。完整媒体归档未实现，页面不再标“全量备份”。
- 首页及家居既有电源控件使用明确 turn_on/turn_off；当前成员角色授权、capability和新鲜状态共同预检，NAS仍是最终权限校验方。控制面板用自身 Consumer订阅真实回执；未支持音量/静音只提示未发送。没有重设计卡片/主题，也没有开放高风险控制或客户端保存HA管理Token。
- 无新增依赖或数据库迁移。全部新Dart测试、构建、Go及真实环境验收均未执行；不能把历史CI成功当作本批次通过。详情见 `docs/IMPLEMENTATION_BATCH_2026-10-03.md`。


## 2026-10-07：提醒策略与 NAS 权威库存实现修订

两项业务决策均获用户批准，不再待确认。区分已批准目标、当前落盘代码和未运行验收；细节/部署与补偿回滚见 `docs/IMPLEMENTATION_DECISIONS_2026-10-07.md`，验收见 REQUIREMENT 的 AC-011～AC-014。

### 提醒策略（不改变库存事实）

- `ReminderRepository` 校验并将 NAS 设置保存为现有 app_settings 作用域覆盖；`InventoryRepository` 组合 `ReminderPolicy`：商品策略 → 家庭策略 → enabled=true/30 天默认，可空阈值 → 家庭阈值 → 本地商品阈值。旧 threshold-only 覆盖按 enabled/30 天兼容，显式 7 天不覆盖，tombstone 恢复继承。
- `InventoryItem`、`ExpiryRules`、`ReminderRules` 和通知读取同一有效策略窗口。关闭策略停止该策略提醒候选/摘要/通知，不抹去 expiryDate、过期/低库存事实、不改数量或 FEFO。去重与确认指纹仍有效；策略窗口变化参与效期指纹。
- 非空 `opened_warning_days` 一律显式拒绝（包括关闭策略），未知或非法输入不伪装成支持；重复有效商品/家庭策略和错误字段整批拒绝。
- 提醒/库存补修只将首页和提醒详情标题改为“临期提醒”，通知正文显示实际天数；没有新增设置编辑 UI、依赖或本地 Drift schema。工作区其他 HA/UI 改动属于既有未提交工作，不借此重设计。

### 权威 snapshot 与安全提交

- `SyncOutboxRepository.hasSnapshotBlockingChanges` 按完整 scope 检查 pending/inFlight/blocked/conflict/rejected 与 open/deferred 冲突。引擎和业务适配器都使用该保护；事务外预检、事务内写入前与完成前复检，不能只保护快照涉及的 entityId。
- `SyncBusinessAdapter.applyRemoteSnapshot` 先按依赖顺序预校验完整 snapshot，再在共享 Drift transaction 通过 `authoritativeSnapshot=true/applyQuantity=true` 应用批次数量及 version；同版本可纠偏，更低版本拒绝回退。业务写入与 pending 完成、安全 cursor 同事务，不用“只升 version、留旧数量”假装收敛。普通增量 entity upsert 不转化为库存增减，库存仍走幂等权威命令。
- `SyncEngine` 推送前持久化 `refresh_required`，以原 outbox identity 发送/重试；只有 scope 静默才重新 bootstrap fetch 并确认当前 checkpoint，再应用快照。被 maxPush 截断、拒绝、冲突或未知结果时不消费旧 snapshot；崩溃恢复保留刷新要求。
- 未知推送结果使用原 operationID/changeId/idempotency key，accepted/replayed 回执按原条目结算；receipt 与安全 cursor 保持原子/幂等约束。历史恢复和出站分类映射没有因此自动完成。

### 批次状态与网络竞态保护（源码已复核，未验收）

- `discarded` → `isDiscarded=true`；`active/used_up/expired` → false，避免已有本地报废标记错误保留。`used_up/discarded` 要求 quantity=0；`expired` 不生成虚假日期，真实 expiryDate 决定本地过期事实。未知状态、冲突状态/兼容字段或非法数量 fail closed，事务回滚。
- refresh 请求前保留 pending/checkpoint/模式基线，网络返回后的本地事务再次比较；用户已重新选择或替换 pending 时，丢弃旧响应，不覆盖新 `keep_local_only`。确认回执同样不能写回不同的 pending；代码已落盘并完成源码复核，相关回归用例源码已补充，测试/验收未执行。

- `_confirmBootstrap` 的远端同步模式回执要求 accepted、预期 nextAction、checkpoint 一致及 `response.serverCursor >= snapshotCursor`；只有有效确认才允许单调提升 pushAckCursor。invalid/rejected receipt 保留原 pushAckCursor，记录 blocked/error，不消费 pending snapshot。
- 写入 `refresh_required` 前先在事务中比较原 pending 与已确认 mode/keepLocalOnly 状态；fetch 返回后再次比较 pending/checkpoint 与 mode，拒绝迟到覆盖。手动 `bootstrap()` 同样比较请求前后 pending/mode，保留已有 refresh_required；刷新必需但响应缺少 snapshot 时失败并保留 pending/刷新标记，不用缺失 snapshot 清除刷新要求。
- 确认游标过旧、错误回执不抬 pushAckCursor、刷新标记写入/网络返回的选择竞态及手动 bootstrap 缺少 snapshot 的回归用例源码已加入。代码已落盘并完成源码复核，测试/验收未执行。

### 后端一致快照、checkpoint 与 cursor 排序

- `ReadBootstrap` / `ReadBootstrapForDevice` 在 repeatable-read transaction 内读取所有业务行和 cursor，设备锁/checkpoint 锁与确认协调，避免业务行与 cursor 分离读取。
- checkpoint 最终口径为相同 cursor 复用有效 token；cursor 改变则生成新 token、state=pending、清空 confirmed_at 并重新确认。当前后端源码已见该实现分支但未验证；“每次 fetch 无条件旋转 token”是本轮中间方案，superseded。确认必须匹配保存的 token/cursor；keep_local_only 忽略客户端 snapshot token，并将请求副本的 snapshot cursor 归零用于保存/审计，不可信超前 cursor 不能阻止关闭同步；回执仍返回真实 server cursor，用户选择不能被迟到请求覆盖。
- `0005` 将新提醒 SQL DEFAULT 和同步 insert 缺值默认统一为 30，不执行旧值 UPDATE，部分 update 保留旧值。该 NAS migration 是数据库结构/行为变更，不影响本地 schemaVersion。
- `change_log` 全局 `BEFORE INSERT FOR EACH STATEMENT` trigger 在 identity 分配之前取得事务 advisory lock，持锁至 commit/rollback；identity sequence 强制 `CACHE 1`，防止跨连接缓存区间打乱 cursor 顺序。所有家庭共用序列，因此不能改成家庭级锁；直接库存写入和 sync 写入都走 change_log。不能推断该措施已修复部署前的历史漏读。
- 部署前备份、暂停相关写入并排空/重建旧连接，避免旧事务与已缓存 sequence 值绕过新保证；按现有 migration runner/checksum 机制执行。全局串行化降低写吞吐并可能增加等待/死锁压力，必须在真实 PG16/NAS 测量。补偿回滚使用新的 migration，不删除历史或直接篡改 `0005`；禁用排序措施需暂停同步并评估完整重同步，不静默退回有漏读风险的旧行为。

### 验证与边界

后端 CI 已加入 PG16 service，配置 `MOMO_TEST_DATABASE_URL`，运行入口为 `go test -count=1 ./...`/`go vet ./...`；真实 PostgreSQL 测试是 opt-in（URL 缺失则 skip），源码契约和模拟 DB 测试不是真实并发测试。本机缺 Flutter/Dart/Go/gofmt/Docker/psql，本轮 Flutter/Go/PG/CI/设备验证尚未运行。当前状态：**已批准，代码已落盘并完成源码复核，测试/验收未执行，不可据此声称生产可用**。历史、分类与 HA 联动缺口保持原范围，已执行的脚本/YAML/空白与326条非package目标存在性结果已记入VALIDATION，代码/CI/实机结果仍待补充。


## 2026-10-07 code review P1 实现补充（未运行验收）

NAS 初始量定义为累计入库的安全下界：restock 在锁定旧行上增加 initial，consume/discard 不减少；0006 以保留历史的方式补修偏小下界并发布版本化完整日志，客户端保持 `quantity <= initial_quantity` 校验。
冲突 resolution 回执不是原 outbox command 的 accepted 回执：保留旧失败记录，用 app_settings 匹配结算证据解除特定阻塞；同事务持久 scope 刷新 revision。原幂等命令不再发送。完成 bootstrap 后也须 fetch 新快照并确认，不能靠 keep_remote 后的空 pull 收敛乐观库存。完成业务事务比较精确 revision、checkpoint、mode 和 scope 静默，再原子提交 cursor 与清理标记。权威 snapshot 允许商品/采购与 tombstone 同版本纠正，普通增量不放宽。迁移、兼容、回滚与测试限制详见 `docs/IMPLEMENTATION_DECISIONS_2026-10-07.md` 第 8 节；保留现有 UI，只接原按钮与错误/待刷新反馈。

## 2026-10-08：打包失败诊断与最小修复设计（未实施）

### 目标、证据与范围

目标：恢复 AC-008 的分析、测试、Android/iOS 构建及后续发布链路，不撤销既有会话隔离、同步冲突和快照保护。本节为诊断及拟实施方案，不代表代码已修复。

- 核实的失败运行：[GitHub Actions #25](https://github.com/DavisDing/MomoBox/actions/runs/37746191082)，2026-10-08 15:52:55（Asia/Shanghai）启动，attempt 1，main 提交 `0d52280c4f7d65af2c8c9077a9a57aec78be7cc9`；本地 HEAD 与其一致。
- [Flutter job](https://github.com/DavisDing/MomoBox/actions/runs/37746191082/job/113208174224) 在 `flutter analyze` 失败：30 个 error、21 个 info，共 51 项。单元测试及 Android debug build 未执行。
- [iOS job](https://github.com/DavisDing/MomoBox/actions/runs/37746191082/job/113208174092) 完成 SDK 选择、依赖解析、Drift 生成和 config-only；实际构建在 Dart kernel 编译阶段因下述两处业务源码错误失败，随后 Xcode 退出码 65。现有证据不支持将该错误归因于签名、CocoaPods 或 Xcode SDK。
- [后端 job](https://github.com/DavisDing/MomoBox/actions/runs/37746191082/job/113208174102) 的 Go 测试（配置 PG16 测试 URL）及 vet 通过；Prepare pipeline 也通过。Release 包和镜像/Release 发布被前置失败阻断，均 skipped，不是 Docker 构建失败。
- 两处编译错误在合并前的 `1ad1cc8` 已存在；这些文件与合并后的 HEAD 无内容差异。因此不能把本次失败认定为合并丢失修复。

范围外：业务/UI 重设计、依赖升级、数据库迁移或清理、放宽权限/版本/cursor 校验、修改 CI 门禁、提交/推送或部署。当前仅更新本设计文档。

### 拟拆分修复任务与入口

1. **同步编译阻塞（P0；两个 App 平台共同根因）**
   - `lib/application/sync_scheduler.dart:219`：`_execute` 的命名参数组关闭 `}` 后还有逗号，触发 `expected_token`。按正常多行形参格式保留 `automatic` 必填项和调用契约，逗号放在命名参数组内，不改调度行为。
   - `lib/application/sync_engine.dart:395`：`mode` 为 `String?`，现有字符串白名单判定不足以令分析器在该调用点提升为 `String`。在既有拒绝分支显式检查 `mode == null`，然后保留 `join_and_merge/create_new_family` 白名单，非空后才推送/刷新。不得默认为某个同步模式，也不放宽 `_refreshSnapshotAfterPush(String mode)` 的接口。
   - 保留 push 前刷新标记、事务内模式复核、网络返回后的 checkpoint/revision 比较、keep_local_only 的中断能力；不为通过编译移除竞态保护。
2. **测试编译阻塞（P0；不涉及业务模型变更）**
   - 27 个 `ambiguous_import` 来自 Drift 和 flutter_test 同时导出的 `isNull/isNotNull`。涉及 `test/application/media_service_test.dart`、`test/application/sync_outbox_repository_test.dart`、`test/data/backup_migration_boundary_test.dart`、`test/data/conflict_authoritative_snapshot_test.dart`、`test/data/inventory_authoritative_snapshot_test.dart`。
   - 建议仅在这些测试的 Drift 导入使用 `hide isNull, isNotNull`，保留 matcher 断言；逐文件检查 SQL 表达式调用，必要时采用前缀，不能删断言或排除测试文件。
   - `test/data/backup_migration_boundary_test.dart:523` 创建 `SyncStatesCompanion.insert` 缺少必填 `updatedAt`。使用固定 UTC 测试时间补齐 fixture；`SyncStates.updatedAt` 在现有表定义中无默认值，不修改 schema 或生成文件来适配测试。
3. **现有 lint 清理（P1；随同修复，保持 analyze 门禁）**
   - 13 个 `curly_braces_in_flow_control_structures`：为日志指定的 scheduler、outbox repository、NAS account controller、home/smart home/sync settings screen 分支补花括号，保持 early return 和回执保留条件完全不变，不改页面布局。
   - 7 个 `use_super_parameters`：仅调整 media/sync business adapter/sync engine/home HA 测试子类的构造器转发，保留附加构造参数。
   - 1 个 `unnecessary_import`：删除 `test/presentation/backup_operation_lock_test.dart` 已由 Flutter services 提供的重复 typed_data 导入。
   - 不通过 `--no-fatal-infos`、ignore、排除目录或关闭测试门禁掩盖问题。

任务 1、2、3 可按文件所有权拆分；任务 1 和任务 3 都涉及 scheduler，宜交同一实施者以免互相覆盖。不新增模块、依赖、数据契约或页面状态。

### 验收与下一阶段入口

实施后先执行平台壳生成、`flutter pub get`、`dart run build_runner build --delete-conflicting-outputs`，再执行以下顺序；SDK 缺失时须由 CI 验证，不能将源码复核当成功：

1. 使用与本次 CI 对齐的 Flutter SDK（日志为 stable 3.47.6），检查变更文件格式并运行 `flutter analyze`：退出码 0，已知 51 项消除，不增加 ignore。
2. 运行相关同步、outbox、快照、备份回滚、媒体、账号会话、HA 和备份锁回归，再运行 `flutter test --reporter expanded` 全套，保持原有测试断言。重点确保 null/非法模式不推送、不自动确认、不推进 cursor，合法模式仍能刷新；运行中 keep_local_only 不死锁。
3. 运行 `flutter build apk --debug` 和现有 iOS unsigned xcodebuild（保留 Xcode 27/iOS 27 下限）；两者必须实际成功，不以 config-only 代替构建。iOS 无签名构建通过也不等于真机安装验收。
4. 新提交须全套 CI 通过，再核实版本化 APK/AAB、NAS Compose/env、校验和及双架构镜像实际产出；当前后端 job 的成功不能替代新提交或发布验证。

当前诊断与修复入口明确，无新增业务决策待确认；**进入业务代码实施仍需用户明确要求**。本轮未修改业务代码、未重跑 CI、未提交/推送。建议在新 CI 通过后为 AI_CONTEXT/VALIDATION 增补按 commit/run 标识的验证记录，不把历史“未验收”整段改成“全部通过”。


### 2026-10-09 复核：run #26 仍失败，修复尚未实施

- 证据：[GitHub Actions run #26](https://github.com/DavisDing/MomoBox/actions/runs/37755341512)，main commit `02513dd6018aba9ab45b5d5ebda27f3437b2f3a1`；运行发生于 **2026-10-08 17:15:04～17:22:47（Asia/Shanghai）**，不是10月9日新触发的构建。10月9日查询时仍为最新一轮。
- 本地同一commit与上一轮 `0d52280` 的差异仅为 REQUIREMENT/DESIGN 文档；`lib/`、`test/`、`backend/`、CI和部署配置未变化。因此本轮不是文档改动引入了新编译错误，而是上述最小修复设计尚未实施。
- iOS日志仍定位到 `lib/application/sync_scheduler.dart:219` 的命名参数组结束后多余逗号，以及 `lib/application/sync_engine.dart:395` 的 nullable mode 参数；静态分析仍报告51项。保留上述源码guard、测试导入/fixture及lint修复方案，不通过改SDK、放宽检查或删除用例绕过。

| 当前证据范围 | run #26 状态 | 不能据此推断 |
| --- | --- | --- |
| Prepare pipeline | PASS | 不等于App可编译 |
| Flutter static analysis | FAIL（51项） | 不等于单元测试已运行 |
| iOS unsigned build | FAIL（Dart编译） | 不能认定为签名或SDK缺失问题 |
| Backend test / PostgreSQL regression / vet | PASS | 不等于Docker镜像已构建或NAS部署验收通过 |
| Flutter unit tests / Android debug build | SKIPPED | 不能记作通过或已打包 |
| Build release packages / Publish image and GitHub Release | SKIPPED | 没有本轮成功发布证据 |

本次只复核并记录诊断，未修改业务代码、未重跑CI、未提交或推送。下一阶段需用户明确要求实施最小修复包；本机SDK仍缺失，实施后的运行验证以同一修复commit的CI结果为准，发现后续错误需继续定位，不能承诺消除当前51项后全部构建必然通过。


### 2026-10-09 实施补充：用户已授权最小修复，待运行验证

用户本轮明确要求“修复”，现已从上述设计进入最小代码修复；此前“未实施”与run #26失败状态保留为历史证据，不代表修复后的运行结论。

- `_execute` 使用合法的命名参数声明，消除结束参数组后的多余逗号；同步刷新分支明确拒绝 `mode == null`，仍仅接受 join/create。确认流程不进入执行队列，keep_local_only中断、checkpoint/revision、事务及cursor保护均保留。
- 五个测试文件仅隐藏Drift的顶层 `isNull/isNotNull`，保留matcher断言；备份回滚fixture补固定UTC `updatedAt`，不改schema/生成文件。对13处多行控制语句补花括号、7个测试构造器使用super参数，移除一个重复导入，保持控制条件/回执判断不变。
- `test/application/sync_engine_test.dart` 新增四组参数化回归：空值/非法mode × 有/无pending命令；断言不push/bootstrap-confirm/pull、不应用暂存快照、不推进cursor、不改变pending原请求/幂等key/尝试次数。原合法join/create、keep_local_only迟到快照及并发中断用例保留。
- 本次未改页面布局、依赖、数据库定义、后端、部署配置或CI门禁，也未修改D-01～08/DR待决边界。

已实际通过平台准备、发布版本计算及NAS脚本回归、相关shell语法、workflow/Compose YAML解析、332条非package/non-generated本地Dart引用路径与差异空白检查；原测试断言行保留及针对性源码检查通过。这些轻量检查不能证明Dart语法、类型、测试或打包通过。

**NOT_EXECUTED**：Dart format/analyze、Flutter全套及新增四组测试、Android/iOS打包、Go/容器运行验证。本机PATH与所检查常见SDK位置未找到Flutter/Dart；未安装依赖、未提交/推送、未重跑CI。下一步按上述验收顺序验证同一修复commit，不能沿用旧run #26或后端PASS证明本次App修复已通过。详见 `docs/VALIDATION.md` 同日记录。

# 15. 当前App/NAS收尾设计与验收映射（2026-10-08）

本节记录 2026-10-08 的收尾设计。当前自动接入、后端媒体处理和数据库启动门禁分别见第 47 节、第 64～66 节和第 7 节。

## 15.1 模块责任与修改入口

复用现有分层，不添加“恢复中心/通用任务总线”等架构层。下面是当前代码职责及后续修复入口，不表示这些入口已经通过编译和运行验收。

| 模块/入口 | 责任 | 禁止承担的隐含责任 |
| --- | --- | --- |
| `lib/application/inventory_service.dart`、`data/repositories/inventory_repository.dart` | 校验数量/FEFO，提交业务及outbox，适配权威库存 | 不从UI或AI直接写数量，不以远端snapshot覆盖未解决本地意图 |
| `lib/application/nas_auth_service.dart`、`services/nas_credentials_service.dart`、`data/nas/nas_api_client.dart`、`presentation/controllers/nas_account_controller.dart` | endpoint/session生命周期、刷新单飞、安全存储及账号反馈 | 不清业务库；不将Token来源绑定当业务工作区/灾备身份 |
| `lib/presentation/controllers/providers.dart`、`lib/app/momo_box_app.dart` | 同数据库装配、被动构造scheduler、App start/stop与会话/队列重绑 | provider构造不偷偷发请求；测试独立override不能触发无意自动同步 |
| `lib/application/sync_scheduler.dart`、`sync_execution_coordinator.dart` | 前台触发/合并/延迟与有界续跑；同DB实例/scope串行run/bootstrap | 不重新排队rejected，不以deferred自触发，不宣称跨进程锁/常驻后台 |
| `lib/application/sync_engine.dart`、`sync_business_adapter.dart`、`data/repositories/sync_outbox_repository.dart` | 兼容、claim/push/pull、checkpoint、结算/快照及cursor安全 | 不绕过mode/冲突、不把resolved冒充原命令成功，不跨历史盲重放 |
| `lib/data/nas/nas_sync_api.dart` | DTO/HTTP/超时与会话有效性检查 | 无调度/业务库写入；Token provider返回null不回退旧Token |
| `lib/presentation/screens/sync_settings_screen.dart` | 手动同步、模式确认、冲突处理及真实进度/错误 | 不直接另起独立runOnce，不将partial报告标完成，不替用户选bootstrap |
| `lib/application/media_service.dart`、`data/repositories/media_repository.dart`、`services/media_storage_service.dart` | 文件+元数据、OCR/重关联/清理序列化 | 不上传原图/搬迁附件，不把一天草稿保护当长期归档 |
| `lib/presentation/screens/settings_screen.dart`、`application/backup_service.dart`、`data/repositories/backup_repository.dart` | 通知恢复、备份owner锁、验证/净化与事务导入 | 不在备份中携带身份/队列，不用测试通知状态刷新清业务通知 |
| `backend/cmd/momo-backend/`、`internal/platform/` | 配置/组装、HTTP drain、DB/健康探测、migration | serve/health目前不证明schema readiness，不能按健康自动批准恢复开放 |
| `deploy/nas/docker-compose.yaml`、`deploy/nas/scripts/` | 双服务/固定镜像、备份/恢复/更新和目录锁 | 目录锁不冻结业务写入，不提供跨主机fencing或无损恢复保证 |

## 15.2 关键数据流与一致性边界

### A. 本地操作 → 幂等推送 → 权威收敛

1. 用户/已授权AI计划经业务服务校验，Drift业务写入与需要的outbox同事务提交；单机无NAS仍可完成库存，原有数据不会因连接失败消失。
2. scoped已提交pending请求变化触发300ms debounce；启动/恢复、750ms网络恢复debounce及前台约1分钟检查复用scheduler。计时是当前源码参数，不是产品SLA。
3. 同DB实例/scope的runOnce与bootstrap通过coordinator串行；同引擎重入合并。confirm保留中断能力，不能放进同一排队锁造成keep_local_only与悬挂bootstrap死锁。
4. 引擎检查就绪/退避、capabilities 1/1、当前会话和已选mode后才claim/push；每批最多100，未知回执保留原operation/change ID和key。
5. 需权威快照时先事务持久化refresh_required，再推送；scope静默后fetch一致快照并confirm当前checkpoint。事务内前/后复核mode、pending、冲突刷新revision，业务/数量/version/完成标记/cursor原子提交。
6. maxPush截断、失败审计、未解决冲突保护scope；只有`hasMorePending`或无deferred且`hasMoreRemote`才250ms有界续跑（最多8轮），后台/offline/dispose停计时。达到边界保留队列，不伪造完成。

### B. 增量拉取与页面错误

先整页结构验证，确认排序、ID唯一与nextCursor进度后才调用业务适配；应用变化与相应receipt/安全cursor按既有事务边界提交。已安全应用的前序变化可保留，后续冲突/未支持变化必须停止在安全cursor，不跳过它，不声称整页/整轮成功。

单run至多100页，剩余页返回hasMoreRemote并有界续跑；尾页前不更新整轮lastSuccessAt。scope未静默时不以普通pull规避snapshot保护；普通实体upsert不转成库存命令。epoch尚未实现，该流程只适用于既有同历史会话。

### C. 登录/切服务器/退出

规范化endpoint（scheme/host/port/path）匹配安全存储binding；凭据写入有序并以binding作为提交标记。请求与页面均绑定session generation，切换/登出立即失效；旧传输实例只读取原会话，不借新服务器Token执行旧请求。存储失败和晚到刷新也不重新启用旧会话。

这只保护网络/凭据边界。当前商品/批次并非按workspaces分库，切家庭后如何处理已有业务是D-02；同URL旧dump恢复是D-07。两者不能靠清Token、清cursor或自动bootstrap替代设计。

### D. 媒体、通知与核心JSON

媒体操作在同isolate共享队列内完成保存、metadata/关联、OCR或删除/reconcile；异常按现有补偿处理，保留草稿与失败证据。通知授权/恢复读取最新真实库存和确认记录后重算，业务操作不依赖系统权限成功。

JSON导入：owner锁覆盖picker→确认→校验→事务→报告/分享，退出仅由owner释放；先格式/数量/净化检查再整批事务补缺，SQL异常回滚并保留目标身份。导出不是媒体打包/灾备加密，聊天文本隐私提醒必须保留。

## 15.3 UI操作与必要状态（不改既有视觉）

本表定义状态语义，不要求新增页面或改变enum/布局；优先用既有状态栏、消息、按钮忙态和冲突入口呈现。

| 场景 | 用户可做什么 | 必需反馈/保护 |
| --- | --- | --- |
| 未配置/未登录 | 配置、显式登录；继续单机 | 不宣称NAS在线；旧凭据无binding提示重新登录 |
| bootstrap待选择 | 查看可选模式并确认；可保持本地 | 不默认选项；“确认成功”不等于“数据已合并” |
| 同步执行中/有余量 | 手动尝试合并当前请求；看进度 | 防重复；partial、hasMore与deferred区别显示，旧会话报告丢弃 |
| 不兼容/认证失败/退避 | 看原因、重新认证/换兼容版本/待退避后重试 | 不清队列，不以手动按钮绕过安全条件 |
| 冲突/结算待刷新 | 服务端接受后本地结算/恢复原回执；拉新快照 | 保留失败审计；库存/HA不伪造通用manual_merge/keep_local |
| 权限拒绝/恢复 | 打开系统设置，返回后补检 | 用最新数据重算；通知失败不妨碍库存 |
| 备份忙/取消/失败 | 取消、看范围/隐私/结果；结束后重试 | owner互斥与mounted检查，取消不留锁，格式/SQL失败不部分导入 |
| HA无权限/离线/不支持/在途 | 可用typed手动操作或明确未发送 | 不用Mock翻转设备，不让迟到旧controller结果覆盖新设备状态 |
| NAS灾备恢复 | 当前只读保留现场并按独立处置计划操作 | epoch审阅UI未实现；不可用设计稿假称已有恢复功能 |

原有导航、卡片、电源控件、主题受保护；scene/script/联动看板在第9节是方向结构，未接通部分只能说明不可用。任何灾备新UI需随D-07单独批准视觉例外。

## 15.4 需求—设计—验证映射

测试路径是源码入口，不是已通过证据；编译阻塞修复前不要将“有测试”记为PASS。

| 验收 | 主要设计入口 | 回归入口/额外证据 |
| --- | --- | --- |
| AC-001～004、006、009～010 | Inventory/Intake、日期与本地辅助服务 | domain/application既有测试及Android16/17、iOS27首次/升级安装与断网回退 |
| AC-005/011/018 | 提醒有效策略、确认指纹、settings授权恢复 | reminder_policy/repository/rules、notification_permission_recovery、local_notification_service测试；权限/时区实机 |
| AC-007/020 | BackupFormat/Repository与owner锁 | backup_format、backup_migration_boundary、backup_operation_lock、backup_scope；真机picker/分享取消及SQL故障 |
| AC-012～013 | SyncBusinessAdapter/Engine与精确revision提交 | sync_business_adapter/engine/outbox及快照专用回归；两个设备并发离线/冲突/迟到选择 |
| AC-014 | PG 0005/0006与migration runner | backend store/platform测试，PG16配置执行；NAS存量库升级、连接缓存、锁等待/失败演练 |
| AC-015 | NAS auth/credentials/transport/controller | nas_auth_service、nas_account_session、nas_api_client、nas_sync_api；换endpoint/登出晚到/安全存储失败 |
| AC-016～017 | scheduler/coordinator/capabilities/pull | sync_scheduler、sync_engine、sync_scheduler_wiring及sync_settings_screen；连续余页、后台/断网、provider重建 |
| AC-019 | MediaService同isolate序列化 | media_service、intake_draft_media；真实文件/元数据故障与清理重入 |
| AC-021 | NAS typed control与当前controller/权限 | home_ha_quick_actions及backend HA契约；真实成员/实体、离线/超时，无高风险副作用 |
| AC-022 | config/http_lifecycle/health与Compose | Go config/lifecycle/health测试；容器SIGTERM、长请求、慢DB及模板密钥拒绝 |
| AC-008 / REQUIREMENT第12节 | pipeline与平台脚本 | 同commit全部CI、APK/AAB/镜像/附件校验和；安装签名/设备记录独立 |
| D-02～D-07（未批准） | 独立工作区/首次导入/时区/运维/DR设计 | 先确认与细化迁移，再实施/故障注入；不列为现已通过AC |

## 15.5 拆分与先后关系

1. **编译修复包**：同步源码语法/nullable guard、测试导入/fixture、lint，按同日诊断拆分；共享scheduler由同一owner改。严格不改变mode/回滚保护，先恢复全量CI。
2. **App验收包**：单机/媒体/通知/JSON/会话/调度回归与设备验收；测试故障不删用例，针对真实原因小修。
3. **NAS验收包**：当前PG测试与多设备、权限/HAtyped control验收；首次基线/工作区/时区范围先确认D-02～04，不混入编译修复。
4. **运维/灾备设计包**：D-05～07定案后才细化停写、readiness、恢复阶段和epoch协议。当前5项运维风险详见NAS_OPERATIONS_REVIEW，当前仅设计，不自行改脚本、secret或数据库。

包2/3可按独立环境并行，但正式交付都依赖包1和D-01；D-07还依赖D-02/03及配套密钥/历史策略，不能先开放自动重初始化。建议优先单机与已接入窄增强，不以赶Release绕过未决隔离问题。

## 15.6 重要风险、待决及AI_CONTEXT更新建议

- **高价值阻塞**：未编译的源码无法进入设备验收；全库未按工作区隔离可能把原家庭数据带到新scope；首次基线/分类出站/历史缺口不能用清cursor“补齐”；UTC转换可能改变date-only含义。分别按诊断和D-02～04处理。
- **运维边界**：在线dump后仍可有成功写入、restarting旧容器可能漏停、restore退出trap无条件重启、旧schema/会话/历史可能被恢复开放、HTTP原端口可能绕过代理。均是源码条件化风险，不是现场事故结论；最终备份/停写与失败隔离/候选库/epoch/TLS拓扑按D-05～07确认。
- **性能与可用性**：全局cursor锁跨家庭竞争，health不等于migration readiness；连接池、请求体/日志/附件与实际备份容量预算应在目标NAS测量后定案（D-08），不编造吞吐、内存和RPO/RTO承诺。
- **分发**：D-01需核对自动GitHub Release可见性及私有主题资源，构建通过不代表允许公开分发。本文不自动停/改流水线或批准授权资源替换。
- **长期上下文建议**：AI_CONTEXT中“未验收”须按范围保留；可在实际确认后补“main 0d52280 / run #25 后端PG配置下测试+vet通过、App失败、发布skipped”的证据索引，并强调endpoint binding不隔离业务工作区、health不验证schema/epoch。该证据是临时进度，优先进VALIDATION，不大改长期事实。

本次文档完成到“范围、职责、数据流、验收入口与建议明确”；D-01～08/DR方案尚未定案，不能称全部实施就绪。下一阶段仅在用户明确要求后开始对应实现，并在确认的数据/运维边界内工作。


## 16. 2026-10-10：run #28 测试阻塞诊断与最小修复设计（未实施）

### 16.1 目标、证据与本轮边界

目标是恢复现有测试门禁，使同一修复提交能进入 Android 打包与正式发布；不是增加产品功能。本轮按架构设计角色仅更新设计和验证记录，不修改 lib/test、依赖、数据库、UI、CI 或部署资产，不提交、推送、重跑或发布。

本轮查询最新返回的 [run #28](https://github.com/DavisDing/MomoBox/actions/runs/38010226751) 对应 main `c304100216427c18e771fd86247d2a6fef20a32e`，运行时间为 **2026-10-10 08:42:53～08:55:58（Asia/Shanghai）**，本地 HEAD 同 SHA，调查开始时工作区干净。run #27 的重复导入修复已经包含在该提交，不能再以旧静态分析错误解释本轮失败。

| 阶段 | run #28 实际结果 | 解释边界 |
| --- | --- | --- |
| Prepare pipeline | PASS | 平台/发布版本/NAS 脚本检查通过，不是部署验收 |
| Flutter static analysis | PASS | 日志显示 No issues found；SDK stable 3.47.7 |
| Flutter unit tests | FAIL | 出现失败用例，10 分钟后步骤超时终止；无全套完成结果 |
| iOS unsigned build（Xcode 27） | PASS | 不等于签名、安装或真机验收 |
| Backend test / PostgreSQL regression / vet | PASS | 不等于镜像发布或真实 NAS 验收 |
| Android debug / release packages / publish | SKIPPED | 被测试失败阻断，不能归因为已发生的 Android/Docker 构建错误 |

### 16.2 已确认错误与调查限制

1. **HA Widget 测试退出残留定时器（已确认）**：日志定位 `test/presentation/home_ha_quick_actions_test.dart` 的“真实状态和 typed turn_on；命令完成前不翻转”，退出调用在第 710 行。零时长、非周期 FakeTimer 的创建栈是 `StreamQueryStore.markAsClosed → QueryStream cancel → StreamProviderElement.dispose → ProviderContainer.dispose → ProviderScope unmount`。因此这条日志直接指向 Drift 查询流取消后的异步清理，不是 SyncScheduler 一分钟周期定时器的证据。源码 `_pumpHome` 创建真实内存数据库，并将关闭注册为 tearDown；用例最后卸载 Widget，但没有再推进一轮清理。
2. **备份测试清理阶段未初始化变量（已确认，原始触发原因待补证）**：日志还显示 `LateInitializationError: Local 'originalPicker' has not been initialized`。`test/presentation/backup_operation_lock_test.dart` 在 setUp 第一条读取 `FilePicker.platform`，随后才赋值 `originalPicker`，tearDown 无条件恢复它及删除临时目录。初始化失败可导致清理再抛异常并掩盖首错；但当前日志不能确认 FilePicker 注册失败就是首错。
3. **其他失败及总超时（未完成归因）**：可见进度到 `+345 -23` 后最终触发 10 分钟超时；这不是全套汇总，也不是 23 个独立根因。连接器返回内容中段明确含 `86373 chars truncated`，其中可能包含其他失败。公开日志下载 API 返回 403，未登录浏览器要求登录才能读取日志；未获取凭证或绕过限制。不得将上面两项当作所有失败原因，也不得断言 Drift 清理就是 10 分钟挂起的原因。

### 16.3 拟实施工作包及修改入口

| 工作包 | 独占修改入口 | 建议方案及保护条件 |
| --- | --- | --- |
| T-01 HA 测试资源生命周期 | `test/presentation/home_ha_quick_actions_test.dart` | 先单文件复现；把卸载、流取消后的有界 pump、资源关闭集中到现有测试辅助入口。只刷新已取消订阅产生的清理任务，不对未完成 HA 命令或持续动画无限 pumpAndSettle。失败路径也必须执行清理，数据库在消费者卸载后关闭；保留真实回执/无提前翻转/权限断言。 |
| T-02 备份测试初始化与失败清理 | `test/presentation/backup_operation_lock_test.dart` | 先恢复首错日志，再判断是否需要在测试入口按锁定插件 API 注册平台实现。对实际取得的旧 picker、实际创建的目录与已安装 mock 分别记录初始化状态，条件清理并可靠恢复；禁止以捕获异常、skip 或删除断言隐藏未注册问题。未完成 share/picker gate 在测试收尾显式完成或按可控取消语义释放。 |
| T-03 全套失败/挂起归因 | 完整 CI 日志及剩余失败文件，范围待列明 | 在具备同 SDK 的环境先逐文件复现；输出每条失败的文件、名称、首个异常和终止状态。对 Completer 未释放、fake clock/真实 I/O 等待、provider teardown 分别验证，不能仅增加 CI 超时。与 T-01/T-02 不交叉改文件；新增业务源码修改须有对应错误与回归证据。 |

T-01、T-02可独立实施；统一验收依赖 T-03 完整失败清单。优先修测试夹具和清理契约，不为测试更改业务语义。如果复现证明确有生产生命周期错误，单独记录修改入口与影响后再实施，不能从当前清理栈直接推导生产数据丢失。

本方案不引入新模块、表、API 或依赖；保留真实业务数据读取、backup owner lock、HA typed command/服务端回执、同步 checkpoint/revision/cursor 与 keep_local_only 中断保护。需求 AC-008、AC-020、AC-021 和 REQUIREMENT 第12节仍适用，不降低验收门槛。

### 16.4 验收顺序、异常与停止条件

1. 获得完整失败日志或在 Flutter stable 3.47.7 环境重现全部首错；不得仅依据截断输出批量改代码。
2. T-01/T-02单文件退出成功、所有原断言保留，无 pending timer、未初始化清理或悬挂 gate。验证失败中途退出也能释放资源，不能只测成功路径。无需网络、真实文件选择器或真实 HA 设备。
3. 相关 Widget/调度/备份/会话回归及 `flutter analyze` 全部成功，再运行现有 `flutter test --reporter expanded`；全套应在既有10分钟门限内正常结束，不能关闭计时器断言、跳过失败测试或增加全局 ignore。
4. 同一修复提交的 CI 要实际完成 Android debug、iOS unsigned、后端验证；正式交付再检查 APK/AAB、SHA256、Compose/env 附件及双架构镜像的实际产出。iOS/backend 的当前成功仅属于 `c304100`。
5. 设计交付后停止；本轮运行验证为 NOT_EXECUTED，本机 PATH 无 Flutter/Dart/Go，不安装依赖。需要用户明确进入实施阶段后才改测试/源码。完整日志或可复现 SDK 环境是验收依赖，不是产品需求变更；D-01～08不在本次决定范围。

AI_CONTEXT 更新建议：长期验证门禁无需变化；本次按 SHA/run 的进度记入 VALIDATION。只有修复验证后再补对应证据索引，不把单次 iOS/backend 通过写成 App/NAS 全部已验收。


### 16.5 2026-10-10 实施补充：用户授权修复，待 Flutter 验证

用户明确要求“修复问题”后实施 T-01/T-02 的最小测试夹具修改；16.1～16.4 的“未实施”保留为先前设计阶段记录，不作为当前修改状态。

- 备份锁测试在 suite 入口调用现有 `FilePickerIO.registerWith()`，再保存/替换 FilePicker.platform。核对 file_picker 8.3.7 发布源码确认 platform 是 late 静态实例，Widget 测试未注册时直接读取会抛错；registerWith 仅安装已有 method-channel 实例，不执行真实文件选择。原实例和临时目录按实际初始化状态清理，避免 setUp 失败后 tearDown 再抛未初始化错误。
- 首页/家居 Widget 测试统一调用 `_unmountHome`：卸载后有界 pump 处理 Drift 的零时长流清理任务；在辅助入口注册失败路径清理，按逆序先卸载消费者，再在 runAsync 的真实异步区域等待数据库关闭。新增重复卸载清理回归，保留所有原测试名称与断言，不替换真实回执和权限检查。
- 未改 lib、业务语义、数据库定义、UI、依赖、后端、部署资产或 CI。T-03 其他失败/整套超时仍待完整日志或同 SDK 复现，不能以这些改动宣称全套已修复。
- 本地轻量检查实际通过，运行证据见 VALIDATION。本机无可用 Flutter/Dart；.dart_tool 仅残留已不存在的临时 SDK/cache 路径，不代表工具可执行。Flutter analyze、单文件/全套 tests、Android/iOS 和发布均 NOT_EXECUTED；未提交、推送、重跑或发布。


### 16.6 run #29 补充修复与验证依赖

本地/远端 `d18f87d` 已包含16.5，但run #29测试仍失败。新增证据指向认证测试http.Response中文默认Latin1编码，以及slow-pull周期timer和App卸载的Drift清理timer；本轮仅修对应三份测试夹具并增加UTF-8往返回归，保留生产业务逻辑和CI门禁。认证gate超时先消除响应构造异常，未证明另有生产死锁；备份锁第一用例的停止位置尚需运行复现。

临时官方Flutter3.47.7已可用，但enforce-lockfile失败，现有配置与锁文件缺少7项依赖。普通pub get会按现有约束解析缺项并写锁文件，必须先取得明确依赖变更许可；当前不通过间接配置修改绕过该限制。验证细节见VALIDATION，未达到全套Actions恢复条件。


### 16.7 2026-10-10：授权补齐锁文件与测试异步边界修复

用户明确回复“更新吧”后，仅补齐现有 pubspec 约束缺失的7个锁条目：connectivity_plus 6.1.5、connectivity_plus_platform_interface 2.1.0、nm 0.5.0、url_launcher 6.3.3、url_launcher_android 6.3.33、url_launcher_ios 6.4.2、url_launcher_macos 3.2.6。原锁条目及SDK约束逐项比较未变化，pubspec.yaml不变；不做广泛依赖升级。严格 enforce-lockfile 已实际成功。

实际复现后，本次修改限于锁文件及9份测试，未改lib、后端、schema、UI或workflow：
- App调度与备份测试的受控Future、Drift订阅与写入保持在Widget fake zone；只把真实SQLite/文件IO和平台初始化交给runAsync。有界交替事件循环与零时长pump，保留299/1ms debounce、真实outbox及备份owner断言，避免跨zone等待死锁或迟到Snackbar访问已销毁页面。
- 首页及同步设置页在测试body结束前显式卸载并pump(Duration.zero)，处理Drift Timer.run清理；不以只调用pump()或测试收尾后addTearDown替代绑定不变量检查前的清理。同步设置页受控回执按需创建，真实数据库操作完成后再检查状态；回执更新重建折叠卡片时，测试重新展开后验证恢复按钮，不改生产页面。
- 通知测试在mount内构造调度队列、stream/provider，平台initialize单独runAsync，避免真实zone的Future与fake clock互等；排程/过滤与失败恢复仍使用真实逻辑。
- NAS账号会话中文JSON夹具显式UTF-8；可注入null/非法字段的Map/List显式声明允许的类型，使异常输入真正到达被测边界而非先在夹具赋值时报错。
- 数据库时间戳断言转UTC后比较同一instant，保留精确时间、tombstone及成功时间屏障检查，不调整业务日期契约。

本地Flutter3.47.7实际全套687项成功，默认时区与UTC各一轮；analyze零问题。现有测试名称和断言数量检查未减少；无skip、全局ignore或超时放宽。执行证据和先前失败/中断记录见VALIDATION。远端最新run #30仍针对244174c失败，本次未提交/推送；Android/iOS、后端及发布需要包含本次修改的新SHA独立验收。长期AI_CONTEXT无需因临时测试环境或单次本地通过重写。

## 17. 2026-10-11：既有能力安全缺口补齐

### 17.1 范围与授权边界

用户要求“把要补齐的先补齐”，本批次仅补发布签名配置、数据库启动版本门禁、升级最终备份及恢复失败隔离。复用现有平台生成/发布链路和NAS脚本；不增加业务功能、依赖、schema或UI，不执行提交、推送、发布、部署或真实恢复。起点为`f2d9fea`，此前run #31成功仅属于该SHA，不能作为本批次的验收证据。

D-06采用只读migration身份检查和失败保持停机的窄安全加固，不代表D-05网络拓扑、D-07完整灾备或D-02～04数据归属/迁移/时区已批准。未决产品选择仍保留NEEDS_CONFIRMATION。

### 17.2 修改入口、数据流及关键异常

| 入口 | 本批次方案 | 保护与边界 |
| --- | --- | --- |
| `backend/internal/platform/schema_check.go`、CLI `schema-check`及`serve` | 只读repeatable-read读取migration ledger，对照镜像migration文件的版本/名称/checksum；serve在监听前校验 | 缺表、缺migration、未知新版本、重复或不匹配即拒绝；保留已限定的legacy兼容，不写ledger、不迁移。仅证明记录身份，不验证实体结构、数据完整或restore epoch；现有health响应不改 |
| `deploy/nas/scripts/update.sh`及`backend-isolation.sh` | 原在线预备份→拉取镜像→停服务并核对包括restarting在内的项目容器→最终备份→migration→schema-check→启动与health | 最终备份失败不退回在线dump继续；失败/信号后核验隔离，无法证明任务终止则保留锁。只覆盖该Compose项目，其他写入者须运维隔离；显式skip-backup仍是调用方承担的例外 |
| `deploy/nas/scripts/restore.sh` | dump预检和确认→核验停机→现有单事务恢复→schema-check；任何结果都不自动重开服务 | 成功退出只代表恢复和ledger核对完成；旧会话、cursor与离线意图未解决，不把health或checksum当恢复准入。独立候选库/epoch尚未实现，不自动清库、cursor或outbox |
| 发布job与`scripts/ci/android-release-signing.py` | 平台生成后，从CI secrets读取固定签名key和期望证书指纹；验证配置后注入正式release签名；APK/AAB实际签名和指纹核验后才上传 | 缺失/部分/错误密钥或指纹不匹配则阻断正式发布，不降级debug签名。PR/debug/iOS unsigned验证不需要密钥。临时文件权限收紧，失败和job收尾清理，不输出密钥/密码 |

### 17.3 验收与交付依赖

- NAS脚本用无Docker的故障注入覆盖pull、最终备份、stop/枚举、migration、schema、health、restore及信号；必须另外做真实Compose/PG/NAS演练，模拟PASS不等于生产验收。
- 后端纯单元覆盖migration身份、legacy兼容、取消和读失败；PG条件回归验证只读查询和缺表不建表。Go/PG不可用时明确NOT_EXECUTED，不能从源码推出PASS。
- 签名夹具覆盖Kotlin/Groovy平台模板、密钥缺失/格式、证书不匹配、保密和清理；真实JDK/Android构建/签名验收另记。密钥由仓库管理员配置，不自动生成，不要求在聊天中发送秘密。
- NEEDS_CONFIRMATION：既有私装APK证书与拟用固定key是否一致及升级迁移策略；资源授权/Release可见性；灾备恢复后的epoch、撤权、数据归属和离线意图审阅。不同证书不可作为原地升级已验收，不建议为换签名卸载清数据。
- 长期AI_CONTEXT更新建议：验证通过后补“serve启动ledger门禁、restore不自动重开、正式包固定签名要求”的事实；本批次临时执行结果留在VALIDATION，不覆盖历史记录或把完整灾备写成已实现。

## 18. 2026-10-11：单活跃工作区保护（用户已选择）

### 18.1 目标与范围

用户明确采用单工作区方案，本批次补跨NAS/账号/家庭的本机业务归属保护；不实现多库/多工作区选择、自动迁移、首次全量导入、分类出站/历史、时区或restore epoch。基线HEAD已为`5258a2b`（上批由用户/外部提交），开始时工作区干净；本批次不提交、推送或部署。

### 18.2 模块职责与数据流

- `SyncWorkspaceRepository`复用本地`app_settings.sync_workspace_binding`，v1保存规范化endpoint、userId、familyId；无本地schema/依赖变化。只允许第一次显式确认和同身份幂等确认，不提供清除/改绑入口。非匹配、未知版本/损坏或多家庭旧现场失败关闭。
- identity从`NasAccountController.serverIdentity`（复用transport的scheme/host/port/path规范化）、认证user.id和当前family.id获得；不读取Token作为业务身份，不把URL当server实例UUID。
- Provider读取持久owner和当前identity，未绑定/加载/错误/不匹配均无同步API，故engine及远端冲突入口同时关闭。闭包保留当前identity，显式拒绝loading旧AsyncValue、Provider销毁后的旧客户端及当前身份变化；恢复原身份重新组装，原状态/队列不改变。
- Inventory/Shopping Repository在业务事务中重新读取持久归属决定outbox scope，而不是缓存“当前登录家庭”；已绑定即使登出或切账号也继续原工作区离线队列。持有旧Repository不会指向新家庭。纯单机无现场返回null不入NAS队列；旧单scope只保留旧scope的离线操作，不授权同步；多scope/损坏则业务与队列事务回滚。
- 同步引擎数据库-only阶段复检`NasSyncApi.assertCurrentSession`；生产business adapter的增量写入在外层事务前后核验，保留正常deferred冲突证据。snapshot完成回调在已有完整业务/完成事务内前后检查，会话变化则业务、cursor和pending清理整体回滚。旧mode/checkpoint/revision/静默保护不放宽。
- 绑定stream仅监听归属key；库存显示/提醒消费持久owner scope，不使用错身份家庭策略。归属key已有`sync_`可移植备份过滤，新增旧备份过滤夹具确保导出不泄漏、导入不覆盖目标绑定。

### 18.3 UI与异常

保留同步设置页原卡片布局，仅在概要卡增加归属提示和“确认本机数据归属”按钮。确认弹窗显示NAS/账号/家庭、不可直接改绑、非数据搬迁/非全量上传说明；取消不落盘，确认期间身份变化回滚。错身份显示暂停和返回原身份建议，本机原家庭仍可离线编辑；多旧scope/损坏提示保留现场，不提示清库。

旧现场只可通过人工来源核对绑定，familyId相同不是endpoint/账号来源证明；曾混入多个家庭的业务不靠一次绑定洗白。相同URL恢复旧dump或替换server、用户删除后重建，以及跨设备JSON首次基线仍需后续D-03/07方案。授权账号正常远端HA控制不属于本机库存迁移，HA自身会话/权限保护保留。

### 18.4 验收与停止条件

覆盖首次绑定/重复/并发确认、scheme/host/port/path/账号/家庭变化、登出/原身份恢复、旧单/多scope、损坏/版本、确认竞态、held Repository离线归属、库存命令回滚、备份隔离、旧engine/API拒绝、迟到pull和snapshot整体回滚；运行证据见VALIDATION。全量App回归与analyze必须实际成功，设备/NAS与生产升级独立NOT_EXECUTED。不实施未决迁移/restore epoch，不修改旧migration或清现存现场。

AI_CONTEXT局部更新建议：验证后登记单工作区持久绑定、离线入原scope、错身份停同步；明确不是多工作区/自动搬迁，endpoint仍非server-instance/epoch。历史“工作区隔离未实现”应按2026-10-07证据理解，不整篇改写长期文档。

### 18.5 确认收口、实现状态与下一阶段入口

2026-10-11收到用户明确答复“采用单工作区保护（推荐）”，该窄选择已经定案，不再列为待决定。当前角色为架构设计：本次收口仅核对已有改动、更新设计与验证记录，不继续修改业务代码，不进入迁移/多工作区实现。

| 状态 | 当前结论 |
| --- | --- |
| 已确认需求 | 一个本机业务库；显式确认归属；换NAS/账号/家庭保留现场并暂停同步；不自动搬迁 |
| 已有实现 | 第18.2～18.3所列未提交改动；基线`5258a2b877784508ce777d09069f1257840b49ad`，不是该HEAD已包含的新能力 |
| 本地验证 | Flutter3.47.7静态分析零问题；最终完整回归706项通过、15秒、退出0；证据见VALIDATION。Mock/内存库不代表真实跨账号、NAS或升级验证 |
| 未执行 | 包构建、设备安装/升级、真实NAS/HA/恢复、新提交远端CI；不声称生产可用 |
| 未决 | D-03首次基线/分类/历史、D-04日期与时区、D-07实例/restore epoch，以及改绑/迁移/多工作区仍为NEEDS_CONFIRMATION |

异常边界补充：

- 归属明确的原工作区可继续离线库存/采购；多家庭旧现场或损坏绑定无法确定写入归属，拒绝相应修改并回滚，属于保留现场的安全例外，不宣称这些异常下仍可无条件编辑。单机无旧同步现场不受此例外限制。
- 身份切换可以阻止旧客户端继续发起同步、复用新凭据或提交迟到的本地业务快照，不能撤销切换前已到达原NAS并被接受的命令。不得删除原outbox或生成新幂等键掩盖未知回执；返回原身份后沿既有幂等/冲突/版本规则处理。实际在途请求与回执恢复需纳入NAS联调。
- 同URL换服务端或恢复旧dump不会被endpoint绑定识别；本方案没有补齐实例身份或恢复epoch，恢复后的开放写入仍依赖独立灾备方案，不能以绑定匹配作为准入依据。

下一阶段建议：先验收已确认的窄保护，覆盖真实换账号/家庭/endpoint、应用重启、离线新增与迟到响应；之后单独设计D-03，建议复用稳定UUID、按实体依赖排序、初始数量走既有库存命令、历史不重复改变数量。这些是建议，不是已批准迁移方案；未确认前不实现改绑、清库或全量导入。

## 19. 2026-10-11：Actions正式发布签名配置阻塞

用户要求修复Actions报错，本次实时核对GitHub main与本地HEAD均为`dfffb506358f4df391432d181f984583714a7beb`，起始工作区干净。run #33的分析/测试/Android debug、iOS unsigned及backend/PG/vet均成功，正式包job仅在固定签名prepare步骤失败，publish跳过；run #32也在同一签名步骤失败。第18节的“未提交实现”及“远端未执行”是先前阶段事实，不覆盖本次新SHA的CI证据；本次不是App/NAS全部验收。

日志明确报告5项`ANDROID_SIGNING_*`配置缺失，当前workflow读取同名Secrets，无environment声明。修复入口是管理员补齐可复用固定key、密码、alias和独立证书pin，详见ANDROID_RELEASE_SIGNING新增排查节；不需要修改库存/同步代码或依赖，不允许通过debug回退、临时key、跳过验证或成功退出伪装正式发布。

NEEDS_CONFIRMATION：是否有可复用固定私钥、与既有安装证书是否一致；没有时须另定换签名和数据保护方案。当前连接器不能配置Secrets，本次未生成密钥或索取秘密；补齐后才重跑失败jobs并验收同SHA完整产物。本次只记录已确认根因和管理员入口，停止于外部配置阻塞，不宣称已修复发布。

### 19.1 用户补充事实与本次边界

2026-10-11用户明确回复“没有固定密钥，先确定新密钥与旧版升级方案”，并确认“未安装旧版，或旧版没有需要保留的数据”。“有无原固定密钥”在本人的本次安装范围内已澄清；这不证明其他设备或历史APK无数据，也不授权替用户卸载。前一段NEEDS_CONFIRMATION保留为调查时状态。

本次基线HEAD为`9bd37f1b75265f5d690baf2c622ccebf25d3fbf0`，起始工作区干净。只设计新签名首次安装及以后升级路线；不生成真实密钥、配置Secrets、改业务代码/包名/依赖/workflow、卸载App、发布或进行设备操作，不新增完整迁移模块。run #33是前一SHA的失败证据，本次未查询更新的Actions结果。

### 19.2 建议方案（PROPOSED，生成/配置须另授权）

| 项目 | 建议与理由 |
| --- | --- |
| 当前安装 | 作为新签名首次安装；无旧版则直接安装。仍有旧版时先在设备上复核没有要保留的库存、图片、设置及离线意图，再由用户决定是否移除旧版，不承诺跨签名原地覆盖 |
| 新key | 可信本机/JDK一次性创建独立长期release key；建议PKCS12、RSA3072、30年有效期、稳定alias `momobox-release`。参数是建议，不是已经创建的文件/证书；证书身份信息会随包公开，不填入不必要个人信息 |
| 管理 | keystore存放于Git/构建目录之外的受限私有位置；至少两份独立加密备份，密码由用户保管；记录非秘密alias、证书指纹、有效期和负责人，正式启用前验证备份能够恢复同一证书 |
| CI | 沿用已有5项Repository secrets及prepare→build→verify→cleanup；PKCS12采用相同store/key密码以避免工具兼容差异，密码只在可信本机或Secrets输入，不进命令参数、聊天或日志 |
| 包身份 | 不通过更换applicationId或并行新App逃避签名问题；沿用既有平台生成入口，正式APK中实际applicationId作为首次基线固定，当前不从模板字符串假定已验收 |
| 后续升级 | 新签名首包起连续复用同一私钥、证书与applicationId，versionCode递增；验收下一包覆盖安装且保留数据。正常发布不轮换密钥，任何换签名/商店分发另行设计 |

Android官方签名说明建议证书有效期至少25年，并区分直接APK签名与Play上传key；直接分发丢失私钥时不能把上传key重置当作恢复能力。本项目当前方案是既有APK直接安装链路，不新引入Play App Signing；AAB生成不等于已上架或Google代管key。

### 19.3 数据流、修改入口与失败处理

授权实施后：用户在可信本机创建并备份key→导出DER证书独立核对SHA-256→管理员配置5项Secrets→既有签名脚本核对pin/注入→构建APK/AAB→核验实际签名→清理临时key→上传并检查发布结果。本次没有新增接口、数据库、UI或后端责任；入口仍为ANDROID_RELEASE_SIGNING、已有签名脚本和pipeline。

- Secrets缺项、密码错误、证书不匹配继续失败，不fallback debug，不把正式包改名为debug包，不重复生成key碰运气。
- 生成中断或文件已存在：停止核对状态，不覆盖已有候选key；尚未正式启用的失败候选也不能与正式key混淆。没有可验证备份时不启用正式签名。
- 若复核发现旧版有数据：立即停止卸载路线。现有核心JSON不包含图片、OCR、密钥、NAS/HA绑定、outbox/cursor；源码`BackupFormat.coverage`明确媒体恢复不支持，不能用JSON成功宣称无损迁移。另立数据迁移设计，不静默丢弃队列或绕过单工作区保护。
- CI仍缺配置时不盲目重跑。配置完成后才核对当前目标SHA并选择对应失败jobs或新提交完整链路；第19节记录的run #33不代表本次HEAD验证。

### 19.4 验收、未决与停止条件

1. key创建/备份恢复和导出证书指纹一致，真实密钥未进入仓库、日志、附件或聊天；证书长期有效。配置5项后既有门禁成功，失败路径仍清理。
2. 同SHA的APK/AAB实际签名匹配固定pin，applicationId和版本正确；发布制品及镜像需逐项核对，不能由debug/iOS/PG成功代替。
3. 当前无旧数据设备新安装成功；再用同key的较高versionCode包覆盖安装，检查库存、媒体、配置保留。若仅验证新安装，后续升级仍NOT_EXECUTED。
4. 本阶段设计完成后停止。NEEDS_CONFIRMATION：建议密钥参数/私有保存位置与保管方式，以及是否授权后续创建key和配置Secrets；用户“无旧数据”答复不是上述操作授权。资源公开分发、其他设备旧版和未来换key/Play路线仍不自动批准。

AI_CONTEXT更新建议：正式首包验证后登记固定签名指纹基线、密钥保管责任与首次/覆盖安装证据索引，不记录私钥、base64或密码；目前只保留建议，长期事实不改写。

参考：Android官方`https://developer.android.com/studio/publish/app-signing`（证书、长期key及分发边界）、`https://developer.android.com/training/data-storage/app-specific`（卸载删除App专属文件）；2026-10-11读取，不等于项目设备验证。

## 20. 2026-10-11：两套独立NAS Compose（用户明确要求）

### 20.1 目标、已有能力与交付状态

用户要求“带最新PostgreSQL容器”和“不带数据库容器、复用已有实例”两种完整Compose。原长期事实仍为PG16双服务；当前只新增配置模板与局部设计，不改App/后端、schema、既有Compose、运维脚本、CI或Release打包，不执行部署、数据库/角色创建或数据迁移。保护本轮前已有签名文档改动。

新增 `deploy/nas/variants/with-postgres/docker-compose.yaml` + `.env.example`，以及`external-postgres`同名两文件；均独立选择，不叠加、不自动发现已有数据库。统一使用已发布固定后端镜像和现有Secrets/启动schema门禁。配置静态可读不代表可无迁移直接启动；使用和异常见variants/README。

### 20.2 版本、数据流和责任边界

- 2026-10-11读取PostgreSQL官方版本策略、18.6发布说明及Docker官方镜像标签：稳定版18.6（2026-08-13发布，18.5未发布），19beta4不作为正式版本。新自带模板固定`postgres:18.6-alpine3.24`，不浮动latest；卷按PG18契约挂`/var/lib/postgresql`，命名`postgres18_data`，不接旧PG16/17目录。不替用户做大版本升级，旧库迁移仍需另外审批与演练。
- 自带版：后端→内部`postgres:5432`→新MomoBox库；数据库不发布宿主5432端口，健康依赖保留。初始化账号沿用现有专用实例模板；如果再供其他产品使用，必须另建非管理员角色，不共用此管理账号。
- 复用版：后端→预存在的Docker external network→指定数据库别名/专属MomoBox库；只有后端容器，无postgres服务、数据库卷或跨项目depends_on。不接管LiteLLM生命周期、不访问其业务库；专属非superuser角色拥有MomoBox必要对象权限，pgcrypto/public schema权限须验证。
- 当前外部模板选择同主机共享Docker网络；`DATABASE_NETWORK`必填，host不是localhost，网络/alias由管理员确认。不默认采用host网络，不自动开放新数据库端口；跨主机TLS/证书和ACL需另设方案，不以sslmode=disable跨公网连接。
- 专属库预创建→证明就绪且无其他MomoBox写入者→执行现有migrate→schema-check→serve/health。凭据错/网络错/扩展权限不足失败停止，不fallback到另一个库；不清cursor/outbox或修改migration checksum。

### 20.3 运维、交付差距与验收

原update/backup/restore固定读取原Compose路径，并在其postgres服务执行客户端命令；**不能套到新增模板**。本轮用独立README明确新空库人工初始化入口；已有数据的有锁升级、版本匹配客户端备份/恢复入口仍需后续配置/脚本适配及故障注入，未把仅删容器称作运维完成。外部库由管理员备份专属MomoBox数据库和角色/配套密钥，不停LiteLLM；恢复维持现有隔离和未实现epoch边界。无验证最终备份不得执行已有库升级。

验收：两文件及env独立配置通过Compose运行检查；PG18首次初始化、数据卷重建保留、16/18真实migration/库存并发与cursor/幂等测试；外部同网络专属角色实际连接、其他库不可写、网络/权限失败保持停止；原PG16控制流回归不变；UGOS导入、受控升级备份/恢复分别记录。Release后续应带两套Compose/env及操作指南，目前workflow仍只发布原模板，本轮未改打包。

NEEDS_CONFIRMATION（实施相关，不阻塞通用模板）：用户已有数据库版本、网络名/alias、专属库/角色权限及真实升级备份责任；不向用户索取明文密码。无需这些信息即可交付通用复用模板，但不能验收用户现场。新自动初始化/升级脚本需另授权，不能通过serve自动migration扩张业务范围。

AI_CONTEXT局部更新建议：新模板上线及对应CI/NAS验证后记录“PG16原部署+PG18新部署+外部库独立模板”及支持矩阵；当前长期事实不改，免把PG18标为已验收。

官方依据：`https://www.postgresql.org/support/versioning/`、`https://www.postgresql.org/docs/release/18.6/`、`https://hub.docker.com/_/postgres`、`https://docs.docker.com/compose/how-tos/networking/`、`https://docs.docker.com/compose/how-tos/startup-order/`。


## 21. 2026-10-12：当前Actions修复与两套Compose发布接入

### 21.1 目标、证据和授权

用户明确要求“把目前actions报错一起修复后再提交”，本阶段允许针对CI的脚本/workflow修复、回归与本地提交；不是新业务实现、安装依赖、读取生产私钥、修改Secrets、push、重跑远端或部署授权。包含此前明确请求且已落盘的签名方案说明与两套Compose，保护原PG16及所有业务/同步门禁。

实时GitHub与本地main同为`9bd37f1b75265f5d690baf2c622ccebf25d3fbf0`。最新run #34 `38147596818` attempt2于2026-10-11 23:34:56～23:43:51（Asia/Shanghai）；签名prepare成功、APK/AAB构建成功，job `114506821551`在APK签名检查退出1；其他prepare/Flutter/iOS/backend验证成功、publish skipped。此前缺Secrets已不代表当前状态。旧错误合并解析和比对失败，工具原始输出未保留，具体是标签解析还是实际pin不匹配未证实；不把兼容性修复写成已经证明的单一根因。

### 21.2 修改入口与安全边界

- `scripts/ci/android-release-signing.py`：解析官方编号及SDK-range证书标签，要求一名有效signer且全部应用证书同pin；拒绝真正多签名、不同轮换证书、格式未知、无证书及错pin。细分不含秘密的诊断。固定key prepare、APK工具非零拒绝、AAB strict和always清理不变。
- `scripts/ci/test-android-release-signing.py`：新增标签/CRLF/多个范围/错pin/未知格式/Source Stamp回归。原JDK临时JAR夹具可在CI接收debug APK路径，只重签临时副本并验证错pin和篡改；不使用生产Secrets、不替换已有debug产物。
- `pipeline.yml`：debug构建后执行真实APK隔离回归；正式发布继续在全部门禁成功后打包/上传。另接入第20节两套完整Compose/env及使用指南，固定同版本后端镜像，纳入SHA256和Release资产；原PG16资产保留。第20节“不改CI”是前一批静态交付边界，本节只推进发布接入，不补已明确未实现的升级/备份脚本。

### 21.3 验收和下一入口

本地签名回归、平台/版本/NAS脚本、workflow YAML和shell语法、资产与模板结构、空白和秘密检查分别记录VALIDATION。真实JDK/APK/AAB、新SHA完整Actions/上传/镜像/Release、PG18/外部库/UGOS仍需独立证据；本机不安装工具或用Mock代替。

本地提交后停止，不自动push。新提交远端验证若仍报告真正pin不匹配，应检查实际签名选择/产物，而不能放宽规则或替换pin。签名构建的成功不等于首次安装/覆盖升级，Release打包不等于NAS运行及灾备验收。AI_CONTEXT仅建议在新SHA验证后补签名门禁/发布资产长期事实，不本轮大改历史。

## 22. 2026-10-21：AI 应用操作与统一字号

### 22.1 范围与授权

用户要求放宽已接入 AI 的应用操作能力，除删库等底层破坏性入口外，日常操作应可在用户同意后执行；同时统一不同用途的字号和页面信息层级。本批次对应 REQUIREMENT AC-023/024，只修改 Flutter 既有服务接入、确认流程与排版，不提交、推送、发布或部署。

### 22.2 受控建议、确认与回执

- `domain/models/ai_action.dart` 定义操作种类及各自字段白名单，校验整数数量、真实日期、主题/字号枚举和设备命令参数；未知 kind、额外字段、SQL、系统命令和删库不进入执行器。模型只生成一条待确认建议，不能声明成功或下发任意工具。
- `AiInventoryActionService` 复用库存、采购、提醒、家务和设置服务。描述从真实对象生成；确认前后比较对象快照，执行时重新生成描述并检查权限和快照。库存快照含批次身份/数量/日期/报废状态；采购快照含 id、关联商品、名称、分类、数量、原因和完成状态，增量合并还覆盖现有匹配项，不能因数量相同沿用旧确认；家务及提醒使用各自记录/指纹。采购合并保留现有分类和原因，确认文案与实际服务一致。
- `AssistantScreen` 在打开确认页面前锁住单条建议；取消及写入前失败释放锁，已经提交或结果不明保留持久化回执并提示核实。原会话删除后拒绝尚未提交的操作；关闭页面仍记录已提交结果，回执保存失败不得假称库存未写入。
- 入库使用 `IntakeSheet.initialDraft`，沿用可编辑字段、相似商品合并/新建选择和实际入库服务，不覆盖独立手动草稿。权限和回执保存失败发生在库存写入前时允许重试；库存提交之后的回执/媒体失败独立提示，避免重复入库。
- 设备操作适配 `SmartHomeController` 的现有 NAS typed command，检查成员权限、实体能力和新鲜状态，按设备支持范围校验亮度/温度/模式，核对返回目标状态后才报告完成；HA 管理凭据仍只在 NAS。Provider 统一在 `providers.dart` 组装，控制器不反向导入 Provider。scene/script、混合任务与事件自动执行没有因此开放。
- 备份、恢复、存储清理、服务/账号配置等通过白名单页面入口继续用户选择文件、填写配置及确认；打开页面不等于执行。保留已有 `ai_allow_inventory_writes=false`，未设置时允许生成建议，每项写入仍逐次确认。
- 首次发送扩展 AI 上下文须单独确认主服务及失败回退服务可能收到的数据。快照包含库存/批次、采购、待处理提醒、已保存家务、已授权设备状态，不包含原图、密钥或账号凭据；读取家务上下文不初始化业务记录。`ai_assistant_context_consent_v2` 仅留本机，核心备份不迁移此授权。

### 22.3 字号体系与布局影响

`app/momo_typography.dart` 集中定义 caption/body/title/section/page/metric/display 为 12/14/16/18/22/28/36，并统一 Material TextTheme 的字重和行高；既有页面的零散字号替换为对应语义，emoji/吉祥物保留图形尺寸。主题同步应用到 AppBar、导航、弹窗、表单、提示及正文，应用字号偏好通过 `MomoTextScaler` 叠加系统缩放。

保留现有导航和卡片功能：首页标题/模式徽章和服务状态支持换行，移除入库/服务状态区不必要的固定宽高，库存搜索和吸顶筛选栏随文字缩放增高。其他信息优先使用弹性宽度及必要的换行/截断，窄屏、大字号和深浅主题的实际效果仍需截图与设备验收。

### 22.4 数据兼容与验证边界

无新增依赖、本地 Drift schema、PostgreSQL migration 或后端协议变化；已有操作权限显式关闭值保留，业务修改继续经过原服务/事务/outbox 规则。新增和调整的回归用例仅为源码，按用户“跳过测试”要求，不运行 `flutter analyze`、`flutter test` 或构建，也不继续下载验证组件。源码复核及 `git diff --check` 不等于编译、测试或产品验收；截图、真机、真实 AI 服务、NAS/HA 与端到端联调均为 `NOT_EXECUTED`。

### 22.5 AI 模型服务配置复制

`AiSettingsScreen` 的单条配置保留编辑按钮，并以“配置操作”菜单提供复制/删除。2026-10-23 按用户要求移除编辑弹窗内的“复制为新配置”及未保存表单转副本的返回分支，避免挤占操作区；编辑弹窗保留测试、取消、确定。配置列表的复制入口继续复用编辑表单，默认名称追加“副本”、容灾角色设为 standby，允许调整名称、地址、模型、协议、角色和密钥；只有点击确定才新增配置。沿用既有角色唯一性规则，明确选择主/副/兜底角色后才替换对应分配。

复制读取来源的临时密钥或 `SecureSettingsService` 中的配置密钥，只留在表单作用域内，不填入密钥输入框。空输入继承来源密钥，非空输入仅替换副本密钥；读取失败提示，不静默生成缺密钥副本。保存使用已有 uuid 依赖生成新配置 ID，并由原 `_save()` 将密钥写入新 ID 对应的安全存储，普通 JSON 仍剔除密钥。取消及右滑关闭不写配置/密钥；复制本身不发送模型请求，只有用户点测试才发送既有验证请求。

配置列表复制取消、独立 ID/密钥、协议继承、显式角色修改和普通配置不含密钥的回归保留；2026-10-23 将原编辑窗口复制用例调整为列表复制时替换密钥，并检查 390 像素宽度下编辑取消不保存及三个操作按钮无布局异常。原 2026-10-21 批次按用户此前“跳过测试”要求未执行 analyze/test/build、截图或真机验证；当前调整的验证单独记录。本补充无新增依赖或数据库结构变更；AI_CONTEXT 后续可在运行验收后补充此配置能力。

2026-10-23 本次调整验证：`flutter test --no-pub test/presentation/ai_workflows_test.dart --plain-name '配置列表复制模型可取消' --reporter expanded` 两项通过；对 `settings_screen.dart` 和 `ai_workflows_test.dart` 执行 `flutter analyze --no-pub` 无问题；`git diff --check` 通过。首次测试因沙箱禁止绑定本地端口未能启动，放开本地测试端口后通过。未重新构建安装包、发布或进行真机界面验收。


## 23. 2026-10-22：首次导入、家庭日期、NAS 运维与会话修复

### 23.1 已确认范围

用户要求拆分独立任务并行推进，并明确批准“当前库存＋独立历史归档”“保留原年月日，家庭时区默认 Asia/Shanghai”“原 PG16、自带 PG18 与外部专属库共用运维脚本，新模式只恢复到独立空候选库”。本批对应 REQUIREMENT AC-025～027，不包括正式灾备切换、restore epoch、HA 新事件订阅或 scene/script 的 App 新交互。先前第 20 节新模板不支持共用脚本的记录是历史状态，由本节更新。

### 23.2 导入协议、持久化与恢复

现行协议详见 `nas/05-initial-import-contract.md`。既有同步 schema/protocol 仍为 1/1，首次导入通过独立 capability 启用，最大 1000 条/1 MiB。preflight 冻结完整 manifest 并检查权限/重叠，不写业务；confirm 复检后在同一 PG 事务写商品、分类、批次初始/当前量、采购、可表达策略、独立历史、change log 和永久 receipt。累计 12、余量 5 直接保存为 12/5，历史不进入 consumption_records 或再次扣量。

PostgreSQL 新增 additive migration `0007_initial_import_and_family_dates.sql`，不修改已应用 0001～0006；新增 family.time_zone、缺失业务字段、计划和归档表。导入身份限定当前家庭/原导入账号，换设备可查原回执；来源业务 UUID 重叠（含 tombstone）拒绝，精确分类可审阅后复用。历史独立 cursor/高水位分页，分配锁持有至事务结束，防止较小 cursor 延迟提交后被跳过。

App Drift schema 5→6，新增可查询计划/条目/归档表和两个 nullable 日历日期文本列。旧记录不推测回填；保留原业务记录/outbox/cursor。Application 编排复用会话与 scope 协调器；两次明确确认分别授权上传预检和正式导入。冻结后来源变化使未确认计划过期；只有永久 confirm_started=false 才允许结束计划。超时/暂停/重启继续核对原 import ID 与持久摘要，不用普通 restock/consume 重放。

未获持久 completed receipt 时，普通同步保持阻塞；NAS 已接受后允许原有 outbox/冲突按原流程结算。归档完整分页与新鲜权威快照恢复后，业务应用/cursor/导入完成标记在本地事务提交；未静默或部分失败保持恢复状态。同 URL 服务替换和旧 dump恢复仍属 D-07，不承诺自动续传。

### 23.3 分类、日期与 UI 影响

分类保持现有名称展示，通过持久 UUID 映射出站；新分类先于引用商品入队。入站辅助 payload 保留原颜色/排序，不新增编辑能力，不用默认值覆盖远端。商品位置/单位/阈值、批次号/开封状态、采购分类/原因加入字段兼容。已有远端版本不重新初始化；现有 NAS 提醒策略沿用，覆盖报告分别列出排除和沿用内容。

生产日/到期日严格传输 YYYY-MM-DD；事件仍使用带偏移 instant。App 批次读取优先 canonical 文本，家庭的“今天”用于库存状态、FEFO、提醒和通知；后端 FEFO 与 HA 耗材日期也使用家庭时区。非午夜等可检测的旧日期歧义在预检阻塞，审阅弹窗逐批列出当前日期；来源丢失时不能保证自动识别整日偏差或还原原值，仍需对照原始资料。核心 JSON 备份保留 canonical 日历值，明确不携带 NAS 导入计划/receipt/独立历史归档。

仅在原同步设置页加入现有风格卡片和审阅/归档弹窗，保留原导航、主题、冲突卡片及控件。展示目标 NAS/账号/家庭/时区、分类 UUID、数量、阻塞和覆盖；网络结果在切会话后不推进。归档浏览只读、固定高水位分页，不修改库存。真实 UI 布局和设备行为仍需运行验收。

### 23.4 三模式运维与发布资产

共用部署 context、锁、PG client 和 writer 隔离，详见 `deploy/nas/OPERATIONS.md` 与 `NAS_VARIANT_OPERATIONS_PLAN_2026-10-22.md` 第 9 节。原 PG16 保留容器内工具；managed PG18/external 使用固定官方 digest one-off client，检查主版本、库/角色与来源身份。env 不作为 shell source，密码不进入 argv 或日志，client 私有 tmpfs 内生成 passfile。

升级继续要求新鲜恢复证明、所有 writer 停止后的最终备份、来源/ledger 一致；未知结果保锁，schema 失败保持停止。新模式 restore 仅不同名称的预建独立空候选库，单事务无 clean/来源会话终止；无论结果都不启动，隔离标记阻止 update 重开。目录锁只覆盖同规范化部署目录，不能代替跨 NAS 或其他 project 的现场隔离。

新增版本化 operations 工具包进入 release 资产与 SHA256，12 个运行时文件显式白名单，不含真实 env/dump/proof/锁。没有自动初始化、正式生产切换或完整灾备包；现场 PG/网络/角色/writer/密钥责任仍需管理员确认。没有安装宿主软件或引入新第三方依赖。

### 23.5 CI 与 HA 会话修复及验收边界

已针对 ee70ffd 上 run #41 的 Flutter analyze 诊断修正冗余表达式、空断言及 if braces，不降 lint 门禁。HA 生产 repository 改为共享账号 NasApiClient/refresh 生命周期；独立地址构造也采用 endpoint 绑定认证。请求前、响应后、401 refresh 后及重试前检查原会话，防止旧 token/物理动作跨 endpoint、家庭或账号继续。

运维离线故障注入和资产打包检查可本机执行；Flutter/Dart、Go/gofmt/vet、真实 PostgreSQL、Docker、UGOS 与双设备当前未执行，不能把新增测试源码或旧远端结果当作本批验收。详细证据见 VALIDATION 最新记录。待运行证据齐备后再建议 AI_CONTEXT 局部更新，临时进度保留在本节和方案文档。

## 24. 2026-10-24：通用玻璃拟态 UI 设计体系（HyperOS × iOS 融合风）

### 24.1 已确认范围与视觉规范（2026-10-25 补充）

用户已授权将既有页面整体统一到新体系，并修复 Dock 选中溢出、遮挡末端内容及极端布局回归。本节覆盖本次视觉变更授权；导航业务、权限确认、库存与同步规则继续保留。页面可使用统一主题的原生控件，不要求每张普通卡片都叠加高斯模糊。

- **基调**：现代、克制、通透；黑白灰为主，单一皮肤主题色点缀；删除/警告只着色图标与文字，不堆大面积饱和色块。深浅模式均实现，深色背景 `#000000`、卡片 `#1C1C1E`；浮层玻璃可用白色 8% 材质。皮肤色由 `MomoPalette`、深浅色和组件颜色由全局 Theme 统一提供。
- **圆角与间距**：8dp 网格（8/16/24/32）；小圆角 8dp、表单 12dp、普通卡片 20dp、浮层至少 24dp、胶囊半高。普通卡片内边距 16dp、间距 12~16dp；0.5~1px 细描边或极轻阴影（y=2、blur=8、黑色 6%）。
- **字号**：继续遵守 AC-024 的 `MomoTextSize`：12/14/16/18/22/28/36，叠加系统缩放与应用字号偏好。主操作使用 16dp/600；列表标题 16dp、正文/副文字 14dp、辅助标签 12dp；图形/吉祥物独立。控件高度均为基准或最小值，不得以固定高度、截断文字或限制系统缩放掩盖溢出。
- **主按钮**：48~52dp 基准高度，胶囊形；浅色黑底白字、深色反色；禁用约 30% 且无阴影；加载时内嵌进度与“处理中…”并防止重复提交。次按钮采用约 70~85% 半透明表面、细描边，可在悬浮场景加局部背景模糊。文字按钮用主题色；图标按钮圆形、40~44dp 基准点击区，导航目的地保留至少 48dp 点击宽度。
- **导航和输入**：顶部导航 56dp 基准，返回箭头+标题；毛玻璃材质与 0.5px 分隔。搜索 40dp 基准胶囊，放大镜+灰色占位；表单浅灰底、12dp 圆角、聚焦 2px 主题描边。分组列表 56dp 最小高度、16dp 标题和 14dp 副文字；分隔线按文字起点缩进。开关采用胶囊轨道和圆滑块，开启为主题色。
- **弹层和提示**：Sheet 顶部圆角 20dp、居中拖拽条、压暗背景；居中对话框圆角 16dp、清晰标题与次级正文、取消/确认；Toast/SnackBar 为深色半透明胶囊白字。短标签页等宽，选中通过文字加重/填充图标或主题色指示区分，未选中保持线性图标及灰字。
- **交互**：原生状态反馈，按钮按压约 96%、可点卡片约 98%；动效不超过约 300ms。系统“减少动态效果”时关闭缩放与弹性位移，保留明确状态反馈。高对比度时浮层提高不透明度和边界清晰度。

### 24.2 悬浮 Dock 与末端内容避让

- 常态导航保留「首页 / 库存 / AI 助手 / 家居 / 我的」五入口。中央入口为当前皮肤的 AI 吉祥物与名称，打开 AI 助手；**不是第二个“入库”入口**。首页只有一处入库操作，库存页保留自己的入库按钮。
- `MomoFloatingCapsuleDock` 封装原生 `NavigationBar`，保留选中状态、标签、读屏与原生导航交互；宽屏继续 `NavigationRail`。指示器绘制宽度不能超过各目的地宽度，首尾指示器及水波纹必须落在胶囊边界内。
- Dock 66dp 为基准最小高度。`MomoDockLayout` 根据真实标签长度、可用宽度和文字缩放测量高度，并统一计算外边距、安全区及实际占位；不再使用固定 88/110/120dp 补丁。窄屏优先保证点击宽度；键盘弹出时隐藏 Dock、释放其占位，宽屏侧栏不留 Dock 空槽；库存页仍按自身悬浮入库按钮的高度避让。
- 外壳允许内容滑过半透明 Dock 后方，但显式设置 padding 的滚动视图必须通过 `MomoDockInsets.bottomOf(context)` 把实际占位加入末尾 padding/sliver；库存页额外计入默认位置入库 FAB 的实测高度及间距，键盘打开时 FAB 同步隐藏。仅修改 `MediaQuery.padding` 无法保证嵌套 `Scaffold`、`SafeArea` 或显式 padding 生效。
- 验收必须检查滚动到末端后最后一个操作完整位于 Dock 上方且能点击；首页/我的选中态、长皮肤标签、大字体、320dp 窄屏、横屏、安全区、键盘及宽屏侧栏分别检查。
- 批量操作悬浮栏为可复用的设计规范：4~6 项等宽图标+12dp 标签、下方上浮/下滑淡出、删除仅图文着警告色。现有采购多选保留真实“全选/取消全选、入库”胶囊操作，不凭空增加发送/收藏等未接入能力；没有对应调用方的通用 4~6 项栏不保留无人使用的 `MomoFloatingActionBar` / `MomoFloatingActionItem` 占位实现，也不把常态导航伪装成批量操作。

### 24.3 代码落地入口与验证边界

| 模块 | 源码入口 | 责任 |
| --- | --- | --- |
| 全局主题 | `lib/app/momo_theme.dart`、`momo_typography.dart` | 普通卡片、胶囊按钮、表单、列表、开关、标签、Sheet、Dialog、Toast 的统一深浅色与排版 |
| 公共组件（2026-11-09 更新路径） | `lib/presentation/widgets/momo_components.dart` | `MomoCapsuleButton`、`MomoCard`、`MomoSearchField`、`MomoAppBar`；原生键盘/读屏、动态高度；材质规则见第38节 |
| 导航和占位 | `lib/presentation/widgets/momo_floating_dock.dart`、`app_scaffold.dart` | 共享测量、指示器边界、悬浮材质、键盘/宽屏避让 |
| 主要内容页 | `home_screen.dart`、`inventory_screen.dart`、`smart_home_screen.dart`、`shopping_screen.dart`、`alerts_screen.dart`、`statistics_screen.dart`、`product_detail_screen.dart` | 实际接入卡片/搜索/按钮/顶部导航，保留业务入口、数据与必要状态 |
| 配置和操作弹层 | `settings_screen.dart`、NAS/HA/同步配置与 AI 用量页、入库/家务/AI 等已有弹层 | 通过公共组件与主题消除旧局部材质，保留权限及逐次确认 |
| 设计参考及代码预览 | `mockups/preview/` | 历史方案图仅作参考；`current-ui-overview.png` 为本轮代码离线渲染（演示数据、替代字体），均不代表真机验收 |

本轮不新增依赖、数据库 schema 或后端 API。静态检查、Widget 回归、离线代码渲染与 Android/iOS 真机验收分开报告；测试通过不能代替真机毛玻璃性能、TalkBack/VoiceOver 和系统键盘体验验证。

### 24.4 本轮本地验证记录

- 环境：macOS、本地 Flutter 工具链；`HEAD=06bb86e` 上的未提交工作区。本记录不代表该 HEAD 的干净版本、远端 CI 或安装包已包含修改。
- `flutter analyze --no-pub`：**PASS，No issues found**。
- `flutter test --no-pub test/presentation/ test/domain/ai_client_helper_test.dart test/domain/ai_fallback_executor_test.dart test/application/ai_configuration_test.dart`：**PASS，280 项通过**。覆盖既有页面流程、五皮肤/深浅色、Dock 指示器边界与语义、1/1.3/3.4 倍字号及末项操作，以及模型协议/结果可见性/迟到响应。
- `git diff --check`：**PASS**。首页/库存/设置的深浅色离线渲染：**PASS**，使用内存演示数据和本地字体；未修改真实库存与配置。
- 真实模型请求、Android/iOS 真机、系统读屏与设备毛玻璃帧率：**NOT_EXECUTED**。无新增依赖或 schema；未提交、推送、发布。
- AI_CONTEXT 更新建议：在后续确认长期现状时记录统一玻璃拟态主题、动态 Dock 避让和默认自动适配协议；本轮设计及本地结果不自动升级为实机验收。

### 24.5 顶部导航背景一致性修复（2026-10-25）

- 顶部导航与状态栏区域属于页面背景层，不能使用卡片表面色形成独立白色/深灰横条。`MomoAppBar` 使用当前 Theme 的 `scaffoldBackgroundColor` 作为玻璃底色，保留背景模糊；顶部与内容之间不绘制额外底部分隔线，避免页面出现断层。高对比度时使用同色不透明背景。
- 全局 `AppBarTheme` 同步使用页面背景色，覆盖库存数据态的 `SliverAppBar`；保留零滚动抬升、透明 Material tint 和透明系统状态栏及相应亮暗图标。适用于所有皮肤和深浅模式，不改变页面布局或业务行为。
- 新增 `test/presentation/top_bar_background_test.dart`，检查普通/Sliver 顶部在五皮肤、深浅色、高对比度及滚动前后的合成像素与状态栏图标配置。**本次未执行 Flutter analyze/test 或重新渲染**：此前 `/private/tmp` 中的临时 Flutter SDK 和依赖缓存已不存在，当前 PATH 亦无 Flutter/Dart。第24.4节结果和既有预览仅对应之前的版本，不能作为本次修复通过的证据；真机验证仍待执行。

## 25. 2026-10-25：模型服务自动适配与测试结果反馈

- 新增模型服务默认 `endpointType=auto`；旧数据缺失/空协议值按自动适配处理。已保存的显式 `chat` / `responses` 配置继续保留，不静默改写用户选择；复制配置沿用来源合法协议。读入、编辑、保存与调用链的默认值一致。
- 测试使用当前编辑中的地址、模型、协议和输入/已存密钥，且只调用当前配置，不向副服务/兜底服务转发。只发送简短连通性验证消息，不发送库存、历史对话或原图；界面保留可能产生调用费用的说明。
- 测试按钮立即反馈进行中状态；结果固定在弹窗可见区，独立于表单滚动内容，并通过读屏实时区域播报。成功显示模型、实际协议、耗时及“尚未保存”，失败显示可读原因；缺少字段明确反馈，禁止静默返回。
- 正在测试时避免重复提交；编辑地址/模型/协议/密钥使旧测试失效。关闭弹窗或更改配置后，迟到响应不得覆盖新状态或触发已销毁控件更新。测试不等于保存，已有配置角色和密钥隔离不变。
- 通过可控的离线执行器验证默认/已有协议、加载、成功、失败、缺参、过期结果与关闭弹窗，并检查窄屏/键盘下反馈可见。真实服务连通性及供应商返回兼容性需要用户配置后单独验证。

## 26. 2026-10-25：设置页下载完成后的安装交接修复

- 用户反馈下载结束时报失败。源码确认旧实现把 APK 写入 Flutter 文档目录 `app_flutter`，而生成的 Android FileProvider 仅覆盖 files/cache/external-files，不能为该 APK 创建共享 URI；同时页面把下载和唤起安装器的异常统一标为“更新下载失败”。此缺陷与反馈相符，未取得用户设备的完整错误或日志，不能声称已经确认设备上的唯一原因。
- `UpdateService` 改在 `getTemporaryDirectory()/updates` 下载，使用既有 `cache-path` 共享能力，不扩大文件系统授权。先写 `.part`，检查非空、已知长度及已有 SHA-256 后才改名为 APK；传输/校验失败关闭文件并尽力清理残留。下载流空闲超过30秒时报错。
- 平台生成脚本增加安装来源权限检查，未授权时打开该应用的系统安装授权页并返回 `permission_required`；真正打开安装器才返回 `installer_opened`。设置页分别显示下载/校验失败、安装权限提示和安装器失败；保留已校验文件，返回后“继续安装”复用文件，缓存被系统清理时重新下载。另提供打开发布页的手动下载入口；页面销毁后不唤起安装器，不允许检查和下载并发。
- 不改变 APK 签名、包名、版本递增或校验规则，不新增依赖或数据迁移。当前发布版核对为 `v0.12.50`（目标提交 `9c33ca2`），本次修改尚未打包/发布；已安装 App 不会自动获得源码修复。
- 平台生成脚本回归、shell语法及差异空白检查通过；新增 `test/application/update_service_test.dart` 覆盖正确下载、校验失败、空包/长度不符、中断清理与重试、安装权限回执和安装器异常保留文件。Flutter/Dart 当前不可用，这些 Flutter 测试和 analyze **NOT_EXECUTED**；Android 构建、安装授权界面、系统安装器和同签名覆盖升级需新包真机验证。

## 27. 2026-10-28：Apple 设计原则复核与智能入库

### 27.1 源码复核结论与本轮范围

按用户指定 `apple-design` 的用途、用户控制、简洁性、材质层级、即时反馈、动态字号和减少动态效果原则，复核公共主题/玻璃组件/Dock、入库与 AI 助手。公共组件已有主题材质、动态字号/导航占位及高对比度处理，本轮不重复重做导航，也不把源码存在当作交互/性能已验收。发现并针对性修改：

| 不符合项 | 调整 |
| --- | --- |
| 入库默认第一项“药品保健”，AI/OCR/条码的分类语义不统一 | 共享分类与保守建议映射；未知默认“其他物品”，薯片归“零食饮料”，手选及旧分类优先 |
| 操作建议只显示泛化提示，难以预知填了什么 | AI 入库消息明确展示名称、数量、分类和已有品牌/规格；仍明确“尚未执行” |
| 图片入口重复，图片/OCR/AI 位于长表单末尾，短字段独占整行 | 顶部单一识别工具行；品牌/规格、数量/阈值、位置/批次、日期及保质期字段配对 |
| 缩小控件才能“紧凑”的风险，附件文字固定覆盖图片 | 根据文字缩放和宽度换行；按钮最小48dp，附件标签移到图片下方并随文字增长布局 |
| AI 助手玻璃层中又叠不透明头尾横条及硬分隔线 | 头尾继承同一浮层材质，保留必要层级与确认，不加装饰性分割 |
| 自动滚动忽略减少动态效果、部分图标缺少操作提示 | 减少动态效果/辅助导航下直接定位，销毁后不滚动；补关闭、发送、附件删除等提示，加载状态使用实时语义 |

这是针对已发现问题的源码修改，不是全 App 每页、每个动效或设备性能的完整视觉验收；手势连续性、原生弹层、系统读屏及平台透明度偏好仍需运行设备复核。

### 27.2 分类和 AI 数据边界

> 历史方案：本节中“本地名称纠正 AI 分类”的设计已被第29节替代；AI 的当前职责划分以第29节及 AC-030 同日修订为准，其余权限/确认边界保留。

- `domain/inventory/product_categories.dart` 维护原有23个存储分类名、别名及少量明确名称线索；助手提示、OCR解析、条码填入和入库/采购选项复用。高置信名称可纠正建议错分；特殊商品和模糊名称不强行套普通食品分类，不承诺任意商品的自动准确分类。
- “添加一包薯片”生成名称、1件及零食分类；独立包/袋/盒/瓶按一份商品计件，不把克、毫升、药片或模糊散装数量自动换算。模型仅预填明确信息，缺失品牌、规格、日期等保留为空；不因可选字段缺失反复追问。
- `AiInventoryAction.intakeDraft`、`AiDraftParser` 与入库候选采用一致分类规范。`IntakeSheet.suggestInitialCategory` 显式区分初始建议与已选分类，不能用日期来源推断分类来源。手选标记随本机草稿保存，后续建议不得覆盖；没有明确新线索时编辑名称不清空已有合理建议。
- 不新增自动写入、模型工具或网络兜底；权限检查、OCR发送授权、最终入库、相似合并、回执及防重复执行保持原链路。没有数据迁移，不批量修正已有错误分类；既有数据由用户核对编辑。

### 27.3 布局与状态

- `_AdaptiveIntakeRow` 按实际宽度、子项最小宽度和当前文字缩放决定同行或竖排；不限制应用/系统文字缩放。默认工具3列，短字段2列，窄屏/大字号回流，表单随键盘滚动。
- 图片统一入口保留拍照、相册及说明书图片类型；OCR/AI 保留进行中及缺少图片/文字反馈。保存或识别处理中禁用冲突工具/提交，避免在解析中写入过时草稿。
- 不新增第三方依赖、数据库 schema、后端接口或未接入的手势。现有导航与页面业务布局继续受第24节及 AI_CONTEXT 保护。

### 27.4 验证边界

- 基线为 `417bb16` 上的本轮未提交改动；差异空白检查通过，不代表编译通过或发布包已包含修改。
- 新增分类/解析、紧凑同行与手选保持、深浅色×窄屏/横屏×1/3.4倍字号×键盘/附件布局用例；在既有 AI 工作流测试中补充薯片建议 → 草稿 → 确认前空库存 → 确认后真实内存数据库写入的回归。原有取消/修改/回执测试保留。
- 当前 PATH 无 Flutter/Dart，既有临时 SDK/缓存已不存在：`flutter analyze`、Flutter测试、构建、截图均 **NOT_EXECUTED**。上述为测试源码覆盖目标，不是通过结果；后续应运行 `flutter analyze` 和 `flutter test`，重点包含 `test/domain/product_categories_test.dart`、`test/domain/ai_draft_parser_test.dart`、`test/presentation/intake_layout_test.dart`、`test/presentation/intake_draft_media_test.dart`、`test/presentation/ai_workflows_test.dart` 及既有页面流程。
- 真实模型理解/联网结果、Android/iOS、VoiceOver/TalkBack、毛玻璃性能均 **NOT_EXECUTED**。本轮未提交、推送、构建或发布；建议后续验收完成后再更新 AI_CONTEXT 的长期交互事实。

## 28. 2026-10-28：DS 静态审计复核与修复

> 同日后续调整：M1/M2 的本地规则现在只保留于未应用 AI 的手动录入；M4 的“本地优先于模型”方案已被第29节替代。M3、M5、M6、M7 的审计结论及安装回执修复不因此撤销。

基线：`89aa7d7`，开始时工作区干净。本节复核用户提供的 M1～M7，不扩大为新 UI、缓存清理功能或原生平台重构。按用户要求本轮不运行测试、analyze 或构建；静态源码复核与实际设备行为分开报告。

| 项目 | 核实结论 | 本轮处理 |
| --- | --- | --- |
| M1 排除词过宽 | 成立，但宠物食品不能直接按人用零食解释 | 移除整名否决正则及药/猫/狗单字否决。限定词只修正相关候选：明确宠物食品/湿巾建议“宠物用品”；补充剂和含玩具/模型/模具/香薰等非食品用途线索的名称不产生零食候选，不依赖后缀位置；其他候选继续独立匹配。香薰湿巾、玩具收纳抽纸仍可建议纸品，山药薯片、猫山王饼干不被单字误伤 |
| M2 多分类首项获胜 | 成立 | 收集候选分类集合，仅一个不同分类时返回本地建议；跨类冲突不选第一项。同类多个关键词仍只算一个候选 |
| M3 摘要拼接可维护性 | 成立，非功能错误 | 改用行列表和可选字段表拼接，保持原有显示顺序、内容及确认提示 |
| M4 优先级未写明 | 成立 | 代码及本文明确：唯一明确本地建议 > 规范化模型/条码分类 > 其他物品；本地冲突时不覆盖合法模型分类。用户已选择分类继续优先于所有建议 |
| M5 默认初始分类锁定 | 未发现需要改动的缺陷 | `suggestInitialCategory` 只控制传入 `initialDraft` 的分类来源，AI 入口已传 true；不能据默认 false 推断空白手动表单被锁定。已有普通名称建议、手选锁定与草稿恢复规则保持 |
| M6 `.part` 尽力清理 | 设计边界，不是本轮新增缺陷 | 保留失败清理及验证后重命名。无法删除时可能残留不可由当前更新 UI 选为安装目标的 `.apk.part`；不承诺零残留，不新增自动缓存删除或扩大清理范围 |
| M7 原生回执是否同步 | “原生未同步”不符合当前仓库源码；但 Dart 接受 null 为成功确有防御缺口 | 保留现有 Kotlin 生成逻辑，Dart 只接受两个明确状态；null/未知回执报未确认，不伪报成功。设置页说明先检查系统提示，再决定继续安装；已下载文件保留 |

### 28.1 分类边界与可解释性

- `suggestForName` 仍为有限规则，不是通用中文商品分类器；宠物限定只使用明确词组，不使用单独“猫/狗”，药品/保健限定也不使用单独“药”。不把没有命中本地规则等同于模型不可建议。
- “洗衣液湿巾”“抽纸盒电池”“洗洁精灯泡”等跨类匹配返回无本地建议，不取 Map 第一项；有合法模型分类时使用其规范化值，否则新建议回退“其他物品”。已打开且存在分类的草稿没有新线索时继续保留原值，不因每次输入清空分类。
- 本地明确名称优先可纠正“薯片 + 食品生鲜/药品保健”为“零食饮料”；不是迁移已存商品，不更改用户手选值。普通入库、助手、OCR 与条码继续共享同一入口和别名映射。

### 28.2 安装桥接的源码证据及限制

- 仓库不提交生成的 Android/iOS 目录；原生源位于 `scripts/ci/prepare-flutter-platforms.sh` 的 Kotlin/Swift 模板，而不是仅位于 `lib/`。`41208da` 已修改 Kotlin 模板：安装来源未授权时打开授权设置并返回 `permission_required`；`startActivity` 提交安装 Intent 后才返回 `installer_opened`，异常通过 `result.error` 反馈。
- `.github/workflows/pipeline.yml` 的 Flutter 验证及 Android 发布构建均声明调用该生成脚本；这是构建入口的静态证据，不证明当前已安装 App 或某个远端 Release 使用了这份模板。iOS 仅接入 `openUrl`，设置页非 Android 分支打开发布页，不调用 APK 安装方法。
- 旧原生实现可能返回 null，无法证明授权或安装器交接。因此不再把 null 兼容为成功，也不自动重试或删除安装包。“安装器打开”仍不是“安装完成”，实际授权/取消/覆盖升级及异常需要真机确认。

### 28.3 验证记录

- 本轮只做源码/调用链复核及 `git diff --check`；未运行 Flutter/Dart、平台生成脚本回归、原生编译、联网服务、CI 或设备测试。没有新增依赖、schema 或原生模板修改，未提交/推送/发布。
- 同步调整分类回归源码，新增限定词、跨类冲突、同类多词、摘要可选字段及 null/未知安装回执用例，均 **NOT_EXECUTED**。原“宠物饼干不作本地建议”预期随本轮明确宠物用品建议调整，不删除安全边界用例；补充剂和食品形状非食品仍不强猜。

## 29. 2026-10-28：模型负责 AI 语义分析，应用不再按关键词重分类

用户明确确认将 AI 识别交给模型，撤销第27/28节“本地名称建议优先于 AI”的方案。仅调整 AI 分类职责、草稿状态和提示词，不改变紧凑布局、模型请求/授权链路或最终入库确认。

### 29.1 模型与应用职责

- AI 助手根据用户描述、OCR AI 解析根据完整 OCR 文本，结合商品用途和上下文分析名称、分类及可提取字段。提示词提供原有23个分类选项，要求语义判断而非单词匹配，未知分类返回 null，其他未知字段按第29.4节省略或返回 null，不编造品牌、规格和日期；普通食品、宠物食品、保健品和食品造型非食品应由模型区分。
- `ProductCategories.validateAiCategory` 仅接收模型分类值，不接收商品名：规范化既有别名，保留合法分类，未知/null 保持未知，不支持的分类或非字符串类型抛出格式错误。它不调用本地名称提示。
- `AiInventoryAction.fromJson` 拒绝非法入库分类；`intakeDraft`、摘要和操作预览只使用经校验的模型值。分类缺省时草稿按现有非空字段约束使用“其他物品”。`AiDraftParser` 保留缺失分类为 null，不从名称补猜；非法值使解析失败，不部分应用。
- 若模型输出语义上不准确但属于合法分类（如“薯片 + 食品生鲜/药品保健”），应用不能靠关键词悄悄改成零食；用户在可编辑草稿中核对、更正或重新解析。真实模型能否正确识别是单独质量验收项，不用本地改写制造“模型正确”。格式、数量、日期、白名单及权限校验继续生效，语义判断交给模型不等于信任模型执行任意操作。

### 29.2 草稿与本地提示的隔离

- `IntakeSheet` 初始来源参数由 `suggestInitialCategory` 更名为 `initialCategoryFromAi`，仅表示分类来源，不触发本地重新分类。AI 助手实际入口传 true，日期来源不参与分类判断；普通手选/旧自定义分类仍原样保留。
- 应用 OCR AI 建议前先完成分类校验；仅在用户未手选分类时应用模型分类。接受 AI 建议后关闭本地名称提示，包括模型未确定分类的情况。后续改名、AI 再次解析或本机草稿恢复均不回退到关键词补猜；重新解析可更新先前模型分类，但不能覆盖用户手选值。
- 是否启用本地提示的标记随现有会话内手动草稿保存、恢复和清空，不新增数据库字段。`forManualEntry`/`suggestForName` 仅用于尚未应用 AI 的手动录入；不在助手或 OCR 解析器中调用。条码仍经用户确认应用，不新增隐式 AI 请求或图片上传。

### 29.3 本轮状态与验证边界

- 在 `89aa7d7` 上继续保护第28节尚未提交的安装回执、摘要和手动提示修复；无新增依赖、schema 或后端改动，未提交/推送/发布。
- 同步调整回归源码：明确验证模型合法分类不被关键词覆盖、缺失分类不补猜、非法分类拒绝、草稿改名不切回本地提示，以及正常模型建议经最终确认后入库。原本把错误模型分类改成零食的断言随已确认设计变化替换，不删除校验、权限或写入确认覆盖。
- 按用户要求 **不运行测试、analyze 或构建**；仅源码/调用链复核和差异空白检查。没有实际模型调用、设备验收或本轮 CI 结果，不声明模型识别质量已验证。AI_CONTEXT 长期事实建议后续在验收后补充“AI 语义分类与本地手动提示隔离”。

### 29.4 请求携带合法参数表

- 新增 `AiIntakeContract`，为助手 `action.kind=intake` 与 OCR 草稿分别生成 JSON 参数表，直接插入两条服务实际发送的 system prompt。主服务、副服务和兜底服务复用同一 prompt；不增加额外模型调用，不改变发送授权、只发 OCR 文本及逐次确认边界。
- 分类枚举读取 `ProductCategories.values`；模型输出要求为一个标准分类值，不自创分类、不输出别名，不确定返回 null。接收兼容边界单独写入参数表：本地仍规范化既有别名并校验，并非“所有非标准值都拒绝”。模型承担语义分析，不能按名称重新分类。
- 助手入库：字段白名单读取 `AiInventoryAction.schemas['intake']`，必填 `kind/name/quantity`；字符串上限1000、日期年份2000～2100均与解析器共用常量；数量/阈值及保质期按第30节的分字段上限校验。日期为真实 `YYYY-MM-DD`，到期日不得早于生产日；保质期数量需生产日，提供数量时应同时明确单位。单位读取 `ShelfLifeUnit` 的 `days/months`，库存单位固定件，不额外生成 `unit` 字段。可选正整数未知时必须省略，不能返回 null；分类可为 null，其他未知可选字段优先省略，必填信息不明则追问。
- OCR 草稿：保持 snake_case 和既有字段，不增加数量或 action。保质期单位 `day/month`、日期精度 `day/month/unknown` 从解析器共用集合生成；未知字段可为 null，不完整日期不能补猜具体日。不将助手的数量上限、日期年份限制或复数单位套用到 OCR 解析器。
- 参数表是跨兼容服务的提示上下文，不是供应商专有 `response_format` 或严格 JSON Schema 的传输配置；未强制改变 Chat/Responses 协议。提示减少非法输出，不能保证模型服从；分类、字段白名单及各路径已有返回校验继续作为实际边界。OCR 的额外字段目前由解析器忽略，提示要求不生成，但不声称新增了额外字段拒绝机制。
- 本轮仅源码检查与 `git diff --check`；按用户要求不运行测试、analyze、构建或真实模型请求。无新增依赖、数据库或 UI 改动，未提交、推送、发布。建议后续验收时将“请求携带合法参数表”补入 AI_CONTEXT 的长期事实。

## 30. 2026-10-28：DS N1～N6 复核与修复

本轮基线 `09ddb90`，开始时工作区干净。只核对本轮分类契约、解析反馈、手动提示和条码来源，不扩展至其他 UI 或库存规则。实现状态不等于运行验收。

| 项目 | 核实及处理 |
| --- | --- |
| N1 别名宽容与输出要求不同 | 偏差成立，但别名兼容为第29节已确认行为，保留。参数表明确区分 `output_rule` 与 `receiver_compatibility`，不再把模型输出要求描述为接收端严格枚举拒绝；仍拒绝未知类别及非法类型 |
| N2 分类错误丢失 | 成立，实际首先在 `fromJson` 的 catch 中丢失，非法类型还可能提前被通用文本校验挡住。增加可选 `onError` 诊断回调，分类校验放在通用文本检查前；`displayText` 展示原有分类/类型等格式错误并追加“未执行任何操作”。`parse/fromJson` 的可空返回约定保持，非法建议仍不出现确认按钮，不抛异常打断聊天布局 |
| N3 手动冲突缺反馈 | 成立；原本不一定每次降为其他物品，编辑时会保留已有分类。抽取 `candidatesForManualEntry` 复用同一候选计算，在分类字段下显示候选与手选提示，不弹窗、不选第一项、不改变已有分类；手选后或已接受 AI/合法条码分类后隐藏本地提示 |
| N4 一个上限混用 | 成立。新增 `AiIntakeLimits`：AI 入库数量上限9999、阈值上限9999分别定义，保质期按天3650或按月120；同一常量用于提示和助手/OCR校验。OCR单位未知时上限3650，保留单位未知并要求核对，不猜单位。超限拒绝整条建议，不截断或自动换单位。仅约束新AI草稿，手动入库及历史数据不变；消耗/补充/采购等既有动作保留1000000技术上限，未随本轮收紧 |
| N5 OCR 未关闭本地提示 | 标题不准确：本地OCR只保存文字，OCR后AI路径已有关闭逻辑；实际为条码路径的独立缺口，成立。用户确认应用且分类可规范化时直接使用条码分类并关闭本地提示，优先级不再落后于名称提示。无合法条码分类时不锁来源，不覆盖已有AI/手选分类；关闭标记复用原草稿保存/恢复机制 |
| N6 可选整数 null 整条拒绝 | 已有严格行为合理，保留。契约补充“null 会使整条 action 被拒绝”，解析诊断给出具体字段正整数要求；与OCR可空字段继续分开，不静默删除无效字段来制造有效建议 |

数量/阈值9999与保质期3650天/120个月是本轮为AI草稿设置的保守建议范围，不代表数据库或业务通用最大值；超范围用户可在现有手动表单核对填写。没有迁移、历史回写、新增依赖或自动模型重试。AI分类仍由模型判断，本地不重分类。

本轮仅源码与调用链复核、差异空白检查；按用户要求不新增或执行测试，不运行 analyze、APK构建、真机或真实模型请求，均 **NOT_EXECUTED**。未提交、推送或发布；后续应分别验收助手具体错误可见性、条码应用后改名/恢复、手动冲突提示及AI数值边界。AI_CONTEXT 长期事实更新建议：验收后补记外部分类来源保护和分字段AI建议范围。

## 31. 2026-10-28：DS N7～N14 复核与局部修复

基线 `7e6a73e`，开始时工作区干净。本轮只修复相关诊断、状态稳定性和重复布局工作，不改变 AI 语义分类职责、合法参数范围、最终入库确认或既有页面样式。

> 后续审计确认本节 N10 的 `didChange` 同步方案引入了程序建议误标为手选的回归；该实现已由第32节替代，不应复用此调用方式。

| 项目 | 核实及处理 |
| --- | --- |
| N7 未知保质期单位被当作天校验 | 成立。助手路径用显式 `days/months/其他→null` 映射向 `validateShelfLife` 传递单位；单位缺省或 null 且数值4000时，保留“未识别保质期单位”的诊断，经现有 `onError` 和 `displayText` 展示，不生成可执行建议。未扩大支持的单位，不改未知单位的既有数值上限；其他非法非空单位仍拒绝 |
| N8 入库数量两层阈值不一致 | 不成立。`_prepare` 首先对 `action.toJson()` 调用 `fromJson`，入库数量在此按9999校验；随后 `_describeAppAction` 处理入库并提前返回。后面的1000000只检查消耗/补充，不是入库的第二个上限。补注释说明分支边界，不收紧其他动作或手动录入 |
| N9 候选集合的顺序语义不显式 | 为维护性改进。候选返回不可变 `List<String>`，按 `ProductCategories.values` 的显式分类顺序排列；内部仍去重，多分类不选赢家，不按商品名覆盖 AI/条码/手选分类 |
| N10 分类字段 key 随值变化 | key 确实会重建字段状态；具体设备上的“抖动”未复现。改为每个入库页持有一个稳定 `GlobalKey<FormFieldState<String>>`，外部建议通过统一方法同步分类和字段值，用户选择仍保持手选来源标记，不靠替换整个字段刷新选中项 |
| N11 方法名未表达状态修改 | 成立。`_suggestCategory` 更名为 `_applyLocalCategoryHint`，保持原来源保护；程序更新字段值统一走 `_updateCategory` |
| N12 队列标识依赖多次获取同一 future | 原代码不构成已确认运行错误。显式捕获一次 `tail = release.future`，赋值及 `identical` 共用该对象；前驱释放、后继占有、异常不毒化队列的规则不变 |
| N13 测试等待5秒的潜在间歇性 | 信息项，不能仅凭静态审阅确认 flaky。原测试按成功回执和弹层关闭两个条件有界等待，不是固定睡5秒；100次×50ms是真实延迟预算，并非精确墙钟硬超时，还包含 pump/调度开销。本轮不改测试、不放宽超时、不删断言；后续如有同SHA重复失败证据，再定位实际等待阶段 |
| N14 附件标题重复测量 | 成立于每次 build，不是无条件每帧执行。标签只取决于 `MediaAssetType`；有附件时改为测量全部两种标签各一次，无附件不测量。测量次数不随附件数增长，继续使用当前主题、文字缩放、方向和 locale 的实际 `TextPainter` 行高及向上取整，不缓存过时字号或裁剪大字 |

### 31.1 验证与范围

- 已做源码与全部相关调用点复核、`git diff --check`；未用 Python 复刻逻辑冒充 Dart 运行证据。
- 按用户要求不新增、修改或运行测试，不运行 `flutter analyze`、构建、真实模型请求或真机验证。本轮这些项目均 **NOT_EXECUTED**；之前 `7e6a73e` 的成功 CI 不覆盖本轮未提交修改。
- 无新增依赖、数据迁移、后端协议或自动写入；未提交、推送或发布。本次为局部实现细化，AI_CONTEXT 长期职责边界不变，不因源码修复升级为运行验收通过。

## 32. 2026-10-28：DS 分类来源标记回归复核

基线 `c9ad7ee`，开始时工作区干净。N1 成立，N2～N4 是同一根因在外部建议、草稿保存/恢复及歧义提示中的后果：`_updateCategory` 调用下拉字段的 `didChange`，而 Flutter 的 `_DropdownButtonFormFieldState.didChange` 会转发到业务 `onChanged`，把程序建议误标为用户手选。上轮第31节未识别这一框架回调行为，导致首次本地建议后其他分类更新被来源守卫挡住。

### 32.1 修复方式与边界

- 移除程序路径的 `FormFieldState.didChange` 调用和不再需要的字段 GlobalKey。下拉框使用固定 `ValueKey('intake-category')`，程序只更新 `_category`，随父级既有 `setState` 将新值传入 `initialValue`。核对 Flutter 官方 stable 分支 `packages/flutter/lib/src/material/dropdown.dart`：`didUpdateWidget` 在 `initialValue` 变化时调用 `setValue`，不会转发业务 `onChanged`，字段状态也不因值变化重建。
- `_categoryManuallySelected` 继续由真实下拉选择及明确的初始来源/草稿恢复管理；不通过临时全局回调屏蔽、不重建控件、不猜测旧标记纠正来源。用户手选/自定义分类仍优先；AI 和条码仍经原确认流程应用并关闭本地提示，之后改名不得重分类。
- 连续名称建议不再伪造手选标记，因此后续合法条码/AI 分类不会被该伪标记挡住，歧义提示也不会被该伪标记隐藏；本机草稿保存/恢复沿用正确来源。已有进程内草稿若已被旧版本错误标记，其值与真实手选不可区分，本轮不擅自批量清除标记或改写历史数据。

### 32.2 回归源码与验证限制

- 在 `intake_layout_test.dart` 补充4个 widget 用例：连续“薯片→洗衣液→歧义名称→电池”并核对字段 State 未重建；未手选的本地草稿重开后继续建议；先输入名称再经发送确认/应用确认连续接受两次 AI 分类；同一 AI 链路在真实手选后不覆盖，并检查编辑/重开后不恢复本地猜测。AI 使用 provider 替身，不触发真实网络，不直接调用私有方法；保留既有用户手选保护用例。
- 条码使用同一程序更新方法并完成调用链静态复核，未新增相机/条码端到端运行证据。上述测试源码不代表已通过；按用户要求不在本机运行测试、analyze、构建、真实模型请求或真机验证，也不用 Python 复刻代替 Dart/Flutter 验收。
- 本轮仅源码复核、官方框架源码核对及 `git diff --check`。无依赖、数据结构或视觉重设计；未提交、推送或发布。AI_CONTEXT 的用户手选/外部建议职责不变，无需以此次临时修复大改长期事实。

## 33. 2026-10-31：移动端 Apple 风格 UI 重构

### 33.1 授权、范围与结构

用户明确要求理解业务需求、放弃旧UI，并按指定 `apple-design` 技能重构、适配手机显示尺寸；AC-031记录本次目标。第24、27节的旧视觉保护在本次范围内被替代，业务规则及确认边界继续适用。开始时 `main` 工作区干净。

- `momo_mobile_layout.dart`：统一手机页边距与横屏安全区、720dp阅读宽度、可换行页面大标题、按实际宽度与字号选择一/两列的内容网格。保留12/14/16/18/22/28/36基础字号，主页面使用28dp大标题，应用缩放叠加系统缩放。
- `momo_theme.dart` / `momo_components.dart`（2026-11-09 迁移后的路径）：当时采用系统蓝与中性分组底色，默认配色已由第37节替代；轻实色卡片、16dp搜索文字、48dp最小搜索/主要按钮、44dp最小图标按钮继续保留。普通卡片不叠加阴影或模糊，浮动层与内容层分离；深色动作色提高亮度。
- 二级页面统一使用 `MomoAppBar.adaptive`：在Scaffold读取preferredSize前，按当前主题、文字缩放、返回/操作区域和标题实际测量计算工具栏高度；标题允许换行。侧栏内容区获得实际pane的MediaQuery尺寸，避免按整块横屏宽度误算。
- `momo_press_scale.dart`：复用Flutter原生按钮状态和语义，按下时立即产生原生highlight；缩放使用临界阻尼附近的 `SpringSimulation`（mass 1 / stiffness 440 / damping 42），从当前呈现值和速度重新定向。`disableAnimations` 或辅助导航时不缩放，仍保留按下颜色。
- `app_scaffold.dart` / `momo_floating_dock.dart`：五个稳定语义入口、较小导航边距和24dp圆角，保留动态标签测量与底部占位。移除库存可拖动悬浮按钮，入库移到页面标题区；键盘弹出仍隐藏底栏。侧栏允许垂直滚动，以适应横屏和大字号。

### 33.2 页面及业务入口

| 页面 | 当前重构 |
| --- | --- |
| 首页 | 家庭总览大标题；一个入库主操作；服务明细按需展开；四个提醒数值按宽度/字号回流；保留模块排序、采购、家务打卡、日历及真实HA控制链路 |
| 库存 | 常驻搜索、可清除查询、标题区入库/排序、分类横向滚动；卡片将名称/位置/批次、库存/效期、消耗分层；快捷消耗1件/补充1件/采购由明确按钮展开，沿用原用例 |
| 家居 | 状态与配置/刷新归入可滚动标题；断开配置说明可滚动；场景网格随字号适配；房间计数与空调快捷控制可回流。未接入场景执行仍明确提示未执行 |
| 我的 | 可滚动大标题与中性分区；设置列表标题16dp、说明14dp；常规图标32dp，大字时省略装饰图标，为文字让出空间；所有子页入口保留 |
| 提醒/采买/商品详情 | 共用页面阅读宽度和底部安全区；提醒数值网格与详情概览/信息字段按字号回流；保留确认、筛选及批次操作 |
| AI助手 | 实色28dp圆角表面；窄屏/大字将新建和历史收进会话选项；键盘或大字时优先保留输入和对话空间；对话正文16dp；发送授权、操作审阅及确认逻辑不变 |

未新增项目依赖、数据迁移、后端接口、Mock能力、网络请求或自动业务写入；旧主题偏好和数据不迁移。技能中的Web技术按现有Flutter能力实现，没有引入Web框架或第三方动效包。

旧实现清理：已删除库存悬浮入库按钮的拖动/吸附状态、旧首页品牌标题及摘要布局、库存折叠搜索分支与滑动操作布局、旧按压缩放实现；不保留新旧界面切换分支。后续引用复核清除首页、未配置家居页与AI快捷提示共4个无效主题参数。原Logo切换断言改为检查主题配色及固定导航标签，Dock测试使用新导航图标和标签。仍被引用的卡片、搜索、工具栏、主题选择和业务操作继续复用；历史预览图保留为设计记录，已明确标注不能代表新UI。

### 33.3 验证记录与限制

- 新增 `mobile_redesign_test.dart`：四种视口 × 三档字号 × 深浅模式的24项主页面回归，以及弹簧中途反向/减少动态、二级工具栏大标题、内容网格与横屏安全区用例。大字号通过合法应用偏好与系统缩放组合，并断言实际缩放值，避免被应用偏好范围校验回退到标准字号。既有流程测试改为展开真实服务明细、常驻搜索、标题区入库与可容纳完整文字的排序菜单；导航末项避让和业务结果断言保留。测试源码待运行，不记为通过。
- 本机PATH没有Flutter/Dart，`.dart_tool/package_config.json` 指向的 `/private/tmp/momobox-audit-toolchains/flutter` 已不存在。官方发布元数据与镜像请求均返回404；临时官方Git克隆因传输中断/early EOF失败，未提供可用工具链，因此 `flutter analyze`、`flutter test`、构建和新界面代码截图均 **NOT_EXECUTED**。不得用旧预览图或旧CI替代。
- 临时安装的 `tree-sitter 0.25.2` + `tree-sitter-dart 0.1.0` 仅用于Dart语法解析，安装在 `/private/tmp/momobox-dart-syntax-314`，不进入pubspec或系统配置；语法解析通过不证明Flutter API、布局或业务测试通过。
- 已从Flutter官方stable源码核对NavigationRail的原生scrollable支持；独立的系统“减少透明度”偏好尚未接入，当前实色回退使用高对比度/辅助导航信号，不能声称已覆盖该系统开关。
- 最终 `git diff --check` **PASS**；25个修改/新增Dart文件的tree-sitter语法解析 **PASS（0语法错误）**。这些检查不替代 `flutter analyze` 或 `flutter test test/presentation/`；后两项仍待可用SDK执行。本轮运行证据以差异空白检查、Dart语法解析与源码/调用链复核为限。Android/iOS真机视觉、系统键盘、VoiceOver/TalkBack及浮动材质性能均 **NOT_EXECUTED**。未提交、推送或发布。
- AI_CONTEXT更新建议：在本次运行及视觉验收后，将旧视觉保护范围更新为AC-031，并记录固定功能导航标签、常驻搜索/标题区入库及动态字号回流；当前仅提出建议，不把源码状态升级为已验收长期事实。

### 33.4 CI 第61次运行的打包前置测试修复

2026-10-31复核提交 `1ca3b1fc7c939954e30e7a44b215ef88f661884e` 的Actions运行 `41178507303`（第61次）：静态分析、iOS unsigned build和后端验证通过；Flutter单测出现2项失败并最终达到10分钟步骤超时，因此Android debug、正式安装包及发布步骤未执行。该运行结果不覆盖以下未提交修复。

- `mobile_redesign_test.dart`：首个视口用例结束时，卸载ProviderScope触发Drift的零延时查询清理定时器；原来的无参数 `pump()` 不推进假时钟，直接注册 `database.close` 为teardown又可能等待未完成的异步清理，导致定时器残留及后续用例停滞。改为 `try/finally` 在成功和断言失败路径均卸载组件，显式 `pump(Duration.zero)` 排空零延时任务，再通过 `tester.runAsync(database.close)` 完成数据库关闭。保留全部视口、字号、深浅色及交互断言。
- `home_ha_quick_actions_test.dart`：服务状态重构为默认折叠，测试先验证明细隐藏，再点击展开并检查HA真实连接状态；保留“已连接”及非“未接入”的原断言。未改变生产状态判断、界面或业务实现，也未放宽CI超时。
- 本轮验证：2个修改Dart文件的tree-sitter语法解析、`git diff --check`通过；本机仍无Flutter/Dart，官方SDK元数据下载返回404，未能复跑Flutter单测、analyze或Android打包。需在新提交的CI运行中确认测试和安装包产出，不能将修复源码记为打包成功。未提交、推送或发布。

## 2026-11-02：日历跨日与提醒刷新续修

用户要求识别当前需求与代码后继续实现。基线为 `76d6b62`，开始时工作区干净；按 REQUIREMENT AC-026 补齐已批准的前后台日历重算，并加强 AC-018 的真实数据保护。首次导入、分类/日期与三模式运维已有实现，不能根据早期章节重复开发；HA 场景/脚本结果语义、事件来源及 D-07 完整灾备仍待确认。

### 现状缺口与实现

- 库存模型的日期状态随当前时间计算，但 `inventoryProvider`、提醒摘要和通知主要由数据库事件驱动；无写入的单机前台跨日或后台跨日返回，缺少主动重算入口。
- 新增 `CalendarRefreshScheduler`，独立于 NAS/网络；前台按家庭时区（单机为本机时区）安排下一次午夜，并至多每分钟检查日期/本机 UTC offset。普通检查不读写数据库、不重排通知；日期或本机时区改变才刷新库存流和统计缓存，再由既有库存监听重算摘要及通知。
- `CalendarDate.untilNextDay` 按目标时区构造次日午夜，避免用固定24小时跨越夏令时；单机显式 instant 先转换为设备本地时间，日期字段的 encode/decode 仍保留原年月日。
- 后台停止定时器，恢复前台比较日期/时区指纹；同日且时区未变的权限弹窗返回不触发额外重排。原通知设置页继续负责同日权限恢复，未替换其测试通知互斥逻辑。
- App mount/start、unmount/stop；Provider dispose 完整释放观察者/定时器。Provider替换后已挂载App转接新实例；库存数据携带的家庭时区只重设定时器，不形成刷新反馈循环。
- App通知同步只接受当前已成功读取且非加载状态的库存及提醒确认。初次确认流未就绪、带旧值的刷新中或错误状态均保留原计划，不把空确认列表或旧缓存当作有效数据；恢复数据后由原监听重试。

### 修改范围与验证入口

生产入口为 `lib/application/calendar_refresh_scheduler.dart`、`lib/domain/inventory/calendar_date.dart`、`lib/presentation/controllers/providers.dart` 与 `lib/app/momo_box_app.dart`。无页面视觉、依赖、业务数据结构或后端协议变化；库存数量、FEFO写入校验、同步队列/游标继续走原有路径。

回归源码：`test/domain/calendar_date_test.dart`（午夜/日期线/23与25小时日/单机instant）、`test/application/calendar_refresh_scheduler_test.dart`（午夜、后台/同日返回、时钟跳变、切时区、重挂载、销毁）、`test/app/calendar_refresh_wiring_test.dart`（真实Provider接线、确认过滤、跨日重读、替换/卸载及读取失败保护）。

本机无可用Flutter/Dart SDK，仅执行Dart语法解析、引用及空白检查；新增回归、analyze、build和真机行为为 **NOT_EXECUTED**，不能据源码断言验收通过。运行证据与后续入口见 VALIDATION 同日记录。验证后建议局部补充AI_CONTEXT中的前台跨日重算与App通知读取保护；本次未改其长期事实。

## 34. 2026-11-02：“我的”一级/二级设置重构

本次以 `76d6b62` 干净工作区为基线，用户授权重组“我的”页面，范围见 AC-032。

- `SettingsScreen` 从14个平铺入口缩为6个入口，分为使用偏好、服务与协同、数据与应用。首屏名称与底栏“我的”一致。
- `SettingsCategoryScreen` 用四个明确分类组织详细入口：外观与显示（主题、字号）、智能服务（AI配置/用量、条码）、家庭与同步（NAS、HA、同步）、数据与隐私（统计、备份、隐私、诊断）。提醒、关于从一级直达。原有业务页面复用，不保留旧长列表分支。
- `_SettingsGroup`/`_SettingsLink` 统一实色分组、原生按下反馈、60dp最小行高和文字换行；较大字号省略装饰图标，分隔线同步回退到文字边距；页面沿用手机边距与阅读宽度。
- `_openSettingsPage` 把新设置详情放到根Navigator上，隐藏shell底部导航；沿用MaterialPageRoute的原生返回行为。减少动态效果或辅助导航启用时使用120ms淡入淡出；详情统一补底部SafeArea，原设置页面无须携带不可见Dock的占位。列表使用PageStorageKey保留返回位置。库存统计复用原StatisticsScreen，通过相同返回栈进入。
- 更新24组移动端回归，逐一进入四类设置、检查实际字体缩放、隐藏Dock及返回位置；原末项可点击回归改为验证新二级导航。补设置逐级返回、诊断入口、主题保存及减少动态转场用例。断言与路由变化对应，不删除原核心行为检查。
- 本机Flutter/Dart executable仍缺失，暂时只能执行tree-sitter语法检查与`git diff --check`；这些不替代Flutter analyze/test/build。修改在隔离分支执行CI，正式发布与真机视觉验收未在本次范围内授权。实际执行证据另行补充。

AI_CONTEXT更新建议：AC-032完成运行与视觉验收后，记录“我的”六入口与根Navigator详情；当前不把源码状态写成已验收事实。


## 35. 2026-11-02：普通历史与后端媒体/OCR/AI

对应用户确认的AC-033～035。双模式替代此前“NAS永不提供AI Proxy”的旧设计：单机保留本地处理；明确选择家庭后端同步后，图片正规化/存储、OCR、说明书检索及模型调用由Go后端负责。手机继续组装已授权文字上下文与合法参数表、校验结果并确认业务写入。没有多工作区/改绑迁移、任意代理地址、模型工具执行或自动库存写入。

详细接口、限制、迁移和故障恢复设计见 `nas/06-backend-processing.md`。后端增加独立processing服务，组合根注入已有认证路由，模型目标/密钥仅从NAS环境读取；Docker镜像增加Tesseract及中英文数据，未新增Go/Dart依赖。图片字节与状态入PG，复用现有数据库备份路径。上传以UUID+源SHA幂等，删除墓碑与上传事务锁协调；OCR有持久状态和有界租约，AI结果按家庭/用户/request_id保存，重复请求不重复推理。

普通库存历史复用consumption_records，新增独立提交有序游标；库存同步完成后只读拉取历史，SQLite每页数据和游标原子提交，operation_id+batch_id消除本机乐观记录回流重复，不修改库存数量。保留客户端发生时间和服务端记录时间；旧outbox有精确唯一证据时关联，证据缺失不猜。Drift 6→7仅新增三个原生辅助表，避免更改既有媒体业务行或核心JSON格式；迁移不删除原图和OCR。

现有页面布局/主题保持，图片状态与提示、说明书OCR检索文案、AI发送授权和连接测试结果按实际路径更新。库存历史改为监听数据库，使远端历史落地后可刷新。已选后端但登录/绑定不符或未选择远端同步模式时明确阻止，不以手机OCR/密钥偷偷兜底。NAS AI配置通过部署环境维护；手机原配置用于单机模式，后端模式测试显示NAS当前服务。

运行与未执行证据见VALIDATION对应记录。AI_CONTEXT长期事实建议在设备验收后局部更新双模式处理边界及schema；本次不把实现源码或模拟OCR/AI测试升级为实机通过。


## 36. 2026-11-02：自动持久化部署密钥

配置加载保留原环境变量语义。三项密钥均显式提供时直接验证，不访问文件；有缺项时读取 MOMO_DATA_DIR（默认 /data）下版本1的 secrets.json。文件必须私有且为普通文件，结构/版本/三项完整值验证失败即停止，错误不包含文件内容。环境变量优先且不回写已有文件，避免隐式轮换；全显式旧部署继续保留原值，删除环境变量不是自动迁移。

文件不存在时，serve/migrate通过crypto/rand分别生成JWT与refresh的32随机字节十六进制值、HA的16随机字节十六进制值（满足现有32字节加密接口），补齐缺项并验证整个配置后保存。新目录0700，同目录临时文件0600，写入并fsync后以硬链接排他发布，再同步目录；竞争者读最终获胜文件，不覆盖、不读取半文件。文件系统不支持硬链接或无写权限时报错；不会回退到临时内存密钥。healthcheck/schema-check使用LoadConfigReadOnly，不初始化。

UGREEN单文件模板位于deploy/nas/ugreen-v0.12.67/docker-compose.yaml：latest、外部PG专属库/网络、18473:8080和./data:/data，删除手填三项密钥；文件夹名称保留此前交付路径，不表示固定镜像版本。原有固定版本/.env运维模板继续保留，不能假定旧运维脚本已备份新增文件。备份/恢复需同时保护原secrets.json；文件丢失会造成HA凭据不可解密及会话失效。

无UI、数据库schema或依赖变化。工作区代码须经构建发布后精简模板才能使用；容器/NAS/PG18验收单独记录。AI_CONTEXT更新建议：验证发布与设备运行后补充这一配置约定，避免将旧.env/固定版本说明误当本次简化模板的要求。

## 37. 2026-11-09：五入口视觉落地与家居环境读取

用户确认本会话V2及压缩后的环境摘要并要求实现。开始时业务工作区干净，仅有本会话未跟踪的两版原型目录；原型与历史效果图保留，不将其当作Flutter截图。

### 页面与复用

`AppScaffold` 改为助手/物品/今日/家居/设置，路由 `/assistant` 使用独立 `AssistantScreen`，复用应用级会话业务状态与确认流程，默认 `/` 高亮中央今日。助手可进入原 `AiSettingsScreen`。共享默认主题改为已确认的暖白/鼠尾草绿；其他主题与字体缩放保留。首次落地时保留的弹层兼容路径已按第38节删除。

今日增加真实提醒概览与关注物品，保留其余模块和用户排序。物品改为自适应一/两列，读取已有商品图片流，无图用中性图标，不生成假商品图；原指定批次消耗、快捷消耗/补充/采购和详情入口保留。家居按实体实际区域分组，设备摘要在上，详细亮度/温度控制仍在原控制面板。`sensor`/`weather` 不再投影成可控开关。设置增加直达AI服务并保留原设置分类和数据/诊断入口。

### 环境分层

- `home_environment.dart`：可空读数、独立来源/读取时间、过期标记、摄氏度转换、坐标和配置校验。没有测量值时不填默认25度。
- `home_environment_service.dart`：仅从已选可见实体映射传感器数值或weather属性。传感器检查device_class/单位，未知、NaN、越界、实体不匹配、未来时间拒绝；不读取climate目标值。HA时间为NAS的fetched_at，表示读取时间，不宣称传感器实际采样时刻。
- `PublicWeatherService`：用户搜索/选择城市后使用Open-Meteo地理编码与当前天气接口；固定HTTPS主机、10秒超时、响应大小/字段校验、UTC epoch时间、摄氏度、城市隔离的10分钟内存缓存。失败保留缓存并显式标过期，手动下拉可使缓存到期。没有手机定位或后台轮询权限。
- Provider组合逐字段选取新鲜HA值或公共天气，HA旧值仍可标为上次数据；读取页面关闭后分钟时钟销毁，App后台不发新公共天气请求。没有改动原HA设备控制或库存写入事务。
- `HomeEnvironmentCard`：紧凑双栏，最低字号沿用应用12dp辅助文字，44dp来源入口；放大字体改为纵向，优先可读和可操作，不能强制锁死为概念稿128px。
- `EnvironmentSettingsScreen`：从既有授权列表选择传感器/weather，可展开查看各项来源和时间；明确公开天气查询的数据去向、城市选择及停用。配置存于现有 `app_settings` 的 `ha_environment_v1`，沿用 `ha_` 不参与核心JSON迁移的规则；不新增schema、依赖或后端API。

公共天气采用Open-Meteo当前公开服务，显示署名和许可入口；实际目标网络/城市覆盖与服务可用性需联网验收。室内按明确选定传感器显示，未增加自动房间传感器推断或室内体感公式。手机手选来源不改变HA白名单。

### 验证边界

新增 `home_environment_service_test.dart`（单位/授权实体/缺失/时间/缓存/失败）和 `home_environment_card_test.dart`（280/320/390宽度与1/1.3/3.4字号/混合来源）。既有导航、设置层级、视口和业务流回归按已确认的导航更新。测试源码不是运行证据。

Flutter/Dart不在PATH且旧package_config指向的临时SDK/依赖缓存已不存在。官方与中国镜像的发布清单均404；官方Git下载无完成进展，仓库探测又因RPC传输中断失败，停止临时SDK尝试。本轮未能执行flutter analyze/test/build或原生截图。已执行的Dart语法解析、相对导入与差异空白检查单列在VALIDATION，不称为完整验收。无提交、推送、发布。

AI_CONTEXT更新建议：完成Flutter/设备验收后更新默认主题、五入口、独立助手及环境来源规则；本轮不将源码状态升级为已验收长期事实。

## 38. 2026-11-09：旧 UI 路径收敛

用户明确要求删除无引用的旧代码，并将有引用的旧展示迁到当前体系后移除旧实现。本节替代第37节最初保留助手弹层兼容的决定。

- `AssistantScreen` 移入 `presentation/screens/assistant_screen.dart`，删除旧助手 Widget 文件、弹层打开 API、`fullPage` 分支和关闭助手按钮。应用路由及会话/库存操作/深色/视口测试全部迁移；离开助手页继续接收在途回复仍由 `AiConversationStore` 负责。
- 混合计划的局部状态只有清空和基于旧值复制，没有创建计划入口；删除其模型、状态枚举、确认/取消回调及卡片。真实 AI 建议的权限检查、快照确认、入库草稿与执行回执继续使用原业务流程。
- `momo_components.dart` 为唯一共享组件入口，提供 `MomoCard`、`MomoSearchField`、`MomoAppBar` 和原生语义的 `MomoCapsuleButton`。迁移全部调用方，不提供旧名字的 typedef/export 包装；删除卡片磨砂开关、逐组件皮肤覆盖和无引用的库存皮肤图标字段。
- 卡片/搜索/导航表面色与页面强调色统一由 Theme 提供，消除深色模式下直接使用浅色皮肤 primary 的另一套颜色来源。主题中心保留皮肤色样，吉祥物名称/图标保留用户偏好；标题栏和 Dock 的浮层模糊、高对比度及减少动态效果处理不变。
- 删除没有调用方的 `/profile` 重复页面路由及导航特判；仅保留当前五入口。删除始终为空的演示场景状态、展示容器与 `SmartScene` 类型，真实设备/耗材联动/环境读取不变。仅被一个旧测试引用的 `MockSmartHomeRepository` 删除，改测真实控制器的未配置状态；scene/script 回归覆盖今日和家居两页不能伪装开关。

没有数据库、配置键、后端接口或依赖变化，存档与主题偏好不需迁移。历史设计稿/审计材料保留。AI_CONTEXT 的长期事实更新仍建议在 Flutter/设备验收后进行；本节与 VALIDATION 记录当前源码及验证边界。

## 39. 2026-11-10：V2 原型到 Flutter 页面的对照修正

用户反馈安装的 `0.12.89` 与确认渲染不一致。本轮从 `2f7ceb9` 干净工作区继续，视觉基准为 `mockups/apple-concept-v2/` 及最终紧凑环境稿。第37节记录的初次实现仅完成部分主题、导航和页面改造，不能视为完整视觉还原；此前浏览器原型和 CI 编译通过也不能代替 Flutter 页面视觉验收。

### 实际修正

- 共享家庭栏、问候前的日期/简短说明、默认主题的暖白与鼠尾草表面统一到实际页面。今日为日期问候→提醒主视觉→双快捷入口→两条真实关注物品→助手入口；其后保留可排序的采买、家务和家居模块，提醒汇总/日历与服务状态移到辅助区。没有删除业务或重置用户模块偏好。
- 今日主视觉采用 Flutter 原生绘制的装饰插画；`MomoProductImage` 统一今日关注行和库存中的真实商品图片，无图显示中性占位。插画不作为真实商品照片或库存数据使用。关注行将到期状态和使用建议分行，去掉挤在一行的旧提示布局。
- 助手统一顶部会话工具、AI服务入口、欢迎构图、分隔式提问和底部输入卡；删除旧聊天快捷chips。输入卡保留明确发送入口与未配置状态，实际服务、持久会话、迟到回复、授权与逐次写入审阅沿用现有实现。
- 物品删除大块提醒摘要，改为紧凑关注筛选与真实数量；到期标签移到图片区域。搜索、分类、排序、消耗/指定批次及补充/采购入口仍可达。没有用原型的6个静态商品替换库存。
- 家居增加真实区域标签筛选和双列设备网格；权限改变后已消失的房间回退全部。环境仍在顶部紧凑展示来源和时间，大字时来源入口变图标并纵向回流；修复3.4倍字下来源按钮横向溢出。最终紧凑稿已取代早期房间插画hero，不重新加回大占位；未接入场景不伪造操作。
- 设置一级为AI服务、家居连接、家庭与同步、外观与显示、提醒与通知、数据与隐私六项。AI/HA配置一按直达；数据详情保留统计、备份、隐私、诊断、识别/用量和关于。列表采用细分隔线和简洁图标；根Navigator详情隐藏Dock，返回位置与大字缩放继续验证。
- Dock在保留原生NavigationBar目的地、点击/键盘/语义和动态占位的基础上，用完整圆角选中块包住图标和文字；中央今日使用实色且文字/图标为前景色。删除只围住图标的旧可见选中态，无新旧视觉切换分支。

无新增产品依赖、数据库、设置键或后端协议。所有测试专用设备/环境数据只存在于测试文件，不能进入生产Provider或网络请求。

### 渲染与验证

临时官方stable源码及对应engine pin `89c39edfdfae2949f6806e4a315c0c08522238b7` 在 `/private/tmp/momobox-v2-toolchain/` 组成Flutter工具链；Flutter 3.47.9 / Dart 3.13.7。为让源码快照可启动而初始化的SDK Git记录仅在临时目录，不是Flutter官方framework提交，也不是业务仓库提交；没有安装系统SDK或修改系统PATH。

Drift生成、完整analyze、1011项Flutter测试通过。`v2_visual_capture_test.dart` 在真实MomoBoxApp内切换五个生产路由；深浅色各5张390×844逻辑视口截图及两张总览留在 `validation/2026-11-10-ui-v2/`。用隔离内存库存、测试NAS边界、环境Provider及开源中文字体，明确不是用户现场数据或安装包截图。原有业务回归仅更新已改变的入口/层级、滚动与动画等待，不删除服务失败、权限、库存或回执断言。

流水线增加同一Flutter渲染入口和按提交命名的截图artifact，缺少截图会报错。它提供可复核的代码渲染，不进行逐像素自动相似度判定；此工作区尚未推送，新增CI步骤未在远端执行。

Android/iOS构建、真机安装、系统字形/键盘/读屏、实际NAS/HA/天气/模型验证为NOT_EXECUTED。本机无Android SDK和完整Xcode，不能把本地渲染与1011项测试说成安装验收。没有提交、推送或发布，已安装0.12.89不含本次修改。AI_CONTEXT更新建议：以后记录已通过的本地工具链/渲染入口与六项设置结构时，继续独立保留安装和现场验收状态。

## 40. 2026-11-10：移动端纵向密度调整

根据用户实际安装截图反馈，收紧共享家庭栏/页标题与今日页模块间距，保持V2构图、字号、皮肤和业务入口。家庭栏下边距16→4dp，页标题外边距12/20→4/12dp、内部间距10/6→6/4dp；今日模块间距24→16dp、提醒卡后间距18→12dp。提醒卡减少内边距和段落间距，标题回归既有统一行高；快捷入口移除叠加内边距，最小触控高度仍为48dp，文字增大后自然增长。关注物品行垂直内边距8→6dp，保留52dp图片。

390×844dp实际Flutter渲染中，提醒卡209→177dp，“最近需要关注”标题上移92dp。共享调整同时作用于物品、家居和设置的家庭栏/页标题，助手布局与二级业务页面不另行重构。渲染前后使用同一隔离数据和momo红色主题，证据见 `validation/2026-11-10-ui-density/`。166项相关回归及2项五页深浅色渲染通过，analyze无问题。未打包安装或发布；没有依赖、配置键、数据库或后端变化。

## 41. 2026-11-10：容器默认自动初始化与迁移

用户要求首次启动自行初始化、后续延续，替代第20/21节及此前“不在容器默认入口自动迁移”的范围限制；对应 REQUIREMENT AC-039。参考 PostgreSQL 官方 `docker-entrypoint.sh` 的持久化状态判断和 Gitea `models/db/engine_init.go` 的先迁移后启动方式；MomoBox 以数据库迁移台账为依据，不使用容器文件作为数据库已初始化的唯一证据。

已读取的上游源码：`https://github.com/docker-library/postgres/blob/master/docker-entrypoint.sh`（检查PG_VERSION后决定是否初始化）与 `https://github.com/go-gitea/gitea/blob/main/models/db/engine_init.go`（InitEngineWithMigration先执行migration，再同步表结构）。只参考启动顺序和持久化状态判断，不引入其代码或依赖。

- Dockerfile 默认 `CMD ["start"]`，root运行和二进制 ENTRYPOINT 不变；Compose不添加命令。`start` 沿用现有持久化密钥，使用5分钟可取消上下文运行 `SQLMigrationRunner`，成功才调用 `serve`；直接 `serve`、`schema-check` 的迁移检查仍只读。
- 自动模式在每个 migration 的 advisory transaction lock 内检查 public schema，与现有SQL明确的search_path一致；首次只接受无业务对象的空schema，允许预装扩展。已有表/函数/枚举等对象却缺失或没有迁移记录即拒绝，不自动收养无台账旧库。数据库或角色仍由部署者预先提供，不自动探测、切库或创建实例。
- 已有记录核对版本/名称/checksum并要求是镜像迁移的完整前缀，拒绝历史缺口或未知新版本。复用原版本事务，只执行未应用SQL；失败回滚当前版本，已提交版本保留，下次继续。原迁移文件未修改，无新业务表、依赖或密钥轮换。
- 真实SQL验证发现原outer-transaction正则不能跨过行注释后的空行，导致0002等文件残留BEGIN/COMMIT，提前结束runner事务并释放锁。修复runner中的空白/注释处理并增加原始migration文件回归；不修改已发布SQL及其checksum。
- 启动日志保留安全错误类型或SQLSTATE，不复制DSN、原始PG错误或业务行；迁移失败不会进入HTTP监听。显式 `migrate` 保留详细人工诊断入口。
- 自动数据库准备不等于备份或灾备准入，不检测部署目录的`.momobox-restored`标记。已有数据升级继续先备份、停止其他同库后端并遵循恢复隔离；不支持混合版本滚动升级。

新增模拟回归覆盖首次、重启、增量升级、失败后继续及异常台账；真实PostgreSQL回归只读取显式 `MOMO_TEST_DATABASE_URL`，在成功创建的随机新数据库中执行镜像原始迁移，校验并发、数据保留、pgcrypto预装、无台账拒绝及事务重试，清理仅作用于该测试库。测试角色需要CREATEDB，现有CI的专用PostgreSQL初始化角色具备此权限。运行结果及本机工具链限制见VALIDATION；代码落盘不代表新镜像已发布或NAS已验收。

## 42. 2026-11-11：内部与外部默认端口18473

按用户要求，将 `DefaultHTTPAddr` 和Docker EXPOSE改为18473；四套NAS Compose显式设置 `HTTP_ADDR=0.0.0.0:18473`，映射右端18473，三套.env示例及宿主默认值也统一18473。现有healthcheck按同一HTTP_ADDR构造探测地址，无需增加另一份硬编码端口。精简模板也显式设置HTTP_ADDR，因此既有支持该变量的镜像可通过更新Compose调整监听，新镜像自身默认值仍须发布后生效。

手机NAS设置的输入示例和地址格式错误提示同步改为18473，仅更新文案，不改布局或用户已保存的URL。已有部署的旧HTTP_ADDR、端口映射和.env不会被替换镜像自动修改，需同步调整并重建后端；宿主端口仍可按原MOMO_BACKEND_PORT定制。两处Go测试和一个Dart假API中的8080作为自定义地址fixture保留，避免把任意端口支持误改成只允许18473。历史记录的18473:8080不重写，本节替代该默认方案。

## 43. 2026-11-11：注册弹窗保留输入与 HA 家庭身份门禁

注册页面原来仅校验8位密码，并在网络请求之前关闭弹窗；NAS实际注册规则为12个Unicode字符起、72个UTF-8字节封顶。新增NasAuthValidation复用该边界；NasAuthDialog自行管理输入控制器、提交中状态和错误，onSubmit完成且登录成功后才关闭，失败不销毁表单。常见NAS认证错误显示中文说明，不复制请求内容。

HA仍由NAS保存令牌并检查家庭权限，不增加直连或免登录路径。配置页观察NasAccountState，明确未登录、家庭缺失/读取失败及普通成员权限，复用现有NasSettingsScreen作为处理入口，禁用不满足权限的保存/测试。家庭尚未available时，共用会话repository不允许HA请求。创建家庭或申请获批后需取得新的家庭令牌，NasAccountController在发布available状态之前调用既有refresh；失败保持门禁，旧会话响应仍按revision丢弃。HA保存失败时不重置表单dirty状态。

只调整现有配置反馈和校验，不重设计页面，不改后端API、数据库、现有账号密码或依赖。测试中的HTTP响应只用于验证状态和权限，不作为NAS/HA现场证据。AI_CONTEXT更新建议：完成安装及现场验收后，补充注册密码提示与HA需要NAS家庭身份的约定。

## 44. 2026-11-12：设备令牌绑定与同步Provider稳定性

现场日志为sync/conflicts 401→auth/refresh 200反复发生。两个源码原因叠加：独立POST /devices只登记设备，不更新登录的DeviceID；原refresh延续空DeviceID，HTTP同步门禁currentDeviceID持续拒绝。另一方面，nasSyncApiProvider、syncWorkspaceIdentityProvider等观察整个NasAccountState，每次refresh发布新的auth对象都会销毁API，使在途重试失败，页面又按新API重新加载冲突列表。

RefreshRequest增加可选device_id；服务通过现有DeviceReader读取当前用户/家庭设备并排除撤销状态。PG轮换事务允许未绑定→同账号当前家庭已登记设备；目标device/family/member先FOR SHARE，再锁refresh/user并复查当前家庭，保留撤销与轮换一致性及旧锁顺序，已绑定会话不允许换设备。刷新记录的MATCH FULL约束与普通刷新/跨家庭丢弃旧设备规则不放宽，无schema变化。

NasAccountController在注册返回后以及_loadDevices找到本机设备后调用显式绑定刷新，设备loading期间不提供同步API，失败显示错误或登出；不采用客户端解析JWT来推定权限。NasAuthService把显式绑定排在已有刷新后，使用轮换后的refresh值，并继续检查会话代次。Provider只观察与身份/设备就绪有关的字段；动态token provider提供新令牌，纯auth对象更新不会重建API、engine、workspace identity或initial import service。真实身份/设备/工作区变化继续销毁旧transport，迟到响应检查不移除。

同步页读取远端冲突失败展示净化后的NasApiError.message，包含设备绑定缺失时的处理步骤；只调整错误文案，不重设计UI，不改库存、outbox、冲突、同步模式或游标。没有新增依赖或数据库迁移。AI_CONTEXT更新建议：在App/NAS现场验收后补充设备绑定就绪与纯token轮换保持同步组件稳定的长期约定。

## 45. 2026-11-12：AI 后端错误说明与 HA 初始实体目录

AI连接测试复用backendResolver，但对选中NAS处理的认证、家庭绑定、设备就绪、工作区归属、首次同步模式使用明确安全说明；不读取手机密钥用于后端模式。能力接口backend_ai=false提示仅NAS部署模型配置是生效配置。NAS错误按HTTP安全分类与已知错误码提示；AI_RESULT_UNKNOWN要求先核实，不自动重发。仍不展示响应正文、令牌、密钥或上游地址。

HA新增owner/admin专用 GET /home-assistant/integrations/{id}/catalog，返回当前家庭已发现实体的权限设置目录，主动省略缓存状态及状态时间。常规 entities/state/commands保持原授权过滤。保存HA后先保留服务端返回的integration ID，再调用discover，刷新目录；发现失败保留已保存配置及可重试入口。配置页可为owner/admin自己或其他角色分别修改can_view/can_control及已有typed-command allowlist，默认不授予未记录的权限。没有数据库迁移或依赖变化。

错误映射与本地模拟回归不代表现场NAS/HA或真实模型通过；接口需随NAS后端镜像更新，旧后端由404提示更新。

## 46. 2026-11-13：设置通知隔离与同步/环境刷新稳定性

现场200循环与此前401循环分开定位：Drift按表失效，sync_workspace_binding查询在任何app_settings写入后都重发同一字符串，导致FutureProvider重新加载归属、旧API失效、engine替换并触发调度。watchBinding对持久值distinct；SettingsRepository.watchValue同样按单键字符串distinct，避免同步元数据唤醒主题、字号、首页模块等无关消费者。归属/会话校验、错身份阻断、迟到响应保护不移除；库存仍按既有依赖重新计算，不能因此忽略真实业务或提醒策略变化。

同步概要入口在已登录/有家庭/可绑定或已匹配时自动prepareCurrentDevice，复用原设备注册和令牌绑定；检测已保存设备撤销时拒绝自动准备。归属弹窗和服务端bootstrap模式选择继续显式保留，空家庭merge_required=false也显示available_modes。立即同步先检查是否已有确认mode；未确认则读取bootstrap，已有模式的中断恢复继续走原scheduler。engine变化时清空旧可选模式，避免跨上下文复用选择。

环境配置监听先过滤相同原始字符串。公共天气FutureProvider按名称和坐标分组，独立于HA状态通知；homeEnvironmentProvider同步组合当前授权HA状态与同城市天气的AsyncValue，普通刷新保留值，城市变化切换到独立Provider。来源/权限变化时按当前HA实体重新计算，不复用上个家庭的整体环境快照。公共请求按城市合并在途请求，成功缓存仍10分钟；注入clock用于到期回归，不篡改服务端current.time。原下拉同时使服务缓存及天气Provider失效。

environmentHaRefreshProvider只在环境被观察且配置了HA来源时监听分钟时钟；前台沿SmartHomeController.refresh既有并发合并/认证/目录/权限路径刷新，后台跳过。来源页打开后主动刷新并保留手动刷新及授权入口。模板温度sensor在device_class缺省时允许以C/F单位识别；显式不兼容类型、无状态、不可见实体拒绝，湿度仍要求humidity与百分比。

搜索结果组合name/admin3/admin2/admin1/country，补充feature_code对应类型及经纬度，相同标签和坐标去重。保存的旧城市坐标保持原值，可重新搜索选择；新增可选description兼容既有ha_environment_v1 JSON，不改schema。公开接口实读的成都结果包含成都市省级行政中心、吉安市/达州市/阿坝州普通居民点；原页面省略admin2造成三条四川标签相同，不能把地名库记录当行政市真实性证明。

必要UI变化限原同步按钮与引导、环境来源刷新/授权入口及地名说明，未重设计今日页/环境卡片。AI_CONTEXT更新建议：设备与NAS实测后记录“设置按值去重不改变会话、同城市环境刷新保留数据”的长期约定；本轮不以本地测试替代现场验收。


## 47. 2026-11-13：强制 NAS 接入、离线缓存及模型目录

### 自动连接与入口

`NasRequiredGate` 包裹 App routed child。未连接时由独立 Navigator 承载 NAS 地址、账号、家庭邀请码和登录对话框；业务导航在完成前不可达。连接正常/缓存只读共用稳定 key，切换提示条不重建业务滚动状态。前台30秒探测和 resume 重连复用连接控制器；后台停止定时器。被动健康检查不先把已在线状态改为 checking。

`NasSetupController` 按 endpoint/user/family 合并并发请求并检查会话代次，顺序执行家庭初始化、设备准备、持久化工作区检查、自动 `join_and_merge`、旧资料幂等导入和有界同步续跑。绑定流更新先落稳后才构造引擎；普通令牌轮换/内部设置通知不重建 transport。切账号使旧任务失效，不自动改绑旧数据。只有导入、分页和首轮同步完整才保存 `nas_setup_complete`；自动接入失败保留数据，连接页可进入冲突/拒绝记录审阅。

首次接入复用单一 NAS 设置页，进度显示在账号区域下方，失败弹窗关闭后可在页面再次打开。归属不一致时弹窗提供二次确认清除本机数据的入口。确认目标固定到当前 NAS、账号和家庭，SQLite 事务清除旧业务记录、媒体索引、待同步变更、同步游标和完成标记，同时绑定空的本机工作区。保留 NAS 连接、当前会话、设备标识和主题/字号；媒体文件清理可在中断或失败后续跑，随后走当前家庭的首次同步。

NAS 新增 `POST /families/initialize`，默认创建“我的家庭”/Asia/Shanghai。事务 advisory lock 串行化首家庭创建，旧 POST /families 同样受约束。first_setup 首账号创建使用另一把事务锁关闭并发竞态。已有家庭不能通过初始化接口授予身份。

迁移 `0019` 新增 `family_join_requests`。注册携带 `invite_code` 或已有账号调用 `POST /families/join` 时，在同一事务校验邀请、保存待审申请、扣减一次可用次数。注册同时写入账号和无家庭权限的刷新会话，失败一起回滚。同一账号只能有一条待审申请，重复提交不重复扣次。有效期只在提交时检查，拒绝不退次数。App 不保存邀请码，申请人通过 `GET /families/join-requests/me` 查看进度。待审及拒绝均不进入设备和同步初始化。

家庭与邀请码卡片向创建人和管理员展示待审名单，与实际成员分开。复核事务锁定申请并核实当前家庭和复核人角色。只有待审可转为通过或拒绝，记录复核人和时间。通过时同时写入普通成员和当前家庭。申请人须换取家庭会话后加载成员和设备，原无家庭访问令牌可能已失效。角色变更和移除按 AC-040 在事务内核实操作者和目标，禁止更改创建人。角色变化使个人 HA 权限和户型图授权失效，移除还须清空当前家庭并撤销会话及设备。App 在前台定期探测及恢复时核验家庭身份，角色变化时清除原待审名单与其他账号的设备信息。离线设备需等到重新联网才能获知撤权。

本机 `nas_device_id` 按规范化 NAS 地址、账号、家庭的归属键保存设备 ID。重新加入后，先读取设备清单，已随成员移除而退役的登记使用新 ID，主动撤销的设备仍阻止自动登记。设备标识不进入业务备份。

### 缓存与写入边界

`NasAppAccess` 区分 setup/connected/cached。缓存准入同时比较 secure storage 的 nas_user_id、endpoint绑定、持久化工作区归属及完成标记，不从未验签JWT猜用户。旧安装通过一次成功恢复/登录补存用户ID。登出清理凭据，失败/不同归属不放行业务写入。

库存、采购、提醒确认、家务、附件、JSON恢复及HA命令复用稳定Provider提供的即时可写检查。库存/采购失败在原事务回滚；旧Repository持有者也必须重新检查。缓存读取不初始化家务预设。备份恢复完成后复用自动接入；导入计划/冲突继续按原幂等协议处理。主题等本机显示偏好仍可调整。

### AI、OCR与清理

`GET /ai/models` 只返回 `{models:[{id,default}]}`；要求有效家庭/设备会话。NAS从AI_MODELS或主网关 /models读取允许目录，最多500个去重别名；不提供完整供应商元数据。AI Analyze新增可选model别名，服务端核准后选择已配置endpoint或主网关；缺省仍沿用部署者默认/安全兜底规则。App模型偏好存于 `nas_ai_model:<workspace identity>`。

移动AI执行器只调用NAS，不接受手机服务地址或Key；OCR也仅由NAS执行。删除MLKit和手机图片压缩依赖及平台注入，保留扫码、图片暂存和缓存。一次性清理已停用手机AI设置和安全存储AI Key；核心备份导出与历史导入均过滤这些键，保留聊天/用量/授权写入偏好。移除旧手机配置编辑器及不可达的人工初始化卡片/确认弹窗；独立历史归档的只读分页入口保留。

### 升级、回滚与验证边界

本轮不改Drift schema或PostgreSQL迁移。自动接入保留业务库、原工作区、冲突/拒绝记录、媒体资料和NAS凭据；只有归属不一致且用户明确确认时才执行上述本机重置。旧bootstrap模式解析仅用于升级，正常入口自动迁移到远端模式，不提供单机运行。异常重叠和跨家庭迁移仍保守阻塞；多工作区/自动改绑不在范围内。

新API需要App与NAS后端一起升级；UGREEN模板原固定digest保持不变，必须发布后明确替换。手机AI旧密钥清理不可反向还原，若回退旧App需自行重新填写；服务端AI密钥未从手机上传。运行证据见VALIDATION；本地检查不代表镜像、安装包、真实LiteLLM、NAS/HA或双手机验收。

## 48. 2026-11-13：分页位置与家居入口修复

### HA 授权后的列表位置

权限请求完成后，上方状态/反馈卡片会改变列表高度；原无 key 的同类 Card 在插入反馈时替换实体子树，导致 ExpansionTile 展开状态丢失，缩短后的列表又将原偏移钳制到末尾。为状态、反馈、表单、实体分区及各实体设置稳定 key，实体展开使用独立 PageStorageKey；页面持有并释放 ScrollController。

查看/控制开关按 integration/entity/role/type 持有稳定锚点。保存前记录被操作开关的屏幕纵坐标，保存后下一帧按布局变化补偿偏移，并限制在有效滚动范围。用户滚动代次或 controller/session 已变化时跳过补偿，避免覆盖主动操作或旧会话迟到响应。原服务端权限校验及失败反馈保留。

### 物品卡片与助手

物品沿用按可用宽度和文字缩放选择单双列的规则，与列表条数无关。单列为 72×72 缩略图及侧边信息，双列照片高度由 128 调整为 96；卡片高度随文字增长，不使用固定高度截断。低库存、效期徽章及消耗/更多快捷操作保持可用。

助手已有会话使用 reverse ListView，将倒序数据映射到原消息并以消息 ID 标识；最新消息结尾对应 minScrollExtent，不依赖懒加载列表对 maxScrollExtent 的估算。关闭 keepScrollOffset，重新进入从最新端开始；发送、切换或删除当前会话后的定位同样使用最新端。仅欢迎消息时保持正向列表，从说明顶部显示。会话存档、内容及 AI 操作确认逻辑不变。

### 家居配置入口与验证

SmartHomeScreen 移除两个连接配置按钮，保留所有 HA 状态徽章和刷新、设备、环境行为；未配置文字提示统一设置路径，家庭按钮导航到“我的”。没有新增依赖、接口或数据库迁移，也不改变业务资料。

回归覆盖授权成功/失败/请求中滚动、320/390px 下 1/2/6 个物品尺寸、40 条变长会话及超过一屏的末条回复、迟到存档加载、空会话大字说明、五类 HA 状态及无配置按钮。真实 NAS/HA 和原生设备效果仍需单独验收，运行证据见 VALIDATION。

## 49. 2026-11-13：设置收敛与通知 R8 元数据保留

SettingsScreen 删除直接打开 HA 的重复链接，SettingsCategory.household 统一为“家庭与连接”。原家庭入口、返回栈及 HA 专用配置页保留，自动同步描述不再要求手动初始化。

SmartHomeScreen 将设备标题、HA徽章和权限/错误提示放在同一有稳定身份的布局块；按宽度/文字缩放将标题与徽章分行，提示上方留12dp，设备区保留稳定key。弹窗改为纵向可滚动，空调温度步进器数值可换行，电视按钮使用Wrap。操作校验、NAS回执及只读禁用逻辑不变。填充回归覆盖长设备名、长状态、权限提示及耗材/采购建议，而不只检查空页面。

flutter_local_notifications固定18.0.1，源码通过匿名TypeToken<ArrayList<NotificationDetails>>读取已保存计划；其文档要求应用补Gson ProGuard规则。原平台脚本只创建空proguard-rules.pro。新增android-notification-rules.pro保留Signature、相关类/注解元信息、TypeToken与匿名子类以及通知模型字段；prepare脚本在有界管理块内幂等更新，保留块外内容，Groovy/Kotlin release均继续引用规则。R8/minify保持启用，不升级插件或Gson依赖、不清通知存储。

verify-notification-apk.py使用Python标准库读取正式APK的DEX，检查TypeToken类与子类的dalvik.annotation.Signature（不是仅搜索字符串）、NotificationDetails泛型参数及持久化字段。build-release-packages在签名验证后、复制发布附件前执行；任一检查失败阻止发布。该检查针对本项目固定插件/保留规则，未来插件更换序列化机制时需同步调整。它不证明系统通知投递或开机恢复已经完成验收。

NotificationSettingsScreen将刷新/授权/测试失败保存为简短内联消息，重试重新检查权限并按最新库存/确认重排；允许权限下“重新检查”不再次请求授权。异常只通过DiagnosticLogService记录新事件notificationOperationFailed及原有脱敏类型/栈来源，不记录错误正文。状态卡窄屏/大字把操作移到下一行。测试通知后的检查仍reschedule=false，避免取消刚发出的测试。

本轮没有数据库、API、依赖及后端改动。旧v0.12.98实际DEX中TypeToken（Lqa1;）和其子类（Lu20;）均无泛型Signature；该证据与现场异常一致。新规则、新APK和设备验证分别见VALIDATION，不把旧包失败或本地Widget通过当作新包已验收。AI_CONTEXT长期验证规则无需因此改写。


## 50. 2026-11-13：AI 模型目录诊断与中性皮肤兼容

处理REQUIREMENT第32节。现场LiteLLM停机已由用户恢复，源码补足可观察性与URL兼容，未连接用户NAS。

AIConfig.Models保留AI_MODELS优先和固定AI_MODEL兜底。动态目录使用独立10秒上下文，最多两次GET；base URL、/models及chat/responses完整路径规范化为目录地址，保留反向代理前缀。仅404/405可尝试同前缀的v1/无版本形式；其他状态、网络或格式错误立即分类。任何客户端都不跟随目录重定向；读取上限1MiB，只返回去重模型ID，最多500条。AIFromEnv去除Key两端空白；以/models结尾的配置在实际推理时去除目录后缀，原auto协议及未知推理不重试规则不变。

ModelCatalogError只保存静态code与上游HTTP状态，无原始URL/正文/transport error；兼容ErrUnavailable判定。HTTP层为未配置返回503、超时504、其他目录上游失败502，防止网关401触发NAS令牌刷新。ai_models_lookup在认证/设备校验后记录一次有限诊断，与既有http_request共用request_id及标准错误输出，不新增日志文件或修改容器日志驱动。

NasAiModels显示本地安全设置异常或按稳定错误码/HTTP类别生成的排查提示；未知服务端正文不直接展示。合法UUID请求号可供日志匹配，刷新期间禁用按钮，用户刷新重新获取目录，恢复成功撤销错误。Compose示例不再把AI_MODEL占位值当必填，旧镜像digest保留并明确需要更新镜像获得新接口。

MomoSkin.sky/skyPalette替代旧运行标识，名称晴空流云、云朵emoji与中性青色辅色；樱花吉祥物使用花芽。旧doraemon存储值映射skyPalette，新保存用sky；旧AI action在解析时复制并规范化参数，不修改输入Map。助手提示只生成sky。检查pubspec无自定义角色图片资源，运行皮肤使用通用emoji/Material图标，静物绘制与角色无关联；不删除历史设计稿或第三方许可，不声称法律授权验收。

无新增依赖、schema或迁移。自动化测试与实际APK、Docker、LiteLLM及NAS验证分别记录。

## 51. 2026-11-13：助手 Markdown 消息正文

对应REQUIREMENT第33节。现有助手使用SelectableText直接显示AiInventoryAction.displayText，无法解释Markdown。新增AssistantMessageBody复用同一displayText提取，再由非纵向滚动的MarkdownBody渲染；用户气泡继续原SelectableText，消息ID、原始JSON存档、reverse列表及确认按钮不变。操作建议优先沿用已有安全概要，不能用模型reply冒充执行成功。

新增直接依赖flutter_markdown_plus固定1.0.12，其传递依赖markdown7.3.1；lock仅新增这两个包，已有依赖版本不变。仓库此前无Markdown解析/渲染器，使用库处理嵌套/转义/表格，避免正则替换样式；不引入WebView、HTML脚本或原生插件。包的来源与接口按维护者文档核对： https://pub.dev/packages/flutter_markdown_plus/versions/1.0.12 。第三方LICENSE文件保留，未因主题更名移除依赖声明。

正文保留16字号/1.5行高，标题按全局22/18/16/14层级，表格和代码14，采用当前ColorScheme和MediaQuery.textScaler。softLineBreak保持历史纯文本换行；selectable允许混合TextSpan完整复制。代码块使用库的独立横向控制器；表格用随正文字号增长的固定列宽，使单元格可换行且表格整体横向滚动。列表缩进同样随字号增长，不限系统字号；整个消息无固定高度。

链接复用已有url_launcher，仅接受有host、无userinfo的HTTP/HTTPS地址，用户点击后externalApplication打开；原生拒绝/异常以简短SnackBar反馈。自定义imageBuilder将远程图片显示为“查看图片”入口，渲染期间不发网络图片请求或读取手机文件；非网页图片入口禁用。任务列表为展示，无业务回调；回复中的代码块不参与action解析。

AiAssistantService保留外层JSON及原action约束，明确reply可含Markdown、外层对象不包代码围栏；没有改变NAS执行、授权、上下文范围或未知请求不自动重试规则。无需迁移已有聊天、Drift/PostgreSQL schema或服务端API。实际验证见VALIDATION，模拟原生URL/剪贴板不代表设备系统集成验收。

## 52. 物品按可见数量排布与今日区块清理

对应REQUIREMENT第34节，取代第48节中数量无关的卡片密度设计。InventoryScreen对已经过滤并排序的列表计算min(3,max(1,count))列，沿用惰性SliverList分行和可变高度Row；紧凑版列距6dp、行距8dp，不采用固定aspectRatio。末排用空Expanded保留列宽，搜索/筛选后自动重排。

单列采用44dp横向缩略图。两列28dp、三列22dp的方形缩略图与库存数量同排，名称使用全宽，分类和已填写位置合并为可换行的次级信息。不限制长名称行数、不压缩系统字号；低库存/临期/过期用短文本，可同排也可换行。

按REQUIREMENT第43节，移除所有列数的消耗/更多按钮及对应弹层，点击整张卡片进入 `/inventory/:id`。详情继续复用原数量校验、批次选择及报废二次确认；原采购入口移到详情，继续按低库存缺口（至少1件）调用采购服务，提交期间防重复点击，不新增删除商品操作。

HomeScreen取消追加service_status/reminder_details，渲染只接受既有可排序模块键；删除两个case及专用服务行、NAS状态标签、提醒统计卡片/统计格函数和无引用导入。HA状态标签仍为真实家居预览使用，提醒汇总Provider仍为今日关注/其他页面使用；日历入口继续在提醒页。没有清理设置值、业务数据或删除共享服务。

本批不新增依赖或schema。开始时含前一轮Markdown未提交改动，保留并纳入集成回归；截图为带隔离测试数据的真实Flutter页面渲染，不作为APK或NAS/设备验收。验证结果见VALIDATION。

## 53. 2026-11-14：物品资料修改与执行后状态回复

对应REQUIREMENT第35节。原助手白名单没有商品资料修改动作；聊天在执行成功后直接拼接操作前的description，导致开灯完成消息仍显示确认时的off。已有控制路径会核验目标状态，问题不能通过把回复中的off硬改成on解决。

新增ProductDetailsPatch限定name/category/brand/specification/location/barcode，区分字段省略与显式null，复用ProductCategories分类规范；名称遵守NAS的255个Unicode字符上限。AiInventoryAction新增product_update，非法字段/类型、无效分类和空修改不成为可执行建议。提示词明确使用真实ID、歧义追问、逐字段修改及确认，不再把open_page当作完成资料编辑的替代。

AiInventoryActionService的describe展示现有资料与新值，指纹包含六项完整资料。executeWithResult保留执行前复核和一次确认，再将确认快照传到InventoryService/Repository。Repository在Drift事务内复核即时可写、家庭scope、商品存在性及快照；只写资料和updatedAt，保留批次、流水、库存和其他商品字段。沿用sync_import_format=1、分类ID创建/复用/绑定、nextEntityBaseVersion及既有entity_upsert队列；可空字段显式出站null。事务结束前再次校验可写及scope，任何失败连同分类/出站回滚。NAS已有产品同步支持这些字段，无新API或迁移；不改动既有资料或执行批量重分类。

executeWithResult返回执行后的完成消息，原execute的Future<void>接口继续包装它供已有调用使用。设备回调返回SmartHomeController实际核验后的结果；灯/开关turn_on必须观察到on，其他受支持域保留既有有效活动状态判定。继续核对命令/实体回执、状态身份与新鲜度；无状态回执沿已有路径读取一次状态，不自动重发控制。实际亮度按brightness_pct或HA的0～255 brightness换算，没有属性就不补默认值。

设备确认使用“操作前状态”，设备名称压缩空白及重复的末尾灯字，房间有值才展示，规范后同名才附实体标识。AssistantScreen使用独立完成消息；状态未确认/执行失败保存在发起会话，配合既有actionReceipts保留执行锁，避免只闪过SnackBar或重新提交。确认框标题区分物品修改和设备控制，Markdown/会话存档及前轮物品/今日UI改动保留。

无本批新增依赖、schema、平台或后端改动。测试使用真实应用服务、内存Drift事务及生产HA控制器，仓库假回执仅作为夹具，不代表物理设备已开灯。AI_CONTEXT长期事实更新建议：实际安装及NAS验收后，在第5节“AI可提议”范围补充商品资料修改与设备执行后状态反馈；本轮运行结果见VALIDATION。

## 54. 2026-11-14：家居权限说明关闭

对应REQUIREMENT第36节。SmartHomeState用稳定的说明常量识别可关闭提示，SmartHomeScreen仅在该说明实际显示时提供带“关闭权限提示”语义的关闭图标。真实commandError/linkageError及离线提示不因此隐藏。

SmartHomeController保存当前连接内的关闭标志，关闭后重算提示，设备刷新继续遵守标志；状态过期则展示独立过期提示。状态由既有非autoDispose控制器持有，切页不重置，账号/连接更换重建控制器时重置；不新增设置持久化或改动实体权限/命令校验。必要UI变化限说明右侧关闭按钮，本批不改依赖、schema、后端或AI_CONTEXT长期架构。

## 55. 2026-11-14：Android 17 NAS 局域网权限

对应REQUIREMENT第37节。核对当前源码基线1004e8c及Android官方Local network permission文档（https://developer.android.com/privacy-and-security/local-network-permission，2026-11-03更新）：target37应用需声明并申请ACCESS_LOCAL_NETWORK，属于NEARBY_DEVICES组；公网访问不因此受限。现有平台生成脚本固定target37，但未声明该权限，Dart也没有运行时申请入口。用户手机浏览器健康接口成功支持“App侧问题”的判断，不能代替新APK现场验收或证明浏览器与App解析到相同地址。

prepare-flutter-platforms.sh在正式AndroidManifest幂等补INTERNET/ACCESS_LOCAL_NETWORK，生成的MainActivity保留原安装更新通道，另增local_network通道。status只查询；request在SDK/target37以上未获权时调用系统requestPermissions，合并未决回调并接回系统结果；系统无需权限时返回not_required。Activity关闭/申请异常返回安全错误，不挂住Dart Future，也不展示底层异常正文。

LocalNetworkPermissionService用既有MethodChannel适配notRequired/granted/denied/unavailable，非Android不调用通道，同一实例合并在途请求；无新增插件。NasConnectionService接收可注入的权限服务，只有明确连接测试才请求权限；checkHealth失败仅检查状态，未获权说明授权入口，仍以真实HTTP结果为准。NasSettingsScreen在原测试按钮处理器等待系统结果，以本地busy标志覆盖等待期并防重复；离页后不发起新的连接测试或写入已销毁State。拒绝后公网健康请求可以正常成功，自动重试不弹权限框。

不修改地址、DNS、TLS信任、账号凭据、缓存归属、业务库或NAS Compose。本批没有数据/存档兼容分支、依赖或schema变化。AI_CONTEXT后续更新建议：新包及Android17设备验收后，在平台规则中记录局域网运行时权限入口；本地源码/通道夹具不作为操作系统授权成功证据。


## 56. 页面文案与信息层级精简

对应REQUIREMENT第38节。用户已授权对删除辅助文字后不清晰的布局做必要调整，本批沿用现有主题、Dock、路由和业务服务。

HomeScreen以“今日”和日期起始，排序按钮并入页头，移除与关注列表重复的标语大卡及助手宣传入口；关注条目仅保留物品、位置/数量和真实异常状态。删除该大卡独占且已无调用的MomoStillLife。MomoPageHeader移除无使用者的eyebrow参数，移除仅跳往设置的伪家庭下拉MomoHouseholdBar；物品排序/入库及家居刷新继续留在页头。

AssistantScreen移除欢迎标语、功能解释及输入区上下提示，保留可点击问题、模型选择、会话工具、发送和逐次确认。SettingsScreen移除重复家庭卡，导航行可省略副标题且最小高度56，当前主题值保留；字号页以选项和实际预览表达效果。家居未配置状态用直接按钮进入原HomeAssistantSettingsScreen，保留真实状态及错误提示。提醒页去除空态标语及各分组通用建议，商品详情按原批次分组表达效期排序，无重复说明。

没有新增依赖、schema、API、账号/权限或业务服务变更。已有局域网权限相关未提交代码及文档保持；相关文案测试改为验证当前计数、可点击问题和原跳转。通知错误卡移除后页面会缩短，回归从顶部重新定位测试提醒，避免沿旧偏移仅向下找已位于上方的控件；仍核验重试真实排程、权限和操作可达性。首页同步位置夹具使用更矮视口，保留大于100的滚动量及同步后三轮位置不变断言。验证结果见VALIDATION；AI_CONTEXT长期建议是记录“直接标题、按布局表达关系、无重复常驻说明”的交互规则。


## 57. 2026-11-16：家居页状态与提示整合

对应REQUIREMENT第39节。SmartHomeScreen页头使用可伸缩的标题/操作两列，将原HA状态标签改为右上角TextButton.icon；状态颜色取自ColorScheme，至少44dp点击区。点击复用SmartHomeController.refresh，isLoading显示进度和“刷新中…”，禁用重复点击；下拉刷新仍保留原设备及环境刷新路径。设备区只保留标题。

2026-11-16紧凑调整：按apple-design的层级、克制与可访问性原则，状态胶囊最小视觉高度由44dp降为30dp，内边距改为横向10dp/纵向4dp，刷新图标及进度为14dp，背景透明度降为0.06。沿用12dp文字和系统字号缩放，内容增高时按钮可自然增高；显式使用标准视觉密度及padded触摸区域，外围原生点击区至少48dp，保留按钮按压反馈、真实状态与刷新行为。

权限提示沿用MomoCard，改为14dp圆角、surfaceContainerLow背景、18dp权限图标和14dp正文行高1.5；关闭按钮保留44dp点击区。正文占剩余宽度并随字号增高。命令/联动/离线错误使用errorContainer/onErrorContainer，不开放权限提示之外的关闭入口，不变更授权或控制器逻辑。

HomeEnvironmentCard按用户实际看到的来源类别与age文案、stale状态判断是否重复，不再比较传感器原ID和精确时间。温度缺失但湿度存在时，来源行使用有效湿度；不同来源/显示时效/过期状态仍单独展示。不新增依赖、数据结构或后端改动。现有布局夹具调整为验证状态位于页头右侧，补充不同传感器的相同文案合并及湿度过期区分用例，均待Flutter环境运行。AI_CONTEXT长期架构无需修改。


## 58. 2026-11-16：模型搜索、HA实体分类与连接菜单

对应REQUIREMENT第40节。保留第57节尚未提交的家居页工作。

NasAiModels改为ConsumerStatefulWidget，控制器在销毁时释放，查询trim/toLowerCase后过滤当前模型ID；不可用判断仍对完整目录执行，NAS默认选项保留，查询不调用保存或推理。仅用户选择沿用原家庭作用域设置键；错误分类和刷新入口不变。共享选择弹层预留键盘insets，列表支持拖动收起键盘。AiSettingsScreen将操作许可开关放在目录前。

HA实体卡在发现按钮后按文字缩放留距，授权角色字段isExpanded、isDense=false、itemHeight=null，允许长角色名称换行。当时用grantableCommands划分可控制/只读，两个ChoiceChip过滤本地目录（现已由第72节的统一设备列表替代），保留角色筛选、现有展开key、权限锚点及授权后的滚动保持；只读无授权实体不再显示无效控制开关，已有canControl仍保留撤销入口。分类不修改实体、权限或环境配置；查看授权继续可用，sensor/weather来源链仍在环境服务使用。

SettingsCategory.household显示为“连接与服务”，同组提供NAS、HA、外部条码API；内部枚举、路由与存储键不变。intelligence分类移除条码后改为AI用量，保留用量记录入口。不新增依赖、schema、后端或同步协议。AI_CONTEXT长期交互事实建议补充连接入口归组及模型目录可搜索；源码验证与运行结果见VALIDATION。

## 59. 2026-11-16：实体展开边框与通知权限操作位置

HA实体ExpansionTile显式设置空shape和collapsedShape，去掉展开动画默认增加的上下横线，保留已有外层圆角边框、展开状态key及授权控件。“提醒与通知”的权限卡改为图标、可伸缩的标题/状态列及右对齐操作区；“重新检查”/“请求授权”保持在右侧，大字号文字自然换行并增高，不再通过通用stack规则移到下方。真实权限状态、忙碌禁用、授权/重查及通知重排逻辑不变，无依赖或数据结构改动。

## 60. 2026-11-16：助手自适应表格

对应REQUIREMENT第41节，替代第51节固定148dp列宽的方案。AssistantTableSyntax复用锁定markdown7.3.1的GFM解析，在完成整篇内联解析后由AssistantTableBuilder接管表格。通过公开MarkdownBuilder渲染原单元格节点，保留跨段引用链接、转义管道、格式、图片保护及原生复制菜单；不拆分原消息、重解析代码围栏或改存档。

AssistantTable按自身LayoutBuilder实际宽度、当前字号与每列内容测量分配宽度。短字段少占宽，长字段按需求比例获得余量；优先完整利用可用宽度并自然换行。每列可读基准为三字宽加内边距，短内容可更窄；2至6列有数据表无法满足基准时按原行变为纵向字段，更多列保留独立横向滚动。表格采用8dp单元格内边距、10dp圆角、淡色表头和细横向分隔，无纵向重网格；不限制字号或正文高度。

markdown7.3.1由已有传递依赖提升为直接依赖以使用解析器公开接口，版本、校验和及其余包不变；没有安装新软件、增加包版本、数据迁移或后端改动。AI_CONTEXT长期架构无需调整，视觉与设备结果另见VALIDATION。

## 61. 2026-11-16：助手操作审阅与统一页标题

对应REQUIREMENT第42节。AssistantScreen使用MomoPageHeader“助手”和MomoMobileLayout.pageInsets，移除原图标/小字工具栏；SafeArea左右交由同一页边距规则处理。保留新建、历史和模型选择，放大文字时模型选择并入会话菜单，避免挤压标题。

AssistantActionEntry复用次级MomoCapsuleButton，保留原生按钮的焦点/语义与MomoPressScale按压弹簧；真实回执用正常对比度的状态行和liveRegion展示，替代灰色禁用按钮。AssistantActionReviewDialog采用24dp圆角、主题表面、小型动作图标、可选择的真实说明区域及主次胶囊按钮；宽度上限480dp，窄屏/大字按钮纵排，整个审阅可滚动，不固定内容高度。删除/报废沿类型使用错误动作色。showDialog保留原模态路径，减少动态效果时使用AnimationStyle.noAnimation。

仅替换展示组件：description仍由原service.describe生成，确认后仍传原字符串至executeWithResult作快照复核；打开前锁定、取消解锁、执行中持久回执、权限与原会话检查、入库草稿及执行后真实反馈逻辑保持。无本批新增依赖、schema、后端或AI_CONTEXT长期架构变化。

## 62. 2026-11-23：PostgreSQL 19 容器基线

默认和 `with-postgres` Compose 固定官方 `postgres:19.0-alpine3.24` 多架构 digest，挂载新卷 `postgres19_data:/var/lib/postgresql`，使用镜像自身的版本化 `PGDATA`。后端 CI 改用 `postgres:latest`，跟踪外部部署所用标签；两种外部模板均不启动数据库。显式 managed/external 运维使用固定 PG19 客户端，仍核对实际服务器主版本和库/角色；清理旧版本白名单及预设，不改变现有权限规则、SQL schema 或 migration checksum。旧卷不挂载，不在启动时进行跨版本迁移或清理。

自带数据库的 Compose 和共享运维脚本通过 TCP 检测正式实例就绪。运维启动 PostgreSQL 时复用已有容器和挂载，默认入口核对服务器为 PG19；应用更新完成后单独启动后端服务。

2026-12-07 补充：绿联单 YAML 部署通过显式 `ugreen` 模式复用外部库运维流程。Compose 禁用隐式 `.env`，将基础文件解析为 JSON，脚本用 `jq` 提取 `momo-backend` 的字面数据库连接串，经进程环境传给现有 PG client overlay。脚本分别断言项目、专属库、角色和固定 PG client，并在操作期间校验 YAML 指纹。候选恢复采用独立库、项目和数据挂载，沿用恢复隔离及只读 schema 门禁。`data/secrets.json` 随数据库备份另行保管，具体命令见 [NAS 运维入口](../deploy/nas/OPERATIONS.md)。

## 63. 设置导航压平

对应 REQUIREMENT 第45节。「数据与隐私」直接打开 AiUsageScreen、StorageManagementScreen 和 AboutSettingsScreen。复用各页面原有操作，移除 AI 用量中转分类以及关于页的存储跳转。

「连接与服务」为 Home Assistant 提供同级切换回调，复用根导航的安全区和转场，在需要配置 NAS 时替换当前页。家居等独立入口继续使用原有返回路径。

## 64. 家庭 AI 扩展

- 助手会话菜单提供家庭资料、采购价格和家居事件与保养入口。对话可根据用户问题给出对应的只读入口。各入口复用 NAS 登录、家庭绑定和所选 AI 模型。发送家庭资料、价格或事件摘要数据前各自确认，写入仍由用户核对提交。
- 家庭资料、采购小票及明细并入 NAS 开发库初始化 SQL `0010`，HA 观测规则、事件和保养回执并入 `0011`。开发和验收使用新的专属空库，校验和不同的旧库须另建库。功能数据随 NAS PostgreSQL 备份。资料原图复用 NAS 图片存储；小票价格草稿使用暂存图片，记录价格不增加库存。已确认关联保留原始小票名称和商品规格，供后续匹配。
- 多餐菜单使用结构化餐次，应用按家庭日期和批次效期独立核算。单餐、补货和多餐沿用原采购确认。用于确认的快照包含批次计划，执行前重新核对。
- HA 继续复用既有 WebSocket 订阅，新规则由可查看实体的家庭管理员配置。数据库按实体、事件类型和时间戳去重。日报展示已记录次数和首末时间；保养提醒显示在家居事件与保养页，周期基于已观察到的完成状态和最近起算时间。现有夜间开门通知仍由 HA Companion 规则处理；AI 仅用于经过授权的摘要。

## 65. 开发阶段遗留代码清理

手机端移除本地 OCR 全文索引及搜索入口，媒体记录继续缓存 OCR 文本供展示和同步。用户确认重置本机工作区时，同时清除可能曾存储 OCR 副本的旧索引。应用启动使用唯一的 NAS 对话授权键，备份继续过滤已退役的手机 AI 设置和凭据。

移除 NAS 早期手工建库的台账写入和校验和转换，统一由启动 runner 写入并核对实际 SQL 文件的校验和。使用新的专属开发库验证，继续拒绝有业务表却缺少台账的库及校验和不匹配的库。设备导航回归在模拟 NAS 接入状态下覆盖门禁、五个主页面和今日快捷入口。

## 66. 助手通用图片问答

「拍摄」和「上传」将单张图片附在现有输入框上，发送时逐次确认。附图草稿关联当前家庭与会话，可在附件菜单选择原小票识别和核对入库流程。图片问答仅传当前图片、问题和最多六条近期文字，回复按可选择的纯文本展示。对话存档保存图片标记，文字追问可参考前轮回答。

沿用认证后的 `POST /ai/analyze` 和持久幂等回执，`ai_image_input` 声明后端支持图片请求。图片经现有尺寸/字节限制、并发门禁和 JPEG 归一化后交给配置的 AI。两种上游协议各自封装图文消息，失败沿用现有 NAS 备用服务规则，未知结果等待用户核实。无需变更数据库或新增依赖。

## 67. 助手流式回复

App 根据 `ai_streaming` 能力对文字和图片问答请求 SSE。NAS 从 Chat Completions 或 Responses 转发文字增量，持久化完整幂等回执后再发送最终结果。旧后端、完整 JSON 响应和已完成的幂等重放使用普通响应。OCR、说明书等独立处理流程继续请求完整结果。

文字问答增量仅预览首字段 `reply` 的文本或自然语言，图片问答预览自然语言。预览绑定发送时的会话、家庭和请求，仅存内存。最终回复通过原有的库存核算、消息渲染及确认流程替换预览。流中断且缺少最终结果时，移除预览并显示失败提示。

## 68. 设备耗材联动与家居命令

`HaLinkageSettingsScreen` 对家庭创建者和管理员开放。通过现有 HA API 创建耗材组、配方与规则，编辑和启停通过同一规则资源完成。后端核对程序实体与周期实体属于同一集成，配方属于当前家庭，启用规则在每个周期实体上唯一。用同一实体作程序来源时须填写属性名。

`EventMonitor` 在观察到设备进入运行状态时读取并保存程序，使用事件属性或同集成的程序实体。程序晚于启动变更、读取失败或无配方匹配时采用默认配方。检测到对应完成状态才生成建议。PostgreSQL 用运行记录关联判重，确认时按家庭日历和 FEFO 重新检查可用批次。库存不足保留缺货建议。订阅中断期间的事件不会回放。操作示例见 [HA 联动配置](nas/07-home-assistant-linkage.md)。

设备控制新增 `set_fan_mode`、`volume_up`、`volume_down`、`volume_mute`。由实体能力发现和角色的命令白名单共同决定是否可用。`volume_mute` 接收显式布尔值，同一命令完成静音或取消静音。`0012` 修改命令日志 CHECK 约束。按洗涤程序匹配配方的列直接补入开发库初始化迁移 `0002`。

## 69. 提醒日历、许可入口与金额

`CalendarSyncDialog` 从库存提醒页读取当前库存和家务，由 `CalendarSyncService` 生成全天日期、稳定 UID、家务周期 `RRULE` 和 ICS 提醒。Android 方法通道向系统提交 `ACTION_INSERT`，起止为 UTC 零点且结束日为下一日，系统编辑器负责保存。iOS 与 Android 均可保存或分享 `momobox_reminders.ics`。第三方许可入口使用 Flutter `showLicensePage`。

家务按家庭日期从完成日计算下次提醒。日、周、双周按日历天递增，月度和季度分别一次增加 1、3 个自然月，缺日取月末。导出以当前下次提醒日为起点，日期在 29～31 日时，月度规则通过 `BYMONTHDAY` 列出 28 日至目标日，以 `BYSETPOS=-1` 取当月最后一个有效候选日。系统日历独立保存，后续打卡不回写已导出的事件。

小票和维修费用由 App 按币种位数转换成整数最小货币单位，再由 NAS 校验币种与整数金额。小票校验对选中的行汇总实付金额，确认后同事务写入小票及明细。采购价格和批次入库使用各自的确认、数据和回执。

## 70. 批次补充与同名采购的同步回归

补货回执携带目标批次的服务端 `initial_quantity`、剩余量和版本。`SyncBusinessAdapter` 先校验首要目标批次及初始量，再应用权威投影，乐观补货或采购入库的回执重放只计一次。收到缺失或无效的补货投影时保留原库存和安全游标。采购确认按商品 ID 关联，名称相同时使用规格等资料区分，资料相同再显示物品 ID。不同版本的真机与隔离数据库证据见 [VALIDATION](VALIDATION.md)。

## 71. 后续容器更新的数据迁移基线

2026-12-09 确认采用 [v0.12.122](https://github.com/DavisDing/MomoBox/releases/tag/v0.12.122)（`295b6464f6a0a5f3b2e7f1c13929937fd5013c0d`）作为保留数据的升级起点。固定该版本 `0001`～`0012` 的文件名和原始字节，首个追加迁移为 `0013`。空库初始化和基线库原地升级使用同一套迁移文件及校验规则。

- `start` 先在只读快照中核对 `public.schema_migrations`。已应用记录必须与按版本排序的镜像文件逐一匹配，从首个待执行版本开始加锁，在各版本事务内重验台账及前置版本。没有新增迁移时直接进入 `serve` 只读检查，跳过迁移写事务、迁移锁和建表操作。保留历史 SQL 和台账，支持空库初始化和跨版本升级。
- 常规更新只替换 MomoBox 后端镜像，复用 PostgreSQL 网络、连接串、专属库和角色，并保留原 `./data` 中的密钥。加列、回填和约束调整优先在原表内完成，由现有 runner 在每个版本的事务里执行 SQL 并写入台账。
- 停机前用目标镜像检查连接与来源台账，在隔离候选库演练有数据的升级。正式更新沿用运维脚本的停写、最终备份、迁移和健康检查，配套保存密钥。验收覆盖空库初始化、基线库升级、已存库存和历史、登录及同步游标、重启幂等与迁移失败后的恢复。目标镜像的停机前检查和有数据的升级回归属于后续实现与验收。
- 必须换表时，按明确的列映射复制与校验数据，同时处理外键、索引、触发器、权限和序列。切换后的旧副本等业务验收和恢复演练通过后再单独清理。新版本已接受写入时，回退前须另外处理新增或变更的数据。
- 基线以前台账不匹配的旧库按个案保留备份。需要保留业务数据时，在独立候选库验证一次性迁移后，再决定正式切换。基线选定只记录升级契约。

## 72. 设备权限卡片与会话授权

- HA 设置与家居使用同一设备分组，不再按是否可控制切成两个列表。同一登记设备只有一个 Fusion 组时，未映射的配置与诊断项归到该权限卡。已拆分设备不会猜测归属。设备级授权预览按实体列出命令，经 NAS 在同一事务中复核家庭成员、连接、目录行和支持的命令，再保存选中对象的权限。单项查看、单条命令和整台授权统一使用批量写入接口（单项提交一条记录）。授权全部命令前列出实际支持的命令；单条撤销保留其他已授权且仍受支持的命令。目录自动同步不会自动创建或扩大权限。
- 文字会话中的 `haPermissions` 仅提取本人、前次账号或本轮明示的昵称或邮箱、访问级别、用户明确提供的名称或编号。App 核对当前问题与模型输出，根据当前家庭成员唯一解析账号，通过 `POST /home-assistant/permission-grants` 预览。未授权目录不进入模型上下文或会话存档。用户自己输入的内容仍按会话发送约定处理。
- 预览从已发现目录读取，排除未登记、隐藏、管理专用、场景及脚本。只读功能只授予查看。助手只补齐常规命令，保留已有命令。色温、颜色、灯效、风速、摆风和音量使用设备卡授权。权限列表编号绑定当前页面、会话、身份、连接、目标账号和预览版本。
- 弹窗确认后再次检查操作建议开关、家庭、连接和写权限。先保存待核实回执，再提交同一版本中至多 150 个实体行 ID。NAS 用可重复读事务复核成员关系、注册来源、设备归属、命令能力和原权限，整批仅写入目标账号的个人权限。失联时提示核实，历史回复不能重放。授权后刷新失败与授权失败分别提示。
- 迁移 `0014` 在原表 `ha_entity_permissions` 新增可空的 `user_id`。已有记录保留原 ID 和授权内容，继续作为角色默认值。没有旧表副本，无需删除数据。指定账号的记录整体优先（含拒绝）。实体列表、状态、控制前后两次权限核对、事件和保养报告均使用当前账号。成员退出、重新加入或改变角色后原个人权限失效。手动设置默认选本人，只有明确选择角色默认值才修改共享授权。
