# AI CONTEXT

> 2026-12-09 对照源码 `295b646` 更新。当前模式为 NAS 必选、自动接入、离线只读缓存，AI 与 OCR 由 NAS 执行。需求见 [REQUIREMENT](REQUIREMENT.md) 第 29、46～50 节，设计见 [DESIGN](DESIGN.md) 第 47、64～69 节。第 9 节的日期记录保留各自的历史环境。

## 1. 项目概览

- **名称**：MomoBox / 嬷嬷的小箱子
- **类型**：Flutter 手机应用
- **目的**：通过自部署NAS后端管理家庭库存、效期、消耗和采购；Drift保留离线只读缓存。

## 2. 技术栈

- Frontend：Flutter / Dart，CI 固定 Flutter 3.47.9。
- NAS backend：Go 1.22，CI 固定 Go 1.22.8。独立 Go 模块位于 `backend/`，PostgreSQL 部署基线为 19。
- NAS deployment：标准 `deploy/nas/docker-compose.yaml` 运行后端和 PostgreSQL，`.env` 指定固定镜像。本地开发使用 `docker-compose.local-build.yaml`。外部库模板只运行后端。绿联单 YAML 直接配置连接串和外部网络，内部密钥保存在 `data/secrets.json`；运维工具支持显式 `ugreen` 模式。见 [NAS 运维入口](../deploy/nas/OPERATIONS.md)。
- 数据库容器：默认和 `with-postgres` 固定 PostgreSQL 19.0 多架构镜像，使用新卷 `postgres19_data:/var/lib/postgresql`。显式备份、恢复和更新要求固定的 PG19 client，且与实际服务器主版本一致。后端 CI 使用 `postgres:latest` 测试服务，部署环境按模板和现场版本核对。
- 容器默认以 root 执行 `start`，先只读核对迁移台账。台账匹配时直接进入 `serve` 的只读检查。仅初始化专属空库或执行缺失迁移时才开启迁移写事务并申请迁移锁。已有业务对象却缺少有效台账、历史缺口、未知版本、名称或校验和不符时停止启动。`schema-check` 保持只读。发布和 NAS 验收另行核对。
- 2026-11-11 默认端口源码更新：后端监听 `0.0.0.0:18473`，Docker EXPOSE 及四套 Compose 的容器端口统一18473，默认宿主映射 `18473:18473`；健康检查读取同一HTTP_ADDR。旧部署需同步调整原HTTP_ADDR、映射及宿主端口设置，保存的App连接地址不自动修改；发布和现场验收另行记录。
- State：flutter_riverpod
- Routing：go_router
- 数据版本：本地 Drift/SQLite schema 7，NAS migration `0001`～`0019`，wire schema/protocol 1/1。`0013` 为商品图片、OCR 和删除记录建立家庭增量游标。
- Local notifications：flutter_local_notifications + timezone
- Barcode / OCR：mobile_scanner；OCR由NAS Tesseract执行，手机仅暂存/上传/缓存结果（无MLKit依赖）
- AI：NAS Compose配置兼容网关（含LiteLLM）、密钥和允许模型；手机仅选择模型别名，通过认证NAS接口调用
- Platform validation：GitHub Actions；仓库通过脚本生成 Android/iOS 平台壳并注入图标和平台配置。
- Compatibility baseline：最低 Android 16.0（API 36）和 iOS 27.0；平台壳由 CI 脚本生成后注入 Android API 36 minSdk、Android API 37 compile/target SDK 与 iOS 27.0 deployment target。

## 3. 当前结构

智能家居设备聚合与 HomeKit Fusion 见[专项需求](homekit-fusion/REQUIREMENT.md)。安装 Fusion 后，HA 与手机共用 Fusion 的设备组合。手机仍通过 NAS，读取既有 HA 户型并按账号与实体权限展示。未安装 Fusion 的连接沿用 NAS 自有布局。自用桥位于 [custom_components/homekit_fusion](../custom_components/homekit_fusion/)，使用 HA 进程内 API，独立于 NAS 与移动端。[专项 Actions](../.github/workflows/homekit-fusion.yml) 跟随 HA latest，自动检查、测试与打包仅在 GitHub Actions 执行。现场与 iPhone 结果见[专项验证](homekit-fusion/VALIDATION.md)。

