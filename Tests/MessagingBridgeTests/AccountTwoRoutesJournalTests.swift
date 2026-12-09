import Foundation
import WebKit
import XCTest
import SwiftUI
import TelegramAccountCore
@testable import MessagingBridge

/// All fixtures are synthetic. Nothing here reads a real DB, Keychain, log,
/// live session or user message. Files live only under ~/.hermes/cache/scratch.
private final class JournalTransport: BridgeTransport {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var output: [String] = []
    var sent: [String] { lock.lock(); defer { lock.unlock() }; return recorded }

    func send(_ json: String) {
        lock.lock()
        recorded.append(json)
        if let request = AccountGroupFixtures.loadRequest(json) {
            output.append(AccountGroupFixtures.groupPage(request.extra, error: 404))
        }
        lock.unlock()
    }
    func enqueue(_ frame: String) { lock.lock(); output.append(frame); lock.unlock() }
    func receive(timeout: Double) -> String? {
        Thread.sleep(forTimeInterval: 0.005)
        lock.lock(); defer { lock.unlock() }
        return output.isEmpty ? nil : output.removeFirst()
    }
    func execute(_ json: String) -> String? { nil }
    func close() {}
}

@MainActor
private final class JournalMax: MaxWeb {
    enum Failure: Error { case rejected }
    var failingChats: Set<String> = []
    private(set) var submittedTexts: [(chat: String, text: String)] = []
    private(set) var lastRun: UUID?
    override func load() {}
    override func configureAccount(chats: [String], run: UUID?) async throws {
        if let run { lastRun = run }
    }
    override func sendAccount(chat: String, text: String, run: UUID) async throws {
        if failingChats.contains(chat) { throw MaxWeb.AccountSendError.rejected }
        submittedTexts.append((chat, text))
    }
    override func refreshGroups() async throws -> [MessagingBridge.Group] { AccountGroupFixtures.maxGroups(2) }
}

@MainActor
final class AccountTwoRoutesJournalTests: XCTestCase {
    func testStickerDiagnosticsRoundTripOnlyAllowlistedValues() throws {
        typealias Event = AccountTwoRoutesJournal.Event
        let event = Event.stickerDiagnostic(route: .init(position: 1), format: .tgs,
                                             step: .conversion, failure: .helperRejected)
        XCTAssertEqual(try JSONDecoder().decode(Event.self, from: JSONEncoder().encode(event)), event)
        for raw in ["stickerDiagnostic.p1.secret.conversion.helperRejected",
                    "stickerDiagnostic.p1.tgs.PRIVATE_PATH.helperRejected",
                    "stickerDiagnostic.p1.tgs.conversion.PRIVATE_STDERR",
                    "stickerDiagnostic.p1.tgs.conversion.helperRejected.extra"] {
            XCTAssertEqual(Event.parse(raw), .unknown)
        }
        XCTAssertEqual(AccountTwoRoutesJournal.StickerFormat(mime: "PRIVATE_MIME"), .unknown)
        XCTAssertEqual(AccountTwoRoutesJournal.StickerFailure(error: AccountStickerError.conversionFailed), .helperRejected)
    }

