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
