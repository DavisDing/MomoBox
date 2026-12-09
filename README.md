# MomoBox / 嬷嬷的小箱子

MomoBox 是一款搭配自部署 NAS Docker 后端使用的 Flutter 家庭库存管理应用。首次填写 NAS 地址并注册或登录，首位使用者自动创建家庭，后续成员凭邀请码加入。设备登记与同步初始化自动完成。NAS 暂不可达时，已初始化且归属一致的设备可只读查看本机家庭缓存，恢复连接后自动同步。

> 本仓库有已接入但尚未完成全环境验收的功能。源码、静态检查或历史 CI 记录不能替代当前提交的 Flutter 构建、真机、Docker、PostgreSQL、NAS 与多设备验收。各项证据和未执行项见 [验证基线](docs/VALIDATION.md)。

## 能力与边界

- **库存与提醒**支持多批次管理、FEFO 消耗、补充、报废、变动历史、采购清单和核心 JSON 备份恢复。提醒可保存或分享为 ICS，Android 也可打开系统日历逐条保存。
- **扫码与助手**支持家庭条码匹配、可选外部条码查询、NAS OCR、可编辑入库草稿及文字和图片问答。支持流式输出的模型可逐段显示回复。部署者在 NAS 配置 AI 网关和模型目录，用户在 App 选择模型。助手提出的写入操作须逐次确认。NAS 在线时可手动入库。见 [后端处理说明](docs/nas/06-backend-processing.md)。
- **家庭资料与采购价格**可从助手的会话菜单打开。支持保存说明书、保修单、维修记录和家庭规则，核对小票或手工登记实付价格，以及按库存和批次效期核对多日菜单的缺料。
- **Home Assistant** 可配置授权设备控制、场景与脚本、事件和保养提醒、夜间门磁通知，以及按洗衣程序匹配耗材配方。洗衣完成生成待确认的扣减或缺货建议。见 [HA 联动配置](docs/nas/07-home-assistant-linkage.md)。

业务规则、已确认范围和待决事项以 [需求文档](docs/REQUIREMENT.md) 为准；当前技术方案以 [设计文档](docs/DESIGN.md) 为准。运行主题使用中性名称、通用 emoji 和 Material 图标，第三方组件与字体保留各自许可。

## 快速入口

| 你要做什么 | 从这里开始 |
| --- | --- |
| 了解长期架构、代码结构和已核实的项目事实 | [AI_CONTEXT](docs/AI_CONTEXT.md) |
| 查需求、验收条件和待确认事项 | [REQUIREMENT](docs/REQUIREMENT.md) |
| 查技术设计、数据/同步/API 方案 | [DESIGN](docs/DESIGN.md) |
| 查当前验证证据、CI 与真机清单 | [VALIDATION](docs/VALIDATION.md) |
| 配置 Android 正式发布签名 | [Android 签名说明](docs/ANDROID_RELEASE_SIGNING.md) |
| 部署标准 NAS 方案或执行备份/更新 | [NAS 部署说明](deploy/nas/README.md) |

## 开发与验证

仓库不提交 Flutter 自动生成的 Android/iOS 平台壳及 Drift 生成文件。CI 固定 Flutter 3.47.9、Go 1.22.8，先生成平台壳及 Drift 代码，再运行分析和测试，执行 Android 构建与无签名 iOS 构建。平台壳脚本注入 `MoMo_Box` 桌面名称及启动图标。Android 最低 API 36，编译与目标 API 37。iOS deployment target 为 27.0。见 [验证基线](docs/VALIDATION.md) 和 [pipeline.yml](.github/workflows/pipeline.yml)。

具备 Flutter、Dart 与 Go 工具链的开发环境，可按 CI 的同一顺序执行：

```sh
scripts/ci/prepare-flutter-platforms.sh
flutter pub get
dart run build_runner build --delete-conflicting-outputs
flutter analyze
flutter test
(cd backend && go test -count=1 ./... && go vet ./...)
```

这些命令会生成未提交的平台/Drift 文件；PostgreSQL 回归必须使用一次性测试库，不能指向生产数据库。没有相应工具链时，不应把未运行的检查记作通过。

## CI 与发布

[`pipeline.yml`](.github/workflows/pipeline.yml) 验证 PR、分支推送和手动运行。默认分支的推送或手动运行通过门禁后会构建版本化 Android 安装包，并发布同版本后端镜像及 GitHub Release。[`performance.yml`](.github/workflows/performance.yml) 可由主流程调用或单独手动运行，采集 Android 和 Docker 性能数据。NAS 部署应固定后端镜像版本或 digest。

发布需要 GitHub Actions 具备仓库内容与包写权限，并按 [Android 签名说明](docs/ANDROID_RELEASE_SIGNING.md) 配置正式 Android 签名。CI 配置存在不等于某个提交已经发布成功；请以对应 Actions run 与 Release 为准。

## NAS 部署

先选择一种模板，再阅读其初始化、更新、备份与恢复说明；包含 `start` 入口的新镜像可自动准备专属数据库，但仍需分别验证镜像和 NAS 环境。

| 场景 | 入口 |
| --- | --- |
| 标准双服务部署（后端 + PostgreSQL 19，使用全新数据卷） | [NAS 部署说明](deploy/nas/README.md) |
| 新建独立 PostgreSQL 19，或复用已有 PostgreSQL 19 实例 | [NAS 变体说明](deploy/nas/variants/README.md) |
| 绿联 NAS 复用已有 PostgreSQL 19、无需 `.env` 的单文件模板 | [UGREEN 外部 PostgreSQL 模板](deploy/nas/ugreen-v0.12.67/README.md) |

复用已有 PostgreSQL 时，为 MomoBox 创建专属数据库和非超级用户角色，连接地址使用外部网络上的数据库别名。UGREEN 单文件模板首次启动会生成并持久化 `data/secrets.json`，应与数据库一起备份。发布工作流将 `MomoBox-v<版本>-ugreen-docker-compose.yaml` 固定到同版本后端镜像，并打包支持 `ugreen` 模式的运维工具。使用仓库中的历史模板时，先核对镜像引用。见 [NAS 运维入口](deploy/nas/OPERATIONS.md)。

## 目录概览

```text
lib/          Flutter 客户端、领域规则、Drift 数据和界面
backend/      Go NAS 后端、PostgreSQL migration、Dockerfile 与后端测试
deploy/nas/   Compose 模板、环境变量示例、更新/备份/恢复脚本
docs/         需求、设计、验证记录和 NAS 契约
test/         Flutter 单元、数据与界面测试
scripts/ci/   平台壳生成和 CI 辅助脚本
```

## 贡献约定

修改前先阅读 [AGENTS.md](AGENTS.md) 与 `docs/` 中的相关权威文档。保护已有未提交改动；开发期数据库结构变更使用新的专属空库验证，有用数据清理前先备份；不要把 mock、脚本语法检查或文档审查当作设备、部署或端到端验收。
