## 0.11.0

- Bind once with `PushKit.bind`, `PushSession.watch` and `PushContext`. Verified asynchronous identity resolution shares the managed retry queue. Web uses an inert binding.
- Resume pending exits independently of missing identity. Fence stale replies, prevent implicit anonymous registration and preserve the 0.10 managed and earlier APIs.
- Add scoped migration policies, read-only legacy installation snapshots, optional Android banners and [shared integration fixtures](../push_kit_testing/README.md).
- The new entry point retains dedicated ingest keys by default. Read the [setup and upgrade guide](docs/push_kit/managed_sessions.md) before enabling it.

## 0.10.0

- Pass a `ValueListenable<PushSession>` to opt in to conditional registration, durable logout and verified foreground/tap callbacks. Existing configurations keep their legacy routes.
- Preserve installed IDs, scoped token timestamps and pending operations across restarts. Support asynchronous backend configuration and optional secure storage for a dedicated app ingest key.
- Import verified legacy app journals with `loadLegacyBindings` and handle pre-0.9 authenticated upgrades with `migrateAuthenticatedInstallation`. Unverifiable entries stay local.
- Enable this mode after deploying the conditional API and migration 000018. See [the migration guide](docs/push_kit/managed_sessions.md).

## 0.9.0

- Preserve logout across service instances and retry after storage recovery. Resume an explicit login when a matching token arrives.
- Serialize storage writes across engines and reject stale responses. Keep pending actions and notification receipts scoped to the original backend, tenant, app and account.
- Distinguish logout from token invalidation and retain unconfirmed logout requests.
- Keep a minimal 0.8 rollback mirror after migration. Added `prepareForRollback()` for single-target production apps. See the upgrade guide for older client limitations.
- Persist installation state before registration and migrate legacy IDs. Isolate APNs snapshots by environment and report native app versions by default.

## 0.8.0

- Migrate the workspace to Flutter SDK 3.44.2.
- Add Swift Package Manager support for the iOS implementation and switch example iOS apps away from CocoaPods.
- Update Android Gradle configuration for Flutter 3.44 built-in Kotlin handling and remove direct KGP application from local plugin modules.
- Align example Android minSdk with the Android implementation requirement.

## 0.0.1

* TODO: Describe initial release.
