import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'push_kit_method_channel.dart';

abstract class PushKitPlatform extends PlatformInterface {
  /// Constructs a PushKitPlatform.
  PushKitPlatform() : super(token: _token);

  static final Object _token = Object();

  static PushKitPlatform _instance = MethodChannelPushKit();

  /// The default instance of [PushKitPlatform] to use.
  ///
  /// Defaults to [MethodChannelPushKit].
  static PushKitPlatform get instance => _instance;

  /// Platform-specific implementations should set this with their own
  /// platform-specific class that extends [PushKitPlatform] when
  /// they register themselves.
  static set instance(PushKitPlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  Future<String?> getPlatformVersion() {
    throw UnimplementedError('platformVersion() has not been implemented.');
  }
}
