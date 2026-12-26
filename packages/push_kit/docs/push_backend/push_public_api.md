# Push Service 对外 Push API 文档

说明：

- 除特别说明外，接口返回 `application/json`。
- 当前公开业务 API 的主路径为 `/v1/tenants/:tenant_id/apps/:app_id/*`。
- `/v1/push/*` 仅保留系统探针接口：`GET /v1/push/health` 与 `GET /v1/push/metrics`。

## 条件写入

数据库迁移到 000018 并更新全部 Worker 和 API 后，可以在同一租户和应用路径下调用 `POST /installations/conditional/upsert`、`POST /installations/conditional/status`、`POST /installations/conditional/deactivate`。权限沿用 `push:ingest`。原接口仍供旧版应用使用。

请求在原字段上增加 `expected_binding_version` 和 `operation_id`。0 只允许创建新安装。登录、切号和同账号重登在注册时携带 `binding_mode=login` 和用户 ID。显式转为匿名使用 `binding_mode=anonymous` 并移除用户 ID。普通心跳、令牌刷新不设置此字段。注销使用 `reason=logout`。

- 响应的 `binding_version` 表示此次结果对应的版本。超时、404 或 503 后原样重试，保留操作 ID、时间戳和请求体。不要回退到旧写入接口。重放时还需核对 `current_binding_version`。
- 只有 `result=applied` 且 `registered` 或 `synced` 为真才确认写入。令牌另查 `token_accepted`。退出需确认 `deactivated` 或 `already_deactivated`。令牌失效使用 `token_invalid`。单独的 HTTP 200 或 `processed=true` 不能确认退出。
- 遇到 `version_mismatch`、`stale`、`user_mismatch` 或已过期的重放结果，先核实当前会话。只为仍然有效的意图创建新操作。详见 [Flutter 托管接入](../push_kit/managed_sessions.md)。

## 统一约定

### 1. 统一响应包裹

除 `GET /v1/push/metrics` 外，接口统一返回：

```json
{
  "code": 0,
  "message": "ok",
  "data": {}
}
```

失败时：

```json
{
  "code": 4001001,
  "message": "installation_id is required",
  "data": null
}
```

约定：

- `code = 0` 表示成功
- `message = "ok"` 表示成功
- `data` 为业务响应体
- 失败时 HTTP 状态码与 `code` 都会反映错误类型

### 2. 时间格式

- 所有时间字段使用 `RFC3339`
- 时间示例使用 `UTC`

### 3. 鉴权

tenant/app scoped 业务接口都需要 Bearer Token，但 scope 不同：

- `push:ingest`
  - `POST /v1/tenants/:tenant_id/apps/:app_id/installations/upsert`
  - `POST /v1/tenants/:tenant_id/apps/:app_id/installations/status`
  - `POST /v1/tenants/:tenant_id/apps/:app_id/installations/deactivate`
  - `POST /v1/tenants/:tenant_id/apps/:app_id/events/open`
  - `POST /v1/tenants/:tenant_id/apps/:app_id/events/delivered`
- `push:send`
  - `POST /v1/tenants/:tenant_id/apps/:app_id/messages`
- `push:read`
  - `GET /v1/tenants/:tenant_id/apps/:app_id/messages/:message_id`
  - `GET /v1/tenants/:tenant_id/apps/:app_id/deliveries/:delivery_id`
- `push:provider_receipt`
  - `POST /v1/tenants/:tenant_id/apps/:app_id/provider/receipts`

请求头格式：

```http
Authorization: Bearer <token>
```

说明：

- 向 Push Service 提供方获取适用于目标 `tenant_id`、`app_id` 和接口 scope 的 Bearer Token。
- `GET /v1/push/health` 与 `GET /v1/push/metrics` 不要求上述业务 scope。

### 4. 路径作用域

- 除健康检查与指标接口外，当前公开业务 Base Path 为 `/v1/tenants/:tenant_id/apps/:app_id`
- scoped 路径请求体不得再传 `app_id`
- 如果请求体仍传了非空 `app_id`，服务端会直接返回 `400`
- 成功响应会显式返回 `tenant_id`，并在适用场景返回 `app_id`

## 接口总览

业务 Base Path：`/v1/tenants/:tenant_id/apps/:app_id`

系统接口：

| Method | Path | 鉴权 | 说明 |
| --- | --- | --- | --- |
| GET | `/v1/push/health` | 无 | 服务健康检查 |
| GET | `/v1/push/metrics` | 无 | Prometheus 指标 |

业务接口：

