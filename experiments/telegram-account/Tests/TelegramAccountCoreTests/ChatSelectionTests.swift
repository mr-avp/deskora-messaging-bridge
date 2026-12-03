import XCTest
@testable import TelegramAccountCore

/// Все чаты/сообщения помечены MOCK: проверяется фильтрация, не живая переписка.
final class ChatSelectionTests: XCTestCase {
    private func mockChat(
        id: String,
        title: String,
        type: String,
        isChannel: Bool = false,
        lastMessageID: Int64? = 10
    ) -> [String: Any] {
        var typeObject: [String: Any] = ["@type": type]
        if type == "chatTypeSupergroup" { typeObject["is_channel"] = isChannel }
        var chat: [String: Any] = ["id": id, "title": title, "type": typeObject]
        if let lastMessageID { chat["last_message"] = ["id": String(lastMessageID)] }
        return chat
    }

    private func mockMessage(
        id: Int64,
        chatID: String,
        outgoing: Bool = false,
        contentType: String = "messageText",
        text: String = "MOCK_NEW_TEXT"
    ) -> [String: Any] {
        ["@type": "updateNewMessage",
         "message": [
            "id": String(id),
            "chat_id": chatID,
            "is_outgoing": outgoing,
            "content": ["@type": contentType, "text": ["@type": "text", "text": text]]
         ]]
    }

    func testMockGroupTypesOnlyBasicGroupAndSupergroup() {
        let basic = ChatSummary.parse(mockChat(id: "1", title: "MOCK basic", type: "chatTypeBasicGroup"))
        let group = ChatSummary.parse(mockChat(id: "2", title: "MOCK supergroup", type: "chatTypeSupergroup"))
        let channel = ChatSummary.parse(mockChat(id: "3", title: "MOCK channel", type: "chatTypeSupergroup", isChannel: true))
        let privateChat = ChatSummary.parse(mockChat(id: "4", title: "MOCK private", type: "chatTypePrivate"))
        XCTAssertTrue(basic?.isGroup ?? false)
        XCTAssertTrue(group?.isGroup ?? false)
        XCTAssertFalse(channel?.isGroup ?? true)
        XCTAssertFalse(privateChat?.isGroup ?? true)
    }

    func testMockEventsIgnoredUntilExplicitSelection() {
        let filter = NewMessageFilter()
        XCTAssertNil(filter.accept(mockMessage(id: 11, chatID: "1")))
    }

    func testMockOnlyNewTextIncomingMessagesFromSelectedGroup() {
        var filter = NewMessageFilter()
        guard let group = ChatSummary.parse(mockChat(id: "1", title: "MOCK group", type: "chatTypeBasicGroup", lastMessageID: 10))
        else { return XCTFail("MOCK chat parse failed") }
        filter.select(group)

        XCTAssertNil(filter.accept(mockMessage(id: 10, chatID: "1")), "历史消息必须被忽略")
        XCTAssertNil(filter.accept(mockMessage(id: 9, chatID: "1")), "旧消息必须被忽略")
        XCTAssertNil(filter.accept(mockMessage(id: 11, chatID: "2")), "其他聊天必须被忽略")
        XCTAssertNil(filter.accept(mockMessage(id: 12, chatID: "1", outgoing: true)), "自身消息必须被忽略")
        XCTAssertNil(filter.accept(mockMessage(id: 13, chatID: "1", contentType: "messagePhoto")), "非文本必须被忽略")
        let accepted = filter.accept(mockMessage(id: 14, chatID: "1", text: "MOCK_NEW_TEXT"))
        XCTAssertEqual(accepted?.messageID, 14)
        XCTAssertEqual(accepted?.text, "MOCK_NEW_TEXT")
    }

    func testMockZeroWatermarkKeepsFutureMessages() {
        var filter = NewMessageFilter()
        guard let group = ChatSummary.parse(mockChat(id: "7", title: "MOCK empty", type: "chatTypeSupergroup", lastMessageID: nil))
        else { return XCTFail("MOCK chat parse failed") }
        filter.select(group)
        XCTAssertEqual(filter.accept(mockMessage(id: 1, chatID: "7"))?.messageID, 1)
    }
}
