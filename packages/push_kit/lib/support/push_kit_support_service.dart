import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:push_kit/push_kit.dart';
import 'package:sp_util/sp_util.dart';

import 'push_backend_client.dart';
import 'push_kit_support_config.dart';

class PushKitSupportService extends ChangeNotifier with WidgetsBindingObserver {
  PushKitSupportService({required this.config, PushKit? pushKit})
    : _pushKit = pushKit ?? PushKit.instance,
      _backendClient = config.backendClient;

  static const String _installationStatusActive = 'active';
  static const String _installationStatusDeactivated = 'deactivated';

  static const String _storageInstallationId = 'push.installation_id';
  static const String _storageInstallationStatus = 'push.installation_status';
  static const String _storageLastSyncedToken = 'push.last_synced_token';
  static const String _storageLastSyncedUserId = 'push.last_synced_user_id';
  static const String _storageLastSyncedProvider = 'push.last_synced_provider';
  static const String _storageHasSynced = 'push.has_synced';
  static const String _storageLastSyncAt = 'push.last_sync_at';
  static const String _storageLastSyncAction = 'push.last_sync_action';
  static const String _storagePendingDeactivateReason =
      'push.pending_deactivate_reason';
  static const String _storagePendingDeactivateUserId =
      'push.pending_deactivate_user_id';
  static const String _storageCachedToken = 'push.cached_token';
  static const String _storageCachedTokenProvider =
      'push.cached_token_provider';
  static const String _storageCachedTokenSupportStatus =
      'push.cached_token_support_status';
  static const String _storageCachedTokenAvailable =
      'push.cached_token_available';
  static const String _storageCachedTokenUpdatedAt =
      'push.cached_token_updated_at';

  final PushKitSupportConfig config;
  final PushKit _pushKit;
  final PushBackendClient _backendClient;
  final List<String> _eventLog = <String>[];
  final Set<String> _handledForegroundMessageKeys = <String>{};
  final Set<String> _reportedDeliveryKeys = <String>{};
  final Set<String> _reportedOpenKeys = <String>{};

  StreamSubscription<PushMessage>? _messageSubscription;
  StreamSubscription<PushTapEvent>? _tapSubscription;
  StreamSubscription<PushTokenResult>? _tokenRefreshSubscription;
  StreamSubscription<PushKitException>? _errorSubscription;

  bool _started = false;
  bool _isInitializing = false;
  bool _isSyncing = false;
  bool _autoPermissionRequestScheduled = false;
  bool _hasAttemptedAutoPermissionRequest = false;
  Future<void> _syncQueue = Future<void>.value();
  PushPlatformInfo? _platformInfo;
  PushTokenResult? _tokenResult;
  PushPermissionStatus _permissionStatus = PushPermissionStatus.notDetermined;
  PushKitException? _lastError;
  String? _installationId;
  DateTime? _lastSyncedAt;
  String? _lastSyncAction;

  bool get isInitializing => _isInitializing;
  bool get isSyncing => _isSyncing;
  PushPlatformInfo? get platformInfo => _platformInfo;
  PushTokenResult? get tokenResult => _tokenResult;
  PushPermissionStatus get permissionStatus => _permissionStatus;
  PushKitException? get lastError => _lastError;
  String get installationId => _installationId ?? _ensureInstallationId();
  String get tenantId => _backendClient.config.tenantId;
  String get appId => _backendClient.config.appId;
  String get pushBaseUrl => _backendClient.config.baseUrl;
  bool get isBackendConfigReady =>
      _backendClient.config.isReadyForScopedRequests;
  String get installationStatus => _readInstallationStatus();
  DateTime? get lastSyncedAt => _lastSyncedAt;
  String? get lastSyncAction => _lastSyncAction;
  List<String> get eventLog => List<String>.unmodifiable(_eventLog);

  void start() {
    if (_started) {
      return;
    }
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    _installationId = _ensureInstallationId();
    _restoreLastSyncState();
    _restoreCachedTokenResult();
    _attachStreams();
    unawaited(initialize());
  }

