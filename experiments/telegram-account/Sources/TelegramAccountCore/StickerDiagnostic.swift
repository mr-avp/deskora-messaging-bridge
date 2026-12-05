import Foundation
import Darwin

/// No target, RPC, file ID or path is accepted from a caller.
struct StickerDiagnosticRequest {
    var extra = "sticker-diagnostic-" + UUID().uuidString
    var downloading = false
    var fileID: Int32?
    let complete: (Data?) -> Void
}

extension SessionController {
    static let diagnosticByteLimit = 8 * 1024 * 1024

    func readAllowlistedSticker(complete: @escaping (Data?) -> Void) {
        queue.async {
            guard self.stickerDiagnosticOnly, self.machine.step == .ready,
                  self.stickerDiagnostic == nil else { complete(nil); return }
            let request = StickerDiagnosticRequest(complete: complete)
            self.stickerDiagnostic = request
            self.diagnosticSend(["@type": "searchStickerSet", "name": "tytvsechannel2", "@extra": request.extra])
            self.queue.asyncAfter(deadline: .now() + 60) {
                guard self.stickerDiagnostic?.extra == request.extra else { return }
                self.finishStickerDiagnostic(nil)
            }
        }
    }

    private func diagnosticSend(_ request: [String: Any]) {
        // All call sites below are fixed; never expose this as a generic RPC API.
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let json = String(data: data, encoding: .utf8) else { finishStickerDiagnostic(nil); return }
        transport.send(json)
    }

    func finishStickerDiagnostic(_ data: Data?) {
        let completion = stickerDiagnostic?.complete
        stickerDiagnostic = nil
        completion?(data)
    }

    func consumeStickerDiagnostic(_ update: [String: Any]) -> Bool {
        guard var request = stickerDiagnostic,
              update["@extra"] as? String == request.extra else { return false }
        guard update["@type"] as? String != "error" else { finishStickerDiagnostic(nil); return true }
        if !request.downloading {
            guard update["@type"] as? String == "stickerSet",
                  update["name"] as? String == "tytvsechannel2",
                  let stickers = update["stickers"] as? [[String: Any]],
                  let file = stickers.first(where: {
                      ($0["format"] as? [String: Any])?["@type"] as? String == "stickerFormatWebm"
                  })?["sticker"] as? [String: Any],
                  let id = (file["id"] as? NSNumber)?.int32Value, id > 0,
                  let size = file["size"] as? Int, size > 0, size <= Self.diagnosticByteLimit
            else { finishStickerDiagnostic(nil); return true }
            request.downloading = true
            request.fileID = id
            stickerDiagnostic = request
            diagnosticSend(["@type": "downloadFile", "file_id": id, "priority": 1,
                            "offset": 0, "limit": Self.diagnosticByteLimit + 1,
                            "synchronous": true, "@extra": request.extra])
        } else {
            guard update["@type"] as? String == "file",
                  (update["id"] as? NSNumber)?.int32Value == request.fileID,
                  let local = update["local"] as? [String: Any],
                  local["is_downloading_completed"] as? Bool == true,
                  let path = local["path"] as? String else { finishStickerDiagnostic(nil); return true }
            // File paths never leave TDLib core, no symlinks or special files.
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { finishStickerDiagnostic(nil); return true }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, info.st_size <= Self.diagnosticByteLimit,
                  let data = try? handle.read(upToCount: Self.diagnosticByteLimit + 1),
                  data.count == info.st_size,
                  data.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) else { finishStickerDiagnostic(nil); return true }
            finishStickerDiagnostic(data)
        }
        return true
    }
}
