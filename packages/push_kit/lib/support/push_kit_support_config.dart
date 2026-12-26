import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:push_kit/push_kit.dart';

import 'push_backend_client.dart';

typedef PushStringValueProvider = String? Function();
typedef PushForegroundMessageHandler =
    FutureOr<void> Function(PushMessage message);

/// The business app owns this state. A missing account during startup is
/// different from an explicit sign-out. Use a non-secret login ID if the
/// same user can start another session without an intervening sign-out.
@immutable
class PushSession {
  const PushSession.user(String id, {this.loginId})
    : userId = id,
      active = true,
      restoring = false;
  const PushSession.anonymous()
    : userId = null,
      loginId = null,
      active = true,
      restoring = false;
  const PushSession.signedOut()
    : userId = null,
      loginId = null,
      active = false,
      restoring = false;
  const PushSession.restoring()
    : userId = null,
      loginId = null,
      active = false,
      restoring = true;

  final String? userId;
  final String? loginId;
  final bool active;
  final bool restoring;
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

class PushKitSupportConfig {
  PushKitSupportConfig({
    PushBackendClient? backendClient,
    this.loadBackend,
    this.currentUserIdProvider,
    this.session,
    this.retainIngestKey = false,
    this.loadLegacyBindings,
    this.migrateAuthenticatedInstallation = false,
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
  }) : backendClient =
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
    if (loadLegacyBindings != null && (!retainIngestKey || session == null)) {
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
  final PushLegacyLoader? loadLegacyBindings;

  /// Opt in only if the app's authenticated configuration is authoritative
  /// for its pre-0.9 installation. Unrelated exits are never sent on login.
  final bool migrateAuthenticatedInstallation;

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