  Future<void> initialize() async {
    _isInitializing = true;
    notifyListeners();
    try {
      await _flushPendingDeactivateIfNeeded();
      _platformInfo = await _pushKit.init();
      _permissionStatus = _platformInfo?.permissionStatus ?? _permissionStatus;
      _appendEvent(
        'init -> support=${_platformInfo?.supportStatus.name} provider=${_platformInfo?.activeProvider ?? 'none'}',
      );
      await refreshPlatformInfo();
      _scheduleAutoPermissionRequest(reason: 'init');
      await _syncInstallationState(
        forceUpsert: _hasUsableToken(_tokenResult),
        reason: 'init',
      );
      unawaited(fetchToken(syncAfterFetch: true, silent: true));
    } on PushKitException catch (error) {
      _lastError = error;
      _appendEvent('init_error -> ${error.code}: ${error.message}');
    } finally {
      _isInitializing = false;
      notifyListeners();
    }
  }

  Future<void> refreshPlatformInfo({bool syncAfterRefresh = false}) async {
    try {
      _platformInfo = await _pushKit.getPlatformInfo();
      _permissionStatus = _platformInfo?.permissionStatus ?? _permissionStatus;
      notifyListeners();
      if (syncAfterRefresh) {
        await _syncInstallationState(reason: 'platform_refresh');
      }
    } on PushKitException catch (error) {
      _lastError = error;
      _appendEvent('platform_info_error -> ${error.code}: ${error.message}');
      notifyListeners();
    }
  }

  Future<void> requestPermission() async {
    try {
      _permissionStatus = await _pushKit.requestPermission();
      _appendEvent('permission -> ${_permissionStatus.name}');
      await refreshPlatformInfo();
      await _syncInstallationState(reason: 'permission_changed');
      unawaited(fetchToken(syncAfterFetch: true, silent: true));
    } on PushKitException catch (error) {
      _lastError = error;
      _appendEvent('permission_error -> ${error.code}: ${error.message}');
      notifyListeners();
    }
  }

  Future<void> fetchToken({
    bool syncAfterFetch = true,
    bool silent = false,
  }) async {
    try {
      _updateTokenResult(await _pushKit.getToken());
      _appendEvent(
        'token -> provider=${_tokenResult?.provider ?? 'none'} status=${_tokenResult?.supportStatus.name} available=${_tokenResult?.available}',
      );
      await refreshPlatformInfo();
      notifyListeners();
      if (syncAfterFetch) {
        await _syncInstallationState(forceUpsert: true, reason: 'token_fetch');
      }
    } on PushKitException catch (error) {
      _lastError = error;
      if (!silent) {
        _appendEvent('token_error -> ${error.code}: ${error.message}');
      }
      notifyListeners();
    }
  }

  Future<void> syncRegistration({String reason = 'manual_sync'}) {
    return _syncInstallationState(forceUpsert: true, reason: reason);
  }

  Future<void> handleBackendConfigReady({
    String reason = 'backend_config_ready',
  }) async {
    if (!_started) {
      return;
    }
    await _flushPendingDeactivateIfNeeded();
    await _refreshTokenSnapshot(silent: true);
    await _syncInstallationState(
      forceUpsert: true,
      allowReactivation: true,
      reason: reason,
    );
  }

  Future<void> handleLoginStateChanged({
    String reason = 'login_state_changed',
  }) async {
    await _refreshTokenSnapshot(silent: true);
    await _syncInstallationState(
      forceUpsert: true,
      reason: reason,
      allowReactivation: true,
    );
  }

  Future<void> deactivateCurrentInstallation({String reason = 'logout'}) async {
    final String installationId = _ensureInstallationId();
    final String? userId = _currentUserId;
    final Map<String, Object?> payload = <String, Object?>{
      'installation_id': installationId,
      'user_id': userId,
      'reason': reason,
      'deactivated_at': _nowIso8601(),
    };

    _writeInstallationStatus(_installationStatusDeactivated);
    _storePendingDeactivate(reason: reason, userId: userId);
    notifyListeners();

    if (!_backendClient.config.isReadyForScopedRequests) {
      _appendEvent(
        'deactivate_deferred -> backend config incomplete reason=$reason',
      );
      return;
    }

    try {
      await _backendClient.post(
        PushBackendClient.deactivateInstallationPath,
        payload,
      );
      _appendEvent('deactivate -> reason=$reason installation=$installationId');
      _persistLastSync(action: 'deactivate:$reason');
      _clearPendingDeactivate();
    } on PushBackendClientException catch (error) {
      _appendEvent(
        'deactivate_error -> ${error.code ?? 'request_failed'}: ${error.message}',
      );
    }
  }