    func testMAXSendFailuresRoundTripAndDiscardErrorDetails() throws {
        typealias Journal = AccountTwoRoutesJournal
        for operation in Journal.MAXSendOperation.allCases {
            for failure in Journal.MAXSendFailure.allCases {
                let event = Journal.Event.maxSendFailure(route: .init(position: 2),
                                                          operation: operation, failure: failure)
                XCTAssertEqual(try JSONDecoder().decode(Journal.Event.self, from: JSONEncoder().encode(event)), event)
            }
        }
        for raw in ["maxSendFailure.p2.PRIVATE_FILENAME.webkit",
                    "maxSendFailure.p2.photo.PRIVATE_ERROR",
                    "maxSendFailure.p2.photo.webkit.extra",
                    "maxSendFailure.PRIVATE_CHAT.photo.webkit"] {
            XCTAssertEqual(Journal.Event.parse(raw), .unknown)
        }
        let privateInfo = [NSLocalizedDescriptionKey: "PRIVATE_TEXT https://private.invalid",
                           "WKJavaScriptExceptionMessage": "PRIVATE_SESSION"]
        let fixtures: [(String, Int, Journal.MAXSendFailure)] = [
            (WKError.errorDomain, WKError.Code.javaScriptExceptionOccurred.rawValue, .webkitJavaScriptException),
            (WKError.errorDomain, WKError.Code.webContentProcessTerminated.rawValue, .webkitProcessTerminated),
            (WKError.errorDomain, WKError.Code.webViewInvalidated.rawValue, .webkitInvalidated),
            (WKError.errorDomain, 999, .webkit),
            (NSURLErrorDomain, NSURLErrorTimedOut, .timeout),
            (NSURLErrorDomain, NSURLErrorNotConnectedToInternet, .offline),
            (NSURLErrorDomain, NSURLErrorNetworkConnectionLost, .network),
            (NSURLErrorDomain, NSURLErrorCancelled, .cancelled),
            ("PRIVATE_DOMAIN", 999, .other)
        ]
        for (domain, code, expected) in fixtures {
            let failure = Journal.MAXSendFailure(error: NSError(domain: domain, code: code, userInfo: privateInfo))
            XCTAssertEqual(failure, expected)
            let event = Journal.Event.maxSendFailure(route: .init(position: 2), operation: .photo, failure: failure)
            let encoded = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
            XCTAssertFalse(encoded.contains("PRIVATE_"))
            XCTAssertFalse(encoded.contains("private.invalid"))
        }
        XCTAssertEqual(Journal.MAXSendFailure(error: MaxWeb.AccountSendError.rejected), .rejected)
        XCTAssertEqual(Journal.MAXSendFailure(error: CancellationError()), .cancelled)
    }