```text
lib/
├── app/                       # App、路由、主题
├── application/               # 用例编排与校验
├── core/database/             # Drift 表、数据库和迁移入口
├── data/repositories/         # 库存、采购、设置、备份数据访问
├── domain/                    # 日期、FEFO、提醒规则、领域模型
├── presentation/              # 页面、控制器和组件
└── services/                  # 平台能力适配（本地通知）

test/domain/                  # 可在 Flutter CI 中运行的领域测试
scripts/ci/                   # CI 平台壳生成、补丁回归测试
backend/                      # Go NAS 后端、migration、后端测试和独立 Dockerfile
deploy/nas/                   # GHCR 生产 Compose、本地构建 override、环境变量示例、备份恢复更新脚本
docs/nas/                     # NAS 领域、API、安全和部署契约
```

## 4. 长期架构

```text
Presentation (首页 / 库存 / AI中央助手 / 家居 / 我的)
  ↓
Application / Use Cases (库存管理 / 采买流 / HA设备适配 / 联动规则引擎 / AI意图调度)
  ↓
Domain rules (FEFO / 效期计算 / 耗材配方 / 幂等去重 / 状态指纹)
  ↓
Repositories & External Connectors
  ├─ Drift / SQLite (家庭缓存，断网只读)
  ├─ NAS Sync Client (必选后端、自动初始化与增量同步)
  └─ Home Assistant Connector (NAS 侧托管令牌，局域网控制，可选增强)
```

App必须搭配NAS Docker后端，地址和账号接入后自动配置设备及同步；首位使用者创建家庭，后续凭邀请码申请，创建人或管理员任一人批准后加入。仅创建人任免及移除管理员，二者均可移除普通成员。申请与权限规则见 AC-040，迁移 `0019`。断网允许原归属已初始化的缓存查看，恢复连接自动同步，离线业务写入受阻。HA按需配置，管理Token只在NAS加密保存，控制遵守实体权限与typed command白名单。AI网关和密钥只在NAS Compose配置，App通过模型目录选择别名；NAS不内置模型运行器。

## 5. 已确认业务规则