| Method | Path | 鉴权 | 说明 |
| --- | --- | --- | --- |
| POST | `/v1/tenants/:tenant_id/apps/:app_id/installations/upsert` | Bearer (`push:ingest`) | 注册或更新 installation 与 token |
| POST | `/v1/tenants/:tenant_id/apps/:app_id/installations/status` | Bearer (`push:ingest`) | 同步 installation 状态 |
| POST | `/v1/tenants/:tenant_id/apps/:app_id/installations/deactivate` | Bearer (`push:ingest`) | 停用 installation |
| POST | `/v1/tenants/:tenant_id/apps/:app_id/messages` | Bearer (`push:send`) | 创建推送消息 |
| GET | `/v1/tenants/:tenant_id/apps/:app_id/messages/:message_id` | Bearer (`push:read`) | 查询消息状态 |
| GET | `/v1/tenants/:tenant_id/apps/:app_id/deliveries/:delivery_id` | Bearer (`push:read`) | 查询投递状态 |
| POST | `/v1/tenants/:tenant_id/apps/:app_id/events/open` | Bearer (`push:ingest`) | 客户端上报打开事件 |
| POST | `/v1/tenants/:tenant_id/apps/:app_id/events/delivered` | Bearer (`push:ingest`) | 客户端上报送达事件 |
| POST | `/v1/tenants/:tenant_id/apps/:app_id/provider/receipts` | Bearer (`push:provider_receipt`) | Provider 回执入站 |

## 接口详情

### GET /v1/push/health

说明：服务健康检查；服务不可用时返回 `503`。

成功响应：

```json
{
  "code": 0,
  "message": "ok",
  "data": {
    "status": "ok",
    "time": "2026-05-18T00:00:00Z"
  }
}
```

### GET /v1/push/metrics

说明：Prometheus 文本格式指标。

响应：

- `Content-Type: text/plain; version=0.0.4`
- 不走统一 JSON 包裹

### POST /v1/tenants/:tenant_id/apps/:app_id/installations/upsert

说明：注册或更新 installation 与 token。

请求体：

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `installation_id` | string | 是 | installation 标识 |
| `user_id` | string \| null | 否 | 绑定用户 |
| `app_version` | string \| null | 否 | App 版本 |
| `build_number` | string \| null | 否 | 构建号 |
| `platform` | string | 是 | `ios` / `android` |
| `provider` | string \| null | 否 | provider 标识；传 `push_token` 时必填 |
| `active_provider` | string \| null | 否 | 生效中的 provider |
| `push_token` | string \| null | 否 | 推送 token |
| `apns_environment` | string \| null | 否 | 仅随非空 APNs token 提交，取值为 `sandbox` 或 `production`。省略时旧 token 保留已知环境，新 token 使用服务端默认地址。 |
| `token_status` | string \| null | 否 | `active` / `inactive` / `invalid` / `superseded` |
| `token_updated_at` | string(time) \| null | 否 | token 更新时间 |
| `permission_status` | string | 是 | 权限状态 |
| `support_status` | string | 是 | 支持状态 |
| `installation_status` | string | 是 | `active` / `deactivated` |
| `capabilities` | object | 否 | 能力信息 |
| `device` | object | 否 | 设备信息 |
| `locale` | string \| null | 否 | 语言地区 |
| `timezone` | string \| null | 否 | 时区 |
| `last_seen_at` | string(time) | 是 | 最近活跃时间 |

`capabilities` 字段：

| 字段 | 类型 |
| --- | --- |
| `gms_available` | boolean \| null |
| `fcm_supported` | boolean \| null |
| `fcm_initialized` | boolean \| null |
| `fcm_token_available` | boolean \| null |
| `network_degraded` | boolean \| null |
| `provider_candidates` | string[] |

`device` 字段：

| 字段 | 类型 |
| --- | --- |
| `manufacturer` | string \| null |
| `brand` | string \| null |
| `model` | string \| null |
| `os_version` | string \| null |

成功响应 `data`：

| 字段 | 类型 | 说明 |
| --- | --- | --- |
| `tenant_id` | string | 租户标识 |
| `app_id` | string | 应用标识 |
| `installation_id` | string | installation 标识 |
| `registered` | boolean | 是否已登记 |
| `user_bound` | boolean | 是否绑定用户 |
| `token_accepted` | boolean | token 是否被接受 |
| `server_time` | string(time) | 服务端时间 |

### POST /v1/tenants/:tenant_id/apps/:app_id/installations/status

说明：不更新 token，只同步 installation 状态。

请求体：

| 字段 | 类型 | 必填 |
| --- | --- | --- |
| `installation_id` | string | 是 |
| `user_id` | string \| null | 否 |
| `app_version` | string \| null | 否 |
| `build_number` | string \| null | 否 |
| `platform` | string | 是 |
| `active_provider` | string \| null | 否 |
| `permission_status` | string | 是 |
| `support_status` | string | 是 |
| `installation_status` | string | 是 |
| `capabilities` | object | 否 |
| `last_seen_at` | string(time) | 是 |

