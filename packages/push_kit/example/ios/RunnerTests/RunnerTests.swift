import Flutter
import UIKit
import XCTest
import push_kit_ios

final class RunnerTests: XCTestCase {
  func testPrivateStorageIsWritableAndExcludedFromBackup() throws {
    let plugin = PushKitIosPlugin()
    let call = FlutterMethodCall(methodName: "getPushStorageDirectory", arguments: nil)
    let done = expectation(description: "Returned private push storage")
    plugin.handle(call) { value in
      defer { done.fulfill() }
      guard let path = value as? String else { return XCTFail("Missing storage directory") }
      let directory = URL(fileURLWithPath: path, isDirectory: true)
      let values = try? directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
      XCTAssertEqual(values?.isExcludedFromBackup, true)
      XCTAssertFalse(path.contains("/Caches/"))
      XCTAssertTrue(FileManager.default.isWritableFile(atPath: path))
    }
    waitForExpectations(timeout: 1)
  }
}