- 库存单位为整数“件”；
- 数量和低库存阈值必须大于 0；
- 到期日当天仍有效，次日过期；
- 到期日期可以为空；无效期批次不进入效期提醒，但参与库存、搜索、消耗和采购；
- 保质期按月使用日历加月，月末超出日期取目标月最后一天；
- FEFO 只消耗未过期可用批次，无足够库存时拒绝操作；用户也可输入正整数并指定一个未过期、未报废且库存充足的批次消耗；批次补充也支持正整数输入，报废须在界面二次确认；
- 入库时同条码或无条码精确特征只生成相似商品候选；必须由用户确认合并，或选择新建独立商品，不能静默归并；
- 临期提醒默认窗口为 30 天；NAS 策略按商品 → 家庭 → 默认解析，显式 7 天等合法值保留，不能被新默认覆盖。`enabled=false` 只关闭该策略下的提醒候选、摘要和通知，不改变库存数量、到期事实、FEFO 可用性或低库存事实；开封后临期提醒暂不支持，非空 `opened_warning_days` 显式拒绝。
- NAS 同步模式下，已确认服务端库存为权威；只有整个 scope 无 pending/in-flight/blocked/rejected、outbox conflict 及 open/deferred 冲突时，才应用权威快照数量与 serverVersion。在线操作以本地数据库和outbox同事务持久化，离线不接受新的业务写入；旧待办不能由远端快照静默覆盖。
- 本地提醒在 App 启动和库存变化后重算，使用稳定 ID 去重；提醒页支持单条/批量标记已处理，确认记录独立持久化在 `reminder_acknowledgments` 表，并通过 `reminder_key + fingerprint` 过滤，不能把库存或采购动作自动当作已处理；低库存恢复到阈值以上时清除旧确认，再次跌破阈值生成新的提醒周期；
- JSON 导入默认不覆盖已有主键记录；导入前验证备份头、版本、必需数据段、必填字段、字段类型和数量约束，格式错误不应写入部分数据；
- NAS 通过 Home Assistant 订阅接收可信事件，支持按家庭时区查看已记录事件、按次数或日历天提醒保养，以及配置夜间开门通知。AI 事件摘要需要确认发送。
- 扫码、NAS OCR 和 AI 是家庭库存的辅助能力，但均不得成为库存核心流程的硬依赖；相机、图片、网络、外部条码 API 或 AI 不可用时，用户仍可手动完成操作。
- 条码查询结果只可经用户确认填入入库草稿；图片和OCR保存于NAS，手机保留暂存及缓存。发送 AI 前必须显示确认说明，只发送 OCR 文本而不发送原图；AI 草稿不可自动入库。
- AI 助手仅在NAS部署者配置模型服务后可用；首次发送扩展上下文前说明并确认：问题、近期对话、库存/批次、采购、待处理提醒、已保存家务和已授权设备状态可能发送至主服务及失败回退服务，不含原图、密钥或账号凭据。发送授权仅留本机、不进入核心备份；不得用于医疗诊断、用法或剂量建议。
- AI 可提议入库、消耗、补充、报废、采购、提醒确认、家务、已授权设备控制、主题及字号调整；所有写操作逐次确认，执行前重新检查权限、真实对象与确认快照。入库打开可编辑草稿并确认相似商品合并；文件、恢复、清理及凭据操作引导至现有页面完成。保留已有明确关闭偏好，不提供删库、任意 SQL、系统命令或未知工具。已获当前角色控制权限且在命令白名单中的 HA 场景和脚本可逐次确认后执行。
- 字号按辅助说明/正文/条目标题/分区标题/页标题/关键数值/展示文字统一为 12/14/16/18/22/28/36，主题集中设置字重和行高；应用字号比例叠加系统文字缩放。emoji/吉祥物图形不纳入正文层级，页面布局需随文字增长适配。
- 主题使用中性命名与通用emoji/Material图标；晴空流云替代旧角色蓝色主题，旧存储键只作兼容解析，不再展示角色名称或铃铛吉祥物。第三方组件、图标及字体继续遵守各自许可；历史设计稿不作为产品资源打包。

## 6. 当前实现状态

源码已接入商品与批次、FEFO 与指定批次消耗、补充、报废、采购清单、NAS 普通操作历史、前台自动同步、核心 JSON 备份、提醒确认和本地通知。已执行的自动化和分版本设备验证见 [VALIDATION](VALIDATION.md)。

2026-11-27 源码现状：扫码优先匹配家庭商品，未命中才使用本机缓存及已启用的条码库。支持从常见 GS1 元素串和未压缩 Digital Link 提取已编码的批号、生产日期和到期日，确认后填入草稿。小票通过 NAS OCR 和 AI 生成可编辑的多项清单，最终确认后事务入库。助手可按可用库存和待购数量列出做饭缺料、按近 30 天消耗和低库存阈值建议补货、列出临期批次和可用食材的做法，并在逐项核对后加入采购或确认多项消耗。克、毫升等与库存件数无法直接比较时列为待核对。真机扫码、小票和真实模型的识别效果另行验收。

助手通用图片问答使用 NAS 视觉模型。单张图片和近期对话经逐次授权发送，NAS 重编码去除元数据，聊天记录仅保存文字与图片标记。附件菜单提供小票识别流程。相关 API 与限制见 `docs/nas/06-backend-processing.md`。

助手文字和图片问答通过 NAS 转发 Chat Completions 或 Responses 的 SSE 文字增量，能力标志为 `ai_streaming`。持久化回执后才发送最终结果，临时预览不写入 App 历史，结构化结果继续走原有校验与确认流程。反向代理需允许 SSE 实时转发。

