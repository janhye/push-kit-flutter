import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:push_kit_platform_interface/push_kit_platform_interface.dart';

import 'push_backend_client.dart';
import 'push_banner.dart';
import 'push_kit_support_config.dart';
import 'push_binding_stub.dart' if (dart.library.io) 'push_binding_native.dart';

/// A null result or an exception means temporarily unavailable.
typedef PushResolver = FutureOr<PushContext?> Function(PushSession session);

/// Read before binding when an app-specific migration needs corroboration
/// from pre-0.9 preferences. Never exposes tokens or any post-migration mirror.
final class PushLegacyInstallation {
  PushLegacyInstallation._(this.installationId, Map<String, String> values)
    : lastUserId = values['push.last_synced_user_id'],
      pendingUserId = values['push.pending_deactivate_user_id'],
      pendingReason = values['push.pending_deactivate_reason'],
      status = values['push.installation_status'],
      hasSynced = values['push.has_synced'] == 'true';
  final String installationId;
  final String? lastUserId, pendingUserId, pendingReason, status;
  final bool hasSynced;

  static Future<PushLegacyInstallation?> capture() async {
    final values = await readLegacyPush();
    final id = values?['push.installation_id'];
    if (values == null ||
        values['push.migrated_v1'] == 'true' ||
        id == null ||
        id.trim().isEmpty) {
      return null;
    }
    return PushLegacyInstallation._(id, values);
  }
}

/// Verified business identity and an app-scoped ingest credential.
final class PushContext {
  const PushContext.user(String id, PushBackendConfig config)
    : userId = id,
      backend = config;
  const PushContext.anonymous(PushBackendConfig config)
    : userId = null,
      backend = config;
  const PushContext.disabled() : userId = null, backend = null;

  final String? userId;
  final PushBackendConfig? backend;

  /// Only pass the push configuration returned for this business session.
  /// Only enable allowAnonymous for an endpoint whose missing recipient
  /// explicitly means public notifications. Malformed IDs are never public.
  static PushContext? fromIngest(
    Object? data, {
    String? userId,
    bool allowAnonymous = false,
  }) {
    final config = PushBackendConfig.fromIngest(data);
    if (data is! Map || config == null) return null;
    final raw = data['user_id'];
    if (raw != null && raw is! int && raw is! String) return null;
    final id = raw?.toString() ?? userId;
    if (id == null && allowAnonymous) return PushContext.anonymous(config);
    if (id == null || id.trim().isEmpty || userId != null && id != userId) {
      return null;
    }
    return PushContext.user(id, config);
  }

  PushContext? _snapshot() {
    final config = backend?.snapshot();
    if (config == null) return const PushContext.disabled();
    if (!config.isReadyForIngest) {
      return null;
    }
    final id = userId;
    if (id == null) return PushContext.anonymous(config);
    if (id.trim().isEmpty) return null;
    return PushContext.user(id, config);
  }
}

/// An application-lifetime subscription. Disposing it is not a logout.
final class PushBinding {
  PushBinding({
    required ValueListenable<PushSession> session,
    required PushResolver resolve,
    PushBackendClient? backendClient,
    PushMigration? migration,
    String installationIdPrefix = 'push-installation',
    bool retainIngestKey = true,
    bool autoRequestPermission = true,
    GlobalKey<NavigatorState>? navigatorKey,
    PushForegroundMessageHandler? onForegroundMessage,
    FutureOr<void> Function(PushTapEvent)? onNotificationTap,
  }) : _account = BindingSession(session, resolve) {
    if (!supportsBinding) return;
    _account.addListener(_banner.dismiss);
    _service = startBinding(
      PushKitSupportConfig(
        session: _account,
        loadBackend: _account.load,
        backendClient: backendClient,
        migration: migration,
        installationIdPrefix: installationIdPrefix,
        retainIngestKey: retainIngestKey,
        autoRequestPermission: autoRequestPermission,
        onForegroundMessage: (message) {
          if (navigatorKey != null) {
            _banner.show(
              navigatorKey,
              message,
              () => _service?.openForegroundMessage(message),
            );
          }
          return onForegroundMessage?.call(message);
        },
        onNotificationTap: onNotificationTap,
      ),
    );
    _account.listen();
  }

  final BindingSession _account;
  final _banner = PushBanner();
  BindingDriver? _service;
  bool _disposed = false;

  /// Remove only this binding's Android foreground banner.
  void dismissBanner() => _banner.dismiss();

  /// Optional explicit refresh after a configuration or feature-flag change.
  Future<void> refresh() async {
    final service = _service;
    if (_disposed || service == null) return;
    _account.discardCachedResult();
    _banner.dismiss();
    if (!_account.resumeIfDisabled()) await service.handleBackendConfigReady();
    await ready;
  }

