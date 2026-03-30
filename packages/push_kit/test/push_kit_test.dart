import 'package:flutter_test/flutter_test.dart';
import 'package:push_kit/push_kit.dart';
import 'package:push_kit/push_kit_platform_interface.dart';
import 'package:push_kit/push_kit_method_channel.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class MockPushKitPlatform
    with MockPlatformInterfaceMixin
    implements PushKitPlatform {
  @override
  Future<String?> getPlatformVersion() => Future.value('42');
}

void main() {
  final PushKitPlatform initialPlatform = PushKitPlatform.instance;

  test('$MethodChannelPushKit is the default instance', () {
    expect(initialPlatform, isInstanceOf<MethodChannelPushKit>());
  });

  test('getPlatformVersion', () async {
    PushKit pushKitPlugin = PushKit();
    MockPushKitPlatform fakePlatform = MockPushKitPlatform();
    PushKitPlatform.instance = fakePlatform;

    expect(await pushKitPlugin.getPlatformVersion(), '42');
  });
}