  void _attachStreams() {
    _messageSubscription = _pushKit.onMessage.listen((PushMessage message) {
      _appendEvent(
        'message -> id=${message.id ?? _extractMessageId(message) ?? 'n/a'} title=${message.notification?.title ?? ''}',
      );
      unawaited(_handleForegroundMessage(message));
      unawaited(_reportDelivered(message));
    });
    _tapSubscription = _pushKit.onNotificationTap.listen((PushTapEvent event) {
      _appendEvent(
        'tap -> id=${event.message.id ?? _extractMessageId(event.message) ?? 'n/a'} action=${event.actionIdentifier ?? 'default'}',
      );
      unawaited(_reportOpen(event));
    });
    _tokenRefreshSubscription = _pushKit.onTokenRefresh.listen((
      PushTokenResult token,
    ) {
      _updateTokenResult(token);
      _appendEvent(
        'token_refresh -> provider=${token.provider ?? 'none'} available=${token.available}',
      );
      notifyListeners();
      unawaited(
        _syncInstallationState(
          forceUpsert: true,
          reason: 'token_refresh_stream',
        ),
      );
    });
    _errorSubscription = _pushKit.onError.listen((PushKitException error) {
      _lastError = error;
      _appendEvent('stream_error -> ${error.code}: ${error.message}');
      notifyListeners();
    });
  }

  Future<void> _handleForegroundMessage(PushMessage message) async {
    if (!message.wasForeground) {
      return;
    }
    final PushForegroundMessageHandler? handler = config.onForegroundMessage;
    if (handler == null) {
      return;
    }
    final String messageKey =
        _extractMessageId(message) ??
        '${message.sentTime?.millisecondsSinceEpoch ?? 0}:${message.notification?.title ?? ''}:${message.notification?.body ?? ''}';
    if (!_handledForegroundMessageKeys.add(messageKey)) {
      return;
    }
    if (_handledForegroundMessageKeys.length > 100) {
      _handledForegroundMessageKeys.remove(_handledForegroundMessageKeys.first);
    }
    try {
      await handler(message);
    } catch (error) {
      _appendEvent('foreground_handler_error -> $error');
    }
  }

  Future<void> _reportDelivered(PushMessage message) async {
    if (!_backendClient.config.isReadyForScopedRequests) {
      return;
    }
    final String? messageId = _extractMessageId(message);
    final String? provider = _extractProvider(
      message.provider,
      message.rawPayload,
    );
    if (messageId == null || provider == null) {
      return;
    }
    final String dedupeKey = 'delivered:$provider:$messageId';
    if (!_reportedDeliveryKeys.add(dedupeKey)) {
      return;
    }
    try {
      await _backendClient
          .post(PushBackendClient.deliveredEventPath, <String, Object?>{
            'installation_id': _ensureInstallationId(),
            'user_id': _currentUserId,
            'provider': provider,
            'message_id': messageId,
            'delivered_at': _nowIso8601(),
            'raw_payload': message.rawPayload,
          });
      _appendEvent('delivered_reported -> provider=$provider id=$messageId');
    } on PushBackendClientException catch (error) {
      _reportedDeliveryKeys.remove(dedupeKey);
      _appendEvent(
        'delivered_error -> ${error.code ?? 'request_failed'}: ${error.message}',
      );
    }
  }

  Future<void> _reportOpen(PushTapEvent event) async {
    if (!_backendClient.config.isReadyForScopedRequests) {
      return;
    }
    final String? messageId = _extractMessageId(event.message);
    final String? provider = _extractProvider(
      event.message.provider,
      event.rawPayload.isEmpty ? event.message.rawPayload : event.rawPayload,
    );
    if (messageId == null || provider == null) {
      return;
    }
    final String dedupeKey = 'open:$provider:$messageId';
    if (!_reportedOpenKeys.add(dedupeKey)) {
      return;
    }
    try {
      await _backendClient
          .post(PushBackendClient.openEventPath, <String, Object?>{
            'installation_id': _ensureInstallationId(),
            'user_id': _currentUserId,
            'provider': provider,
            'message_id': messageId,
            'opened_at': _nowIso8601(),
            'raw_payload': event.rawPayload.isEmpty
                ? event.message.rawPayload
                : event.rawPayload,
          });
      _appendEvent('open_reported -> provider=$provider id=$messageId');
    } on PushBackendClientException catch (error) {
      _reportedOpenKeys.remove(dedupeKey);
      _appendEvent(
        'open_error -> ${error.code ?? 'request_failed'}: ${error.message}',
      );
    }
  }

