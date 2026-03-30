import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'push_kit_platform_interface.dart';

/// An implementation of [PushKitPlatform] that uses method channels.
class MethodChannelPushKit extends PushKitPlatform {
  /// The method channel used to interact with the native platform.
  @visibleForTesting
  final methodChannel = const MethodChannel('push_kit');

  @override
  Future<String?> getPlatformVersion() async {
    final version = await methodChannel.invokeMethod<String>(
      'getPlatformVersion',
    );
    return version;
  }
}
