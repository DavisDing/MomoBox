# 现状审查与桥接方案取舍

2026-12-28 · [专项入口](REQUIREMENT.md) · 仓库 `84edc47ac32957700ba6e6c7833f80a82fc875b0`。所列实现依据源码及官方文档。本节为第一阶段的源码快照。未读取用户 HA 注册表或配对库。

## 1. 碎片化发生在哪一层

**家居页确实逐实体建卡，但只覆盖五个域。** 即使把后端已有的 `device_id` 接到 Flutter，仍会遇到注册表缺失、重发现换 ID 和多实体授权问题。现有 29 项不能直接推算手机卡片数。

| 入口与证据 | 当前实现 | 对方案的影响 |
| --- | --- | --- |
| [hahttp/client.go](../../backend/internal/store/hahttp/client.go) L78–125、[discovery.go](../../backend/internal/store/hahttp/discovery.go) | `Discover` 请求 REST `/api/states`，逐个构造实体。仅在 attributes 带 `device_id` 时按该值收集设备，取首个命中项的名称、区域、厂商、型号。按域、特性位及属性推断能力。 | 状态属性不保证携带注册表关系。缺 ID 仍有实体，不能根据名称补归属。亮度目前见到非空颜色模式列表也会被推断，须排除纯 onoff 等假阳性。 |
| [model.go](../../backend/internal/homeassistant/model.go)、[service.go](../../backend/internal/homeassistant/service.go) L258–352、[初始化 SQL](../../backend/migrations/0001_initial_schema.sql) L591–681 | 已有 HADevice、HAEntity、逐角色授权。设备的 `HADeviceID` 是上游值，实体 `DeviceID` 指 NAS 设备行。发现限 owner/admin，允许无设备的场景和脚本。 | 复用 HA 专表，不混入 NAS 登录设备。不要用发现时临时 UUID 当永久身份。 |
| [device.go](../../backend/internal/store/hapostgres/device.go) L22–130、[entity.go](../../backend/internal/store/hapostgres/entity.go) L30–152 | 每轮发现生成新设备行 ID。设备 upsert 先断开子行再改主键，实体另一个事务按 `entity_id` 复用行并重连，各自软删未见项。 | 中途失败可能留下断开的关联。地址被其他设备复用时存在沿用旧授权的风险。需按注册身份和同一版本目录原子更新。 |
| [dto.go](../../backend/internal/homeassistant/dto.go)、[HTTP 转换](../../backend/internal/httpapi/homeassistant.go) L75、126、[OpenAPI](../nas/02-api-contract.yaml) HAEntity、[Dart 模型](../../lib/domain/models/nas_homeassistant_models.dart) L114–169 | 后端已可返回可选 `device_id`，含义为 NAS 行 UUID。Dart 的 NasHaEntity 未解析该字段，也未携带设备品牌、型号。 | 不能直接把线上的旧字段改成 HA 原始 ID。新增稳定卡片投影并明确字段含义。 |
| [API](../../lib/data/nas/nas_homeassistant_api.dart)、[Repository](../../lib/data/repositories/nas_smart_home_repository.dart)、[Controller](../../lib/presentation/controllers/smart_home_controller.dart) L218–365、482–551 | 挑首个健康集成，否则首项。取可见实体与权限，管理员另取目录。并发逐实体读取状态，按 `integrationId::entityId` 缓存，新鲜窗口 5 分钟。`_mapDevices` 仅映射 light、switch、climate、media_player、washer，每个实体一个 SmartDevice。 | sensor 数据可参与环境计算，但不会单独进入这组主卡。29 项即便全可见也不能称为 29 张卡。并发刷新请求会随实体数增长。 |
| [家居页](../../lib/presentation/screens/smart_home_screen.dart) L431–541、[SmartDevice](../../lib/domain/models/smart_home_models.dart)、[今日](../../lib/presentation/screens/home_screen.dart) L253–269、[Providers](../../lib/presentation/controllers/providers.dart) | 房间筛选后用 MomoAdaptiveTiles 和 MomoCard，卡片有电源开关，弹层按原 ID 找最新对象。今日取前两项，助手上下文和温度操作也使用现有 ID。 | 保留页面结构，分离卡片 ID 和动作目标。无电源传感器、多个独立开关、AI 同名消歧、环境逐字段来源必须一起回归。 |
| [服务](../../backend/internal/homeassistant/service.go) L352–641、[权限存储](../../backend/internal/store/hapostgres/permission.go)、[安全契约](../nas/03-security.md) | 发现目录清除状态，日常列表和状态按角色检查查看权限。命令检查控制权、命令白名单及参数，生产使用 request_id 执行台账与审计。REST 成功可能仅有 accepted。 | `ListPermissions` 按家庭列出权限，未见 member 的逐角色裁剪。一般命令的查看与可见条件不像 routine 那样显式检查，Flutter 检查更严。属静态发现，未做越权实测。新投影不得下发全家授权表，服务端矩阵须补测。 |
| [启动点](../../backend/cmd/momo-backend/main.go) L395、[monitor.go](../../backend/internal/homeassistant/monitor.go)、[events.go](../../backend/internal/store/hahttp/events.go)、[联动说明](../nas/07-home-assistant-linkage.md) | 已有按集成的目标订阅、心跳、断线约 5 秒重试。WebSocket 固定消息 ID 1，`subscribe_trigger` 观察选定状态。有效转移要求值变化，排除未知、不可用和越窗事件。 | 适合运行周期、开门和事件，不能覆盖只改亮度、下线和恢复。安全文档第 7 节末尾关于尚未接通监听的描述早于当前实现。普通 bearer 不能伪造可信事件的边界仍保留。 |