  Future<void> get ready async {
    while (!_disposed && _service != null) {
      final pending = _service!.ready;
      await pending;
      if (identical(pending, _service!.ready)) return;
    }
  }

  bool get hasPendingLogout => _service?.hasPendingLogout ?? false;
  String get installationId => _service?.installationId ?? '';
  PushKitException? get lastError => _service?.lastError;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _banner.dismiss();
    _service?.dispose();
    _account.dispose();
  }
}

typedef BindingResult = ({PushBackendConfig? config, PushSession? replacement});

/// A lookup never publishes an account itself. The managed queue commits
/// the verified result only if the originating attempt still owns the session.
final class BindingSession extends ValueNotifier<PushSession> {
  BindingSession(this.source, this._resolve)
    : super(supportsBinding ? source.value : const PushSession.restoring());
  final ValueListenable<PushSession> source;
  final PushResolver _resolve;
  PushBackendConfig? _verifiedConfig;
  bool _listening = false;
  PushSession? _input;
  PushSession? _privateRecipient;
  // Reject conflicting personal identities before either registration
  // or retirement can modify the installed account.
  bool acceptsLogin(PushSession state, String? savedRecipient) {
    if (state.loginId == null) return true;
    if (savedRecipient != null) {
      _privateRecipient = PushSession.user(
        savedRecipient,
        loginId: state.loginId,
      );
    }
    return state.userId == null ||
        _privateRecipient == null ||
        state.loginId != _privateRecipient!.loginId ||
        state.userId == _privateRecipient!.userId;
  }

  void _rememberRecipient(PushSession state) {
    if (state.restoring && !state.needsIdentity) return;
    if (state.userId != null) {
      if (acceptsLogin(state, null)) _privateRecipient = state;
    } else if (state.loginId == null ||
        state.loginId != _privateRecipient?.loginId) {
      _privateRecipient = null;
    }
  }

  void listen() {
    _listening = true;
    _input = value;
    _rememberRecipient(value);
    source.addListener(_changed);
  }

  void _changed({bool force = false}) {
    final next = source.value;
    if (!force && next.loginId != null && _input?.sameAs(next) == true) return;
    _input = next;
    _rememberRecipient(next);
    // A delayed profile can make an already resolved login explicit.
    if (!force && next.loginId != null && value.sameAs(next)) return;
    _verifiedConfig = null;
    value = next;
  }

  PushSession? get disabledLogin =>
      !value.active && !value.restoring && _input?.loginId != null
      ? _input
      : null;

  void discardCachedResult() => _verifiedConfig = null;

  bool resumeIfDisabled() {
    if (value.active ||
        value.restoring ||
        !source.value.active && !source.value.needsIdentity) {
      return false;
    }
    _changed(force: true);
    return true;
  }

  Future<PushBackendConfig?> load(PushSession state) async =>
      (await lookup(state)).config;

  Future<BindingResult> lookup(PushSession state) async {
    const unavailable = (config: null, replacement: null);
    if (!identical(value, state)) return unavailable;
    if (_verifiedConfig case final config?) {
      _verifiedConfig = null;
      return (config: config, replacement: null);
    }
    final login = _input ?? state;
    final known = _privateRecipient?.userId;
    final result = (await _resolve(login))?._snapshot();
    if (result == null) return unavailable;
    if (result.backend == null) {
      return (config: null, replacement: const PushSession.signedOut());
    }
    final id = result.userId;
    if (id != null && known != null && id != known) return unavailable;
    if (state.needsIdentity || id != state.userId) {
      if (!login.needsIdentity) return unavailable;
      final replacement = id == null
          ? PushSession.anonymous(loginId: login.loginId)
          : PushSession.user(id, loginId: login.loginId);
      return (config: result.backend, replacement: replacement);
    }
    return (config: result.backend, replacement: null);
  }

  bool publish(BindingResult result) {
    final next = result.replacement!;
    // A formerly unresolved account may have supplied the exact profile
    // during this lookup. Its explicit audience takes precedence.
    final input = _input;
    if (next.active &&
        input != null &&
        !input.needsIdentity &&
        !input.sameAs(next)) {
      return false;
    }
    _verifiedConfig = result.config;
    if (next.userId != null) _rememberRecipient(next);
    value = next;
    return true;
  }

  @override
  void dispose() {
    if (_listening) source.removeListener(_changed);
    super.dispose();
  }
}

/// Common surface for a managed service without importing native storage on web.
abstract interface class BindingDriver {
  Future<void> openForegroundMessage(PushMessage message);
  Future<void> handleBackendConfigReady({String reason});
  Future<void> get ready;
  bool get hasPendingLogout;
  String get installationId;
  PushKitException? get lastError;
  void dispose();
}