    private var dirs: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
        dirs.removeAll(); suites.removeAll()
        super.tearDown()
    }

    private func scratchDir(_ tag: String = "journal") -> URL {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hermes/cache/scratch/account-two-routes-journal-tests", isDirectory: true)
        let dir = root.appendingPathComponent("\(tag)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        dirs.append(dir)
        return dir
    }

    private func journalURL(_ dir: URL) -> URL { dir.appendingPathComponent("journal.jsonl") }

    private func make(enabled: Bool = true, journal: AccountTwoRoutesJournal? = nil)
        -> (Model, JournalMax, JournalTransport, BridgeSession, AccountTwoRoutesJournal) {
        let suite = "AccountJournal." + UUID().uuidString
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let dir = scratchDir()
        let log = journal ?? AccountTwoRoutesJournal(fileURL: journalURL(dir))
        let max = JournalMax()
        let model = Model(defaults: defaults,
                          eventLog: EventLog(fileURL: dir.appendingPathComponent("stable-events.jsonl")),
                          max: max, accountEnabled: enabled, accountJournal: log)
        let transport = JournalTransport()
        var callback: ((BridgeEvent) -> Void)?
        let session = BridgeSession(transport: transport) { callback?($0) }
        model.account.sessionFactory = { handler in
            callback = handler
            return session
        }
        model.account.standaloneIsRunning = { false }
        model.account.maxResumePolicy = MAXResumePolicy(maxAttempts: 3, baseDelay: 0.01, maxDelay: 0.02)
        model.account.initialize()
        return (model, max, transport, session, log)
    }

    private func authorize(_ session: BridgeSession) async {
        session.processIncoming(AccountGroupFixtures.ready)
        for index in 1...2 { AccountGroupFixtures.addGroup(index, to: session) }
        session.processIncoming(AccountGroupFixtures.connected)
    }

    private func pair(_ model: Model) async {
        model.receive(["kind": "ready"])
        await model.refreshGroups()
        await model.account.refreshTelegramGroups()
        XCTAssertTrue(model.account.savePair(maxID: "-2001", tgID: "-1001"))
        XCTAssertTrue(model.account.savePair(maxID: "-2002", tgID: "-1002"))
    }

    private func tgText(id: Int, chat: String, text: String, content: String = "messageText") -> String {
        let body = content == "messageText"
            ? #"{"@type":"messageText","text":{"text":"\#(text)"}}"#
            : #"{"@type":"messagePhoto","caption":{"text":"\#(text)"}}"#
        return #"{"@type":"updateNewMessage","message":{"id":\#(id),"chat_id":"\#(chat)","is_outgoing":false,"content":\#(body)}}"#
    }

    private func tgChatID(in json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["@type"] as? String == "sendMessage" else { return nil }
        let value = object["chat_id"]
        if let number = value as? NSNumber { return number.stringValue }
        return value as? String
    }

    private func waitFor(_ condition: @escaping @MainActor () -> Bool, timeout: TimeInterval = 3) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("condition not met in \(timeout)s"); return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Тесты

    func testLifecycleNeverStartedUserAndAutomaticStops() async throws {
        let (model, _, _, session, journal) = make()
        XCTAssertEqual(journal.entries.first?.event, .appAccountModeStart)

        await model.account.stop()
        XCTAssertTrue(journal.entries.contains { $0.event == .stopped(.neverStarted) })

        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        await model.account.stop(reason: "СЕКРЕТНАЯ ПРИЧИНА", journalReason: .user)
        XCTAssertTrue(journal.entries.contains { $0.event == .startRequested })
        XCTAssertTrue(journal.entries.contains { $0.event == .startSucceeded })
        XCTAssertTrue(journal.entries.contains { $0.event == .stopped(.user) })

        session.processIncoming(#"{"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateClosed"}}"#)
        await waitFor { journal.entries.contains { $0.event == .stopped(.authLost) } }
        XCTAssertTrue(journal.entries.contains { $0.event == .tgAuthChanged(.other) })

        model.account.shutdown()
        XCTAssertTrue(journal.entries.contains { $0.event == .shutdown })
        let raw = try String(contentsOf: journal.url)
        XCTAssertFalse(raw.localizedCaseInsensitiveContains("СЕКРЕТНАЯ ПРИЧИНА"))
    }

    func testAutomaticAuthLossDisconnectAndRecovery() async throws {
        let (model, _, _, session, journal) = make()
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        model.receive(["kind": "disconnected"])
        await waitFor { journal.entries.contains { $0.event == .stopped(.maxDisconnected) } }
        XCTAssertTrue(journal.entries.contains { $0.event == .maxStateChanged(.disconnected) })

        model.receive(["kind": "ready", "groups": []])
        XCTAssertTrue(journal.entries.contains { $0.event == .maxStateChanged(.connected) })
        XCTAssertTrue(journal.entries.contains { $0.event == .recovery(.maxReconnected) })

        model.receive(["kind": "login-error", "code": "секретный код PRIVATE_LOGIN_MARKER_404"])
        await waitFor { journal.entries.contains { $0.event == .stopped(.maxAuthLost) } }
        XCTAssertTrue(journal.entries.contains { $0.event == .maxStateChanged(.loginError) })
        XCTAssertTrue(journal.entries.contains { $0.event == .recovery(.blocked) })

        session.processIncoming(#"{"@type":"updateConnectionState","state":{"@type":"connectionStateReady"}}"#)
        await waitFor { journal.entries.contains { $0.event == .tgConnectionChanged(.ready) } }
        session.processIncoming(#"{"@type":"updateConnectionState","state":{"@type":"connectionStateConnectingToProxy"}}"#)
        await waitFor { journal.entries.contains { $0.event == .tgConnectionChanged(.connecting) } }

        let raw = try String(contentsOf: journal.url)
        XCTAssertFalse(raw.localizedCaseInsensitiveContains("секретный код"))
        XCTAssertFalse(raw.contains("PRIVATE_LOGIN_MARKER_404"))
        model.account.shutdown()
    }

    /// relay.js repeats the same `disconnected` state on every failed
    /// reconnect; only a real state change belongs in the journal.
    func testRepeatedIdenticalMAXStatesAreCoalesced() async throws {
        let (model, _, _, session, journal) = make()
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        model.receive(["kind": "disconnected"])
        await waitFor { journal.entries.contains { $0.event == .stopped(.maxDisconnected) } }
        for _ in 0..<4 { model.receive(["kind": "disconnected"]) }
        try? await Task.sleep(for: .milliseconds(100))
        func count(_ state: AccountTwoRoutesJournal.MAXState) -> Int {
            journal.entries.filter { $0.event == .maxStateChanged(state) }.count
        }
        XCTAssertEqual(count(.disconnected), 1, "repeated identical states are coalesced")

        // A genuine transition re-opens the record, and the next repeat of
        // that new state is coalesced again.
        let connectedBefore = count(.connected)
        model.receive(["kind": "ready", "groups": []])
        XCTAssertEqual(count(.connected), connectedBefore + 1)
        model.receive(["kind": "disconnected"])
        XCTAssertEqual(count(.disconnected), 2)
        model.receive(["kind": "disconnected"])
        XCTAssertEqual(count(.disconnected), 2)
        model.account.shutdown()
    }

    func testConfirmedSendResultsOnlyAfterConfirmation() async throws {
        let (model, max, transport, session, journal) = make()
        max.failingChats = ["-2001"]
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        let accountRun = max.lastRun?.uuidString ?? ""
        max.onMessage?(["kind": "message", "accountRun": accountRun, "chat": "-2001",
                       "id": "СЕКРЕТНЫЙ-ID", "sender": "Имя Фамилия", "text": "СЕКРЕТНЫЙ ТЕКСТ"])
        max.onMessage?(["kind": "message", "accountRun": accountRun, "chat": "-2002",
                       "id": "m2", "sender": "Друг", "text": "обычный текст"])

        // TDLib recorded a send but no final receipt yet: sent stays zero.
        await waitFor { transport.sent.filter { self.tgChatID(in: $0) != nil }.count >= 1 }
        XCTAssertEqual(model.account.sent, [0, 0])
        for frame in transport.sent where tgChatID(in: frame) != nil {
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
            let extra = try XCTUnwrap(request["@extra"] as? String)
            let chat = try XCTUnwrap(tgChatID(in: frame))
            transport.enqueue(#"{"@type":"message","chat_id":"\#(chat)","id":41,"sending_state":{"@type":"messageSendingStatePending"},"@extra":"\#(extra)"}"#)
        }
        transport.enqueue(#"{"@type":"updateMessageSendFailed","old_message_id":41,"message":{"chat_id":-1001,"id":41}}"#)
        await waitFor { model.account.routeStatus[0].contains("ошибка отправки") }
        XCTAssertTrue(journal.entries.contains {
            $0.event == .routeSend(route: .init(position: 1), direction: .toTG, result: .failure)
        })
        transport.enqueue(#"{"@type":"updateMessageSendSucceeded","old_message_id":41,"message":{"chat_id":-1002,"id":52}}"#)
        await waitFor { model.account.sent == [0, 1] }
        XCTAssertTrue(journal.entries.contains {
            $0.event == .routeSend(route: .init(position: 2), direction: .toTG, result: .success)
        })

        session.processIncoming(tgText(id: 11, chat: "-1001", text: "тайна в MAX"))
        session.processIncoming(tgText(id: 12, chat: "-1002", text: "обычный в MAX"))
        await waitFor { max.submittedTexts.count >= 1 }
        XCTAssertTrue(journal.entries.contains {
            $0.event == .routeSend(route: .init(position: 1), direction: .toMAX, result: .failure)
        })
        XCTAssertTrue(journal.entries.contains {
            $0.event == .routeSend(route: .init(position: 2), direction: .toMAX, result: .success)
        })

        max.onMessage?(["kind": "message", "accountRun": accountRun, "chat": "-2002",
                       "id": "m2", "sender": "Друг", "text": "повтор"])
        XCTAssertTrue(journal.entries.contains {
            $0.event == .routeSend(route: .init(position: 2), direction: .toTG, result: .skippedDuplicate)
        })

        let raw = try String(contentsOf: journal.url)
        for forbidden in ["СЕКРЕТНЫЙ", "Имя Фамилия", "тайна в MAX", "m2", "http", "api_hash"] {
            XCTAssertFalse(raw.localizedCaseInsensitiveContains(forbidden), "journal leaked: \(forbidden)")
        }
        model.account.shutdown()
    }

    func testHistorySurvivesRestart() throws {
        let dir = scratchDir()
        let url = journalURL(dir)
        let first = AccountTwoRoutesJournal(fileURL: url)
        let base = Date().addingTimeInterval(-1_000)
        first.record(.appAccountModeStart, timestamp: base)
        first.record(.startRequested, timestamp: base.addingTimeInterval(5))
        first.record(.stopped(.user), timestamp: base.addingTimeInterval(10))

        let reloaded = AccountTwoRoutesJournal(fileURL: url)
        XCTAssertEqual(reloaded.entries.map(\.event),
                       [.appAccountModeStart, .startRequested, .stopped(.user)])
        let stamps = reloaded.entries.map { $0.timestamp.timeIntervalSince1970 }
        let expected = [base, base.addingTimeInterval(5), base.addingTimeInterval(10)].map(\.timeIntervalSince1970)
        XCTAssertEqual(stamps.count, expected.count)
        for (actual, want) in zip(stamps, expected) { XCTAssertEqual(actual, want, accuracy: 0.01) }
    }

    func testRotationBoundsAndPrivatePermissions() throws {
        let dir = scratchDir()
        let url = journalURL(dir)
        let journal = AccountTwoRoutesJournal(fileURL: url, maxEvents: 3, maxBytes: 512)
        let base = Date().addingTimeInterval(-10_000)
        for index in 0..<10 {
            journal.record(.routeSend(route: .init(position: 1), direction: .toTG,
                                      result: index.isMultiple(of: 2) ? .success : .failure),
                           timestamp: base.addingTimeInterval(Double(index) * 10))
        }
        XCTAssertEqual(journal.entries.count, 3)
        let data = try Data(contentsOf: url)
        XCTAssertLessThanOrEqual(data.count, 512)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let reloaded = AccountTwoRoutesJournal(fileURL: url, maxEvents: 3, maxBytes: 512)
        XCTAssertLessThanOrEqual(reloaded.entries.count, 3)
    }

    func testMalformedAndUnwritableStorageNeverStopsRelay() async throws {
        let dir = scratchDir()
        let url = journalURL(dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let seedURL = dir.appendingPathComponent("seed.jsonl")
        let seed = AccountTwoRoutesJournal(fileURL: seedURL)
        seed.record(.stopped(.user))
        let validLine = try String(contentsOf: seedURL)
        let hostileEntry = #"{"id":"00000000-0000-0000-0000-000000000001","timestamp":0,"level":"info","event":"stopped.СЕКРЕТ-ТОКЕН"}"#
        try "не json\n\"СЕКРЕТ: http://example.invalid/token?api_hash=abcdef chat=123\"\n\(validLine)\n\(hostileEntry)"
            .write(to: url, atomically: true, encoding: .utf8)
        let journal = AccountTwoRoutesJournal(fileURL: url)
        XCTAssertTrue(journal.entries.contains { $0.event == .stopped(.user) })
        XCTAssertTrue(journal.entries.contains { $0.event == .stopped(.unknown) })
        journal.record(.startRequested, timestamp: Date().addingTimeInterval(100))
        let rewritten = try String(contentsOf: url)
        XCTAssertFalse(rewritten.localizedCaseInsensitiveContains("СЕКРЕТ"))
        XCTAssertFalse(rewritten.contains("example.invalid"))
        XCTAssertFalse(rewritten.contains("abcdef"))
        XCTAssertTrue(rewritten.contains("stopped.unknown"))

        let blocker = dir.appendingPathComponent("blocked-parent")
        try "block".write(to: blocker, atomically: true, encoding: .utf8)
        let badURL = blocker.appendingPathComponent("journal.jsonl")
        let badJournal = AccountTwoRoutesJournal(fileURL: badURL)
        let (model, _, _, _, _) = make(journal: badJournal)
        await model.account.start()
        XCTAssertGreaterThan(badJournal.entries.count, 1)
        XCTAssertNotNil(badJournal.lastError)
        model.account.shutdown()
    }

    func testAdversarialInputsPersistOnlyAllowlistedCodes() async throws {
        let (model, max, _, session, journal) = make()
        session.processIncoming(#"{"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateWaitPhoneNumber"}}"#)
        session.processIncoming(#"{"@type":"updateConnectionState","state":{"@type":"connectionStateReady"}}"#)
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        max.onMessage?(["kind": "message", "accountRun": max.lastRun?.uuidString ?? "",
                       "chat": "-2001", "id": "СЕКРЕТ-ID-98765",
                       "sender": "Иван Петров", "text": "", "hasMedia": true])
        XCTAssertTrue(journal.entries.contains { $0.event == .tgAuthChanged(.waitingPhone) })
        XCTAssertTrue(journal.entries.contains { $0.event == .tgConnectionChanged(.ready) })
        XCTAssertTrue(journal.entries.contains {
            $0.event == .routeSend(route: .init(position: 1), direction: .toTG, result: .skippedMedia)
        })

        let raw = try String(contentsOf: journal.url)
        for forbidden in ["СЕКРЕТ-ID-98765", "Иван Петров", "-2001", "http", "api_id", "api_hash"] {
            XCTAssertFalse(raw.localizedCaseInsensitiveContains(forbidden), "journal leaked: \(forbidden)")
        }
        model.account.shutdown()
    }

    func testRouteLabelsDecodeLegacyAndRejectUntrustedValues() {
        typealias Event = AccountTwoRoutesJournal.Event
        XCTAssertEqual(Event.parse("routeSend.a.toTG.success").displayText, "Маршрут A · MAX → Telegram: подтверждено")
        XCTAssertEqual(Event.parse("routeSend.b.toMAX.failure").displayText, "Маршрут B · Telegram → MAX: ошибка отправки")
        XCTAssertEqual(Event.parse("routeSend.p42.toTG.success"),
                       .routeSend(route: .init(position: 42), direction: .toTG, result: .success))
        for label in ["p0", "p+1", "p01", "p-100001", "PRIVATE_GROUP", "p999999999999999999999"] {
            XCTAssertEqual(Event.parse("routeSend.\(label).toTG.success"), .unknown)
        }
        XCTAssertEqual(Event.parse("routeSend.p1.toMAX.deliveryUncertain"),
                       .routeSend(route: .init(position: 1), direction: .toMAX, result: .deliveryUncertain))
        for reason in AccountTwoRoutesJournal.StartPending.allCases {
            XCTAssertEqual(Event.parse("startWaiting.\(reason.rawValue)"), .startWaiting(reason))
        }
        for failure in AccountTwoRoutesJournal.StartFailure.allCases {
            XCTAssertEqual(Event.parse("startFailed.\(failure.rawValue)"), .startFailed(failure))
        }
        XCTAssertEqual(Event.parse("startWaiting.PRIVATE_REASON"), .unknown)
    }

    func testStableModeLeavesBothJournalsUntouched() throws {
        let dir = scratchDir()
        let stable = EventLog(fileURL: dir.appendingPathComponent("stable-events.jsonl"))
        let journal = AccountTwoRoutesJournal(fileURL: journalURL(dir))
        let suite = "AccountJournal.stable." + UUID().uuidString
        suites.append(suite)
        let model = Model(defaults: UserDefaults(suiteName: suite)!, eventLog: stable,
                          max: JournalMax(), accountEnabled: false, accountJournal: journal)
        stable.record(.appStart)
        XCTAssertEqual(stable.entries.map(\.event), [.appStart])
        XCTAssertTrue(journal.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.url.path))
        model.account.shutdown()
        XCTAssertTrue(journal.isEmpty)
    }

    // MARK: - TDLib fatal error records

    func testTDLibFatalRoundTripsAndRejectsForeignCodes() throws {
        typealias Journal = AccountTwoRoutesJournal
        let events: [Journal.Event] = [
            .tdlibFatal(.init(category: .io, source: "Binlog.cpp", line: 432)),
            .tdlibFatal(.init(category: .permission, source: nil, line: nil)),
            .tdlibFatal(.init(category: .disk, source: "Storage.cpp", line: 9)),
            .tdlibFatal(.init(category: .other, source: nil, line: nil))
        ]
        for event in events {
            XCTAssertEqual(try JSONDecoder().decode(Journal.Event.self, from: JSONEncoder().encode(event)), event)
        }
        XCTAssertEqual(Journal.Event.parse("tdlibFatal.io.432.Binlog.cpp"),
                       .tdlibFatal(.init(category: .io, source: "Binlog.cpp", line: 432)))
        XCTAssertEqual(Journal.Event.parse("tdlibFatal.other.0._"),
                       .tdlibFatal(.init(category: .other, source: nil, line: nil)))
        // A basename may contain dots; the line is fixed-position, not split blindly.
        XCTAssertEqual(Journal.Event.parse("tdlibFatal.disk.7.td.file.name.cpp"),
                       .tdlibFatal(.init(category: .disk, source: "td.file.name.cpp", line: 7)))

        for raw in ["tdlibFatal.PRIVATE.432.Binlog.cpp",
                    "tdlibFatal.io.432",
                    "tdlibFatal.io.432.Binlog.cpp.extra",
                    "tdlibFatal.io.0432.Binlog.cpp",
                    "tdlibFatal.io.-1.Binlog.cpp",
                    "tdlibFatal.io.1000000.Binlog.cpp",
                    "tdlibFatal.io.432.../../etc/passwd",
                    "tdlibFatal.io.432.PRIVATE SOURCE",
                    "tdlibFatal.io.432." + String(repeating: "a", count: 200),
                    "tdlibFatal.io.432.",
                    "tdlibFatal.io.0.0"] {
            XCTAssertEqual(Journal.Event.parse(raw), .unknown, raw)
        }
    }

    func testFatalDiagnosticIsMappedWithoutPathsOrMessageText() throws {
        typealias Journal = AccountTwoRoutesJournal
        let diagnostic = TDLibFatalDiagnostic.parse(
            "Check failed: /Users/PRIVATE/td/tddb/Binlog.cpp:432: PRIVATE_TOKEN write failed")
        let event = Journal.Event.tdlibFatal(.init(diagnostic))
        guard case .tdlibFatal(let fatal) = event else { return XCTFail("not fatal") }
        XCTAssertEqual(fatal.category, .io)
        XCTAssertEqual(fatal.source, "Binlog.cpp")
        XCTAssertEqual(fatal.line, 432)

        let encoded = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        for leaked in ["PRIVATE", "Users", "/Users", ".tddb", "write failed"] {
            XCTAssertFalse(encoded.contains(leaked), leaked)
        }
        // Direct construction still sanitizes and bounds hostile fields.
        XCTAssertNil(Journal.TDLibFatal(category: .io, source: "/etc/shadow", line: 1).source)
        XCTAssertNil(Journal.TDLibFatal(category: .io, source: "Binlog.cpp", line: -5).line)
        XCTAssertNil(Journal.TDLibFatal(category: .io, source: "Binlog.cpp", line: 7_000_000).line)
    }

    func testFatalAppendWritesLoadableContentFreeEntry() throws {
        let dir = scratchDir("fatal")
        let url = journalURL(dir)
        AccountTwoRoutesJournal.prepareFatalAppend(to: url)
        let diagnostic = TDLibFatalDiagnostic.parse(
            "Binlog.cpp:432: PRIVATE_MESSAGE /Users/PRIVATE/td.binlog write failed")
        AccountTwoRoutesJournal.appendFatal(diagnostic, to: url)

        let raw = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(raw.filter { $0 == "\n" }.count, 1)
        for leaked in ["PRIVATE", "Users", ".binlog", "write failed"] {
            XCTAssertFalse(raw.contains(leaked), leaked)
        }

        let reloaded = AccountTwoRoutesJournal(fileURL: url)
        let entry = try XCTUnwrap(reloaded.entries.last)
        XCTAssertEqual(entry.level, .error)
        XCTAssertEqual(entry.event, .tdlibFatal(.init(category: .io, source: "Binlog.cpp", line: 432)))
        XCTAssertEqual(reloaded.sanitizedText().split(separator: "\n").count, 1)
    }

    func testFatalAppendSkipsMissingDirectoryInsteadOfThrowing() throws {
        let dir = scratchDir("fatal-missing").appendingPathComponent("absent", isDirectory: true)
        let url = dir.appendingPathComponent("journal.jsonl")
        AccountTwoRoutesJournal.appendFatal(TDLibFatalDiagnostic(category: .disk), to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }
}
