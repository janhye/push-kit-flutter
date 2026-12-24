typedef PushPayload = Map<String, Object?>;

enum PushPlatform { android, ios, unknown }

/// APNs routing environment of the signed iOS app.
enum PushApnsEnvironment { sandbox, production }

enum PushPermissionStatus {
  notDetermined,
  denied,
  authorized,
  provisional,
  unsupported,
}

enum PushSupportStatus {
  supported,
  unsupportedNoGms,
  degradedNetworkUnavailable,
  unsupportedNoPushProvider,
  permissionDenied,
  notInitialized,
  unavailable,
  unsupportedPlatform,
}

T? enumByNameOrNull<T extends Enum>(List<T> values, Object? raw) {
  final String? name = raw?.toString();
  if (name == null || name.isEmpty) {
    return null;
  }
  for (final T value in values) {
    if (value.name == name) {
      return value;
    }
  }
  return null;
}

DateTime? _dateTimeFromEpoch(Object? raw) {
  if (raw == null) {
    return null;
  }
  final int? millis = switch (raw) {
    int value => value,
    num value => value.toInt(),
    String value => int.tryParse(value),
    _ => null,
  };
  if (millis == null) {
    return null;
  }
  return DateTime.fromMillisecondsSinceEpoch(millis, isUtc: true).toLocal();
}

int? _dateTimeToEpoch(DateTime? value) {
  return value?.toUtc().millisecondsSinceEpoch;
}

Map<String, String> _stringMapFromRaw(Object? raw) {
  if (raw is! Map) {
    return const <String, String>{};
  }
  return raw.map<String, String>((Object? key, Object? value) {
    return MapEntry(key.toString(), value?.toString() ?? '');
  });
}

PushPayload _payloadFromRaw(Object? raw) {
  if (raw is! Map) {
    return const <String, Object?>{};
  }
  return raw.map<String, Object?>((Object? key, Object? value) {
    return MapEntry(key.toString(), value);
  });
}

class PushCapability {
  const PushCapability({
    required this.provider,
    required this.available,
    this.active = false,
    this.reason,
    this.requiresGms = false,
    this.requiresNetwork = false,
  });

  factory PushCapability.fromMap(Map<Object?, Object?> map) {
    return PushCapability(
      provider: (map['provider'] ?? 'unknown').toString(),
      available: map['available'] == true,
      active: map['active'] == true,
      reason: map['reason']?.toString(),
      requiresGms: map['requiresGms'] == true,
      requiresNetwork: map['requiresNetwork'] == true,
    );
  }

  final String provider;
  final bool available;
  final bool active;
  final String? reason;
  final bool requiresGms;
  final bool requiresNetwork;

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'provider': provider,
      'available': available,
      'active': active,
      'reason': reason,
      'requiresGms': requiresGms,
      'requiresNetwork': requiresNetwork,
    };
  }
}

class PushNotification {
  const PushNotification({this.title, this.body, this.imageUrl});

  factory PushNotification.fromMap(Map<Object?, Object?> map) {
    return PushNotification(
      title: map['title']?.toString(),
      body: map['body']?.toString(),
      imageUrl: map['imageUrl']?.toString(),
    );
  }

  final String? title;
  final String? body;
  final String? imageUrl;

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'title': title,
      'body': body,
      'imageUrl': imageUrl,
    };
  }
}

class PushMessage {
  const PushMessage({
    this.id,
    this.from,
    this.collapseKey,
    this.sentTime,
    this.data = const <String, String>{},
    this.notification,
    this.provider,
    this.rawPayload = const <String, Object?>{},
    this.wasForeground = false,
  });

  factory PushMessage.fromMap(Map<Object?, Object?> map) {
    final Object? notificationRaw = map['notification'];
    return PushMessage(
      id: map['id']?.toString(),
      from: map['from']?.toString(),
      collapseKey: map['collapseKey']?.toString(),
      sentTime: _dateTimeFromEpoch(map['sentTime']),
      data: _stringMapFromRaw(map['data']),
      notification: notificationRaw is Map
          ? PushNotification.fromMap(notificationRaw)
          : null,
      provider: map['provider']?.toString(),
      rawPayload: _payloadFromRaw(map['rawPayload']),
      wasForeground: map['wasForeground'] == true,
    );
  }

  final String? id;
  final String? from;
  final String? collapseKey;
  final DateTime? sentTime;
  final Map<String, String> data;
  final PushNotification? notification;
  final String? provider;
  final PushPayload rawPayload;
  final bool wasForeground;

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'id': id,
      'from': from,
      'collapseKey': collapseKey,
      'sentTime': _dateTimeToEpoch(sentTime),
      'data': data,
      'notification': notification?.toMap(),
      'provider': provider,
      'rawPayload': rawPayload,
      'wasForeground': wasForeground,
    };
  }
}

class PushTapEvent {
  const PushTapEvent({
    required this.message,
    this.actionIdentifier,
    this.launchedFromTerminated = false,
    this.rawPayload = const <String, Object?>{},
  });

  factory PushTapEvent.fromMap(Map<Object?, Object?> map) {
    final Object? messageRaw = map['message'];
    return PushTapEvent(
      message: messageRaw is Map
          ? PushMessage.fromMap(messageRaw)
          : const PushMessage(),
      actionIdentifier: map['actionIdentifier']?.toString(),
      launchedFromTerminated: map['launchedFromTerminated'] == true,
      rawPayload: _payloadFromRaw(map['rawPayload']),
    );
  }

