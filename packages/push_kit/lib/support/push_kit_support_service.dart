import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:push_kit/push_kit.dart';

import 'push_backend_client.dart';
import 'push_binding.dart' show BindingDriver, BindingSession, BindingResult;
import 'push_installation_store.dart';
import 'push_kit_support_config.dart';
import 'push_registration_identity.dart';
import 'push_recipient.dart';

part 'push_session_sync.dart';
part 'push_session_writes.dart';
part 'push_session_keys.dart';
part 'push_session_migration.dart';

// Keep the destination and user of an operation together across awaits.
// Credentials are only held for the lifetime of the current request.
class _Operation {
  _Operation(this.backend, this.userId, this.order)
    : target = backend.target,
      at = DateTime.now().toUtc().toIso8601String();
  final PushBackendConfig backend;
  final PushTarget target;
  final String? userId;
  final int order;
  final String at;
  String get scope => target.scope;
}

typedef _Login = ({PushTarget target, String? user, int order, String at});

class _Session {
  int changedAt = 0;
  int lastTokenOrder = 0;
  bool loginPending = false;
  String? loginUser;
  String? loginAt;
  Future<void> queue = Future.value();

  bool acceptsUser(String? user) => loginUser == null || loginUser == user;

  void stop(PushStop stop) {
    if (stop.order <= changedAt || !acceptsUser(stop.user)) return;
    changedAt = stop.order;
    if (stop.invalid) return;
    loginPending = false;
    loginUser = null;
    loginAt = null;
  }
}

