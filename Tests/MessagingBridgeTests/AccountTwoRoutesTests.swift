import ImageIO
import XCTest
import SwiftUI
import TelegramAccountCore
import WebKit
@testable import MessagingBridge

/// Synthetic TDLib transport: no network, no real session, no messages read.
/// Every `send` is recorded as raw JSON so the tests can inspect the exact
/// request. Only enqueued fixture frames reach the production reader.
private final class FakeAccountTransport: BridgeTransport {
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
    func enqueue(_ frame: String) {
        lock.lock(); defer { lock.unlock() }
        output.append(frame)
    }
    func receive(timeout: Double) -> String? {
        Thread.sleep(forTimeInterval: 0.005)
        lock.lock(); defer { lock.unlock() }
        return output.isEmpty ? nil : output.removeFirst()
    }
    func execute(_ json: String) -> String? { nil }
    func close() {}
}

private struct RestoredAccountCredentials: SecretStore {
    func read(account: String) throws -> Data? {
        try JSONEncoder().encode(AccountTwoRouteBridge.TelegramCredentials(apiID: 1, apiHash: "fixture"))
    }
    func save(_ data: Data, account: String) throws { XCTFail("unexpected credential write") }
    func forget(account: String) throws { XCTFail("unexpected credential delete") }
}

@MainActor
private final class AccountMax: MaxWeb {
    enum Failure: Error { case rejected }
    private(set) var submittedTexts: [(chat: String, text: String)] = []
    private(set) var submittedMedia: [(chat: String, kind: MaxMediaKind, name: String, mime: String, bytes: Data)] = []
    private(set) var deliveryOrder: [String] = []
    private(set) var configured: [[String]] = []
    var failingChats: Set<String> = []
    var textError: Error = MaxWeb.AccountSendError.rejected
    var textGate: (() async -> Void)?
    private(set) var textAttempts = 0
    var rejectingMedia = false
    var mediaError: Error?
    var mediaGate: (() async -> Void)?
    var groupsGate: (() async throws -> Void)?
    private(set) var groupLoads = 0
    override var websiteDataStore: WKWebsiteDataStore { fixtureStore }
    private let fixtureStore = WKWebsiteDataStore.nonPersistent()
    private(set) var loads = 0
    override func load() { loads += 1 }
    private(set) var lastRun: UUID?
    override func configureAccount(chats: [String], run: UUID?) async throws {
        configured.append(chats)
        lastRun = run
    }
    override func sendAccount(chat: String, text: String, run: UUID) async throws {
        textAttempts += 1
        if failingChats.contains(chat) { throw textError }
        await textGate?()
        if run != lastRun { throw CancellationError() }
        submittedTexts.append((chat, text))
        deliveryOrder.append(chat + ":text")
    }
    override func sendAccountMedia(chat: String, kind: MaxMediaKind, data: Data, text: String,
                                   fileName: String, mime: String, duration: Int, run: UUID) async throws {
        submittedMedia.append((chat, kind, fileName, mime, data))
        deliveryOrder.append(chat + ":media")
        await mediaGate?()
        if let mediaError { throw mediaError }
        if rejectingMedia { throw MaxWeb.AccountSendError.rejected }
    }
    override func refreshGroups() async throws -> [MessagingBridge.Group] {
        groupLoads += 1
        try await groupsGate?()
        return AccountGroupFixtures.maxGroups(5)
    }
}

@MainActor
final class AccountTwoRoutesTests: XCTestCase {
    private var suites: [String] = []
    private var dirs: [URL] = []

    override func tearDown() {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
        suites.removeAll(); dirs.removeAll()
        super.tearDown()
    }

    private func make(enabled: Bool = true, mediaCache: ManagedMediaCache? = nil,
                      launchOptIn: Bool? = nil,
                      storedPairs: [AccountPair]? = nil,
                      preset: ((UserDefaults) -> Void)? = nil) -> (Model, AccountMax, FakeAccountTransport, BridgeSession) {
        let suite = "AccountRoutes." + UUID().uuidString
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        preset?(defaults)
        if let launchOptIn { defaults.set(launchOptIn, forKey: AccountTwoRouteBridge.autoStartOnLaunchKey) }
        if let storedPairs { defaults.set(try! JSONEncoder().encode(storedPairs), forKey: AccountTwoRoutes.pairsKey) }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccountRoutes-\(UUID().uuidString)", isDirectory: true)
        dirs.append(dir)
        let journal = AccountTwoRoutesJournal(fileURL: dir.appendingPathComponent("journal.jsonl"))
        let max = AccountMax()
        let model = Model(defaults: defaults,
                          eventLog: EventLog(fileURL: dir.appendingPathComponent("events.jsonl")),
                          max: max, accountEnabled: enabled, accountJournal: journal,
                          accountSecretStore: storedPairs == nil ? nil : RestoredAccountCredentials())
        let transport = FakeAccountTransport()
        var callback: ((BridgeEvent) -> Void)?
        let session = BridgeSession(transport: transport, mediaCache: mediaCache) { callback?($0) }
        model.account.sessionFactory = { handler in
            callback = handler
            return session
        }
        model.account.standaloneIsRunning = { false }
        model.account.maxResumePolicy = MAXResumePolicy(maxAttempts: 3, baseDelay: 0.01, maxDelay: 0.02)
        if storedPairs == nil {
            model.account.initialize()
        } else {
            model.account.parameterApplier = { _, _ in }
        }
        return (model, max, transport, session)
    }

    private func authorize(_ session: BridgeSession, count: Int = 2) async {
        session.processIncoming(AccountGroupFixtures.ready)
        for index in 1...count { AccountGroupFixtures.addGroup(index, to: session) }
        session.processIncoming(AccountGroupFixtures.connected)
    }

    private func pair(_ model: Model) async {
        model.receive(["kind": "ready"])
        await model.refreshGroups()
        await model.account.refreshTelegramGroups()
        XCTAssertTrue(model.account.savePair(maxID: "-2001", tgID: "-1001"))
        XCTAssertTrue(model.account.savePair(maxID: "-2002", tgID: "-1002"))
    }

    private func tgText(id: Int, chat: String, text: String, outgoing: Bool = false,
                        content: String = "messageText") -> String {
        let body = content == "messageText"
            ? #"{"@type":"messageText","text":{"text":"\#(text)"}}"#
            : #"{"@type":"messagePhoto","caption":{"text":"\#(text)"}}"#
        return #"{"@type":"updateNewMessage","message":{"id":\#(id),"chat_id":"\#(chat)","is_outgoing":\#(outgoing),"content":\#(body)}}"#
    }

    private func waitFor(_ condition: @escaping @MainActor () -> Bool, timeout: TimeInterval = 3) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("condition not met in \(timeout)s"); return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func tgChatID(in json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["@type"] as? String == "sendMessage" else { return nil }
        let value = object["chat_id"]
        if let number = value as? NSNumber { return number.stringValue }
        return value as? String
    }

    /// Texts of the TDLib sendMessage requests (MAX → Telegram direction).
    private func tgSentTexts(in transport: FakeAccountTransport) -> [String] {
        transport.sent.compactMap { json in
            guard let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["@type"] as? String == "sendMessage",
                  let content = object["input_message_content"] as? [String: Any],
                  let formatted = content["text"] as? [String: Any] else { return nil }
            return formatted["text"] as? String
        }
    }

