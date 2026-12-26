import Flutter
import UIKit
import UserNotifications

public class PushKitIosPlugin: NSObject, FlutterPlugin, FlutterStreamHandler, UNUserNotificationCenterDelegate {
  private enum Channel {
    static let method = "com.chinasky.pushkit/methods"
    static let messages = "com.chinasky.pushkit/events/messages"
    static let taps = "com.chinasky.pushkit/events/notification_taps"
    static let tokenRefreshes = "com.chinasky.pushkit/events/token_refreshes"
    static let errors = "com.chinasky.pushkit/events/errors"
  }

  private let messageEvents = BufferedEventStreamHandler()
  private let tapEvents = BufferedEventStreamHandler()
  private let tokenRefreshEvents = BufferedEventStreamHandler()
  private let errorEvents = BufferedEventStreamHandler()

  private var permissionStatus = "notDetermined"
  private var supportStatus = "notInitialized"
  private var isInitialized = false
  private var apnsToken: String?
  private var tokenUpdatedAt: Int?
  private static let managedKey = "com.chinasky.pushkit.managed"
  private var managed = UserDefaults.standard.bool(forKey: PushKitIosPlugin.managedKey)
  private var active = false
  private var recipient: String?
  private var lastRegistrationError: [String: Any]?
  private var launchTapPayload: [String: Any]?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = PushKitIosPlugin()
    let methodChannel = FlutterMethodChannel(name: Channel.method, binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: methodChannel)
    registrar.addApplicationDelegate(instance)

    let messageChannel = FlutterEventChannel(name: Channel.messages, binaryMessenger: registrar.messenger())
    messageChannel.setStreamHandler(instance.messageEvents)

    let tapChannel = FlutterEventChannel(name: Channel.taps, binaryMessenger: registrar.messenger())
    tapChannel.setStreamHandler(instance.tapEvents)

    let tokenRefreshChannel = FlutterEventChannel(name: Channel.tokenRefreshes, binaryMessenger: registrar.messenger())
    tokenRefreshChannel.setStreamHandler(instance.tokenRefreshEvents)

    let errorChannel = FlutterEventChannel(name: Channel.errors, binaryMessenger: registrar.messenger())
    errorChannel.setStreamHandler(instance.errorEvents)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "init":
      isInitialized = true
      updateNotificationCenterDelegate()
      DispatchQueue.main.async {
        UIApplication.shared.registerForRemoteNotifications()
      }
      result(buildPlatformInfo())
    case "isSupported":
      result(buildPlatformInfo()["supportStatus"])
    case "requestPermission":
      requestPermission(result: result)
    case "getToken":
      result(buildTokenResult())
    case "updatePushPresentation":
      guard let options = call.arguments as? [String: Any] else {
        result(FlutterError(code: "invalid_presentation", message: nil, details: nil))
        return
      }
      managed = true
      UserDefaults.standard.set(true, forKey: Self.managedKey)
      active = options["active"] as? Bool == true
      recipient = options["user"] as? String
      if options["clear"] as? Bool == true {
        let center = UNUserNotificationCenter.current()
        let cutoff = Date()
        center.getDeliveredNotifications { notifications in
          let ids = notifications.filter {
            $0.date <= cutoff && $0.request.trigger is UNPushNotificationTrigger
          }.map { $0.request.identifier }
          if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
      }
      result(nil)
    case "getPushStorageDirectory":
      do {
        var directory = try FileManager.default.url(
          for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
          .appendingPathComponent("PushKit", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        result(directory.path)
      } catch {
        result(FlutterError(code: "push_storage_unavailable", message: "Cannot open private app storage.", details: nil))
      }
    case "getPlatformInfo":
      result(buildPlatformInfo())
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  public func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [AnyHashable: Any]
  ) -> Bool {
    updateNotificationCenterDelegate()
    if let remoteNotification = launchOptions[UIApplication.LaunchOptionsKey.remoteNotification] as? [AnyHashable: Any] {
      launchTapPayload = buildTapEvent(from: remoteNotification, actionIdentifier: nil, launchedFromTerminated: true)
    }
    return true
  }

  public func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    let token = deviceToken.map { String(format: "%02x", $0) }.joined()
    apnsToken = token
    tokenUpdatedAt = Int(Date().timeIntervalSince1970 * 1000)
    supportStatus = "supported"
    lastRegistrationError = nil
    let payload = buildTokenResult()
    tokenRefreshEvents.emit(payload)
  }

  public func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    supportStatus = "unavailable"
    lastRegistrationError = [
      "code": "apns_registration_failed",
      "message": error.localizedDescription,
      "details": ["domain": (error as NSError).domain, "code": (error as NSError).code],
      "supportStatus": "unavailable",
    ]
    errorEvents.emit(lastRegistrationError)
  }