成功响应 `data`：

| 字段 | 类型 |
| --- | --- |
| `tenant_id` | string |
| `app_id` | string |
| `installation_id` | string |
| `synced` | boolean |
| `server_time` | string(time) |

### POST /v1/tenants/:tenant_id/apps/:app_id/installations/deactivate

说明：处理 installation 停用或 token 失效。

请求体：

| 字段 | 类型 | 必填 |
| --- | --- | --- |
| `installation_id` | string | 是 |
| `user_id` | string \| null | 否 |
| `reason` | string | 是 |
| `deactivated_at` | string(time) | 是 |

成功响应 `data`：

| 字段 | 类型 |
| --- | --- |
| `tenant_id` | string |
| `app_id` | string |
| `installation_id` | string |
| `processed` | boolean |
| `installation_deactivated` | boolean |
| `binding_cleared` | boolean |
| `tokens_updated` | integer |
| `server_time` | string(time) |

说明：

- `reason=logout` 且 `installation_deactivated=true` 时，服务端停用 installation、清理当前 binding，并把当前 active token 迁移为 `inactive`。
- 用户不匹配或 `deactivated_at` 早于服务端的 `last_seen_at` 时，可能返回 HTTP 200 和 `processed=true`，同时 `installation_deactivated=false`。此时不能将退出记为成功。
- `reason=token_invalid` 时，仅会把当前 active token 迁移为 `invalid`；`installation_deactivated` 与 `binding_cleared` 可能仍为 `false`

### POST /v1/tenants/:tenant_id/apps/:app_id/messages

鉴权：`Authorization: Bearer <token>`

说明：创建消息并为命中的 installation 生成 delivery / dispatch job。

请求体：

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `target` | object | 是 | 投递目标 |
| `message` | object | 是 | 消息内容 |
| `options` | object | 否 | 投递选项 |

`target` 字段：

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `type` | string | 是 | `user` / `installation` |
| `user_id` | string \| null | 条件必填 | `type=user` 时必填；此时不得同时传 `installation_id` |
| `installation_id` | string \| null | 条件必填 | `type=installation` 时必填；此时不得同时传 `user_id` |

`message` 字段：

| 字段 | 类型 | 必填 |
| --- | --- | --- |
| `title` | string | 是 |
| `body` | string | 是 |
| `data` | object | 否 |

`options` 字段：

| 字段 | 类型 |
| --- | --- |
| `dedupe_key` | string \| null |
| `collapse_key` | string \| null |
| `ttl_seconds` | integer \| null |
| `apns_environment` | string \| null |

业务后端发送测试推送时，设置 `"options": {"apns_environment": "sandbox"}`。显式传 `sandbox` 或 `production` 仅匹配相应环境的 APNs 设备，不投递到 Android。值无效、App 或所选环境未启用时，服务端返回 HTTP 400（`4001002`），不会改投其他环境。省略或传 `null` 时，新 App 默认使用生产环境，已有 APNs 配置的 App 沿用原地址，其他渠道按原规则发送。

设备注册使用请求体顶层的 `apns_environment`，且只随非空 APNs token 提交。创建消息只在 `options` 内指定一次。不要把环境放到 URL 参数或 `message.data` 中。发送接口由业务后端调用。

成功响应 `data`：

| 字段 | 类型 |
| --- | --- |
| `tenant_id` | string |
| `app_id` | string |
| `message_id` | string |
| `accepted` | boolean |
| `server_time` | string(time) |

说明：

- 若没有命中任何可投递 installation，消息仍可能成功创建
- 此时消息状态通常为 `accepted`，`delivery_count = 0`

### GET /v1/tenants/:tenant_id/apps/:app_id/messages/:message_id

鉴权：`Authorization: Bearer <token>`

成功响应 `data`：

| 字段 | 类型 |
| --- | --- |
| `tenant_id` | string |
| `message_id` | string |
| `app_id` | string |
| `status` | string |
| `delivery_count` | integer |
| `created_at` | string(time) |

常见状态：`accepted`、`queued`、`submitted`、`providerAccepted`、`deliveredClientReported`、`opened`、`failed`、`expired`

### GET /v1/tenants/:tenant_id/apps/:app_id/deliveries/:delivery_id

鉴权：`Authorization: Bearer <token>`

成功响应 `data`：

