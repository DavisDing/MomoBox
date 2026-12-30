<p align="center">
  <img src="assets/branding/momobox-logo.png" width="88" alt="MomoBox 纸箱图标">
</p>

# MomoBox · 嬷嬷的小箱子

家里还剩多少牛奶，哪一盒该先喝，下次采购要补什么？MomoBox 把一家人的库存、批次效期和采买清单放在一起。手机上记录和查看，数据保存在自家 NAS。

[下载 Android 与 NAS 部署包](https://github.com/DavisDing/MomoBox/releases) · [首次使用](#首次使用) · [部署 NAS](#部署-nas) · [备份与更新](#备份与更新) · [开发与验证](#开发与验证)

**需要自部署 NAS 后端。** 首次接入和业务写入需要联网。完成初始化后，NAS 暂时不可达时可以只读查看本机缓存，恢复连接后自动同步。外部条码查询、AI 和 Home Assistant 均可按需开启。

## 界面预览

<p align="center">
  <a href="docs/screenshots/light-today-fixture.png"><img src="docs/screenshots/light-today-fixture.png" width="31%" alt="今日页的入库入口、近期提醒、采买清单和周期家务"></a>
  <a href="docs/screenshots/light-inventory-fixture.png"><img src="docs/screenshots/light-inventory-fixture.png" width="31%" alt="物品页的分类筛选、库存和批次效期"></a>
  <a href="docs/screenshots/light-home-fixture.png"><img src="docs/screenshots/light-home-fixture.png" width="31%" alt="家居页的环境速览、房间筛选和已授权设备"></a>
</p>

<details>
<summary>查看助手、设置和深色模式</summary>

<p align="center">
  <img src="docs/screenshots/light-assistant-fixture.png" width="23%" alt="浅色助手会话">
  <img src="docs/screenshots/light-settings-fixture.png" width="23%" alt="浅色设置首页">
  <img src="docs/screenshots/dark-assistant-fixture.png" width="23%" alt="深色助手会话">
  <img src="docs/screenshots/dark-settings-fixture.png" width="23%" alt="深色设置首页">
</p>
<p align="center">
  <img src="docs/screenshots/dark-today-fixture.png" width="31%" alt="深色今日页">
  <img src="docs/screenshots/dark-inventory-fixture.png" width="31%" alt="深色物品列表">
  <img src="docs/screenshots/dark-home-fixture.png" width="31%" alt="深色家居设备与环境速览">
</p>
</details>

图片来自 [`007e808` 的 CI 截图](https://github.com/DavisDing/MomoBox/actions/runs/52569875564)，由 [Flutter 页面测试](test/presentation/v2_visual_capture_test.dart) 使用示例库存、环境读数和设备状态渲染。安装版的系统栏、字体及后续界面可能有差异。

## 首次使用

1. **准备服务。** 家庭创建者先[部署 NAS](#部署-nas)。已有家庭的成员向创建人或管理员获取服务地址和邀请码，无需再部署一套。
2. **安装手机端。** 从 [Releases](https://github.com/DavisDing/MomoBox/releases) 选择与后端配套的 `MomoBox-v<版本>.apk`，用同版 `SHA256SUMS.txt` 核对文件。Android 最低 16（API 36），桌面名称为 `MoMo_Box`。iOS 工程目标为 27.0，CI 只做无签名构建，安装需要自行签名。
3. **连接家庭。** 填写服务根地址，如可信局域网内的 `http://192.168.1.20:18473`，点击「测试并保存 NAS 连接」。默认配置下，首位注册者自动创建家庭。注册密码至少 12 个字符，UTF-8 编码最多 72 字节。
4. **邀请家人。** 在「设置 → 连接与服务 → NAS 协同管理」生成邀请码。新成员填写相同地址和邀请码后注册，已有账号可登录后提交申请。家庭创建人或管理员在「家庭与邀请码」核对申请人邮箱并批准后，新成员自动登记设备并首次同步。创建人可在成员菜单任免管理员、移除管理员或普通成员，管理员只能移除普通成员。
5. **试一次入库。** 在「今日 → 记录新物品」添加两盒牛奶，填写数量和到期日。再录入不同日期的一盒，确认合并到同一商品。打开「物品 → 牛奶」消耗一件，核对较早到期的可用批次和变动记录。

## 日常使用

| 想做什么 | 操作与结果 |
| --- | --- |
| 找到快过期的物品 | 「今日 → 最近需要关注 → 查看全部」查看临期、过期和低库存提醒。默认提前 30 天提示，到期当天仍有效。标记已处理不会扣库存。 |
| 消耗、补货或报废 | 从物品卡进入详情。默认先用最早到期的可用批次，也可指定批次。报废需要二次确认。无到期日的物品仍可消耗。 |
| 把买回来的东西入库 | 「今日 → 采买清单」勾选后再确认批量入库，每项新增一个无日期批次。要记生产日期或到期日，选单项「编辑入库」。 |
| 安排家务和提醒 | 管理周期家务，在「效期与库存提醒 → 提醒日历」保存或分享 ICS。Android 还可以逐条打开系统日历编辑器保存。月度和季度家务按自然月重复，当月没有对应日期时取月末。打卡后按实际完成日重新计算，已导出的日历不会自动更新。 |
| 看消耗趋势 | 「设置 → 数据与隐私 → 库存统计」查看 7、30 或 90 天的数据。 |
| 查资料、记价格 | 从助手会话菜单打开家庭资料或采购价格，保存说明书、保修和维修记录，核对小票实付或手动记价。记价与入库分别确认。 |

### 识别与 AI 助手

- 扫码先找家庭商品，未命中再查缓存。外部条码查询默认关闭，可在「设置 → 连接与服务」开启，开启后条码会发给所选服务。包装图片和说明书由 NAS 做 OCR。识别失败时，NAS 在线即可手填。
- 部署者在 NAS 配置 `AI_ENDPOINT` 和 `AI_API_KEY`，按需指定默认模型 `AI_MODEL` 或允许列表 `AI_MODELS`，重建后端容器。手机在「设置 → AI 服务」选择模型。详见[网关、OCR 和图片限制](docs/nas/06-backend-processing.md)。
- 可以问「哪些食材这周要用完？」或「按三天菜单列出还缺什么」。首次发送扩展上下文前会征求同意，库存、近期对话和已授权设备状态等可能发往配置的模型服务。OCR 解析只发送文字。图片问答每次另行确认，支持单张 JPEG 或 PNG，最大 8 MiB。
- 助手给出的入库草稿可以修改。扣库存、加入采购、控制设备等写操作都要逐次确认。模型不可用时仍可手动操作。

### 智能家居

家庭创建者或管理员在「设置 → 连接与服务 → Home Assistant 连接配置」测试并保存连接，再按账号或角色授权。发现设备不会自动开放控制。可用动作取决于设备实际能力和命令授权，个人设置优先于角色默认值。

- 家居页按房间查看设备和环境，在设备卡上调灯光、空调等。可配置场景、脚本、事件查询、保养提醒和夜间门磁通知。洗衣完成后可按程序生成耗材建议，确认后才扣库存。见 [HA 联动说明](docs/nas/07-home-assistant-linkage.md)。
- [HomeKit Fusion](docs/homekit-fusion/REQUIREMENT.md) 是可选的家庭自用 HA 集成。它可共享设备分组、读取[已有的 3D 户型](docs/homekit-fusion/FLOORPLAN.md)，并为 Apple 家庭提供独立桥接。户型查看、设备控制和桥接发布分别授权。现场配对与 iPhone 对照见[专项验证](docs/homekit-fusion/VALIDATION.md)。

## 部署 NAS

选择与 App 同一个 Release 的部署附件。后端镜像为 `ghcr.io/davisding/momobox-backend`，按版本标签或 digest 固定。标准模板和绿联模板的密钥配置方式不同。

| 场景 | 使用的文件 | 需要准备 |
| --- | --- | --- |
| [全新部署](deploy/nas/README.md) | [标准 Compose](deploy/nas/docker-compose.yaml) 和 [环境变量模板](deploy/nas/.env.example) | 后端和 PostgreSQL 19，自带新卷。配置数据库密码、连接串及三项内部密钥。 |
| [复用 PostgreSQL 19](deploy/nas/variants/README.md) | [external-postgres](deploy/nas/variants/external-postgres/) 和配套 `.env` | 只启动后端，使用已有实例中的专属库和非超级用户角色。另有独立的 `with-postgres` 模板。 |
| [绿联 UGOS 复用 PostgreSQL 19](deploy/nas/ugreen-v0.12.67/README.md) | `MomoBox-v<版本>-ugreen-docker-compose.yaml` | 直接导入 Docker 项目，无需 `.env`。填写 `DATABASE_URL` 与 `networks.database_network.name`。 |

**标准部署**　将同版 `-docker-compose.yaml` 和 `-nas.env.example` 附件分别保存为 `docker-compose.yaml` 和 `.env`。按[首次部署说明](deploy/nas/README.md#首次部署)替换占位值。数据库密码须与连接串一致，连接串中的特殊字符需 URL 编码。在两份文件所在目录运行以下命令。

```sh
docker compose config --quiet
docker compose up -d
docker compose ps
```

**绿联单文件部署**　在「Docker → 项目 → 创建项目」导入 YAML。数据库地址用同一外部 Docker 网络上的 PostgreSQL 别名，容器内的 `localhost` 指向后端自身。保留可写的 `./data:/data` 和模板中的容器安全设置。若从[仓库模板](deploy/nas/ugreen-v0.12.67/docker-compose.yaml)复制，先将历史镜像摘要换成配套版本。

**启动检查**　等待 `momo-backend` 变为 `healthy`。默认端口映射为 `18473:18473`，访问 `http://<NAS地址>:18473/api/v1/health` 应返回 HTTP 200 且 `database` 为 `ok`。账号和家庭在手机端配置，后端没有 Web 初始化页面。外网访问使用 VPN 或 HTTPS 反向代理，避免将 HTTP 端口直接暴露到公网。

## 备份与更新

| 目的 | 保存内容与恢复边界 |
| --- | --- |
| 补回手机核心记录 | 「设置 → 数据与隐私 → 数据备份与迁移」导出 JSON。含库存、历史、采购、提醒、条码缓存及业务设置，可能含家务和 AI 聊天，请妥善保管。导入跳过重复 ID。文件不含图片、OCR、凭据、绑定、同步进度或 NAS 独立归档。 |
| 保护整套 NAS 数据 | 备份 PostgreSQL 和配套密钥。标准模板保管原 `.env`，绿联自动生成密钥的部署另存 `data/secrets.json` 和 YAML。已有部署须保留原密钥。不要将含密码的文件提交到仓库。 |

升级前按[运维手册](deploy/nas/OPERATIONS.md)选择对应模式，停写并核对最终备份。配套镜像启动时初始化专属空库，已有库只执行缺失迁移。台账不符时停止并核对[迁移基线](backend/migrations/README.md)，不要删卷或重写台账。候选库恢复验证与正式切换分开进行。

## 常见问题

| 现象 | 先检查 |
| --- | --- |
| 浏览器能访问，Android 17 连接失败 | 确认手机使用相同协议、主机和端口，在 App 手动测试连接，检查系统「附近设备」中的局域网权限。 |
| 能看物品，无法保存 | 检查 NAS 和账号状态，在「设置 → 连接与服务 → 同步状态与冲突处理」查看阻塞原因。切换家庭前核对归属，清除本机数据会丢失尚未同步的内容。 |
| 模型列表为空，或图片无法发送 | 检查网关可达性、模型权限和容器环境。反代需支持至少 12 MiB 请求，流式回复需允许 SSE 实时转发。 |
| 看得到设备却不能控制 | 核对当前账号的查看权、具体命令授权、设备能力和状态时效。结果待确认时先刷新状态，避免重复发送。 |

## 开发与验证

客户端为 Flutter、Riverpod、GoRouter 和 Drift/SQLite，后端为 Go 与 PostgreSQL。CI 固定 Flutter 3.47.9、Go 1.22.8，Android 编译与目标 API 为 37。仓库不提交原生平台壳和 Drift 生成文件。准备好对应 SDK 后，在干净的仓库根目录执行以下检查。

```sh
scripts/ci/prepare-flutter-platforms.sh
flutter pub get
dart run build_runner build --delete-conflicting-outputs
flutter analyze
flutter test
(cd backend && go test -count=1 ./... && go vet ./...)
```

真实 PostgreSQL 回归须将 `MOMO_TEST_DATABASE_URL` 指向一次性测试库。未设置时相关测试会跳过。不要使用家庭数据库。[主流水线](.github/workflows/pipeline.yml)另做 Android debug、iOS 无签名构建及后端验证。默认分支发布须通过门禁和[正式签名检查](docs/ANDROID_RELEASE_SIGNING.md)，APK、AAB、NAS 附件、校验和与双架构镜像按版本配套。发布结果请核对[对应运行](https://github.com/DavisDing/MomoBox/actions)和 Release。

| 目录 | 阅读入口 |
| --- | --- |
| [lib](lib/) · [test](test/) · [integration_test](integration_test/) | [需求与验收](docs/REQUIREMENT.md) · [技术设计](docs/DESIGN.md) · [验证记录](docs/VALIDATION.md) |
| [backend](backend/) · [deploy/nas](deploy/nas/) | [API 契约](docs/nas/02-api-contract.yaml) · [安全边界](docs/nas/03-security.md) · [初次导入](docs/nas/05-initial-import-contract.md) |
| [custom_components/homekit_fusion](custom_components/homekit_fusion/) | [设备映射](docs/homekit-fusion/DEVICE_MAPPING.md) · [专项工作流](.github/workflows/homekit-fusion.yml) |
| [scripts/ci](scripts/ci/) · [.github/workflows](.github/workflows/) | [协作约定](AGENTS.md) · [项目上下文](docs/AI_CONTEXT.md) · [性能采集](.github/workflows/performance.yml) |

本项目处于开发阶段。源码、CI 截图、安装包、真机、NAS 和双设备联调各有独立的验证范围，具体结果按提交和环境查阅。
