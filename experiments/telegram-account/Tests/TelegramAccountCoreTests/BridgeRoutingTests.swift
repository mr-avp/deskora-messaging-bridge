import XCTest
@testable import TelegramAccountCore

/// Синтетический транспорт: ни сети, ни реальной сессии, ни чтения сообщений.
private final class FakeTransport: TDLibTransport {
    private let lock = NSLock()
    private var recorded: [String] = []
    var sent: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    func send(_ json: String) { lock.lock(); recorded.append(json); lock.unlock() }
    func receive(timeout: Double) -> String? { nil }
    func execute(_ json: String) -> String? { nil }
    func close() {}
}

final class BridgeRoutingTests: XCTestCase {
    private func summary(_ id: String, last: Int64?) -> ChatSummary {
        ChatSummary(id: id, title: "Группа \(id)", typeName: "chatTypeSupergroup",
                    isChannel: false, lastMessageID: last)
    }

    private func newMessage(id: Int, chat: String, text: String, outgoing: Bool = false) -> String {
        #"{"@type":"updateNewMessage","message":{"id":\#(id),"chat_id":"\#(chat)","is_outgoing":\#(outgoing),"content":{"@type":"messageText","text":{"text":"\#(text)"}}}}"#
    }

    private func ready(_ controller: SessionController) {
        controller.processIncoming(#"{"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateReady"}}"#)
    }

    /// Serial queue is shared with the controller; a sync barrier flushes all
    /// pending `queue.async` actions deterministically without sleeping.
    func flush(_ controller: SessionController) { controller.queue.sync {} }
    private let run = UUID()
    @discardableResult
    func select(_ c: SessionController, _ chats: [ChatSummary]) -> Bool {
        for chat in chats {
            c.processIncoming(#"{"@type":"updateNewChat","chat":{"id":"\#(chat.id)","title":"Group","type":{"@type":"chatTypeSupergroup"},"last_message":{"id":\#(chat.lastMessageID ?? 0)}}}"#)
        }
        c.processIncoming(#"{"@type":"chats","chat_ids":[-1001,-1002]}"#)
        var selected = false
        c.selectBridgeRoutes(chats.map(\.id), run: run) { selected = $0 }
        flush(c)
        return selected
    }
    func send(_ c: SessionController, _ chat: String, _ text: String) {
        c.sendBridge(chatID: chat, text: text, run: run) { _ in }
        flush(c)
    }
    func stopBridge(_ c: SessionController) { c.stopBridge(); flush(c) }

    func testOnlyNewTextFromTwoSelectedChatsIsEmitted() {
        let transport = FakeTransport()
        var messages: [BridgeMessageEvent] = []
        let controller = SessionController(transport: transport) { event in
            if case .bridgeMessage(let message) = event { messages.append(message) }
        }
        ready(controller)
        select(controller, [summary("-1001", last: 10), summary("-1002", last: 20)])

        // Older than the watermark, another chat and media are skipped. An
        // outgoing text with no correlated bridge send is the user's own
        // message from another client and must be forwarded.
        controller.processIncoming(newMessage(id: 5, chat: "-1001", text: "история"))
        controller.processIncoming(newMessage(id: 11, chat: "-9999", text: "вне пар"))
        controller.processIncoming(newMessage(id: 21, chat: "-1002", text: "эхо", outgoing: true))
        controller.processIncoming(#"{"@type":"updateNewMessage","message":{"id":21,"chat_id":"-1002","is_outgoing":false,"content":{"@type":"messagePhoto"}}}"#)
        controller.processIncoming(newMessage(id: 11, chat: "-1001", text: "новое A"))
        controller.processIncoming(newMessage(id: 23, chat: "-1002", text: "новое B"))

        XCTAssertEqual(messages.map(\.text), ["эхо", "новое A", "новое B"])
        XCTAssertEqual(messages.map(\.chatID), ["-1002", "-1001", "-1002"])
        XCTAssertEqual(messages.map(\.sequence), [1, 2, 3], "one receiver keeps a global order")
        XCTAssertEqual(messages.map(\.messageID), [21, 11, 23])
    }

    func testGateRequiresExplicitStartAndLateSendIsRejected() {
        let transport = FakeTransport()
        let controller = SessionController(transport: transport) { _ in }
        ready(controller)

        send(controller, "-1001", "до старта")
        XCTAssertTrue(transport.sent.isEmpty, "continuous gate must be closed before explicit start")

        select(controller, [summary("-1001", last: 1), summary("-1002", last: 1)])
        send(controller, "-1001", "после старта")
        XCTAssertEqual(transport.sent.count, 1)

        XCTAssertEqual(controller.bridgeRun, run)
        stopBridge(controller)
        XCTAssertNil(controller.bridgeRun)
        send(controller, "-1001", "после остановки")
        XCTAssertEqual(transport.sent.count, 1, "late callback must not send")

        controller.processIncoming(newMessage(id: 99, chat: "-1001", text: "после остановки"))
        XCTAssertEqual(transport.sent.count, 1, "stopped receiver must ignore late updates")
    }

    func testFinalMessageResponseWaitsForFreshRouteWatermark() throws {
        let transport = FakeTransport()
        let controller = SessionController(transport: transport) { _ in }
        ready(controller)
        XCTAssertTrue(select(controller, [summary("-1001", last: 1), summary("-1002", last: 1)]))
        var results: [Bool] = []
        controller.sendBridge(chatID: "-1001", text: "fixture", run: run) { results.append($0) }
        flush(controller)
        let request = try XCTUnwrap(transport.sent.last.flatMap(TDJSON.parse))
        let extra = try XCTUnwrap(TDJSON.string(request, "@extra"))
        controller.processIncoming(#"{"@type":"message","@extra":"\#(extra)","chat_id":-1001,"id":50}"#)
        let query = try XCTUnwrap(transport.sent.last.flatMap(TDJSON.parse))
        XCTAssertEqual(TDJSON.string(query, "@type"), "getChat")
        let tag = try XCTUnwrap(TDJSON.string(query, "@extra"))
        controller.processIncoming(#"{"@type":"chat","@extra":"\#(tag)","id":-1001,"last_message":{"id":49}}"#)
        controller.processIncoming(newMessage(id: 99, chat: "-1002", text: "other"))
        XCTAssertTrue(results.isEmpty)
        controller.processIncoming(#"{"@type":"updateChatLastMessage","chat_id":-1001,"last_message":{"id":50}}"#)
        XCTAssertEqual(results, [true])
    }

    func testDisjointSelectionIsRequired() {
        let transport = FakeTransport()
        let controller = SessionController(transport: transport) { _ in }
        ready(controller)
        XCTAssertFalse(select(controller, []))
        XCTAssertFalse(select(controller, [summary("-1001", last: 1), summary("-1001", last: 2)]))
        XCTAssertTrue(select(controller, [summary("-1001", last: 1), summary("-1002", last: 2)]))
    }

    /// Account recovery retires a run whose send outcome was uncertain, then
    /// selects a new run. A late response and echo must stay suppressed, while
    /// a different human text is still emitted once. No blind retry is made.
    func testRecoveryPreservesOwnIDsAndDropsLateEcho() throws {
        let transport = FakeTransport()
        var messages: [BridgeMessageEvent] = []
        let controller = SessionController(transport: transport) { event in
            if case .bridgeMessage(let message) = event { messages.append(message) }
        }
        ready(controller)
        for id in ["-1001", "-1002"] {
            controller.processIncoming(#"{"@type":"updateNewChat","chat":{"id":"\#(id)","title":"Group","type":{"@type":"chatTypeSupergroup"},"last_message":{"id":10}}}"#)
        }
        controller.processIncoming(#"{"@type":"chats","chat_ids":[-1001,-1002]}"#)
        let runA = UUID()
        let runB = UUID()
        var selectedA = false
        controller.selectBridgeRoutes(["-1001", "-1002"], run: runA) { selectedA = $0 }
        flush(controller)
        XCTAssertTrue(selectedA)

        var result: Bool?
        controller.sendBridge(chatID: "-1002", text: "неподтверждённое", run: runA) { result = $0 }
        flush(controller)
        let request = try XCTUnwrap(transport.sent.last.flatMap(TDJSON.parse))
        let extra = try XCTUnwrap(TDJSON.string(request, "@extra"))
        let sendsBefore = transport.sent.filter { TDJSON.string(TDJSON.parse($0) ?? [:], "@type") == "sendMessage" }.count

        controller.stopBridge(run: runA, preserveDedupe: true)
        flush(controller)
        XCTAssertEqual(result, false, "a retired uncertain send resolves false, never retried")

        var selectedB = false
        controller.selectBridgeRoutes(["-1001", "-1002"], run: runB, preserveDedupe: true) { selectedB = $0 }
        flush(controller)
        XCTAssertTrue(selectedB)

        // A terminal update and an echo can beat the retired request's reply.
        controller.processIncoming(#"{"@type":"updateMessageSendSucceeded","old_message_id":30,"message":{"chat_id":-1002,"id":32}}"#)
        controller.processIncoming(#"{"@type":"updateNewMessage","message":{"id":32,"chat_id":-1002,"is_outgoing":true,"author_signature":"Петя","content":{"@type":"messageText","text":{"text":"эхо"}}}}"#)
        controller.processIncoming(#"{"@type":"updateNewMessage","message":{"id":33,"chat_id":-1002,"is_outgoing":true,"author_signature":"Человек","content":{"@type":"messageText","text":{"text":"человек B"}}}}"#)
        controller.processIncoming(#"{"@type":"updateNewMessage","message":{"id":32,"chat_id":-1001,"is_outgoing":true,"author_signature":"Человек","content":{"@type":"messageText","text":{"text":"человек A"}}}}"#)
        flush(controller)
        XCTAssertEqual(messages.map(\.text), ["человек A"])

        controller.processIncoming(#"{"@type":"message","@extra":"\#(extra)","chat_id":-1002,"id":30,"sending_state":{"@type":"messageSendingStatePending"}}"#)
        flush(controller)
        XCTAssertEqual(messages.map(\.text), ["человек A", "человек B"])
        XCTAssertEqual(messages.map(\.run), [runB, runB])
        let sendsAfter = transport.sent.filter { TDJSON.string(TDJSON.parse($0) ?? [:], "@type") == "sendMessage" }.count
        XCTAssertEqual(sendsAfter, sendsBefore, "no blind retry of an uncertain delivery")
    }
}
