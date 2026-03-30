
import 'push_kit_platform_interface.dart';

class PushKit {
  Future<String?> getPlatformVersion() {
    return PushKitPlatform.instance.getPlatformVersion();
  }
}