还需防止把显示默认值当成设备数据。[Controller L614–626](../../lib/presentation/controllers/smart_home_controller.dart#L614-L626) 在亮度缺失时填 80，原始 brightness 不超过 100 时按百分比使用，温度字段缺失时取当前温度或 25。[HA 灯实体文档](https://developers.home-assistant.io/docs/core/entity/light/)的亮度是 1–255 标度，例如原始 64 约为 25%，不能显示为 64%。新模型应区分百分比、原始值、当前温度和设定值，缺失时留空，不能用显示默认值生成控制目标。

[主设计第 71 节](../DESIGN.md)已确立保留数据的追加迁移基线。[当前上下文](../AI_CONTEXT.md)和仓库为 NAS 必选、HA 可选，当前迁移到 0013。历史单机和旧版验收记录不作为此次依据。仓库无本次 Fusion 集成或现场 HA 配置。本工作区看不到用户所述 NAS 目录，未探测局域网。现场核对见[验证计划](VALIDATION.md)。

## 2. 上游核查基线

以下为调研日所见 GitHub 正式发布和源码。动态分支用固定提交定位。现场 HA 版本未知。

| 项目 | 版本与许可 | 文档及核查入口 |
| --- | --- | --- |
| Homebridge | [v2.6.0](https://github.com/homebridge/homebridge/releases/tag/v2.6.0) · [Apache-2.0](https://github.com/homebridge/homebridge/blob/v2.6.0/LICENSE) | [README](https://github.com/homebridge/homebridge/blob/v2.6.0/README.md)、[依赖](https://github.com/homebridge/homebridge/blob/v2.6.0/package.json)、[BridgeService](https://github.com/homebridge/homebridge/blob/v2.6.0/src/bridgeService.ts) |
| Homebridge Plugin Template | 默认分支 latest [fcf1649](https://github.com/homebridge/homebridge-plugin-template/tree/fcf16491ca8bf1db4a359493a2f8724cc0e1ad88) · [Apache-2.0](https://github.com/homebridge/homebridge-plugin-template/blob/fcf16491ca8bf1db4a359493a2f8724cc0e1ad88/LICENSE) | [package.json](https://github.com/homebridge/homebridge-plugin-template/blob/fcf16491ca8bf1db4a359493a2f8724cc0e1ad88/package.json) 的 1.0.0 是模板起始值。见 [platform.ts](https://github.com/homebridge/homebridge-plugin-template/blob/fcf16491ca8bf1db4a359493a2f8724cc0e1ad88/src/platform.ts) 和 [platformAccessory.ts](https://github.com/homebridge/homebridge-plugin-template/blob/fcf16491ca8bf1db4a359493a2f8724cc0e1ad88/src/platformAccessory.ts)。 |
| HAP-NodeJS | [v2.4.0](https://github.com/homebridge/hap-nodejs/releases/tag/v2.4.0) · [Apache-2.0](https://github.com/homebridge/hap-nodejs/blob/v2.4.0/LICENSE) | [Accessory](https://github.com/homebridge/hap-nodejs/blob/v2.4.0/src/lib/Accessory.ts)、[IdentifierCache](https://github.com/homebridge/hap-nodejs/blob/v2.4.0/src/lib/model/IdentifierCache.ts)、[Service](https://github.com/homebridge/hap-nodejs/blob/v2.4.0/src/lib/Service.ts)、[Characteristic](https://github.com/homebridge/hap-nodejs/blob/v2.4.0/src/lib/Characteristic.ts) |
| HAP-python | [v6.0.1](https://github.com/ikalchev/HAP-python/releases/tag/v6.0.1) · [Apache-2.0](https://github.com/ikalchev/HAP-python/blob/v6.0.1/LICENSE) | 对照 [6.0.1 驱动](https://github.com/ikalchev/HAP-python/blob/v6.0.1/pyhap/accessory_driver.py)和 [5.2.0 源码](https://github.com/ikalchev/HAP-python/tree/v5.2.0/pyhap)。以下工程判断主要基于后者。 |
| HA HomeKit Bridge | 随 [Core 2026.12.3](https://github.com/home-assistant/core/releases/tag/2026.12.3) · [Apache-2.0](https://github.com/home-assistant/core/blob/2026.12.3/LICENSE.md) | [用户手册](https://www.home-assistant.io/integrations/homekit/)、[稳定版 manifest](https://github.com/home-assistant/core/blob/2026.12.3/homeassistant/components/homekit/manifest.json) 固定 HAP-python 5.2.0，[dev 快照](https://github.com/home-assistant/core/blob/e88c07c3a13edf2422d6d24d5e9d360c5404ad08/homeassistant/components/homekit/manifest.json) 固定 6.0.1。 |

**版本策略**：在 HA 同一 Python 进程中按目标 Core 与内置桥的依赖约束选包。不能为 Fusion 独自覆盖 pyhap。第二阶段使用 [HA 官方稳定通道](https://contributors.home-assistant.io/releases/reference/versions/) 的 `latest`，按当次镜像摘要记录结果。上表版本仅供回溯。dev 的 [linked_sensors.py](https://github.com/home-assistant/core/blob/e88c07c3a13edf2422d6d24d5e9d360c5404ad08/homeassistant/components/homekit/linked_sensors.py) 仍列出特定链接类型。开发分支的代码不能视作已在 NAS 上发布。

**许可处理**：第一阶段仅分析和链接。优先依赖已发布库、自写薄适配层。若将来分发上游代码或衍生文件，随包提供对应许可、保留适用声明和 NOTICE、标注修改文件，并复核传递依赖、资源和商标。HAP-python 的 LICENSE 还列出了上游文件归属。公开分发前明确本项目授权与名称，开源许可不代表 Apple 认证。参见 [Apache 2.0 第 4 条](https://www.apache.org/licenses/LICENSE-2.0)。

## 3. 可直接复用什么

### 3.1 Homebridge 与 HAP-NodeJS

Homebridge 固定使用 @homebridge/hap-nodejs 2.4.0。BridgeService 实现缓存恢复、注册、更新、注销及落盘。模板在 `configureAccessory` 接收缓存，用稳定设备键生成 UUID，匹配已发现设备，展示灯与两个同类型动作传感器如何区分。示例定时器和模拟值不提供真实设备同步。发现短暂不完整时不照搬示例的缺项注销策略。

HAP-NodeJS 按 UUID 区分配件，同类型 Service 需要不同 subtype，Service 容纳多个 Characteristic。IdentifierCache 将配件 UUID 映射到 AID，按配件、服务类型、子类型与特征类型分配 IID。AccessoryInfo 管理配对相关身份；桥有动态增删接口。写请求用 onSet，读取用 onGet，外部更新用 updateValue，可反馈错误。可借鉴身份、缓存与双向路径分离，无需安装 Node 运行时。

### 3.2 HAP-python 的复用边界

- [Accessory 与 Bridge](https://github.com/ikalchev/HAP-python/blob/v5.2.0/pyhap/accessory.py) 支持添加多个服务、指定 unique_id、挂接多个配件及检查重复 AID。自动 AID 按当前空位取值，[默认 IIDManager](https://github.com/ikalchev/HAP-python/blob/v5.2.0/pyhap/iid_manager.py) 按计数分配。仅持久化桥状态无法保证重排后的功能身份。
- [驱动](https://github.com/ikalchev/HAP-python/blob/v5.2.0/pyhap/accessory_driver.py)提供异步启停、HAP 网络、配对、事件通知、配置变更及公告。[Encoder](https://github.com/ikalchev/HAP-python/blob/v5.2.0/pyhap/encoder.py) 保存桥地址标识、配对公钥、私钥、配置版本和结构摘要等，私钥序列化后仍是敏感明文。未配对启动默认调用 setup_message，可把设置码输出到控制台。容器会收集标准输出，必须改走受控显示。卸载要确认驱动不会关闭共享事件循环或共享 Zeroconf。
- [Characteristic](https://github.com/ikalchev/HAP-python/blob/v5.2.0/pyhap/characteristic.py) 的 client_update_value 在 setter 前就更改内部值。同步检查失败需复原，异步 HA 调用失败必须回读、纠偏和通知。set_value 可由源状态驱动更新。available 在配件级影响读取，部分离线不能只设整个配件不可用。
- [服务目录](https://github.com/ikalchev/HAP-python/blob/v5.2.0/pyhap/resources/services.json)与[特征目录](https://github.com/ikalchev/HAP-python/blob/v5.2.0/pyhap/resources/characteristics.json)可校验必需特征。库不负责 HA 归属、授权、模板、跨桥去重、动态移除后的清理与身份保存。最小版优先受控重载本条目，热变更另测。

### 3.3 HA 官方桥已经处理的情况

[启动及配置](https://github.com/home-assistant/core/blob/2026.12.3/homeassistant/components/homekit/__init__.py)的 async_configure_accessories 遍历过滤后的状态，读取注册表、设备信息及特定关联传感器。常规路径按主实体分配 AID，再由 [accessories.py](https://github.com/home-assistant/core/blob/2026.12.3/homeassistant/components/homekit/accessories.py) 选择配件类。有设备触发器等专用路径。默认跳过部分隐藏与分类项，显式包含可改变结果。核查的配置入口没有任意实体列表到任意服务树的通用编辑器。

- [传感器](https://github.com/home-assistant/core/blob/2026.12.3/homeassistant/components/homekit/type_sensors.py)分别实现温度和湿度类。官方 linked 选项针对特定配件，例如加湿器湿度、净化器温度、摄像头运动及电池。[风扇](https://github.com/home-assistant/core/blob/2026.12.3/homeassistant/components/homekit/type_fans.py)可有预设开关，证明内置桥也有多服务实现。不能因此推断任意两个 sensor 会合并。
- [灯](https://github.com/home-assistant/core/blob/2026.12.3/homeassistant/components/homekit/type_lights.py)、[温控器](https://github.com/home-assistant/core/blob/2026.12.3/homeassistant/components/homekit/type_thermostats.py)、[冷暖设备](https://github.com/home-assistant/core/blob/2026.12.3/homeassistant/components/homekit/type_heater_coolers.py)已有适配。首次自动选择 HeaterCooler 需要至少两档有效风速或可开关扫风，控制目标湿度时自动保留 Thermostat。已有类型选择会影响结果。切换类型可能影响自动化，先在隔离样本对照。
- [Outlet](https://github.com/home-assistant/core/blob/2026.12.3/homeassistant/components/homekit/type_switches.py) 的 On 跟随开关，OutletInUse 初始化为 true，不能据此判断真实负载。该路径没有 W、kWh 数字展示映射。摄像头等按官方要求走单实体 accessory 模式，不能根据七个设置实体推断存在视频流。
- [AID 存储](https://github.com/home-assistant/core/blob/2026.12.3/homeassistant/components/homekit/aidmanager.py)对有注册项的实体优先使用系统唯一键，也有 entity_id 回退与旧键处理。[IID 存储](https://github.com/home-assistant/core/blob/2026.12.3/homeassistant/components/homekit/iidmanager.py)配合 HomeIIDManager 区分服务及特征实例。源码比“只用 entity_id”更细，重建实体、换桥和改名仍须实测。官方实现监听源状态、调用 HA 服务、维护可用性、重载并更新结构摘要。可借鉴这些模式，不挂接内部对象或共享其存储。

## 4. 四种方案的投入和收益

| 方案 | 能解决 | 剩余问题 | 预估首次验证 / 长期维护 |
| --- | --- | --- | --- |
| 原生 HA HomeKit Bridge | 过滤非日常项，桥接灯、空调、插座，复用内置配对、状态、部分关联传感器 | 未发现通用多路独立控制组合。UI 与 YAML 不能混管同一桥。 | 0.5–1 人日，低，随 Core 升级回归 |
| HA 模板实体＋原生桥 | 将分散状态、操作归一成一个真实灯、风扇或 climate，补充单位与可用性 | Group 适合同步动作，模板仅改变一个实体表达的功能。无法给目标桥任意指定 AID/IID。源和模板同发会重复。 | 0.5–2 人日/类型，中，需跟踪源字段与反馈环 |
| 自定义 HA 聚合集成 | 自主定义一个 AID、多个服务及各自回写，HA 内独立运行 | 承担身份、发布、并发、故障、升级与配对风险，家庭 App 仍可能拆分 | 最小版 8–15 人日，高，见[分期估算](IMPLEMENTATION_PLAN.md) |
| Homebridge 动态平台插件 | 成熟平台缓存及 HAP-NodeJS，多服务与动态增删 | 新增长驻 Node 服务和 HA 接入、凭据、独立升级，仍无法指定家庭 App 布局 | 定制原型约 5–10 人日，中高，与部署约束冲突 |

估算按一名熟悉相应栈的开发者、已有隔离 HA 和可用手机计算，不含现场排障等待。参考 [HA Template](https://www.home-assistant.io/integrations/template/)、[Group](https://www.home-assistant.io/integrations/group/) 和 [Apple 分组](https://support.apple.com/guide/iphone/control-accessories-iph0a717a8fd/27/ios/27)。先测试原生过滤、必要的模板和家庭 App 可用分组是否已满足目的，尤其注意联动一组和分别控制每一路的差别。

[Apple HMAccessory](https://developer.apple.com/documentation/homekit/hmaccessory) 允许多个 [HMService](https://developer.apple.com/documentation/homekit/hmservice)，每项有若干 [HMCharacteristic](https://developer.apple.com/documentation/homekit/hmcharacteristic)。[Apple 示例](https://developer.apple.com/documentation/homekit/configuring-a-home-automation-device)明确说明用户可能按服务命名并看到多个入口，部分自定义特征也不在家庭 App 中显示。多服务只是候选手段。若对照后卡片、操作步数、独立控制和 Siri 均无改善，建议停止 Fusion，保留原生桥和 MomoBox 设备聚合。