  Future<void> _syncInstallationState({
    bool forceUpsert = false,
    bool allowReactivation = false,
    required String reason,
  }) {
    _syncQueue = _syncQueue.then((_) async {
      if (!_started) {
        return;
      }
      _isSyncing = true;
      notifyListeners();
      try {
        await _performSyncInstallationState(
          forceUpsert: forceUpsert,
          allowReactivation: allowReactivation,
          reason: reason,
        );
      } finally {
        _isSyncing = false;
        notifyListeners();
      }
    });
    return _syncQueue;
  }

  Future<void> _performSyncInstallationState({
    required bool forceUpsert,
    required bool allowReactivation,
    required String reason,
  }) async {
    if (!_backendClient.config.isReadyForScopedRequests) {
      _appendEvent('sync_deferred -> backend config incomplete reason=$reason');
      return;
    }

    final PushPlatformInfo info =
        _platformInfo ?? await _pushKit.getPlatformInfo();
    _platformInfo = info;
    _permissionStatus = info.permissionStatus;
    notifyListeners();

    final String currentInstallationStatus = _readInstallationStatus();
    final bool shouldReactivate =
        currentInstallationStatus == _installationStatusDeactivated &&
        allowReactivation;
    if (currentInstallationStatus == _installationStatusDeactivated &&
        !shouldReactivate) {
      _appendEvent('sync_skipped -> installation is deactivated locally');
      return;
    }

    final PushTokenResult? tokenResult = _tokenResult;
    final String? currentUserId = _currentUserId;
    final String? currentToken = _normalizeNullable(tokenResult?.token);
    final String? currentProvider = _normalizeNullable(
      tokenResult?.provider ?? info.activeProvider,
    );

    final bool hasSynced = SpUtil.getString(_storageHasSynced) == 'true';
    final bool tokenChanged =
        _normalizeNullable(SpUtil.getString(_storageLastSyncedToken)) !=
        currentToken;
    final bool userChanged =
        _normalizeNullable(SpUtil.getString(_storageLastSyncedUserId)) !=
        currentUserId;
    final bool providerChanged =
        _normalizeNullable(SpUtil.getString(_storageLastSyncedProvider)) !=
        currentProvider;
    final bool shouldUpsert =
        forceUpsert ||
        shouldReactivate ||
        !hasSynced ||
        tokenChanged ||
        userChanged ||
        providerChanged;

    final Map<String, Object?> payload = _buildInstallationPayload(
      info: info,
      tokenResult: tokenResult,
      userId: currentUserId,
      installationStatus: _installationStatusActive,
    );

    final String action = shouldUpsert ? 'upsert' : 'status';

    try {
      await _backendClient.post(
        shouldUpsert
            ? PushBackendClient.upsertInstallationPath
            : PushBackendClient.syncInstallationStatusPath,
        payload,
      );
      _writeInstallationStatus(_installationStatusActive);
      _persistSyncedIdentity(
        token: currentToken,
        userId: currentUserId,
        provider: currentProvider,
      );
      _persistLastSync(action: '$action:$reason');
      _appendEvent(
        'sync_success -> action=$action reason=$reason user=${currentUserId ?? 'anonymous'} provider=${currentProvider ?? 'none'}',
      );
    } on PushBackendClientException catch (error) {
      _appendEvent(
        'sync_error -> action=$action ${error.code ?? 'request_failed'}: ${error.message}',
      );
    }
  }

  Future<void> _flushPendingDeactivateIfNeeded() async {
    final String? reason = _normalizeNullable(
      SpUtil.getString(_storagePendingDeactivateReason),
    );
    if (reason == null) {
      return;
    }
    if (!_backendClient.config.isReadyForScopedRequests) {
      _appendEvent(
        'pending_deactivate_deferred -> backend config incomplete reason=$reason',
      );
      return;
    }
    final String? userId = _normalizeNullable(
      SpUtil.getString(_storagePendingDeactivateUserId),
    );
    try {
      await _backendClient
          .post(PushBackendClient.deactivateInstallationPath, <String, Object?>{
            'installation_id': _ensureInstallationId(),
            'user_id': userId,
            'reason': reason,
            'deactivated_at': _nowIso8601(),
          });
      _appendEvent('pending_deactivate_flushed -> reason=$reason');
      _persistLastSync(action: 'deactivate_retry:$reason');
      _clearPendingDeactivate();
    } on PushBackendClientException catch (error) {
      _appendEvent(
        'pending_deactivate_error -> ${error.code ?? 'request_failed'}: ${error.message}',
      );
    }
  }

