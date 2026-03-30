import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'push_kit_ios_method_channel.dart';

abstract class PushKitIosPlatform extends PlatformInterface {
  /// Constructs a PushKitIosPlatform.
  PushKitIosPlatform() : super(token: _token);

  static final Object _token = Object();

  static PushKitIosPlatform _instance = MethodChannelPushKitIos();

  /// The default instance of [PushKitIosPlatform] to use.
  ///
  /// Defaults to [MethodChannelPushKitIos].
  static PushKitIosPlatform get instance => _instance;

  /// Platform-specific implementations should set this with their own
  /// platform-specific class that extends [PushKitIosPlatform] when
  /// they register themselves.
  static set instance(PushKitIosPlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  Future<String?> getPlatformVersion() {
    throw UnimplementedError('platformVersion() has not been implemented.');
  }
}
