
import 'push_kit_android_platform_interface.dart';

class PushKitAndroid {
  Future<String?> getPlatformVersion() {
    return PushKitAndroidPlatform.instance.getPlatformVersion();
  }
}