  final PushMessage message;
  final String? actionIdentifier;
  final bool launchedFromTerminated;
  final PushPayload rawPayload;

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'message': message.toMap(),
      'actionIdentifier': actionIdentifier,
      'launchedFromTerminated': launchedFromTerminated,
      'rawPayload': rawPayload,
    };
  }
}

class PushTokenResult {
  const PushTokenResult({
    this.token,
    this.provider,
    this.apnsEnvironment,
    required this.supportStatus,
    required this.available,
    this.lastUpdatedAt,
    this.errorCode,
    this.errorMessage,
  });

  factory PushTokenResult.fromMap(Map<Object?, Object?> map) {
    return PushTokenResult(
      token: map['token']?.toString(),
      provider: map['provider']?.toString(),
      apnsEnvironment: enumByNameOrNull(
        PushApnsEnvironment.values,
        map['apnsEnvironment'],
      ),
      supportStatus:
          enumByNameOrNull(PushSupportStatus.values, map['supportStatus']) ??
          PushSupportStatus.unavailable,
      available: map['available'] == true,
      lastUpdatedAt: _dateTimeFromEpoch(map['lastUpdatedAt']),
      errorCode: map['errorCode']?.toString(),
      errorMessage: map['errorMessage']?.toString(),
    );
  }

  final String? token;
  final String? provider;
  final PushApnsEnvironment? apnsEnvironment;
  final PushSupportStatus supportStatus;
  final bool available;
  final DateTime? lastUpdatedAt;
  final String? errorCode;
  final String? errorMessage;

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'token': token,
      'provider': provider,
      if (apnsEnvironment != null) 'apnsEnvironment': apnsEnvironment!.name,
      'supportStatus': supportStatus.name,
      'available': available,
      'lastUpdatedAt': _dateTimeToEpoch(lastUpdatedAt),
      'errorCode': errorCode,
      'errorMessage': errorMessage,
    };
  }
}

class PushPlatformInfo {
  const PushPlatformInfo({
    required this.platform,
    required this.manufacturer,
    required this.brand,
    required this.model,
    required this.gmsAvailable,
    required this.fcmSupported,
    required this.fcmInitialized,
    required this.fcmTokenAvailable,
    required this.networkDegraded,
    required this.providerCandidates,
    this.apnsEnvironment,
    this.appVersion,
    this.buildNumber,
    required this.supportStatus,
    required this.permissionStatus,
    this.activeProvider,
  });

  factory PushPlatformInfo.fromMap(Map<Object?, Object?> map) {
    final Object? providerCandidatesRaw = map['providerCandidates'];
    return PushPlatformInfo(
      platform:
          enumByNameOrNull(PushPlatform.values, map['platform']) ??
          PushPlatform.unknown,
      manufacturer: (map['manufacturer'] ?? 'unknown').toString(),
      brand: (map['brand'] ?? 'unknown').toString(),
      model: (map['model'] ?? 'unknown').toString(),
      gmsAvailable: map['gmsAvailable'] == true,
      fcmSupported: map['fcmSupported'] == true,
      fcmInitialized: map['fcmInitialized'] == true,
      fcmTokenAvailable: map['fcmTokenAvailable'] == true,
      networkDegraded: map['networkDegraded'] == true,
      providerCandidates: providerCandidatesRaw is List
          ? providerCandidatesRaw
                .whereType<Map>()
                .map(PushCapability.fromMap)
                .toList(growable: false)
          : const <PushCapability>[],
      apnsEnvironment: enumByNameOrNull(
        PushApnsEnvironment.values,
        map['apnsEnvironment'],
      ),
      appVersion: map['appVersion']?.toString(),
      buildNumber: map['buildNumber']?.toString(),
      supportStatus:
          enumByNameOrNull(PushSupportStatus.values, map['supportStatus']) ??
          PushSupportStatus.notInitialized,
      permissionStatus:
          enumByNameOrNull(
            PushPermissionStatus.values,
            map['permissionStatus'],
          ) ??
          PushPermissionStatus.notDetermined,
      activeProvider: map['activeProvider']?.toString(),
    );
  }

  final PushPlatform platform;
  final String manufacturer;
  final String brand;
  final String model;
  final bool gmsAvailable;
  final bool fcmSupported;
  final bool fcmInitialized;
  final bool fcmTokenAvailable;
  final bool networkDegraded;
  final List<PushCapability> providerCandidates;
  final PushApnsEnvironment? apnsEnvironment;
  final String? appVersion;
  final String? buildNumber;
  final PushSupportStatus supportStatus;
  final PushPermissionStatus permissionStatus;
  final String? activeProvider;

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'platform': platform.name,
      'manufacturer': manufacturer,
      'brand': brand,
      'model': model,
      'gmsAvailable': gmsAvailable,
      'fcmSupported': fcmSupported,
      'fcmInitialized': fcmInitialized,
      'fcmTokenAvailable': fcmTokenAvailable,
      'networkDegraded': networkDegraded,
      'providerCandidates': providerCandidates.map((e) => e.toMap()).toList(),
      if (apnsEnvironment != null) 'apnsEnvironment': apnsEnvironment!.name,
      if (appVersion != null) 'appVersion': appVersion,
      if (buildNumber != null) 'buildNumber': buildNumber,
      'supportStatus': supportStatus.name,
      'permissionStatus': permissionStatus.name,
      'activeProvider': activeProvider,
    };
  }
}
