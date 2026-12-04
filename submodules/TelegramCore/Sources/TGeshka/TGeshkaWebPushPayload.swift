import Foundation

// TGeshka: the decrypted Web Push data turned into the APNs shape the notification service reads.
// Foundation only, so the unit test (Tests/TGeshkaWebPushPayload/main.swift) runs on Linux.
extension TGeshkaWebPush {
    /// "0"/"1" of a field Telegram sends either as a string or as a number.
    static func flagString(_ value: Any?) -> String? {
        if let string = value as? String {
            return string
        } else if let number = value as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    /// Notification types the notification service handles as service pushes by their
    /// top-level "loc-key" (Telegram's APNs payload carries it only for these). Message
    /// pushes must not get it: the service then takes the service-push branch, finds no
    /// action and the system shows the relay's placeholder instead of the message.
    static let serviceLocKeys: Set<String> = [
        "SESSION_REVOKE",
        "MESSAGE_MUTED",
        "MESSAGE_DELETED",
        "READ_REACTION",
        "READ_HISTORY",
        "READ_STORIES",
        "CONF_CALL_REQUEST",
        "CONF_VIDEOCALL_REQUEST"
    ]

    /// Body for a message without text, by the kind of its attachment.
    private static func attachmentBody(locKey: String) -> String? {
        let kinds: [(String, String)] = [
            ("_PHOTO_SECRET", "Исчезающее фото"),
            ("_VIDEO_SECRET", "Исчезающее видео"),
            ("_PHOTOS", "Фотографии"),
            ("_VIDEOS", "Видео"),
            ("_PHOTO", "Фотография"),
            ("_VIDEO", "Видео"),
            ("_ROUND", "Видеосообщение"),
            ("_AUDIO", "Голосовое сообщение"),
            ("_DOCS", "Файлы"),
            ("_DOC", "Файл"),
            ("_STICKER", "Стикер"),
            ("_GIF", "GIF"),
            ("_CONTACT", "Контакт"),
            ("_GEOLIVE", "Трансляция геопозиции"),
            ("_GEO", "Геопозиция"),
            ("_POLL", "Опрос"),
            ("_QUIZ", "Викторина"),
            ("_FWDS", "Пересланные сообщения"),
            ("_GAME", "Игра"),
            ("_INVOICE", "Счёт")
        ]
        for (suffix, body) in kinds where locKey.hasSuffix(suffix) {
            return body
        }
        return nil
    }

    /// Web Push data comes as {"loc_key", "loc_args", "custom": {...}, "title",
    /// "description", ...}; the notification service reads the APNs shape
    /// ({"aps": {"alert": ..., "thread-id"}, "msg_id", "from_id", ...}).
    static func apnsShapedPayload(_ object: [String: Any]) -> [String: Any] {
        // The API docs show the notification wrapped as {"data": {...}}; accept both shapes.
        let json: [String: Any]
        if object["loc_key"] == nil, let data = object["data"] as? [String: Any] {
            json = data
        } else {
            json = object
        }
        var result: [String: Any] = [:]
        for (key, value) in json where key != "custom" {
            result[key] = value
        }
        if let custom = json["custom"] as? [String: Any] {
            for (key, value) in custom {
                if let number = value as? NSNumber {
                    result[key] = number.stringValue
                } else {
                    result[key] = value
                }
            }
        }
        let locKey = json["loc_key"] as? String ?? ""
        if serviceLocKeys.contains(locKey) {
            result["loc-key"] = locKey
        }
        if let locArgs = json["loc_args"] {
            result["loc-args"] = locArgs
        }
        // The chat the message belongs to: groups the notifications of one chat together.
        var peer: String?
        if let channelId = flagString(result["channel_id"]) {
            peer = "-100\(channelId)"
        } else if let chatId = flagString(result["chat_id"]) {
            peer = "-\(chatId)"
        } else if let fromId = flagString(result["from_id"]) {
            peer = fromId
        } else if let encryptionId = flagString(result["encryption_id"]) {
            peer = "e\(encryptionId)"
        }
        if let peer = peer {
            result["tgeshka_peer"] = peer
        }
        // Telegram hides the text itself when the chat or the account hides previews
        // (MESSAGE_NOTEXT and the like); the fetched message must not bring it back.
        if locKey.hasSuffix("_NOTEXT") {
            result["tgeshka_nopreview"] = "1"
            result["_ddie"] = "1"
        }
        if result["aps"] == nil {
            var alert: [String: Any] = [:]
            let args = json["loc_args"] as? [String] ?? []
            if let title = json["title"] as? String, !title.isEmpty {
                alert["title"] = title
            } else if locKey.hasPrefix("CHAT_"), args.count > 1 {
                alert["title"] = args[1]
            } else if let first = args.first {
                alert["title"] = first
            }
            if let description = json["description"] as? String, !description.isEmpty {
                alert["body"] = description
            } else if let message = json["message"] as? String, !message.isEmpty {
                alert["body"] = message
            } else if let body = attachmentBody(locKey: locKey) {
                alert["body"] = body
            } else {
                alert["body"] = "Новое сообщение"
            }
            var aps: [String: Any] = ["alert": alert, "mutable-content": 1]
            // A muted chat comes with "mute": "1" (Telegram Web drops such a push; an extension
            // without the filtering entitlement cannot, so it is delivered quietly), a message
            // sent without sound with custom "silent": "1".
            let muted = flagString(json["mute"]) == "1"
            if muted {
                result["tgeshka_muted"] = "1"
            }
            if !muted && flagString(result["silent"]) != "1" {
                aps["sound"] = "default"
            }
            if let badge = flagString(json["badge"]), let value = Int(badge) {
                aps["badge"] = value
            }
            if let peer = peer {
                aps["thread-id"] = peer
            }
            result["aps"] = aps
        }
        return result
    }
}