- 助手会话菜单提供家庭资料、采购价格、家居事件与保养。支持按家庭日期核算多日菜单缺料，当前库存及待购记录参与核对。采购价格保存独立小票和明细，以整数最小货币单位记录金额。
- HA 权限按账号优先、角色默认生效（NAS 迁移 `0014`）。权限设置页按设备组织功能。家庭创建者和管理员可通过文字助手查询、逐次确认新增单个家庭账号的权限。管理目录仅用于本机展示与 NAS 核对，不进入模型上下文。见 DESIGN 第 72 节。
- 家庭创建者和管理员可配置耗材组、配方及程序联动。HA 订阅观察到完整洗衣周期后生成待确认建议。空调风速和媒体音量命令需要角色单独授权。配置与权限见 [HA 联动说明](nas/07-home-assistant-linkage.md)。
- 「提醒日历」可导出 ICS。Android 可通过系统编辑器逐条添加日程，iOS 使用文件。关于页可打开 Flutter 第三方许可列表。

交互与维护规则：Android 系统返回优先关闭弹窗或返回子页，其他一级页返回今日页。今日页首次返回提示“再按一次退出软件”，2 秒内再次返回才退出。一键清理须确认，仅清理条码缓存、AI 用量日志和无用图片。发布包节点把相同版本与构建号注入原生包和关于页，重跑同一提交复用已有标签。

默认分支通过发布门禁后，工作流构建双架构后端镜像，写入版本、`latest` 和 `sha-<commit>` 标签，并发布同版本 Android 包及 NAS 部署资产。生产部署固定版本或 digest，`.env` 和绿联 YAML 分别按各自入口配置引用。

说明书外部搜索和基于 NAS OCR 片段的问答已接入商品详情页。7/30/90 天统计、采购建议和远端冲突处理已有代码。归属冲突经用户二次确认可重置本机工作区，再加载当前家庭的数据。真实 NAS/HA 和双设备的验证范围见 [VALIDATION](VALIDATION.md)。

## 7. 开发规则

- 先读取 docs 和当前代码，再修改；
- 小范围修改，保护已确认 UI；
- Controller 不堆业务，业务规则放 Application/Domain；
- NAS 已发布的迁移文件按 DESIGN 第 71 节保留原名和原始字节。升级只追加迁移，启动严格核对台账和 SQL 校验和。
- 不把 Mock 当真实能力，不伪造测试结果；
- 本机没有 Flutter 时不得声称已通过 analyze/test/build；应标记 `NOT_EXECUTED`，交给 GitHub Actions 验证。

## 8. 验证基线

GitHub Actions 使用 `.github/workflows/pipeline.yml` 执行验证及发布，`performance.yml` 采集性能报告。验证与发布主流程包括：

1. 生成 Android/iOS 平台壳；
   - 注入 Android API 36（minSdk）、Android API 37（compileSdk/targetSdk）和 iOS 27.0 deployment target；
2. 安装 Android 17 SDK platform，并在 iOS runner 上确认 iOS 27 SDK 可用；运行平台壳补丁回归测试，并注入通知权限、重启恢复 receiver、flutter_local_notifications Java 8 desugaring、通知图标保留和 iOS 通知 delegate；
3. `flutter pub get`；
4. Drift `build_runner`；
5. `flutter analyze`；
6. `flutter test`；
7. Android debug build；
8. 后端执行 Go 测试、PostgreSQL 回归及当前镜像的空库初始化、登录、设备绑定和同步烟测；Flutter、iOS 与后端验证通过后，构建 APK/AAB、NAS 模板及 SHA256，随后发布 GHCR 镜像和 GitHub Release。

`retry-ios-runner.yml` 仅处理本仓库 `main` 当前推送的主流水线失败。准备、Flutter 和后端通过后，若 iOS 任务未执行任何步骤且 GitHub 注释明确指向托管运行器分配失败，可对同一次运行的 iOS 任务申请重试（含首次最多三次，手动重跑也计入次数）。iOS 实际构建成功后才可继续打包和发布。重试规则的回归用例由主流水线准备阶段执行。

