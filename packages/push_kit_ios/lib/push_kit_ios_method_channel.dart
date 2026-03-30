import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'push_kit_ios_platform_interface.dart';

/// An implementation of [PushKitIosPlatform] that uses method channels.
class MethodChannelPushKitIos extends PushKitIosPlatform {
  /// The method channel used to interact with the native platform.
  @visibleForTesting
  final methodChannel = const MethodChannel('push_kit_ios');

  @override
  Future<String?> getPlatformVersion() async {
    final version = await methodChannel.invokeMethod<String>(
      'getPlatformVersion',
    );
    return version;
  }
}
