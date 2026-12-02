import Foundation

public struct BridgeMedia: Equatable {
    public enum Kind: String { case photo, video, document, audio, animation, voice, videoNote, sticker }
    public static let stickerByteLimit = 512 * 1024
    public let kind: Kind
    public let fileID: Int32
    public let byteCount: Int?
    public let fileName: String
    public let mime: String
    public let duration: Int

    public enum StickerFormat: String, CaseIterable {
        case webP = "WebP"
        case webM = "WebM"
        case tgs = "TGS"
        case unknown = "неизвестный формат стикера"

        private var mime: String? {
            switch self {
            case .webP: return "image/webp"
            case .webM: return "video/webm"
            case .tgs: return "application/x-tgsticker"
            case .unknown: return nil
            }
        }

        fileprivate var attributes: (name: String, mime: String)? {
            mime.map { ("sticker." + rawValue.lowercased(), $0) }
        }
    }

    public var stickerFormat: StickerFormat? {
        guard kind == .sticker else { return nil }
        return StickerFormat.allCases.first { $0.attributes?.mime == mime } ?? .unknown
    }

    static func stickerFormat(in content: [String: Any]) -> StickerFormat {
        let sticker = TDJSON.child(content, "sticker")
        let format = sticker.flatMap { TDJSON.child($0, "format") }
        switch format.flatMap({ TDJSON.string($0, "@type") }) {
        case "stickerFormatWebp": return .webP
        case "stickerFormatWebm": return .webM
        case "stickerFormatTgs": return .tgs
        default: return .unknown
        }
    }

    public struct StickerRejection: Equatable, Hashable {
        public let format: StickerFormat
        public let restricted: Bool
    }

    static func parse(_ content: [String: Any]) -> Self? {
        guard TDJSON.bool(content, "is_secret") != true else { return nil }
        switch TDJSON.string(content, "@type") {
        case "messagePhoto":
            guard let photo = TDJSON.child(content, "photo"),
                  let sizes = photo["sizes"] as? [[String: Any]] else { return nil }
            return sizes.compactMap { size in
                make(.photo, object: size, key: "photo", name: "photo.jpg", mime: "image/jpeg")
            }.max { ($0.byteCount ?? 0) < ($1.byteCount ?? 0) }
        case "messageVideo": return extract(.video, content, "video", "video", "video.mp4", "video/mp4")
        case "messageDocument": return extract(.document, content, "document", "document", "document", "")
        case "messageAudio": return extract(.audio, content, "audio", "audio", "audio.mp3", "audio/mpeg")
        case "messageAnimation":
            let gif = TDJSON.child(content, "animation").flatMap { TDJSON.string($0, "mime_type") } == "image/gif"
            return extract(.animation, content, "animation", "animation", gif ? "animation.gif" : "animation.mp4",
                           gif ? "image/gif" : "video/mp4")
        case "messageVoiceNote":
            guard let voice = TDJSON.child(content, "voice_note"),
                  TDJSON.string(voice, "mime_type") == "audio/ogg" else { return nil }
            return make(.voice, object: voice, key: "voice", name: "voice.ogg", mime: "audio/ogg", forcedName: true)
        case "messageVideoNote":
            return extract(.videoNote, content, "video_note", "video", "video_note.mp4", "video/mp4")
        case "messageSticker":
            guard let sticker = TDJSON.child(content, "sticker"),
                  let attributes = stickerFormat(in: content).attributes else { return nil }
            return make(.sticker, object: sticker, key: "sticker", name: attributes.name, mime: attributes.mime,
                        forcedName: true)
        default: return nil
        }
    }

    private static func extract(_ kind: Kind, _ content: [String: Any], _ object: String,
                                _ key: String, _ name: String, _ mime: String) -> Self? {
        TDJSON.child(content, object).flatMap { make(kind, object: $0, key: key, name: name, mime: mime) }
    }