本地安装验证以 GitHub Release 的 Android APK 为准，重点检查首次启动、入库、条码识别与失败回退、图片/NAS OCR、AI 发送确认与草稿确认、日期计算、消耗、提醒权限、采购勾选入库和备份恢复。

## 9. 长期事实更新与历史记录

2026-11-13：用户确认取消单机模式，账号/邀请码保留，设备与同步初始化自动化；NAS暂不可达时原归属缓存可读，写操作暂停。NAS新增首家庭幂等初始化、邀请码原子注册（后续由 AC-040 的申请复核流程替代）及模型目录/别名选择；手机AI凭据和本地OCR路径及依赖已移除。数据schema不变、业务资料保留，旧工作区不自动改绑。后续长期事实建议以本节及当前第1～6节为准，历史相反说明均视为已替代；本地验证与现场验收见VALIDATION分别记录。

以下为历史更新记录：

2026-09-20：NAS 后端已进入实现状态；确认 Go/PostgreSQL、`backend/` 独立 Docker 构建上下文、双服务 Compose、外部 Home Assistant typed control，以及“不内置 Ollama、不提供 AI Proxy”的长期边界。Docker/数据库/HA 实机验证尚未执行。后续只有技术栈、长期架构、核心业务决策或验证基线发生变化时才更新本文件。

2026-09-22 更新：GitHub Actions 已合并为单一链路 `prepare → Flutter/iOS/后端验证 → 发布包构建 → publish`；默认分支每次推送都会创建或更新 GitHub Release，PR/其他分支只验证；验证或打包失败会阻止发布。

2026-09-25 更新：AI 会话改为应用级状态并持久化至现有设置表，支持关闭弹窗后记录在途回复及重启恢复。**历史权限说明（superseded，2026-10-21）**：当时 AI 库存建议默认只读，仅可授权消耗/补充/报废；当前范围与逐次确认规则见第5节及 DESIGN 第22节。不支持任意模型工具或自动执行。默认 AI 超时为 60 秒；配置新增独立可用性测试；用量明细支持分页（日志仍最多 500 条）。首页已合并为一个入库入口和右侧三行服务状态。NAS 认证、家庭/设备、同步网络层、Flutter 账号状态、同步业务适配/Provider 组装、HA 客户端 Repository 和 HA 页面真实接入已实现；本地业务写入与 outbox 原子组合、自动同步调度、同步设置/冲突最小 UI 已落地，网络状态监听、恢复 debounce 与自动重试调度已接入；远端冲突解决闭环及真实环境联调仍未完成。在真实请求联调前不得把页面显示为在线或把命令显示为已执行。

2026-09-26 更新：同步相关 Flutter 最小真实入口已落地，但仍处于未验证状态。`localWorkspaceIdProvider` 使用现有本地设置表中的 `sync_local_workspace_id` 持久化稳定的 local workspace ID；首次缺失时生成一次，后续启动复用，并由 `syncEngineProvider` 传入同步引擎，不能在每次同步时临时生成。同步状态、bootstrap 状态、outbox 与 open conflict 记录由现有本地数据库/repository 保存，冲突记录写入包含去重保护。

同步设置入口已从设置页打开 `SyncSettingsScreen`，可展示同步范围、本地 workspace ID、bootstrap/同步状态、最近成功与错误，并提供手动同步。首次连接区会读取服务端返回的 bootstrap 结果和可选模式（加入并合并、创建新的家庭数据、仅保留本地数据等），用户明确选择后才推进对应状态；bootstrap snapshot 会暂存并在后续同步前应用，确认本身不伪装成已完成的数据合并。冲突区同时读取本地 open conflicts 和远端 open conflicts；“保留远端”以及普通实体的“保留本地”先调用远端 resolution API，只有服务端接受后才更新本地记录。库存与 Home Assistant 冲突不伪造普通 `manual_merge`/`keep_local`。远端失败时本地冲突保持不变。此段描述的是 2026-09-26 的基线，当前状态以 2026-09-27 更新为准。

