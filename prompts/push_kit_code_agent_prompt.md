# push_kit 实现

你现在是一个资深 Flutter / Android / iOS 插件工程师。  
请在当前 Flutter monorepo 中实现一套可复用的推送插件体系，目标是：

- 主业务 app 不直接依赖 `firebase_messaging`
- iOS 不使用 Firebase，直接走 APNs 原生桥接
- Android 不使用 Flutter `firebase_messaging`，而是使用 **原生 Firebase Android SDK**
- **必须考虑中国大陆 Android 设备上 FCM 不可用或不可靠的情况**
- 整体设计为 **可复用的 federated plugin / 多 package 架构**
- 代码要适合后续在多个 app 中复用

---

## 一、关键业务背景

当前产品需要覆盖：

- iOS
- Android 海外 / GMS 设备
- Android 中国大陆设备

已知约束：

1. FCM 在 Android 上依赖 Google Play services
2. 大量中国大陆 Android 设备没有可用的 Google Play services，因此 FCM 不可用
3. 还存在另一类重要场景：
   - 设备安装了 Google Play services
   - 但由于中国大陆网络环境、企业网络、校园网、弱网或网络策略限制，无法正常访问 Google / Firebase
   - 因此即使有 GMS，FCM 仍可能初始化失败、拿不到 token、收不到消息或表现不稳定
4. 因此：
   - 不能把 FCM 作为 Android 唯一推送方案
   - 不能把 FCM 初始化放进 app 启动硬依赖链路
   - Android 推送能力判断不能只看 `gmsAvailable`
   - 必须为未来厂商推送预留清晰扩展结构
5. 当前阶段允许先实现：
   - iOS → APNs
   - Android 有 GMS 且 FCM 可正常初始化 → FCM
   - Android 无 GMS → 优雅降级
   - Android 有 GMS 但 FCM 初始化失败 / token 获取失败 / 网络不可达 → 优雅降级
6. 后续计划支持：
   - 华为推送
   - 小米推送
   - OPPO 推送
   - vivo 推送

---

## 二、monorepo 目录结构

请基于以下目录结构实现：

```text
repo/
├─ apps/
│  └─ cdessert_app/
└─ packages/
   ├─ push_kit/
   ├─ push_kit_platform_interface/
   ├─ push_kit_android/
   └─ push_kit_ios/
```

---

## 三、package 命名规范（必须遵守）

请严格按照以下命名规范实现，不要使用带 `example`、业务 app 名或临时测试意味的包名。

### Dart package 命名
请统一使用以下 package 名：

- `push_kit`
- `push_kit_platform_interface`
- `push_kit_android`
- `push_kit_ios`

要求：

1. **不要生成带 `example` 的 Dart package 名**
2. **不要生成带业务名（如 `cdessert`）的通用推送 package 名**
3. 这些 package 未来会在多个 app 中复用，因此命名必须保持：
   - 通用
   - 稳定
   - 不绑定某个业务 app
   - 便于未来扩展更多 provider

### 未来扩展命名风格
后续如果扩展 Android 厂商推送，请沿用同一命名风格，例如：

- `push_kit_huawei`
- `push_kit_xiaomi`
- `push_kit_oppo`
- `push_kit_vivo`

### app 依赖关系
请确保：

- `apps/cdessert_app` 只依赖 `push_kit`
- 不直接依赖 `push_kit_android`
- 不直接依赖 `push_kit_ios`

### 示例工程
如果 Flutter plugin 模板自动生成 `example/` 目录，可以保留作为示例工程目录；  
但**不要把真正的 package 名命名成任何带 `example` 的形式**。

例如：
- 允许：`packages/push_kit/example`
- 不允许：`push_kit_example`
- 不允许：`example_push_kit`

### 原生层命名建议
请同时确保原生层标识也采用稳定命名，不要使用临时或示例名字：

- Android namespace / package name 建议使用组织化命名，例如：
  - `com.chinasky.pushkit.android`
- iOS plugin / bundle 标识建议使用组织化命名，例如：
  - `com.chinasky.pushkit.ios`

如果当前生成的骨架里有默认 `example`、临时名或不合理命名，请一并修正。

---

## 四、总体目标

实现一个统一的推送 SDK，业务侧只依赖：

- `push_kit`

内部按平台拆分：

- `push_kit_platform_interface`：统一接口、数据模型、状态定义
- `push_kit_android`：Android 原生 FCM 实现 + 厂商推送扩展点
- `push_kit_ios`：iOS 原生 APNs 实现
- `push_kit`：对业务暴露统一 API，并接入平台实现

---

## 五、最重要的架构要求

### 1. 主 app 不直接依赖具体推送实现
要求：

- `apps/cdessert_app` 只依赖 `push_kit`
- 不直接依赖 `push_kit_android`
- 不直接依赖 `push_kit_ios`
- 不直接依赖 `firebase_messaging`

### 2. Android 不能把 FCM 当唯一方案
要求：

