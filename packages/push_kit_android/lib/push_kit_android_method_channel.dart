import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'push_kit_android_platform_interface.dart';

/// An implementation of [PushKitAndroidPlatform] that uses method channels.
class MethodChannelPushKitAndroid extends PushKitAndroidPlatform {
  /// The method channel used to interact with the native platform.
  @visibleForTesting
  final methodChannel = const MethodChannel('push_kit_android');

  @override
  Future<String?> getPlatformVersion() async {
    final version = await methodChannel.invokeMethod<String>(
      'getPlatformVersion',
    );
    return version;
  }
}
