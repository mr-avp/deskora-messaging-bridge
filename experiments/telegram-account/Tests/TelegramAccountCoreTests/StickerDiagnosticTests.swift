import XCTest
@testable import TelegramAccountCore

final class StickerDiagnosticTests: XCTestCase {
    final class Transport: TDLibTransport {
        var sent: [[String: Any]] = []
        func send(_ json: String) { sent.append(TDJSON.parse(json)!) }
        func receive(timeout: Double) -> String? { nil }
        func execute(_ json: String) -> String? { nil }
        func close() {}
    }
    func ready(_ c: SessionController) {
        c.processIncoming("{\"@type\":\"updateAuthorizationState\",\"authorization_state\":{\"@type\":\"authorizationStateReady\"}}")
    }
    func testOffByDefaultAndNotReady() {
        let t = Transport()
        let c = SessionController(transport: t, onEvent: {_ in})
        let done = expectation(description: "refused")
        c.readAllowlistedSticker { XCTAssertNil($0); done.fulfill() }
        wait(for: [done], timeout: 1)
        XCTAssertTrue(t.sent.isEmpty)
    }
    func testDisabledReadyCannotIssueRPC() {
        let t = Transport(), done = expectation(description: "refused")
        let c = SessionController(transport: t, onEvent: {_ in})
        c.stickerDiagnosticOnly = true; ready(c); c.stickerDiagnosticOnly = false
        c.readAllowlistedSticker { XCTAssertNil($0); done.fulfill() }
        wait(for: [done], timeout: 1)
        XCTAssertTrue(t.sent.isEmpty)
    }
    func testAllowlistCorrelationSizeAndDownloadBytes() throws {
        for variant in ["wrongSet", "oversized", "unrelated", "valid"] {
            let t = Transport()
            // Use one serial controller with a capture transport.
            let controller = SessionController(transport: t, onEvent: {_ in})
            controller.stickerDiagnosticOnly = true; ready(controller)
            let done = expectation(description: variant)
            controller.readAllowlistedSticker { data in
                if variant == "valid" { XCTAssertEqual(data, Data([0x1a,0x45,0xdf,0xa3,1])) }
                else { XCTAssertNil(data) }
                done.fulfill()
            }
            controller.queue.sync {}
            XCTAssertEqual(t.sent.count, 1)
            XCTAssertEqual(t.sent[0]["@type"] as? String, "searchStickerSet")
            XCTAssertEqual(t.sent[0]["name"] as? String, "tytvsechannel2")
            let extra = t.sent[0]["@extra"] as! String
            var response: [String: Any] = ["@type":"stickerSet", "@extra":extra,
                "name":variant == "wrongSet" ? "OTHER" : "tytvsechannel2",
                "stickers":[["format":["@type":"stickerFormatWebm"], "sticker":["id":7,"size":variant == "oversized" ? 8388609 : 5]]]]
            if variant == "unrelated" {
                response["@extra"] = "OTHER"
                controller.processIncoming(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)!)
                XCTAssertEqual(t.sent.count, 1)
                controller.queue.sync { controller.finishStickerDiagnostic(nil) }
            } else {
                controller.processIncoming(String(data: try JSONSerialization.data(withJSONObject: response), encoding: .utf8)!)
            }
            if variant == "valid" {
                XCTAssertEqual(t.sent.count, 2)
                XCTAssertEqual(t.sent[1]["@type"] as? String, "downloadFile")
                XCTAssertEqual(t.sent[1]["limit"] as? Int, 8388609)
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try Data([0x1a,0x45,0xdf,0xa3,1]).write(to: file)
                defer { try? FileManager.default.removeItem(at: file) }
                let reply: [String:Any] = ["@type":"file","@extra":extra,"id":7,"local":["is_downloading_completed":true,"path":file.path]]
                controller.processIncoming(String(data: try JSONSerialization.data(withJSONObject: reply), encoding: .utf8)!)
            } else { XCTAssertEqual(t.sent.count, 1) }
            wait(for: [done], timeout: 1)
        }
    }
}
