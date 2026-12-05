import AppKit
import CryptoKit
import Darwin

/// One isolated process mode, no Model, routes, UI, IPC or persistent toggle.
@MainActor final class StickerSessionDiagnostic {
    static let flag = "--diagnose-allowlisted-stickers"
    static var active: StickerSessionDiagnostic?
    static func isRequested(arguments: [String] = CommandLine.arguments) -> Bool { arguments.contains(flag) }
    let output: URL
    let web = MaxWeb()
    var grantedResolver = false
    var capturedShape = false
    var capturedMAX = false
    var finished = false

    static func launch() {
        // Reject every extra argument; targets and output location are not configurable.
        guard CommandLine.arguments.dropFirst() == [flag],
              !AccountTwoRoutes.standaloneIsRunning(),
              NSWorkspace.shared.runningApplications.filter({ $0.bundleIdentifier == "local.messaging-bridge" }).count <= 1
        else { fputs("STICKER_DIAGNOSTIC_REFUSED\n", stderr); NSApp.terminate(nil); return }
        do {
            let diagnostic = try StickerSessionDiagnostic()
            active = diagnostic
            diagnostic.start()
        } catch { fputs("STICKER_DIAGNOSTIC_OUTPUT_FAILED\n", stderr); NSApp.terminate(nil) }
    }

    init() throws {
        // mkdtemp in the user's private temporary directory: fresh 0700, no overwrite.
        var template = Array((NSTemporaryDirectory() + "bridge-stickers-XXXXXX").utf8CString)
        guard let path = mkdtemp(&template) else { throw CocoaError(.fileWriteUnknown) }
        output = URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    func write(_ data: Data, name: String) throws {
        let path = output.appendingPathComponent(name).path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: data)
    }

    func status(_ value: String, name: String) {
        try? write(Data(value.utf8), name: name)
    }
    func save(_ data: Data, label: String) {
        guard !finished, !data.isEmpty, data.count <= 8 * 1024 * 1024 else { return }
        do {
            try write(data, name: label + ".sample")
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let mime = data.starts(with: [0x1a,0x45,0xdf,0xa3]) ? "video/webm-container"
                : data.starts(with: [0x89,0x50,0x4e,0x47]) ? "image/png"
                : "application/octet-stream"
            try write(Data("container_hint=\(mime)\nbytes=\(data.count)\nsha256=\(digest)\n".utf8), name: label + ".txt")
        } catch { status("OUTPUT_FAILED\n", name: label + "-error.txt") }
    }

    func start() {
        // The only stdout is a fresh local path. No session data or API errors.
        print("STICKER_DIAGNOSTIC_OUTPUT=" + output.path)
        status("MAX: one fixed-link resolver 89; no TG, history, subscribe, markRead or send. Deadline 90s.\n", name: "scope.txt")
        web.stickerDiagnostic = self
        web.load()
        scheduleEnd()
    }
    func receive(_ body: [String: Any]) {
        guard !finished else { return }
        if body["kind"] as? String == "sticker-diagnostic-ready" {
            guard !grantedResolver else { return }
            grantedResolver = true
            web.view.evaluateJavaScript("window.resolveAllowlistedSticker?.()", completionHandler: nil)
            return
        }
        if body["kind"] as? String == "sticker-diagnostic-status",
           let code = body["code"] as? String,
           ["RESOLVER_SENT", "EXPIRED", "RESOLVER_REJECTED", "TARGET_REJECTED", "PROTECTED",
            "NO_STICKER", "NO_ALLOWED_ASSET", "DOWNLOAD_FAILED", "SIZE_LIMIT", "CAPTURED", "DISCONNECTED"].contains(code) {
            status(code + "\n", name: "max-" + code.lowercased() + ".txt")
            return
        }
        if body["kind"] as? String == "sticker-diagnostic-shape", !capturedShape,
           let fields = body["fields"] as? [String: [String: String]] {
            let keys = ["url", "mp4Url", "videoUrl", "firstUrl", "previewUrl", "lottieUrl",
                        "stickerToken", "stickerId", "width", "height", "stickerType"]
            guard fields.allSatisfy({ key, value in
                keys.contains(key) && value.keys.allSatisfy { $0 == "type" || ($0 == "enum" && key == "stickerType") }
                && ["string", "number", "bigint", "boolean", "null", "array", "map"].contains(value["type"] ?? "")
                && (value["enum"] == nil || ["STATIC", "LIVE", "LOTTIE"].contains(value["enum"]!))
            }), let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
            capturedShape = true
            try? write(data, name: "max-shape.json")
            return
        }
        guard !capturedMAX, body["kind"] as? String == "sticker-diagnostic",
              let encoded = body["sample"] as? String, encoded.count <= 12 * 1024 * 1024,
              let data = Data(base64Encoded: encoded), !data.isEmpty, data.count <= 8 * 1024 * 1024 else { return }
        capturedMAX = true
        save(data, label: "max")
        status("CAPTURED_RESOLVED_ASSET\n", name: "max-status.txt")
    }
    func scheduleEnd() {
        Task {
            try? await Task.sleep(for: .seconds(90))
            finished = true
            if !capturedMAX { status("NO_ASSET: inspect max-shape.json and max-*.txt; resolver is single-shot, no history attempted.\n", name: "max-status.txt") }
            status("FINISHED\n", name: "finished.txt")
            web.view.stopLoading()
            NSApp.terminate(nil)
        }
    }
}
