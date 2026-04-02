# Push Backend API Design

## Overview

本文档定义 `cdessert_app` 接入 `push_kit` 后，后端需要提供的推送相关接口。

设计目标：

- 支持 iOS APNs
- 支持 Android FCM
- 为 Android 厂商推送预留扩展能力
- 支持中国大陆 Android 设备的无 GMS 和 FCM 网络退化场景
- 不把 `push_token` 作为唯一主键，而是以 `installation_id` 为设备安装实例主键
- 让后端按设备当前上报的 `active_provider` 发送，而不是自行猜测设备应使用的 provider

## Core Principles

### 1. Device Identity

后端必须以 `installation_id` 作为设备安装实例主键。

原因：

- `push_token` 会变化
- 用户可能登录/退出
- 同一用户可能有多台设备
- 同一设备未来可能从 `fcm` 切换到 `huawei` / `xiaomi` 等 provider

### 2. Provider Selection Responsibility

Android 当前可用的推送 provider 主要由客户端本地判断，后端负责接收结果并据此发送。

原因：

- 只有客户端知道当前设备是否有 GMS
- 只有客户端知道当前网络是否可以访问 Google / Firebase
- 只有客户端知道 FCM 初始化、token 获取是否成功
- 未来厂商推送 SDK 初始化成功与否也只能在本地判断

后端不应该仅凭品牌或 `gmsAvailable=true` 就强制选择 FCM。

### 3. Empty Token Is Valid State

以下情况都允许 `push_token` 为空：

- iOS / Android 用户未授权通知
- Android 无 GMS
- Android 有 GMS 但 FCM 初始化失败
- Android 有 GMS 但网络退化无法访问 Google / Firebase
- 当前没有任何可用 provider

后端必须将这类数据视为合法状态，而不是异常脏数据。

## Base URL

示例：

```text
https://api.example.com
```

所有接口示例均以 `/v1/push/...` 为前缀。

## Common Conventions

### Content Type

所有请求与响应均使用：

```text
Content-Type: application/json
```

### Authentication

建议：

- 已登录用户接口使用用户登录态鉴权
- 未登录用户也允许上报 installation 信息
- 后端在有用户登录态时，将 installation 与当前 `user_id` 绑定

### Time Format

所有时间字段均使用 ISO 8601 UTC 字符串，例如：

```json
"2026-04-02T10:30:00Z"
```

### Nullable

文档中：

- `string | null` 表示允许为空
- `object | null` 表示允许为 `null`

## Enum Definitions

### `platform`

| Value | Type | Description |
| --- | --- | --- |
| `ios` | string | iOS 设备 |
| `android` | string | Android 设备 |

### `provider`

| Value | Type | Description |
| --- | --- | --- |
| `apns` | string | iOS APNs |
| `fcm` | string | Android Firebase Cloud Messaging |
| `huawei` | string | 预留，华为推送 |
| `xiaomi` | string | 预留，小米推送 |
| `oppo` | string | 预留，OPPO 推送 |
| `vivo` | string | 预留，vivo 推送 |

### `permission_status`

| Value | Type | Description |
| --- | --- | --- |
| `notDetermined` | string | 尚未请求权限 |
| `denied` | string | 用户拒绝权限 |
| `authorized` | string | 已授权 |
| `provisional` | string | 临时授权，主要用于 iOS |
| `unsupported` | string | 平台不支持 |

### `support_status`

| Value | Type | Description |
| --- | --- | --- |
| `supported` | string | 当前推送可用 |
| `unsupportedNoGms` | string | Android 无 Google Play services |
| `degradedNetworkUnavailable` | string | Android 有 GMS 但当前网络导致 FCM 不可用或不稳定 |
| `unsupportedNoPushProvider` | string | 当前没有任何可用推送 provider |
| `permissionDenied` | string | 推送权限被拒绝 |
| `notInitialized` | string | 尚未完成初始化 |
| `unavailable` | string | 当前不可用，但不属于上述更具体状态 |
| `unsupportedPlatform` | string | 平台不支持 |

### `token_status`

