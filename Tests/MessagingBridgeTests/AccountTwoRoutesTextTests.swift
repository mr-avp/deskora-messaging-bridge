import XCTest
import SwiftUI
import TelegramAccountCore
@testable import MessagingBridge

/// RED→GREEN regressions at the bridge level: MAX output must carry the real
/// Telegram sender, must include the user's own messages from other clients,
/// and must never echo the bridge's own Telegram sends. No app launch, no real
/// session, no Keychain; a synthetic TDLib transport and a fake MAX client.
private final class TextTransport: BridgeTransport {
    private let lock = NSLock()
    private var recorded: [String] = []
    var sent: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    func send(_ json: String) {
        lock.lock()
        recorded.append(json)
        if let request = AccountGroupFixtures.loadRequest(json) {
            output.append(AccountGroupFixtures.groupPage(request.extra, error: 404))
        }
        lock.unlock()
    }
    private var output: [String] = []
    func enqueue(_ frame: String) { lock.lock(); defer { lock.unlock() }; output.append(frame) }
    func receive(timeout: Double) -> String? {
        Thread.sleep(forTimeInterval: 0.003)
        lock.lock(); defer { lock.unlock() }
        return output.isEmpty ? nil : output.removeFirst()
    }
    func execute(_ json: String) -> String? { nil }
    func close() {}
}

@MainActor
private final class TextMax: MaxWeb {
    private(set) var submitted: [(chat: String, text: String)] = []
    private(set) var lastRun: UUID?
    override func load() {}
    override func configureAccount(chats: [String], run: UUID?) async throws { if let run { lastRun = run } }
    override func sendAccount(chat: String, text: String, run: UUID) async throws {
        submitted.append((chat, text))
    }
    override func refreshGroups() async throws -> [MessagingBridge.Group] { AccountGroupFixtures.maxGroups(2) }
}

@MainActor
final class AccountTwoRoutesTextTests: XCTestCase {
    private var suites: [String] = []
    private var dirs: [URL] = []

    override func tearDown() {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
        suites.removeAll(); dirs.removeAll()
        super.tearDown()
    }

    private func make(preset: ((UserDefaults) -> Void)? = nil) -> (Model, TextMax, TextTransport, BridgeSession) {
        let suite = "AccountRoutesText." + UUID().uuidString
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        preset?(defaults)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccountRoutesText-\(UUID().uuidString)", isDirectory: true)
        dirs.append(dir)
        let journal = AccountTwoRoutesJournal(fileURL: dir.appendingPathComponent("journal.jsonl"))
        let max = TextMax()
        let model = Model(defaults: defaults,
                          eventLog: EventLog(fileURL: dir.appendingPathComponent("events.jsonl")),
                          max: max, accountEnabled: true, accountJournal: journal)
        let transport = TextTransport()
        var callback: ((BridgeEvent) -> Void)?
        let session = BridgeSession(transport: transport) { callback?($0) }
        model.account.sessionFactory = { handler in callback = handler; return session }
        model.account.standaloneIsRunning = { false }
        model.account.initialize()
        return (model, max, transport, session)
    }

    private func authorize(_ session: BridgeSession) async {
        session.processIncoming(AccountGroupFixtures.ready)
        for index in 1...2 { AccountGroupFixtures.addGroup(index, to: session) }
        session.processIncoming(AccountGroupFixtures.connected)
    }

    private func pairAndStart(_ model: Model) async {
        model.receive(["kind": "ready"])
        await model.refreshGroups()
        await model.account.refreshTelegramGroups()
        XCTAssertTrue(model.account.savePair(maxID: "-2001", tgID: "-1001"))
        XCTAssertTrue(model.account.savePair(maxID: "-2002", tgID: "-1002"))
        await model.account.start()
    }

