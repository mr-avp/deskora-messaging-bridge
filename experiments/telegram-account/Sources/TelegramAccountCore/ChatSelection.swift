import Foundation

struct ChatSummary: Equatable {
    let id: String
    let title: String
    let typeName: String
    let isChannel: Bool
    let lastMessageID: Int64?

    /// Только группы: basic group и supergroup, но не каналы.
    var isGroup: Bool {
        if typeName == "chatTypeBasicGroup" { return true }
        if typeName == "chatTypeSupergroup" { return !isChannel }
        return false
    }

    static func parse(_ chat: [String: Any]) -> ChatSummary? {
        guard let rawID = TDJSON.int64(chat["id"]),
              let title = TDJSON.string(chat, "title"),
              let type = TDJSON.child(chat, "type"),
              let typeName = TDJSON.string(type, "@type")
        else { return nil }
        let message = TDJSON.child(chat, "last_message")
        return ChatSummary(
            id: String(rawID),
            title: title,
            typeName: typeName,
            isChannel: TDJSON.bool(type, "is_channel") ?? false,
            lastMessageID: message.flatMap { TDJSON.int64($0["id"]) }
        )
    }
}

/// Явный выбор пользователя + водяной знак, чтобы не показывать историю/бэклист обновлений.
struct ChatSelection: Equatable {
    let chatID: String
    let watermark: Int64
}

struct IncomingTextEvent: Equatable {
    let chatID: String
    let messageID: Int64
    let text: String
}

/// Принимает только новые TEXT-сообщения из явно выбранной группы и только после выбора.
struct NewMessageFilter {
    private(set) var selection: ChatSelection?

    var hasSelection: Bool { selection != nil }

    mutating func select(_ chat: ChatSummary) {
        selection = ChatSelection(chatID: chat.id, watermark: chat.lastMessageID ?? 0)
    }

    mutating func clear() {
        selection = nil
    }

    func accept(_ update: [String: Any]) -> IncomingTextEvent? {
        guard TDJSON.string(update, "@type") == "updateNewMessage",
              let selection,
              let message = TDJSON.child(update, "message"),
              let rawChatID = TDJSON.int64(message["chat_id"]),
              String(rawChatID) == selection.chatID,
              let messageID = TDJSON.int64(message["id"]),
              messageID > selection.watermark,
              TDJSON.bool(message, "is_outgoing") == false,
              let content = TDJSON.child(message, "content"),
              TDJSON.string(content, "@type") == "messageText",
              let text = TDJSON.child(content, "text"),
              let body = TDJSON.string(text, "text")
        else { return nil }
        return IncomingTextEvent(chatID: selection.chatID, messageID: messageID, text: body)
    }
}
