# Push Service 对外 Push API 文档

说明：

- 除特别说明外，接口返回 `application/json`。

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
  "message": "app_id is required",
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

以下 3 个接口需要 Bearer Token：

- `/v1/push/messages`
- `/v1/push/messages/:message_id`
- `/v1/push/deliveries/:delivery_id`

请求头格式：

```http
Authorization: Bearer <token>
```

其余 `/v1/push/*` 接口允许匿名访问。

## 接口总览

Base Path：`/v1/push`

| Method | Path | 鉴权 | 说明 |
| --- | --- | --- | --- |
| GET | `/v1/push/health` | 无 | 服务健康检查 |
| GET | `/v1/push/metrics` | 无 | Prometheus 指标 |
| POST | `/v1/push/installations/upsert` | 无 | 注册或更新 installation 与 token |
| POST | `/v1/push/installations/status` | 无 | 同步 installation 状态 |
| POST | `/v1/push/installations/deactivate` | 无 | 停用 installation |
| POST | `/v1/push/messages` | Bearer | 创建推送消息 |
| GET | `/v1/push/messages/:message_id` | Bearer | 查询消息状态 |
| GET | `/v1/push/deliveries/:delivery_id` | Bearer | 查询投递状态 |
| POST | `/v1/push/events/open` | 无 | 客户端上报打开事件 |
| POST | `/v1/push/events/delivered` | 无 | 客户端上报送达事件 |
| POST | `/v1/push/provider/receipts` | 无 | Provider 回执入站 |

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

### POST /v1/push/installations/upsert

说明：注册或更新 installation 与 token。

请求体：

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `installation_id` | string | 是 | installation 标识 |
| `app_id` | string | 是 | 应用标识 |
| `user_id` | string \| null | 否 | 绑定用户 |
| `app_version` | string \| null | 否 | App 版本 |
| `build_number` | string \| null | 否 | 构建号 |
| `platform` | string | 是 | `ios` / `android` |
| `provider` | string \| null | 否 | provider 标识 |
| `active_provider` | string \| null | 否 | 生效中的 provider |
| `push_token` | string \| null | 否 | 推送 token |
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
| `installation_id` | string | installation 标识 |
| `registered` | boolean | 是否已登记 |
| `user_bound` | boolean | 是否绑定用户 |
| `token_accepted` | boolean | token 是否被接受 |
| `server_time` | string(time) | 服务端时间 |

### POST /v1/push/installations/status

说明：不更新 token，只同步 installation 状态。

请求体：

| 字段 | 类型 | 必填 |
| --- | --- | --- |
| `installation_id` | string | 是 |
| `app_id` | string | 是 |
| `user_id` | string \| null | 否 |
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
| `installation_id` | string |
| `synced` | boolean |
| `server_time` | string(time) |

### POST /v1/push/installations/deactivate

说明：停用 installation，清理绑定并处理 token 状态。

请求体：

| 字段 | 类型 | 必填 |
| --- | --- | --- |
| `installation_id` | string | 是 |
| `app_id` | string | 是 |
| `user_id` | string \| null | 否 |
| `reason` | string | 是 |
| `deactivated_at` | string(time) | 是 |

成功响应 `data`：

| 字段 | 类型 |
| --- | --- |
| `installation_id` | string |
| `processed` | boolean |
| `installation_deactivated` | boolean |
| `binding_cleared` | boolean |
| `tokens_updated` | integer |
| `server_time` | string(time) |

### POST /v1/push/messages

鉴权：`Authorization: Bearer <token>`

说明：创建消息并为命中的 installation 生成 delivery / dispatch job。

请求体：

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `app_id` | string | 是 | 应用标识 |
| `target` | object | 是 | 投递目标 |
| `message` | object | 是 | 消息内容 |
| `options` | object | 否 | 投递选项 |

`target` 字段：

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `type` | string | 是 | `user` / `installation` |
| `user_id` | string \| null | 条件必填 | `type=user` 时必填 |
| `installation_id` | string \| null | 条件必填 | `type=installation` 时必填 |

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

成功响应 `data`：

| 字段 | 类型 |
| --- | --- |
| `message_id` | string |
| `accepted` | boolean |
| `server_time` | string(time) |

说明：

- 若没有命中任何可投递 installation，消息仍可能成功创建
- 此时消息状态通常为 `accepted`，`delivery_count = 0`

### GET /v1/push/messages/:message_id

鉴权：`Authorization: Bearer <token>`

成功响应 `data`：

| 字段 | 类型 |
| --- | --- |
| `message_id` | string |
| `app_id` | string |
| `status` | string |
| `delivery_count` | integer |
| `created_at` | string(time) |

常见状态：`accepted`、`queued`、`submitted`、`providerAccepted`、`deliveredClientReported`、`opened`、`failed`、`expired`

### GET /v1/push/deliveries/:delivery_id

鉴权：`Authorization: Bearer <token>`

成功响应 `data`：

| 字段 | 类型 |
| --- | --- |
| `delivery_id` | string |
| `message_id` | string |
| `installation_id` | string |
| `provider` | string |
| `delivery_status` | string |
| `provider_message_id` | string \| null |
| `attempt_count` | integer |

### POST /v1/push/events/open

说明：客户端上报打开事件；若能定位到 delivery，会更新 delivery / message 聚合状态。

请求体：

| 字段 | 类型 | 必填 |
| --- | --- | --- |
| `app_id` | string | 是 |
| `installation_id` | string | 是 |
| `user_id` | string \| null | 否 |
| `provider` | string | 是 |
| `message_id` | string | 是 |
| `opened_at` | string(time) \| null | 否 |
| `raw_payload` | object | 否 |

成功响应 `data`：

| 字段 | 类型 |
| --- | --- |
| `accepted` | boolean |
| `delivery_id` | string \| null |
| `server_time` | string(time) |

### POST /v1/push/events/delivered

说明：客户端上报送达事件。

请求体：

| 字段 | 类型 | 必填 |
| --- | --- | --- |
| `app_id` | string | 是 |
| `installation_id` | string | 是 |
| `user_id` | string \| null | 否 |
| `provider` | string | 是 |
| `message_id` | string | 是 |
| `delivered_at` | string(time) \| null | 否 |
| `raw_payload` | object | 否 |

成功响应 `data` 与 `/events/open` 相同。

### POST /v1/push/provider/receipts

说明：接收 APNs / FCM 等 provider 的回执；会记录 receipt，必要时推进 delivery 状态、失效 token。

请求体：

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `app_id` | string | 是 | 应用标识 |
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
- `permission_revoked`
- `app_uninstalled`
- `provider_unavailable`
- `user_disabled`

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
| 400 | `4001000` | JSON 非法、时间格式不对、部分非法入参 |
| 400 | `4001001` | 必填字段缺失 |
| 400 | `4001002` | 枚举非法、字段值不合法 |
| 401 | `4010001` | Bearer 鉴权失败 |
| 403 | `4030001` | Bearer token 无权限 |
| 404 | `4041001` | delivery 不存在 |
| 404 | `4041002` | message 不存在 |
| 404 | `4041004` | 事件上报对应 message 不存在 |
| 500 | `5000001` | 服务错误 |
| 503 | `5000002` | 服务暂时不可用 |