    /// Receipts for every sent sendMessage so `sendBridge` continuations resume:
    /// a pending-state @extra response (temporary ID) plus the terminal
    /// updateMessageSendSucceeded that finishes the request.
    private func receiptPendingSends(_ transport: FakeAccountTransport, replied: inout Set<String>) {
        for json in transport.sent {
            guard let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["@type"] as? String == "sendMessage",
                  let extra = object["@extra"] as? String,
                  !replied.contains(extra) else { continue }
            replied.insert(extra)
            let chat = (object["chat_id"] as? NSNumber)?.stringValue
                ?? (object["chat_id"] as? String) ?? "-100"
            transport.enqueue(#"{"@type":"message","chat_id":"\#(chat)","id":41,"sending_state":{"@type":"messageSendingStatePending"},"@extra":"\#(extra)"}"#)
            transport.enqueue(#"{"@type":"updateMessageSendSucceeded","old_message_id":41,"message":{"chat_id":"\#(chat)","id":52}}"#)
        }
    }

    func testLaunchStartWaitsForRestoredConnectionsAndCompleteListsOnce() async {
        let pairs = [AccountPair(maxID: "-2001", tgID: "-1001")]
        let (model, max, transport, session) = make(launchOptIn: true, storedPairs: pairs)
        defer { model.account.shutdown() }
        var finishMAX: CheckedContinuation<Void, Error>?
        max.groupsGate = { try await withCheckedThrowingContinuation { finishMAX = $0 } }

        model.account.restoreTelegramOnLaunch()
        model.receive(["kind": "nav", "stage": "start"])
        model.receive(["kind": "nav", "stage": "fail-provisional", "category": "dns"])
        XCTAssertTrue(model.account.launchStartPending)
        XCTAssertTrue(max.configured.isEmpty)
        model.retryAccountMAXPage()
        model.receive(["kind": "nav", "stage": "start"])
        model.receive(["kind": "nav", "stage": "finish"])
        XCTAssertTrue(model.account.launchStartPending)
        XCTAssertTrue(max.configured.isEmpty)
        model.receive(["kind": "ready"])
        await waitFor { finishMAX != nil }
        XCTAssertTrue(max.configured.isEmpty)
        await authorize(session)
        await waitFor { model.account.telegramAvailability.count == 2 }
        XCTAssertFalse(model.account.running)
        XCTAssertTrue(max.configured.isEmpty)
        let rescan = Task { await model.account.refreshMAXGroups() }
        model.receive(["kind": "ready"])
        session.processIncoming(AccountGroupFixtures.connected)
        model.account.restoreTelegramOnLaunch()
        finishMAX?.resume()
        await rescan.value

        await waitFor { model.account.running && !model.account.launchStartPending }
        XCTAssertEqual(max.groupLoads, 1)
        XCTAssertEqual(max.configured, [["-2001"]])
        XCTAssertTrue(model.account.launchStartStatus.contains("выполнен"))
        model.account.stopByUser()
        await waitFor { !model.account.transitioning }
        model.receive(["kind": "ready"])
        session.processIncoming(AccountGroupFixtures.connected)
        model.account.restoreTelegramOnLaunch()
        XCTAssertFalse(model.account.running)
        XCTAssertEqual(max.configured, [["-2001"], []])
        XCTAssertFalse(transport.sent.contains { $0.contains("sendMessage") || $0.contains("setAuthentication") })
        XCTAssertTrue(max.submittedTexts.isEmpty)
    }

    func testLaunchStartStopsWhileWaitingForGroupsAndNeverRearms() async {
        let pairs = [AccountPair(maxID: "-2001", tgID: "-1001")]
        let (model, max, _, session) = make(launchOptIn: true, storedPairs: pairs)
        defer { model.account.shutdown() }
        var finishMAX: CheckedContinuation<Void, Error>?
        max.groupsGate = { try await withCheckedThrowingContinuation { finishMAX = $0 } }

        model.account.restoreTelegramOnLaunch()
        let waiting = BridgeMenuPresentation(model: model)
        XCTAssertEqual(waiting.bridge, "Мост ожидает автозапуска")
        XCTAssertFalse(waiting.canStart)
        XCTAssertTrue(waiting.canStop)
        XCTAssertFalse(waiting.canRestart)
        await authorize(session)
        model.receive(["kind": "ready"])
        await waitFor { finishMAX != nil && model.account.wantsRunning }
        let delegate = AppDelegate()
        BridgeStatusMenu(model: model, appDelegate: delegate).stop()
        XCTAssertNil(delegate.settingsWindow)
        max.groupsGate = nil
        finishMAX?.resume()
        await model.account.refreshMAXGroups()
        model.account.restoreTelegramOnLaunch()
        XCTAssertTrue(model.account.launchStartStatus.contains("отменён"))
        XCTAssertTrue(model.account.autoStartOnLaunch)
        XCTAssertFalse(model.account.running)
        XCTAssertTrue(max.configured.isEmpty)
    }

    func testLaunchStartNeedsOptInAndEnablingAfterOpenWaitsUntilNextLaunch() async {
        let pairs = [AccountPair(maxID: "-2001", tgID: "-1001")]
        let (model, max, _, session) = make(storedPairs: pairs)
        defer { model.account.shutdown() }
        XCTAssertFalse(model.account.autoStartOnLaunch)
        model.account.restoreTelegramOnLaunch()
        model.account.setAutoStartOnLaunch(true)
        await authorize(session)
        model.receive(["kind": "ready"])
        await model.account.refreshMAXGroups()
        await model.account.refreshTelegramGroups()
        XCTAssertTrue(model.account.autoStartOnLaunch)
        XCTAssertFalse(model.autoStart)
        XCTAssertTrue(model.account.launchStartStatus.contains("следующего открытия"))
        XCTAssertFalse(model.account.running)
        XCTAssertTrue(max.configured.isEmpty)
    }

    func testLaunchStartEndsOnInvalidGroupsWithoutAutomaticRetry() async {
        let pairs = [AccountPair(maxID: "-2001", tgID: "-9999")]
        let (model, max, _, session) = make(launchOptIn: true, storedPairs: pairs)
        defer { model.account.shutdown() }
        model.account.restoreTelegramOnLaunch()
        await authorize(session)
        model.receive(["kind": "ready"])
        await waitFor { model.account.phase == .error && !model.account.launchStartPending }
        XCTAssertTrue(model.account.launchStartStatus.contains("недоступны в Telegram"))
        model.receive(["kind": "ready"])
        session.processIncoming(AccountGroupFixtures.connected)
        XCTAssertEqual(max.groupLoads, 1)
        XCTAssertTrue(max.configured.isEmpty)
    }

    func testAuthLossOrPairChangeCancelsLaunchBeforeMAXIsReady() async {
        let pairs = [AccountPair(maxID: "-2001", tgID: "-1001")]
        for edit in [false, true] {
            let (model, max, _, session) = make(launchOptIn: true, storedPairs: pairs)
            defer { model.account.shutdown() }
            model.account.restoreTelegramOnLaunch()
            await authorize(session)
            await waitFor { model.account.telegramConnected }
            if edit {
                XCTAssertTrue(model.account.removePair(id: pairs[0].id))
            } else {
                session.processIncoming(#"{"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateWaitPhoneNumber"}}"#)
                await waitFor { model.account.authStep == "waitPhoneNumber" }
                await authorize(session)
            }
            model.receive(["kind": "ready"])
            await model.account.refreshMAXGroups()
            XCTAssertTrue(model.account.launchStartStatus.contains("отменён"))
            XCTAssertTrue(max.configured.isEmpty)
        }
    }

    func testStoppingLaunchAfterNavigationFailureDoesNotRestartOnMAXReady() async {
        let pairs = [AccountPair(maxID: "-2001", tgID: "-1001")]
        let (model, max, _, session) = make(launchOptIn: true, storedPairs: pairs)
        defer { model.account.shutdown() }
        model.account.restoreTelegramOnLaunch()
        await authorize(session)
        model.receive(["kind": "nav", "stage": "start"])
        model.receive(["kind": "nav", "stage": "fail-provisional", "category": "dns"])
        XCTAssertTrue(model.account.launchStartPending)
        model.account.stopByUser()

        model.retryAccountMAXPage()
        model.receive(["kind": "nav", "stage": "start"])
        model.receive(["kind": "ready"])
        await model.account.refreshMAXGroups()
        XCTAssertTrue(model.account.launchStartStatus.contains("отменён"))
        XCTAssertTrue(model.maxReady)
        XCTAssertFalse(model.account.running)
        XCTAssertTrue(max.configured.isEmpty)
    }

    func testWebKitRecoveryHonorsOptInAndStopWhileWaitingForLaunch() async {
        let pairs = [AccountPair(maxID: "-2001", tgID: "-1001")]
        for (optIn, stop) in [(false, false), (true, false), (true, true)] {
            let (model, max, _, session) = make(launchOptIn: optIn, storedPairs: pairs)
            defer { model.prepareForTermination() }
            model.sleepBeforeMAXProcessRetry = { _ in }
            model.account.restoreTelegramOnLaunch()
            await authorize(session)
            await waitFor { model.account.telegramAvailability.count == 2 }

            model.openMAXForAccount()
            max.webViewWebContentProcessDidTerminate(max.view)
            XCTAssertEqual(model.account.launchStartPending, optIn)
            if stop { model.account.stopByUser() }
            await waitFor { max.loads == 2 }
            max.webView(max.view, didStartProvisionalNavigation: nil)
            model.receive(["kind": "ready"])
            await waitFor { model.account.maxAvailability.count == 5 }
            if optIn && !stop { await waitFor { model.account.running } }
            XCTAssertEqual(model.account.running, optIn && !stop)
            XCTAssertEqual(max.configured, optIn && !stop ? [["-2001"]] : [])
            XCTAssertEqual(max.groupLoads, 1)
        }
    }

    func testStaticStickerAndMissingCodecKeepPairOrderAndCleanDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        dirs.append(root)
        let cache = try ManagedMediaCache(root: root, freeSpace: { 2_000_000_000 })
        let (model, max, transport, session) = make(mediaCache: cache)
        defer { model.account.shutdown() }
        await authorize(session)
        session.processIncoming(#"{"@type":"ok","@extra":"bridge-media-storage-option"}"#)
        session.processIncoming(#"{"@type":"ok","@extra":"bridge-media-disable-optimizer"}"#)
        await pair(model)
        await model.account.start()

        func sticker(chat: String, id: Int, fileID: Int, format: String) {
            session.processIncoming(#"{"@type":"updateNewMessage","message":{"id":\#(id),"chat_id":"\#(chat)","content":{"@type":"messageSticker","sticker":{"format":{"@type":"\#(format)"},"sticker":{"id":\#(fileID)}}}}}"#)
        }

        func requests(_ type: String) -> [[String: Any]] {
            transport.sent.compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
            }.filter { $0["@type"] as? String == type }
        }

        sticker(chat: "-1002", id: 21, fileID: 55, format: "stickerFormatWebp")
        session.processIncoming(tgText(id: 22, chat: "-1002", text: "After B"))
        sticker(chat: "-1001", id: 21, fileID: 56, format: "stickerFormatWebm")
        sticker(chat: "-1001", id: 22, fileID: 57, format: "stickerFormatTgs")
        session.processIncoming(tgText(id: 23, chat: "-1001", text: "After A"))
        await waitFor { requests("downloadFile").count == 1 && model.account.sent == [1, 0] }
        XCTAssertEqual(model.account.skipped, [2, 0])
        XCTAssertEqual(max.deliveryOrder, ["-2001:text"])
        let request = try XCTUnwrap(requests("downloadFile").first)
        XCTAssertEqual(request["limit"] as? Int, BridgeMedia.stickerByteLimit)
        XCTAssertEqual(request["file_id"] as? Int, 55)
        let extra = try XCTUnwrap(request["@extra"] as? String)
        let folder = cache.tdlibURL.appendingPathComponent("stickers")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let path = folder.appendingPathComponent("test.webp")
        try AccountStickerTests.webP.write(to: path)
        session.processIncoming(#"{"@type":"file","@extra":"\#(extra)","id":55,"local":{"path":"\#(path.path)","is_downloading_completed":true}}"#)
        await waitFor { model.account.sent == [1, 2] && requests("deleteFile").count == 1 }
        XCTAssertEqual(max.deliveryOrder, ["-2001:text", "-2002:media", "-2002:text"])
        let media = try XCTUnwrap(max.submittedMedia.first)
        XCTAssertEqual(media.chat, "-2002")
        XCTAssertEqual(media.kind, .photo)
        XCTAssertEqual(media.name, "sticker.png")
        XCTAssertEqual(media.mime, "image/png")
        XCTAssertEqual(media.bytes, try AccountSticker.png(from: AccountStickerTests.webP))

        // This is the synthetic TDLib transport's completion of deleteFile.
        let deleteExtra = try XCTUnwrap(requests("deleteFile").first?["@extra"] as? String)
        XCTAssertEqual(deleteExtra, extra + "-delete")
        try FileManager.default.removeItem(at: path)
        session.processIncoming(#"{"@type":"ok","@extra":"\#(deleteExtra)"}"#)
        XCTAssertEqual(try cache.usage(), 0)
        // Valid WebP outside the managed TDLib directory must fail safely.
        let unmanaged = root.appendingPathComponent("private-fixture.webp")
        try AccountStickerTests.webP.write(to: unmanaged)
        sticker(chat: "-1002", id: 23, fileID: 58, format: "stickerFormatWebp")
        await waitFor { requests("downloadFile").count == 2 }
        let rejectedExtra = try XCTUnwrap(requests("downloadFile").last?["@extra"] as? String)
        session.processIncoming(#"{"@type":"file","@extra":"\#(rejectedExtra)","id":58,"local":{"path":"\#(unmanaged.path)","is_downloading_completed":true}}"#)
        await waitFor { model.account.skipped == [2, 1] }
        XCTAssertEqual(max.submittedMedia.count, 1)
        XCTAssertEqual(requests("deleteFile").count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unmanaged.path))
        model.receive(["kind": "debug", "stage": "media", "code": "uploadFailed", "error": unmanaged.path])
        model.receive(["kind": "debug", "stage": "media", "code": unmanaged.path])
        let persisted = String(decoding: try JSONEncoder().encode(model.account.journal.entries), as: UTF8.self)
        XCTAssertFalse(persisted.contains("private-fixture"))
        XCTAssertTrue(model.account.journal.entries.contains { $0.event == .maxMediaStage(.uploadFailed) })
        XCTAssertTrue(model.eventLog.entries.isEmpty)
        let events = model.account.journal.entries.map(\.event)
        XCTAssertTrue(events.contains(.routeSend(route: .init(position: 2), direction: .toMAX,
                                                  result: .skippedDownloadOutsideCache)))
        XCTAssertTrue(events.contains(.routeSend(route: .init(position: 1), direction: .toMAX,
                                                  result: .skippedAnimatedSticker)))
        XCTAssertFalse(events.contains(.routeSend(route: .init(position: 2), direction: .toMAX,
                                                   result: .skippedAnimatedSticker)))
    }

    func testBundledStickerCodecsUseAccountOutboundRouteAndCleanCache() async throws {
        guard let app = ProcessInfo.processInfo.environment["BRIDGE_STICKER_TEST_APP"] else {
            throw XCTSkip("Set BRIDGE_STICKER_TEST_APP to the signed candidate for the codec smoke test")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        dirs.append(root)
        let cache = try ManagedMediaCache(root: root, freeSpace: { 2_000_000_000 })
        let (model, max, transport, session) = make(mediaCache: cache)
        defer { model.account.shutdown() }
        model.account.stickerToolsBundle = try XCTUnwrap(Bundle(path: app))
        await authorize(session)
        session.processIncoming(#"{"@type":"ok","@extra":"bridge-media-storage-option"}"#)
        session.processIncoming(#"{"@type":"ok","@extra":"bridge-media-disable-optimizer"}"#)
        await pair(model)
        await model.account.start()

        func requests(_ type: String) -> [[String: Any]] {
            transport.sent.compactMap {
                (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
            }.filter { $0["@type"] as? String == type }
        }

        let fixtures: [(String, String, Data, Int, Double)] = [
            ("static", "Webp", AccountStickerTests.webP, 1, 0),
            ("animated", "Webp", AccountStickerTests.animatedWebP, 2, 0.4),
            ("vector", "Tgs", AccountStickerTests.vectorTGS, 6, 0.6),
            ("video", "Webm", AccountStickerTests.videoWebM, 18, 0.6),
            ("fractional", "Tgs", AccountStickerTests.fractionalTGS, 6, 6 / 29.97),
            ("external-asset", "Tgs", AccountStickerTests.externalAssetTGS, 0, 0)
        ]
        let folder = cache.tdlibURL.appendingPathComponent("stickers")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for (index, (name, format, bytes, frames, duration)) in fixtures.enumerated() {
            let id = 80 + index
            session.processIncoming(#"{"@type":"updateNewMessage","message":{"id":\#(id),"chat_id":"-1001","can_be_saved":true,"content":{"@type":"messageSticker","is_premium":false,"sticker":{"@type":"sticker","format":{"@type":"stickerFormat\#(format)"},"sticker":{"@type":"file","id":\#(id),"size":\#(bytes.count)}}}}}"#)
            await waitFor { requests("downloadFile").count == index + 1 }
            let extra = try XCTUnwrap(requests("downloadFile").last?["@extra"] as? String)
            let path = folder.appendingPathComponent("input-\(index)")
            try bytes.write(to: path)
            session.processIncoming(#"{"@type":"file","@extra":"\#(extra)","id":\#(id),"local":{"path":"\#(path.path)","is_downloading_completed":true}}"#)
            await waitFor { requests("deleteFile").count == index + 1 }
            try FileManager.default.removeItem(at: path)
            session.processIncoming(#"{"@type":"ok","@extra":"\#(extra)-delete"}"#)
            XCTAssertEqual(try cache.usage(), 0)
            if frames == 0 {
                XCTAssertTrue(model.account.journal.entries.contains {
                    $0.event == .stickerDiagnostic(route: .init(position: 1), format: .tgs,
                                                  step: .conversion, failure: .unsupported)
                })
                XCTAssertEqual(model.account.skipped, [1, 0])
                XCTAssertEqual(max.submittedMedia.count, index)
                XCTAssertTrue(model.account.routeStatus[0].contains("Telegram → MAX · TGS · конвертация"))
                XCTAssertTrue(model.account.routeStatus[0].contains("неподдерживаемые возможности"))
                continue
            }
            guard max.submittedMedia.count == index + 1 else {
                XCTFail("No outbound fixture \(name): \(model.account.routeStatus)")
                return
            }
            let outbound = max.submittedMedia[index]
            let ext = frames > 1 ? "gif" : "png"
            XCTAssertEqual(outbound.chat, "-2001")
            XCTAssertEqual(outbound.kind, .photo)
            XCTAssertEqual(outbound.name, "sticker.\(ext)")
            XCTAssertEqual(outbound.mime, "image/\(ext)")
            let category = ["Webp": "WebP", "Webm": "WebM", "Tgs": "TGS"][format]
            XCTAssertTrue(model.account.routeStatus[0].contains("Telegram → MAX · \(try XCTUnwrap(category)) · отправка"))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(outbound.bytes as CFData, nil))
            XCTAssertEqual(CGImageSourceGetCount(source), frames)
            let first = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let staticSize = frames == 1 ? 8 : 32
            XCTAssertEqual(first.width, staticSize)
            XCTAssertEqual(first.height, staticSize)
            let context = try XCTUnwrap(CGContext(data: nil, width: staticSize, height: staticSize,
                                                  bitsPerComponent: 8, bytesPerRow: staticSize * 4,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(first, in: CGRect(x: 0, y: 0, width: staticSize, height: staticSize))
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertEqual(pixels[(staticSize - 1) * 4 + 3], 0)
            XCTAssertEqual(pixels[(staticSize / 2 * staticSize + staticSize / 4) * 4 + 3], 255)
            if frames > 1 {
                let last = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, frames - 1, nil))
                context.clear(CGRect(x: 0, y: 0, width: staticSize, height: staticSize))
                context.draw(last, in: CGRect(x: 0, y: 0, width: staticSize, height: staticSize))
                XCTAssertEqual(pixels[(staticSize / 2 * staticSize + staticSize / 4) * 4 + 3], 0)
                let delays = (0..<frames).compactMap { frame -> Double? in
                    let props = CGImageSourceCopyPropertiesAtIndex(source, frame, nil) as? [CFString: Any]
                    let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                    return gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
                }
                XCTAssertEqual(delays.count, frames)
                XCTAssertEqual(delays.reduce(0, +), duration, accuracy: 0.02)
            }
            if let directory = ProcessInfo.processInfo.environment["BRIDGE_STICKER_SMOKE_DIR"] {
                try outbound.bytes.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).\(ext)"))
            }
        }
        XCTAssertEqual(model.account.sent, [5, 0])
    }

    func testStickerIngressStatusesDistinguishDirectionsAndHideRawFormat() async throws {
        let (model, max, transport, session) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        let run = try XCTUnwrap(max.lastRun).uuidString

        model.receive(["kind": "message", "accountRun": run, "chat": "-2002", "id": "41",
                       "hasMedia": true, "unsupportedMedia": true, "unsupportedNativeSticker": true])
        XCTAssertTrue(model.account.routeStatus[1].contains("MAX → Telegram · нативный стикер MAX · фильтр"))

        session.processIncoming(#"{"@type":"updateNewMessage","message":{"id":42,"chat_id":"-1001","can_be_saved":false,"content":{"@type":"messageSticker","sticker":{"format":{"@type":"stickerFormatWebp"},"sticker":{"id":42}}}}}"#)
        await waitFor { model.account.skipped == [1, 1] }
        XCTAssertTrue(model.account.routeStatus[0].contains("Telegram → MAX · WebP · фильтр"))

        session.processIncoming(#"{"@type":"updateNewMessage","message":{"id":43,"chat_id":"-1001","can_be_saved":true,"content":{"@type":"messageSticker","sticker":{"format":{"@type":"PRIVATE_RAW_FORMAT"},"sticker":{"id":43}}}}}"#)
        await waitFor { model.account.skipped == [2, 1] }
        XCTAssertTrue(model.account.routeStatus[0].contains("Telegram → MAX · неизвестный формат стикера · разбор"))
        XCTAssertFalse(model.account.routeStatus.joined().contains("PRIVATE_RAW_FORMAT"))
        XCTAssertFalse(transport.sent.contains { $0.contains("downloadFile") || $0.contains("sendMessage") })
        XCTAssertTrue(max.submittedMedia.isEmpty)
    }

    func testNativeMAXEmojiReportsOnlySafeStatusAndKeepsExistingText() async throws {
        let (model, max, transport, session) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        let run = try XCTUnwrap(max.lastRun).uuidString
        model.receive(["kind": "message", "accountRun": run, "chat": "-2001", "id": "41",
                       "hasMedia": true, "unsupportedNativeEmoji": true, "text": ""])
        model.receive(["kind": "message", "accountRun": run, "chat": "-2002", "id": "41",
                       "hasMedia": true, "unsupportedNativeEmoji": true, "text": "PRIVATE_NATIVE_TEXT 🙂"])
        await waitFor { transport.sent.compactMap(self.tgChatID).count == 1 }
        XCTAssertEqual(model.account.skipped, [1, 1])
        XCTAssertEqual(transport.sent.compactMap(self.tgChatID), ["-1002"])
        XCTAssertTrue(transport.sent.contains { $0.contains("PRIVATE_NATIVE_TEXT") })
        let journal = try String(contentsOf: model.account.journal.fileURL, encoding: .utf8)
        XCTAssertTrue(journal.contains("routeSend.p1.toTG.skippedNativeEmoji"))
        XCTAssertTrue(journal.contains("routeSend.p2.toTG.skippedNativeEmoji"))
        XCTAssertFalse(journal.contains("PRIVATE_NATIVE_TEXT"))
    }

    func testPairEditorSupportsOneThroughFourPairsAndRejectsDuplicateEndpoints() async throws {
        let (model, max, _, session) = make()
        defer { model.account.shutdown() }
        await authorize(session, count: 5)
        model.receive(["kind": "ready"])
        await model.refreshGroups()
        await model.account.refreshTelegramGroups()

        XCTAssertFalse(model.account.canStart)
        XCTAssertFalse(model.account.savePair(maxID: "-2001", tgID: "-9999"))
        for index in 1...4 {
            XCTAssertTrue(model.account.savePair(maxID: "-200\(index)", tgID: "-100\(index)"))
            XCTAssertEqual(model.account.pairs.count, index)
            await model.account.start()
            XCTAssertTrue(model.account.running, model.account.status)
            XCTAssertEqual(max.configured.last, (1...index).map { "-200\($0)" })
            XCTAssertEqual(model.account.sent, Array(repeating: 0, count: index))
            let first = try XCTUnwrap(model.account.pairs.first)
            XCTAssertFalse(model.account.savePair(id: first.id, maxID: "-2005", tgID: "-1005"))
            XCTAssertFalse(model.account.removePair(id: first.id))
            await model.account.stop()
        }
        let savedIDs = model.account.pairs.map(\.id)
        XCTAssertFalse(model.account.savePair(maxID: "-2005", tgID: "-1003"))
        XCTAssertFalse(model.account.savePair(maxID: "-2003", tgID: "-1005"))
        XCTAssertFalse(model.account.savePair(id: savedIDs[1], maxID: "-2005", tgID: "-1003"))
        XCTAssertTrue(model.account.savePair(id: savedIDs[1], maxID: "-2005", tgID: "-1005"))
        XCTAssertEqual(model.account.pairs.map(\.id), savedIDs)
        XCTAssertEqual(model.account.pairs.map(\.maxID), ["-2001", "-2005", "-2003", "-2004"])
        XCTAssertTrue(model.account.removePair(id: savedIDs[0]))
        XCTAssertEqual(model.account.pairs.map(\.id), Array(savedIDs.dropFirst()))
        XCTAssertEqual(model.account.routeStatus.count, 3)
    }

    func testThirdPairKeepsOrderAndDedupeThroughRecovery() async throws {
        let (model, max, transport, session) = make()
        defer { model.account.shutdown() }
        await authorize(session, count: 3)
        await pair(model)
        XCTAssertTrue(model.account.savePair(maxID: "-2003", tgID: "-1003"))
        await model.account.start()
        let run = try XCTUnwrap(max.lastRun)
        max.failingChats = ["-2001"]

        // Same message ID is valid in three groups. Pair 1 failing must not
        // discard or reorder pair 3's queued messages.
        for chat in ["-1001", "-1002", "-1003"] {
            session.processIncoming(tgText(id: 20, chat: chat, text: "PRIVATE_TEXT_1"))
        }
        session.processIncoming(tgText(id: 20, chat: "-1003", text: "duplicate"))
        session.processIncoming(tgText(id: 21, chat: "-1003", text: "PRIVATE_TEXT_2"))
        await waitFor { model.account.sent == [0, 1, 2] }
        let thirdTexts = max.submittedTexts.filter { $0.chat == "-2003" }.map(\.text)
        XCTAssertEqual(thirdTexts, ["Telegram:\nPRIVATE_TEXT_1", "Telegram:\nPRIVATE_TEXT_2"])

        func maxText(run: UUID, id: String) {
            model.receive(["kind": "message", "accountRun": run.uuidString,
                           "chat": "-2003", "id": id, "text": "PRIVATE_FROM_MAX"])
        }
        maxText(run: run, id: "same")
        await waitFor { transport.sent.compactMap(self.tgChatID).count == 1 }
        XCTAssertEqual(transport.sent.compactMap(self.tgChatID), ["-1003"])

        model.receive(["kind": "disconnected"])
        await waitFor { !model.account.running && !model.account.transitioning }
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running && max.lastRun != run }
        let resumed = try XCTUnwrap(max.lastRun)
        maxText(run: run, id: "stale")
        maxText(run: resumed, id: "same")
        maxText(run: resumed, id: "new")
        await waitFor { transport.sent.compactMap(self.tgChatID).count == 2 }
        XCTAssertEqual(transport.sent.compactMap(self.tgChatID), ["-1003", "-1003"])

        let journal = model.account.journal
        XCTAssertTrue(journal.entries.contains {
            $0.event == .routeSend(route: .init(position: 3), direction: .toTG, result: .skippedDuplicate)
        })
        let exported = try String(contentsOf: XCTUnwrap(journal.export()), encoding: .utf8)
        let persisted = try String(contentsOf: journal.url, encoding: .utf8)
        XCTAssertTrue(persisted.contains("routeSend.p3.toTG.skippedDuplicate"))
        for secret in ["-1003", "-2003", "PRIVATE", "Telegram group", run.uuidString, resumed.uuidString] {
            XCTAssertFalse(persisted.contains(secret))
            XCTAssertFalse(exported.contains(secret))
        }
        await model.account.stop()
        XCTAssertFalse(model.account.wantsRunning)
    }

    /// The shared signature setting applies to the account-mode MAX → Telegram
    /// direction; switching it mid-run needs no bridge restart.
    func testForwardSignatureNoneThenLiveSwitchOnMAXToTelegram() async throws {
        let (model, max, transport, session) = make(preset: {
            $0.set(ForwardSignature.none.rawValue, forKey: ForwardSignature.defaultsKey)
        })
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        let run = try XCTUnwrap(max.lastRun)
        var replied: Set<String> = []
        max.onMessage?(["kind": "message", "accountRun": run.uuidString, "chat": "-2002", "id": "m1",
                        "sender": "Маша", "text": "без подписи"])
        await waitFor { !self.tgSentTexts(in: transport).isEmpty }
        receiptPendingSends(transport, replied: &replied)
        XCTAssertEqual(tgSentTexts(in: transport), ["без подписи"],
                       ".none must relay the bare text with no label or colon")

        // Switching the persisted setting applies to the very next message.
        model.forwardSignature = .authorAndSource
        max.onMessage?(["kind": "message", "accountRun": run.uuidString, "chat": "-2002", "id": "m2",
                        "sender": "Маша", "text": "с подписью"])
        await waitFor { self.tgSentTexts(in: transport).count == 2 }
        receiptPendingSends(transport, replied: &replied)
        XCTAssertEqual(tgSentTexts(in: transport).last, "Маша (MAX):\nс подписью")
        await model.account.stop()
    }

    func testRoutingBothPairsBothDirectionsWithOneReceiver() async throws {
        let (model, max, transport, session) = make()
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        max.onMessage?(["kind": "message", "accountRun": max.lastRun!.uuidString, "chat": "-2001", "id": "m1", "sender": "Маша", "text": "из A"])
        max.onMessage?(["kind": "message", "accountRun": max.lastRun!.uuidString, "chat": "-2002", "id": "m2", "sender": "Петя", "text": "из B"])
        max.onMessage?(["kind": "message", "accountRun": max.lastRun!.uuidString, "chat": "-2999", "id": "m3", "sender": "Незнакомец", "text": "вне пар"])

        await waitFor { transport.sent.filter { self.tgChatID(in: $0) != nil }.count >= 2 }
        let tgSends = transport.sent.compactMap { self.tgChatID(in: $0) }
        XCTAssertEqual(Set(tgSends), ["-1001", "-1002"])
        XCTAssertFalse(transport.sent.contains { ($0 as NSString).contains("вне пар") })
        XCTAssertEqual(model.account.sent, [0, 0])
        for frame in transport.sent where tgChatID(in: frame) != nil {
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
            let extra = try XCTUnwrap(request["@extra"] as? String)
            let chat = try XCTUnwrap(tgChatID(in: frame))
            transport.enqueue(#"{"@type":"message","chat_id":"\#(chat)","id":41,"sending_state":{"@type":"messageSendingStatePending"},"@extra":"\#(extra)"}"#)
        }
        transport.enqueue(#"{"@type":"updateMessageSendFailed","old_message_id":41,"message":{"chat_id":-1001,"id":41}}"#)
        await waitFor { model.account.routeStatus[0].contains("ошибка отправки") }
        XCTAssertEqual(model.account.sent, [0, 0])
        transport.enqueue(#"{"@type":"updateMessageSendSucceeded","old_message_id":41,"message":{"chat_id":-1002,"id":52}}"#)
        await waitFor { model.account.sent == [0, 1] }
        print("Synthetic TDLib receipts after A failed and B succeeded: \(model.account.sent)")
        transport.enqueue(tgText(id: 11, chat: "-1001", text: "текст в A"))
        transport.enqueue(tgText(id: 12, chat: "-1002", text: "текст в B"))
        transport.enqueue(tgText(id: 13, chat: "-9999", text: "вне пар"))
        await waitFor { max.submittedTexts.count == 2 }
        XCTAssertFalse(max.submittedTexts.contains { $0.text.contains("вне пар") })
        XCTAssertEqual(Set(max.submittedTexts.map(\.chat)), ["-2001", "-2002"])
        XCTAssertTrue(max.submittedTexts.contains { $0.chat == "-2001" && $0.text.contains("текст в A") })
        XCTAssertTrue(max.submittedTexts.contains { $0.chat == "-2002" && $0.text.contains("текст в B") })

        XCTAssertTrue(model.account.running)
        await model.account.stop()
        model.account.shutdown()
    }

    func testOnlyNewTextAfterStartMediaSkippedAndNoHistory() async {
        let (model, max, _, session) = make()
        await authorize(session)
        await pair(model)

        // Old message (id <= watermark at selection) is history and is ignored.
        session.processIncoming(tgText(id: 5, chat: "-1001", text: "старая история"))
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        session.processIncoming(tgText(id: 20, chat: "-1001", text: "новый текст", content: "messagePhoto"))
        session.processIncoming(tgText(id: 21, chat: "-1001", text: "новый текст"))
        max.onMessage?(["kind": "message", "accountRun": max.lastRun!.uuidString, "chat": "-2002", "id": "media", "sender": "Маша", "text": ""])

        await waitFor { max.submittedTexts.count >= 1 }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(max.submittedTexts.map(\.text), ["Telegram:\nновый текст"])
        XCTAssertFalse(max.submittedTexts.contains { $0.text.contains("старая история") })
        XCTAssertFalse(max.submittedTexts.contains { $0.text.contains("новый текст") == false })
        XCTAssertEqual(model.account.skipped, [1, 1], "TG media and MAX empty text are explicit skips")
        await model.account.stop()
        model.account.shutdown()
    }

    func testEchoSuppressedBothDirectionsAndIdsDeduplicated() async throws {
        let (model, max, transport, session) = make()
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        session.processIncoming(tgText(id: 11, chat: "-1001", text: "уникальный текст"))
        await waitFor { max.submittedTexts.count == 1 }
        // The same MAX id twice is deduplicated.
        max.onMessage?(["kind": "message", "accountRun": max.lastRun!.uuidString, "chat": "-2002", "id": "same", "sender": "Петя", "text": "из B"])
        max.onMessage?(["kind": "message", "accountRun": max.lastRun!.uuidString, "chat": "-2002", "id": "same", "sender": "Петя", "text": "из B"])
        // An outgoing update is the user's own message unless its ID is tied to
        // one of our sends. The MAX→TG send above is still pending; correlate
        // its echo by @extra instead of dropping all outgoing texts.
        await waitFor { transport.sent.contains { self.tgChatID(in: $0) == "-1002" } }
        let frame = try XCTUnwrap(transport.sent.first { self.tgChatID(in: $0) == "-1002" })
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
        let extra = try XCTUnwrap(request["@extra"] as? String)
        session.processIncoming(#"{"@type":"message","@extra":"\#(extra)","chat_id":-1002,"id":30,"sending_state":{"@type":"messageSendingStatePending"}}"#)
        session.processIncoming(tgText(id: 30, chat: "-1002", text: "из B", outgoing: true))

        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(max.submittedTexts.count, 1)
        XCTAssertEqual(transport.sent.filter { self.tgChatID(in: $0) != nil }.count, 1)
        XCTAssertEqual(model.account.sent[1], 0, "recording a TDLib send does not confirm it")
        await model.account.stop()
        model.account.shutdown()
    }

    func testStartWaitsForRouteReadinessBeforeClaimingSuccess() async throws {
        let (model, _, _, session) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        let journal = model.account.journal
        var release: CheckedContinuation<AccountRouteReadiness, Never>?
        model.account.maxRouteReadinessProvider = { _, _ in
            await withCheckedContinuation { release = $0 }
        }
        model.account.routeReadinessTimeout = 5
        model.account.routeReadinessPollInterval = 0.01
        let starting = Task { await model.account.start() }
        await waitFor { release != nil }
        await waitFor { journal.entries.contains { $0.event == .startWaiting(.maxRoutes) } }
        XCTAssertFalse(model.account.running)
        XCTAssertFalse(journal.entries.contains { $0.event == .startSucceeded })
        XCTAssertTrue(model.account.status.contains("ожидаем"))
        release?.resume(returning: .ready)
        await starting.value
        XCTAssertTrue(model.account.running)
        XCTAssertTrue(journal.entries.contains { $0.event == .startSucceeded })
    }

    func testStartReadinessTimeoutIsVisibleFailureNotSuccess() async throws {
        let (model, _, _, session) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        model.account.maxRouteReadinessProvider = { _, _ in .waiting(.maxRoutes) }
        model.account.routeReadinessTimeout = 0.1
        model.account.routeReadinessPollInterval = 0.01
        await model.account.start()
        XCTAssertFalse(model.account.running)
        XCTAssertEqual(model.account.phase, .error)
        XCTAssertTrue(model.account.journal.entries.contains {
            $0.event == .startFailed(.readinessTimeout)
        })
        XCTAssertFalse(model.account.journal.entries.contains { $0.event == .startSucceeded })
        XCTAssertTrue(model.account.status.contains("маршруты не открылись"))
    }

    func testWebKitSendFailureKeepsItemAndOnlyManualRetryResends() async throws {
        let (model, max, _, session) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        max.failingChats = ["-2001"]
        max.textError = NSError(domain: WKError.errorDomain,
                                code: WKError.Code.javaScriptExceptionOccurred.rawValue,
                                userInfo: [NSLocalizedDescriptionKey: "PRIVATE_TEXT"])
        session.processIncoming(tgText(id: 41, chat: "-1001", text: "uncertain text"))
        await waitFor { model.account.deliveryUncertain == [true, false] }
        XCTAssertEqual(max.textAttempts, 1)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(max.textAttempts, 1, "an uncertain send is never retried automatically")
        XCTAssertTrue(max.submittedTexts.isEmpty)
        XCTAssertTrue(model.account.routeStatus[0].contains("не подтверждена"))
        XCTAssertTrue(model.account.journal.entries.contains {
            $0.event == .routeSend(route: .init(position: 1), direction: .toMAX, result: .deliveryUncertain)
        })

        max.failingChats = []
        model.account.retryUncertainDelivery(index: 0)
        await waitFor { max.submittedTexts.count == 1 }
        XCTAssertEqual(max.textAttempts, 2)
        XCTAssertEqual(model.account.deliveryUncertain, [false, false])
        XCTAssertEqual(model.account.sent[0], 1)
    }

    func testInFlightSendInterruptedByDisconnectIsKeptAsUncertain() async throws {
        let (model, max, _, session) = make()
        defer { model.account.shutdown() }
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        var release: CheckedContinuation<Void, Never>?
        max.textGate = { await withCheckedContinuation { release = $0 } }
        session.processIncoming(tgText(id: 61, chat: "-1001", text: "in flight"))
        await waitFor { release != nil }

        // The run is retired while WebKit still owns the call: the item must be
        // moved to the recovered queue as held, never dropped or resent.
        model.receive(["kind": "disconnected"])
        await waitFor { !model.account.running }
        await waitFor { max.lastRun == nil }
        release?.resume()
        try? await Task.sleep(for: .milliseconds(50))
        max.textGate = nil
        model.receive(["kind": "ready", "groups": []])
        await waitFor { model.account.running }
        XCTAssertEqual(model.account.deliveryUncertain, [true, false])
        XCTAssertTrue(max.submittedTexts.isEmpty, "an interrupted in-flight send is never resent automatically")
        XCTAssertTrue(model.account.routeStatus[0].contains("не подтверждена"))

        model.account.retryUncertainDelivery(index: 0)
        await waitFor { max.submittedTexts.count == 1 }
        XCTAssertEqual(max.submittedTexts.first?.text.contains("in flight"), true)
    }

    func testMediaRejectionDoesNotLatchEitherTelegramToMAXRoute() async throws {
        try await mediaFailureScenario(ambiguous: false)
    }

    func testAmbiguousMediaTimeoutIsNotRetried() async throws {
        try await mediaFailureScenario(ambiguous: true)
    }

    func testPhotoWebKitFailureIsDiagnosedWithoutRetryOrCaptionFallback() async throws {
        let error = NSError(domain: WKError.errorDomain,
                            code: WKError.Code.javaScriptExceptionOccurred.rawValue,
                            userInfo: [NSLocalizedDescriptionKey: "PRIVATE_TEXT https://private.invalid",
                                       "WKJavaScriptExceptionMessage": "PRIVATE_SESSION"])
        try await mediaFailureScenario(ambiguous: true, webKitError: error)
    }

    private func mediaFailureScenario(ambiguous: Bool, webKitError: Error? = nil) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        dirs.append(root)
        let cache = try ManagedMediaCache(root: root, freeSpace: { 2_000_000_000 })
        let (model, max, transport, session) = make(mediaCache: cache)
        defer { model.account.shutdown() }
        max.rejectingMedia = true
        if ambiguous { max.mediaError = webKitError ?? URLError(.timedOut) }
        var releaseMedia: [CheckedContinuation<Void, Never>] = []
        max.mediaGate = { await withCheckedContinuation { releaseMedia.append($0) } }
        await authorize(session)
        session.processIncoming(#"{"@type":"ok","@extra":"bridge-media-storage-option"}"#)
        session.processIncoming(#"{"@type":"ok","@extra":"bridge-media-disable-optimizer"}"#)
        await pair(model)
        await model.account.start()
        for index in 1...2 {
            session.processIncoming(#"{"@type":"updateNewMessage","message":{"id":21,"chat_id":"-100\#(index)","content":{"@type":"messagePhoto","caption":{"text":"original caption"},"photo":{"sizes":[{"type":"x","width":1,"height":1,"photo":{"id":\#(index)}}]}}}}"#)
        }
        await waitFor { transport.sent.filter { $0.contains("downloadFile") }.count == 2 }
        let requests = transport.sent.compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }.filter { $0["@type"] as? String == "downloadFile" }
        XCTAssertEqual(requests.count, 2)
        let photos = cache.tdlibURL.appendingPathComponent("photos")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: false)
        for request in requests {
            let id = try XCTUnwrap(request["file_id"] as? Int)
            let extra = try XCTUnwrap(request["@extra"] as? String)
            let path = photos.appendingPathComponent("photo-\(id).jpg")
            try Data([1, 2, 3]).write(to: path)
            session.processIncoming(#"{"@type":"file","@extra":"\#(extra)","id":\#(id),"local":{"path":"\#(path.path)","is_downloading_completed":true}}"#)
            // Queue a text while the failed media is still being processed.
            session.processIncoming(tgText(id: 22, chat: "-100\(id)", text: "queued"))
        }
        await waitFor { releaseMedia.count == 2 }
        releaseMedia.forEach { $0.resume() }
        let result: AccountTwoRoutesJournal.SendResult = ambiguous ? .deliveryUncertain : .failure
        await waitFor { model.account.journal.entries.filter {
            $0.event == .routeSend(route: .init(position: 1), direction: .toMAX, result: result)
            || $0.event == .routeSend(route: .init(position: 2), direction: .toMAX, result: result)
        }.count == 2 }
        for index in 1...2 {
            session.processIncoming(tgText(id: 23, chat: "-100\(index)", text: "later"))
            session.processIncoming(tgText(id: 23, chat: "-100\(index)", text: "duplicate"))
            model.account.receiveMAX(["accountRun": max.lastRun!.uuidString, "chat": "-200\(index)",
                                      "id": "reverse", "text": "reverse"])
        }
        if ambiguous {
            if webKitError != nil {
                let persisted = try String(contentsOf: model.account.journal.url, encoding: .utf8)
                XCTAssertTrue(persisted.contains("maxSendFailure.p1.photo.webkitJavaScriptException"))
                XCTAssertTrue(persisted.contains("maxSendFailure.p2.photo.webkitJavaScriptException"))
                XCTAssertFalse(persisted.contains("PRIVATE_"))
                XCTAssertFalse(persisted.contains("private.invalid"))
            }
            try? await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(max.submittedTexts.isEmpty)
            XCTAssertEqual(max.submittedMedia.count, 2, "uncertain media is never retried")
            XCTAssertTrue(model.account.activePairIDs.isEmpty)
            XCTAssertEqual(model.account.deliveryUncertain, [true, true])
            XCTAssertTrue(model.account.routeStatus.allSatisfy { $0.contains("не подтверждена") })
            XCTAssertFalse(model.account.journal.entries.contains {
                $0.event == .routeSend(route: .init(position: 1), direction: .toMAX, result: .success)
            })
            return
        }
        await waitFor { max.submittedTexts.count == 4 }
        XCTAssertEqual(max.submittedTexts.filter { $0.chat == "-2001" }.map(\.text), ["Telegram:\nqueued", "Telegram:\nlater"])
        XCTAssertEqual(max.submittedTexts.filter { $0.chat == "-2002" }.map(\.text), ["Telegram:\nqueued", "Telegram:\nlater"])
        await waitFor { transport.sent.filter { self.tgChatID(in: $0) != nil }.count == 2 }
        for frame in transport.sent.filter({ self.tgChatID(in: $0) != nil }) {
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
            let extra = try XCTUnwrap(request["@extra"] as? String)
            let chat = try XCTUnwrap(tgChatID(in: frame))
            session.processIncoming(#"{"@type":"message","@extra":"\#(extra)","chat_id":"\#(chat)","id":90}"#)
            session.processIncoming(tgText(id: 90, chat: chat, text: "reverse", outgoing: true))
        }
        await waitFor { model.account.sent == [3, 3] }
        session.processIncoming(tgText(id: 100, chat: "-1999", text: "outside"))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(max.submittedTexts.count, 4, "no bridge echo or outside-chat delivery")
        XCTAssertEqual(model.account.activePairIDs.count, 2)
        XCTAssertTrue(model.account.running)
        XCTAssertEqual(model.account.journal.entries.filter {
            $0.event == .routeSend(route: .init(position: 1), direction: .toMAX, result: .failure)
            || $0.event == .routeSend(route: .init(position: 2), direction: .toMAX, result: .failure)
        }.count, 2)
        XCTAssertEqual(max.submittedMedia.count, 2, "rejected media is never retried")
    }

    func testConfirmedTextRejectionAllowsLaterTextInBothPairs() async {
        let (model, max, _, session) = make()
        defer { model.account.shutdown() }
        max.failingChats = ["-2001", "-2002"]
        max.textError = MaxWeb.AccountSendError.rejected
        await authorize(session)
        await pair(model)
        await model.account.start()
        for index in 1...2 {
            session.processIncoming(tgText(id: 21, chat: "-100\(index)", text: "rejected"))
        }
        await waitFor { max.textAttempts == 2 }
        max.failingChats = []
        for index in 1...2 {
            session.processIncoming(tgText(id: 22, chat: "-100\(index)", text: "later"))
            session.processIncoming(tgText(id: 22, chat: "-100\(index)", text: "duplicate"))
        }
        await waitFor { model.account.sent == [1, 1] }
        XCTAssertEqual(max.submittedTexts.map(\.text), ["Telegram:\nlater", "Telegram:\nlater"])
        XCTAssertEqual(max.textAttempts, 4, "no retry of rejected text or duplicate delivery")
        XCTAssertEqual(model.account.activePairIDs.count, 2)
    }

    func testFailureInOnePairDoesNotStopTheOther() async {
        let (model, max, transport, session) = make()
        max.failingChats = ["-2001"]
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }

        session.processIncoming(tgText(id: 11, chat: "-1001", text: "A в MAX"))
        session.processIncoming(tgText(id: 12, chat: "-1002", text: "B в MAX"))
        max.onMessage?(["kind": "message", "accountRun": max.lastRun!.uuidString, "chat": "-2002", "id": "m1", "sender": "Петя", "text": "B в TG"])
        await waitFor { transport.sent.filter { self.tgChatID(in: $0) != nil }.count >= 1 }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(model.account.running)
        XCTAssertEqual(max.submittedTexts.map(\.chat), ["-2002"], "route A MAX send failed, route B still submitted its request")
        XCTAssertTrue(transport.sent.contains { self.tgChatID(in: $0) == "-1002" })
        XCTAssertTrue(model.account.routeStatus[0].contains("ошибка отправки"))
        await model.account.stop()
        model.account.shutdown()
    }

    func testStopGuardsLateTDLibAndMAXCallbacks() async {
        let (model, max, transport, session) = make()
        await authorize(session)
        await pair(model)
        await model.account.start()
        guard model.account.running else { XCTFail(model.account.status); return }
        let stoppedRun = max.lastRun!
        await model.account.stop()

        session.processIncoming(tgText(id: 40, chat: "-1001", text: "после остановки TG"))
        max.onMessage?(["kind": "message", "accountRun": stoppedRun.uuidString, "chat": "-2001", "id": "late", "sender": "Маша", "text": "после остановки MAX"])
        let accepted = await session.sendBridge(chatID: "-1001", text: " late", run: stoppedRun)
        XCTAssertFalse(accepted) // late direct call must be rejected
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(max.submittedTexts.isEmpty)
        XCTAssertFalse(transport.sent.contains { self.tgChatID(in: $0) == "-1001" })
        XCTAssertFalse(transport.sent.contains { ($0 as NSString).contains("после остановки") })
        model.account.shutdown()
    }

    func testBotModeDoesNotInitializeAccountTransport() async {
        let (model, max, transport, _) = make(enabled: false)
        XCTAssertFalse(model.accountEnabled)
        XCTAssertFalse(model.account.libraryLoaded)
        await model.account.start()
        XCTAssertFalse(model.account.canStart)
        XCTAssertTrue(max.configured.isEmpty)
        XCTAssertTrue(transport.sent.isEmpty)
        model.account.shutdown()
    }

}
