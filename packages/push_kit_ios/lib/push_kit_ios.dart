
import 'push_kit_ios_platform_interface.dart';

class PushKitIos {
  Future<String?> getPlatformVersion() {
    return PushKitIosPlatform.instance.getPlatformVersion();
  }
}
