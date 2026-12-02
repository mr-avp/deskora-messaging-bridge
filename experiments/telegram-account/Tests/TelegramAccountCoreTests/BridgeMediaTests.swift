import Foundation
import XCTest
@testable import TelegramAccountCore

final class BridgeMediaTests: XCTestCase {
    func testTDLibPhotoSelectionAndVoiceFileMetadata() throws {
        let photo = try XCTUnwrap(TDJSON.parse(#"{"@type":"messagePhoto","photo":{"sizes":[{"photo":{"id":8,"size":1200}},{"photo":{"id":9,"size":400}}]},"caption":{"text":"📷"}}"#))
        XCTAssertEqual(BridgeMedia.parse(photo)?.fileID, 8)
        let voice = try XCTUnwrap(TDJSON.parse(#"{"@type":"messageVoiceNote","voice_note":{"duration":4,"mime_type":"audio/ogg","voice":{"id":12,"size":0,"expected_size":100}}}"#))
        XCTAssertEqual(BridgeMedia.parse(voice)?.kind, .voice)
        XCTAssertEqual(BridgeMedia.parse(voice)?.fileName, "voice.ogg")
        XCTAssertEqual(BridgeMedia.parse(voice)?.byteCount, 100)
    }

    func testStickerFormatsUsePinnedTDLibTagsAndFixedMetadata() throws {
        for (type, name, mime) in [
            ("stickerFormatWebp", "sticker.webp", "image/webp"),
            ("stickerFormatWebm", "sticker.webm", "video/webm"),
            ("stickerFormatTgs", "sticker.tgs", "application/x-tgsticker")
        ] {
            let input = try XCTUnwrap(TDJSON.parse(#"{"@type":"messageSticker","sticker":{"format":{"@type":"\#(type)"},"sticker":{"id":12,"size":100},"mime_type":"image/gif","file_name":"private.gif"}}"#))
            let sticker = try XCTUnwrap(BridgeMedia.parse(input))
            XCTAssertEqual(sticker.kind, .sticker)
            XCTAssertEqual(sticker.fileName, name)
            XCTAssertEqual(sticker.mime, mime)
        }
        let unknown = try XCTUnwrap(TDJSON.parse(#"{"@type":"messageSticker","sticker":{"format":{"@type":"unknown"},"sticker":{"id":12}}}"#))
        XCTAssertNil(BridgeMedia.parse(unknown))
    }

    func testSendContentUsesPinnedNestedTypesAndPreservesCaption() throws {
        let request = TDLibRequests.sendMedia(chatID: -1001, kind: .document, path: "/synthetic/report.pdf",
                                              caption: "📄", extra: "synthetic")
        let json = try XCTUnwrap(TDJSON.parse(request))
        let content = try XCTUnwrap(TDJSON.child(json, "input_message_content"))
        let document = try XCTUnwrap(TDJSON.child(content, "document"))
        XCTAssertEqual(TDJSON.string(content, "@type"), "inputMessageDocument")
        XCTAssertEqual(TDJSON.string(document, "@type"), "inputDocument")
        XCTAssertEqual(TDJSON.string(TDJSON.child(document, "document")!, "path"), "/synthetic/report.pdf")
        XCTAssertEqual(TDJSON.string(TDJSON.child(content, "caption")!, "text"), "📄")
    }
}

private final class MediaTransport: TDLibTransport {
    var requests: [[String: Any]] = []
    func send(_ json: String) { if let request = TDJSON.parse(json) { requests.append(request) } }
    func receive(timeout: Double) -> String? { nil }
    func execute(_ json: String) -> String? { nil }
    func close() {}

    func extra(for type: String) throws -> String {
        try XCTUnwrap(requests.last { TDJSON.string($0, "@type") == type }.flatMap { TDJSON.string($0, "@extra") })
    }
}

extension BridgeMediaTests {
    private func ready(_ controller: SessionController, run: UUID) {
        controller.processIncoming(#"{"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateReady"}}"#)
        controller.processIncoming(#"{"@type":"ok","@extra":"bridge-media-storage-option"}"#)
        controller.processIncoming(#"{"@type":"ok","@extra":"bridge-media-disable-optimizer"}"#)
        for id in [-1001, -1002] {
            controller.processIncoming(#"{"@type":"updateNewChat","chat":{"id":\#(id),"title":"Group","type":{"@type":"chatTypeSupergroup"}}}"#)
        }
        controller.processIncoming(#"{"@type":"chats","chat_ids":[-1001,-1002]}"#)
        controller.selectBridgeRoutes(["-1001", "-1002"], run: run) { XCTAssertTrue($0) }
        controller.queue.sync {}
    }

    private func photo(id: Int, chat: Int, outgoing: Bool) -> String {
        #"{"@type":"updateNewMessage","message":{"id":\#(id),"chat_id":\#(chat),"is_outgoing":\#(outgoing),"content":{"@type":"messagePhoto","photo":{"sizes":[{"photo":{"id":11,"size":4}}]},"caption":{"text":"📷"}}}}"#
    }

    private func terminal(chat: Int, temporary: Int, final: Int, success: Bool) -> String {
        #"{"@type":"\#(success ? "updateMessageSendSucceeded" : "updateMessageSendFailed")","old_message_id":\#(temporary),"message":{"id":\#(final),"chat_id":\#(chat)}}"#
    }

    func testMediaReceiptsDedupeAndRecoveryAreChatScoped() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = try ManagedMediaCache(root: root, freeSpace: { 2_000_000_000 })
        let transport = MediaTransport()
        let run = UUID()
        var received: [String] = []
        let controller = SessionController(transport: transport, onEvent: {
            if case .bridgeMessage(let event) = $0 { received.append(event.chatID) }
        }, mediaCache: cache)
        ready(controller, run: run)

        func send(chat: String, completion: @escaping (Bool) -> Void) throws -> (URL, String) {
            let lease = try cache.acquire(bytes: 10, filename: "image.jpg")
            let path = try XCTUnwrap(lease.url)
            try Data([1]).write(to: path)
            controller.sendBridge(chatID: chat, text: "📷", run: run, media: .photo, lease: lease, completion: completion)
            controller.queue.sync {}
            return (path, try transport.extra(for: "sendMessage"))
        }
        var a: [Bool] = []
        var b: [Bool] = []
        let (aPath, aExtra) = try send(chat: "-1001") { a.append($0) }
        let (bPath, bExtra) = try send(chat: "-1002") { b.append($0) }

        controller.processIncoming(terminal(chat: -1001, temporary: 12, final: 22, success: true))
        controller.processIncoming(photo(id: 22, chat: -1001, outgoing: true))
        controller.processIncoming(photo(id: 22, chat: -1002, outgoing: false))
        XCTAssertEqual(received, ["-1002"])
        XCTAssertTrue(a.isEmpty)
        controller.processIncoming(#"{"@type":"message","@extra":"\#(aExtra)","id":12,"chat_id":-1001,"sending_state":{"@type":"messageSendingStatePending"}}"#)
        XCTAssertEqual(a, [true])
        XCTAssertFalse(FileManager.default.fileExists(atPath: aPath.path))
        XCTAssertEqual(received, ["-1002"])

        controller.processIncoming(#"{"@type":"message","@extra":"\#(bExtra)","id":12,"chat_id":-1002,"sending_state":{"@type":"messageSendingStatePending"}}"#)
        XCTAssertTrue(b.isEmpty)
        controller.stopBridge(run: run, preserveDedupe: true)
        controller.queue.sync {}
        XCTAssertEqual(b, [false])
        try cache.clearLocal()
        XCTAssertTrue(FileManager.default.fileExists(atPath: bPath.path))
        controller.selectBridgeRoutes(["-1001", "-1002"], run: UUID(), preserveDedupe: true) { XCTAssertTrue($0) }
        controller.queue.sync {}
        controller.processIncoming(terminal(chat: -1002, temporary: 12, final: 23, success: false))
        controller.processIncoming(photo(id: 22, chat: -1002, outgoing: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bPath.path))
        XCTAssertEqual(b, [false])
        XCTAssertEqual(received, ["-1002"])
        XCTAssertEqual(transport.requests.filter { TDJSON.string($0, "@type") == "sendMessage" }.count, 2)
    }

    func testCancelledDownloadRetainsLeaseUntilNativeCleanup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let limit = ManagedMediaCache.transferLimit
        let cache = try ManagedMediaCache(root: root, quota: limit + 1, freeSpace: { 2_000_000_000 })
        let transport = MediaTransport()
        let run = UUID()
        let controller = SessionController(transport: transport, onEvent: { _ in }, mediaCache: cache)
        ready(controller, run: run)
        let dir = cache.tdlibURL.appendingPathComponent("temp")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let temporary = dir.appendingPathComponent("synthetic")
        let media = BridgeMedia(kind: .document, fileID: 44, byteCount: 6, fileName: "report", mime: "", duration: 0)
        var cancelled = 0
        controller.downloadBridge(media, chatID: "-1001", run: run) {
            if case .failure = $0 { cancelled += 1 }
        }
        controller.queue.sync {}
        let extra = try transport.extra(for: "downloadFile")
        try Data([1]).write(to: temporary)
        controller.processIncoming(#"{"@type":"updateFile","file":{"id":44,"local":{"path":"\#(temporary.path)","is_downloading_completed":false}}}"#)
        controller.stopBridge(run: run)
        controller.queue.sync {}
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(try transport.extra(for: "cancelDownloadFile"), extra + "-cancel")
        XCTAssertThrowsError(try cache.acquire(bytes: 2))
        controller.processIncoming(#"{"@type":"error","@extra":"\#(extra)"}"#)
        XCTAssertEqual(try transport.extra(for: "deleteFile"), extra + "-delete")
        try FileManager.default.removeItem(at: temporary)
        controller.processIncoming(#"{"@type":"ok","@extra":"\#(extra)-delete"}"#)
        XCTAssertEqual(cancelled, 1)
        XCTAssertNoThrow(try cache.acquire(bytes: 2))
    }
}
