import Foundation
import TelegramAccountCore

struct AccountMAXOutbound: Sendable {
    let kind: MaxMediaKind
    let bytes: Data
    let name: String
    let mime: String
}

extension BridgeMedia {
    var maxKind: MaxMediaKind {
        switch kind {
        case .photo, .sticker: return .photo
        case .video, .animation: return mime == "image/gif" || MediaInfo.fileExtension(fileName) == "gif" ? .file : .video
        case .videoNote: return .videoNote
        case .audio, .document, .voice: return .file
        }
    }

}

struct AccountMAXAttachment {
    let source: RelayMedia
    let videoNote: Bool
    let duration: Int

    private var fallbackName: String {
        switch source.kind {
        case .photo: return "photo.jpg"
        case .video: return videoNote ? "video_note.mp4" : "video.mp4"
        case .file: return MediaInfo.isGIF(name: source.name, url: source.url, mime: source.mime) ? "animation.gif" : "attachment"
        }
    }

    var fileName: String {
        if let name = source.name, !name.isEmpty { return ManagedMediaCache.safeFilename(name) }
        if source.kind == .file, let url = URL(string: source.url), !url.pathExtension.isEmpty {
            return ManagedMediaCache.safeFilename(url.lastPathComponent)
        }
        return fallbackName
    }

    func uploadKind(mime: String, prefix: Data) -> BridgeUploadKind {
        if prefix.starts(with: Data("GIF87a".utf8)) || prefix.starts(with: Data("GIF89a".utf8)) {
            return .animation
        }
        switch source.kind {
        case .photo: return .photo
        case .video:
            if videoNote { return .videoNote }
            return MediaInfo.isGIF(name: source.name, url: source.url, mime: source.mime) ? .animation : .video
        case .file:
            let formats = [mime, source.mime ?? "", MediaInfo.mimeType(fileName: fileName)]
            if formats.contains("audio/mpeg") || formats.contains("audio/mp4") { return .audio }
            return .document
        }
    }
}

/// Downloads directly into a leased file. The ephemeral session uses a small
/// write buffer and never adds an HTTP disk cache or credentials.
enum AccountMediaDownload {
    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.map(AccountMediaDownload.isAllowed) == true ? request : nil)
        }
    }

    private static func isAllowed(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        let labels = host.split(separator: ".")
        return labels.count >= 2 && labels.last?.first?.isLetter == true
            && !host.hasSuffix(".localhost") && !host.hasSuffix(".local") && !host.hasSuffix(".internal")
    }

    static func fetch(_ attachment: AccountMAXAttachment, using cache: ManagedMediaCache) async throws
        -> (lease: ManagedMediaCache.Lease, kind: BridgeUploadKind) {
        guard let source = URL(string: attachment.source.url), isAllowed(source) else { throw BridgeMediaError.unsupported }
        let maxBytes = ManagedMediaCache.transferLimit
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let lease = try cache.acquire(bytes: maxBytes, filename: attachment.fileName)
        guard let output = lease.url else { throw BridgeMediaError.unavailable }
        let (bytes, response) = try await session.bytes(from: source)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw BridgeMediaError.downloadFailed }
        guard response.expectedContentLength <= maxBytes else { throw BridgeMediaError.tooLarge }
        let mime = response.mimeType?.lowercased() ?? ""
        guard mime != "text/html", mime != "application/vnd.apple.mpegurl", mime != "application/dash+xml" else {
            throw BridgeMediaError.unsupported
        }
        guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw BridgeMediaError.unavailable
        }
        let stream = try FileHandle(forWritingTo: output)
        defer { try? stream.close() }
        var written = 0
        var prefix = Data()
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)
        for try await byte in bytes {
            guard written < maxBytes else { throw BridgeMediaError.tooLarge }
            written += 1
            if prefix.count < 8 { prefix.append(byte) }
            buffer.append(byte)
            if buffer.count == 64 * 1024 {
                try Task.checkCancellation()
                try stream.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        try Task.checkCancellation()
        guard written > 0 else { throw BridgeMediaError.downloadFailed }
        try stream.write(contentsOf: buffer)
        return (lease, attachment.uploadKind(mime: mime, prefix: prefix))
    }
}
