import 'package:dio/dio.dart';

class PushBackendConfig {
  PushBackendConfig({required this.baseUrl, required this.appId});

  factory PushBackendConfig.fromEnvironment({
    required String fallbackAppId,
    String defaultBaseUrl = '',
  }) {
    const String envBaseUrl = String.fromEnvironment('PUSH_SERVICE_BASE_URL');
    const String envAppId = String.fromEnvironment('PUSH_SERVICE_APP_ID');

    return PushBackendConfig(
      baseUrl: envBaseUrl.isNotEmpty ? envBaseUrl : defaultBaseUrl,
      appId: envAppId.isNotEmpty ? envAppId : fallbackAppId,
    );
  }

  final String baseUrl;
  final String appId;

  String resolveUrl(String path) {
    final String normalizedBaseUrl = baseUrl.trim();
    if (normalizedBaseUrl.isEmpty) {
      throw const PushBackendClientException(
        message: 'Push backend base URL is empty.',
        code: 'missing_base_url',
      );
    }

    final String trimmedBase = normalizedBaseUrl.endsWith('/')
        ? normalizedBaseUrl.substring(0, normalizedBaseUrl.length - 1)
        : normalizedBaseUrl;
    return '$trimmedBase$path';
  }
}

class PushBackendClient {
  PushBackendClient({required this.config, Dio? dio})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 20),
              headers: const <String, String>{
                'Accept': 'application/json',
                'Content-Type': 'application/json',
              },
            ),
          );

  static const String upsertInstallationPath = '/v1/push/installations/upsert';
  static const String syncInstallationStatusPath =
      '/v1/push/installations/status';
  static const String deactivateInstallationPath =
      '/v1/push/installations/deactivate';
  static const String deliveredEventPath = '/v1/push/events/delivered';
  static const String openEventPath = '/v1/push/events/open';

  final PushBackendConfig config;
  final Dio _dio;

  Future<Map<String, dynamic>> post(
    String path,
    Map<String, Object?> payload,
  ) async {
    final String url = config.resolveUrl(path);
    try {
      final Response<dynamic> response = await _dio.post<dynamic>(
        url,
        data: payload,
      );
      final Map<String, dynamic> body = _normalizeResponseBody(response.data);
      final Object? code = body['code'];
      if (response.statusCode != 200 || code != 0) {
        throw PushBackendClientException(
          message:
              body['message']?.toString() ?? 'Push backend request failed.',
          code: code?.toString(),
          details: body,
        );
      }
      return body;
    } on PushBackendClientException {
      rethrow;
    } on DioException catch (error) {
      throw PushBackendClientException(
        message: error.message ?? 'Push backend request failed.',
        code: error.response?.statusCode?.toString(),
        details: error.response?.data,
      );
    }
  }

  Map<String, dynamic> _normalizeResponseBody(dynamic data) {
    if (data is Map<String, dynamic>) {
      return data;
    }
    if (data is Map) {
      return data.map<String, dynamic>(
        (dynamic key, dynamic value) =>
            MapEntry(key.toString(), value as dynamic),
      );
    }
    return <String, dynamic>{};
  }
}

class PushBackendClientException implements Exception {
  const PushBackendClientException({
    required this.message,
    this.code,
    this.details,
  });

  final String message;
  final String? code;
  final Object? details;

  @override
  String toString() {
    return 'PushBackendClientException(code: $code, message: $message, '
        'details: $details)';
  }
}