  Map<String, Object?> _buildInstallationPayload({
    required PushPlatformInfo info,
    required PushTokenResult? tokenResult,
    required String? userId,
    required String installationStatus,
  }) {
    return <String, Object?>{
      'installation_id': _ensureInstallationId(),
      'user_id': userId,
      'app_version': config.appVersionProvider?.call(),
      'build_number': config.buildNumberProvider?.call(),
      'platform': info.platform.name,
      'provider': tokenResult?.provider,
      'active_provider': info.activeProvider,
      'push_token': _normalizeNullable(tokenResult?.token),
      'token_status': _resolveTokenStatus(tokenResult),
      'token_updated_at': tokenResult?.lastUpdatedAt == null
          ? null
          : tokenResult!.lastUpdatedAt!.toUtc().toIso8601String(),
      'permission_status': info.permissionStatus.name,
      'support_status': info.supportStatus.name,
      'installation_status': installationStatus,
      'capabilities': <String, Object?>{
        'gms_available': info.gmsAvailable,
        'fcm_supported': info.fcmSupported,
        'fcm_initialized': info.fcmInitialized,
        'fcm_token_available': info.fcmTokenAvailable,
        'network_degraded': info.networkDegraded,
        'provider_candidates': info.providerCandidates
            .map((PushCapability capability) => capability.provider)
            .toList(growable: false),
      },
      'device': <String, Object?>{
        'manufacturer': info.manufacturer,
        'brand': info.brand,
        'model': info.model,
        'os_version': Platform.operatingSystemVersion,
      },
      'locale': _currentLocaleTag(),
      'timezone': _currentTimezone(),
      'last_seen_at': _nowIso8601(),
    };
  }

  String? _resolveTokenStatus(PushTokenResult? tokenResult) {
    if (tokenResult == null) {
      return null;
    }
    if ((tokenResult.token ?? '').isEmpty) {
      return 'inactive';
    }
    return tokenResult.available ? 'active' : 'inactive';
  }

  String? _extractMessageId(PushMessage message) {
    return _normalizeNullable(message.id) ??
        _normalizeNullable(message.data['message_id']) ??
        _normalizeNullable(message.data['google.message_id']) ??
        _normalizeNullable(message.rawPayload['message_id']) ??
        _normalizeNullable(message.rawPayload['google.message_id']);
  }

  String? _extractProvider(String? provider, PushPayload payload) {
    return _normalizeNullable(provider) ??
        _normalizeNullable(payload['provider']) ??
        _normalizeNullable(payload['push_kit_provider']);
  }

  String? get _currentUserId => config.currentUserIdProvider?.call();

  String _ensureInstallationId() {
    final String? cachedId = _normalizeNullable(
      _installationId ?? SpUtil.getString(_storageInstallationId),
    );
    if (cachedId != null) {
      _installationId = cachedId;
      return cachedId;
    }
    final Random random = Random();
    final String prefix = _normalizedInstallationIdPrefix;
    final String generatedId =
        '$prefix-${DateTime.now().microsecondsSinceEpoch}-${random.nextInt(1 << 32)}';
    SpUtil.putString(_storageInstallationId, generatedId);
    _installationId = generatedId;
    return generatedId;
  }

  String get _normalizedInstallationIdPrefix {
    final String normalized = config.installationIdPrefix.trim();
    return normalized.isEmpty ? 'push-installation' : normalized;
  }

  void _restoreLastSyncState() {
    final String? storedLastSyncAt = _normalizeNullable(
      SpUtil.getString(_storageLastSyncAt),
    );
    _lastSyncedAt = storedLastSyncAt == null
        ? null
        : DateTime.tryParse(storedLastSyncAt);
    _lastSyncAction = _normalizeNullable(
      SpUtil.getString(_storageLastSyncAction),
    );
  }

