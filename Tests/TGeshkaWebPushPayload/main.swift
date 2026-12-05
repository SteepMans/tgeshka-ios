import Foundation

// TGeshka: unit test of the notification content built from a decrypted Web Push record
// (TGeshkaWebPush.apnsShapedPayload). Runs on Linux without Xcode, see .github/workflows/push-payload-tests.yml:
//   swiftc -swift-version 6 -warnings-as-errors submodules/TelegramCore/Sources/TGeshka/TGeshkaWebPushPayload.swift \
//     Tests/TGeshkaWebPushPayload/main.swift -o push_payload_tests && ./push_payload_tests
//
// The samples are JSON with the fields Telegram sends (the notification service reports their names to the
// relay: badge, custom, description, loc_args, loc_key, message, mute, random_id, title, user_id), parsed the way
// the notification service parses the decrypted record.

/// Stands in for the TelegramCore class the payload code extends.
final class TGeshkaWebPush {}

var failed = 0
var checks = 0

@MainActor func check(_ condition: Bool, _ what: String) {
    checks += 1
    if !condition {
        failed += 1
        print("FAIL: \(what)")
    }
}

@MainActor func shaped(_ json: String) -> [String: Any] {
    guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
        check(false, "sample is not a JSON object: \(json)")
        return [:]
    }
    return TGeshkaWebPush.apnsShapedPayload(object)
}

enum PeerKind {
    case user, group, channel, secretChat
}

/// What the notification service (Telegram/NotificationService/Sources/NotificationService.swift) reads from the
/// shaped payload to find the chat and the message: the peer from "from_id", "chat_id", "channel_id" or
/// "encryption_id" in that order, the message from "msg_id", both as strings. Only a message push without a
/// top-level "loc-key" and with an "aps" goes the message way, where the sender's or the chat's photo is put on
/// the notification (`addSenderInfo` and the message intent). Nil means the notification has no photo.
func photoSource(_ payload: [String: Any]) -> (kind: PeerKind, id: Int64, messageId: Int32)? {
    if payload["loc-key"] != nil || payload["aps"] as? [String: Any] == nil {
        return nil
    }
    let peer: (PeerKind, Int64)?
    if let value = payload["from_id"] as? String {
        peer = Int64(value).map { (PeerKind.user, $0) }
    } else if let value = payload["chat_id"] as? String {
        peer = Int64(value).map { (PeerKind.group, $0) }
    } else if let value = payload["channel_id"] as? String {
        peer = Int64(value).map { (PeerKind.channel, $0) }
    } else if let value = payload["encryption_id"] as? String {
        peer = Int64(value).map { (PeerKind.secretChat, $0) }
    } else {
        peer = nil
    }
    guard let peer, let messageId = (payload["msg_id"] as? String).flatMap({ Int32($0) }) else {
        return nil
    }
    return (peer.0, peer.1, messageId)
}

func aps(_ payload: [String: Any]) -> [String: Any] {
    return (payload["aps"] as? [String: Any]) ?? [:]
}

func alert(_ payload: [String: Any]) -> [String: Any] {
    return (aps(payload)["alert"] as? [String: Any]) ?? [:]
}

// A private chat: the sender's photo.
do {
    let payload = shaped("""
    {"loc_key": "MESSAGE_TEXT", "loc_args": ["Анна", "Привет"], "custom": {"from_id": "123456", "msg_id": "42"},
     "title": "Анна", "description": "Привет", "message": "Привет", "mute": "0", "badge": "3",
     "random_id": 7311, "user_id": "777"}
    """)
    let source = photoSource(payload)
    check(source?.kind == .user && source?.id == 123456 && source?.messageId == 42, "private chat: photo of user 123456 for message 42, got \(String(describing: source))")
    check(alert(payload)["title"] as? String == "Анна", "private chat: title is the sender")
    check(alert(payload)["body"] as? String == "Привет", "private chat: body is the text")
    check(aps(payload)["mutable-content"] as? Int == 1, "private chat: mutable-content 1, or the notification service does not run")
    check(aps(payload)["thread-id"] as? String == "123456", "private chat: thread of the sender")
    check(aps(payload)["sound"] as? String == "default", "private chat: sound")
    check(aps(payload)["badge"] as? Int == 3, "private chat: badge")
}

// A basic group, with numbers instead of strings in "custom": the group's photo.
do {
    let payload = shaped("""
    {"loc_key": "CHAT_MESSAGE_TEXT", "loc_args": ["Анна", "Семья", "Привет"], "custom": {"chat_id": 5001, "msg_id": 77},
     "title": "Семья", "description": "Анна: Привет", "mute": "0"}
    """)
    let source = photoSource(payload)
    check(source?.kind == .group && source?.id == 5001 && source?.messageId == 77, "group: photo of chat 5001 for message 77, got \(String(describing: source))")
    check(alert(payload)["title"] as? String == "Семья", "group: title is the chat")
    check(aps(payload)["thread-id"] as? String == "-5001", "group: thread of the chat")
}

// A supergroup or a channel: the channel's photo.
do {
    let payload = shaped("""
    {"loc_key": "CHANNEL_MESSAGE_TEXT", "loc_args": ["Новости", "Вышла версия"], "custom": {"channel_id": "1009", "msg_id": "5"},
     "title": "Новости", "description": "Вышла версия", "mute": "0"}
    """)
    let source = photoSource(payload)
    check(source?.kind == .channel && source?.id == 1009 && source?.messageId == 5, "channel: photo of channel 1009 for message 5, got \(String(describing: source))")
    check(aps(payload)["thread-id"] as? String == "-1001009", "channel: thread of the channel")
}

// The API docs wrap the notification as {"data": {...}}.
do {
    let payload = shaped("""
    {"data": {"loc_key": "MESSAGE_PHOTO", "loc_args": ["Анна"], "custom": {"from_id": "123456", "msg_id": "43"},
     "title": "Анна", "description": ""}}
    """)
    let source = photoSource(payload)
    check(source?.kind == .user && source?.messageId == 43, "wrapped: photo of the sender, got \(String(describing: source))")
    check(alert(payload)["body"] as? String == "Фотография", "wrapped: body names the attachment")
}

// A muted chat comes quietly, still with the photo.
do {
    let payload = shaped("""
    {"loc_key": "MESSAGE_TEXT", "loc_args": ["Анна", "Привет"], "custom": {"from_id": "123456", "msg_id": "44"},
     "title": "Анна", "description": "Привет", "mute": "1"}
    """)
    check(photoSource(payload) != nil, "muted: photo of the sender")
    check(payload["tgeshka_muted"] as? String == "1", "muted: marked as muted")
    check(aps(payload)["sound"] == nil, "muted: no sound")
}

// Hidden previews keep the photo, not the text.
do {
    let payload = shaped("""
    {"loc_key": "MESSAGE_NOTEXT", "loc_args": ["Анна"], "custom": {"from_id": "123456", "msg_id": "45"},
     "title": "Анна", "description": ""}
    """)
    check(photoSource(payload) != nil, "no preview: photo of the sender")
    check(payload["tgeshka_nopreview"] as? String == "1", "no preview: the fetched message does not bring the text back")
}

// A service push is not a message notification.
do {
    let payload = shaped("""
    {"loc_key": "READ_HISTORY", "custom": {"from_id": "123456", "max_id": "45"}}
    """)
    check(payload["loc-key"] as? String == "READ_HISTORY", "service push: top-level loc-key")
    check(photoSource(payload) == nil, "service push: not a message")
}

print("\(checks - failed) of \(checks) checks passed")
exit(failed == 0 ? 0 : 1)