2026-09-27 更新：按确认范围完成前四阶段主要代码接入。远端冲突最小解决 UI 已接入 NAS resolution API；普通实体支持 keep_local，库存与 Home Assistant 冲突不伪造普通 manual_merge/keep_local；bootstrap snapshot 暂存、延迟冲突游标、outbox 依赖变体、7/30/90 天统计图表、采购建议基础和 Home Assistant 耗材联动基础已补齐。社区共享数据仍未实现；本轮测试、构建、验收、Docker、PostgreSQL、NAS/HA 实机及端到端联调均跳过。

自动调度目前覆盖 App 启动、回到前台、同步引擎/provider 可用以及网络恢复时的 best-effort 触发，并合并并发请求；网络恢复使用开源 `connectivity_plus` 监听、去重和 debounce，`onNetworkAvailable()` 保留为手动/兼容触发入口。当前工作区未运行 Flutter 测试、`flutter analyze`、构建或真实 NAS/HA/端到端联调，因此不得把同步、bootstrap、冲突处理或在线状态标记为已验证成功。


2026-10-03 更新（代码已加强，未通过本批次 CI/真机验收）：快照按固定实体依赖顺序预校验，具体业务适配器将业务写入和 pending bootstrap 完成标记在同一 Drift transaction 提交；Repository 必须共用数据库。分类接收侧映射到本地名称，低库存阈值通过家庭作用域的 `reminder_sync_policy:*` 覆盖层被库存及提醒消费；绑定使用 `sync_category_binding:*`。**历史实现说明（superseded，2026-10-07）**：当时无法映射的七天/禁用/开封提醒与分类颜色/排序显式拒绝，已有批次不使用 snapshot 权威覆盖数量；七天/禁用策略和数量收敛现按已批准方案接入，开封提醒仍不支持。消费历史协议和出站分类映射仍未补齐。

JSON 为核心数据备份，导入/导出过滤设备身份、NAS/HA绑定、凭据与同步派生设置，保留 v1–v3 兼容及目标设备已有状态，附可选 coverage；图片/说明书/OCR不包含在其中。首页与家居既有电源入口复用 typed turn_on/turn_off，按当前角色和真实设备 capability/state 校验，回执前不翻转；场景/脚本仍未接入。新增调度、同步、备份和HA测试未在本机执行；详细验证及待办见 `docs/IMPLEMENTATION_BATCH_2026-10-03.md`。


2026-10-06 可靠性续修（代码状态，运行验收未完成）：库存命令逐批使用现有权威数量/版本，整条业务写入与 receipt/安全游标原子提交，保留 blocked/pending 冲突保护；提醒替换先处理 tombstone。启动网络查询不覆盖较新网络事件。核心 JSON 保留可选业务删除标记，避免空库恢复复活软删除记录；加强认证/签名 URL 净化，保持 v1–v3 兼容。HA member 不调用管理测试，以新鲜匹配实体状态确认可用性；既有控制弹窗补失败反馈和设备消失处理，零亮度不越界。无新增依赖或 schema，页面布局/主题未重设计。**历史待确认状态（superseded，2026-10-07）**：当时已有库存快照数量/版本推进和七天/三十天提醒差异待确认；现已批准，不再待确认，但不能称完整同步。本地生成文件需由既有 CI 的 build_runner 更新，Flutter/Go/真实环境仍未验收。详情见 `docs/RELIABILITY_REVIEW_2026-10-06.md`。


2026-10-07 长期事实更新（代码已落盘并完成源码复核，测试/验收未执行；决策详情见 `docs/IMPLEMENTATION_DECISIONS_2026-10-07.md`）：