| 字段 | 类型 |
| --- | --- |
| `tenant_id` | string |
| `app_id` | string |
| `delivery_id` | string |
| `message_id` | string |
| `installation_id` | string |
| `provider` | string |
| `delivery_status` | string |
| `provider_message_id` | string \| null |
| `attempt_count` | integer |

### POST /v1/tenants/:tenant_id/apps/:app_id/events/open

说明：客户端上报打开事件；若能定位到 delivery，会更新 delivery / message 聚合状态。

请求体：

| 字段 | 类型 | 必填 |
| --- | --- | --- |
| `installation_id` | string | 是 |
| `user_id` | string \| null | 否 |
| `provider` | string | 是 |
| `message_id` | string | 是 |
| `opened_at` | string(time) \| null | 否 |
| `raw_payload` | object | 否 |

成功响应 `data`：

| 字段 | 类型 |
| --- | --- |
| `tenant_id` | string |
| `app_id` | string |
| `accepted` | boolean |
| `delivery_id` | string \| null |
| `server_time` | string(time) |

### POST /v1/tenants/:tenant_id/apps/:app_id/events/delivered

说明：客户端上报送达事件。

请求体：

| 字段 | 类型 | 必填 |
| --- | --- | --- |
| `installation_id` | string | 是 |
| `user_id` | string \| null | 否 |
| `provider` | string | 是 |
| `message_id` | string | 是 |
| `delivered_at` | string(time) \| null | 否 |
| `raw_payload` | object | 否 |

成功响应 `data` 与 `/events/open` 相同。

### POST /v1/tenants/:tenant_id/apps/:app_id/provider/receipts

说明：接收 APNs / FCM 等 provider 的回执；会记录 receipt，必要时推进 delivery 状态、失效 token。

请求体：

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `provider` | string | 是 | provider |
| `delivery_id` | string \| null | 条件必填 | 与 `provider_message_id` 至少传一个 |
| `provider_message_id` | string \| null | 条件必填 | 与 `delivery_id` 至少传一个 |
| `receipt_type` | string | 是 | 回执类型 |
| `receipt_status` | string | 是 | 回执状态 |
| `failure_code` | string \| null | 否 | 失败码 |
| `failure_message` | string \| null | 否 | 失败说明 |
| `token_status` | string \| null | 否 | token 状态 |
| `received_at` | string(time) \| null | 否 | 回执接收时间 |
| `raw_receipt` | object | 否 | 原始回执 |

成功响应 `data`：

| 字段 | 类型 |
| --- | --- |
| `tenant_id` | string |
| `app_id` | string |
| `accepted` | boolean |
| `delivery_id` | string |
| `server_time` | string(time) |

`receipt_status` 与 `delivery_status` 的对应关系：

| receipt_status | 对应的 delivery_status |
| --- | --- |
| `accepted` | `providerAccepted` |
| `submitted` | `providerAccepted` |
| `delivered` | `providerAccepted` |
| `rejected` | `providerRejected` |
| `failed` | `failed` |

## 枚举速查

### platform

- `ios`
- `android`

### provider

- `apns`
- `fcm`
- `huawei`
- `xiaomi`
- `oppo`
- `vivo`

### permission_status

- `notDetermined`
- `denied`
- `authorized`
- `provisional`
- `unsupported`

### support_status

- `supported`
- `unsupportedNoGms`
- `degradedNetworkUnavailable`
- `unsupportedNoPushProvider`
- `permissionDenied`
- `notInitialized`
- `unavailable`
- `unsupportedPlatform`

### token_status

- `active`
- `inactive`
- `invalid`
- `superseded`

### installation_status

- `active`
- `deactivated`

### deactivate reason

- `logout`
- `token_invalid`

### message target type

- `user`
- `installation`

### delivery_status

- `pending`
- `queued`
- `sending`
- `submitted`
- `providerAccepted`
- `providerRejected`
- `deliveredClientReported`
- `opened`
- `failed`
- `expired`

## 常见错误码

| HTTP | Code | 场景 |
| --- | --- | --- |
| 400 | `4001000` | JSON 非法、时间格式不对、scoped 请求体错误传入 `app_id` 等非法入参 |
| 400 | `4001001` | 必填字段缺失 |
| 400 | `4001002` | 枚举非法、字段值不合法 |
| 400 | `4001007` | 消息目标字段组合不合法 |
| 401 | `4010001` | Bearer 鉴权失败 |
| 403 | `4030001` | Bearer token 无权限 |
| 404 | `4001004` | installation 不存在 |
| 404 | `4041001` | delivery 不存在 |
| 404 | `4041002` | message 不存在 |
| 404 | `4041004` | 事件上报对应 message 不存在 |
| 500 | `5000001` | 服务错误 |
| 503 | `5000002` | 服务暂时不可用 |
