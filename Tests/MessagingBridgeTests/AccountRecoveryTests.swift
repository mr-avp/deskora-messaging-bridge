import AppKit
import XCTest
import SwiftUI
import TelegramAccountCore
import WebKit
@testable import MessagingBridge

/// Синтетический транспорт: ни сети, ни реальной сессии, ни чтения сообщений.
private final class RecoveryTransport: BridgeTransport {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var output: [String] = []
    private let autoGroupPages: Bool
    init(autoGroupPages: Bool) { self.autoGroupPages = autoGroupPages }
    var groupRequests: [(extra: String, list: String)] { sent.compactMap(AccountGroupFixtures.loadRequest) }
    var sent: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    func send(_ json: String) {
        lock.lock()
        recorded.append(json)
        if autoGroupPages, let request = AccountGroupFixtures.loadRequest(json) {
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
private final class RecoveryMax: MaxWeb {
    enum Failure: Error { case rejected }
    private(set) var configurations: [(chats: [String], run: UUID?)] = []
    private(set) var submittedTexts: [(chat: String, text: String, run: UUID)] = []
    private(set) var lastRun: UUID?
    /// Количество следующих успешных configure перед отказом (0 = всегда отказ).
    var failConfigures = 0
    var disableDelay: Duration?
    var failingChats: Set<String> = []
    /// Thrown instead of a confirmed rejection; the host must treat such a
    /// failure as an unproven delivery outcome.
    var uncertainError: Error?

    override var websiteDataStore: WKWebsiteDataStore { fixtureStore }
    private let fixtureStore = WKWebsiteDataStore.nonPersistent()
    private(set) var loads = 0
    override func load() { loads += 1 }
    override func configureAccount(chats: [String], run: UUID?) async throws {
        if let run { lastRun = run }
        if run != nil {
            if failConfigures > 0 {
                failConfigures -= 1
                throw Failure.rejected
            }
        }
        if run == nil, let disableDelay { try await Task.sleep(for: disableDelay) }
        configurations.append((chats, run))
    }
    override func sendAccount(chat: String, text: String, run: UUID) async throws {
        if failingChats.contains(chat) {
            if let uncertainError { throw uncertainError }
            throw MaxWeb.AccountSendError.rejected
        }
        submittedTexts.append((chat, text, run))
    }
    var groupResult = AccountGroupFixtures.maxGroups(4)
    var deferGroups = false
    private(set) var groupRequests = 0
    private var pendingGroups: [Int: CheckedContinuation<[MessagingBridge.Group], Error>] = [:]

    override func refreshGroups() async throws -> [MessagingBridge.Group] {
        groupRequests += 1
        if !deferGroups { return groupResult }
        let request = groupRequests
        return try await withCheckedThrowingContinuation { pendingGroups[request] = $0 }
    }

    func completeGroups(_ request: Int, with result: Result<[MessagingBridge.Group], Error>) throws {
        let continuation = try XCTUnwrap(pendingGroups.removeValue(forKey: request))
        continuation.resume(with: result)
    }
}

@MainActor
final class AccountRecoveryTests: XCTestCase {
    private var dirs: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
        dirs.removeAll(); suites.removeAll()
        super.tearDown()
    }

    private func make(savedPairs: [AccountPair]? = nil, autoGroupPages: Bool = true)
        -> (Model, RecoveryMax, RecoveryTransport, BridgeSession, AccountTwoRoutesJournal) {
        let suite = "AccountRecovery." + UUID().uuidString
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        if let savedPairs { defaults.set(try! JSONEncoder().encode(savedPairs), forKey: AccountTwoRoutes.pairsKey) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                  attributes: [.posixPermissions: 0o700])
        dirs.append(dir)
        let journal = AccountTwoRoutesJournal(fileURL: dir.appendingPathComponent("journal.jsonl"))
        let max = RecoveryMax()
        let model = Model(defaults: defaults,
                          eventLog: EventLog(fileURL: dir.appendingPathComponent("events.jsonl")),
                          max: max, accountEnabled: true, accountJournal: journal)
        let transport = RecoveryTransport(autoGroupPages: autoGroupPages)
        var callback: ((BridgeEvent) -> Void)?
        let session = BridgeSession(transport: transport) { callback?($0) }
        model.account.sessionFactory = { handler in
            callback = handler
            return session
        }
        model.account.standaloneIsRunning = { false }
        model.account.maxResumePolicy = MAXResumePolicy(maxAttempts: 3, baseDelay: 0.01, maxDelay: 0.02)
        model.account.initialize()
        return (model, max, transport, session, journal)
    }

    private func authorize(_ session: BridgeSession, connect: Bool = true) async {
        session.processIncoming(AccountGroupFixtures.ready)
        for index in 1...2 { AccountGroupFixtures.addGroup(index, to: session) }
        if connect { session.processIncoming(AccountGroupFixtures.connected) }
    }

    private func pair(_ model: Model) async {
        model.receive(["kind": "ready"])
        await model.refreshGroups()
        await model.account.refreshTelegramGroups()
        XCTAssertTrue(model.account.savePair(maxID: "-2001", tgID: "-1001"))
        XCTAssertTrue(model.account.savePair(maxID: "-2002", tgID: "-1002"))
    }

    private func tgText(id: Int, chat: String, text: String, outgoing: Bool = false) -> String {
        #"{"@type":"updateNewMessage","message":{"id":\#(id),"chat_id":"\#(chat)","is_outgoing":\#(outgoing),"content":{"@type":"messageText","text":{"text":"\#(text)"}}}}"#
    }

    private func tgChatID(in json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["@type"] as? String == "sendMessage" else { return nil }
        let value = object["chat_id"]
        if let number = value as? NSNumber { return number.stringValue }
        return value as? String
    }

    private func sendExtra(in transport: RecoveryTransport, index: Int) -> String? {
        let requests = transport.sent.compactMap { json -> [String: Any]? in
            guard let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["@type"] as? String == "sendMessage" else { return nil }
            return object
        }
        guard requests.count > index else { return nil }
        return requests[index]["@extra"] as? String
    }

    private func waitFor(_ condition: @escaping @MainActor () -> Bool, timeout: TimeInterval = 3) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("condition not met in \(timeout)s"); return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testMenuDispatchesToEachDestinationAndSelectedPair() async throws {
        let (model, _, _, session, _) = make()
        defer { model.account.shutdown() }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        delegate.panelModelForTests = model
        delegate.makeSettingsContent = { NSView() }
        defer {
            delegate.settingsWindow?.delegate = nil
            delegate.settingsWindow?.close()
        }
        let statusMenu = BridgeStatusMenu(model: model, appDelegate: delegate)
        let menu = statusMenu.menu

        for (title, section, destination): (String, AppSection, BridgeWindowDestination) in [
            ("Настройки…", .settings, .settings), ("Журнал…", .journal, .journal),
            ("Справка…", .help, .help), ("Подключения…", .bridge, .connections)
        ] {
            let item = try XCTUnwrap(menu.item(withTitle: title))
            XCTAssertTrue(app.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
            XCTAssertEqual(model.selectedSection, section)
            XCTAssertEqual(delegate.windowDestination, destination)
            XCTAssertEqual(delegate.settingsWindow?.title, "\(section.title) — \(settingsWindowTitle)")
        }

        await authorize(session)
        await pair(model)
        await model.account.start()
        statusMenu.menuNeedsUpdate(menu)
        let pairs = try XCTUnwrap(menu.item(withTitle: "Пары групп")?.submenu)
        for (item, pair) in zip(pairs.items.prefix(2), model.account.pairs) {
            XCTAssertEqual(item.state, .on)
            XCTAssertTrue(app.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
            XCTAssertEqual(delegate.pairDetail, .account(pair.id))
            XCTAssertEqual(delegate.windowDestination, .pairs)
        }
    }

    func testNativeMenuUpdatesWithoutOpeningSettingsWindow() async throws {
        let (model, max, _, session, _) = make()
        defer { model.account.shutdown() }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        let statusMenu = BridgeStatusMenu(model: model, appDelegate: delegate)
        let menu = statusMenu.menu
        let start = try XCTUnwrap(menu.item(withTitle: "Запустить мост"))
        let stop = try XCTUnwrap(menu.item(withTitle: "Остановить мост"))
        let restart = try XCTUnwrap(menu.item(withTitle: "Перезапустить мост"))
        let login = try XCTUnwrap(menu.item(withTitle: "Войти в MAX…"))
        let pairs = try XCTUnwrap(menu.item(withTitle: "Пары групп")?.submenu)

        XCTAssertEqual(menu.items.prefix(3).map(\.isEnabled), [false, false, false])
        XCTAssertEqual(menu.items.first?.title, "Мост остановлен")
        XCTAssertFalse(start.isEnabled)
        XCTAssertFalse(stop.isEnabled)
        XCTAssertFalse(restart.isEnabled)
        XCTAssertTrue(login.isHidden)
        XCTAssertEqual(pairs.items.first?.title, "Нет сохранённых пар")

        model.receive(["kind": "nav", "stage": "start"])
        await waitFor { menu.item(withTitle: "MAX: Подключение…") != nil }
        XCTAssertTrue(login.isHidden)
        model.receive(["kind": "nav", "stage": "finish"])
        await waitFor { !login.isHidden }

        await authorize(session)
        await pair(model)
        await waitFor { start.isEnabled }
        XCTAssertTrue(login.isHidden)
        XCTAssertTrue(app.sendAction(try XCTUnwrap(start.action), to: start.target, from: start))
        await waitFor { restart.isEnabled }
        XCTAssertFalse(start.isEnabled)
        XCTAssertTrue(stop.isEnabled)
        XCTAssertEqual(menu.items.first?.title, "Мост работает")
        XCTAssertEqual(pairs.items.prefix(2).map(\.title), model.account.pairs.map { "\($0.title) — активна" })
        XCTAssertEqual(pairs.items.prefix(2).map(\.isEnabled), [true, true])
        XCTAssertEqual(pairs.items.prefix(2).map(\.state), [.on, .on])
        XCTAssertTrue(pairs.items.prefix(2).allSatisfy { $0.action != nil && $0.attributedTitle == nil })
        XCTAssertEqual(menu.items[1].title, "MAX: Подключено")
        XCTAssertEqual(menu.items[2].title, "Telegram: Подключено")

        L10n.$override.withValue(L10n(language: .en)) {
            let menu = BridgeStatusMenu(model: model, appDelegate: delegate).menu
            XCTAssertEqual(menu.items.prefix(3).map(\.title),
                           ["Bridge running", "MAX: Connected", "Telegram: Connected"])
            let rows = menu.item(withTitle: "Group pairs")?.submenu?.items.prefix(2)
            XCTAssertEqual(rows?.map(\.title), model.account.pairs.map { "\($0.title) — active" })
            XCTAssertEqual(rows?.map(\.state), [.on, .on])
        }

        model.receive(["kind": "disconnected"])
        await waitFor { !restart.isEnabled }
        XCTAssertTrue(stop.isEnabled)
        XCTAssertTrue(login.isHidden, "a disconnected authenticated session must never offer the MAX panel")
        XCTAssertTrue(app.sendAction(try XCTUnwrap(stop.action), to: stop.target, from: stop))
        model.receive(["kind": "ready"])
        await waitFor { start.isEnabled }
        XCTAssertFalse(model.account.wantsRunning)
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, 1)
        XCTAssertNil(delegate.settingsWindow)

        model.receive(["kind": "login-error"])
        await waitFor { !login.isHidden }
        XCTAssertNil(delegate.settingsWindow)
    }

    func testMenuStopCancelsRestartDuringCleanup() async throws {
        let (model, max, _, session, _) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        XCTAssertTrue(model.account.running)

        let delegate = AppDelegate()
        let statusMenu = BridgeStatusMenu(model: model, appDelegate: delegate)
        max.disableDelay = .milliseconds(200)
        let restart = Task { await model.account.restart() }
        await waitFor { statusMenu.menu.items.first?.title == "Мост перезапускается…" }
        XCTAssertTrue(BridgeMenuPresentation(model: model).canStop)
        XCTAssertFalse(BridgeMenuPresentation(model: model).canStart)
        XCTAssertFalse(BridgeMenuPresentation(model: model).canRestart)
        statusMenu.stop()
        await restart.value
        XCTAssertFalse(model.account.running)
        XCTAssertFalse(model.account.wantsRunning)
        XCTAssertTrue(BridgeMenuPresentation(model: model).canStart)
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, 1)
        XCTAssertNil(delegate.settingsWindow)
    }

    func testPresentationTracksConnectionsGroupsAndEveryActivePair() async throws {
        let (model, max, _, session, _) = make()
        let account = model.account
        defer { account.shutdown() }

        XCTAssertEqual(account.phase, .stopped)
        XCTAssertNil(account.maxAvailability.count)
        XCTAssertNil(account.telegramAvailability.count)
        model.receive(["kind": "ready"])
        await model.refreshGroups()
        XCTAssertEqual(account.maxAvailability.count, 4)
        await authorize(session, connect: false)
        await waitFor { account.authStep == "ready" }
        XCTAssertFalse(account.telegramConnected, "authorization alone says nothing about network readiness")
        XCTAssertEqual(account.phase, .stopped)

        session.processIncoming(#"{"@type":"updateConnectionState","state":{"@type":"connectionStateReady"}}"#)
        await waitFor { account.telegramConnected }
        await pair(model)
        XCTAssertEqual(model.maxConnectionState, .connected)
        XCTAssertEqual(account.maxAvailability.title, "Групп для трансляции: 4")
        XCTAssertEqual(account.telegramAvailability.count, 2)
        XCTAssertEqual(account.phase, .stopped)
        XCTAssertTrue(account.activePairIDs.isEmpty)

        await account.start()
        XCTAssertEqual(account.phase, .running)
        XCTAssertEqual(account.activePairIDs, Set(account.pairs.map(\.id)))
        let first = try XCTUnwrap(max.lastRun)
        await account.restart()
        XCTAssertEqual(account.phase, .running)
        XCTAssertNotEqual(max.lastRun, first)

        session.processIncoming(#"{"@type":"updateConnectionState","state":{"@type":"connectionStateWaitingForNetwork"}}"#)
        await waitFor { account.phase == .waiting }
        XCTAssertTrue(account.activePairIDs.isEmpty)
        session.processIncoming(#"{"@type":"updateConnectionState","state":{"@type":"connectionStateReady"}}"#)
        await waitFor { account.phase == .running }

        model.receive(["kind": "disconnected"])
        await waitFor { !account.running && !account.transitioning }
        XCTAssertEqual(account.phase, .waiting)
        XCTAssertTrue(account.activePairIDs.isEmpty)
        XCTAssertTrue(account.maxResumePending, "a transient disconnect keeps the work intent")
        XCTAssertEqual(account.maxResumeAttempts, 0, "no attempt is spent before MAX is ready")

        max.failConfigures = 1
        account.maxResumePolicy = MAXResumePolicy(maxAttempts: 2, baseDelay: 0.2, maxDelay: 0.2)
        model.receive(["kind": "ready", "groups": []])
        await waitFor { account.maxResumeAttempts == 1 }
        XCTAssertEqual(account.phase, .recovering)
        XCTAssertTrue(account.activePairIDs.isEmpty)
        await waitFor { account.phase == .running }
        XCTAssertEqual(account.activePairIDs.count, 2)

        session.processIncoming(#"{"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateWaitPhoneNumber"}}"#)
        await waitFor { account.phase == .stopped }
        XCTAssertFalse(account.telegramConnected)
        XCTAssertNil(account.telegramAvailability.count)
        XCTAssertTrue(account.activePairIDs.isEmpty)
    }

    func testPresentationDistinguishesFailedStartAndManualStop() async {
        let (model, max, _, session, _) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        max.failConfigures = 1
        await model.account.start()
        XCTAssertEqual(model.account.phase, .error)
        XCTAssertTrue(model.account.activePairIDs.isEmpty)
        await model.account.stop()
        XCTAssertEqual(model.account.phase, .stopped)
    }

    /// RED→GREEN: transient disconnect auto-stops a previously user-started
    /// bridge; a later authenticated `ready` must resume it by re-arming both
    /// routes. Before the fix it stayed stopped forever.
    func testDisconnectThenReadyResumesUserStartedBridge() async throws {
        let (model, max, _, session, journal) = make()
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        let firstRun = max.lastRun!

        model.receive(["kind": "disconnected"])
        await waitFor { !model.account.running }
        XCTAssertFalse(model.account.running)
        XCTAssertTrue(journal.entries.contains { $0.event == .stopped(.maxDisconnected) })
        XCTAssertTrue(model.account.maxResumePending)
        XCTAssertEqual(model.account.maxResumeAttempts, 0, "waiting for ready spends nothing")

        // One second later the socket is authenticated again.
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }

        XCTAssertTrue(model.account.running)
        XCTAssertNotEqual(max.lastRun, firstRun, "recovery must use a fresh run")
        let rearms = max.configurations.filter { $0.run != nil && $0.chats == ["-2001", "-2002"] }
        XCTAssertGreaterThanOrEqual(rearms.count, 2, "both routes must be re-armed")
        XCTAssertTrue(journal.entries.contains { $0.event == .recovery(.attempt) })
        XCTAssertEqual(model.account.maxResumeAttempts, 0, "a successful resume clears the budget")
        await model.account.stop()
        model.account.shutdown()
    }

    func testReadyWhileDisablingOldRunStillRecovers() async {
        let (model, max, _, session, _) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        XCTAssertTrue(model.account.running)
        let first = max.lastRun

        max.disableDelay = .milliseconds(150)
        model.receive(["kind": "disconnected"])
        await waitFor { !model.account.running && model.account.transitioning }
        model.receive(["kind": "ready", "groups": []])
        XCTAssertTrue(model.account.transitioning)
        await waitFor { model.account.running && max.lastRun != first }
        XCTAssertEqual(max.configurations.map { $0.run == nil }, [false, true, false])
        await model.account.stop()
    }

    private func startAndDisconnect() async -> (Model, RecoveryMax, RecoveryTransport, BridgeSession, AccountTwoRoutesJournal) {
        let (model, max, transport, session, journal) = make()
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else {
            XCTFail(model.account.status)
            return (model, max, transport, session, journal)
        }
        model.receive(["kind": "disconnected"])
        await waitFor { !model.account.running }
        return (model, max, transport, session, journal)
    }

    func testReconnectBothPairsRouteBothDirections() async throws {
        let (model, max, transport, session, _) = await startAndDisconnect()
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }
        let run = max.lastRun!.uuidString

        max.onMessage?(["kind": "message", "accountRun": run, "chat": "-2001",
                        "id": "ra", "sender": "Аня", "text": "из A после recovery"])
        max.onMessage?(["kind": "message", "accountRun": run, "chat": "-2002",
                        "id": "rb", "sender": "Боря", "text": "из B после recovery"])
        await waitFor { transport.sent.filter { self.tgChatID(in: $0) != nil }.count >= 2 }
        XCTAssertEqual(Set(transport.sent.compactMap { self.tgChatID(in: $0) }), ["-1001", "-1002"])

        session.processIncoming(tgText(id: 31, chat: "-1001", text: "A в MAX после recovery"))
        session.processIncoming(tgText(id: 32, chat: "-1002", text: "B в MAX после recovery"))
        await waitFor { max.submittedTexts.count >= 2 }
        XCTAssertEqual(Set(max.submittedTexts.map(\.chat)), ["-2001", "-2002"])
        XCTAssertTrue(max.submittedTexts.contains { $0.run.uuidString == run })
        await model.account.stop()
        model.account.shutdown()
    }

    /// An uncertain Telegram→MAX delivery survives the automatic reconnect:
    /// the route reopens, but the retained item is never resent without a
    /// human decision. Repeated `ready` events must not create duplicates.
    func testUncertainDeliverySurvivesReconnectAndWaitsForHumanDecision() async throws {
        let (model, max, _, session, journal) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        max.failingChats = ["-2001"]
        max.uncertainError = NSError(domain: WKError.errorDomain,
                                     code: WKError.Code.javaScriptExceptionOccurred.rawValue)
        session.processIncoming(tgText(id: 51, chat: "-1001", text: "uncertain"))
        await waitFor { model.account.deliveryUncertain == [true, false] }
        XCTAssertTrue(journal.entries.contains {
            $0.event == .routeSend(route: .init(position: 1), direction: .toMAX, result: .deliveryUncertain)
        })

        max.failingChats = []
        model.receive(["kind": "disconnected"])
        await waitFor { !model.account.running }
        model.receive(["kind": "ready", "groups": []])
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }
        XCTAssertEqual(model.account.deliveryUncertain, [true, false])
        XCTAssertEqual(model.account.activePairIDs.count, 1, "only the held route is not marked active")
        XCTAssertTrue(max.submittedTexts.isEmpty, "uncertain delivery is never retried after reconnect")
        let rearms = max.configurations.filter { $0.run != nil }
        XCTAssertEqual(rearms.count, 2, "initial start + exactly one re-arm")

        model.account.retryUncertainDelivery(index: 0)
        await waitFor { max.submittedTexts.count == 1 }
        XCTAssertEqual(max.submittedTexts.first?.text.contains("uncertain"), true)
        XCTAssertEqual(model.account.deliveryUncertain, [false, false])
        await model.account.stop()
    }

    func testRepeatedReadyStartsOnlyOneRecovery() async throws {
        let (model, max, _, _, _) = await startAndDisconnect()
        model.receive(["kind": "ready", "groups": []])
        model.receive(["kind": "ready", "groups": []])
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }
        try? await Task.sleep(for: .milliseconds(150))
        let rearms = max.configurations.filter { $0.run != nil && $0.chats == ["-2001", "-2002"] }
        XCTAssertEqual(rearms.count, 2, "initial start + exactly one re-arm")
        XCTAssertEqual(model.account.maxResumeAttempts, 0)
        await model.account.stop()
        model.account.shutdown()
    }

    func testManualStopCancelsIntentAndPendingRetry() async throws {
        let (model, max, _, _, journal) = await startAndDisconnect()
        max.failConfigures = 1
        model.account.maxResumePolicy = MAXResumePolicy(maxAttempts: 2, baseDelay: 1, maxDelay: 1)
        model.receive(["kind": "ready"])
        await waitFor { model.account.maxResumeAttempts == 1 && model.account.canEditPairs }

        let delegate = AppDelegate()
        let statusMenu = BridgeStatusMenu(model: model, appDelegate: delegate)
        let recovery = BridgeMenuPresentation(model: model)
        XCTAssertEqual(recovery.bridge, "Мост восстанавливается")
        XCTAssertFalse(recovery.canStart)
        XCTAssertTrue(recovery.canStop)
        XCTAssertTrue(recovery.canRestart)
        XCTAssertEqual(recovery.pairs.map(\.status), ["ожидает", "ожидает"])
        statusMenu.stop()
        XCTAssertFalse(model.account.wantsRunning)
        model.receive(["kind": "ready", "groups": []])
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(model.account.running)
        XCTAssertNil(delegate.settingsWindow)
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, 1)
        XCTAssertTrue(journal.entries.contains { $0.event == .recovery(.cancel) })
        model.account.shutdown()
    }

    func testAuthLossCancelsIntentAndPendingRetry() async throws {
        let (model, max, _, session, _) = await startAndDisconnect()
        session.processIncoming(#"{"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateWaitPhoneNumber"}}"#)
        await waitFor { !model.account.wantsRunning }
        model.receive(["kind": "ready", "groups": []])
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(model.account.running)
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, 1)
        model.account.shutdown()
    }

    func testPairChangeCancelsIntentAndPendingRetry() async throws {
        let (model, max, _, _, _) = await startAndDisconnect()
        max.failConfigures = 1
        model.account.maxResumePolicy = MAXResumePolicy(maxAttempts: 2, baseDelay: 1, maxDelay: 1)
        model.receive(["kind": "ready"])
        await waitFor { model.account.maxResumeAttempts == 1 && model.account.canEditPairs }
        let first = try XCTUnwrap(model.account.pairs.first)
        XCTAssertTrue(model.account.savePair(id: first.id, maxID: "-2003", tgID: "-1001"))
        XCTAssertFalse(model.account.wantsRunning)
        model.receive(["kind": "ready", "groups": []])
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(model.account.running)
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, 1)
        model.account.shutdown()
    }