- 提醒策略复用 `app_settings` 的 `reminder_sync_policy:<scope>:<entity>`，商品策略优先于家庭策略；可空低库存阈值逐级回退到家庭阈值/本地商品值。策略删除恢复继承，家庭之间隔离。规则、候选和通知共用有效策略，通知正文使用实际窗口；不新增本地 Drift schema、依赖或设置编辑 UI。
- 库存 snapshot 的 quantity/version 必须同事务收敛；相同 serverVersion 的权威快照可修正数量，旧版本不得回退。scope 静默条件在预检、事务内和完成前复检；业务数据、完成标记与安全游标原子提交。推送前持久化 `refresh_required`，推送后重新 fetch 并确认新快照 checkpoint，不能回用推送前快照。网络/回执未知结果复用原 operationID/changeId/idempotency key 重试。
- bootstrap 确认回执除 accepted/nextAction/checkpoint 匹配外，远端同步模式还要求 `serverCursor >= snapshotCursor`；invalid/rejected receipt 不抬高 `pushAckCursor`。写入 `refresh_required` 前及 fetch 返回后的事务均比较原 pending/checkpoint 与 mode，用户重选后不覆盖；手动 bootstrap 在刷新必需但响应缺少 snapshot 时显式失败，保留 pending/刷新标记，不能借缺失 snapshot 清除刷新要求。相关回归用例源码已补充，测试未执行。
- checkpoint 最终设计口径：相同 cursor 复用有效 token；cursor 改变生成新 token、清除旧确认并重新确认。最新后端源码已见该分支；不等于真实数据库验证通过。bootstrap 业务行和 cursor 使用同一 repeatable-read 快照，设备/checkpoint 锁用于协调 refresh 与确认。
- 批次状态与网络竞态保护：`discarded` 映射 `isDiscarded=true`，`active/used_up/expired` 不映射为报废；`used_up/discarded` 必须零 quantity；`expired` 的过期性按真实 expiryDate 判定，不伪造日期；未知状态或冲突字段 fail closed。refresh 网络返回后必须核对原 pending/checkpoint 与当前用户选择，不能覆盖新选择的 `keep_local_only`。代码已落盘并完成源码复核，回归测试/验收未执行，不作为已通过事实。
- NAS migration `0005_reminder_defaults_and_cursor_order.sql` 只将新提醒默认改为 30，不更新旧记录（包括已有 7）。`change_log` 使用全局 `BEFORE INSERT FOR EACH STATEMENT` 事务 advisory lock，在 identity cursor 分配前串行化并持锁至提交/回滚，sequence 为 `CACHE 1`。跨家庭写入也会竞争，吞吐/等待和部署窗口必须实测；部署、备份与补偿回滚约束见决策记录，不删除或修改已应用 migration 的 checksum。
- CI 后端 job 已配置官方 `postgres:latest` service（2026-11-23 为 PostgreSQL 19.0）和 `MOMO_TEST_DATABASE_URL`，执行 `go test -count=1 ./...`、`go vet ./...`。真实 PG 回归为显式 URL opt-in，未设置会 skip；SQL 文本契约与模拟事务测试不能替代真实并发验证。本次 PG19 CI/真实 PG 测试尚未运行。
- 本轮提醒/库存补修的 UI 范围仅首页及提醒详情两处标题改为“临期提醒”和通知正文；其余既有未提交 HA/UI 改动不归入这两项决策的 UI 变更。消费历史恢复、出站分类 UUID 创建/映射、旧分类升级兼容、HA scene/script 与联动事件闭环仍未完成。
- 2026-10-07 本机缺 Flutter、Dart、Go、gofmt、Docker、psql；本轮代码未验收，不声称测试通过或生产可用。2026-10-07 已执行的脚本/YAML/空白与 326 条非 package Dart 目标存在性检查已记入 `docs/VALIDATION.md`，这些不是代码验收；326 与历史 508 的扫描口径分开，历史成功不覆盖当前工作区。后续代码/CI/实机结果须依据实际执行补充。


