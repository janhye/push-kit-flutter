import 'package:flutter_test/flutter_test.dart';
import 'package:push_kit_android/push_kit_android.dart';
import 'package:push_kit_android/push_kit_android_platform_interface.dart';
import 'package:push_kit_android/push_kit_android_method_channel.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class MockPushKitAndroidPlatform
    with MockPlatformInterfaceMixin
    implements PushKitAndroidPlatform {
  @override
  Future<String?> getPlatformVersion() => Future.value('42');
}

void main() {
  final PushKitAndroidPlatform initialPlatform = PushKitAndroidPlatform.instance;

  test('$MethodChannelPushKitAndroid is the default instance', () {
    expect(initialPlatform, isInstanceOf<MethodChannelPushKitAndroid>());
  });

  test('getPlatformVersion', () async {
    PushKitAndroid pushKitAndroidPlugin = PushKitAndroid();
    MockPushKitAndroidPlatform fakePlatform = MockPushKitAndroidPlatform();
    PushKitAndroidPlatform.instance = fakePlatform;

    expect(await pushKitAndroidPlugin.getPlatformVersion(), '42');
  });
}
