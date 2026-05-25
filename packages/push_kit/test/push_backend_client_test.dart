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
}
