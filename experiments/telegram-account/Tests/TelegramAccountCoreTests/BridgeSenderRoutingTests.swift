import XCTest
@testable import TelegramAccountCore

/// RED→GREEN regressions for the account two-route receiver: real Telegram
/// sender names, own messages from other clients, and correlation of the
/// bridge's own sends. Synthetic transport only: no network, no real session,
/// no Keychain and no message history.
private final class SenderFakeTransport: TDLibTransport {
    private let lock = NSLock()
    private var recorded: [String] = []
    var sent: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    func send(_ json: String) { lock.lock(); recorded.append(json); lock.unlock() }
    func receive(timeout: Double) -> String? { nil }
    func execute(_ json: String) -> String? { nil }
    func close() {}
}

private final class EventBox {
    var events: [BridgeMessageEvent] = []
}

final class BridgeSenderRoutingTests: XCTestCase {
    private func flush(_ c: SessionController) { c.queue.sync {} }
    private let run = UUID()

    private func ready(_ c: SessionController) {
        c.processIncoming(#"{"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateReady"}}"#)
    }

    @discardableResult
    private func select(_ c: SessionController) -> Bool {
        for id in ["-1001", "-1002"] {
            c.processIncoming(#"{"@type":"updateNewChat","chat":{"id":"\#(id)","title":"Группа \#(id)","type":{"@type":"chatTypeSupergroup"},"last_message":{"id":10}}}"#)
        }
        c.processIncoming(#"{"@type":"chats","chat_ids":[-1001,-1002]}"#)
        var selected = false
        c.selectBridgeRoutes(["-1001", "-1002"], run: run) { selected = $0 }
        flush(c)
        return selected
    }

    private func newMessage(id: Int, chat: String = "-1001", text: String,
                            outgoing: Bool = false, user: Int? = nil,
                            chatSender: Int? = nil, signature: String? = nil) -> String {
        var sender = ""
        if let user { sender = #","sender_id":{"@type":"messageSenderUser","user_id":\#(user)}"# }
        else if let chatSender { sender = #","sender_id":{"@type":"messageSenderChat","chat_id":\#(chatSender)}"# }
        let sig = signature.map { #","author_signature":"\#($0)""# } ?? ""
        return #"{"@type":"updateNewMessage","message":{"id":\#(id),"chat_id":"\#(chat)","is_outgoing":\#(outgoing)\#(sender)\#(sig),"content":{"@type":"messageText","text":{"text":"\#(text)"}}}}"#
    }

    private func userFrame(extra: String, id: Int, first: String, last: String = "") -> String {
        #"{"@type":"user","@extra":"\#(extra)","id":\#(id),"first_name":"\#(first)","last_name":"\#(last)"}"#
    }

    private func chatFrame(extra: String, id: Int, title: String) -> String {
        #"{"@type":"chat","@extra":"\#(extra)","id":\#(id),"title":"\#(title)"}"#
    }

    private func token(in transport: SenderFakeTransport, type: String) -> String? {
        guard let request = transport.sent.compactMap({ TDJSON.parse($0) })
                .first(where: { TDJSON.string($0, "@type") == type }),
              let extra = TDJSON.string(request, "@extra") else { return nil }
        return extra
    }

    private func make(_ transport: SenderFakeTransport) -> (SessionController, EventBox) {
        let box = EventBox()
        let controller = SessionController(transport: transport) { event in
            if case .bridgeMessage(let message) = event { box.events.append(message) }
        }
        return (controller, box)
    }

    /// Different authors are resolved by correlated getUser/getChat responses,
    /// and an early response does not reorder the two texts.
    func testDifferentAuthorsResolvedWithoutReordering() {
        let transport = SenderFakeTransport()
        let (controller, box) = make(transport)
        ready(controller)
        XCTAssertTrue(select(controller))

        controller.processIncoming(newMessage(id: 11, text: "первый", user: 101))
        controller.processIncoming(newMessage(id: 12, text: "второй", chatSender: -1001))
        flush(controller)
        XCTAssertTrue(box.events.isEmpty, "texts wait for their sender names")

        let userToken = token(in: transport, type: "getUser")!
        let chatToken = token(in: transport, type: "getChat")!
        // Responses arrive in the opposite order to the messages.
        controller.processIncoming(chatFrame(extra: chatToken, id: -1001, title: "Канал A"))
        controller.processIncoming(userFrame(extra: userToken, id: 101, first: "Анна", last: "Иванова"))
        flush(controller)

        XCTAssertEqual(box.events.map(\.text), ["первый", "второй"])
        XCTAssertEqual(box.events.map(\.messageID), [11, 12])
        XCTAssertEqual(box.events.map(\.sequence), [1, 2])
        XCTAssertEqual(box.events.map(\.author), ["Анна Иванова", "Канал A"])
    }

    /// Anonymous/channel posts use author_signature when present. Missing,
    /// unknown or unresolved senders get a safe label without IDs or text.
    func testAnonymousSignatureAndMissingNameFallback() {
        let transport = SenderFakeTransport()
        let (controller, box) = make(transport)
        ready(controller)
        XCTAssertTrue(select(controller))

        controller.processIncoming(newMessage(id: 11, text: "подписанный", user: 101, signature: "Редактор"))
        controller.processIncoming(newMessage(id: 12, text: "без отправителя"))
        controller.processIncoming(#"{"@type":"updateNewMessage","message":{"id":13,"chat_id":"-1001","is_outgoing":false,"sender_id":{"@type":"messageSenderUnknown"},"content":{"@type":"messageText","text":{"text":"неизвестный"}}}}"#)
        flush(controller)

        XCTAssertEqual(box.events.map(\.author), ["Редактор", "Telegram", "Telegram"])
        XCTAssertEqual(box.events.map(\.text), ["подписанный", "без отправителя", "неизвестный"])
    }

    /// A getUser error must not strand the text: it falls back safely.
    func testFailedNameResolutionUsesFallback() {
        let transport = SenderFakeTransport()
        let (controller, box) = make(transport)
        ready(controller)
        XCTAssertTrue(select(controller))

        controller.processIncoming(newMessage(id: 11, text: "текст", user: 202))
        let token = token(in: transport, type: "getUser")!
        controller.processIncoming(#"{"@type":"error","@extra":"\#(token)","code":400,"message":"USER_NOT_FOUND"}"#)
        flush(controller)
        XCTAssertEqual(box.events.map(\.author), ["Telegram"])
        XCTAssertEqual(box.events.map(\.text), ["текст"])
    }

    /// A failed name lookup in one pair must not hold or reroute the other.
    func testNameResolutionFailureIsIsolatedAcrossPairs() {
        let transport = SenderFakeTransport()
        let (controller, box) = make(transport)
        ready(controller)
        XCTAssertTrue(select(controller))

        controller.processIncoming(newMessage(id: 11, text: "A", user: 202))
        controller.processIncoming(newMessage(id: 12, chat: "-1002", text: "B", chatSender: -1002))
        let userToken = token(in: transport, type: "getUser")!
        let chatToken = token(in: transport, type: "getChat")!
        controller.processIncoming(#"{"@type":"error","@extra":"\#(userToken)","code":400,"message":"USER_NOT_FOUND"}"#)
        controller.processIncoming(chatFrame(extra: chatToken, id: -1002, title: "Канал B"))
        flush(controller)

        XCTAssertEqual(box.events.map(\.chatID), ["-1001", "-1002"])
        XCTAssertEqual(box.events.map(\.text), ["A", "B"])
        XCTAssertEqual(box.events.map(\.author), ["Telegram", "Канал B"])
    }

    /// A user's own message from another Telegram client is forwarded exactly
    /// once; a repeated update for the same ID is deduplicated.
    func testHumanOwnMessageForwardedOnce() {
        let transport = SenderFakeTransport()
        let (controller, box) = make(transport)
        ready(controller)
        XCTAssertTrue(select(controller))

        controller.processIncoming(newMessage(id: 31, text: "сам написал", outgoing: true, user: 101))
        controller.processIncoming(newMessage(id: 31, text: "сам написал", outgoing: true, user: 101))
        let token = token(in: transport, type: "getUser")!
        controller.processIncoming(userFrame(extra: token, id: 101, first: "Я"))
        flush(controller)
        XCTAssertEqual(box.events.map(\.text), ["сам написал"])
        XCTAssertEqual(box.events.map(\.author), ["Я"])
    }

    /// Response-before-update: the correlated response arrives first with the
    /// temporary ID; the later outgoing update for the bridge's own send must
    /// be excluded, while a simultaneous human own message is still forwarded.
    func testBridgeOwnUpdateExcludedResponseBeforeUpdate() throws {
        let transport = SenderFakeTransport()
        let (controller, box) = make(transport)
        ready(controller)
        XCTAssertTrue(select(controller))
        controller.sendBridge(chatID: "-1001", text: "через мост", run: run) { _ in }
        flush(controller)
        let request = try XCTUnwrap(transport.sent.compactMap(TDJSON.parse)
            .first { TDJSON.string($0, "@type") == "sendMessage" })
        let extra = try XCTUnwrap(TDJSON.string(request, "@extra"))

        controller.processIncoming(#"{"@type":"message","@extra":"\#(extra)","chat_id":-1001,"id":50,"sending_state":{"@type":"messageSendingStatePending"}}"#)
        // Bridge's own outgoing update, then a human's own message in the same chat.
        controller.processIncoming(newMessage(id: 50, text: "через мост", outgoing: true, user: 101))
        controller.processIncoming(newMessage(id: 51, text: "мой текст", outgoing: true, user: 101))
        let nameToken = token(in: transport, type: "getUser")!
        controller.processIncoming(userFrame(extra: nameToken, id: 101, first: "Я"))
        flush(controller)

        XCTAssertEqual(box.events.map(\.text), ["мой текст"], "bridge echo excluded, human own text kept")
    }

    /// Update-before-response: the outgoing update for a bridge send arrives
    /// before the correlated response. It is held until correlation, dropped,
    /// and never forwarded back; a human's own text still goes through.
    func testBridgeOwnUpdateExcludedUpdateBeforeResponse() throws {
        let transport = SenderFakeTransport()
        let (controller, box) = make(transport)
        ready(controller)
        XCTAssertTrue(select(controller))
        controller.sendBridge(chatID: "-1001", text: "из моста", run: run) { _ in }
        flush(controller)
        let request = try XCTUnwrap(transport.sent.compactMap(TDJSON.parse)
            .first { TDJSON.string($0, "@type") == "sendMessage" })
        let extra = try XCTUnwrap(TDJSON.string(request, "@extra"))

        // Update wins the race; correlation is not known yet.
        controller.processIncoming(newMessage(id: 60, text: "из моста", outgoing: true, user: 101))
        controller.processIncoming(newMessage(id: 61, text: "человек", outgoing: true, user: 101))
        flush(controller)
        XCTAssertTrue(box.events.isEmpty, "deferred until the pending send is correlated")

        controller.processIncoming(#"{"@type":"message","@extra":"\#(extra)","chat_id":-1001,"id":60,"sending_state":{"@type":"messageSendingStatePending"}}"#)
        let nameToken = token(in: transport, type: "getUser")!
        controller.processIncoming(userFrame(extra: nameToken, id: 101, first: "Я"))
        flush(controller)

        XCTAssertEqual(box.events.map(\.text), ["человек"])
        XCTAssertEqual(box.events.map(\.messageID), [61])
    }

    /// Stopping the bridge drops held updates and ignores late responses and
    /// late human updates; a human message accepted before stop still goes out.
    func testStopDropsDeferredAndLateCallbacks() throws {
        let transport = SenderFakeTransport()
        let (controller, box) = make(transport)
        ready(controller)
        XCTAssertTrue(select(controller))

        controller.processIncoming(newMessage(id: 70, text: "до остановки", outgoing: true, user: 101))
        let nameToken = token(in: transport, type: "getUser")!
        controller.processIncoming(userFrame(extra: nameToken, id: 101, first: "Я"))
        flush(controller)
        XCTAssertEqual(box.events.map(\.text), ["до остановки"])

        controller.sendBridge(chatID: "-1001", text: "в мост", run: run) { _ in }
        flush(controller)
        let request = try XCTUnwrap(transport.sent.compactMap(TDJSON.parse)
            .last { TDJSON.string($0, "@type") == "sendMessage" })
        let extra = try XCTUnwrap(TDJSON.string(request, "@extra"))
        controller.processIncoming(newMessage(id: 71, text: "отложенное", outgoing: true, user: 101))
        controller.stopBridge(run: run)
        flush(controller)
        controller.processIncoming(#"{"@type":"message","@extra":"\#(extra)","chat_id":-1001,"id":71,"sending_state":{"@type":"messageSendingStatePending"}}"#)
        controller.processIncoming(newMessage(id: 72, text: "после остановки", user: 101))
        flush(controller)

        XCTAssertEqual(box.events.map(\.text), ["до остановки"])
        XCTAssertNil(controller.bridgeRun)
    }
}