- `push_kit_android` 的代码结构不能写死成只有 FCM
- 必须抽象 provider 层
- 当前可以只真正实现 `FcmPushProvider`
- 但必须预留：
  - `HuaweiPushProvider`
  - `XiaomiPushProvider`
  - `OppoPushProvider`
  - `VivoPushProvider`

### 3. FCM 不能成为启动硬依赖
要求：

- app 启动时不能同步等待 FCM token
- 不能因为 FCM 初始化失败导致首页卡死
- FCM 初始化必须是：
  - 异步
  - 可延迟
  - 可跳过
  - 可失败
  - 不阻塞 app 主流程

---

## 六、统一 Dart API 设计要求

请设计并实现统一 API，至少包含：

- `init()`
- `isSupported()`
- `requestPermission()`
- `getToken()`
- `getPlatformInfo()`
- `onMessage`
- `onNotificationTap`
- `onTokenRefresh`

请定义合理的数据模型，例如：

- `PushMessage`
- `PushNotification`
- `PushTapEvent`
- `PushPermissionStatus`
- `PushSupportStatus`
- `PushPlatformInfo`
- `PushCapability`

### 特别要求
`PushSupportStatus` 不能只是简单布尔值，必须支持更细粒度状态，例如：

- `supported`
- `unsupportedNoGms`
- `degradedNetworkUnavailable`
- `unsupportedNoPushProvider`
- `permissionDenied`

### `PushPlatformInfo` / `PushCapability` 至少应包含
- `platform`
- `manufacturer`
- `brand`
- `model`
- `gmsAvailable`
- `fcmSupported`
- `fcmInitialized`
- `fcmTokenAvailable`
- `networkDegraded` 或等价字段
- `providerCandidates`

但不要把复杂平台判断逻辑丢给业务层，主要判断逻辑应放在平台实现层和 provider resolver 层。

---

## 七、iOS 实现要求

iOS 端要求：

- **不能依赖 Firebase**
- 使用原生 APNs
- 使用 Swift 实现
- 通过 `UNUserNotificationCenter` 请求通知权限
- 通过 `registerForRemoteNotifications()` 注册远程通知
- 在 `didRegisterForRemoteNotificationsWithDeviceToken` 中拿到 APNs token
- 支持把 token 回传给 Dart
- 支持前台消息桥接
- 支持点击通知后的 payload 回传 Dart
- 支持错误回传

如有必要，可在 `AppDelegate` / plugin 原生层中实现通知桥接，但不要把业务逻辑写死在 app 中，应尽量封装在 `push_kit_ios` 内。

---

## 八、Android 实现要求

Android 端要求：

- **不能使用 Flutter 的 `firebase_messaging`**
- 使用 **Android 原生 Firebase Messaging SDK**
- 提供 `FirebaseMessagingService`
- 支持：
  - `onNewToken`
  - `onMessageReceived`
  - 通知点击回传 Flutter
- 必须提供 **Google Play services 检测**
- 必须提供 **Android 设备厂商信息获取**
- 需要获取：
  - `manufacturer`
  - `brand`
  - `model`

### Android 中国大陆兼容要求

必须明确处理以下两类场景：

#### 场景 A：无 GMS
要求：
- 不初始化 FCM 主流程
- 不阻塞 app 启动
- `isSupported()` 返回明确状态，例如 `unsupportedNoGms`

#### 场景 B：有 GMS，但由于中国大陆或受限网络环境无法正常使用 FCM
要求：
- 不能仅凭 `gmsAvailable == true` 就判定 FCM 可用
- 必须把 FCM 初始化 / token 获取设计成：
  - 异步
  - 可超时
  - 可失败
  - 不阻塞启动
- 如果在合理时间内无法完成 FCM 初始化或 token 获取，应返回或标记为：
  - `degradedNetworkUnavailable`
  - 或语义等价状态

### Android provider 架构要求

请设计 provider 抽象层，例如：

- `PushProvider`
- `FcmPushProvider`
- `HuaweiPushProvider`
- `XiaomiPushProvider`
- `OppoPushProvider`
- `VivoPushProvider`

当前阶段可以只真正实现 `FcmPushProvider`，其他 provider 可以先保留空壳 / stub / TODO 结构，但架构必须合理，便于后续扩展。

---

## 九、Flutter 与原生通信

优先考虑：

- 若合适，使用 **Pigeon**

如果当前阶段更适合先用：

- `MethodChannel`
- `EventChannel`

也可以，但要求：

- 结构清晰
- 类型尽量稳定
- 方法命名清晰
- 后续容易迁移到 Pigeon

---

## 十、实现范围

请完成以下内容：

### A. `push_kit_platform_interface`
实现：
- 平台接口抽象类
- 默认空实现 / stub
- 数据模型
- stream 定义
- 错误类型定义
- `PushSupportStatus`
- `PushPlatformInfo`
- `PushCapability`

