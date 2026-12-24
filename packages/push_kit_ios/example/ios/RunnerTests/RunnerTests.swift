import Flutter
import UIKit
import XCTest
import push_kit_ios

final class RunnerTests: XCTestCase {
  func testNativeRegistrationAndMetadata() {
    let plugin = PushKitIosPlugin()
    plugin.application(UIApplication.shared, didRegisterForRemoteNotificationsWithDeviceToken: Data([1, 0xab, 0]))
    for name in ["getPlatformInfo", "getToken"] {
      let done = expectation(description: name)
      plugin.handle(FlutterMethodCall(methodName: name, arguments: nil)) { result in
        defer { done.fulfill() }
        guard let fields = result as? [String: Any] else { return XCTFail("Missing native response") }
        #if targetEnvironment(simulator)
        XCTAssertEqual(fields["apnsEnvironment"] as? String, "sandbox")
        #endif
        if name == "getToken" {
          XCTAssertEqual(fields["provider"] as? String, "apns")
          XCTAssertEqual(fields["token"] as? String, "01ab00")
        } else {
          XCTAssertEqual(fields["appVersion"] as? String, Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
          XCTAssertEqual(fields["buildNumber"] as? String, Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        }
      }
      waitForExpectations(timeout: 1)
    }
  }
}
