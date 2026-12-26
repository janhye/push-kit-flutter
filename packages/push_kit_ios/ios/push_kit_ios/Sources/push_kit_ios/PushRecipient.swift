import Foundation
import CoreFoundation

// Keep the APNs foreground decision in sync with PushRecipient in Dart.
enum PushRecipient {
  static func matches(_ payload: [AnyHashable: Any], user: String?) -> Bool {
    if let user {
      guard let address = payload["recipient_user_id"] as? String,
            address.utf8.elementsEqual(user.utf8) else { return false }
    }
    var recipient: String?
    func inspect(_ fields: [AnyHashable: Any], depth: Int) -> Bool {
      guard depth <= 4 else { return false }
      for key in ["recipient_user_id", "target_user_id", "user_id"] {
        guard let value = fields[key] else { continue }
        let id: String
        if let text = value as? String {
          id = text
        } else if let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  !["f", "d"].contains(String(cString: number.objCType)) {
          id = number.stringValue
        } else {
          return false
        }
        guard !id.isEmpty else { return false }
        if let recipient, !id.utf8.elementsEqual(recipient.utf8) { return false }
        recipient = id
      }
      for key in ["data", "message", "rawPayload"] {
        var nested = fields[key]
        if let text = nested as? String, text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
          guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return false }
          nested = json
        }
        if let map = nested as? [AnyHashable: Any], !inspect(map, depth: depth + 1) { return false }
      }
      return true
    }
    return inspect(payload, depth: 0) && recipient == user
  }
}