| Value | Type | Description |
| --- | --- | --- |
| `active` | string | 当前 token 可用于发送 |
| `inactive` | string | 当前 installation 暂不接收推送 |
| `invalid` | string | token 已失效 |
| `superseded` | string | 已被更新 token 替代 |

### `deactivate_reason`

| Value | Type | Description |
| --- | --- | --- |
| `logout` | string | 用户退出登录 |
| `token_invalid` | string | token 被客户端或推送平台判定无效 |
| `permission_revoked` | string | 用户关闭通知权限 |
| `app_uninstalled` | string | 后端根据平台回执或离线策略判定卸载 |
| `provider_unavailable` | string | 当前 provider 不可用 |
| `user_disabled` | string | 用户主动关闭应用内推送 |

## Shared Models

### Installation

安装实例是后端推送系统中的核心实体。

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `installation_id` | string | yes | 客户端安装实例 ID，客户端首次安装生成并持久化 |
| `app_id` | string | yes | 应用标识，例如 `cdessert_app` |
| `user_id` | string \| null | no | 当前绑定用户 ID，未登录时可为空 |
| `platform` | string | yes | `ios` 或 `android` |
| `provider` | string \| null | no | 当前 token 对应 provider |
| `active_provider` | string \| null | no | 当前本地判定实际应使用的 provider |
| `push_token` | string \| null | no | 当前 provider 的 token，允许为空 |
| `token_status` | string | yes | token 当前状态 |
| `permission_status` | string | yes | 权限状态 |
| `support_status` | string | yes | 当前推送能力状态 |
| `app_version` | string \| null | no | App 版本号 |
| `build_number` | string \| null | no | App build 号 |
| `locale` | string \| null | no | 当前客户端 locale，例如 `zh-HK` |
| `timezone` | string \| null | no | 当前客户端时区，例如 `Asia/Hong_Kong` |
| `last_seen_at` | string | yes | 最后一次活跃上报时间 |
| `token_updated_at` | string \| null | no | token 最近更新时间 |

### DeviceInfo

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `manufacturer` | string | yes | 设备厂商，例如 `Google`、`HUAWEI` |
| `brand` | string | yes | 设备品牌 |
| `model` | string | yes | 设备型号 |
| `os_version` | string \| null | no | 系统版本字符串 |

### Capabilities

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `gms_available` | boolean | no | Android 是否存在可用 GMS；iOS 可省略或固定 `false` |
| `fcm_supported` | boolean | no | 当前设备是否具备 FCM 使用前提 |
| `fcm_initialized` | boolean | no | FCM 是否初始化成功 |
| `fcm_token_available` | boolean | no | FCM token 是否已获取成功 |
| `network_degraded` | boolean | no | 是否存在网络退化导致推送 provider 不可用 |
| `provider_candidates` | string[] | no | 当前候选 provider 列表，按优先级排序 |

## Standard Response Wrapper

建议所有接口统一返回以下格式：

```json
{
  "code": 0,
  "message": "ok",
  "data": {}
}
```

### Wrapper Fields

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `code` | integer | yes | 业务状态码，`0` 表示成功 |
| `message` | string | yes | 结果描述 |
| `data` | object \| null | yes | 接口返回体 |

## Required APIs

## 1. Upsert Installation

用于注册或更新设备安装实例。该接口必须幂等。

### Endpoint

```text
POST /v1/push/installations/upsert
```

### Request Body

```json
{
  "installation_id": "0c7f0d88-2c2a-4c3b-9a55-7c6c8b4f7b31",
  "app_id": "cdessert_app",
  "user_id": "123456",
  "app_version": "1.0.13",
  "build_number": "26032700",
  "platform": "android",
  "provider": "fcm",
  "active_provider": "fcm",
  "push_token": "fcm_token_xxx",
  "token_status": "active",
  "token_updated_at": "2026-04-02T10:30:00Z",
  "permission_status": "authorized",
  "support_status": "supported",
  "capabilities": {
    "gms_available": true,
    "fcm_supported": true,
    "fcm_initialized": true,
    "fcm_token_available": true,
    "network_degraded": false,
    "provider_candidates": ["fcm", "huawei", "xiaomi", "oppo", "vivo"]
  },
  "device": {
    "manufacturer": "Google",
    "brand": "google",
    "model": "Pixel 9",
    "os_version": "14"
  },
  "locale": "zh-HK",
  "timezone": "Asia/Hong_Kong",
  "last_seen_at": "2026-04-02T10:30:00Z"
}
```

