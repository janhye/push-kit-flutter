import 'dart:async';

import 'package:flutter/services.dart';
import 'package:push_kit_platform_interface/push_kit_platform_interface.dart';

export 'package:push_kit_platform_interface/push_kit_platform_interface.dart';

class PushKitAndroidPlugin extends PushKitPlatform {
  PushKitAndroidPlugin({
    MethodChannel? methodChannel,
    EventChannel? messageChannel,
    EventChannel? notificationTapChannel,
    EventChannel? tokenRefreshChannel,
    EventChannel? errorChannel,
  }) : _methodChannel =
           methodChannel ?? const MethodChannel(PushKitChannels.method),
       _messageChannel =
           messageChannel ?? const EventChannel(PushKitChannels.messageEvents),
       _notificationTapChannel =
           notificationTapChannel ??
           const EventChannel(PushKitChannels.notificationTapEvents),
       _tokenRefreshChannel =
           tokenRefreshChannel ??
           const EventChannel(PushKitChannels.tokenRefreshEvents),
       _errorChannel =
           errorChannel ?? const EventChannel(PushKitChannels.errorEvents);

  final MethodChannel _methodChannel;
  final EventChannel _messageChannel;
  final EventChannel _notificationTapChannel;
  final EventChannel _tokenRefreshChannel;
  final EventChannel _errorChannel;

  Stream<PushMessage>? _messageStream;
  Stream<PushTapEvent>? _notificationTapStream;
  Stream<PushTokenResult>? _tokenRefreshStream;
  Stream<PushKitException>? _errorStream;

  static void registerWith() {
    PushKitPlatform.instance = PushKitAndroidPlugin();
  }

  @override
  Future<PushPlatformInfo> init() async {
    final Map<Object?, Object?> result = await _invokeMapMethod('init');
    return PushPlatformInfo.fromMap(result);
  }

  @override
  Future<PushSupportStatus> isSupported() async {
    final String? name = await _invokeMethod<String>('isSupported');
    return enumByNameOrNull(PushSupportStatus.values, name) ??
        PushSupportStatus.unavailable;
  }

  @override
  Future<PushPermissionStatus> requestPermission() async {
    final String? name = await _invokeMethod<String>('requestPermission');
    return enumByNameOrNull(PushPermissionStatus.values, name) ??
        PushPermissionStatus.notDetermined;
  }

  @override
  Future<PushTokenResult> getToken() async {
    final Map<Object?, Object?> result = await _invokeMapMethod('getToken');
    return PushTokenResult.fromMap(result);
  }

  @override
  Future<PushPlatformInfo> getPlatformInfo() async {
    final Map<Object?, Object?> result = await _invokeMapMethod(
      'getPlatformInfo',
    );
    return PushPlatformInfo.fromMap(result);
  }

  @override
  Stream<PushMessage> get onMessage {
    return _messageStream ??= _messageChannel
        .receiveBroadcastStream()
        .map(
          (dynamic event) =>
              PushMessage.fromMap(Map<Object?, Object?>.from(event as Map)),
        )
        .asBroadcastStream();
  }

  @override
  Stream<PushTapEvent> get onNotificationTap {
    return _notificationTapStream ??= _notificationTapChannel
        .receiveBroadcastStream()
        .map(
          (dynamic event) =>
              PushTapEvent.fromMap(Map<Object?, Object?>.from(event as Map)),
        )
        .asBroadcastStream();
  }

  @override
  Stream<PushTokenResult> get onTokenRefresh {
    return _tokenRefreshStream ??= _tokenRefreshChannel
        .receiveBroadcastStream()
        .map(
          (dynamic event) =>
              PushTokenResult.fromMap(Map<Object?, Object?>.from(event as Map)),
        )
        .asBroadcastStream();
  }

  @override
  Stream<PushKitException> get onError {
    return _errorStream ??= _errorChannel
        .receiveBroadcastStream()
        .map(
          (dynamic event) => PushKitException.fromMap(
            Map<Object?, Object?>.from(event as Map),
          ),
        )
        .asBroadcastStream();
  }

  Future<T?> _invokeMethod<T>(String method, [Object? arguments]) async {
    try {
      return await _methodChannel.invokeMethod<T>(method, arguments);
    } on PlatformException catch (error) {
      throw _mapPlatformException(error);
    }
  }

  Future<Map<Object?, Object?>> _invokeMapMethod(
    String method, [
    Object? arguments,
  ]) async {
    final Map<Object?, Object?>? result = await _invokeMethod(
      method,
      arguments,
    );
    return result ?? const <Object?, Object?>{};
  }

  PushKitException _mapPlatformException(PlatformException error) {
    if (error.details case final Map<Object?, Object?> details) {
      return PushKitException.fromMap(details);
    }
    return PushKitException(
      code: error.code,
      message: error.message ?? 'Android push bridge failed.',
      details: error.details,
    );
  }
}
