# MomoBox NAS 安全与权限基线

- 更新时间：2026-12-09（源码 `295b646`）
- 适用范围：NAS 后端、PostgreSQL、家庭 AI 和 Home Assistant 集成

## 1. 安全目标

NAS 服务面向家庭局域网自部署，但不能假设局域网天然可信。后端必须做到：

- 认证后才能访问家庭数据；
- 每条家庭数据在 SQL 查询和业务层双重校验 `family_id`；
- 家庭成员只能执行角色允许的操作；
- 库存操作由服务端事务校验；
- Home Assistant Token 不明文写入数据库或日志；
- AI 网关密钥由 NAS 部署配置注入，只供后端使用；
- HA 控制必须经过实体白名单和命令能力校验；
- 失败不泄漏密码、Token、内部堆栈或其他家庭数据。

## 2. 账号初始化与注册

配置项：

```text
REGISTRATION_MODE=first_setup|invite_only|open
```

默认值：`first_setup`。

### first_setup

- 数据库无用户时，只允许创建第一个 owner；
- 第一个 owner 必须同时创建家庭或在后续接口创建家庭；
- 已有用户后，普通注册关闭，使用家庭邀请码提交申请。

### invite_only

- 不允许自由注册；
- 由已授权 owner/admin 创建邀请；
- 被邀请用户注册时提交申请，由目标家庭创建人或管理员批准后加入。

### open

- 允许公开注册；
- 仍然不能自动加入任何家庭；
- 适合受信任的局域网临时测试，不建议公网使用。

第一版不依赖 SMTP、邮箱验证码或公网找回密码。忘记密码由 owner/admin 通过明确的管理员重置流程处理，并写入审计记录。

## 3. 密码与 Token

### 密码

- 使用 bcrypt，cost 12；
- 不保存明文密码；
- 注册密码至少 12 个字符，UTF-8 编码不超过 bcrypt 的 72 字节上限；登录时超长密码统一返回无效凭据；
- 登录错误返回统一的 `AUTH_INVALID_CREDENTIALS`，不能区分邮箱不存在或密码错误；
- 注册邮箱统一规范化后再做唯一性校验。

### Access Token

- JWT；
- 默认有效期 15 分钟；
- 签名密钥来自 `JWT_SECRET`；
- 不在日志中输出完整 Token；
- 只包含 user、family、role、device 和过期时间等最小声明。

生产请求还会重新读取当前家庭成员角色，并校验声明中的设备仍属于该用户和家庭且未撤销；旧 JWT 不能保留已移除成员、旧角色或已撤销设备的权限。设备撤销同时撤销关联 refresh token，refresh 查询及轮换也复查原设备和当前成员关系。

### Refresh Token

- 使用高熵随机 opaque token；
- 默认有效期 30 天；
- 数据库只保存哈希和必要元数据；
- 支持单设备撤销、单用户撤销和全局撤销；
- 使用后可轮换；
- 刷新请求可携带可选 `device_id`，用于独立设备注册后的会话绑定。服务端从当前用户/家庭的设备列表核验其存在且未撤销后才签发带设备声明的访问令牌，并把绑定写入替代refresh记录；普通刷新延续绑定。未知、其他用户/家庭、已删除或已撤销设备拒绝绑定。客户端在绑定成功前不得将设备标记为同步就绪。
- `REFRESH_TOKEN_PEPPER` 来自部署 Secret；
- 失效 Token 返回统一 `AUTH_REFRESH_REVOKED` 或 `AUTH_TOKEN_EXPIRED`。

## 4. 家庭角色

| 能力 | owner | admin | member |
|---|---:|---:|---:|
| 查看家庭数据 | 是 | 是 | 是 |
| 创建邀请码 | 是 | 是 | 否 |
| 查看与复核加入申请 | 是 | 是 | 否 |
| 任免管理员 | 是 | 否 | 否 |
| 移除管理员 | 是 | 否 | 否 |
| 移除普通成员 | 是 | 是 | 否 |
| 修改家庭名称 | 是 | 否 | 否 |
| 管理同步设备 | 是 | 是 | 仅自己的设备 |
| 配置 HA 地址和 Token | 是 | 是 | 否 |
| 发现 HA 设备 | 是 | 是 | 否 |
| 修改 HA 实体权限 | 是 | 是 | 否 |
| 控制已授权 HA 实体 | 是 | 是 | 是 |
| 读取已授权 HA 状态 | 是 | 是 | 是 |
| 查看控制审计 | 是 | 是 | 默认否 |