    private func waitFor(_ condition: @escaping @MainActor () -> Bool, timeout: TimeInterval = 3) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("condition not met in \(timeout)s"); return }
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    private func tgText(id: Int, chat: String = "-1001", text: String, outgoing: Bool = false,
                        user: Int? = nil, chatSender: Int? = nil, signature: String? = nil) -> String {
        var sender = ""
        if let user { sender = #","sender_id":{"@type":"messageSenderUser","user_id":\#(user)}"# }
        else if let chatSender { sender = #","sender_id":{"@type":"messageSenderChat","chat_id":\#(chatSender)}"# }
        let sig = signature.map { #","author_signature":"\#($0)""# } ?? ""
        return #"{"@type":"updateNewMessage","message":{"id":\#(id),"chat_id":"\#(chat)","is_outgoing":\#(outgoing)\#(sender)\#(sig),"content":{"@type":"messageText","text":{"text":"\#(text)"}}}}"#
    }

    private func request(_ frame: String) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any]
    }

    private func nameToken(in transport: TextTransport, type: String) -> String? {
        transport.sent.compactMap { request($0) }
            .first { $0["@type"] as? String == type }?["@extra"] as? String
    }

    private func sendExtras(in transport: TextTransport) -> [String] {
        transport.sent.compactMap { frame -> String? in
            guard let object = request(frame), object["@type"] as? String == "sendMessage" else { return nil }
            return object["@extra"] as? String
        }
    }

    private func userFrame(extra: String, id: Int, first: String, last: String = "") -> String {
        #"{"@type":"user","@extra":"\#(extra)","id":\#(id),"first_name":"\#(first)","last_name":"\#(last)"}"#
    }

    private func chatFrame(extra: String, id: Int, title: String) -> String {
        #"{"@type":"chat","@extra":"\#(extra)","id":\#(id),"title":"\#(title)"}"#
    }

    /// Telegram → MAX shows the real resolved sender, not the literal "Telegram".
    func testRealSenderNamesReachMAX() async {
        let (model, max, transport, session) = make()
        await authorize(session)
        await pairAndStart(model)
        guard model.account.running else { XCTFail(model.account.status); return }

        session.processIncoming(tgText(id: 11, text: "от Анны", user: 101))
        session.processIncoming(tgText(id: 12, chat: "-1002", text: "от канала", chatSender: -1002))
        let userToken = nameToken(in: transport, type: "getUser")!
        let chatToken = nameToken(in: transport, type: "getChat")!
        session.processIncoming(chatFrame(extra: chatToken, id: -1002, title: "Канал B"))
        await waitFor { max.submitted.count == 1 }
        XCTAssertEqual(max.submitted.first?.chat, "-2002")
        XCTAssertEqual(max.submitted.first?.text, "Канал B:\nот канала")

        session.processIncoming(userFrame(extra: userToken, id: 101, first: "Анна", last: "Петрова"))
        await waitFor { max.submitted.count == 2 }
        XCTAssertEqual(max.submitted.last?.chat, "-2001")
        XCTAssertEqual(max.submitted.last?.text, "Анна Петрова:\nот Анны")
        XCTAssertFalse(max.submitted.contains { $0.text.hasPrefix("Telegram:") })
        await model.account.stop()
        model.account.shutdown()
    }

    /// No sender in the update keeps the previous safe label.
    func testMissingSenderKeepsSafeFallback() async {
        let (model, max, _, session) = make()
        await authorize(session)
        await pairAndStart(model)
        guard model.account.running else { XCTFail(model.account.status); return }

        session.processIncoming(tgText(id: 11, text: "без имени"))
        await waitFor { max.submitted.count == 1 }
        XCTAssertEqual(max.submitted.map(\.text), ["Telegram:\nбез имени"])
        await model.account.stop()
        model.account.shutdown()
    }

    /// The shared signature setting applies to the account-mode Telegram → MAX
    /// render and switching it mid-run needs no bridge restart.
    func testForwardSignatureNoneAndLiveSwitchOnTelegramToMAX() async {
        let (model, max, transport, session) = make(preset: {
            $0.set(ForwardSignature.none.rawValue, forKey: ForwardSignature.defaultsKey)
        })
        await authorize(session)
        await pairAndStart(model)
        guard model.account.running else { XCTFail(model.account.status); return }

        session.processIncoming(tgText(id: 21, text: "без подписи", user: 101))
        let token = nameToken(in: transport, type: "getUser")!
        session.processIncoming(userFrame(extra: token, id: 101, first: "Анна", last: "Петрова"))
        await waitFor { max.submitted.count == 1 }
        XCTAssertEqual(max.submitted.first?.text, "без подписи",
                       ".none must relay the bare text with no label or colon")

        // Switching the persisted setting applies to the very next message.
        model.forwardSignature = .authorAndSource
        session.processIncoming(tgText(id: 22, text: "с подписью", user: 101))
        await waitFor { max.submitted.count == 2 }
        XCTAssertEqual(max.submitted.last?.text, "Анна Петрова (Telegram):\nс подписью")
        await model.account.stop()
        model.account.shutdown()
    }

    /// The user's own message from another Telegram client is forwarded once.
    func testOwnTelegramMessageForwardedOnce() async {
        let (model, max, transport, session) = make()
        await authorize(session)
        await pairAndStart(model)
        guard model.account.running else { XCTFail(model.account.status); return }

        session.processIncoming(tgText(id: 31, text: "я написал", outgoing: true, user: 101))
        session.processIncoming(tgText(id: 31, text: "я написал", outgoing: true, user: 101))
        let token = nameToken(in: transport, type: "getUser")!
        session.processIncoming(userFrame(extra: token, id: 101, first: "Я"))
        await waitFor { max.submitted.count == 1 }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(max.submitted.map(\.text), ["Я:\nя написал"])
        await model.account.stop()
        model.account.shutdown()
    }

    /// A bridge-originated Telegram send is never relayed back to MAX, in
    /// either race order; a human's own message in the same chat still is.
    func testBridgeSendNeverEchoedInEitherRaceOrder() async throws {
        let (model, max, transport, session) = make()
        await authorize(session)
        await pairAndStart(model)
        guard model.account.running else { XCTFail(model.account.status); return }

        // 1) Response-before-update: complete the first bridge send, then feed
        // its own outgoing update. Nothing must reach MAX.
        max.onMessage?(["kind": "message", "accountRun": max.lastRun!.uuidString,
                        "chat": "-2001", "id": "a1", "sender": "Маша", "text": "в TG"])
        await waitFor { self.sendExtras(in: transport).count == 1 }
        let firstExtra = sendExtras(in: transport)[0]
        transport.enqueue(#"{"@type":"message","@extra":"\#(firstExtra)","chat_id":-1001,"id":80,"sending_state":{"@type":"messageSendingStatePending"}}"#)
        transport.enqueue(#"{"@type":"updateMessageSendSucceeded","old_message_id":80,"message":{"chat_id":-1001,"id":90}}"#)
        await waitFor { model.account.sent[0] == 1 }
        session.processIncoming(tgText(id: 80, text: "в TG", outgoing: true, user: 101))
        session.processIncoming(tgText(id: 90, text: "в TG", outgoing: true, user: 101))
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(max.submitted.isEmpty, "response-before-update echo excluded")

        // 2) Update-before-response: the bridge's outgoing update wins the race.
        max.onMessage?(["kind": "message", "accountRun": max.lastRun!.uuidString,
                        "chat": "-2001", "id": "a2", "sender": "Маша", "text": "в TG 2"])
        await waitFor { self.sendExtras(in: transport).count == 2 }
        let secondExtra = sendExtras(in: transport)[1]
        session.processIncoming(tgText(id: 81, text: "из моста 2", outgoing: true, user: 101))
        session.processIncoming(tgText(id: 82, text: "человек", outgoing: true, user: 101))
        let token = nameToken(in: transport, type: "getUser")!
        session.processIncoming(userFrame(extra: token, id: 101, first: "Я"))
        transport.enqueue(#"{"@type":"message","@extra":"\#(secondExtra)","chat_id":-1001,"id":81,"sending_state":{"@type":"messageSendingStatePending"}}"#)

        await waitFor { max.submitted.contains { $0.text.contains("человек") } }
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(max.submitted.map(\.text), ["Я:\nчеловек"])
        await model.account.stop()
        model.account.shutdown()
    }

    /// A forwarded channel post in a connected group is relayed once, with the
    /// forwarder's name. `forward_info` must not hide its content.
    func testForwardedChannelPostRelayedOnce() async {
        let (model, max, transport, session) = make()
        await authorize(session)
        await pairAndStart(model)
        guard model.account.running else { XCTFail(model.account.status); return }

        let forwarded = #"{"@type":"updateNewMessage","message":{"id":41,"chat_id":"-1001","is_outgoing":false,"sender_id":{"@type":"messageSenderUser","user_id":101},"forward_info":{"origin":{"@type":"messageOriginChannel","chat_id":-200,"message_id":77,"author_signature":"Редактор"},"date":1},"content":{"@type":"messageText","text":{"text":"пост из канала"}}}}"#
        session.processIncoming(forwarded)
        session.processIncoming(forwarded)
        let token = nameToken(in: transport, type: "getUser")!
        session.processIncoming(userFrame(extra: token, id: 101, first: "Анна"))
        await waitFor { max.submitted.count == 1 }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(max.submitted.map(\.text), ["Анна:\nпост из канала"])
        await model.account.stop()
        model.account.shutdown()
    }
}
