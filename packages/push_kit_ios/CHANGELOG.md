## 0.11.0

- Align the iOS package with Push Kit 0.11.0. The existing APNs session and presentation channels are unchanged.

## 0.10.0

- Check the recipient before foreground presentation and remove delivered remote notifications on logout.
- Keep the APNs registration timestamp across cached reads and handle launch notifications with the current Flutter delegate signature.

## 0.9.0

- Resolve the APNs environment, expose signed app version metadata and provide an app-private directory excluded from backup.

## 0.8.0

- Add Swift Package Manager support using Flutter's iOS plugin package layout.
- Move iOS source and privacy manifest into `ios/push_kit_ios/Sources/push_kit_ios`.
- Keep CocoaPods compatibility by pointing the podspec at the shared SwiftPM source layout.

## 0.0.1

* TODO: Describe initial release.