class PushKitSupportService extends ChangeNotifier
    with WidgetsBindingObserver
    implements BindingDriver {
  PushKitSupportService({required this.config, PushKit? pushKit})
    : _pushKit = pushKit ?? PushKit.instance,
      _backendClient = config.backendClient;

  static const String _installationStatusActive = 'active';
  static const String _installationStatusDeactivated = 'deactivated';

  static const String _storageInstallationStatus = 'push.installation_status';
  static const String _storageLastSyncAt = 'push.last_sync_at';
  static const String _storageLastSyncAction = 'push.last_sync_action';
  static const String _storagePendingDeactivateReason =
      'push.pending_deactivate_reason';
  static const String _storagePendingDeactivateUserId =
      'push.pending_deactivate_user_id';

  final PushKitSupportConfig config;
  late final _PushSessionSync? _managed = config.session == null
      ? null
      : _PushSessionSync(this);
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
  int _syncCount = 0;
  bool _autoPermissionRequestScheduled = false;
  bool _hasAttemptedAutoPermissionRequest = false;
  Future<bool>? _nativeInit;
  bool _nativeReady = false;
  String? _tokenScope;
  PushPlatformInfo? _platformInfo;
  PushTokenResult? _tokenResult;
  PushPermissionStatus _permissionStatus = PushPermissionStatus.notDetermined;
  PushKitException? _lastError;
  PushInstallationStore? _store;
  Future<bool>? _opening;
  // A directory lookup can fail before we know which store to reopen.
  // Preserve the first snapshot until any service has published it.
  static ({PushTarget target, Future<Map<String, String>?> legacy})? _migration;
  Future<void>? _initialization;
  bool _disposed = false;
  int _tokenRevision = 0;
  bool _awaitingMatchingToken = false;

  bool get isInitializing => _isInitializing;
  bool get isSyncing => _syncCount > 0;
  PushPlatformInfo? get platformInfo => _platformInfo;
  PushTokenResult? get tokenResult =>
      _tokenScope == _currentScope ? _tokenResult : null;
  PushPermissionStatus get permissionStatus => _permissionStatus;
  @override
  PushKitException? get lastError => _lastError;

  /// Empty until the ID has been read back from durable storage.
  @override
  String get installationId =>
      _store?.unavailable == true ? '' : _store?.installationId ?? '';

  /// Completes after start's initial registration attempt. Check lastError
  /// and installationId for failures; start() itself remains synchronous.
  @override
  Future<void> get ready =>
      _managed?.latest ?? _initialization ?? Future<void>.value();
  // A custom HTTP client does not establish a historical destination.
  // Freeze the explicitly verified origin before any business session changes.
  late final PushBackendConfig _originalBackend = _readOriginalBackend();

  bool get _usesMigrationOrigin =>
      config.session is BindingSession ||
      config.session != null && config.migration?.originalBackend != null;

  PushBackendConfig _readOriginalBackend() {
    if (!_usesMigrationOrigin) return _backendClient.config;
    final original = config.migration?.originalBackend?.snapshot();
    if (original != null && original.isReadyForIngest) {
      return original;
    }
    return _PushSessionSync._empty;
  }

  PushBackendConfig get _destination =>
      _managed?.destination ??
      (config.session is BindingSession
          ? _PushSessionSync._empty
          : _backendClient.config);
  String get tenantId => _destination.tenantId;
  String get appId => _destination.appId;
  String get pushBaseUrl => _destination.baseUrl;
  bool get isBackendConfigReady => _destination.isReadyForScopedRequests;
  String get installationStatus => _managed?.stopped == true
      ? _installationStatusDeactivated
      : _readInstallationStatus(_currentScope);

  /// A pending logout is local until the server has confirmed it.
  @override
  bool get hasPendingLogout => _managed == null
      ? _pendingStops.isNotEmpty ||
            _read(_currentScope, _storagePendingDeactivateReason) == 'logout'
      : _managed._migrationPending ||
            _store?.pendingLogouts.isNotEmpty == true ||
            _store?.hasUnscopedLogout == true ||
            _store?.hasDeferredLogout == true;
  DateTime? get lastSyncedAt =>
      DateTime.tryParse(_read(_currentScope, _storageLastSyncAt) ?? '');
  String? get lastSyncAction => _read(_currentScope, _storageLastSyncAction);
  List<String> get eventLog => List<String>.unmodifiable(_eventLog);

  static int _order = 0;
  static final _sessions = Expando<Map<String, _Session>>();
  static final _pendingStops = <PushStop, Future<void>?>{};
  static final _listeners = <PushKitSupportService>{};
  _Login? _pendingLogin;
  PushTarget? _lastTarget;
  final _seenUsers = <String, String?>{};
  int? _loginOrder;

  _Operation _capture() {
    final op = _Operation(_destination.snapshot(), _currentUserId, ++_order);
    final previous = _lastTarget;
    if (previous != null && _store != null && _loginOrder != null) {
      final session = _session(previous.scope);
      if (previous.scope != op.scope || !session.acceptsUser(op.userId)) {
        _cancelPendingLogin(session);
      }
    }
    if (_pendingLogin case final login?) {
      if (op.userId != login.user || !login.target.compatibleWith(op.target)) {
        _pendingLogin = null;
      }
    }
    if (op.target.complete) {
      _lastTarget = op.target;
      if (op.userId != null) _seenUsers[op.scope] = op.userId;
    }
    return op;
  }

  void _cancelPendingLogin(_Session session) {
    if (session.loginPending && session.changedAt == _loginOrder) {
      session.loginPending = false;
      session.loginUser = null;
      session.loginAt = null;
    }
    _loginOrder = null;
  }

  String get _currentScope => _destination.target.scope;

  _Session _session(String scope) =>
      (_sessions[_store!] ??= {})[scope] ??= _Session();

  bool _current(_Operation op) =>
      !_disposed &&
      op.scope == _currentScope &&
      op.userId == _currentUserId &&
      (_store == null || op.order >= _session(op.scope).changedAt) &&
      !_pendingStops.keys.any(
        (stop) => stop.order > op.order && stop.target.matches(op.target),
      );

  String? _read(String scope, String key) => _store?.read(scope, key);

  void _accountChanged() {
    unawaited(_managed!.run(change: true));
  }

  void start() {
    if (_disposed) return;
    if (!_started) {
      _started = true;
      _listeners.add(this);
      config.session?.addListener(_accountChanged);
      WidgetsBinding.instance.addObserver(this);
      _attachStreams();
    } else if (_nativeReady &&
        _store?.unavailable == false &&
        _pendingStops.isEmpty &&
        _lastError?.code != 'push_storage_unavailable') {
      return;
    }
    unawaited(initialize());
  }

  Future<bool> _ensureStorage(_Operation op) {
    if (_store != null) return Future.value(true);
    return _opening ??= _openStorage(op).whenComplete(() => _opening = null);
  }

  Future<bool> _openStorage(_Operation op) async {
    final migration = _migration ??= (
      target:
          _usesMigrationOrigin ||
              config.loadBackend != null && _originalBackend.target.complete
          ? _originalBackend.target
          : op.target,
      legacy: PushInstallationStore.captureLegacy(),
    );
    try {
      final prefix = config.installationIdPrefix.trim();
      final store = await PushInstallationStore.open(
        prefix.isEmpty ? 'push-installation' : prefix,
        migration.target,
        migration.legacy,
        managed: _managed != null,
        businessExpiryReasons:
            config.migration?.businessExpiryReasons ?? const {},
      );
      _store = store;
      if (_migration == migration) _migration = null;
      _clearStorageError();
      notifyListeners();
      return true;
    } catch (_) {
      final legacy = await migration.legacy;
      if (_migration == migration &&
          (legacy == null ||
              legacy.isEmpty ||
              legacy['push.migrated_v1'] == 'true')) {
        _migration = null;
      }
      _storageError();
      return false;
    }
  }

  void _clearStorageError() {
    if (_lastError?.code == 'push_storage_unavailable') _lastError = null;
  }

  void _storageError() {
    _lastError = const PushKitException(
      code: 'push_storage_unavailable',
      message:
          'Cannot persist push installation state. Retry when storage is available.',
    );
    _appendEvent('push_storage_unavailable');
  }

  Future<bool> _save(
    String scope,
    Map<String, String?> values, {
    int? expected,
  }) async {
    try {
      return await _store!.update(
        scope,
        values,
        expected: expected ?? _store!.revision(scope),
        expectedEpoch: _managed?._epoch,
      );
    } catch (_) {
      _storageError();
      return false;
    }
  }

  Future<void> _persistStop(PushStop stop) async {
    try {
      final scope = await _store!.stop(stop);
      if (scope != null) _session(scope).stop(stop);
      _pendingStops.remove(stop);
    } on PushTargetUnavailable {
      _pendingStops.remove(stop);
      _lastError = const PushKitException(
        code: 'push_target_unresolved',
        message:
            'Logout requires the original backend, tenant and application.',
      );
      _appendEvent('push_target_unresolved');
    } catch (_) {
      _pendingStops[stop] = null;
      rethrow;
    }
  }

  Future<bool> _drainStops() async {
    try {
      for (final stop in _pendingStops.keys.toList()) {
        if (!_pendingStops.containsKey(stop)) continue;
        await (_pendingStops[stop] ??= _persistStop(stop));
      }
      return true;
    } catch (_) {
      _storageError();
      return false;
    }
  }

  Future<bool> _beginLogin(_Operation op, _Session session) async {
    final login = _pendingLogin;
    final scope = op.scope;
    final changed = _read(scope, 'sessionAt');
    if (session.loginAt != changed) {
      session.loginPending = false;
      session.loginUser = null;
      session.loginAt = null;
    }
    if (login != null &&
        login.order <= op.order &&
        login.user == op.userId &&
        login.target.matches(op.target)) {
      if (login.order < session.changedAt || _later(changed, login.at)) {
        _pendingLogin = null;
        return false;
      }
      if (!await _save(scope, {
        'sessionAt': login.at,
        'owner': jsonEncode(op.userId),
      })) {
        return false;
      }
      if (!_current(op) || _pendingLogin != login) return false;
      _pendingLogin = null;
      _loginOrder = login.order;
      session.changedAt = login.order;
      session.loginPending = true;
      session.loginUser = login.user;
      session.loginAt = login.at;
    } else if (_later(changed, op.at)) {
      return false;
    }
    return true;
  }

  bool _later(String? a, String b) =>
      a != null && DateTime.parse(a).isAfter(DateTime.parse(b));

  // File transactions are short. Only requests to the same destination wait
  // for one another, and logout is written to disk before joining that queue.
  Future<void> _withState(
    _Operation op,
    Future<void> Function(_Session session) action, {
    PushStop? logout,
  }) async {
    if (!await _ensureStorage(op) || !await _drainStops()) return;
    if (!op.target.complete || (logout == null && !_current(op))) return;
    final session = _session(op.scope);
    final next = session.queue.then((_) async {
      if (logout == null && !_current(op)) return;
      try {
        await _store!.refresh(op.target);
      } catch (_) {
        _storageError();
        return;
      }
      _clearStorageError();
      if (logout != null) {
        if (_read(op.scope, 'deactivatedAt') != logout.at) return;
      } else {
        if (!_current(op) || !await _beginLogin(op, session) || !_current(op)) {
          return;
        }
      }
      await action(session);
    });
    session.queue = next.catchError((Object _) {});
    await next;
  }

  Future<void> initialize() {
    if (_disposed) return Future.value();
    if (_managed case final sync?) return sync.run();
    return _initialization ??= _initialize(
      _capture(),
    ).whenComplete(() => _initialization = null);
  }

  Future<bool> _prepare(_Operation op) async {
    if (_disposed || !await _ensureStorage(op) || _disposed) return false;
    if (_nativeReady) return true;
    return _nativeInit ??= _initializeNative().whenComplete(
      () => _nativeInit = null,
    );
  }

  Future<bool> _initializeNative() async {
    try {
      final info = await _pushKit.init();
      if (_disposed) return false;
      _platformInfo = info;
      _permissionStatus = info.permissionStatus;
      _appendEvent(
        'init -> support=${info.supportStatus.name} provider=${info.activeProvider ?? 'none'}',
      );
      await refreshPlatformInfo();
      if (_disposed) return false;
      _nativeReady = true;
      _scheduleAutoPermissionRequest(reason: 'init');
      return true;
    } on PushKitException catch (error) {
      _lastError = error;
      _appendEvent('init_error -> ${error.code}: ${error.message}');
      return false;
    }
  }

  Future<void> _initialize(_Operation op) async {
    _isInitializing = true;
    final preparing = _prepare(op);
    notifyListeners();
    try {
      if (!await preparing || !_current(op)) return;
      if (_pendingLogin != null &&
          _pendingLogin!.order <= op.order &&
          op.target.complete) {
        await _syncAccount(op, 'login_recovery');
        return;
      }
      await _syncInstallationState(op, reason: 'init');
      if (_current(op) && !_store!.unavailable) {
        await _fetchToken(op, syncAfterFetch: true, silent: true);
      }
    } finally {
      _isInitializing = false;
      notifyListeners();
    }
  }

  Future<void> refreshPlatformInfo({bool syncAfterRefresh = false}) async {
    final op = syncAfterRefresh ? _capture() : null;
    try {
      _platformInfo = await _pushKit.getPlatformInfo();
      _checkCurrentEnvironment();
      _permissionStatus = _platformInfo?.permissionStatus ?? _permissionStatus;
      notifyListeners();
      if (op != null) {
        await _syncInstallationState(op, reason: 'platform_refresh');
      }
    } on PushKitException catch (error) {
      _lastError = error;
      _appendEvent('platform_info_error -> ${error.code}: ${error.message}');
      notifyListeners();
    }
  }

  Future<void> requestPermission() async {
    final op = _capture();
    try {
      if (!await _prepare(op)) return;
      _permissionStatus = await _pushKit.requestPermission();
      _appendEvent('permission -> ${_permissionStatus.name}');
      await refreshPlatformInfo();
      await _syncInstallationState(op, reason: 'permission_changed');
      if (_current(op)) {
        unawaited(_fetchToken(op, syncAfterFetch: true, silent: true));
      }
    } on PushKitException catch (error) {
      _lastError = error;
      _appendEvent('permission_error -> ${error.code}: ${error.message}');
      notifyListeners();
    }
  }

  Future<void> fetchToken({bool syncAfterFetch = true, bool silent = false}) =>
      _fetchToken(_capture(), syncAfterFetch: syncAfterFetch, silent: silent);

  Future<void> _fetchToken(
    _Operation op, {
    required bool syncAfterFetch,
    required bool silent,
  }) async {
    if (_managed case final sync?) return sync.run(fetchOnly: !syncAfterFetch);
    if (!await _prepare(op) || !_current(op)) return;
    if (!await _refreshTokenSnapshot(op, silent: silent)) return;
    _appendEvent(
      'token -> provider=${_tokenResult?.provider ?? 'none'} status=${_tokenResult?.supportStatus.name} available=${_tokenResult?.available}',
    );
    if (syncAfterFetch) {
      await _syncInstallationState(
        op,
        forceUpsert: true,
        reason: 'token_fetch',
      );
    }
  }

  Future<void> syncRegistration({String reason = 'manual_sync'}) async {
    if (!_started) return;
    if (_managed case final sync?) return sync.run();
    final op = _capture();
    final wasReady = _nativeReady;
    if (!await _prepare(op) || !_current(op)) return;
    if (!wasReady) {
      await _refreshTokenSnapshot(op, silent: true);
    } else {
      await refreshPlatformInfo();
    }
    await _syncInstallationState(op, forceUpsert: true, reason: reason);
  }

  @override
  Future<void> handleBackendConfigReady({
    String reason = 'backend_config_ready',
  }) async {
    if (!_started) return;
    if (_managed case final sync?) return sync.run(reload: true);
    await _syncAccount(_capture(), reason);
  }

  Future<void> handleLoginStateChanged({
    String reason = 'login_state_changed',
  }) async {
    if (!_started) return;
    final op = _capture();
    if (_managed case final sync?) return sync.run(change: true);
    if (config.currentUserIdProvider != null && op.userId == null) {
      _pendingLogin = null;
      return;
    }
    _pendingLogin = (
      target: _lastTarget != null && op.target.matches(_lastTarget!)
          ? _lastTarget!
          : op.target,
      user: op.userId,
      order: op.order,
      at: op.at,
    );
    await _syncAccount(op, reason);
  }

  Future<void> _syncAccount(_Operation op, String reason) async {
    if (!await _prepare(op) || !_current(op) || !op.target.complete) return;
    var proceed = false;
    await _withState(op, (session) async {
      proceed = await _flushPendingDeactivateIfNeeded(op);
    });
    if (!proceed || !_current(op)) return;
    await _refreshTokenSnapshot(op, silent: true);
    await _syncInstallationState(op, forceUpsert: true, reason: reason);
  }

  /// Refresh the ID and stop flag read by a 0.8 production-only client.
  /// Returns false when an older client cannot represent the current state.
  Future<bool> prepareForRollback() async {
    if (_disposed ||
        !_started ||
        _isInitializing ||
        isSyncing ||
        _pendingLogin != null ||
        _pendingStops.isNotEmpty) {
      return false;
    }
    final op = _capture();
    if (!op.target.complete ||
        !await _ensureStorage(op) ||
        !_current(op) ||
        _session(op.scope).loginPending) {
      return false;
    }
    if (_platformInfo?.platform == PushPlatform.ios &&
        _platformInfo?.apnsEnvironment?.name != 'production') {
      return false;
    }
    try {
      return await _store!.prepareRollback(op.target) && _current(op);
    } catch (_) {
      _storageError();
      return false;
    }
  }

  Future<void> deactivateCurrentInstallation({String reason = 'logout'}) {
    if (_disposed) return Future.value();
    final op = _capture();
    if (_managed case final sync?) return sync.stop(reason);
    final previous = _lastTarget;
    final target = previous != null && op.target.matches(previous)
        ? previous
        : op.target;
    final stop = PushStop(
      target,
      op.userId ?? _seenUsers[target.scope],
      reason,
      op.at,
      op.order,
      environment: _platformInfo?.apnsEnvironment?.name,
    );
    if (!stop.invalid) _pendingLogin = null;
    if (_store != null && target.complete) {
      final owner = _read(stop.scope, 'owner');
      if (owner != null && jsonDecode(owner) != stop.user) {
        return Future.value();
      }
      _session(stop.scope).stop(stop);
    }
    if (stop.invalid && _tokenScope == stop.scope) _tokenResult = null;
    _pendingStops[stop] = null;
    return _withState(op, (session) async {
      notifyListeners();
      await _flushPendingDeactivateIfNeeded(op, retry: false);
    }, logout: stop);
  }

  void _attachStreams() {
    _messageSubscription = _pushKit.onMessage.listen((message) {
      unawaited(_receive(message));
    });
    _tapSubscription = _pushKit.onNotificationTap.listen((tap) {
      unawaited(_receive(tap.message, tap: tap));
    });
    _tokenRefreshSubscription = _pushKit.onTokenRefresh.listen((token) {
      unawaited(_onRefresh(token));
    });
    _errorSubscription = _pushKit.onError.listen((PushKitException error) {
      _lastError = error;
      _appendEvent('stream_error -> ${error.code}: ${error.message}');
      notifyListeners();
    });
  }

  final _handledTapKeys = <String>{};

  @override
  Future<void> openForegroundMessage(PushMessage message) =>
      _receive(message, tap: PushTapEvent(message: message));

  Future<void> _receive(PushMessage message, {PushTapEvent? tap}) async {
    final op = _capture();
    final managed = _managed;
    if (tap != null && managed?.deferTap(tap) == true) return;
    final generation = managed?.generation;
    if (managed != null && !await managed.accepts(op, message, tap)) return;
    if (!_current(op) || generation != managed?.generation) return;
    _appendEvent(
      "${tap == null ? 'message' : 'tap'} -> id=${_extractMessageId(message) ?? 'unknown'}",
    );
    if (!_current(op) || generation != managed?.generation) return;
    unawaited(_reportEvent(op, message, tap: tap, generation: generation));
    if (tap == null) {
      await _handleForegroundMessage(message);
    } else if (config.onNotificationTap case final handler?) {
      final id = _extractMessageId(message);
      if (id != null &&
          !_handledTapKeys.add(jsonEncode([op.scope, op.userId, id]))) {
        return;
      }
      if (_handledTapKeys.length > 100) {
        _handledTapKeys.remove(_handledTapKeys.first);
      }
      try {
        await handler(tap);
      } catch (_) {
        _appendEvent('tap_handler_error');
      }
    }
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
    if (!_handledForegroundMessageKeys.add(
      jsonEncode([_currentScope, _currentUserId, messageKey]),
    )) {
      return;
    }
    if (_handledForegroundMessageKeys.length > 100) {
      _handledForegroundMessageKeys.remove(_handledForegroundMessageKeys.first);
    }
    try {
      await handler(message);
    } catch (error) {
      _appendEvent('foreground_handler_error');
    }
  }

  Future<void> _reportEvent(
    _Operation op,
    PushMessage message, {
    PushTapEvent? tap,
    int? generation,
  }) async {
    if (!op.target.complete) return;
    final raw = tap != null && tap.rawPayload.isNotEmpty
        ? tap.rawPayload
        : message.rawPayload;
    final id =
        _normalizeNullable(message.data['message_id']) ??
        _normalizeNullable(raw['message_id']) ??
        _extractMessageId(message);
    final provider = _extractProvider(message.provider, raw);
    if (id == null || provider == null) return;
    final ambiguous = _listeners.any(
      (other) =>
          other != this &&
          (other._currentScope != op.scope ||
              other._currentUserId != op.userId),
    );
    if (!await _ensureStorage(op)) return;
    final kind = tap == null ? 'delivered' : 'open';
    final keys = tap == null ? _reportedDeliveryKeys : _reportedOpenKeys;
    final dedupeKey = jsonEncode([op.scope, op.userId, provider, id]);
    if (!keys.add(dedupeKey)) return;
    try {
      if (ambiguous ||
          !await _store!.acceptEvent(
            op.target,
            op.userId,
            provider,
            id,
            tap: tap != null,
            addressed: _managed != null && op.userId != null,
          )) {
        keys.remove(dedupeKey);
        _appendEvent('${kind}_skipped -> ambiguous notification origin');
        return;
      }
    } catch (_) {
      keys.remove(dedupeKey);
      _storageError();
      return;
    }
    if (!op.backend.isReadyForScopedRequests ||
        !_current(op) ||
        generation != _managed?.generation ||
        _managed?.ownsSession == false) {
      keys.remove(dedupeKey);
      return;
    }
    try {
      await _backendClient.postTo(
        op.backend,
        tap == null
            ? PushBackendClient.deliveredEventPath
            : PushBackendClient.openEventPath,
        {
          'installation_id': installationId,
          'user_id': op.userId,
          'provider': provider,
          'message_id': id,
          if (tap == null)
            'delivered_at': _nowIso8601()
          else
            'opened_at': _nowIso8601(),
          'raw_payload': raw,
        },
      );
      _appendEvent('${kind}_reported -> provider=$provider id=$id');
    } on PushBackendClientException catch (error) {
      keys.remove(dedupeKey);
      _appendEvent(
        '${kind}_error -> ${error.code ?? 'request_failed'}: ${error.message}',
      );
    }
  }

  Future<void> _syncInstallationState(
    _Operation op, {
    bool forceUpsert = false,
    required String reason,
  }) async {
    if (_managed case final sync?) {
      if (_started && _current(op)) await sync.run(heartbeat: !forceUpsert);
      return;
    }
    if (!_started || !await _prepare(op) || !_current(op)) return;
    await _withState(op, (session) async {
      if (!op.backend.isReadyForScopedRequests) {
        _appendEvent(
          'sync_deferred -> backend config incomplete reason=$reason',
        );
        return;
      }
      _syncCount++;
      notifyListeners();
      try {
        if (!session.acceptsUser(op.userId)) return;
        if (!await _flushPendingDeactivateIfNeeded(op)) return;
        if (!_current(op) || !_acceptsOwner(op)) return;
        _selectToken(op.scope);
        await _performSyncInstallationState(
          op,
          session,
          forceUpsert: forceUpsert,
          reason: reason,
        );
      } on PushKitException catch (error) {
        _lastError = error;
        _appendEvent('sync_error -> ${error.code}');
      } finally {
        _syncCount--;
        notifyListeners();
      }
    });
  }

  bool _acceptsOwner(_Operation op) {
    final owner = _read(op.scope, 'owner');
    return owner == null || jsonDecode(owner) == op.userId;
  }

  Future<void> _performSyncInstallationState(
    _Operation op,
    _Session session, {
    required bool forceUpsert,
    required String reason,
  }) async {
    final info = _platformInfo!;
    final stopped =
        _readInstallationStatus(op.scope) == _installationStatusDeactivated;
    final login = session.loginPending && session.loginUser == op.userId;
    if (stopped && !login) {
      _appendEvent('sync_skipped -> installation is deactivated locally');
      return;
    }
    final token = _tokenResult;
    if (!_canRegister(op.scope, info, token) ||
        (stopped &&
            info.platform == PushPlatform.ios &&
            !_hasUsableToken(token))) {
      return;
    }

    final provider = _normalizeNullable(token?.provider ?? info.activeProvider);
    final identity = PushRegistrationIdentity(
      tenant: op.target.tenant,
      app: op.target.app,
      user: op.userId,
      provider: provider,
      token: _normalizeNullable(token?.token),
      environment: token?.apnsEnvironment?.name,
    ).encode();
    final upsert =
        forceUpsert ||
        login ||
        reason == 'init' && _hasUsableToken(token) ||
        _read(op.scope, 'identity') != identity;
    final payload = _buildInstallationPayload(
      lastSeenAt: op.at,
      info: info,
      tokenResult: upsert ? token : null,
      userId: op.userId,
      installationStatus: _installationStatusActive,
    );
    final action = upsert ? 'upsert' : 'status';
    if (!_current(op)) return;
    final revision = _store!.revision(op.scope);
    try {
      final response = await _backendClient.postTo(
        op.backend,
        upsert
            ? PushBackendClient.upsertInstallationPath
            : PushBackendClient.syncInstallationStatusPath,
        payload,
      );
      final data = response['data'];
      if (!_current(op)) return;
      if (_hasUsableToken(token) &&
          data is Map &&
          data['token_accepted'] == false) {
        _appendEvent('sync_deferred -> token was not accepted');
        return;
      }
      if (!await _persistLastSync(
        op.scope,
        action: '$action:$reason',
        expected: revision,
        changes: {
          _storageInstallationStatus: _installationStatusActive,
          'identity': identity,
          if (login) ...{
            _storagePendingDeactivateReason: null,
            _storagePendingDeactivateUserId: null,
            'deactivatedAt': null,
          },
        },
      )) {
        return;
      }
      if (login) session.loginPending = false;
      _appendEvent(
        'sync_success -> action=$action reason=$reason user=${op.userId ?? 'anonymous'} provider=${provider ?? 'none'}',
      );
    } on PushBackendClientException catch (error) {
      _appendEvent(
        'sync_error -> action=$action ${error.code ?? 'request_failed'}: ${error.message}',
      );
    }
  }

  Future<bool> _flushPendingDeactivateIfNeeded(
    _Operation op, {
    bool retry = true,
  }) async {
    final reason = _normalizeNullable(
      _read(op.scope, _storagePendingDeactivateReason),
    );
    if (reason == null) return true;
    if (!op.backend.isReadyForScopedRequests) return false;
    final revision = _store!.revision(op.scope);
    final invalid = reason == 'token_invalid';
    try {
      final response = await _backendClient
          .postTo(op.backend, PushBackendClient.deactivateInstallationPath, {
            'installation_id': installationId,
            'user_id': _normalizeNullable(
              _read(op.scope, _storagePendingDeactivateUserId),
            ),
            'reason': reason,
            'deactivated_at': _read(op.scope, 'deactivatedAt') ?? _nowIso8601(),
          });
      final data = response['data'];
      if (data is Map &&
          (data['processed'] == false ||
              !invalid && data['installation_deactivated'] == false)) {
        if (_store!.revision(op.scope) != revision) return false;
        _lastError = const PushKitException(
          code: 'push_deactivate_unconfirmed',
          message: 'The server did not confirm deactivation.',
        );
        _appendEvent('push_deactivate_unconfirmed');
        // A later explicit login can supersede an unconfirmed logout, but
        // only its accepted upsert may clear the durable pending operation.
        return !invalid &&
            retry &&
            _session(op.scope).loginPending &&
            _current(op);
      }
    } on PushBackendClientException catch (error) {
      if (error.code != '4001004') {
        _appendEvent(
          'pending_deactivate_error -> ${error.code ?? 'request_failed'}: ${error.message}',
        );
        return false;
      }
    }
    if (!await _persistLastSync(
      op.scope,
      expected: revision,
      action: retry ? 'deactivate_retry:$reason' : 'deactivate:$reason',
      changes: {
        if (!invalid)
          _storageInstallationStatus: _installationStatusDeactivated,
        _storagePendingDeactivateReason: null,
        _storagePendingDeactivateUserId: null,
        'deactivatedAt': null,
      },
    )) {
      return false;
    }
    if (_lastError?.code == 'push_deactivate_unconfirmed') _lastError = null;
    _appendEvent('pending_deactivate_flushed -> reason=$reason');
    return true;
  }

  Map<String, Object?> _buildInstallationPayload({
    required PushPlatformInfo info,
    required PushTokenResult? tokenResult,
    required String? userId,
    required String installationStatus,
    required String lastSeenAt,
  }) {
    return <String, Object?>{
      'installation_id': installationId,
      'user_id': userId,
      'app_version':
          _normalizeNullable(config.appVersionProvider?.call()) ??
          info.appVersion,
      'build_number':
          _normalizeNullable(config.buildNumberProvider?.call()) ??
          info.buildNumber,
      'platform': info.platform.name,
      'active_provider': info.activeProvider,
      if (tokenResult != null) ...{
        'provider': tokenResult.provider,
        'push_token': _normalizeNullable(tokenResult.token),
        if (tokenResult.provider == 'apns' &&
            _normalizeNullable(tokenResult.token) != null)
          'apns_environment': tokenResult.apnsEnvironment!.name,
        'token_status': _resolveTokenStatus(tokenResult),
        'token_updated_at': tokenResult.lastUpdatedAt
            ?.toUtc()
            .toIso8601String(),
      },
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
      // The server compares this to deactivated_at for late requests.
      'last_seen_at': lastSeenAt,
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

  String? get _currentUserId {
    if (config.session case final session?) {
      final id = session.value.userId;
      return id == '' ? null : id;
    }
    return _normalizeNullable(config.currentUserIdProvider?.call());
  }

  bool _matchesPlatform(PushPlatformInfo info, PushTokenResult token) {
    if (info.platform == PushPlatform.ios || token.provider == 'apns') {
      return info.platform == PushPlatform.ios &&
          token.provider == 'apns' &&
          info.apnsEnvironment != null &&
          token.apnsEnvironment == info.apnsEnvironment;
    }
    return info.platform == PushPlatform.android &&
        token.apnsEnvironment == null;
  }

  void _rejectEnvironment() {
    _tokenResult = null;
    _awaitingMatchingToken = true;
    _lastError = const PushKitException(
      code: 'apns_environment_mismatch',
      message: 'APNs environment is missing or does not match the running app.',
    );
    _appendEvent('token_deferred -> apns_environment_mismatch');
  }

  void _checkCurrentEnvironment() {
    final info = _platformInfo;
    final token = _tokenResult;
    if (info != null && token != null && !_matchesPlatform(info, token)) {
      _rejectEnvironment();
    }
  }

  bool _canRegister(
    String scope,
    PushPlatformInfo info,
    PushTokenResult? token,
  ) {
    if (info.platform == PushPlatform.ios && info.apnsEnvironment == null ||
        token != null && !_matchesPlatform(info, token)) {
      _rejectEnvironment();
      return false;
    }
    if (_read(scope, 'invalidToken') != null) return false;
    // Even tokenless upserts can rebind a previous user's APNs token.
    if (info.platform == PushPlatform.ios &&
        token == null &&
        (_read(scope, 'needsApnsToken') != null ||
            _read(scope, 'snapshot') != null)) {
      return false;
    }
    return !_awaitingMatchingToken;
  }

  void _selectToken(String scope) {
    if (_tokenScope != scope) {
      _tokenScope = scope;
      _tokenResult = null;
      _awaitingMatchingToken = false;
    }
    final invalid = _read(scope, 'invalidToken');
    if (invalid != null) {
      _tokenResult = null;
      if (_managed == null || invalid.isEmpty) return;
    }
    final raw = _read(scope, 'snapshot');
    if (raw == null || _awaitingMatchingToken) return;
    try {
      final cached = PushTokenResult.fromMap(
        jsonDecode(raw) as Map<String, dynamic>,
      );
      if (!_hasUsableToken(cached) || cached.token == invalid) return;
      if (!_matchesPlatform(_platformInfo!, cached)) {
        _tokenResult = null;
        _awaitingMatchingToken = true;
        return;
      }
      _tokenResult = cached;
    } on FormatException {
      _appendEvent('ignored invalid token snapshot');
    } on TypeError {
      _appendEvent('ignored invalid token snapshot');
    }
  }

  Future<void> _onRefresh(PushTokenResult token) async {
    if (_managed case final sync?) return sync.run(refresh: token);
    final op = _capture();
    final revision = ++_tokenRevision;
    if (!await _prepare(op) || !_current(op)) return;
    await refreshPlatformInfo();
    if (!await _acceptToken(op, token, revision, op.order)) return;
    _appendEvent(
      'token_refresh -> provider=${token.provider} available=${token.available}',
    );
    await _syncInstallationState(
      op,
      forceUpsert: true,
      reason: 'token_refresh_stream',
    );
  }

  Future<bool> _acceptToken(
    _Operation op,
    PushTokenResult token,
    int revision,
    int order,
  ) async {
    if (_disposed || revision != _tokenRevision) return false;
    var accepted = false;
    await _withState(op, (session) async {
      if (revision != _tokenRevision ||
          order < session.lastTokenOrder ||
          !_acceptsOwner(op) ||
          _later(_read(op.scope, 'tokenAt'), op.at) ||
          !session.acceptsUser(op.userId)) {
        return;
      }
      final info = _platformInfo!;
      _selectToken(op.scope);
      if (!_hasUsableToken(token)) {
        if (!_hasUsableToken(_tokenResult) &&
            info.platform != PushPlatform.ios) {
          _tokenResult = token;
        }
      } else {
        if (!_matchesPlatform(info, token)) {
          _rejectEnvironment();
          return;
        }
        if (_read(op.scope, 'invalidToken') == token.token) return;
        final snapshot = encodePushSnapshot(token);
        if (op.scope.isNotEmpty &&
            snapshot != _read(op.scope, 'snapshot') &&
            !await _save(op.scope, {
              'snapshot': snapshot,
              'invalidToken': null,
              'tokenAt': op.at,
              'needsApnsToken': null,
            })) {
          return;
        }
        session.lastTokenOrder = order;
        _awaitingMatchingToken = false;
        if (_lastError?.code == 'apns_environment_mismatch') _lastError = null;
        _tokenResult = token;
      }
      accepted = true;
    });
    return accepted && _current(op) && revision == _tokenRevision;
  }

  Future<bool> _refreshTokenSnapshot(
    _Operation op, {
    bool silent = false,
  }) async {
    final revision = _tokenRevision;
    final order = ++_order;
    try {
      final token = await _pushKit.getToken();
      if (!_current(op)) return false;
      await refreshPlatformInfo();
      final accepted = await _acceptToken(op, token, revision, order);
      notifyListeners();
      return accepted;
    } on PushKitException catch (error) {
      if (!_current(op)) return false;
      _lastError = error;
      if (!silent) {
        _appendEvent('token_error -> ${error.code}: ${error.message}');
      }
      notifyListeners();
      return false;
    }
  }

  bool _hasUsableToken(PushTokenResult? token) =>
      token != null &&
      token.available &&
      _normalizeNullable(token.token) != null &&
      _normalizeNullable(token.provider) != null;

  Future<bool> _persistLastSync(
    String scope, {
    required String action,
    required int expected,
    required Map<String, String?> changes,
  }) async {
    final saved = await _save(scope, {
      ...changes,
      _storageLastSyncAt: _nowIso8601(),
      _storageLastSyncAction: action,
    }, expected: expected);
    if (saved) {
      if (_lastError?.code == 'push_deactivate_unconfirmed' &&
          changes[_storagePendingDeactivateReason] == null) {
        _lastError = null;
      }
      notifyListeners();
    }
    return saved;
  }

  String _readInstallationStatus(String scope) {
    if (_pendingStops.keys.any(
          (stop) => !stop.invalid && stop.scope == scope,
        ) ||
        _read(scope, _storagePendingDeactivateReason) == 'logout') {
      return _installationStatusDeactivated;
    }
    return _read(scope, _storageInstallationStatus) ??
        _installationStatusActive;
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
    if (_disposed ||
        !config.autoRequestPermission ||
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
    if (_disposed ||
        !config.autoRequestPermission ||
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
    if (_managed case final sync?) return sync.run();
    final op = _capture();
    if (!await _prepare(op) || !_current(op)) return;
    final previous = _permissionStatus;
    await refreshPlatformInfo();
    if (!_current(op)) return;
    await _refreshTokenSnapshot(op, silent: true);
    if (config.autoRefreshTokenOnResume &&
        _current(op) &&
        _shouldRefreshTokenAfterPermissionChange(previous)) {
      await _fetchToken(op, syncAfterFetch: false, silent: true);
    }
    await _syncInstallationState(
      op,
      forceUpsert: _hasUsableToken(_tokenResult),
      reason: 'app_resumed',
    );
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _managed?.dispose();
    config.session?.removeListener(_accountChanged);
    _listeners.remove(this);
    _pendingLogin = null;
    if (_store != null && _lastTarget != null) {
      _cancelPendingLogin(_session(_lastTarget!.scope));
    }
    _disposed = true;
    _started = false;
    WidgetsBinding.instance.removeObserver(this);
    _messageSubscription?.cancel();
    _tapSubscription?.cancel();
    _tokenRefreshSubscription?.cancel();
    _errorSubscription?.cancel();
    super.dispose();
  }
}
