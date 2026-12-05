import XCTest
@testable import MessagingBridge

/// MAX seam for the opt-in two-route experiment. Records which of the two
/// configured IDs was used and can fail a single target to prove isolation.
@MainActor
private final class TwoRouteMax: MaxWeb {
    private(set) var sentTexts: [(chat: String, text: String)] = []
    private(set) var sentMedia: [(chat: String, kind: MaxMediaKind, text: String, fileName: String, mime: String, duration: Int?, data: Data)] = []
    private(set) var configureCalls: [[String]] = []
    private(set) var loadCount = 0
    var pauseEnabling: (() async -> Void)?
    private(set) var relayEnabled = false
    var failingMaxIDs: Set<String> = []
    var failingMediaMaxIDs: Set<String> = []
    enum SendFailure: Error { case rejected }

    override func load() { loadCount += 1 }
    override func configure(chat: String, enabled: Bool) async throws {
        if enabled { await pauseEnabling?() }
        configureCalls.append([chat])
        relayEnabled = enabled
    }
    override func configure(chats: [String], enabled: Bool) async throws {
        if enabled { await pauseEnabling?() }
        configureCalls.append(chats)
        relayEnabled = enabled
    }
    override func send(chat: String, text: String) async throws {
        sentTexts.append((chat, text))
        if failingMaxIDs.contains(chat) { throw SendFailure.rejected }
    }
    override func sendMedia(chat: String, kind: MaxMediaKind, data: Data, text: String, fileName: String, mime: String = "", duration: Int? = nil) async throws {
        if failingMaxIDs.contains(chat) || failingMediaMaxIDs.contains(chat) { throw SendFailure.rejected }
        sentMedia.append((chat, kind, text, fileName, mime, duration, data))
    }
    override func refreshGroups() async throws -> [Group] { [] }
}

/// Bot API transport with one measurement that matters here: how many
/// getUpdates requests are in flight at once. Two pollers would make it 2.
private final class TwoRouteTelegram: URLProtocol {
    private static let lock = NSLock()
    private static var batches: [[[String: Any]]] = []
    private static var offsets: [Int] = []
    private static var methods: [String] = []
    private static var sent: [[String: Any]] = []
    private static var sentMedia: [(method: String, chat: String, body: [String: Any], data: Data)] = []
    private static var getFileIDs: [String] = []
    private static var downloadedPaths: [String] = []
    private static var fileBytesByID: [String: Data] = [:]
    private static var inFlight = 0
    private static var peakInFlight = 0
    private static var failingChats: Set<String> = []
    private static var failingMediaChats: Set<String> = []

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        batches = []; offsets = []; methods = []; sent = []; sentMedia = []
        getFileIDs = []; downloadedPaths = []; fileBytesByID = [:]
        inFlight = 0; peakInFlight = 0; failingChats = []; failingMediaChats = []
    }
    static func queue(_ values: [[[String: Any]]]) {
        lock.lock(); defer { lock.unlock() }
        batches = values
    }
    static func queue(files: [String: Data]) {
        lock.lock(); defer { lock.unlock() }
        for (id, bytes) in files { fileBytesByID[id] = bytes }
    }
    static func failSend(to chats: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        failingChats = chats
    }
    static func failMedia(to chats: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        failingMediaChats = chats
    }
    static func snapshot() -> (offsets: [Int], methods: [String], sent: [[String: Any]],
                               sentMedia: [(method: String, chat: String, body: [String: Any], data: Data)],
                               getFileIDs: [String], downloadedPaths: [String], peakInFlight: Int) {
        lock.lock(); defer { lock.unlock() }
        return (offsets, methods, sent, sentMedia, getFileIDs, downloadedPaths, peakInFlight)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let method = request.url?.lastPathComponent ?? ""
        let bodyData = Self.readBody(self.request)
        let body = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
        var result: Any = [:]
        var delay = 0.0
        var rawDownload: Data? = nil
        Self.lock.lock()
        Self.methods.append(method)
        if method == "getUpdates" {
            Self.offsets.append(body["offset"] as? Int ?? Int.min)
            result = Self.batches.isEmpty ? [] : Self.batches.removeFirst()
            delay = 0.03
            Self.inFlight += 1
            Self.peakInFlight = Swift.max(Self.peakInFlight, Self.inFlight)
        } else if method == "sendMessage" {
            Self.sent.append(body)
            if Self.failingChats.contains(body["chat_id"] as? String ?? "") {
                result = [:]
                delay = -1 // marker: HTTP 500 below
            } else {
                result = ["message_id": 1]
            }
        } else if method == "getFile" {
            let id = body["file_id"] as? String ?? ""
            Self.getFileIDs.append(id)
            result = ["file_path": "download/\(id)"]
        } else if path.hasPrefix("/file/bot") {
            let id = method
            Self.downloadedPaths.append(id)
            rawDownload = Self.fileBytesByID[id] ?? Data()
        } else if ["sendPhoto", "sendVideo", "sendAnimation", "sendDocument"].contains(method) {
            let chat = Self.chatID(in: bodyData, json: body) ?? ""
            if Self.failingMediaChats.contains(chat) {
                result = [:]
                delay = -1
            } else {
                Self.sentMedia.append((method, chat, body, bodyData))
                result = ["message_id": 1]
            }
        }
        Self.lock.unlock()
        let complete = {
            if method == "getUpdates" {
                Self.lock.lock(); Self.inFlight -= 1; Self.lock.unlock()
            }
        }
        let finish = {
            complete()
            if let rawDownload {
                let response = HTTPURLResponse(url: self.request.url!, statusCode: 200,
                                               httpVersion: "HTTP/1.1", headerFields: [:])!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: rawDownload)
                self.client?.urlProtocolDidFinishLoading(self)
                return
            }
            let status = delay < 0 ? 500 : 200
            let json = (try? JSONSerialization.data(withJSONObject: ["ok": status == 200, "result": result])) ?? Data()
            let response = HTTPURLResponse(url: self.request.url!, statusCode: status,
                                           httpVersion: "HTTP/1.1", headerFields: [:])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: json)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: finish)
        } else {
            finish()
        }
    }
    override func stopLoading() {}

    private static func chatID(in body: Data, json: [String: Any]) -> String? {
        if let id = json["chat_id"] as? String { return id }
        guard let text = String(data: body, encoding: .utf8) else { return nil }
        let marker = "name=\"chat_id\"\r\n\r\n"
        guard let start = text.range(of: marker) else { return nil }
        let rest = text[start.upperBound...]
        return rest.split(separator: "\r", maxSplits: 1).first.map(String.init)
    }

    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

