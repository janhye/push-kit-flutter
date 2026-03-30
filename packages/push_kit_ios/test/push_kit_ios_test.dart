import 'package:flutter_test/flutter_test.dart';
import 'package:push_kit_ios/push_kit_ios.dart';
import 'package:push_kit_ios/push_kit_ios_platform_interface.dart';
import 'package:push_kit_ios/push_kit_ios_method_channel.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class MockPushKitIosPlatform
    with MockPlatformInterfaceMixin
    implements PushKitIosPlatform {
  @override
  Future<String?> getPlatformVersion() => Future.value('42');
}

void main() {
  final PushKitIosPlatform initialPlatform = PushKitIosPlatform.instance;

  test('$MethodChannelPushKitIos is the default instance', () {
    expect(initialPlatform, isInstanceOf<MethodChannelPushKitIos>());
  });

  test('getPlatformVersion', () async {
    PushKitIos pushKitIosPlugin = PushKitIos();
    MockPushKitIosPlatform fakePlatform = MockPushKitIosPlatform();
    PushKitIosPlatform.instance = fakePlatform;

    expect(await pushKitIosPlugin.getPlatformVersion(), '42');
  });
}
