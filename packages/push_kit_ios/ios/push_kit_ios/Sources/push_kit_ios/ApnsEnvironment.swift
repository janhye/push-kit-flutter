import Foundation

enum ApnsEnvironment: String {
  case sandbox
  case production

  static let current: ApnsEnvironment? = {
    #if targetEnvironment(simulator)
    let simulator = true
    #else
    let simulator = false
    #endif
    return resolve(
      profile: Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision"),
      simulator: simulator)
  }()

  static func resolve(profile: URL, simulator: Bool) -> ApnsEnvironment? {
    if simulator { return .sandbox }
    let data: Data
    do {
      data = try Data(contentsOf: profile)
    } catch CocoaError.fileReadNoSuchFile {
      // App Store and TestFlight strip the embedded profile when re-signing.
      return .production
    } catch {
      return nil
    }

    // The CMS envelope is binary. Decode only its XML plist, never search for
    // "development" in profile names, certificates or other entitlements.
    guard let start = data.range(of: Data("<plist".utf8)),
          let end = data.range(of: Data("</plist>".utf8), in: start.upperBound..<data.endIndex),
          let plist = try? PropertyListSerialization.propertyList(
            from: data[start.lowerBound..<end.upperBound], options: [], format: nil) as? [String: Any],
          let entitlements = plist["Entitlements"] as? [String: Any],
          let value = entitlements["aps-environment"] as? String else { return nil }
    switch value {
    case "development": return .sandbox
    case "production": return .production
    default: return nil
    }
  }
}
