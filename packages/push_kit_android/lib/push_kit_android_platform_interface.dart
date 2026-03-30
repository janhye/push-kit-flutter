import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'push_kit_android_method_channel.dart';

abstract class PushKitAndroidPlatform extends PlatformInterface {
  /// Constructs a PushKitAndroidPlatform.
  PushKitAndroidPlatform() : super(token: _token);

  static final Object _token = Object();

  static PushKitAndroidPlatform _instance = MethodChannelPushKitAndroid();

  /// The default instance of [PushKitAndroidPlatform] to use.
  ///
  /// Defaults to [MethodChannelPushKitAndroid].
  static PushKitAndroidPlatform get instance => _instance;

  /// Platform-specific implementations should set this with their own
  /// platform-specific class that extends [PushKitAndroidPlatform] when
  /// they register themselves.
  static set instance(PushKitAndroidPlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  Future<String?> getPlatformVersion() {
    throw UnimplementedError('platformVersion() has not been implemented.');
  }
}
