import Foundation

@main
struct PushRecipientTests {
  static func main() {
    let payload: [AnyHashable: Any] = ["recipient_user_id": "bob", "aps": ["alert": "hello"]]
    precondition(PushRecipient.matches(payload, user: "bob"))
    precondition(!PushRecipient.matches(payload, user: "alice"))
    precondition(!PushRecipient.matches(payload, user: "bob "))
    precondition(!PushRecipient.matches(["recipient_user_id": "é"], user: "e\u{301}"))
    precondition(!PushRecipient.matches(payload, user: nil))
    precondition(!PushRecipient.matches(["data": payload, "user_id": "alice"], user: "bob"))
    precondition(!PushRecipient.matches(["data": "{bad", "user_id": "bob"], user: "bob"))
    precondition(!PushRecipient.matches(["user_id": "bob"], user: "bob"))
    precondition(!PushRecipient.matches(["data": payload], user: "bob"))
    precondition(!PushRecipient.matches(["data": "{\"user_id\":23}"], user: "23"))
    precondition(!PushRecipient.matches(["user_id": true], user: "1"))
    precondition(!PushRecipient.matches(["user_id": NSNull()], user: nil))
    precondition(!PushRecipient.matches([:], user: "bob"))
    precondition(PushRecipient.matches([:], user: nil))
    print("PushRecipientTests passed")
  }
}
