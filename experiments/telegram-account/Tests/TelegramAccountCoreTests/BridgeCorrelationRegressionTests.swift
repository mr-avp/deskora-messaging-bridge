import XCTest
@testable import TelegramAccountCore

/// RED→GREEN regressions for chat-scoped send correlation. Synthetic transport
/// only: no network, no real session, no Keychain, no message history.
private final class CorrelationTransport: TDLibTransport {
    private let lock = NSLock()
    private var recorded: [String] = []
    var sent: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    func send(_ json: String) { lock.lock(); recorded.append(json); lock.unlock() }
    func receive(timeout: Double) -> String? { nil }
    func execute(_ json: String) -> String? { nil }
    func close() {}
}

private final class CorrelationBox {
    var events: [BridgeMessageEvent] = []
    var results: [Bool] = []
}

final class BridgeCorrelationRegressionTests: XCTestCase {
    private let run = UUID()

    private func flush(_ c: SessionController) { c.queue.sync {} }

    private func make() -> (SessionController, CorrelationTransport, CorrelationBox) {
        let transport = CorrelationTransport()
        let box = CorrelationBox()
        let controller = SessionController(transport: transport) { event in
            if case .bridgeMessage(let message) = event { box.events.append(message) }
        }
        controller.processIncoming(#"{"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateReady"}}"#)
        for id in ["-1001", "-1002"] {
            controller.processIncoming(#"{"@type":"updateNewChat","chat":{"id":"\#(id)","title":"Группа","type":{"@type":"chatTypeSupergroup"},"last_message":{"id":10}}}"#)
        }
        controller.processIncoming(#"{"@type":"chats","chat_ids":[-1001,-1002]}"#)
        var selected = false
        controller.selectBridgeRoutes(["-1001", "-1002"], run: run) { selected = $0 }
        flush(controller)
        XCTAssertTrue(selected)
        return (controller, transport, box)
    }

    private func send(_ c: SessionController, _ box: CorrelationBox, chat: String, text: String) {
        c.sendBridge(chatID: chat, text: text, run: run) { box.results.append($0) }
        flush(c)
    }

    /// `@extra` of the N-th sendMessage request, in request order.
    private func sendExtra(in transport: CorrelationTransport, index: Int) -> String? {
        let requests = transport.sent.compactMap { TDJSON.parse($0) }
            .filter { TDJSON.string($0, "@type") == "sendMessage" }
        guard requests.count > index else { return nil }
        return TDJSON.string(requests[index], "@extra")
    }

    private func nextExtra(in transport: CorrelationTransport) -> String? {
        guard let object = transport.sent.last.flatMap(TDJSON.parse) else { return nil }
        return TDJSON.string(object, "@extra")
    }

    private func outgoing(id: Int, chat: String, text: String, signature: String) -> String {
        #"{"@type":"updateNewMessage","message":{"id":\#(id),"chat_id":"\#(chat)","is_outgoing":true,"author_signature":"\#(signature)","content":{"@type":"messageText","text":{"text":"\#(text)"}}}}"#
    }

    private func messageResponse(extra: String, chat: Int, id: Int, pending: Bool) -> String {
        let state = pending ? #","sending_state":{"@type":"messageSendingStatePending"}"# : ""
        return #"{"@type":"message","@extra":"\#(extra)","chat_id":\#(chat),"id":\#(id)\#(state)}"#
    }

    private func sendSucceeded(chat: Int, old: Int, final: Int) -> String {
        #"{"@type":"updateMessageSendSucceeded","old_message_id":\#(old),"message":{"id":\#(final),"chat_id":\#(chat)}}"#
    }

    /// Two in-flight sends: correlating B must not release A's held echo or
    /// A's held human text; each chat is gated by its own request only.
    func testSimultaneousChatsDoNotReleaseEachOthersEcho() {
        let (controller, transport, box) = make()
        send(controller, box, chat: "-1001", text: "из моста A")
        send(controller, box, chat: "-1002", text: "из моста B")
        let extraA = sendExtra(in: transport, index: 0)!
        let extraB = sendExtra(in: transport, index: 1)!

        controller.processIncoming(outgoing(id: 101, chat: "-1001", text: "человек A", signature: "A"))
        controller.processIncoming(outgoing(id: 50, chat: "-1001", text: "из моста A", signature: "A-bot"))
        controller.processIncoming(outgoing(id: 201, chat: "-1002", text: "человек B", signature: "B"))
        controller.processIncoming(outgoing(id: 60, chat: "-1002", text: "из моста B", signature: "B-bot"))
        flush(controller)
        XCTAssertTrue(box.events.isEmpty, "both chats wait for their own send to correlate")

        controller.processIncoming(messageResponse(extra: extraB, chat: -1002, id: 60, pending: true))
        flush(controller)
        // B can forward immediately while A stays gated by A's own request.
        XCTAssertEqual(box.events.map(\.messageID), [201])
        let waiting = controller.bridgeTextQueues["-1001"] ?? []
        XCTAssertEqual(waiting.map(\.messageID), [101, 50])
        XCTAssertEqual(waiting.map(\.waitingForSendExtras), [[extraA], [extraA]])
        XCTAssertNil(controller.bridgeTextQueues["-1002"])

        controller.processIncoming(messageResponse(extra: extraA, chat: -1001, id: 50, pending: true))
        flush(controller)
        XCTAssertEqual(box.events.map(\.text), ["человек B", "человек A"])
        XCTAssertEqual(box.events.map(\.messageID), [201, 101])
        XCTAssertEqual(box.events.map(\.chatID), ["-1002", "-1001"])
        XCTAssertEqual(box.events.map(\.author), ["B", "A"])
        XCTAssertEqual(box.events.map(\.sequence), [1, 2])
        XCTAssertTrue(box.results.isEmpty, "a pending temporary ID alone does not finish a send")
    }

    /// A human's own send success while our send is pending is only staged; its
    /// IDs are never ours, and the human's text (identical to ours) is forwarded
    /// once per message.
    func testHumanSendUpdateWhileBridgeSendPendingIsNotOwned() {
        let (controller, transport, box) = make()
        send(controller, box, chat: "-1001", text: "одинаковый")
        let extra = sendExtra(in: transport, index: 0)!

        controller.processIncoming(sendSucceeded(chat: -1001, old: 700, final: 701))
        controller.processIncoming(outgoing(id: 701, chat: "-1001", text: "одинаковый", signature: "Человек"))
        controller.processIncoming(messageResponse(extra: extra, chat: -1001, id: 50, pending: true))
        controller.processIncoming(sendSucceeded(chat: -1001, old: 50, final: 51))
        controller.processIncoming(outgoing(id: 702, chat: "-1001", text: "одинаковый", signature: "Человек"))
        flush(controller)

        XCTAssertEqual(box.events.map(\.text), ["одинаковый", "одинаковый"], "no text suppression")
        XCTAssertEqual(box.events.map(\.messageID), [701, 702])
        XCTAssertEqual(box.events.map(\.author), ["Человек", "Человек"])
        XCTAssertEqual(box.results, [true])
    }

    /// TDLib message IDs are scoped to a chat: an ID owned in chat A must not
    /// suppress an unrelated human message with the same bare ID in chat B.
    func testSameBareIDInDifferentChatsIsNotBridgeOwn() throws {
        let (controller, transport, box) = make()
        send(controller, box, chat: "-1001", text: "из моста")
        let extra = sendExtra(in: transport, index: 0)!
        controller.processIncoming(messageResponse(extra: extra, chat: -1001, id: 50, pending: true))
        controller.processIncoming(outgoing(id: 50, chat: "-1001", text: "из моста", signature: "A-bot"))
        controller.processIncoming(outgoing(id: 50, chat: "-1002", text: "человек B", signature: "B"))
        flush(controller)

        XCTAssertEqual(box.events.map(\.text), ["человек B"])
        XCTAssertEqual(box.events.map(\.chatID), ["-1002"])
        XCTAssertEqual(box.events.map(\.author), ["B"])
        XCTAssertEqual(box.events.map(\.sequence), [1])
    }

    /// An intermediate final ID from somebody else's send must not drain a held
    /// echo before our own `@extra` response correlates the temporary ID.
    func testIntermediateHumanFinalDoesNotDrainPendingEcho() {
        let (controller, transport, box) = make()
        send(controller, box, chat: "-1001", text: "из моста")
        let extra = sendExtra(in: transport, index: 0)!

        controller.processIncoming(outgoing(id: 50, chat: "-1001", text: "из моста", signature: "A-bot"))
        controller.processIncoming(sendSucceeded(chat: -1001, old: 700, final: 701))
        flush(controller)
        XCTAssertTrue(box.events.isEmpty, "unrelated final update must not release the held echo")

        controller.processIncoming(messageResponse(extra: extra, chat: -1001, id: 50, pending: true))
        controller.processIncoming(sendSucceeded(chat: -1001, old: 50, final: 51))
        flush(controller)
        XCTAssertTrue(box.events.isEmpty, "correlated echo is dropped, never forwarded")
        XCTAssertEqual(box.results, [true])
    }

    /// A newer message and a snapshot whose last message is newer than our send
    /// are neither a confirmation nor bridge-owned IDs. Only the exact final
    /// ID with a sent state completes the request.
    func testUnrelatedNewerSnapshotDoesNotConfirmOrOwn() throws {
        let (controller, transport, box) = make()
        send(controller, box, chat: "-1001", text: "из моста")
        let extra = sendExtra(in: transport, index: 0)!
        controller.processIncoming(messageResponse(extra: extra, chat: -1001, id: 50, pending: false))
        let tag = try XCTUnwrap(nextExtra(in: transport))
        XCTAssertTrue(tag.hasPrefix("snapshot-"))

        controller.processIncoming(outgoing(id: 99, chat: "-1001", text: "позже", signature: "Позже"))
        flush(controller)
        XCTAssertTrue(box.results.isEmpty, "a newer message must not complete our send")

        controller.processIncoming(#"{"@type":"chat","@extra":"\#(tag)","id":-1001,"last_message":{"id":99}}"#)
        flush(controller)
        XCTAssertTrue(box.results.isEmpty, "a snapshot with a newer last message must not confirm")
        controller.processIncoming(outgoing(id: 99, chat: "-1002", text: "тот же ID в B", signature: "B"))
        flush(controller)
        XCTAssertEqual(box.events.map(\.text), ["позже", "тот же ID в B"], "newer ID is not ours")

        controller.processIncoming(#"{"@type":"chat","@extra":"\#(tag)","id":-1001,"last_message":{"id":50}}"#)
        flush(controller)
        XCTAssertEqual(box.results, [true], "only the exact final ID confirms the send")
    }
}