  public func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    let remote = notification.request.trigger is UNPushNotificationTrigger
    if managed && remote && (!active || !PushRecipient.matches(notification.request.content.userInfo, user: recipient)) {
      completionHandler([])
      return
    }
    if !managed || remote {
      messageEvents.emit(buildMessage(from: notification.request.content.userInfo, wasForeground: true))
    }
    if #available(iOS 14.0, *) {
      completionHandler([.banner, .list, .sound, .badge])
    } else {
      completionHandler([.alert, .sound, .badge])
    }
  }

  public func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    // During a cold launch, Dart checks the restored account before routing.
    if managed && (!(response.notification.request.trigger is UNPushNotificationTrigger) ||
      (active && !PushRecipient.matches(response.notification.request.content.userInfo, user: recipient))) {
      completionHandler()
      return
    }
    tapEvents.emit(
      buildTapEvent(
        from: response.notification.request.content.userInfo,
        actionIdentifier: response.actionIdentifier,
        launchedFromTerminated: false
      )
    )
    completionHandler()
  }

  private func requestPermission(result: @escaping FlutterResult) {
    updateNotificationCenterDelegate()
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { [weak self] granted, error in
      guard let self else { return }
      if let error {
        self.permissionStatus = "denied"
        self.supportStatus = "permissionDenied"
        let payload: [String: Any] = [
          "code": "permission_request_failed",
          "message": error.localizedDescription,
          "supportStatus": "permissionDenied",
        ]
        self.errorEvents.emit(payload)
        result("denied")
        return
      }
      self.permissionStatus = granted ? "authorized" : "denied"
      self.supportStatus = granted ? (self.apnsToken == nil ? "notInitialized" : "supported") : "permissionDenied"
      if granted {
        DispatchQueue.main.async {
          UIApplication.shared.registerForRemoteNotifications()
        }
      }
      result(self.permissionStatus)
    }
  }

  private func updateNotificationCenterDelegate() {
    let center = UNUserNotificationCenter.current()
    center.delegate = self
    center.getNotificationSettings { [weak self] settings in
      guard let self else { return }
      self.permissionStatus = Self.permissionStatus(from: settings.authorizationStatus)
      if self.permissionStatus == "denied" {
        self.supportStatus = "permissionDenied"
      } else if self.apnsToken != nil {
        self.supportStatus = "supported"
      }
    }
    if let launchTapPayload {
      tapEvents.emit(launchTapPayload)
      self.launchTapPayload = nil
    }
  }

  private func buildPlatformInfo() -> [String: Any] {
    let device = UIDevice.current
    let hasToken = !(apnsToken?.isEmpty ?? true)
    let currentSupportStatus: String
    if permissionStatus == "denied" {
      currentSupportStatus = "permissionDenied"
    } else if hasToken {
      currentSupportStatus = "supported"
    } else if let lastRegistrationError {
      currentSupportStatus = lastRegistrationError["supportStatus"] as? String ?? "unavailable"
    } else {
      currentSupportStatus = supportStatus
    }
    supportStatus = currentSupportStatus

    return sanitizeDictionary([
      "platform": "ios",
      "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
      "buildNumber": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
      "apnsEnvironment": ApnsEnvironment.current?.rawValue,
      "manufacturer": "Apple",
      "brand": "Apple",
      "model": device.model,
      "gmsAvailable": false,
      "fcmSupported": false,
      "fcmInitialized": false,
      "fcmTokenAvailable": hasToken,
      "networkDegraded": lastRegistrationError != nil,
      "providerCandidates": [[
        "provider": "apns",
        "available": true,
        "active": true,
        "reason": "native_apns",
        "requiresGms": false,
        "requiresNetwork": true,
      ]],
      "supportStatus": currentSupportStatus,
      "permissionStatus": permissionStatus,
      "activeProvider": "apns",
    ])
  }

  private func buildTokenResult() -> [String: Any] {
    let hasToken = !(apnsToken?.isEmpty ?? true)
    return sanitizeDictionary([
      "token": apnsToken,
      "apnsEnvironment": ApnsEnvironment.current?.rawValue,
      "provider": "apns",
      "supportStatus": hasToken ? "supported" : supportStatus,
      "available": hasToken,
      "lastUpdatedAt": tokenUpdatedAt,
      "errorCode": lastRegistrationError?["code"] as? String,
      "errorMessage": lastRegistrationError?["message"] as? String,
    ])
  }

  private func buildTapEvent(
    from userInfo: [AnyHashable: Any],
    actionIdentifier: String?,
    launchedFromTerminated: Bool
  ) -> [String: Any] {
    return sanitizeDictionary([
      "message": buildMessage(from: userInfo, wasForeground: false),
      "actionIdentifier": actionIdentifier,
      "launchedFromTerminated": launchedFromTerminated,
      "rawPayload": normalize(userInfo),
    ])
  }

  private func buildMessage(
    from userInfo: [AnyHashable: Any],
    wasForeground: Bool
  ) -> [String: Any] {
    let rawPayload = normalize(userInfo)
    let aps = userInfo["aps"] as? [String: Any]
    let alert = aps?["alert"] as? [String: Any]
    let title = alert?["title"] as? String ?? rawPayload["title"] as? String
    let body = alert?["body"] as? String ?? rawPayload["body"] as? String

    return sanitizeDictionary([
      "id": userInfo["message_id"] ?? userInfo["google.message_id"],
      "from": userInfo["from"],
      "collapseKey": userInfo["collapse_key"],
      "sentTime": Int(Date().timeIntervalSince1970 * 1000),
      "data": stringify(userInfo),
      "notification": [
        "title": title,
        "body": body,
        "imageUrl": rawPayload["imageUrl"],
      ],
      "provider": "apns",
      "rawPayload": rawPayload,
      "wasForeground": wasForeground,
    ])
  }

  private func normalize(_ userInfo: [AnyHashable: Any]) -> [String: Any] {
    var payload: [String: Any] = [:]
    for (key, value) in userInfo {
      payload[String(describing: key)] = sanitizeValue(value)
    }
    return payload
  }

  private func sanitizeDictionary(_ dictionary: [String: Any?]) -> [String: Any] {
    var payload: [String: Any] = [:]
    for (key, value) in dictionary {
      payload[key] = sanitizeValue(value)
    }
    return payload
  }

  private func sanitizeValue(_ value: Any?) -> Any {
    guard let value else {
      return NSNull()
    }

    switch value {
    case let string as String:
      return string
    case let number as NSNumber:
      return number
    case let dictionary as [String: Any?]:
      return sanitizeDictionary(dictionary)
    case let dictionary as [String: Any]:
      return sanitizeDictionary(dictionary.mapValues { Optional($0) })
    case let dictionary as [AnyHashable: Any]:
      return normalize(dictionary)
    case let array as [Any]:
      return array.map { sanitizeValue($0) }
    case let date as Date:
      return Int(date.timeIntervalSince1970 * 1000)
    case let url as URL:
      return url.absoluteString
    case is NSNull:
      return NSNull()
    default:
      return String(describing: value)
    }
  }

  private func stringify(_ userInfo: [AnyHashable: Any]) -> [String: String] {
    var payload: [String: String] = [:]
    for (key, value) in userInfo {
      if JSONSerialization.isValidJSONObject(value),
         let bytes = try? JSONSerialization.data(withJSONObject: value),
         let text = String(data: bytes, encoding: .utf8) {
        payload[String(describing: key)] = text
      } else {
        payload[String(describing: key)] = String(describing: value)
      }
    }
    return payload
  }

  private static func permissionStatus(from status: UNAuthorizationStatus) -> String {
    switch status {
    case .authorized:
      return "authorized"
    case .denied:
      return "denied"
    case .provisional:
      return "provisional"
    case .notDetermined:
      return "notDetermined"
    case .ephemeral:
      return "provisional"
    @unknown default:
      return "notDetermined"
    }
  }

  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    return nil
  }
}

private final class BufferedEventStreamHandler: NSObject, FlutterStreamHandler {
  private var sink: FlutterEventSink?
  private var bufferedEvents: [[String: Any]] = []

  func emit(_ payload: [String: Any]?) {
    guard let payload else { return }
    if let sink {
      sink(payload)
    } else {
      bufferedEvents.append(payload)
    }
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    bufferedEvents.forEach { events($0) }
    bufferedEvents.removeAll()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }
}
