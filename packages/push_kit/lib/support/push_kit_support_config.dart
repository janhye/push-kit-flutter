import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:push_kit/push_kit.dart';

typedef PushStringValueProvider = String? Function();
typedef PushForegroundMessageHandler =
    FutureOr<void> Function(PushMessage message);

/// The business app owns this state. A missing account during startup is
/// different from an explicit sign-out. Use a non-secret login ID if the
/// same user can start another session without an intervening sign-out.
@immutable
class PushSession {
  /// Project an existing auth notifier without adding login/logout hooks.
  /// Supply a distinct, stable loginId for successive logins of the same ID.
  static ValueListenable<PushSession> watch(
    Listenable auth,
    PushSession Function() read,
  ) => _AuthChanges(auth, read);

  /// A verified business login whose push recipient still needs to be loaded.
  /// PushKit.bind will resolve this state, including after an offline start.
  const PushSession.authenticated({required String loginId})
    : assert(loginId != ''),
      loginId = loginId,
      userId = null,
      active = false,
      restoring = true,
      needsIdentity = true;

  const PushSession.user(String id, {this.loginId})
    : needsIdentity = false,
      userId = id,
      active = true,
      restoring = false;
  const PushSession.anonymous({this.loginId})
    : needsIdentity = false,
      userId = null,
      active = true,
      restoring = false;
  const PushSession.signedOut()
    : needsIdentity = false,
      userId = null,
      loginId = null,
      active = false,
      restoring = false;
  const PushSession.restoring()
    : needsIdentity = false,
      userId = null,
      loginId = null,
      active = false,
      restoring = true;

  final String? userId;
  final String? loginId;
  final bool active;
  final bool restoring;
  final bool needsIdentity;

  /// True if these snapshots refer to the same login and resolution state.
  bool sameAs(PushSession other) =>
      active == other.active &&
      restoring == other.restoring &&
      needsIdentity == other.needsIdentity &&
      userId == other.userId &&
      loginId == other.loginId;
}

final class _AuthChanges extends ChangeNotifier
    implements ValueListenable<PushSession> {
  _AuthChanges(this._auth, this._read);
  final Listenable _auth;
  final PushSession Function() _read;
  PushSession? _last;

  @override
  PushSession get value => _last ?? _read();
  @override
  void addListener(VoidCallback listener) {
    if (!hasListeners) {
      _last = _read();
      _auth.addListener(_update);
    }
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      _auth.removeListener(_update);
      _last = null;
    }
  }

  void _update() {
    final previous = value, next = _read();
    if (previous.sameAs(next)) return;
    _last = next;
    notifyListeners();
  }
}

/// An app-owned, previously verified registration or pending logout. Supply
/// additional entries for rotated credentials at the same destination.
class PushLegacyBinding {
  const PushLegacyBinding({
    required this.installationId,
    required this.config,
    required this.userId,
    this.logoutAt,
  });
  final String installationId;
  final PushBackendConfig config;
  final String? userId;
  final DateTime? logoutAt;
}

/// Called after durable import. Remove only records included for this install.
/// Both loading and removal must be safe to repeat after an interruption.
class PushLegacyBindings {
  const PushLegacyBindings(this.records, {this.onImported});
  final List<PushLegacyBinding> records;
  final Future<void> Function()? onImported;
}

typedef PushLegacyLoader =
    Future<PushLegacyBindings> Function(String installationId);

/// Optional compatibility policy for an existing app. Never infer ownership
/// from a user ID shared by different environments.
final class PushMigration {
  const PushMigration({
    this.originalBackend,
    this.canAdopt,
    this.canAdoptPublic,
    this.loadBindings,
    this.businessExpiryReasons = const {},
  });

  /// Optional known pre-upgrade environment, including its dedicated app
  /// ingest key. Only needed for exits before a business login can resolve.
  final PushBackendConfig? originalBackend;
  final bool Function()? canAdopt;

  /// Confirm original environment and absence of private app-owned jobs.
  final bool Function()? canAdoptPublic;
  final PushLegacyLoader? loadBindings;

  /// Only for apps where these historical values meant a business logout.
  final Set<String> businessExpiryReasons;
}

class PushKitSupportConfig {
  PushKitSupportConfig({
    PushBackendClient? backendClient,
    this.loadBackend,
    this.currentUserIdProvider,
    this.session,
    this.retainIngestKey = false,
    PushLegacyLoader? loadLegacyBindings,
    bool migrateAuthenticatedInstallation = false,
    this.migration,
    this.appVersionProvider,
    this.buildNumberProvider,
    this.localeProvider,
    this.timezoneProvider,
    this.onForegroundMessage,
    this.onNotificationTap,
    this.installationIdPrefix = 'push-installation',
    this.autoRequestPermission = true,
    this.autoRefreshTokenOnResume = true,
    this.maxEventLogEntries = 40,
  }) : loadLegacyBindings = loadLegacyBindings ?? migration?.loadBindings,
       _migrateAuthenticatedInstallation = migrateAuthenticatedInstallation,
       backendClient =
           backendClient ??
           (loadBackend != null && session != null
               ? PushBackendClient(
                   config: PushBackendConfig(
                     baseUrl: '',
                     tenantId: '',
                     appId: '',
                   ),
                 )
               : throw ArgumentError(
                   'Provide backendClient or session with loadBackend.',
                 )) {
    if (this.loadLegacyBindings != null &&
        (!retainIngestKey || session == null)) {
      throw ArgumentError('Legacy import requires managed key retention.');
    }
    if (session == null && loadBackend != null ||
        session != null && currentUserIdProvider != null) {
      throw ArgumentError('Use one session source for push registration.');
    }
  }

  /// Fetch configuration for the given active session. A result arriving after
  /// an account change cannot be used for another account.
  final Future<PushBackendConfig?> Function(PushSession session)? loadBackend;

  /// Enables conditional registration. Update this listenable on sign-in,
  /// account changes and sign-out. Existing configurations use the legacy API.
  final ValueListenable<PushSession>? session;

  /// For a dedicated app ingest key only. Keeps a scoped copy in Keychain /
  /// Keystore so logout can finish after the app clears its own settings.
  final bool retainIngestKey;

  /// Import only authenticated records scoped to the original installation.
  /// An explicit loader takes precedence over [PushMigration.loadBindings].
  final PushLegacyLoader? loadLegacyBindings;

  /// Opt in only if the app's authenticated configuration is authoritative
  /// for its pre-0.9 installation. Unrelated exits are never sent on login.
  final PushMigration? migration;
  final bool _migrateAuthenticatedInstallation;
  bool get migrateAuthenticatedInstallation =>
      migration?.canAdopt?.call() ?? _migrateAuthenticatedInstallation;

  final PushBackendClient backendClient;
  final PushStringValueProvider? currentUserIdProvider;
  final PushStringValueProvider? appVersionProvider;
  final PushStringValueProvider? buildNumberProvider;
  final PushStringValueProvider? localeProvider;
  final PushStringValueProvider? timezoneProvider;
  final PushForegroundMessageHandler? onForegroundMessage;
  final FutureOr<void> Function(PushTapEvent event)? onNotificationTap;
  final String installationIdPrefix;
  final bool autoRequestPermission;
  final bool autoRefreshTokenOnResume;
  final int maxEventLogEntries;
}