### B. `push_kit`
实现：
- 对外导出 API
- 统一 facade 类，例如 `PushKit`
- 平台实例注册和访问逻辑

### C. `push_kit_android`
实现：
- Flutter plugin Android package
- Android 原生代码
- Google Play services 检查
- FCM token 获取与刷新
- 前台消息桥接
- 点击通知桥接
- Android 厂商/品牌/型号信息获取
- Dart 侧平台实现类
- provider 抽象层，为厂商推送扩展预留结构
- FCM 非阻塞初始化
- 有 GMS 但网络不可达时的优雅降级

### D. `push_kit_ios`
实现：
- Flutter plugin iOS package
- Swift 原生代码
- APNs token 获取
- 权限申请
- 前台通知处理
- 点击通知桥接
- Dart 侧平台实现类

### E. 示例 app 接入
在 `apps/cdessert_app` 中给出最小接入示例，至少包括：

- 初始化
- 权限申请
- token 获取
- 获取平台能力信息
- 监听消息
- 监听通知点击

并展示以下行为：

- 有 GMS 且 FCM 正常 → 使用 FCM
- 无 GMS → 优雅降级
- 有 GMS 但 FCM 初始化失败 / token 超时 → 标记为退化状态并优雅降级

---

## 十一、Gradle / workspace / plugin 骨架要求

请顺手检查并修复以下问题：

1. monorepo workspace 配置是否正确
2. 各 package `pubspec.yaml` 是否正确
3. `resolution: workspace` 是否正确配置
4. Flutter plugin 骨架是否完整
5. `push_kit_android/android/build.gradle.kts`、`settings.gradle(.kts)` 是否能正确解析 Android Gradle Plugin
6. Android / iOS plugin 目录结构是否符合 Flutter plugin 规范

如果当前包骨架不完整，请直接修复到**可编译、可被 IDE 正确识别**。

---

## 十二、代码质量要求

请遵循以下要求：

1. 不要引入 `firebase_messaging` Flutter 插件
2. Android 原生依赖可以使用 Firebase Android SDK
3. iOS 不能引入 Firebase 相关依赖
4. 所有对外 API 命名要清晰、可维护
5. 补充必要注释
6. 保证空安全和类型安全
7. 处理常见异常场景
8. 让代码能作为后续多 app 复用的基础设施
9. 不要假设所有 Android 设备都能使用 FCM
10. 必须把中国大陆 Android 无 GMS、以及有 GMS 但 FCM 网络不可达，这两类场景都视为一等公民场景

---

## 十三、输出要求

请按下面顺序工作：

1. 先分析当前 monorepo 中各 package 的现状和缺失项
2. 给出计划修改/新增的文件列表
3. 明确说明以下场景如何处理：
   - iOS APNs
   - Android 无 GMS
   - Android 有 GMS 且 FCM 可用
   - Android 有 GMS 但 FCM 初始化失败 / token 获取失败 / 网络不可达
4. 然后开始逐步实现
5. 每完成一个 package，简要说明实现内容
6. 如果发现当前 Gradle / workspace / plugin 骨架有问题，请顺手修复
7. 最后给出：
   - 关键设计说明
   - 接入方式
   - 当前已覆盖场景说明
   - Android 中国大陆设备的行为说明
   - 后续接入华为 / 小米 / OPPO / vivo 的扩展建议

---

## 十四、优先级

优先完成：

1. 可编译的 package 骨架
2. 统一 Dart API
3. Android 的 GMS 检测与 FCM 非阻塞初始化
4. iOS APNs 原生实现
5. Android 厂商/能力信息获取
6. 示例 app 接入

若时间有限，先保证最小闭环可运行。

---

## 十五、额外要求

如果你发现当前自己实现 federated plugin 过重，也可以做一个务实版本：

- `push_kit_platform_interface`
- `push_kit`
- `push_kit_android`
- `push_kit_ios`

但无论如何要保证：
- API 边界清晰
- 主 app 不直接依赖平台实现
- 后续可以平滑扩展厂商推送

---

# 更短的附加说明

如果你已经发过一次提示词，只想补一段，可以再补这一段：

```text
补充关键要求：

必须明确处理 Android 在中国大陆的两类场景：
1. 无 GMS
2. 有 GMS，但由于中国大陆或受限网络环境无法正常访问 Google/Firebase，导致 FCM 初始化失败、token 获取失败或消息不可靠

要求：
- Android 推送支持状态不能只看 `gmsAvailable`
- FCM 初始化必须是异步、可超时、可失败、不阻塞 app 启动
- `PushSupportStatus` 必须能表达：
  - `unsupportedNoGms`
  - `degradedNetworkUnavailable`
- 必须提供 Android 设备品牌/厂商/型号信息获取
- 必须设计 provider 抽象层，为 Huawei/Xiaomi/OPPO/vivo 预留扩展结构
- 示例 app 必须展示有 GMS 成功、无 GMS 降级、有 GMS 但 FCM 不可达降级这三种情况
```
