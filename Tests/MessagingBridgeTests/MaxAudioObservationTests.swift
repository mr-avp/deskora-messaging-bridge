import XCTest
@testable import MessagingBridge

@MainActor
private final class ObservationWeb: MaxWeb {
    var loads = 0
    var armedChats: [String] = []
    override func load() { loads += 1 }
    override func armAudioObservation(chat: String) async throws { armedChats.append(chat) }
}

@MainActor
final class MaxAudioObservationTests: XCTestCase {
    private func withFixture(
        _ test: (UserDefaults, URL, ObservationWeb) async throws -> Void
    ) async throws {
        let suite = "audio-observation-tests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        try await test(defaults, dir.appendingPathComponent("capture.jsonl"), ObservationWeb())
    }

    private func launch(defaults: UserDefaults, report: URL, web: ObservationWeb, saved: Bool = true) throws -> MaxAudioObservation {
        if saved {
            let routes = [
                BridgeConnection(maxID: "-7890123456", tgID: "-1133557799", title: "PRIVATE_TITLE"),
                BridgeConnection(maxID: "-123", tgID: "-456", title: "OTHER_TITLE")
            ]
            defaults.set(try JSONEncoder().encode(routes), forKey: "messaging-bridge.connections")
        }
        return try XCTUnwrap(MaxAudioObservation.launch(
            arguments: ["MessagingBridge", "--observe-max-audio", report.path], defaults: defaults, web: web
        ))
    }

    private func deliver(_ event: String, to observation: MaxAudioObservation, details: [String: Any] = [:]) {
        observation.receive(details.merging(["kind": "audio-observation", "event": event]) { _, fixed in fixed })
    }

    func testReportIsPrivateAndRevalidatesCaptures() async throws {
        try await withFixture { defaults, report, web in
            let observation = try launch(defaults: defaults, report: report, web: web)
            XCTAssertEqual(web.loads, 1)
            XCTAssertNil(web.desiredChatID)
            let attributes = try FileManager.default.attributesOfItem(atPath: report.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
            deliver("READY", to: observation)
            XCTAssertEqual(try String(contentsOf: report, encoding: .utf8), "{\"event\":\"WAITING\"}\n")
            deliver("SOCKET_READY", to: observation)
            deliver("SOCKET_READY", to: observation)
            for _ in 0..<100 {
                if !web.armedChats.isEmpty { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertEqual(web.armedChats, ["-7890123456"])
            deliver("READY", to: observation)
            let details: [String: Any] = [
                "attachmentField": "attachments",
                "fields": [
                    "_type": ["type": "string", "value": "AUDIO"],
                    "audioId": ["type": "number", "value": 5_887_700_112],
                    "duration": ["type": "number", "duration": 1250, "value": "PRIVATE_DURATION"],
                    "wave": ["type": "bin", "length": 3, "bytes": [231, 232, 233]],
                    "token": ["type": "string", "value": "PRIVATE_TOKEN"],
                    "url": ["type": "https://PRIVATE_URL"],
                    "PRIVATE_KEY": ["type": "string"]
                ],
                "chatId": "-7890123456", "error": "PRIVATE_ERROR", "sender": "PRIVATE_NAME"
            ]
            deliver("CAPTURED", to: observation, details: details)
            deliver("CAPTURED", to: observation, details: details)
            observation.cancel()
            let lines = try String(contentsOf: report, encoding: .utf8).split(separator: "\n").map(String.init)
            XCTAssertEqual(lines, [
                "{\"event\":\"WAITING\"}",
                "{\"event\":\"READY\"}",
                #"{"attachmentField":"attachments","event":"CAPTURED","fields":{"_type":{"type":"string"},"audioId":{"type":"number"},"duration":{"duration":1250,"type":"number"},"token":{"type":"string"},"wave":{"length":3,"type":"bin"}}}"#
            ])
        }
    }

    func testExpiryAndNavigationAreTerminal() async throws {
        for terminal in ["EXPIRED", "DISCONNECTED"] {
            try await withFixture { defaults, report, web in
                let observation = try launch(defaults: defaults, report: report, web: web)
                deliver("SOCKET_READY", to: observation)
                deliver("READY", to: observation)
                if terminal == "DISCONNECTED" { observation.navigationStarted() }
                else { deliver(terminal, to: observation) }
                deliver("CAPTURED", to: observation, details: [
                    "attachmentField": "attaches", "fields": ["_type": ["type": "string"]]
                ])
                XCTAssertEqual(try String(contentsOf: report, encoding: .utf8),
                               "{\"event\":\"WAITING\"}\n{\"event\":\"READY\"}\n{\"event\":\"\(terminal)\"}\n")
            }
        }
    }

    func testNoFlagOrSavedRouteCannotLoadMAX() async throws {
        try await withFixture { defaults, report, web in
            XCTAssertNil(MaxAudioObservation.launch(arguments: ["MessagingBridge", report.path], defaults: defaults, web: web))
            XCTAssertFalse(FileManager.default.fileExists(atPath: report.path))
            let observation = try launch(defaults: defaults, report: report, web: web, saved: false)
            observation.cancel()
            XCTAssertEqual(web.loads, 0)
            XCTAssertEqual(try String(contentsOf: report, encoding: .utf8), "{\"event\":\"NO_CONFIGURED_CHAT\"}\n")
        }
    }
}
