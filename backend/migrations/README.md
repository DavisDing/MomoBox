# MomoBox NAS PostgreSQL migrations

本目录只包含 NAS 后端 PostgreSQL 的 SQL 迁移契约；不包含 Go 代码，也不负责 Flutter/SQLite 迁移。

## 文件与执行语义

- `0001_initial_schema.sql` 创建第一版业务表、约束、索引和更新时间触发器。
- 当前迁移范围为 `0001`～`0019`。`0013_product_media_sync.sql` 为已有商品图片（含删除记录）回填变更游标。原媒体表继续存放原图和 OCR。回填期间迁移持有媒体表写锁，按 NAS 运维流程停写升级。
- `0014_ha_account_permissions.sql` 在原表 `ha_entity_permissions` 增加可空的 `user_id`，已有授权行原样保留并继续作为角色默认值。升级不复制表，也不删除数据。新增个人权限、有效权限视图和成员身份变更时的失效触发器。升级前停掉同库旧后端，备份数据库和数据目录。升级后不要混跑旧后端，旧查询不区分个人授权。需回滚时配套恢复升级前备份和镜像。
- `0017_ha_floor_access.sql` 记录每个 HA 集成的户型观看授权。HA 地址、凭据或家庭成员身份改变时，清除相应旧授权。图源和点位保存在 HA。
- `0018_ha_device_detail_command_audit.sql` 追加灯光色温、颜色、灯效和空调摆风的审计命令。保留原有记录与授权，新增命令需按实体授权。
- `0019_family_join_requests.sql` 增加家庭加入申请和审核记录，不修改已有成员身份。升级前备份数据库和数据目录，停用旧后端并配套更新 App。旧后端按邀请码直接加入，不可混跑。需回滚时恢复升级前备份和配套版本。
- 生产环境应通过 Go migration runner 执行迁移。runner 在 PostgreSQL 事务中获取 advisory transaction lock，维护 `schema_migrations`，按数字版本顺序只执行未应用文件，并校验 `version/name/checksum`。并发启动的后端不会同时执行迁移；失败会回滚并以非零退出码结束。
- runner 负责事务边界，因此会去除迁移文件最外层的 `BEGIN;`/`COMMIT;`，避免嵌套事务。
- 以 2026-12-07 发布的 [v0.12.122](https://github.com/DavisDing/MomoBox/releases/tag/v0.12.122)（`295b6464f6a0a5f3b2e7f1c13929937fd5013c0d`）作为保留数据的升级基线。冻结该版本 `0001`～`0012` 的文件名及全部字节，洗衣程序字段保留在该版本的 `0002`。首轮升级只追加 `0013`，后续已发布迁移同样冻结。
- runner 继续对相同版本的名称和 checksum 执行严格校验，checksum 使用 SQL 文件原始字节的 `sha256:<hex>`。基线以前台账不匹配的开发库可另建专属空库。如果旧库有需保留的数据，先备份，再单独设计针对来源版本的候选库迁移。参见 [后续容器更新设计](../../docs/DESIGN.md#71-后续容器更新的数据迁移基线)。
- 新部署使用专属空库。台账与已发布迁移文件匹配的现有部署直接在原库升级。

默认容器入口自动处理升级。仅在手工维护时单独运行以下命令。

```bash
momo-backend migrate
```

容器默认执行 `momo-backend start`。监听 HTTP 前，runner 先在只读快照中核对 `public.schema_migrations` 的版本、文件名和校验和。

- 重启或升级到没有新增迁移的镜像时，台账与镜像完全一致就直接进入 `serve` 的只读检查。此时不申请迁移锁、不开迁移写事务，也不执行建表语句。保留历史 SQL 和台账，供新库初始化、跨版本升级和迁移记录核对使用。
- 专属空库自动初始化。已有库只处理待执行版本，每个版本在事务内获取迁移锁并重新核对台账和前置版本。失败只回滚该版本，下次启动继续。
- 有业务对象却缺少有效台账、版本缺口、未知版本、文件名或校验和不符、台账读取失败都会停止启动。数据库准备总时限为 5 分钟。已有数据升级前仍需备份并停止同库的其他后端。启动不会创建数据库或角色，也不会重新生成已有密钥。

`migrate` 仍为显式维护入口，`serve` 和 `schema-check` 继续只读校验迁移记录。`schema-check` 成功仅证明迁移身份匹配，不能替代完整物理结构或恢复历史验证。

验证版本记录：

```bash
psql "$DATABASE_URL" --set ON_ERROR_STOP=1 \
  --command "SELECT version, name, checksum, applied_at FROM schema_migrations ORDER BY version;"
```

## Schema 契约

### UUID、时间和版本

- 跨设备 ID 全部使用 PostgreSQL `uuid`；未由客户端显式提供时使用 `gen_random_uuid()`。
- 服务端时间全部使用 `timestamptz`，迁移事务设置 UTC；应用层输入/输出必须使用 UTC RFC3339。
- 可同步实体含 `created_at`、`updated_at`、可空 `deleted_at`、`version` 和（有设备语义时）`updated_by_device`。`version` 从 1 开始，由服务端每次成功实体变更递增。
- `change_log.cursor` 使用 `BIGINT GENERATED ALWAYS AS IDENTITY`，是家庭范围同步游标的持久化基础；pull 不得用时间戳代替 cursor。

### 软删除与追加记录

- `users`、家庭成员/邀请/设备、商品/批次/采购/分类/提醒，以及 HA 配置/发现/权限使用 `deleted_at` 软删除字段。
- `consumption_records`、`change_log`、`conflict_records`、`sync_idempotency`、`ha_command_logs` 是追加式/幂等/审计数据，不提供普通删除路径。
- 业务层不得用普通 entity upsert 直接覆盖 `product_batches.quantity`；库存只能在事务中锁定批次、校验规则、追加 `consumption_records` 并更新数量投影，同时写入 `change_log`。
- 商品 `barcode` 与 `identity_key` 没有唯一约束；相似记录只能作为候选，不能由数据库或同步逻辑静默合并。

### 家庭隔离与安全

- 所有家庭级表都有 `family_id`，并对父子资源使用 `(resource_id, family_id)` 复合外键，避免把一个家庭的资源挂到另一个家庭。
- 后端每条查询和写入仍必须显式带 `family_id`，并同时检查 `user_id + family_id + role + resource permission`；数据库外键不是认证授权的替代品。
- `refresh_tokens` 只保存 token hash；`family_invites` 只保存邀请码 hash；`ha_integrations.access_token_ciphertext` 只保存应用层加密后的密文。SQL 不保存原始 secret，也不把 secret 写入 payload 或日志。
- HA 控制命令在表约束中限定为安全白名单；参数范围、实体能力和角色白名单由后端在事务/调用 HA 前校验，`ha_command_logs` 只允许安全参数摘要。

## 验收检查

初始化和重复启动验证：

```bash
# 生产 runner 验证（需要已构建的后端和可连接的 PostgreSQL）
momo-backend migrate
momo-backend migrate

# 检查所有要求的表、核心列、约束、索引和版本记录
psql "$DATABASE_URL" --set ON_ERROR_STOP=1 --command "SELECT tablename FROM pg_tables WHERE schemaname='public' ORDER BY tablename;"
psql "$DATABASE_URL" --set ON_ERROR_STOP=1 --command "SELECT version, name, checksum FROM schema_migrations ORDER BY version;"
```

如果本机没有 PostgreSQL 客户端/服务，必须把上述命令标记为 `NOT_EXECUTED`，不能把静态检查当成数据库执行验证。