  void _restoreCachedTokenResult() {
    final String? token = _normalizeNullable(
      SpUtil.getString(_storageCachedToken),
    );
    final String? provider = _normalizeNullable(
      SpUtil.getString(_storageCachedTokenProvider),
    );
    final PushSupportStatus supportStatus =
        enumByNameOrNull(
          PushSupportStatus.values,
          SpUtil.getString(_storageCachedTokenSupportStatus),
        ) ??
        PushSupportStatus.notInitialized;
    final bool available =
        SpUtil.getString(_storageCachedTokenAvailable) == 'true';
    final String? updatedAtRaw = _normalizeNullable(
      SpUtil.getString(_storageCachedTokenUpdatedAt),
    );
    final DateTime? updatedAt = updatedAtRaw == null
        ? null
        : DateTime.tryParse(updatedAtRaw);
    if (token == null && provider == null && updatedAt == null && !available) {
      return;
    }
    _tokenResult = PushTokenResult(
      token: token,
      provider: provider,
      supportStatus: supportStatus,
      available: available,
      lastUpdatedAt: updatedAt,
    );
  }

  void _updateTokenResult(PushTokenResult tokenResult) {
    final PushTokenResult? current = _tokenResult;
    final PushTokenResult resolved =
        !_hasUsableToken(tokenResult) && _hasUsableToken(current)
        ? current!
        : tokenResult;
    _tokenResult = resolved;
    _persistCachedTokenResult(resolved);
  }

  Future<void> _refreshTokenSnapshot({bool silent = false}) async {
    try {
      _updateTokenResult(await _pushKit.getToken());
      await refreshPlatformInfo();
      notifyListeners();
    } on PushKitException catch (error) {
      _lastError = error;
      if (!silent) {
        _appendEvent('token_error -> ${error.code}: ${error.message}');
      }
      notifyListeners();
    }
  }

  void _persistCachedTokenResult(PushTokenResult tokenResult) {
    final String? token = _normalizeNullable(tokenResult.token);
    final String? provider = _normalizeNullable(tokenResult.provider);
    if (token == null) {
      SpUtil.remove(_storageCachedToken);
    } else {
      SpUtil.putString(_storageCachedToken, token);
    }
    if (provider == null) {
      SpUtil.remove(_storageCachedTokenProvider);
    } else {
      SpUtil.putString(_storageCachedTokenProvider, provider);
    }
    SpUtil.putString(
      _storageCachedTokenSupportStatus,
      tokenResult.supportStatus.name,
    );
    SpUtil.putString(
      _storageCachedTokenAvailable,
      tokenResult.available ? 'true' : 'false',
    );
    final DateTime? updatedAt = tokenResult.lastUpdatedAt;
    if (updatedAt == null) {
      SpUtil.remove(_storageCachedTokenUpdatedAt);
    } else {
      SpUtil.putString(
        _storageCachedTokenUpdatedAt,
        updatedAt.toUtc().toIso8601String(),
      );
    }
  }

  bool _hasUsableToken(PushTokenResult? tokenResult) {
    return tokenResult != null &&
        tokenResult.available &&
        _normalizeNullable(tokenResult.token) != null &&
        _normalizeNullable(tokenResult.provider) != null;
  }

  void _persistSyncedIdentity({
    required String? token,
    required String? userId,
    required String? provider,
  }) {
    if (token == null) {
      SpUtil.remove(_storageLastSyncedToken);
    } else {
      SpUtil.putString(_storageLastSyncedToken, token);
    }

    if (userId == null) {
      SpUtil.remove(_storageLastSyncedUserId);
    } else {
      SpUtil.putString(_storageLastSyncedUserId, userId);
    }

    if (provider == null) {
      SpUtil.remove(_storageLastSyncedProvider);
    } else {
      SpUtil.putString(_storageLastSyncedProvider, provider);
    }

    SpUtil.putString(_storageHasSynced, 'true');
  }

  void _persistLastSync({required String action}) {
    final String now = _nowIso8601();
    SpUtil.putString(_storageLastSyncAt, now);
    SpUtil.putString(_storageLastSyncAction, action);
    _lastSyncedAt = DateTime.tryParse(now);
    _lastSyncAction = action;
    notifyListeners();
  }