### Request Fields

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `installation_id` | string | yes | 客户端安装实例 ID |
| `app_id` | string | yes | 应用标识 |
| `user_id` | string \| null | no | 当前登录用户 ID，未登录时可为空 |
| `app_version` | string \| null | no | App 版本号 |
| `build_number` | string \| null | no | App build 号 |
| `platform` | string | yes | `ios` 或 `android` |
| `provider` | string \| null | no | 当前 token 所属 provider |
| `active_provider` | string \| null | no | 当前客户端实际选中的 provider |
| `push_token` | string \| null | no | 推送 token，允许为空 |
| `token_status` | string | yes | token 状态 |
| `token_updated_at` | string \| null | no | token 最近更新时间 |
| `permission_status` | string | yes | 权限状态 |
| `support_status` | string | yes | 当前推送支持状态 |
| `capabilities` | object | no | 设备能力信息 |
| `device` | object | yes | 设备信息 |
| `locale` | string \| null | no | 客户端语言环境 |
| `timezone` | string \| null | no | 客户端时区 |
| `last_seen_at` | string | yes | 最后活跃时间 |

### Success Response

```json
{
  "code": 0,
  "message": "ok",
  "data": {
    "installation_id": "0c7f0d88-2c2a-4c3b-9a55-7c6c8b4f7b31",
    "registered": true,
    "user_bound": true,
    "token_accepted": true,
    "server_time": "2026-04-02T10:30:02Z"
  }
}
```

### Response Fields

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `installation_id` | string | yes | 安装实例 ID |
| `registered` | boolean | yes | 是否注册/更新成功 |
| `user_bound` | boolean | yes | 当前 installation 是否已绑定用户 |
| `token_accepted` | boolean | yes | 后端是否接受当前 token |
| `server_time` | string | yes | 服务端时间 |

### Backend Behavior

- 若 `installation_id` 已存在，则更新已有记录
- 若 `push_token` 变化，应将旧 token 标记为 `superseded`
- 若 `user_id` 变化，应更新 installation 与用户绑定关系
- 若 `push_token` 为空，不应报错，仍应保存当前能力状态

### Recommended Client Call Timing

- App 启动初始化完成后
- `getToken()` 成功后
- `onTokenRefresh` 收到新 token 后
- 用户登录完成后
- 用户切换账号后

## 2. Sync Installation Status

用于同步当前推送状态，即使没有 token 也应允许上报。

### Endpoint

```text
POST /v1/push/installations/status
```

### Request Body

```json
{
  "installation_id": "0c7f0d88-2c2a-4c3b-9a55-7c6c8b4f7b31",
  "app_id": "cdessert_app",
  "user_id": "123456",
  "platform": "android",
  "active_provider": null,
  "permission_status": "authorized",
  "support_status": "unsupportedNoGms",
  "capabilities": {
    "gms_available": false,
    "fcm_supported": false,
    "fcm_initialized": false,
    "fcm_token_available": false,
    "network_degraded": false,
    "provider_candidates": ["fcm", "huawei", "xiaomi", "oppo", "vivo"]
  },
  "last_seen_at": "2026-04-02T10:32:00Z"
}
```

### Request Fields

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `installation_id` | string | yes | 安装实例 ID |
| `app_id` | string | yes | 应用标识 |
| `user_id` | string \| null | no | 当前用户 ID |
| `platform` | string | yes | `ios` 或 `android` |
| `active_provider` | string \| null | no | 当前生效 provider |
| `permission_status` | string | yes | 权限状态 |
| `support_status` | string | yes | 推送支持状态 |
| `capabilities` | object | no | 设备能力信息 |
| `last_seen_at` | string | yes | 最后活跃时间 |

