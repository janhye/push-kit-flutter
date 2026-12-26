# push_kit_testing

用于 Flutter 宿主测试，模拟设备、存储和 push-kit-server 条件写入。仅放入 `dev_dependencies`。与 `push_kit` 使用同一个 Git URL 和同一个 ref，路径改为 `packages/push_kit_testing`。一个测试内安装一次，重新绑定会沿用同一设备的记录。

```dart
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:push_kit/push_kit.dart';
import 'package:push_kit_testing/push_kit_testing.dart';

void main() {
  test('logout', () async {
    final device = await PushFixture.install();
    final auth = ValueNotifier<PushSession>(const PushSession.user('a'));
    final push = PushKit.bind(
      session: auth,
      resolve: device.resolve,
      backendClient: device.client,
    );
    addTearDown(push.dispose);
    await push.ready;
    expect(device.owner, 'a');
    auth.value = const PushSession.signedOut();
    await push.ready;
    expect(device.owner, isNull);
    expect(push.hasPendingLogout, isFalse);
  });
}
```

使用 `legacy` 预置旧偏好，`provider: 'fcm'` 模拟 Android。用 `offline`、`loseNextReply`、`intercept` 模拟失败、丢失回执或延迟。向 `messages`、`taps`、`refresh` 发送事件。工具使用测试存储和模拟网络，测试期间会接管 Flutter 的平台通道。请在隔离的 Flutter 测试中使用。真机覆盖安装与实际服务端联调仍需单独验证。

[回归示例](test/fixture_test.dart)