@MainActor
final class ExperimentalTwoRoutesTests: XCTestCase {
    private var suites: [String] = []
    private var dirs: [URL] = []

    override func setUp() {
        super.setUp()
        TwoRouteTelegram.reset()
    }

    override func tearDown() {
        TwoRouteTelegram.reset()
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        for dir in dirs { try? FileManager.default.removeItem(at: dir) }
        suites.removeAll(); dirs.removeAll()
        super.tearDown()
    }

    private func makeModel(experimentalEnabled: Bool = true,
                           preset: ((UserDefaults) -> Void)? = nil) -> (Model, TwoRouteMax) {
        let suite = "TwoRoutes." + UUID().uuidString
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        AccountTwoRoutes.setMode(.bot, defaults: defaults)
        preset?(defaults)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TwoRoutes-\(UUID().uuidString)", isDirectory: true)
        dirs.append(dir)
        let max = TwoRouteMax()
        let model = Model(defaults: defaults, eventLog: EventLog(fileURL: dir.appendingPathComponent("events.jsonl")),
                          max: max, experimentalEnabled: experimentalEnabled, accountEnabled: false,
                          accountJournal: AccountTwoRoutesJournal(fileURL: dir.appendingPathComponent("account.jsonl")))
        model.receive(["kind": "ready", "groups": [
            ["id": "-2001", "title": "Тестовая группа"],
            ["id": "-2002", "title": "Тестовая группа2"]
        ]])
        model.maxID = "-2001"
        model.tgGroups = [Group(id: "-101", title: "Тестовая группа"),
                          Group(id: "-102", title: "Тестовая группа2")]
        model.tgID = "-101"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TwoRouteTelegram.self]
        model.telegram = Telegram(token: "1:test", session: URLSession(configuration: config))
        return (model, max)
    }

    private func configurePairs(_ model: Model) {
        model.experimentalMaxIDs = ["-2001", "-2002"]
        model.experimentalTGIDs = ["-101", "-102"]
        model.saveExperimentalPairs()
    }

    private func tgUpdate(id: Int, chat: String, text: String? = nil, media: Any? = nil,
                          bot: Bool = false, date: Int = Int(Date().timeIntervalSince1970) + 100) -> [String: Any] {
        var message: [String: Any] = [
            "message_id": id, "date": date,
            "chat": ["id": NSNumber(value: Int64(chat) ?? -999),
                     "type": "group", "title": chat],
            "from": ["id": 1, "first_name": "Анна", "is_bot": bot]
        ]
        if let text { message["text"] = text }
        if let media { message["photo"] = media }
        return ["update_id": id, "message": message]
    }

    private func tgMediaUpdate(id: Int, chat: String, field: String, value: Any,
                               caption: String? = nil, bot: Bool = false) -> [String: Any] {
        var message: [String: Any] = [
            "message_id": id, "date": Int(Date().timeIntervalSince1970) + 100,
            "chat": ["id": NSNumber(value: Int64(chat) ?? -999), "type": "group", "title": chat],
            "from": ["id": 1, "first_name": "Анна", "is_bot": bot]
        ]
        message[field] = value
        if let caption { message["caption"] = caption }
        return ["update_id": id, "message": message]
    }

    private func maxMediaMessage(chat: String, id: String, sender: String,
                                 media: [[String: Any]], text: String? = nil) -> [String: Any] {
        var data: [String: Any] = ["kind": "message", "chat": chat, "id": id,
                                   "sender": sender, "media": media]
        if let text { data["text"] = text }
        return data
    }

    private func waitFor(_ condition: @escaping @MainActor () -> Bool, timeout: TimeInterval = 5,
                         file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("condition not met within \(timeout)s", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testModeSwitchRetiresExperimentalStartWhileMAXEnableIsInFlight() async throws {
        let (model, max) = makeModel()
        configurePairs(model)
        var pending: CheckedContinuation<Void, Never>?
        max.pauseEnabling = { await withCheckedContinuation { pending = $0 } }
        let start = Task { await model.startExperimental() }
        await waitFor { pending != nil }
        let enable = try XCTUnwrap(pending)

        model.selectMode(.account)
        XCTAssertEqual(model.pendingModeSwitch, .account)
        XCTAssertEqual(model.runtimeMode, .bot)
        model.confirmModeSwitch()
        XCTAssertEqual(model.runtimeMode, .account)
        XCTAssertFalse(model.busy)
        enable.resume()
        await start.value
        XCTAssertFalse(model.experimentalRunning)
        await waitFor { !max.relayEnabled && max.configureCalls.contains([]) }
        XCTAssertEqual(TwoRouteTelegram.snapshot().offsets, [-1], "the retired start cannot create a poller")
        if model.experimentalRunning { await model.stopExperimental() }
    }

    func testModeSwitchRetiresStandardBotStartWhileMAXEnableIsInFlight() async throws {
        let (model, max) = makeModel(experimentalEnabled: false)
        var pending: CheckedContinuation<Void, Never>?
        max.pauseEnabling = { await withCheckedContinuation { pending = $0 } }
        let start = Task { await model.start() }
        await waitFor { pending != nil }
        let enable = try XCTUnwrap(pending)

        model.selectMode(.account)
        XCTAssertEqual(model.pendingModeSwitch, .account)
        XCTAssertEqual(model.runtimeMode, .bot)
        model.confirmModeSwitch()
        XCTAssertEqual(model.runtimeMode, .account)
        model.selectMode(.bot)
        model.receive(["kind": "ready"])
        enable.resume()
        await start.value
        XCTAssertFalse(model.running)
        XCTAssertFalse(model.busy)
        await waitFor { !max.relayEnabled && max.configureCalls.count >= 2 }
        XCTAssertEqual(TwoRouteTelegram.snapshot().offsets, [-1])
        if model.running { model.stopByUser() }
    }

    func testRunningExperimentRequiresModeSwitchConfirmation() async {
        let (model, _) = makeModel()
        configurePairs(model)
        await model.startExperimental()
        XCTAssertTrue(model.experimentalRunning)

        model.selectMode(.account)
        XCTAssertEqual(model.pendingModeSwitch, .account)
        XCTAssertEqual(model.runtimeMode, .bot)
        model.confirmModeSwitch()
        XCTAssertEqual(model.runtimeMode, .account)
        XCTAssertFalse(model.experimentalRunning)
        if model.experimentalRunning { await model.stopExperimental() }
    }

    func testQueuedBotAutostartCannotSurviveRoundTripModeSwitch() async throws {
        let (model, _) = makeModel(experimentalEnabled: false)
        XCTAssertTrue(model.canStart)
        model.setAutoRelay(true)
        model.selectMode(.account)
        model.selectMode(.bot)
        model.receive(["kind": "ready"])
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertFalse(model.running)
        XCTAssertTrue(TwoRouteTelegram.snapshot().offsets.isEmpty)
        model.stopByUser()
    }

    func testBothDirectionsRouteAAndBOutsideChatsIgnoredAndOnePoller() async {
        let (model, max) = makeModel()
        configurePairs(model)
        TwoRouteTelegram.queue([[], [
            tgUpdate(id: 1, chat: "-101", text: "текст в A"),
            tgUpdate(id: 2, chat: "-102", text: "текст в B"),
            tgUpdate(id: 3, chat: "-999", text: "вне пар"),
            tgUpdate(id: 4, chat: "-102", text: "от бота", bot: true)
        ]])
        await model.startExperimental()
        XCTAssertTrue(model.experimentalRunning, model.experimentalStatus)
        model.receive(["kind": "message", "chat": "-2001", "id": "m1", "sender": "Маша", "text": "из A"])
        model.receive(["kind": "message", "chat": "-2002", "id": "m2", "sender": "Петя", "text": "из B"])
        model.receive(["kind": "message", "chat": "-2999", "id": "m3", "sender": "Незнакомец", "text": "вне пар"])

        await waitFor { max.sentTexts.count >= 2 && TwoRouteTelegram.snapshot().sent.count >= 2 }
        XCTAssertEqual(Set(max.sentTexts.map(\.chat)), ["-2001", "-2002"])
        XCTAssertTrue(max.sentTexts.contains { $0.chat == "-2001" && $0.text.contains("текст в A") })
        XCTAssertTrue(max.sentTexts.contains { $0.chat == "-2002" && $0.text.contains("текст в B") })
        let sent = TwoRouteTelegram.snapshot().sent
        XCTAssertEqual(Set(sent.compactMap { $0["chat_id"] as? String }), ["-101", "-102"])
        XCTAssertFalse(max.sentTexts.contains { $0.text.contains("вне пар") })
        XCTAssertFalse(sent.contains { ($0["text"] as? String ?? "").contains("вне пар") })
        XCTAssertFalse(sent.contains { ($0["text"] as? String ?? "").contains("от бота") })
        XCTAssertFalse(max.sentTexts.contains { $0.text.contains("из A") == false && $0.text.contains("вне пар") })
        XCTAssertEqual(TwoRouteTelegram.snapshot().peakInFlight, 1, "there must be exactly one getUpdates poller")
        XCTAssertEqual(max.loadCount, 0, "the experiment must not force MAX navigation")
        XCTAssertEqual(max.configureCalls.last ?? [], ["-2001", "-2002"])
        await model.stopExperimental()
    }

    /// The shared signature setting applies to both experimental routes:
    /// MAX → Telegram captions and Telegram → MAX texts, in every mode.
    func testForwardSignatureAppliesToBothExperimentalRoutes() async {
        for (signature, maxToTG, tgToMax) in
            [(ForwardSignature.none, "из A", "текст в A"),
             (ForwardSignature.authorAndSource, "<b>Маша (MAX)</b>:\nиз A", "Анна (Telegram):\nтекст в A")] {
            let (model, max) = makeModel(preset: {
                $0.set(signature.rawValue, forKey: ForwardSignature.defaultsKey)
            })
            configurePairs(model)
            TwoRouteTelegram.queue([[], [tgUpdate(id: 1, chat: "-101", text: "текст в A")]])
            await model.startExperimental()
            XCTAssertTrue(model.experimentalRunning, model.experimentalStatus)
            model.receive(["kind": "message", "chat": "-2001", "id": "m1", "sender": "Маша", "text": "из A"])

            await waitFor { max.sentTexts.count >= 1 && TwoRouteTelegram.snapshot().sent.count >= 1 }
            XCTAssertEqual(max.sentTexts.first?.text, tgToMax,
                           "\(signature): unexpected Telegram → MAX text")
            XCTAssertEqual(TwoRouteTelegram.snapshot().sent.compactMap { $0["text"] as? String },
                           [maxToTG], "\(signature): unexpected MAX → Telegram text")
            await model.stopExperimental()
            TwoRouteTelegram.reset()
        }
    }

    func testDuplicatesFromBothDirectionsAreIgnored() async {
        let (model, max) = makeModel()
        configurePairs(model)
        // Same update_id twice (offset moves forward) and the same MAX id twice.
        TwoRouteTelegram.queue([
            [tgUpdate(id: 10, chat: "-101", text: "один")],
            [tgUpdate(id: 10, chat: "-101", text: "повтор")],
            []
        ])
        await model.startExperimental()
        model.receive(["kind": "message", "chat": "-2002", "id": "same", "sender": "Маша", "text": "один"])
        model.receive(["kind": "message", "chat": "-2002", "id": "same", "sender": "Маша", "text": "повтор"])
        await waitFor { max.sentTexts.count == 1 && TwoRouteTelegram.snapshot().sent.count == 1 }
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(max.sentTexts.count, 1)
        XCTAssertEqual(TwoRouteTelegram.snapshot().sent.count, 1)
        XCTAssertEqual(model.experimentalSent, [1, 1])
        await model.stopExperimental()
    }

    func testFailureInOneRouteDoesNotStopTheOther() async {
        let (model, max) = makeModel()
        configurePairs(model)
        max.failingMaxIDs = ["-2001"]
        TwoRouteTelegram.failSend(to: ["-102"])
        TwoRouteTelegram.queue([[], [
            tgUpdate(id: 20, chat: "-101", text: "A в MAX"),
            tgUpdate(id: 21, chat: "-102", text: "B в MAX")
        ]])
        await model.startExperimental()
        model.receive(["kind": "message", "chat": "-2001", "id": "m20", "sender": "Маша", "text": "A в TG"])
        model.receive(["kind": "message", "chat": "-2002", "id": "m21", "sender": "Петя", "text": "B в TG"])
        await waitFor { max.sentTexts.count == 2 && TwoRouteTelegram.snapshot().sent.count == 2 }
        try? await Task.sleep(for: .milliseconds(200))

        XCTAssertTrue(model.experimentalRunning, "a single route failure must not stop the experiment")
        XCTAssertTrue(model.experimentalRouteStatus[0].contains("ошибка отправки"))
        XCTAssertTrue(model.experimentalRouteStatus[1].contains("ошибка отправки"))
        // Route B still delivered to MAX even though route A's MAX send failed,
        // and route A still delivered to TG even though route B's TG send failed.
        XCTAssertTrue(max.sentTexts.contains { $0.chat == "-2002" })
        let sent = TwoRouteTelegram.snapshot().sent
        XCTAssertTrue(sent.contains { $0["chat_id"] as? String == "-101" })
        XCTAssertEqual(model.experimentalSent[0], 1)
        XCTAssertEqual(model.experimentalSent[1], 1)
        await model.stopExperimental()
    }

    func testSupportedMediaIsRelayedWithExactCopiesOnBothRoutes() async {
        let (model, max) = makeModel()
        configurePairs(model)
        let bytesA = Data([1, 2, 3, 4])
        let bytesB = Data([9, 8, 7])
        TwoRouteTelegram.queue(files: ["PHOA": bytesA, "PHOB": bytesB])
        TwoRouteTelegram.queue([[], [
            tgMediaUpdate(id: 30, chat: "-101", field: "photo", value: [["file_id": "PHOA"]], caption: "фото A"),
            tgMediaUpdate(id: 31, chat: "-102", field: "photo", value: [["file_id": "PHOB"]], caption: "фото B")
        ]])
        await model.startExperimental()
        model.receive(maxMediaMessage(chat: "-2001", id: "m30", sender: "Маша",
                                      media: [["kind": "photo", "url": "https://example.invalid/a.jpg"]],
                                      text: "из A"))
        model.receive(maxMediaMessage(chat: "-2002", id: "m31", sender: "Петя",
                                      media: [["kind": "photo", "url": "https://example.invalid/b.jpg"]],
                                      text: "из B"))
        await waitFor { max.sentMedia.count >= 2 && TwoRouteTelegram.snapshot().sentMedia.count >= 2 }

        XCTAssertEqual(Set(max.sentMedia.map(\.chat)), ["-2001", "-2002"])
        XCTAssertEqual(max.sentMedia.first(where: { $0.chat == "-2001" })?.data, bytesA)
        XCTAssertEqual(max.sentMedia.first(where: { $0.chat == "-2002" })?.data, bytesB)
        XCTAssertTrue(max.sentMedia.contains { $0.chat == "-2001" && $0.kind == .photo && $0.text.contains("фото A") })
        XCTAssertTrue(max.sentMedia.contains { $0.chat == "-2002" && $0.kind == .photo && $0.text.contains("фото B") })

        let outbound = TwoRouteTelegram.snapshot().sentMedia
        XCTAssertEqual(Set(outbound.map(\.chat)), ["-101", "-102"])
        XCTAssertTrue(outbound.allSatisfy { $0.method == "sendPhoto" })
        XCTAssertTrue(outbound.contains { $0.chat == "-101" && ($0.body["photo"] as? String ?? "").contains("/a.jpg") })
        XCTAssertTrue(outbound.contains { $0.chat == "-102" && ($0.body["photo"] as? String ?? "").contains("/b.jpg") })
        XCTAssertEqual(TwoRouteTelegram.snapshot().getFileIDs.sorted(), ["PHOA", "PHOB"])
        XCTAssertEqual(model.experimentalSent, [2, 2])
        XCTAssertEqual(model.experimentalSkipped, [0, 0], "supported media must not be counted as skipped")
        await model.stopExperimental()
    }

    func testVoiceFileAndVideoNoteUseStableMaxPaths() async {
        let (model, max) = makeModel()
        configurePairs(model)
        let ogg = Data("ogg-bytes".utf8)
        let note = Data("mp4-bytes".utf8)
        TwoRouteTelegram.queue(files: ["VOICE": ogg, "NOTE": note])
        TwoRouteTelegram.queue([[], [
            tgMediaUpdate(id: 40, chat: "-101", field: "voice",
                          value: ["file_id": "VOICE", "duration": 7, "file_size": ogg.count]),
            tgMediaUpdate(id: 41, chat: "-102", field: "video_note",
                          value: ["file_id": "NOTE", "duration": 12, "file_size": note.count])
        ]])
        await model.startExperimental()
        await waitFor { max.sentMedia.count >= 2 }

        let voice = max.sentMedia.first { $0.chat == "-2001" }
        XCTAssertNotNil(voice)
        XCTAssertEqual(voice?.kind, .file)
        XCTAssertEqual(voice?.fileName, "voice.ogg")
        XCTAssertEqual(voice?.mime, "audio/ogg")
        XCTAssertEqual(voice?.data, ogg)
        XCTAssertEqual(voice?.duration, 7)
        let circle = max.sentMedia.first { $0.chat == "-2002" }
        XCTAssertEqual(circle?.kind, .videoNote)
        XCTAssertEqual(circle?.data, note)
        XCTAssertEqual(circle?.duration, 12, "circles keep their sound duration")
        XCTAssertEqual(TwoRouteTelegram.snapshot().getFileIDs.sorted(), ["NOTE", "VOICE"])
        XCTAssertEqual(model.experimentalSent, [1, 1])
        await model.stopExperimental()
    }

    func testMixedCaptionAndMultipleMediaDeliverOnce() async {
        let (model, max) = makeModel()
        configurePairs(model)
        TwoRouteTelegram.queue(files: ["MIX": Data("mix".utf8)])
        TwoRouteTelegram.queue([[], [
            tgMediaUpdate(id: 50, chat: "-101", field: "photo", value: [["file_id": "MIX"]], caption: "одна подпись")
        ]])
        await model.startExperimental()
        model.receive(maxMediaMessage(chat: "-2002", id: "m50", sender: "Маша", media: [
            ["kind": "photo", "url": "https://example.invalid/1.jpg"],
            ["kind": "video", "url": "https://example.invalid/2.mp4"]
        ], text: "два вложения"))
        await waitFor { max.sentMedia.count >= 1 && TwoRouteTelegram.snapshot().sentMedia.count >= 2 }

        XCTAssertEqual(max.sentMedia.count, 1)
        XCTAssertTrue(max.sentMedia[0].text.contains("одна подпись"))
        let outbound = TwoRouteTelegram.snapshot().sentMedia.sorted { $0.chat < $1.chat }
        XCTAssertEqual(outbound.map(\.method), ["sendPhoto", "sendVideo"])
        XCTAssertTrue((outbound[0].body["caption"] as? String ?? "").contains("два вложения"))
        XCTAssertEqual(outbound[1].body["caption"] as? String ?? "", "", "only the first attachment carries the caption")
        XCTAssertEqual(model.experimentalSent, [1, 1])
        await model.stopExperimental()
    }

    func testMediaFailureIsIsolatedPerRouteAndDirection() async {
        let (model, max) = makeModel()
        configurePairs(model)
        max.failingMediaMaxIDs = ["-2001"]
        TwoRouteTelegram.failMedia(to: ["-102"])
        TwoRouteTelegram.failSend(to: ["-102"]) // also fail the URL-text fallback
        TwoRouteTelegram.queue(files: ["FA": Data("a".utf8), "FB": Data("b".utf8)])
        TwoRouteTelegram.queue([[], [
            tgMediaUpdate(id: 60, chat: "-101", field: "photo", value: [["file_id": "FA"]], caption: "A"),
            tgMediaUpdate(id: 61, chat: "-102", field: "photo", value: [["file_id": "FB"]], caption: "B")
        ]])
        await model.startExperimental()
        model.receive(maxMediaMessage(chat: "-2001", id: "m60", sender: "Маша",
                                      media: [["kind": "photo", "url": "https://example.invalid/fa.jpg"]]))
        model.receive(maxMediaMessage(chat: "-2002", id: "m61", sender: "Петя",
                                      media: [["kind": "photo", "url": "https://example.invalid/fb.jpg"]]))
        await waitFor { max.sentMedia.count >= 1 && TwoRouteTelegram.snapshot().sentMedia.count >= 1 }
        try? await Task.sleep(for: .milliseconds(300))

        XCTAssertTrue(model.experimentalRunning, "a single media failure must not stop the experiment")
        XCTAssertEqual(Set(max.sentMedia.map(\.chat)), ["-2002"], "only route A's MAX send failed")
        XCTAssertEqual(Set(TwoRouteTelegram.snapshot().sentMedia.map(\.chat)), ["-101"], "only route B's Telegram send failed")
        XCTAssertTrue(model.experimentalRouteStatus[0].contains("ошибка отправки"))
        XCTAssertTrue(model.experimentalRouteStatus[1].contains("ошибка отправки"))
        XCTAssertEqual(model.experimentalSent, [1, 1], "the healthy direction of each route still succeeds")
        await model.stopExperimental()
    }

    func testOutsidePairMediaIsIgnoredAndLaterMessageStillFlows() async {
        let (model, max) = makeModel()
        configurePairs(model)
        TwoRouteTelegram.queue(files: ["OK": Data("ok".utf8)])
        TwoRouteTelegram.queue([[], [
            tgMediaUpdate(id: 70, chat: "-999", field: "photo", value: [["file_id": "OUT"]]),
            tgMediaUpdate(id: 71, chat: "-101", field: "photo", value: [["file_id": "OK"]], caption: "в паре")
        ]])
        await model.startExperimental()
        model.receive(maxMediaMessage(chat: "-2999", id: "out", sender: "Незнакомец",
                                      media: [["kind": "photo", "url": "https://example.invalid/out.jpg"]]))
        await waitFor { max.sentMedia.count >= 1 }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(max.sentMedia.contains { $0.text.contains("OUT") })
        XCTAssertFalse(TwoRouteTelegram.snapshot().sentMedia.contains { $0.chat == "-102" })
        XCTAssertFalse(TwoRouteTelegram.snapshot().getFileIDs.contains("OUT"))
        XCTAssertEqual(model.experimentalSent, [1, 0])
        await model.stopExperimental()
    }

    func testOversizedAttachmentIsSkippedWithStatusWithoutFalseSuccess() async {
        let (model, max) = makeModel()
        configurePairs(model)
        TwoRouteTelegram.queue([[], [
            tgMediaUpdate(id: 80, chat: "-101", field: "photo",
                          value: [["file_id": "BIG", "file_size": TelegramLimits.botDownloadBytes + 1]])
        ]])
        await model.startExperimental()
        model.receive(maxMediaMessage(chat: "-2002", id: "m80", sender: "Маша",
                                      media: [["kind": "photo", "url": "https://example.invalid/ok.jpg"]]))
        await waitFor { model.experimentalSkipped[0] == 1 && TwoRouteTelegram.snapshot().sentMedia.count >= 1 }
        try? await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(model.experimentalSkipped, [1, 0])
        XCTAssertTrue(model.experimentalRouteStatus[0].contains("20 МБ"))
        XCTAssertFalse(TwoRouteTelegram.snapshot().getFileIDs.contains("BIG"), "oversized file must not be downloaded")
        XCTAssertTrue(max.sentMedia.isEmpty)
        XCTAssertEqual(model.experimentalSent, [0, 1], "a skipped attachment is never a success")
        XCTAssertTrue(model.experimentalRunning)

        TwoRouteTelegram.queue([[tgUpdate(id: 81, chat: "-101", text: "после медиа")]])
        await waitFor { max.sentTexts.count >= 1 }
        XCTAssertTrue(model.experimentalRunning)
        await model.stopExperimental()
    }

    func testFlagOffKeepsOrdinaryRouteAndNeverStartsOrRecovers() async {
        let (model, max) = makeModel(experimentalEnabled: false)
        XCTAssertFalse(ExperimentalTwoRoutes.isRequested(arguments: ["MessagingBridge"]))
        XCTAssertTrue(ExperimentalTwoRoutes.isRequested(arguments: ["MessagingBridge", ExperimentalTwoRoutes.flag]))
        XCTAssertFalse(model.experimentalEnabled)
        XCTAssertFalse(model.experimentalCanStart)
        XCTAssertTrue(model.canStart)
        TwoRouteTelegram.queue([[], []])
        model.applyStartupSettings()
        model.receive(["kind": "ready"])
        model.handleWake()
        model.scheduleRecovery()
        await Task.yield()
        XCTAssertFalse(model.running)
        await model.start()
        XCTAssertTrue(model.running)
        XCTAssertEqual(max.configureCalls.last ?? [], ["-2001"])
        XCTAssertTrue(max.configureCalls.last?.count == 1, "ordinary route uses single-chat configure")
        model.stopByUser()
    }

    func testExperimentDoesNotMutateOrdinaryRouteSettingsOrAutoStart() async {
        let legacy = try? JSONEncoder().encode([BridgeConnection(
            maxID: "OLD-MAX", tgID: "OLD-TG", title: "старая", maxTitle: "M", tgTitle: "T"
        )])
        let (model, _) = makeModel(preset: { defaults in
            defaults.set(legacy, forKey: "messaging-bridge.connections")
            defaults.set(true, forKey: "messaging-bridge.auto-relay")
            defaults.set(true, forKey: "messaging-bridge.auto-recover")
        })
        XCTAssertEqual(model.connections.map(\.maxID), ["OLD-MAX"])
        configurePairs(model)
        let defaults = UserDefaults(suiteName: suites.last!)!
        let saved = defaults.data(forKey: "messaging-bridge.connections").flatMap {
            try? JSONDecoder().decode([BridgeConnection].self, from: $0)
        }
        XCTAssertEqual(saved?.map(\.maxID), ["OLD-MAX"], "ordinary saved route must stay intact")
        XCTAssertTrue(defaults.bool(forKey: "messaging-bridge.auto-relay"))
        XCTAssertTrue(defaults.bool(forKey: "messaging-bridge.auto-recover"))
        XCTAssertFalse(model.running)
        model.applyStartupSettings()
        model.handleWake()
        model.scheduleRecovery()
        await Task.yield()
        XCTAssertFalse(model.running)
        XCTAssertFalse(model.recovering)
        XCTAssertEqual(TwoRouteTelegram.snapshot().offsets.count, 0, "no auto start means no getUpdates")
        guard let pairsData = defaults.data(forKey: ExperimentalTwoRoutes.pairsKey),
              let json = String(data: pairsData, encoding: .utf8) else {
            XCTFail("experimental pairs were not saved in their dedicated key")
            return
        }
        XCTAssertFalse(json.contains("1:test"), "no credentials in experimental storage")
    }

    func testDisjointSelectionIsRequired() {
        let (model, _) = makeModel()
        model.experimentalMaxIDs = ["-2001", "-2001"]
        model.experimentalTGIDs = ["-101", "-102"]
        XCTAssertFalse(model.experimentalCanSave)
        model.experimentalMaxIDs = ["-2001", "-2002"]
        model.experimentalTGIDs = ["-102", "-102"]
        XCTAssertFalse(model.experimentalCanSave)
        model.experimentalTGIDs = ["-101", "-102"]
        XCTAssertTrue(model.experimentalCanSave)
        XCTAssertFalse(ExperimentalPair.validate([ExperimentalPair(maxID: "bad id", tgID: "-101"),
                                                  ExperimentalPair(maxID: "-2002", tgID: "-102")]))
    }
}
