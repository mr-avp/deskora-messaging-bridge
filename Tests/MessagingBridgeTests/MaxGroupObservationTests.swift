import XCTest
@testable import MessagingBridge

@MainActor
private final class GroupObservationWeb: MaxWeb {
    var loads = 0
    var armCalls = 0
    var configured: [String] = []
    var sent: [String] = []
    var mediaSends = 0
    var refreshes = 0
    override func load() { loads += 1 }
    override func armGroupObservation() async throws { armCalls += 1 }
    override func configure(chat: String, enabled: Bool) async throws { configured.append(chat) }
    override func send(chat: String, text: String) async throws { sent.append(text) }
    override func sendMedia(chat: String, kind: MaxMediaKind, data: Data, text: String, fileName: String, mime: String, duration: Int?) async throws { mediaSends += 1 }
    override func refreshGroups() async throws -> [Group] { refreshes += 1; return [] }
}

@MainActor
final class MaxGroupObservationTests: XCTestCase {
    private func withFixture(
        duration: Duration = .seconds(120),
        pollInterval: Duration = .milliseconds(5),
        _ test: (UserDefaults, URL, GroupObservationWeb) async throws -> Void
    ) async throws {
        let suite = "group-observation-tests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let web = GroupObservationWeb()
        let observation = MaxGroupObservation.launch(
            arguments: ["MessagingBridge", "--observe-max-groups", dir.appendingPathComponent("report.jsonl").path],
            duration: duration, pollInterval: pollInterval, presentPanel: false, web: web
        )
        let unwrapped = try XCTUnwrap(observation)
        defer { unwrapped.cancel() }
        try await test(defaults, dir.appendingPathComponent("report.jsonl"), web)
    }

    private func deliver(_ event: String, details: [String: Any] = [:]) {
        MaxGroupObservation.active?.receive(details.merging(["kind": "group-observation", "event": event]) { _, fixed in fixed })
    }

    private func lines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("condition not met")
    }

    func testReportIsPrivateAndRedactsEverySourceField() async throws {
        try await withFixture { _, report, web in
            XCTAssertEqual(web.loads, 1)
            XCTAssertNil(web.desiredChatID)
            let attributes = try FileManager.default.attributesOfItem(atPath: report.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
            XCTAssertEqual(try lines(report), ["{\"event\":\"WAITING\"}"])

            deliver("SOCKET_READY", details: ["PRIVATE_CHAT": "-111"])
            deliver("READY", details: ["PRIVATE_CHAT": "-111"])
            let privateFields: [String: Any] = [
                "alias": "A", "a": 1, "b": 0, "index": 1,
                "chatId": "-765432101234567", "id": 123456987, "text": "PRIVATE_TEXT",
                "token": "PRIVATE_TOKEN", "url": "https://PRIVATE_URL", "name": "PRIVATE_NAME",
                "sender": "PRIVATE_SENDER", "bytes": [231, 232, 233], "hash": "PRIVATE_HASH",
                "PRIVATE_KEY": "PRIVATE_VALUE"
            ]
            deliver("NEW", details: privateFields)
            deliver("NEW", details: privateFields.merging(["alias": "B", "a": 1, "b": 1, "index": 2]) { _, fixed in fixed })
            deliver("EXPIRED", details: privateFields)

            let output = try String(contentsOf: report, encoding: .utf8)
            XCTAssertEqual(try lines(report), [
                "{\"event\":\"WAITING\"}",
                "{\"event\":\"SOCKET_READY\"}",
                "{\"event\":\"READY\"}",
                #"{"a":1,"alias":"A","b":0,"event":"NEW","index":1}"#,
                #"{"a":1,"alias":"B","b":1,"event":"NEW","index":2}"#,
                #"{"counts":{"A":1,"B":1},"event":"EXPIRED","extraGroups":false,"order":["A","B"],"selfEchoSkipped":0,"sufficient":false}"#
            ])
            for secret in ["PRIVATE", "-765432101234567", "123456987", "231", "232", "233",
                           "https://", "PRIVATE_KEY", "PRIVATE_HASH"] {
                XCTAssertFalse(output.contains(secret), "report leaked \(secret)")
            }
        }
    }

    func testDistinctAliasesCountAndOrderAreBounded() async throws {
        try await withFixture { _, report, _ in
            deliver("READY")
            for alias in ["A", "A", "B", "A", "B", "B"] {
                deliver("NEW", details: ["alias": alias, "a": 0, "b": 0, "index": 0])
            }
            deliver("EXPIRED")
            let last = try XCTUnwrap(try lines(report).last)
            XCTAssertTrue(last.contains(#""counts":{"A":3,"B":3}"#))
            XCTAssertTrue(last.contains(#""order":["A","A","B","A","B","B"]"#))
            XCTAssertTrue(last.contains(#""sufficient":true"#))
            deliver("NEW", details: ["alias": "A"])
            XCTAssertEqual(try lines(report).count, 9, "terminal phase is closed")
        }
    }

    func testTimerExpiryKeepsReportOpenForRearm() async throws {
        try await withFixture(duration: .milliseconds(30)) { _, report, web in
            deliver("SOCKET_READY")
            deliver("READY")
            try await waitFor { (try? lines(report).contains { $0.contains("\"EXPIRED\"") }) == true }
            XCTAssertEqual(web.armCalls, 0)

            let sentinel = URL(fileURLWithPath: report.path + ".arm")
            try Data().write(to: sentinel)
            try await waitFor { web.armCalls == 1 }
            XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path), "sentinel consumed")
            deliver("READY")
            deliver("NEW", details: ["alias": "B", "a": 0, "b": 1, "index": 1])
            deliver("EXPIRED")
            let output = try lines(report)
            XCTAssertEqual(output.filter { $0.contains("\"READY\"") }.count, 2)
            let last = try XCTUnwrap(output.last)
            XCTAssertTrue(last.contains(#""counts":{"A":0,"B":1}"#), "phase two resets counters")
        }
    }

    func testNoFlagNeverLoadsMAXOrCreatesReport() async throws {
        let suite = "group-observation-none.\(UUID())"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = dir.appendingPathComponent("should-not-exist.jsonl")
        let web = GroupObservationWeb()
        XCTAssertFalse(MaxGroupObservation.isRequested(arguments: ["MessagingBridge", report.path]))
        XCTAssertNil(MaxGroupObservation.launch(arguments: ["MessagingBridge", report.path], web: web))
        XCTAssertFalse(FileManager.default.fileExists(atPath: report.path))
        XCTAssertEqual(web.loads, 0)
        XCTAssertEqual(web.armCalls, 0)
    }

    func testProbeNeverSendsForwardsOrRefreshes() async throws {
        try await withFixture { _, _, web in
            deliver("SOCKET_READY")
            deliver("READY")
            for alias in ["A", "B", "A"] { deliver("NEW", details: ["alias": alias]) }
            deliver("EXPIRED")
            XCTAssertEqual(web.sent, [])
            XCTAssertEqual(web.mediaSends, 0)
            XCTAssertEqual(web.configured, [])
            XCTAssertEqual(web.refreshes, 0)
            XCTAssertEqual(web.desiredChatID, nil)
        }
    }
}
