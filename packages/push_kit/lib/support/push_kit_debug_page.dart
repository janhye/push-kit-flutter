import 'package:flutter/material.dart';
import 'package:push_kit/push_kit.dart';

import 'push_kit_support_service.dart';

class PushKitDebugPage extends StatefulWidget {
  const PushKitDebugPage({
    required this.service,
    this.title = 'Push Debug',
    this.autoStartOnInit = true,
    this.showSensitiveValues = false,
    super.key,
  });

  final PushKitSupportService service;
  final String title;
  final bool autoStartOnInit;
  final bool showSensitiveValues;

  @override
  State<PushKitDebugPage> createState() => _PushKitDebugPageState();
}

class _PushKitDebugPageState extends State<PushKitDebugPage> {
  PushKitSupportService get _service => widget.service;

  @override
  void initState() {
    super.initState();
    if (widget.autoStartOnInit) {
      _service.start();
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _service,
      builder: (BuildContext context, Widget? child) {
        final PushPlatformInfo? info = _service.platformInfo;
        final PushTokenResult? token = _service.tokenResult;
        return Scaffold(
          appBar: AppBar(title: Text(widget.title)),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: <Widget>[
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: <Widget>[
                  FilledButton.tonal(
                    onPressed: _service.start,
                    child: const Text('Start'),
                  ),
                  FilledButton(
                    onPressed: _service.isInitializing
                        ? null
                        : _service.initialize,
                    child: const Text('Init'),
                  ),
                  FilledButton.tonal(
                    onPressed: _service.requestPermission,
                    child: const Text('Request Permission'),
                  ),
                  FilledButton.tonal(
                    onPressed: _service.fetchToken,
                    child: const Text('Get Token'),
                  ),
                  FilledButton.tonal(
                    onPressed: _service.refreshPlatformInfo,
                    child: const Text('Refresh Info'),
                  ),
                  FilledButton.tonal(
                    onPressed: _service.isSyncing
                        ? null
                        : () => _service.syncRegistration(),
                    child: const Text('Sync Registration'),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              _InfoCard(
                title: 'Current State',
                lines: <String>[
                  'initializing: ${_service.isInitializing}',
                  'syncing: ${_service.isSyncing}',
                  'backendConfigReady: ${_service.isBackendConfigReady}',
                  'tenantId: ${_displayValue(_service.tenantId)}',
                  'appId: ${_displayValue(_service.appId)}',
                  'baseUrl: ${_displayValue(_service.pushBaseUrl)}',
                  'installationId: ${_displayValue(_service.installationId)}',
                  'installationStatus: ${_service.installationStatus}',
                  'permission: ${_service.permissionStatus.name}',
                  'support: ${info?.supportStatus.name ?? 'unknown'}',
                  'platform: ${info?.platform.name ?? 'unknown'}',
                  'activeProvider: ${info?.activeProvider ?? 'none'}',
                  'appVersion: ${_displayValue(info?.appVersion)}',
                  'buildNumber: ${_displayValue(info?.buildNumber)}',
                  if (info?.platform == PushPlatform.ios)
                    'apnsEnvironment: ${info?.apnsEnvironment?.name ?? 'unknown'}',
                  'manufacturer: ${info?.manufacturer ?? 'unknown'}',
                  'brand: ${info?.brand ?? 'unknown'}',
                  'model: ${info?.model ?? 'unknown'}',
                  'gmsAvailable: ${info?.gmsAvailable ?? false}',
                  'fcmSupported: ${info?.fcmSupported ?? false}',
                  'fcmInitialized: ${info?.fcmInitialized ?? false}',
                  'fcmTokenAvailable: ${info?.fcmTokenAvailable ?? false}',
                  'networkDegraded: ${info?.networkDegraded ?? false}',
                  'lastSyncAction: ${_service.lastSyncAction ?? 'n/a'}',
                  'lastSyncAt: ${_service.lastSyncedAt?.toIso8601String() ?? 'n/a'}',
                ],
              ),
              const SizedBox(height: 16),
              _InfoCard(
                title: 'Provider Candidates',
                lines:
                    info?.providerCandidates
                        .map(
                          (PushCapability capability) =>
                              '${capability.provider}: available=${capability.available}, active=${capability.active}, reason=${capability.reason ?? '-'}',
                        )
                        .toList() ??
                    const <String>['No provider data yet.'],
              ),
              const SizedBox(height: 16),
              _InfoCard(
                title: 'Token',
                lines: <String>[
                  'provider: ${token?.provider ?? 'none'}',
                  if (token?.provider == 'apns')
                    'tokenEnvironment: ${token?.apnsEnvironment?.name ?? 'unknown'}',
                  'status: ${token?.supportStatus.name ?? 'unknown'}',
                  'available: ${token?.available ?? false}',
                  'token: ${_displaySensitiveValue(token?.token)}',
                  'errorCode: ${token?.errorCode ?? 'n/a'}',
                  'errorMessage: ${token?.errorMessage ?? 'n/a'}',
                ],
              ),
              const SizedBox(height: 16),
              _InfoCard(
                title: 'Last Error',
                lines: <String>[
                  'code: ${_service.lastError?.code ?? 'n/a'}',
                  'message: ${_service.lastError?.message ?? 'n/a'}',
                  'supportStatus: ${_service.lastError?.supportStatus?.name ?? 'n/a'}',
                ],
              ),
              const SizedBox(height: 16),
              _InfoCard(
                title: 'Event Log',
                lines: _service.eventLog.isEmpty
                    ? const <String>['No events yet.']
                    : _service.eventLog,
              ),
            ],
          ),
        );
      },
    );
  }

  String _displayValue(String? value) {
    final String normalized = value?.trim() ?? '';
    return normalized.isEmpty ? 'n/a' : normalized;
  }

  String _displaySensitiveValue(String? value) {
    final String normalized = value?.trim() ?? '';
    if (normalized.isEmpty) {
      return 'n/a';
    }
    if (widget.showSensitiveValues) {
      return normalized;
    }
    return _maskValue(normalized);
  }

  String _maskValue(String value) {
    if (value.length <= 8) {
      final int visibleCount = value.length < 2 ? value.length : 2;
      return '${value.substring(0, visibleCount)}***';
    }
    return '${value.substring(0, 4)}***${value.substring(value.length - 4)}';
  }
}

class _InfoCard extends StatelessWidget {
  const _InfoCard({required this.title, required this.lines});

  final String title;
  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 12),
            for (final String line in lines) ...<Widget>[
              SelectableText(line),
              const SizedBox(height: 8),
            ],
          ],
        ),
      ),
    );
  }
}
