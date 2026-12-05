import XCTest
@testable import MessagingBridge

@MainActor final class StickerSessionDiagnosticTests: XCTestCase {
    func testFlagIsOptIn() {
        XCTAssertFalse(StickerSessionDiagnostic.isRequested(arguments: ["app"]))
        XCTAssertFalse(StickerSessionDiagnostic.isRequested(arguments: ["app", "--diagnose-allowlisted-stickers-other"]))
        XCTAssertTrue(StickerSessionDiagnostic.isRequested(arguments: ["app", StickerSessionDiagnostic.flag]))
    }
    func testPrivateOutputRefusesOverwriteAndSymlink() throws {
        let diagnostic = try StickerSessionDiagnostic()
        defer { try? FileManager.default.removeItem(at: diagnostic.output) }
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: diagnostic.output.path)[.posixPermissions] as? Int, 0o700)
        try diagnostic.write(Data([1,2]), name: "test.sample")
        let output = diagnostic.output.appendingPathComponent("test.sample")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertThrowsError(try diagnostic.write(Data([3]), name: "test.sample"))
        let link = diagnostic.output.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: output)
        XCTAssertThrowsError(try diagnostic.write(Data([4]), name: "link"))
        XCTAssertEqual(try Data(contentsOf: output), Data([1,2]))
    }
    func testShapeExportsOnlyTypesAndKnownEnum() throws {
        let diagnostic = try StickerSessionDiagnostic()
        defer { try? FileManager.default.removeItem(at: diagnostic.output) }
        diagnostic.receive(["kind": "sticker-diagnostic-shape", "fields": ["url": ["type": "string", "value": "SECRET"]]])
        XCTAssertFalse(diagnostic.capturedShape)
        diagnostic.receive(["kind": "sticker-diagnostic-shape", "fields": ["unknown": ["type": "string"]]])
        XCTAssertFalse(diagnostic.capturedShape)
        diagnostic.receive(["kind": "sticker-diagnostic-shape", "fields": ["stickerType": ["type": "string", "enum": "SECRET"]]])
        XCTAssertFalse(diagnostic.capturedShape)
        diagnostic.receive(["kind": "sticker-diagnostic-shape", "fields": ["url": ["type": "string"], "stickerType": ["type": "string", "enum": "LIVE"]]])
        XCTAssertTrue(diagnostic.capturedShape)
        let path = diagnostic.output.appendingPathComponent("max-shape.json")
        XCTAssertFalse(try String(contentsOf: path).contains("SECRET"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int, 0o600)
    }

}
