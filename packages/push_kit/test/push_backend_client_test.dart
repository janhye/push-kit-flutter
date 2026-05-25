import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:push_kit/push_kit_support.dart';

void main() {
  test('backend client posts json payload with http', () async {
    final PushBackendClient client = PushBackendClient(
      config: PushBackendConfig(
        baseUrl: 'https://push.example.com',
        tenantId: 'tenant_demo',
        appId: 'com.example.app',
        bearerTokenProvider: () => 'ingest-token',
      ),
      client: MockClient((http.Request request) async {
        expect(
          request.url.toString(),
          'https://push.example.com/v1/tenants/tenant_demo/apps/com.example.app/installations/upsert',
        );
        expect(request.method, 'POST');
        expect(request.headers['Content-Type'], 'application/json');
        expect(request.headers['Authorization'], 'Bearer ingest-token');
        expect(request.body, contains('"user_id":"u_123"'));
        return http.Response('{"code":0,"message":"ok"}', 200);
      }),
    );

    final Map<String, dynamic> result = await client.post(
      PushBackendClient.upsertInstallationPath,
      <String, Object?>{'user_id': 'u_123'},
    );

    expect(result['code'], 0);
  });

  test(
    'backend client logs request and response with redacted secrets',
    () async {
      final List<String> logs = <String>[];
      final PushBackendClient client = PushBackendClient(
        config: PushBackendConfig(
          baseUrl: 'https://push.example.com',
          tenantId: 'tenant_demo',
          appId: 'com.example.app',
          bearerTokenProvider: () => 'ingest-token-secret',
        ),
        client: MockClient((http.Request request) async {
          return http.Response('{"code":0,"message":"ok"}', 200);
        }),
        enableLogging: true,
        logger: logs.add,
      );

      await client.post(
        PushBackendClient.upsertInstallationPath,
        <String, Object?>{
          'user_id': 'u_123',
          'push_token': 'push-token-secret',
        },
      );

      expect(logs, hasLength(2));
      expect(logs.first, contains('[push_kit][http] request'));
      expect(
        logs.first,
        contains(
          'https://push.example.com/v1/tenants/tenant_demo/apps/com.example.app/installations/upsert',
        ),
      );
      expect(logs.first, contains('Bear***cret'));
      expect(logs.first, isNot(contains('ingest-token-secret')));
      expect(logs.first, contains('push***cret'));
      expect(logs.first, isNot(contains('push-token-secret')));
      expect(logs.last, contains('[push_kit][http] response'));
      expect(logs.last, contains('status: 200'));
    },
  );

  test('backend client surfaces backend errors', () async {
    final PushBackendClient client = PushBackendClient(
      config: PushBackendConfig(
        baseUrl: 'https://push.example.com',
        tenantId: 'tenant_demo',
        appId: 'com.example.app',
        bearerTokenProvider: () => 'ingest-token',
      ),
      client: MockClient((http.Request request) async {
        return http.Response('{"code":1001,"message":"bad request"}', 400);
      }),
    );

    expect(
      () => client.post(
        PushBackendClient.upsertInstallationPath,
        <String, Object?>{'user_id': 'u_123'},
      ),
      throwsA(
        isA<PushBackendClientException>()
            .having(
              (PushBackendClientException error) => error.code,
              'code',
              '1001',
            )
            .having(
              (PushBackendClientException error) => error.message,
              'message',
              'bad request',
            ),
      ),
    );
  });

  test('backend client rejects missing bearer token for scoped api', () async {
    final PushBackendClient client = PushBackendClient(
      config: PushBackendConfig(
        baseUrl: 'https://push.example.com',
        tenantId: 'tenant_demo',
        appId: 'com.example.app',
      ),
    );

    expect(
      () => client.post(
        PushBackendClient.upsertInstallationPath,
        <String, Object?>{'user_id': 'u_123'},
      ),
      throwsA(
        isA<PushBackendClientException>().having(
          (PushBackendClientException error) => error.code,
          'code',
          'missing_bearer_token',
        ),
      ),
    );
  });

  test('runtime config resolves scoped values from providers', () {
    String? baseUrl = 'https://push.example.com';
    String? tenantId = 'tenant_demo';
    String? appId = 'com.example.app';
    String? ingestToken = 'ingest-token';

    final PushBackendConfig config = PushBackendConfig.runtime(
      baseUrlProvider: () => baseUrl,
      tenantIdProvider: () => tenantId,
      appIdProvider: () => appId,
      bearerTokenProvider: () => ingestToken,
    );

    expect(config.baseUrl, 'https://push.example.com');
    expect(config.tenantId, 'tenant_demo');
    expect(config.appId, 'com.example.app');
    expect(config.isReadyForScopedRequests, isTrue);

    baseUrl = 'https://push-2.example.com';
    appId = 'com.example.next';

    expect(config.baseUrl, 'https://push-2.example.com');
    expect(config.appId, 'com.example.next');
    expect(
      config.resolveScopedUrl(PushBackendClient.upsertInstallationPath),
      'https://push-2.example.com/v1/tenants/tenant_demo/apps/com.example.next/installations/upsert',
    );
  });

  test('runtime config becomes ready after provider values arrive', () {
    String? baseUrl;
    String? tenantId;
    String? appId;
    String? ingestToken;

    final PushBackendConfig config = PushBackendConfig.runtime(
      baseUrlProvider: () => baseUrl,
      tenantIdProvider: () => tenantId,
      appIdProvider: () => appId,
      bearerTokenProvider: () => ingestToken,
    );

    expect(config.hasScopedConfig, isFalse);
    expect(config.hasBearerToken, isFalse);
    expect(config.isReadyForScopedRequests, isFalse);

    baseUrl = 'https://push.example.com';
    tenantId = 'tenant_demo';
    appId = 'com.example.app';
    ingestToken = 'ingest-token';

    expect(config.hasScopedConfig, isTrue);
    expect(config.hasBearerToken, isTrue);
    expect(config.isReadyForScopedRequests, isTrue);
  });

  test('backend client logging can be toggled by provider', () async {
    final List<String> logs = <String>[];
    bool enabled = false;
    final PushBackendClient client = PushBackendClient(
      config: PushBackendConfig(
        baseUrl: 'https://push.example.com',
        tenantId: 'tenant_demo',
        appId: 'com.example.app',
        bearerTokenProvider: () => 'ingest-token',
      ),
      client: MockClient((http.Request request) async {
        return http.Response('{"code":0,"message":"ok"}', 200);
      }),
      loggingEnabledProvider: () => enabled,
      logger: logs.add,
    );

    await client.post(
      PushBackendClient.upsertInstallationPath,
      <String, Object?>{'user_id': 'u_123'},
    );
    expect(logs, isEmpty);

    enabled = true;
    await client.post(
      PushBackendClient.upsertInstallationPath,
      <String, Object?>{'user_id': 'u_456'},
    );
    expect(logs, hasLength(2));
  });
}