2026-10-07 review P1 续修（代码已落盘，Flutter/Go/PG 未验收）：
- NAS restock 维护累计 initial_quantity；新增 0006 非删除批次下界修复迁移（原 initial/当前 quantity/同家庭已记录正 restock 总量取最大），版本与完整 change_log 同事务写入，不放宽客户端 initial 校验、不猜缺失历史、不改旧迁移。部署前须备份、维护窗口与真实 PG 验证；越界 fail closed，补偿不能降低已修复值。
- NAS accepted 冲突回执通过 `settleOutboxConflict` 原子保存结算证据及 scope 刷新 revision；原 outbox/key/失败审计保留，不能 requeue 原幂等键，也不伪装原命令成功。仅有效已结算条目退出 scope/dependency blocker，未解决失败条目继续保护。
- 已完成 bootstrap 无 pending 的冲突也强制 fresh fetch + checkpoint confirm，精确 revision 与业务/cursor 同事务清理，offline/restart/竞态保留刷新。keep_local_only 不自动启用，缺已确认 mode 的旧状态需明确选择。scope 静默权威 snapshot 可修复商品/采购同版本乐观值和批次 tombstone，普通增量/旧版本保护不变。
- 无新增依赖、本地 Drift schema 或界面重设计；新增 PG/Flutter 回归仅源码，未执行，详见决策记录第 8 节和 VALIDATION。
- 已解决远端冲突的本地失败恢复使用现有 GET conflict 验证原动作，不再次 mutation；兼容 legacy 本地已关闭/outbox 未结算。原页补恢复入口与反馈，不重设计布局。open/resolved 各最近 200 条限制保留，早于此的 resolved 回执重启后未必自动匹配，仍保守阻塞，不宣称完整历史恢复。

2026-10-07 App/NAS 安全边界补充（代码已落盘，运行未验收）：NAS 凭据自动恢复只接受安全存储内与规范化 API endpoint 相匹配的 server binding；旧版无 binding 需显式重新登录，不据配置推测来源、不清业务库。Auth/controller/transport 采用会话代次阻止登出、切换 endpoint 或销毁后的迟到响应接受；endpoint 绑定不是服务端实例 UUID，业务工作区隔离及灾备历史代次仍未实现。媒体写/清理通过同 isolate 的共享队列协调；Compose 后端退出宽限为15秒，源码等待最多10秒的 HTTP graceful shutdown，并在 production 拒绝已知密钥占位值。具体范围与未验收边界见 `docs/APP_NAS_HARDENING_2026-10-07.md`，不可当作 Flutter/Go/容器或实机通过记录。


2026-10-07 同步调度/兼容边界补充（源码落盘，运行未验收）：App 与同步设置页共用被动构造的 `syncSchedulerProvider`，App mount/start、unmount/stop；scoped 已提交 pending 请求内容 debounce、前台约一分钟 best-effort 同步、明确 `hasMorePending` 的八轮有界续跑，不以 conflict/deferred 触发忙循环。engine 的同数据库实例/scope run/bootstrap 同 isolate 串行化，确认保留中断快照的能力。NAS capabilities 与 bootstrap 按 wire schema/protocol 1/1 检查；PostgreSQL migration 0006 不等于 wire schema 6。旧会话迟到结果及 keep_local_only 后迟到 pull 均受保护；没有跨进程锁或后台常驻保证。无业务 schema/migration、依赖或页面布局变更。灾备方案位于 `docs/NAS_RECOVERY_PLAN_2026-10-07.md`，全部关键方案仍 NEEDS_CONFIRMATION，功能未实现/演练未执行。批次边界与检查见 `docs/APP_NAS_HARDENING_2026-10-07.md` 和 `docs/VALIDATION.md`。


2026-10-07 分页/健康边界补充（源码实现，未运行验收）：同步报告增加远端页剩余标志 `hasMoreRemote`，100 页单轮上限后复用有界前台续跑，冲突不自动续跑，尾页前不记整轮成功；异常页在本页业务写入前检查 cursor/排序/重复 ID，既有安全 cursor 和 receipt 保留。GET health DB PingContext 增加继承请求 context 的独立 2 秒预算，JSON/200/503 契约保持；仍只代表 DB connectivity，不验证 migration/schema。直接 `serve` 启动没有迁移 readiness 门禁，现有 update 的 migration 成功检查不能覆盖该路径。详情与未验收状态见 hardening/validation 及 `docs/NAS_OPERATIONS_REVIEW_2026-10-07.md`，不改变此前灾备待确认边界。