    func testShutdownCancelsIntentAndPendingRetry() async throws {
        let (model, max, _, _, journal) = await startAndDisconnect()
        model.account.shutdown()
        XCTAssertFalse(model.account.wantsRunning)
        model.receive(["kind": "ready", "groups": []])
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(model.account.running)
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, 1)
        XCTAssertTrue(journal.entries.contains { $0.event == .shutdown })
        model.account.shutdown()
    }

    func testFailedDisconnectRearmIsBoundedAndClearsIntent() async throws {
        let (model, max, _, _, journal) = await startAndDisconnect()
        model.account.maxResumePolicy = MAXResumePolicy(
            maxAttempts: 3, baseDelay: 0.01, maxDelay: 0.02)
        max.failConfigures = 99
        model.receive(["kind": "ready", "groups": []])
        await waitFor { !model.account.maxResumePending && model.account.phase == .error }
        XCTAssertFalse(model.account.running)
        XCTAssertFalse(model.account.wantsRunning)
        XCTAssertEqual(model.account.maxResumeAttempts, 0, "an exhausted budget is cleared")
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, 1,
                       "failed re-arms never append a configuration")
        XCTAssertTrue(journal.entries.contains { $0.event == .startFailed(.blocked) })
        XCTAssertTrue(journal.entries.contains { $0.event == .recovery(.blocked) })

        // Another authenticated ready must not restart the exhausted bridge.
        model.receive(["kind": "ready", "groups": []])
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(model.account.running)
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, 1)
        model.account.shutdown()
    }

    func testFailedDisconnectRearmSucceedsOnLaterBoundedAttempt() async throws {
        let (model, max, _, _, journal) = await startAndDisconnect()
        model.account.maxResumePolicy = MAXResumePolicy(
            maxAttempts: 4, baseDelay: 0.01, maxDelay: 0.02)
        max.failConfigures = 1
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, 2)
        XCTAssertEqual(model.account.maxResumeAttempts, 0)
        XCTAssertTrue(journal.entries.contains { $0.event == .recovery(.attempt) })
        XCTAssertGreaterThanOrEqual(journal.entries.filter { $0.event == .startSucceeded }.count, 2)
        await model.account.stop()
        model.account.shutdown()
    }

    func testMAXAuthLossThenAuthenticatedReadyResumesWorkIntent() async throws {
        let (model, max, _, session, journal) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        let firstRun = max.lastRun
        model.account.maxResumePolicy = MAXResumePolicy(
            maxAttempts: 3, baseDelay: 0.01, maxDelay: 0.02)

        model.receive(["kind": "login-error"])
        await waitFor { !model.account.running && !model.account.wantsRunning }
        XCTAssertTrue(model.account.maxResumePending)
        XCTAssertEqual(model.account.maxResumeAttempts, 0)
        XCTAssertTrue(journal.entries.contains { $0.event == .stopped(.maxAuthLost) })
        let startsBefore = max.configurations.filter { $0.run != nil }.count

        // MAX reconnects with an authenticated socket and a ready page.
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }

        XCTAssertTrue(model.account.running)
        XCTAssertFalse(model.account.maxResumePending)
        XCTAssertEqual(model.account.maxResumeAttempts, 0)
        XCTAssertNotEqual(max.lastRun, firstRun, "the resume must use a fresh run")
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, startsBefore + 1)
        XCTAssertGreaterThanOrEqual(journal.entries.filter { $0.event == .startRequested }.count, 2)
        XCTAssertGreaterThanOrEqual(journal.entries.filter { $0.event == .startSucceeded }.count, 2)
        XCTAssertTrue(journal.entries.contains { $0.event == .recovery(.attempt) })
        await model.account.stop()
    }

    /// A MAX navigation reset is an automatic stop too: it must keep the work
    /// intent and resume on the next authenticated ready with a fresh run.
    func testNavigationResetThenReadyResumesWorkIntent() async throws {
        let (model, max, _, session, journal) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        let firstRun = max.lastRun

        model.receive(["kind": "nav", "stage": "start"])
        await waitFor { !model.account.running && !model.account.transitioning }
        XCTAssertTrue(journal.entries.contains { $0.event == .stopped(.maxNavigationReset) })
        XCTAssertTrue(model.account.maxResumePending)
        XCTAssertEqual(model.account.maxResumeAttempts, 0, "waiting for ready spends nothing")

        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }
        XCTAssertFalse(model.account.maxResumePending)
        XCTAssertEqual(model.account.maxResumeAttempts, 0)
        XCTAssertNotEqual(max.lastRun, firstRun, "the resume must use a fresh run")
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, 2)
        XCTAssertTrue(journal.entries.contains { $0.event == .recovery(.attempt) })
        await model.account.stop()
    }

    func testManualStopWinsOverPendingMAXResume() async throws {
        let (model, max, _, session, journal) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        model.account.maxResumePolicy = MAXResumePolicy(
            maxAttempts: 3, baseDelay: 0.2, maxDelay: 0.2)
        model.receive(["kind": "login-error"])
        await waitFor { !model.account.running && model.account.maxResumePending }
        model.receive(["kind": "ready", "groups": []])
        XCTAssertTrue(model.account.maxResumePending, "reconnect schedules the bounded retry")

        // The human stops the bridge while the retry is still delayed.
        await model.account.stop()
        XCTAssertFalse(model.account.running)
        XCTAssertFalse(model.account.wantsRunning)
        XCTAssertFalse(model.account.maxResumePending)
        let startsAfterStop = max.configurations.filter { $0.run != nil }.count

        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(model.account.running, "a user stop must never be undone by the retry")
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, startsAfterStop)
        XCTAssertFalse(journal.entries.contains { $0.event == .recovery(.attempt) })
    }

    func testMAXResumeExhaustsBudgetAndStopsTrying() async throws {
        let (model, max, _, session, journal) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        model.account.maxResumePolicy = MAXResumePolicy(
            maxAttempts: 2, baseDelay: 0.01, maxDelay: 0.02)
        max.failConfigures = 99

        model.receive(["kind": "login-error"])
        await waitFor { !model.account.running && model.account.maxResumePending }
        model.receive(["kind": "ready", "groups": []])
        await waitFor {
            !model.account.maxResumePending && model.account.maxResumeAttempts == 0
                && model.account.phase == .error
        }

        XCTAssertFalse(model.account.running)
        XCTAssertFalse(model.account.wantsRunning)
        XCTAssertEqual(model.account.maxResumeAttempts, 0, "an exhausted budget is cleared")
        XCTAssertTrue(journal.entries.contains { $0.event == .startFailed(.blocked) })
        XCTAssertTrue(journal.entries.contains { $0.event == .recovery(.blocked) })
        let starts = max.configurations.filter { $0.run != nil }.count
        XCTAssertEqual(starts, 1, "failed resumes never append a run configuration")

        // Another authenticated ready must not restart the exhausted bridge.
        model.receive(["kind": "ready", "groups": []])
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(model.account.running)
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, starts)
    }

    func testRepeatedMAXLoginErrorWithoutNewReadyDoesNotLoop() async throws {
        let (model, max, _, session, journal) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        model.account.maxResumePolicy = MAXResumePolicy(
            maxAttempts: 3, baseDelay: 0.05, maxDelay: 0.05)

        model.receive(["kind": "login-error"])
        await waitFor { !model.account.running && model.account.maxResumePending }
        let starts = max.configurations.filter { $0.run != nil }.count

        // No new authenticated ready: a repeated rejection changes nothing.
        model.receive(["kind": "login-error"])
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(model.account.running)
        XCTAssertTrue(model.account.maxResumePending)
        XCTAssertEqual(model.account.maxResumeAttempts, 0)
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, starts)
        XCTAssertFalse(journal.entries.contains { $0.event == .recovery(.attempt) })

        // Only a confirmed reconnect spends the first attempt.
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }
        XCTAssertEqual(model.account.maxResumeAttempts, 0)
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, starts + 1)
        await model.account.stop()
    }

    func testMAXAuthLossReadyLoginErrorFlapExhaustsWithoutStart() async throws {
        let (model, max, _, session, journal) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        model.account.maxResumePolicy = MAXResumePolicy(
            maxAttempts: 3, baseDelay: 0.3, maxDelay: 0.3)

        model.receive(["kind": "login-error"])
        await waitFor { !model.account.running && model.account.maxResumePending }
        let starts = max.configurations.filter { $0.run != nil }.count

        // MAX keeps flapping authenticated-ready → loginError before the
        // delayed start can run. Every confirmed ready spends one attempt, so
        // this ends in the visible refusal instead of an endless loop.
        for _ in 0..<3 {
            await waitFor { !model.account.transitioning }
            model.receive(["kind": "ready", "groups": []])
            model.receive(["kind": "login-error"])
        }
        await waitFor { !model.account.maxResumePending }
        XCTAssertFalse(model.account.running)
        XCTAssertEqual(model.account.phase, .error)
        XCTAssertTrue(journal.entries.contains { $0.event == .startFailed(.blocked) })
        XCTAssertFalse(journal.entries.contains { $0.event == .recovery(.attempt) },
                       "no delayed attempt actually ran")
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, starts)
    }

    func testManualStartSupersedesPendingMAXResumeWithoutDuplicates() async throws {
        let (model, max, _, session, journal) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        model.account.maxResumePolicy = MAXResumePolicy(
            maxAttempts: 3, baseDelay: 0.2, maxDelay: 0.2)

        model.receive(["kind": "login-error"])
        await waitFor { !model.account.running && model.account.maxResumePending }
        model.receive(["kind": "ready", "groups": []])
        await waitFor { !model.account.transitioning }
        XCTAssertTrue(model.account.maxResumePending)

        // A simultaneous human start wins and cancels the delayed retry.
        await model.account.start()
        XCTAssertTrue(model.account.running)
        XCTAssertFalse(model.account.maxResumePending)

        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(model.account.running)
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, 2,
                       "exactly the initial run plus the manual start")
        XCTAssertFalse(journal.entries.contains { $0.event == .recovery(.attempt) },
                       "a manual start is not a recovery attempt")
        await model.account.stop()
    }

    func testStaleCallbacksNeverReviveRetiredRun() async throws {
        let (model, max, transport, session, _) = await startAndDisconnect()
        // startAndDisconnect already retired the original run; lastRun still
        // points at it until recovery re-arms with a fresh run.
        let firstRun = max.lastRun!
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }
        let currentRun = max.lastRun!.uuidString
        XCTAssertNotEqual(currentRun, firstRun.uuidString)

        // Old-run MAX frame is ignored by the account receiver.
        max.onMessage?(["kind": "message", "accountRun": firstRun.uuidString, "chat": "-2001",
                        "id": "stale", "sender": "Старый", "text": "устаревшее"])
        // Old-run direct TDLib send is rejected by the core gate.
        let accepted = await session.sendBridge(chatID: "-1001", text: "устаревшее", run: firstRun)
        XCTAssertFalse(accepted)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(max.submittedTexts.isEmpty)
        XCTAssertFalse(transport.sent.contains { ($0 as NSString).contains("устаревшее") })
        await model.account.stop()
        model.account.shutdown()
    }

    private func savedPairs() -> [AccountPair] {
        [AccountPair(maxID: "-2002", tgID: "-1002"), AccountPair(maxID: "-2001", tgID: "-1001")]
    }

    private func connectBoth(_ model: Model, _ session: BridgeSession) {
        model.receive(["kind": "ready", "accountSession": 1])
        session.processIncoming(AccountGroupFixtures.ready)
        session.processIncoming(AccountGroupFixtures.connected)
    }

    private func reply(_ transport: RecoveryTransport, _ session: BridgeSession, to index: Int,
                       error: Int? = 404) async throws {
        await waitFor { transport.groupRequests.count > index }
        let request = try XCTUnwrap(transport.groupRequests.dropFirst(index).first)
        session.processIncoming(AccountGroupFixtures.groupPage(request.extra, error: error))
    }

    func testColdLaunchDiscoversSavedPairsAcrossPagesAndStartsOnlyManually() async throws {
        let saved = savedPairs()
        let (model, max, transport, session, _) = make(savedPairs: saved, autoGroupPages: false)
        let account = model.account
        defer { account.shutdown() }

        XCTAssertTrue(account.maxGroups.isEmpty)
        XCTAssertTrue(account.groups.isEmpty)
        connectBoth(model, session)
        await waitFor { transport.groupRequests.count == 1 && account.maxAvailability.count == 4 }
        AccountGroupFixtures.addGroup(1, to: session)
        try await reply(transport, session, to: 0, error: nil)
        try await reply(transport, session, to: 1)
        await waitFor { transport.groupRequests.count == 3 }
        AccountGroupFixtures.addGroup(2, to: session, archive: true)
        AccountGroupFixtures.addGroup(3, to: session, archive: true)
        session.processIncoming(#"{"@type":"updateSupergroup","supergroup":{"id":3,"status":{"@type":"chatMemberStatusLeft"}}}"#)
        try await reply(transport, session, to: 2)
        await waitFor { account.telegramAvailability.count == 2 }
        XCTAssertEqual(transport.groupRequests.map(\.list), ["chatListMain", "chatListMain", "chatListArchive"])
        XCTAssertEqual(account.phase, .stopped)
        XCTAssertFalse(account.wantsRunning)
        XCTAssertTrue(max.configurations.isEmpty)
        XCTAssertTrue(account.canStart)

        await account.start()
        XCTAssertTrue(account.running, account.status)
        XCTAssertEqual(account.pairs, saved)
        XCTAssertEqual(max.configurations.last?.chats, saved.map(\.maxID))
        XCTAssertEqual(transport.groupRequests.count, 3, "Recent TDLib discovery is reused")
    }

    func testManualRefreshAndStartJoinEachAutomaticLoad() async throws {
        let (model, max, transport, session, _) = make(savedPairs: savedPairs(), autoGroupPages: false)
        let account = model.account
        defer { account.shutdown() }
        max.deferGroups = true
        connectBoth(model, session)
        await waitFor { max.groupRequests == 1 && transport.groupRequests.count == 1 }
        XCTAssertTrue(account.canStart, "Missing snapshots must allow manual start")

        let refreshMAX = Task { await model.refreshGroups() }
        let refreshTelegram = Task { await account.refreshTelegramGroups() }
        let start = Task { await account.start() }
        await waitFor { account.canStop }
        XCTAssertEqual(account.maxAvailability.state, .loading)
        XCTAssertEqual(account.telegramAvailability.state, .loading)
        XCTAssertTrue(account.status.contains("Загружаем"))
        XCTAssertFalse(account.canRestart)
        model.receive(["kind": "ready", "accountSession": 1])
        session.processIncoming(AccountGroupFixtures.connected)
        XCTAssertEqual(max.groupRequests, 1)
        XCTAssertEqual(transport.groupRequests.count, 1)

        try max.completeGroups(1, with: .success(AccountGroupFixtures.maxGroups(2)))
        for index in 1...2 { AccountGroupFixtures.addGroup(index, to: session) }
        try await reply(transport, session, to: 0)
        try await reply(transport, session, to: 1)
        await start.value
        await refreshMAX.value
        await refreshTelegram.value
        XCTAssertTrue(account.running, account.status)
        XCTAssertEqual(max.groupRequests, 1)
        XCTAssertEqual(transport.groupRequests.count, 2)
    }

    func testManualGroupRefreshKeepsSeparateCountsAcrossRepeatedAndArchivedPages() async throws {
        let saved = savedPairs()
        let (model, max, transport, session, _) = make(savedPairs: saved, autoGroupPages: false)
        let account = model.account
        defer { account.shutdown() }
        account.groupDiagnosticsEnabled = true
        max.groupResult = AccountGroupFixtures.maxGroups(5)
        connectBoth(model, session)
        for index in 1...5 { AccountGroupFixtures.addGroup(index, to: session) }
        try await reply(transport, session, to: 0, error: nil)
        AccountGroupFixtures.addGroup(1, to: session)
        session.processIncoming(#"{"@type":"updateNewChat","chat":{"id":-3001,"title":"Fixture private","type":{"@type":"chatTypePrivate","user_id":1},"chat_lists":[{"@type":"chatListMain"}]}}"#)
        session.processIncoming(#"{"@type":"updateSupergroup","supergroup":{"id":701,"status":{"@type":"chatMemberStatusMember"}}}"#)
        session.processIncoming(#"{"@type":"updateNewChat","chat":{"id":-3002,"title":"Fixture channel","type":{"@type":"chatTypeSupergroup","supergroup_id":701,"is_channel":true},"chat_lists":[{"@type":"chatListMain"}]}}"#)
        try await reply(transport, session, to: 1)
        try await reply(transport, session, to: 2)
        await waitFor { account.maxAvailability.count == 5 && account.telegramAvailability.count == 5 }
        let initialTelegramIDs = Set((1...5).map { "-100\($0)" })
        XCTAssertEqual(Set(account.groups.map(\.id)), initialTelegramIDs)
        XCTAssertEqual(Set(account.maxGroups.map(\.id)), Set(max.groupResult.map(\.id)))

        max.deferGroups = true
        let maxRefresh = Task { await model.refreshGroups() }
        let telegramRefresh = Task { await account.refreshTelegramGroups() }
        await waitFor { max.groupRequests == 2 && transport.groupRequests.count == 4 }
        try await reply(transport, session, to: 2) // archive completion from the retired discovery
        XCTAssertEqual(transport.groupRequests.count, 4)
        XCTAssertEqual(account.telegramAvailability.state, .loading)
        try max.completeGroups(2, with: .success([]))
        try await reply(transport, session, to: 3)
        for index in 6...10 { AccountGroupFixtures.addGroup(index, to: session, archive: true) }
        session.processIncoming(#"{"@type":"updateChatAddedToList","chat_id":"-1001","chat_list":{"@type":"chatListArchive"}}"#)
        try await reply(transport, session, to: 4)
        await maxRefresh.value
        await telegramRefresh.value

        XCTAssertEqual(account.maxAvailability.count, 0)
        XCTAssertEqual(account.telegramAvailability.count, 10)
        XCTAssertEqual(Set(account.groups.map(\.id)), Set((1...10).map { "-100\($0)" }))
        XCTAssertEqual(account.pairs, saved)
        XCTAssertTrue(max.configurations.isEmpty)
        XCTAssertEqual(account.groupDiagnosticLines, """
        MAX outcome=complete displayed=0
        Telegram outcome=complete pages=2 displayed=10 mainGroups=5 archiveOnlyGroups=5 private=1 channels=1 other=0 ineligibleGroups=0
        """)
        XCTAssertEqual(MaxWeb.safeGroupDiagnostic(["outcome": "unsafe text", "chat": "unsafe value", "pages": 2]), """
        MAX opcode=53 outcome=bridgeError pages=2 replies=0 dialog=0 chat=0 channel=0 other=0 duplicates=0 groups=0
        """)
    }

    func testPartialErrorAndOfflineSnapshotsPreserveSavedPairsAndDenyStart() async throws {
        let saved = savedPairs()
        let (model, max, transport, session, _) = make(savedPairs: saved, autoGroupPages: false)
        let account = model.account
        defer { account.shutdown() }
        max.groupResult = AccountGroupFixtures.maxGroups(1)
        connectBoth(model, session)
        await waitFor { account.maxAvailability.count == 1 }
        try await reply(transport, session, to: 0, error: 500)
        await waitFor { account.telegramAvailability.state == .failed }
        XCTAssertEqual(account.pairs, saved)

        let start = Task { await account.start() }
        try await reply(transport, session, to: 1)
        try await reply(transport, session, to: 2)
        await start.value
        XCTAssertTrue(account.status.contains("недоступны"), account.status)
        XCTAssertTrue(account.canStart, "The user must be able to retry")
        XCTAssertTrue(max.configurations.isEmpty)
        XCTAssertEqual(account.telegramAvailability.count, 0)
        XCTAssertEqual(account.pairs, saved)

        session.processIncoming(AccountGroupFixtures.offline)
        model.receive(["kind": "disconnected"])
        await waitFor { !account.telegramConnected }
        XCTAssertNil(account.maxAvailability.count)
        XCTAssertNil(account.telegramAvailability.count)
        XCTAssertFalse(account.canStart)
        XCTAssertEqual(account.pairs, saved)
        XCTAssertEqual(transport.groupRequests.count, 3)
    }

    func testMAXUnavailableAndLoadedEmptyHaveDifferentStartOutcomes() async throws {
        let saved = savedPairs()
        let (model, max, _, session, _) = make(savedPairs: saved)
        let account = model.account
        defer { account.shutdown() }
        max.deferGroups = true
        for index in 1...2 { AccountGroupFixtures.addGroup(index, to: session) }
        connectBoth(model, session)
        await waitFor { max.groupRequests == 1 && account.telegramAvailability.count == 2 }
        XCTAssertEqual(account.maxAvailability.state, .loading)
        XCTAssertNil(account.maxAvailability.count)

        let first = Task { await account.start() }
        await waitFor { account.canStop }
        try max.completeGroups(1, with: .failure(RecoveryMax.Failure.rejected))
        await first.value
        XCTAssertEqual(account.maxAvailability.state, .failed)
        XCTAssertNil(account.maxAvailability.count)
        XCTAssertTrue(account.status.contains("Не удалось проверить группы MAX"), account.status)

        let second = Task { await account.start() }
        await waitFor { max.groupRequests == 2 }
        try max.completeGroups(2, with: .success([]))
        await second.value
        XCTAssertEqual(account.maxAvailability.count, 0)
        XCTAssertTrue(account.status.contains("недоступны в MAX"), account.status)
        XCTAssertEqual(account.pairs, saved)
        XCTAssertTrue(max.configurations.isEmpty)
    }

    func testRemovedTelegramMembershipRejectsARecentlyDiscoveredPair() async throws {
        let saved = savedPairs()
        let (model, max, transport, session, _) = make(savedPairs: saved)
        let account = model.account
        defer { account.shutdown() }
        for index in 1...2 { AccountGroupFixtures.addGroup(index, to: session) }
        connectBoth(model, session)
        await waitFor { account.telegramAvailability.count == 2 && account.maxAvailability.count == 4 }

        session.processIncoming(#"{"@type":"updateSupergroup","supergroup":{"id":2,"status":{"@type":"chatMemberStatusLeft"}}}"#)
        await account.start()
        XCTAssertFalse(account.running)
        XCTAssertTrue(account.status.contains("Telegram не подтвердил доступ"))
        XCTAssertNil(account.telegramAvailability.count)
        XCTAssertEqual(transport.groupRequests.count, 2)
        XCTAssertNil(max.configurations.last?.run)
        XCTAssertEqual(account.pairs, saved)
    }

    func testStopAndMAXDisconnectInvalidatePendingManualStart() async throws {
        let (model, max, transport, session, _) = make(savedPairs: savedPairs())
        let account = model.account
        defer { account.shutdown() }
        max.deferGroups = true
        for index in 1...2 { AccountGroupFixtures.addGroup(index, to: session) }
        connectBoth(model, session)
        await waitFor { max.groupRequests == 1 && account.telegramAvailability.count == 2 }
        let first = Task { await account.start() }
        await waitFor { account.canStop }
        let loading = BridgeMenuPresentation(model: model)
        XCTAssertEqual(loading.bridge, "Мост проверяет группы…")
        XCTAssertFalse(loading.canStart)
        XCTAssertTrue(loading.canStop)
        XCTAssertFalse(loading.canRestart)
        let delegate = AppDelegate()
        BridgeStatusMenu(model: model, appDelegate: delegate).stop()
        XCTAssertFalse(account.canStop)
        XCTAssertNil(delegate.settingsWindow)
        try max.completeGroups(1, with: .success(AccountGroupFixtures.maxGroups(2)))
        await first.value
        XCTAssertTrue(max.configurations.isEmpty)
        XCTAssertEqual(account.maxAvailability.state, .waiting)
        XCTAssertNil(account.maxAvailability.count, "Manual stop retires a pending MAX result")

        let next = Task { await account.start() }
        await waitFor { max.groupRequests == 2 }
        model.receive(["kind": "disconnected"])
        XCTAssertFalse(account.wantsRunning)
        model.receive(["kind": "ready", "accountSession": 2])
        await waitFor { max.groupRequests == 3 }
        try max.completeGroups(2, with: .success(AccountGroupFixtures.maxGroups(4)))
        await next.value
        XCTAssertNil(account.maxAvailability.count, "The retired socket result must be ignored")
        try max.completeGroups(3, with: .success(AccountGroupFixtures.maxGroups(2)))
        await waitFor { account.maxAvailability.count == 2 }
        // The disconnect expressed a fresh work intent (the second manual
        // start), so the next authenticated ready resumes exactly once.
        await waitFor { account.running }
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, 1)
        XCTAssertEqual(transport.groupRequests.count, 2)
    }

    func testModeSwitchConfirmsAndRetiresAccountStartWhileGroupsAreLoading() async throws {
        let (model, max, _, session, _) = make(savedPairs: savedPairs())
        let account = model.account
        defer { account.shutdown() }
        max.deferGroups = true
        for index in 1...2 { AccountGroupFixtures.addGroup(index, to: session) }
        connectBoth(model, session)
        await waitFor { max.groupRequests == 1 && account.telegramAvailability.count == 2 }
        let start = Task { await account.start() }
        await waitFor { account.wantsRunning }

        model.selectMode(.bot)
        XCTAssertEqual(model.pendingModeSwitch, .bot)
        XCTAssertEqual(model.runtimeMode, .account)
        model.confirmModeSwitch()
        XCTAssertEqual(model.runtimeMode, .bot)
        model.selectMode(.account)
        try max.completeGroups(1, with: .success(AccountGroupFixtures.maxGroups(2)))
        await start.value

        XCTAssertTrue(account.telegramConnected)
        XCTAssertFalse(account.wantsRunning)
        XCTAssertFalse(account.running)
        XCTAssertTrue(max.configurations.isEmpty)
    }

    func testTelegramDisconnectCancelsPendingStartAndDoesNotResumeItOnReconnect() async throws {
        let (model, max, transport, session, _) = make(savedPairs: savedPairs(), autoGroupPages: false)
        let account = model.account
        defer { account.shutdown() }
        connectBoth(model, session)
        await waitFor { transport.groupRequests.count == 1 && account.canStart }
        let start = Task { await account.start() }
        await waitFor { account.canStop }

        session.processIncoming(AccountGroupFixtures.offline)
        await waitFor { !account.wantsRunning && !account.telegramConnected }
        await start.value
        session.processIncoming(AccountGroupFixtures.connected)
        for index in 1...2 { AccountGroupFixtures.addGroup(index, to: session) }
        try await reply(transport, session, to: 1)
        try await reply(transport, session, to: 2)
        await waitFor { account.telegramAvailability.count == 2 }
        XCTAssertTrue(max.configurations.isEmpty)
        XCTAssertFalse(account.wantsRunning)
    }

    func testLateTelegramPageIsIgnoredAfterNewAuthSession() async throws {
        let (model, max, transport, session, _) = make(savedPairs: savedPairs(), autoGroupPages: false)
        let account = model.account
        defer { account.shutdown() }
        connectBoth(model, session)
        await waitFor { transport.groupRequests.count == 1 }
        AccountGroupFixtures.addGroup(1, to: session)
        let oldExtra = try XCTUnwrap(transport.groupRequests.first?.extra)
        session.processIncoming(AccountGroupFixtures.authLost)
        await waitFor { account.authStep != "ready" && account.telegramAvailability.state == .waiting }

        session.processIncoming(AccountGroupFixtures.ready)
        await waitFor { transport.groupRequests.count == 2 }
        session.processIncoming(AccountGroupFixtures.groupPage(oldExtra))
        XCTAssertEqual(account.telegramAvailability.state, .loading)
        AccountGroupFixtures.addGroup(3, to: session)
        try await reply(transport, session, to: 1)
        try await reply(transport, session, to: 2)
        await waitFor { account.telegramAvailability.count == 1 }

        XCTAssertEqual(transport.groupRequests.map(\.list), ["chatListMain", "chatListMain", "chatListArchive"])
        XCTAssertEqual(account.groups.map(\.id), ["-1003"])
        XCTAssertTrue(max.configurations.isEmpty)
        XCTAssertEqual(account.pairs.map(\.tgID), ["-1002", "-1001"])
    }

    func testEchoAndUncertainInFlightSendAcrossWebKitRecovery() async throws {
        let (model, max, transport, session, journal) = make()
        defer { model.prepareForTermination() }
        model.sleepBeforeMAXProcessRetry = { _ in }
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        // A MAX→TG send is recorded but never confirmed: its delivery outcome
        // is uncertain at the moment of disconnect.
        max.onMessage?(["kind": "message", "accountRun": max.lastRun!.uuidString, "chat": "-2002",
                        "id": "uncertain", "sender": "Петя", "text": "исходный текст"])
        await waitFor { self.sendExtra(in: transport, index: 0) != nil }
        let extra = sendExtra(in: transport, index: 0)!
        let sendsBefore = transport.sent.filter { self.tgChatID(in: $0) != nil }.count

        let groupsBefore = max.groupRequests
        max.webViewWebContentProcessDidTerminate(max.view)
        await waitFor { !model.account.running }
        XCTAssertNil(model.account.maxAvailability.count)
        await waitFor { max.loads == 1 }
        max.webView(max.view, didStartProvisionalNavigation: nil)
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }
        XCTAssertGreaterThan(max.groupRequests, groupsBefore)
        XCTAssertEqual(model.account.maxAvailability.count, 4)
        for event in [AccountTwoRoutesJournal.Recovery.maxPageRetryScheduled, .maxPageRetryAttempt, .maxPageRecovered] {
            XCTAssertTrue(journal.entries.contains { $0.event == .recovery(event) })
        }

        // Late response and echo of the retired in-flight send.
        session.processIncoming(#"{"@type":"message","@extra":"\#(extra)","chat_id":-1002,"id":30,"sending_state":{"@type":"messageSendingStatePending"}}"#)
        session.processIncoming(#"{"@type":"updateNewMessage","message":{"id":30,"chat_id":-1002,"is_outgoing":true,"author_signature":"Петя","content":{"@type":"messageText","text":{"text":"эхо после recovery"}}}}"#)
        // A different human text with a fresh ID must still be forwarded.
        session.processIncoming(#"{"@type":"updateNewMessage","message":{"id":31,"chat_id":-1002,"is_outgoing":true,"author_signature":"Человек","content":{"@type":"messageText","text":{"text":"человек после recovery"}}}}"#)
        try? await Task.sleep(for: .milliseconds(300))

        XCTAssertFalse(max.submittedTexts.contains { $0.text.contains("эхо после recovery") },
                       "late echo of an uncertain send must be suppressed")
        XCTAssertTrue(max.submittedTexts.contains { $0.text.contains("человек после recovery") })
        XCTAssertEqual(transport.sent.filter { self.tgChatID(in: $0) != nil }.count, sendsBefore,
                       "uncertain send is never blindly retried")
        let raw = try String(contentsOf: journal.url)
        for forbidden in ["СЕКРЕТНЫЙ", "эхо после recovery", "человек после recovery", "uncertain", "-2002"] {
            XCTAssertFalse(raw.localizedCaseInsensitiveContains(forbidden), "journal leaked: \(forbidden)")
        }
        await model.account.stop()
    }

    func testBridgeStopDuringWebKitBackoffStillAllowsTransportRecovery() async {
        let (model, max, _, session, _) = make()
        defer { model.prepareForTermination() }
        model.sleepBeforeMAXProcessRetry = { _ in }
        await authorize(session)
        await pair(model)
        await model.account.start()
        XCTAssertTrue(model.account.running)
        let run = max.lastRun

        max.webViewWebContentProcessDidTerminate(max.view)
        XCTAssertTrue(model.account.canStop)
        model.account.stopByUser()
        XCTAssertFalse(model.account.canStop)
        await waitFor { max.loads == 1 }
        max.webView(max.view, didStartProvisionalNavigation: nil)
        model.receive(["kind": "ready"])
        await waitFor { model.account.maxAvailability.count == 4 }
        XCTAssertTrue(model.maxReady)
        XCTAssertFalse(model.account.running)
        XCTAssertEqual(max.lastRun, run)
    }

    // MARK: - MAX page readiness watchdog

    /// RED→GREEN: an automatic MAX disconnect that leaves the page's JS world
    /// dead posts `disconnected` repeatedly but never a new authenticated
    /// `ready`. The watchdog must reload the page through the bounded
    /// WebKit-recovery path so the relay can reconnect and the existing
    /// bounded start can resume both routes.
    func testReadinessWatchdogReloadsDeadMAXPage() async throws {
        let (model, max, _, session, journal) = make()
        defer { model.account.shutdown() }
        model.sleepBeforeMAXProcessRetry = { _ in }
        model.account.maxPageWatchdogPolicy = MAXPageWatchdogPolicy(
            readyTimeout: 0.05, maxReloads: 3, window: 600)
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        XCTAssertEqual(max.loads, 0)

        model.receive(["kind": "disconnected"])
        await waitFor { !model.account.running }
        // No ready is ever posted; the watchdog must reload exactly once.
        await waitFor { max.loads == 1 }
        XCTAssertTrue(model.account.maxResumePending)
        XCTAssertEqual(model.account.maxPageWatchdogReloads, 1)
        XCTAssertTrue(journal.entries.contains { $0.event == .recovery(.maxPageRetryScheduled) })
        XCTAssertTrue(journal.entries.contains { $0.event == .recovery(.maxPageRetryAttempt) })

        // The reloaded page authenticates: the pre-existing bounded start
        // resumes both routes on a fresh run.
        let startsBefore = max.configurations.filter { $0.run != nil }.count
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }
        XCTAssertFalse(model.account.maxResumePending)
        XCTAssertEqual(model.account.maxPageWatchdogReloads, 0, "a ready starts a fresh reload budget")
        XCTAssertEqual(max.configurations.filter { $0.run != nil }.count, startsBefore + 1)
        XCTAssertEqual(max.configurations.filter { $0.run != nil && $0.chats == ["-2001", "-2002"] }.count,
                       2, "both routes are re-armed")
        await model.account.stop()
    }

    func testReadinessWatchdogDoesNotReloadWhenReadyArrivesInTime() async {
        let (model, max, _, session, _) = make()
        defer { model.account.shutdown() }
        model.account.maxPageWatchdogPolicy = MAXPageWatchdogPolicy(
            readyTimeout: 0.15, maxReloads: 3, window: 600)
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        model.receive(["kind": "disconnected"])
        await waitFor { !model.account.running }
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(max.loads, 0, "a live authenticated ready must never be reloaded over")
        XCTAssertFalse(model.account.maxPageWatchdogActive)
        await model.account.stop()
    }

    func testReadinessWatchdogDoesNotReloadAfterManualStop() async {
        let (model, max, _, session, journal) = make()
        defer { model.account.shutdown() }
        model.account.maxPageWatchdogPolicy = MAXPageWatchdogPolicy(
            readyTimeout: 0.05, maxReloads: 3, window: 600)
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        model.receive(["kind": "disconnected"])
        await waitFor { !model.account.running }
        await model.account.stop()
        XCTAssertFalse(model.account.maxResumePending)
        XCTAssertFalse(model.account.maxPageWatchdogActive)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(max.loads, 0, "a manual stop must cancel the pending reload")
        XCTAssertFalse(journal.entries.contains { $0.event == .recovery(.maxPageRetryScheduled) })
    }

    func testReadinessWatchdogExhaustsReloadBudgetAndBlocks() async {
        let (model, max, _, session, journal) = make()
        defer { model.account.shutdown() }
        model.sleepBeforeMAXProcessRetry = { _ in }
        model.account.maxPageWatchdogPolicy = MAXPageWatchdogPolicy(
            readyTimeout: 0.02, maxReloads: 2, window: 600)
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        model.receive(["kind": "disconnected"])
        await waitFor { !model.account.running }
        await waitFor { model.account.phase == .error }
        XCTAssertEqual(max.loads, 2, "no more than the bounded reload budget")
        XCTAssertFalse(model.account.maxResumePending)
        XCTAssertFalse(model.account.wantsRunning)
        XCTAssertTrue(model.account.maxPageRecoveryBlocked)
        XCTAssertTrue(journal.entries.contains { $0.event == .recovery(.blocked) })
        XCTAssertTrue(journal.entries.contains { $0.event == .startFailed(.blocked) })

        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(max.loads, 2, "an exhausted watchdog must stop reloading")

        // A later authenticated ready must not revive the exhausted bridge.
        model.receive(["kind": "ready", "groups": []])
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(model.account.running)
        XCTAssertEqual(max.loads, 2)
        await model.account.stop()
    }

    func testRepeatedDisconnectedDoesNotRestartWatchdogOrDuplicateReloads() async {
        let (model, max, _, session, journal) = make()
        defer { model.account.shutdown() }
        model.sleepBeforeMAXProcessRetry = { _ in }
        model.account.maxPageWatchdogPolicy = MAXPageWatchdogPolicy(
            readyTimeout: 0.3, maxReloads: 3, window: 600)
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        model.receive(["kind": "disconnected"])
        await waitFor { !model.account.running }
        // relay.js repeats `disconnected` about every 36 s; simulate two
        // repeats inside the watchdog window.
        try? await Task.sleep(for: .milliseconds(150))
        model.receive(["kind": "disconnected"])
        model.receive(["kind": "disconnected"])

        // Fires from the original arm time, not from the repeats.
        await waitFor({ max.loads == 1 }, timeout: 0.25)
        XCTAssertEqual(max.loads, 1)
        XCTAssertEqual(journal.entries.filter { $0.event == .recovery(.maxPageRetryScheduled) }.count, 1)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(max.loads, 1, "a repeat must not schedule a second reload")
        await model.account.stop()
    }
}