    private static func make(_ kind: Kind, object: [String: Any], key: String, name: String,
                             mime: String, forcedName: Bool = false) -> Self? {
        guard let file = TDJSON.child(object, key),
              let raw = TDJSON.int64(file["id"]), let id = Int32(exactly: raw), id > 0 else { return nil }
        let bytes = TDJSON.int64(file["size"]) ?? 0
        let expected = TDJSON.int64(file["expected_size"]) ?? 0
        let best = bytes > 0 ? bytes : expected
        let reportedName = TDJSON.string(object, "file_name").flatMap { $0.isEmpty ? nil : $0 }
        let reportedMIME = TDJSON.string(object, "mime_type").flatMap { $0.isEmpty ? nil : $0 }
        return Self(kind: kind, fileID: id, byteCount: best > 0 ? Int(exactly: best) : nil,
                    fileName: ManagedMediaCache.safeFilename(forcedName ? name : reportedName ?? name),
                    mime: kind == .sticker ? mime : reportedMIME ?? mime, duration: max(0, Int(TDJSON.int64(object["duration"]) ?? 0)))
    }
}

public enum BridgeUploadKind {
    case photo, video, document, audio, animation, videoNote
}

public final class BridgeDownloadedFile: @unchecked Sendable {
    public let url: URL
    private let cache: ManagedMediaCache
    private let finish: () -> Void
    init(url: URL, cache: ManagedMediaCache, finish: @escaping () -> Void) {
        self.url = url
        self.cache = cache
        self.finish = finish
    }
    public func stage(bytes: Int, filename: String) throws -> ManagedMediaCache.Lease {
        try cache.acquire(bytes: bytes, filename: filename)
    }

    deinit { finish() }
}

extension TDLibRequests {
    static func sendMedia(chatID: Int, kind: BridgeUploadKind, path: String, caption: String, extra: String,
                          duration: Int = 0) -> String {
        let type: String
        let key: String
        switch kind {
        case .photo: type = "Photo"; key = "photo"
        case .video: type = "Video"; key = "video"
        case .document: type = "Document"; key = "document"
        case .audio: type = "Audio"; key = "audio"
        case .animation: type = "Animation"; key = "animation"
        case .videoNote: type = "VideoNote"; key = "video_note"
        }
        let file: JSONValue = .object([("@type", .string("inputFileLocal")), ("path", .string(path))])
        var media: [(String, JSONValue)] = [("@type", .string("input" + type)), (key, file)]
        switch kind {
        case .video: media += [("supports_streaming", .bool(true)), ("duration", .int(duration))]
        case .videoNote: media += [("duration", .int(duration))]
        case .document: media += [("disable_content_type_detection", .bool(true))]
        case .photo, .audio, .animation: break
        }
        var content: [(String, JSONValue)] = [("@type", .string("inputMessage" + type)), (key, .object(media))]
        if kind != .videoNote {
            content.append(("caption", .object([("@type", .string("formattedText")), ("text", .string(caption)),
                                                 ("entities", .array([]))])))
        }
        return sendMessage(chatID: chatID, content: .object(content), extra: extra)
    }

    static func downloadFile(id: Int32, limit: Int, extra: String) -> String {
        TDJSON.object([("@type", .string("downloadFile")), ("file_id", .int(Int(id))),
                       ("priority", .int(16)), ("offset", .int(0)), ("limit", .int(limit)),
                       ("synchronous", .bool(true)), ("@extra", .string(extra))])
    }

    static func fileAction(_ type: String, id: Int32, extra: String) -> String {
        var fields: [(String, JSONValue)] = [("@type", .string(type)), ("file_id", .int(Int(id))), ("@extra", .string(extra))]
        if type == "cancelDownloadFile" { fields.append(("only_if_pending", .bool(false))) }
        return TDJSON.object(fields)
    }

    static func mediaBoolOption(_ name: String, value: Bool, extra: String) -> String {
        TDJSON.object([("@type", .string("setOption")), ("name", .string(name)),
                       ("value", .object([("@type", .string("optionValueBoolean")), ("value", .bool(value))])),
                       ("@extra", .string(extra))])
    }

    static func optimizeMedia(size: Int, ttl: Int, extra: String) -> String {
        TDJSON.object([("@type", .string("optimizeStorage")), ("size", .int(size)), ("ttl", .int(ttl)),
                       ("count", .int(size == 0 ? 0 : Int(Int32.max))), ("immunity_delay", .int(0)),
                       ("file_types", .array([])), ("chat_ids", .array([])), ("exclude_chat_ids", .array([])),
                       ("return_deleted_file_statistics", .bool(false)), ("chat_limit", .int(0)),
                       ("@extra", .string(extra))])
    }
}
