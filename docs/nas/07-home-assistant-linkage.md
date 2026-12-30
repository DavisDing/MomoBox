# Home Assistant 事件联动与场景调用

先在 MomoBox 的「Home Assistant 连接配置」保存集成，NAS 会自动同步实体目录。需要检查变动时，使用「核对 HA 目录」。NAS 运行期间会用该集成的已保存凭据订阅指定实体的状态变化。HA 的 `subscribe_trigger` 需要 HA 管理员用户的令牌。用于配置联动规则的 MomoBox 家庭管理员是另一套身份。

## 夜间门磁通知

在 HA Companion 登录目标手机，先用 HA 的开发者工具调用对应的 `notify.mobile_app_…` 动作，确认手机能收到通知。然后给 NAS 容器添加以下可选环境变量并重新部署。使用管理账号请求 NAS 的 `GET /api/v1/home-assistant/integrations`，用返回的集成 `id` 替换示例 UUID。门磁实体须已被该集成发现。

```yaml
environment:
  MOMO_HA_NIGHT_DOORS: >-
    [{"integration_id":"11111111-1111-4111-8111-111111111111","entity_id":"binary_sensor.front_door",
    "notify_action":"notify.mobile_app_my_phone","start":"22:00","end":"07:00"}]
```

每个门磁配置一个 Companion 动作。时段使用 MomoBox 家庭时区，包含开始时间，结束时间不包含在内。HA 的门磁 `off → on` 表示开门。退出 MomoBox 后在通知时段内开门，检查 Companion 仅收到一次，再在时段外开门验证不发送。关门、状态恢复和重连快照均不会触发提醒。

NAS 在请求 HA 前写入持久去重记录。若 NAS 在记录后退出，或调用结果未知，同一事件不会重发。可从 NAS 日志检查 HA 调用失败。离线期间的事件没有补发。

## 洗衣完成的耗材建议

家庭创建者或管理员可以从「家居 → Home Assistant 连接配置 → 设备耗材联动」依次新建耗材组、配方和联动规则。先将商品同步到当前家庭，再从已发现的实体中选择能识别完整洗衣周期的实体。组内每项商品都会计入用量。要修改用量，可以新建耗材组和配方，再编辑规则切换配方。以前生成的建议仍引用原配方。也可在规则详情停用规则。

要按洗涤程序选择配方，在 HA 的「开发者工具 → 状态」中记录工作状态实体的运行值和正常完成值，以及程序实体的实际值。米家机型若分别暴露工作状态和模式，就分别选这两个实体。设备将程序放在工作状态实体的属性中时，选择同一实体并填写属性名。程序来源与周期实体须来自同一个 HA 连接。对已获查看授权的程序实体，编辑器可读取当前值和 HA 提供的可选值。

NAS 在观察到开洗时读取程序，仅记录已配置的匹配值。程序实体应在开洗前更新。读取失败、读到开洗后才变更的值或当前程序没有对应配方时，使用规则中的默认配方。只有实际状态从配置的运行值变到配置的完成值，才会生成一条待确认建议。对于现有使用 `on/off` 或 `active/finished` 的 HA 实体，请按实际状态值重新保存规则。订阅中断时遗漏的周期不会回放。

配置接口的可选字段为 `program_entity_id`、`program_attribute` 和 `program_recipes`。例如 `"program_entity_id":"select.washer_mode","program_recipes":{"快速洗":"<快洗配方 UUID>"}`。`recipe_id` 是默认配方。NAS 后端初始化空库时会创建这些字段。

使用 NAS API 配置时，请求需要已登录的 MomoBox NAS Bearer Token，以及 `Content-Type: application/json`。下列示例 JSON 中的 ID 取自当前家庭已保存的商品、集成及前一步响应。

1. POST `/api/v1/home-assistant/consumable-groups`，保存每次用一颗的耗材组。使用响应中 `group.id`。

   ```json
   {"name":"洗衣凝珠","items":[{"product_id":"<商品 UUID>","quantity":1,"unit":"capsule"}]}
   ```

2. POST `/api/v1/home-assistant/consumable-recipes`，保存耗材配方。使用响应中 `recipe.id`。

   ```json
   {"name":"标准洗","groups":[{"group_id":"<耗材组 UUID>","quantity":1,"unit":"cycle"}]}
   ```

3. POST `/api/v1/home-assistant/linkage-rules`。每个被监视的实体启用一条规则。`appliance_domain` 与已发现实体的域一致。

   ```json
   {"name":"洗衣机完成","integration_id":"<集成 UUID>","entity_id":"sensor.washer_cycle",
    "appliance_domain":"sensor","recipe_id":"<配方 UUID>","start_state":"running",
    "complete_state":"completed","enabled":true,"requires_confirmation":true}
   ```

配置约十秒后生效。使用能保持 `running`（或 `on`、`active`）直到真实结束，再变为 `completed`（或 `finished`、`complete`、`off`）的实体。原始实体如果会在洗涤过程中切换多种状态，或暂停、取消也会变为 `off`，可在 HA 中创建模板传感器表达完整周期。NAS 要先观察到启动，再看到对应结束，才生成建议。

关掉 MomoBox，运行一次完整洗衣周期，然后打开「家居」并刷新，在「设备耗材联动与建议」检查只生成一条建议。耗材充足时可确认扣减，缺货时显示补货建议。生成建议本身不扣库存。可用 `PUT /api/v1/home-assistant/linkage-rules/{rule_id}` 更新规则或设为 `enabled: false`。

## 场景与脚本

在 HA 创建场景或无需输入参数的脚本。目录同步后，在 MomoBox 的「实体权限与状态」选择账号或角色默认值，展开所需的 `scene.*` 或 `script.*` 并授权查看及对应命令。对应的授权命令是 `activate_scene` 或 `run_script`。

可从「家居 → 场景与脚本」手动调用，也可在助手聊天里说「激活晚安场景」。确认后，MomoBox 发送该实体的 typed command。成功回执表示 HA 接受调用。下游设备的实际状态可在 HA 中核实。遇到结果未知时，先核实 HA 里的运行或设备状态，再决定是否重新调用。

## 空调风速与媒体音量

在「实体权限与状态」打开相应设备卡并选择授权对象。可以逐条授权或撤销 `set_fan_mode`、`volume_up`、`volume_down` 或 `volume_mute`，也可以一次确认该实体的全部支持命令。目录同步不会自动授予这些命令。空调只显示实际发现的风速档位，媒体设备按能力提供音量增减和静音操作。`volume_mute` 请求显式传入 `is_volume_muted: true` 或 `false`，分别表示静音与取消静音。权限和审计字段见 [安全契约](03-security.md)。

## 家居事件与保养

从助手会话菜单打开「家居事件与保养」，按家庭日期查看已观察到的事件。可访问相关实体的家庭管理员可配置运行计次或按日历天计算的保养规则。记录本次保养前须确认，后续以保养记录重新起算。将当天记录交给 AI 汇总需另行确认发送。