  void _storePendingDeactivate({
    required String reason,
    required String? userId,
  }) {
    SpUtil.putString(_storagePendingDeactivateReason, reason);
    if (userId == null) {
      SpUtil.remove(_storagePendingDeactivateUserId);
    } else {
      SpUtil.putString(_storagePendingDeactivateUserId, userId);
    }
  }

  void _clearPendingDeactivate() {
    SpUtil.remove(_storagePendingDeactivateReason);
    SpUtil.remove(_storagePendingDeactivateUserId);
  }

  String _readInstallationStatus() {
    return SpUtil.getString(_storageInstallationStatus) ??
        _installationStatusActive;
  }

  void _writeInstallationStatus(String status) {
    SpUtil.putString(_storageInstallationStatus, status);
  }

  String _nowIso8601() => DateTime.now().toUtc().toIso8601String();

  String? _normalizeNullable(Object? value) {
    final String? normalized = value?.toString().trim();
    if (normalized == null || normalized.isEmpty) {
      return null;
    }
    return normalized;
  }

  String? _currentLocaleTag() {
    final String? providedLocale = config.localeProvider?.call();
    final String? normalizedProvidedLocale = _normalizeNullable(providedLocale);
    if (normalizedProvidedLocale != null) {
      return normalizedProvidedLocale;
    }

    final Locale locale = WidgetsBinding.instance.platformDispatcher.locale;
    final String languageCode = locale.languageCode.trim();
    if (languageCode.isEmpty) {
      return null;
    }
    final String countryCode = locale.countryCode?.trim() ?? '';
    if (countryCode.isEmpty) {
      return languageCode;
    }
    return '${languageCode}_$countryCode';
  }

  String? _currentTimezone() {
    final String? providedTimezone = config.timezoneProvider?.call();
    if (_normalizeNullable(providedTimezone) case final String timezone) {
      return timezone;
    }
    final String timezoneName = DateTime.now().timeZoneName.trim();
    return timezoneName.isEmpty ? null : timezoneName;
  }

  void _appendEvent(String event) {
    _eventLog.insert(0, '${DateTime.now().toIso8601String()}  $event');
    final int maxEntries = config.maxEventLogEntries;
    if (maxEntries > 0 && _eventLog.length > maxEntries) {
      _eventLog.removeRange(maxEntries, _eventLog.length);
    }
    notifyListeners();
  }

  void _scheduleAutoPermissionRequest({required String reason}) {
    if (!config.autoRequestPermission ||
        !_supportsAutoPermissionRequest ||
        _autoPermissionRequestScheduled ||
        _hasAttemptedAutoPermissionRequest) {
      return;
    }
    _autoPermissionRequestScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _autoPermissionRequestScheduled = false;
      unawaited(_requestPermissionIfNeeded(reason: reason));
    });
  }

  Future<void> _requestPermissionIfNeeded({required String reason}) async {
    if (!config.autoRequestPermission ||
        !_supportsAutoPermissionRequest ||
        _hasAttemptedAutoPermissionRequest ||
        _permissionStatus != PushPermissionStatus.notDetermined) {
      return;
    }
    _hasAttemptedAutoPermissionRequest = true;
    _appendEvent('permission_auto_request -> reason=$reason');
    await requestPermission();
  }

  bool get _supportsAutoPermissionRequest =>
      Platform.isAndroid || Platform.isIOS;

  bool _shouldRefreshTokenAfterPermissionChange(
    PushPermissionStatus previousStatus,
  ) {
    return _permissionStatus == PushPermissionStatus.authorized &&
        previousStatus != PushPermissionStatus.authorized &&
        !(_tokenResult?.available ?? false);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_handleAppResumed());
    }
  }

  Future<void> _handleAppResumed() async {
    final PushPermissionStatus previousPermissionStatus = _permissionStatus;
    await refreshPlatformInfo();
    await _flushPendingDeactivateIfNeeded();
    await _refreshTokenSnapshot(silent: true);
    if (config.autoRefreshTokenOnResume &&
        _shouldRefreshTokenAfterPermissionChange(previousPermissionStatus)) {
      await fetchToken(syncAfterFetch: false, silent: true);
    }
    await _syncInstallationState(
      forceUpsert: _hasUsableToken(_tokenResult),
      reason: 'app_resumed',
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _messageSubscription?.cancel();
    _tapSubscription?.cancel();
    _tokenRefreshSubscription?.cancel();
    _errorSubscription?.cancel();
    super.dispose();
  }
}
