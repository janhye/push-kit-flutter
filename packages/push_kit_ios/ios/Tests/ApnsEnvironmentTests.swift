import Foundation

// Standalone Foundation test. No device token, provisioning profile or Apple ID required.
@main
struct ApnsEnvironmentTests {
  static func main() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let url = directory.appendingPathComponent("embedded.mobileprovision")
    func device() -> ApnsEnvironment? {
      ApnsEnvironment.resolve(profile: url, simulator: false)
    }
    precondition(device() == .production) // Store distribution has no embedded profile.
    precondition(ApnsEnvironment.resolve(profile: url, simulator: true) == .sandbox)
    for (value, expected) in [("development", ApnsEnvironment.sandbox),
                              ("production", .production), ("test", nil), ("", nil)] as [(String, ApnsEnvironment?)] {
      let profile = try PropertyListSerialization.data(
        fromPropertyList: ["Entitlements": ["aps-environment": value], "Name": "development"],
        format: .xml, options: 0)
      try (Data([0xff, 0x01]) + profile + Data([0xa0])).write(to: url)
      precondition(device() == expected)
    }
    try Data("<plist><dict/></plist>".utf8).write(to: url)
    precondition(device() == nil)
    try Data("corrupt".utf8).write(to: url)
    precondition(device() == nil)
    try FileManager.default.removeItem(at: url)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    precondition(device() == nil) // An unreadable profile is not a Store build.
    print("APNs environment fixtures passed")
  }
}
