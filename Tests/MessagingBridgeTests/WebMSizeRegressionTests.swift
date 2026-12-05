import Foundation
import ImageIO
import XCTest
@testable import MessagingBridge
@testable import TelegramAccountCore

final class WebMSizeRegressionTests: XCTestCase {
    func testHighDetailVP9FitsGIFBudget() async throws {
        guard let app = ProcessInfo.processInfo.environment["BRIDGE_STICKER_TEST_APP"] else {
            throw XCTSkip("Set BRIDGE_STICKER_TEST_APP to the signed candidate")
        }
        var inputs = [URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/high-detail-vp9.webm")]
        // Explicit local opt-in only; private samples never enter test fixtures.
        if let sample = ProcessInfo.processInfo.environment["BRIDGE_WEBM_PRIVATE_SAMPLE"] {
            inputs.append(URL(fileURLWithPath: sample))
        }
        for input in inputs {
            XCTAssertLessThanOrEqual(try Data(contentsOf: input).count, BridgeMedia.stickerByteLimit)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let cache = try ManagedMediaCache(root: root, freeSpace: { 2_000_000_000 })
            let file = BridgeDownloadedFile(url: input, cache: cache, finish: {})
            let result = try await AccountSticker.convert(file, mime: "video/webm",
                                                         bundle: XCTUnwrap(Bundle(path: app)))
            XCTAssertEqual(result.kind, .photo)
            XCTAssertEqual(result.mime, "image/gif")
            XCTAssertLessThanOrEqual(result.bytes.count, AccountSticker.outputLimit)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(result.bytes as CFData, nil))
            XCTAssertEqual(CGImageSourceGetStatus(source), .statusComplete)
            let count = CGImageSourceGetCount(source)
            XCTAssertTrue((88...90).contains(count))
            var duration = 0.0
            for frame in 0..<count {
                let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, frame, nil))
                XCTAssertEqual(image.width, 128)
                XCTAssertEqual(image.height, 128)
                let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, frame, nil) as? [CFString: Any])
                let gif = try XCTUnwrap(props[kCGImagePropertyGIFDictionary] as? [CFString: Any])
                duration += try XCTUnwrap(gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
            }
            XCTAssertEqual(duration, 2.96, accuracy: 0.05)
            XCTAssertEqual(try cache.usage(), 0)
        }
    }
}