不得管理本人或变更创建人身份。待审和拒绝状态不属于任何家庭角色。仅申请人可查询本人申请，管理端只展示当前家庭待审申请。申请获批后刷新会话，撤销成员时使其设备和会话失效。成员角色变化后清除个人 HA 权限与户型图授权。

所有授权判断必须同时检查：

```text
user_id + family_id + role + resource ownership + resource permission
```

## 5. 家庭数据隔离

- 所有家庭级表包含 `family_id`，或必须通过带 `family_id` 的父表关联；
- Repository 方法必须接收 `familyID`，禁止只按资源 ID 查询；
- HA 实体还必须同时使用 `integration_id + entity_id` 定位，防止家庭内多个 HA 实例出现同名实体时串用权限、Token 或控制目标；
- 任何由客户端提交的 `family_id` 只能作为提示，不能作为授权依据；
- 服务端从 access token、当前家庭和数据库成员关系确定实际家庭；
- 跨家庭资源访问统一返回资源不存在或无权限，避免泄漏资源存在性。

## 6. Home Assistant Token

MomoBox 后端需要代表家庭访问 HA，因此 HA Token 必须由后端保管，但不能明文保存。

数据库保存：

```text
base_url
access_token_ciphertext
key_version
```

部署提供：

```text
HA_TOKEN_ENCRYPTION_KEY
```

要求：

- 加密密钥不得提交 Git；
- `key_version` 以 TEXT 原样保存非空、不含空白或控制字符的 opaque 标识（例如 `aes256gcm-...`），不能转为整数或替换为默认版本；迁移保留已有整数版本的文本值；
- Token 只在调用 HA 时短暂解密；
- Token 不写入普通日志、错误详情或审计 payload；
- 返回给 Flutter 的 `HAIntegration` 永远不包含 Token；
- 修改 Token 后旧密文立即失效；
- 没有配置 HA 时后端正常启动；
- HA 不可用不影响登录、库存和同步。

## 7. Home Assistant 控制安全

同一实体先读取当前家庭账号的个人设置，包括明确拒绝。缺少个人设置才继承当前角色默认值。仅家庭创建者或管理员能查看授权目录和修改权限。助手提交需要精确的目标账号和已预览的版本，NAS 在事务内校验双方成员身份、授权范围和命令，拒绝角色批量授权。成员离家、重新加入或改变角色会使旧个人授权失效。

客户端不得提交任意 HA domain/service/service_data。后端只接受白名单命令：

```text
turn_on
turn_off
toggle
set_brightness
set_temperature
set_hvac_mode
set_fan_mode
volume_up
volume_down
volume_mute
play
pause
activate_scene
run_script
```

后端必须根据缓存的实体 domain 和 capabilities 校验命令。参数必须限制范围，例如：

- brightness：0-100；
- temperature：根据实体能力和配置范围校验；
- hvac_mode：只能使用发现到的支持值；
- fan_mode：按原样匹配已发现的空调档位；
- volume_up、volume_down：仅用于支持音量步进或音量设置的媒体播放器，无参数；
- volume_mute：仅用于支持静音的媒体播放器，必须显式传入布尔值 is_volume_muted；
- scene/script：只能使用家庭 owner/admin 显式加入白名单的资源。

NAS 会自动同步 HA 实体目录。需要检查变动时，使用「核对 HA 目录」。在「实体权限与状态」选择账号或角色默认值后，打开设备卡，可以逐条调整命令或一次确认该实体的全部支持命令。目录同步不会自动扩大原有授权。

每次控制写入 `ha_command_logs`：

```text
family_id
integration_id
entity_id
requested_by
command
safe_parameters_summary
result
error_code
created_at
```