### Success Response

```json
{
  "code": 0,
  "message": "ok",
  "data": {
    "installation_id": "0c7f0d88-2c2a-4c3b-9a55-7c6c8b4f7b31",
    "status_updated": true,
    "server_time": "2026-04-02T10:32:01Z"
  }
}
```

### Response Fields

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `installation_id` | string | yes | 安装实例 ID |
| `status_updated` | boolean | yes | 状态是否更新成功 |
| `server_time` | string | yes | 服务端时间 |

### Backend Behavior

- 若 installation 已存在，更新其状态相关字段
- 若 installation 不存在，建议自动创建最小记录
- 必须允许 `active_provider = null`
- 必须允许无 token 场景

### Recommended Client Call Timing

- `PushKit.init()` 完成后
- `requestPermission()` 状态变化后
- `getPlatformInfo()` 发现支持状态有明显变化时

## 3. Deactivate Installation

用于停用 installation 或使 token 失效。

### Endpoint

```text
POST /v1/push/installations/deactivate
```

### Request Body

```json
{
  "installation_id": "0c7f0d88-2c2a-4c3b-9a55-7c6c8b4f7b31",
  "app_id": "cdessert_app",
  "user_id": "123456",
  "provider": "fcm",
  "push_token": "fcm_token_xxx",
  "reason": "logout",
  "deactivated_at": "2026-04-02T10:35:00Z"
}
```

### Request Fields

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `installation_id` | string | yes | 安装实例 ID |
| `app_id` | string | yes | 应用标识 |
| `user_id` | string \| null | no | 当前用户 ID |
| `provider` | string \| null | no | 当前 provider |
| `push_token` | string \| null | no | 当前 token |
| `reason` | string | yes | 停用原因 |
| `deactivated_at` | string | yes | 停用时间 |

### Success Response

```json
{
  "code": 0,
  "message": "ok",
  "data": {
    "installation_id": "0c7f0d88-2c2a-4c3b-9a55-7c6c8b4f7b31",
    "deactivated": true,
    "server_time": "2026-04-02T10:35:01Z"
  }
}
```

### Response Fields

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `installation_id` | string | yes | 安装实例 ID |
| `deactivated` | boolean | yes | 是否停用成功 |
| `server_time` | string | yes | 服务端时间 |

### Backend Behavior

- 将该 installation 的 `token_status` 标记为 `inactive` 或 `invalid`
- 若业务要求退出登录后不再接收消息，应同时解除 `user_id` 绑定
- 若只是 token 失效，不应删除 installation 历史记录

### Recommended Client Call Timing

- 用户退出登录后
- token 被客户端确认无效时
- 用户关闭通知权限且业务要求停用推送时

## Optional APIs

以下接口不是当前最小闭环必需，但建议为后续运营分析预留。

## 4. Report Push Open Event

用于上报用户点击通知的事件。

### Endpoint

```text
POST /v1/push/events/open
```

### Request Body

```json
{
  "installation_id": "0c7f0d88-2c2a-4c3b-9a55-7c6c8b4f7b31",
  "app_id": "cdessert_app",
  "user_id": "123456",
  "provider": "fcm",
  "message_id": "server-message-id",
  "opened_at": "2026-04-02T10:40:00Z",
  "raw_payload": {
    "campaign_id": "campaign-001"
  }
}
```

### Request Fields

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `installation_id` | string | yes | 安装实例 ID |
| `app_id` | string | yes | 应用标识 |
| `user_id` | string \| null | no | 当前用户 ID |
| `provider` | string | yes | 通知来源 provider |
| `message_id` | string | yes | 服务端消息 ID |
| `opened_at` | string | yes | 打开时间 |
| `raw_payload` | object \| null | no | 可选附加上下文 |

### Success Response

```json
{
  "code": 0,
  "message": "ok",
  "data": {
    "recorded": true
  }
}
```

## 5. Report Push Delivery Event

用于上报客户端可感知的送达事件。注意：该事件不等同于推送平台真实送达回执。

### Endpoint

