import 'push_types.dart';

class PushKitException implements Exception {
  const PushKitException({
    required this.code,
    required this.message,
    this.details,
    this.supportStatus,
  });

  factory PushKitException.fromMap(Map<Object?, Object?> map) {
    return PushKitException(
      code: (map['code'] ?? 'unknown').toString(),
      message: (map['message'] ?? 'Unknown push error').toString(),
      details: map['details'],
      supportStatus: enumByNameOrNull(
        PushSupportStatus.values,
        map['supportStatus'],
      ),
    );
  }

  final String code;
  final String message;
  final Object? details;
  final PushSupportStatus? supportStatus;

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'code': code,
      'message': message,
      'details': details,
      'supportStatus': supportStatus?.name,
    };
  }

  @override
  String toString() {
    return 'PushKitException(code: $code, message: $message, '
        'supportStatus: ${supportStatus?.name}, details: $details)';
  }
}