不得记录 Token 或完整 Authorization Header。

生产控制流程在外部请求前独立提交 `ha_command_executions` 的 `pending` 记录，按家庭和原 `request_id` 保存命令身份摘要。调用完成后保存 `succeeded`/`rejected`/`unknown`；同步事务不跨越 HA 网络调用。成功结果可在审计或同步提交失败后按原请求恢复，身份摘要不同的请求 ID 复用返回 `HA_REQUEST_ID_REUSE`（409）。`pending`/`unknown` 返回 `HA_COMMAND_RESULT_UNKNOWN`（409），保留原标识，不自动重发外部动作，也不把未知结果标记成功；需核实设备状态后再决定后续操作。该台账不推断历史请求的实际执行结果。

HA 运行事件必须来自后端已认证并绑定家庭/集成的可信适配器，不能用普通家庭成员身份伪造。当前 `/home-assistant/events` 对普通 bearer 请求统一返回 `HA_EVENT_SOURCE_UNTRUSTED`（403）。领域入口检查来源绑定、启用状态、实体/领域归属和事件时间窗（过去 5 分钟至未来 1 分钟）。可信 HA 监听或 webhook 适配器尚未接通，不能把该入口校验视为真实 HA 事件链路已验收。

## 8. 网络与 HTTP

- 后端默认面向局域网监听；
- MomoBox 不内置证书申请或公网暴露；
- 公网访问必须由用户自行配置 HTTPS 反向代理或 VPN；
- 生产部署建议只允许可信反向代理或局域网来源访问；
- CORS 默认关闭或限制为明确的客户端来源；
- 请求体设置上限；
- 所有请求设置超时；
- HA 出站请求设置连接、响应和总超时；
- 不跟随不受信任的重定向到任意地址。

## 9. 限流与防滥用

至少对以下操作限流：

- 登录；
- 注册；
- refresh；
- 邀请码尝试；
- HA 连接测试；
- HA 发现；
- 手动设备授权与助手授权共用账号和设备的每分钟 60 次额度，读取已有权限不占用该额度；
- HA 控制命令；
- sync push。

重复幂等键必须返回原处理结果或明确 `IDEMPOTENCY_REPLAY`，不能重复扣库存或重复调用 HA。

## 10. 日志与错误

日志可以包含：

- request_id；
- 路由；
- 状态码；
- 耗时；
- 脱敏后的 user/device/family ID；
- 错误代码。

日志不得包含：

- 密码；
- access token；
- refresh token；
- HA Token；
- AI API Key；
- 完整邀请原文；
- 图片和 OCR 原文；
- 其他家庭的数据内容。

生产响应不得返回 Go 堆栈、SQL、连接串或 Secret。

## 11. NAS AI 与客户端边界（2026-11-13）

- App必须连接NAS并完成账号/家庭/设备接入；首次账号创建家庭，后续成员凭邀请码申请，创建人或管理员批准后加入。仅有URL不能获得家庭权限。
- AI地址、密钥、默认模型及允许列表仅由NAS部署者在Compose配置；不得下发手机或写入账号/同步响应、日志及核心JSON备份。
- `GET /ai/models`要求当前家庭/设备身份，仅返回去重模型别名和默认标记，不返回完整网关元信息。`POST /ai/analyze`可提交model别名，服务端验证允许目录。
- 助手图片问答逐次确认。NAS 归一化图片并移除 EXIF/GPS，再向配置的网关发送。图片内容不写入问答回执及日志。家庭资料、采购价格和家居事件的模型分析分别征得确认，家居事件读取沿用当前实体查看权限。
- 不接受客户端指定URL、Key、工具、SQL或任意转发目标；保持未知AI结果不自动再推理、付费请求回执及逐次写入确认。
- 手机旧AI配置和Key一次性清理，历史备份过滤；NAS账号凭据继续使用系统安全存储。离线缓存需与安全存储用户、endpoint和原工作区匹配，离线只读。
- NAS Compose不启动Ollama、LiteLLM或HA；外部网关可达性由NAS部署者管理。NAS收到模型请求后才调用上游，不内置推理运行器。