```text
POST /v1/push/events/delivered
```

### Request Body

```json
{
  "installation_id": "0c7f0d88-2c2a-4c3b-9a55-7c6c8b4f7b31",
  "app_id": "cdessert_app",
  "user_id": "123456",
  "provider": "apns",
  "message_id": "server-message-id",
  "delivered_at": "2026-04-02T10:39:20Z"
}
```

### Request Fields

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `installation_id` | string | yes | 安装实例 ID |
| `app_id` | string | yes | 应用标识 |
| `user_id` | string \| null | no | 当前用户 ID |
| `provider` | string | yes | 消息来源 provider |
| `message_id` | string | yes | 服务端消息 ID |
| `delivered_at` | string | yes | 客户端感知时间 |

### Success Response

```json
{
  "code": 0,
  "message": "ok",
  "data": {
    "recorded": true
  }
}
```

## Error Response

### Error Wrapper

```json
{
  "code": 4001001,
  "message": "installation_id is required",
  "data": null
}
```

### Suggested Error Codes

| Code | Type | Description |
| --- | --- | --- |
| `4001001` | integer | 缺少必填参数 |
| `4001002` | integer | 参数类型错误 |
| `4001003` | integer | 枚举值非法 |
| `4001004` | integer | `installation_id` 不存在 |
| `4001005` | integer | `app_id` 非法 |
| `4001006` | integer | `provider` 非法 |
| `5001001` | integer | 推送 installation 写入失败 |
| `5001002` | integer | 推送状态更新失败 |
| `5001003` | integer | 推送事件写入失败 |

## Recommended Server Storage Fields

建议后端至少落库以下字段：

| Field | Type | Description |
| --- | --- | --- |
| `installation_id` | string | 安装实例 ID |
| `app_id` | string | 应用标识 |
| `user_id` | string \| null | 当前绑定用户 |
| `platform` | string | 平台 |
| `provider` | string \| null | token provider |
| `active_provider` | string \| null | 当前本地生效 provider |
| `push_token` | string \| null | token |
| `token_status` | string | token 状态 |
| `permission_status` | string | 权限状态 |
| `support_status` | string | 推送支持状态 |
| `manufacturer` | string | 厂商 |
| `brand` | string | 品牌 |
| `model` | string | 型号 |
| `app_version` | string \| null | 版本号 |
| `build_number` | string \| null | build 号 |
| `locale` | string \| null | 语言环境 |
| `timezone` | string \| null | 时区 |
| `last_seen_at` | datetime | 最后活跃时间 |
| `token_updated_at` | datetime \| null | token 更新时间 |
| `created_at` | datetime | 创建时间 |
| `updated_at` | datetime | 更新时间 |

## Recommended Message Sending Strategy

后端发送推送时建议遵循：

1. 先按 `user_id` 找到活跃 installation 列表
2. 过滤 `token_status = active`
3. 优先使用 installation 上报的 `active_provider`
4. 若 `push_token` 为空，则跳过该 installation
5. 不要因为设备是 Android 且 `gms_available = true` 就直接强制走 FCM

## Client Integration Timing Summary

| Timing | Recommended API |
| --- | --- |
| App 启动且 `PushKit.init()` 完成 | `POST /v1/push/installations/status` 或 `upsert` |
| 权限状态变化 | `POST /v1/push/installations/status` |
| 首次拿到 token | `POST /v1/push/installations/upsert` |
| token 刷新 | `POST /v1/push/installations/upsert` |
| 用户登录 | `POST /v1/push/installations/upsert` |
| 用户退出登录 | `POST /v1/push/installations/deactivate` 或重新 `upsert` 清空 `user_id` |
| 用户点击通知 | `POST /v1/push/events/open` |

## Current Push Kit Compatibility Notes

当前 `push_kit` 已支持以下语义上报：

- iOS APNs
- Android FCM
- Android `unsupportedNoGms`
- Android `degradedNetworkUnavailable`
- Android `unsupportedNoPushProvider`

未来引入厂商推送后，后端接口无需大改，只需接受新的 `provider` 值与对应 token。
