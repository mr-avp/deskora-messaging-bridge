import Foundation

final class PendingBridgeDownload {
    enum Phase { case downloading, reading, deleting }
    let run: UUID
    let extra = "bridge-media-download-\(UUID().uuidString)"
    let lease: ManagedMediaCache.Lease
    let limit: Int
    var phase = Phase.downloading
    var waiters: [(Result<BridgeDownloadedFile, Error>) -> Void] = []
    weak var file: BridgeDownloadedFile?
    var cancelled = false
    var managedPathSeen = false

    init(run: UUID, lease: ManagedMediaCache.Lease, limit: Int) {
        self.run = run
        self.lease = lease
        self.limit = limit
    }

    func complete(_ result: Result<BridgeDownloadedFile, Error>) {
        let callbacks = waiters
        waiters.removeAll()
        for callback in callbacks { callback(result) }
    }
}

extension SessionController {
    func downloadBridge(_ media: BridgeMedia, chatID: String, run: UUID,
                        completion: @escaping (Result<BridgeDownloadedFile, Error>) -> Void) {
        queue.async { [self] in
            guard self.bridgeRun == run, self.bridgeRoutes[chatID] != nil, self.storageOptionAccepted, self.automaticOptimizerDisabled,
                  let cache = self.mediaCache else { completion(.failure(BridgeMediaError.unavailable)); return }
            if media.kind == .sticker, !["image/webp", "video/webm", "application/x-tgsticker"].contains(media.mime) {
                completion(.failure(BridgeMediaError.unsupported))
                return
            }
            let limit = media.kind == .sticker ? BridgeMedia.stickerByteLimit : ManagedMediaCache.transferLimit
            if let bytes = media.byteCount, bytes > limit { completion(.failure(BridgeMediaError.tooLarge)); return }
            let id = media.fileID
            if let existing = self.bridgeDownloads[id] {
                guard existing.run == run, !existing.cancelled else {
                    completion(.failure(BridgeMediaError.busy)); return
                }
                guard existing.limit <= limit else { completion(.failure(BridgeMediaError.busy)); return }
                if let file = existing.file { completion(.success(file)); return }
                if existing.phase == .downloading { existing.waiters.append(completion); return }
                completion(.failure(BridgeMediaError.busy))
                return
            }
            do {
                let pending = PendingBridgeDownload(run: run, lease: try cache.acquire(bytes: limit), limit: limit)
                pending.waiters.append(completion)
                self.bridgeDownloads[id] = pending
                self.transport.send(TDLibRequests.downloadFile(id: id, limit: limit, extra: pending.extra))
                self.queue.asyncAfter(deadline: .now() + 60) { [weak self, weak pending] in
                    guard let self, let pending, self.bridgeDownloads[id] === pending else { return }
                    self.cancelDownload(id, pending)
                }
            } catch {
                completion(.failure(error))
            }
        }
    }

    func cancelBridgeDownloads() {
        for (id, pending) in bridgeDownloads { cancelDownload(id, pending) }
    }

    private func cancelDownload(_ id: Int32, _ pending: PendingBridgeDownload) {
        guard pending.phase == .downloading, !pending.cancelled else { return }
        pending.cancelled = true
        pending.complete(.failure(BridgeMediaError.downloadFailed))
        transport.send(TDLibRequests.fileAction("cancelDownloadFile", id: id,
                                                extra: pending.extra + "-cancel"))
        // The synchronous download reply is terminal. Keep the reservation until it arrives.
    }

    private func finishDownload(_ id: Int32, _ pending: PendingBridgeDownload) {
        guard bridgeDownloads[id] === pending, pending.phase != .deleting else { return }
        if pending.managedPathSeen {
            pending.phase = .deleting
            transport.send(TDLibRequests.fileAction("deleteFile", id: id, extra: pending.extra + "-delete"))
        } else {
            bridgeDownloads.removeValue(forKey: id)
        }
    }

    private func inspectDownload(_ file: [String: Any], pending: PendingBridgeDownload) throws -> URL {
        guard let local = TDJSON.child(file, "local"),
              let path = TDJSON.string(local, "path"), !path.isEmpty, let cache = mediaCache
        else { throw BridgeMediaError.downloadInvalidFile }
        guard cache.ownsTDPath(URL(fileURLWithPath: path).standardizedFileURL) else {
            throw BridgeMediaError.downloadOutsideCache
        }
        pending.managedPathSeen = true
        guard TDJSON.bool(local, "is_downloading_completed") == true,
              let url = cache.downloadURL(path: path, limit: pending.limit)
        else { throw BridgeMediaError.downloadInvalidFile }
        return url
    }

    func consumeBridgeFileUpdate(_ update: [String: Any], type: String) -> Bool {
        if type == "updateFile", let file = TDJSON.child(update, "file"),
           let raw = TDJSON.int64(file["id"]), let id = Int32(exactly: raw),
           let pending = bridgeDownloads[id], pending.phase == .downloading {
            _ = try? inspectDownload(file, pending: pending)
            return true
        }
        guard let extra = TDJSON.string(update, "@extra"), extra.hasPrefix("bridge-media-") else { return false }
        if extra == "bridge-media-storage-option" {
            storageOptionAccepted = type == "ok"
        } else if extra == "bridge-media-disable-optimizer" {
            automaticOptimizerDisabled = type == "ok"
        } else if let sweep = bridgeSweep, sweep.extra == extra {
            bridgeSweep = nil
            mediaCache?.endTDSweep()
            sweep.complete(type == "storageStatistics")
        } else if let (id, pending) = bridgeDownloads.first(where: { extra.hasPrefix($0.value.extra) }) {
            if extra == pending.extra + "-delete", pending.phase == .deleting {
                bridgeDownloads.removeValue(forKey: id)
            } else if extra == pending.extra, pending.phase == .downloading {
                do {
                    guard type == "file", TDJSON.int64(update["id"]) == Int64(id) else {
                        throw BridgeMediaError.downloadRejected
                    }
                    let url = try inspectDownload(update, pending: pending)
                    guard let cache = mediaCache, !pending.cancelled, bridgeRun == pending.run else {
                        throw BridgeMediaError.downloadFailed
                    }
                    pending.phase = .reading
                    let file = BridgeDownloadedFile(url: url, cache: cache) { [weak self, weak pending, lease = pending.lease] in
                        defer { withExtendedLifetime(lease) {} }
                        guard let self, let pending else { return }
                        self.queue.async {
                            self.finishDownload(id, pending)
                        }
                    }
                    pending.file = file
                    pending.complete(.success(file))
                } catch {
                    pending.complete(.failure(error))
                    finishDownload(id, pending)
                }
            }
        }
        return true
    }

    func maintainMediaCache(clear: Bool, completion: @escaping (Bool) -> Void) {
        queue.async {
            guard let cache = self.mediaCache, self.storageOptionAccepted, self.machine.step == .ready,
                  let policy = cache.beginTDSweep() else { completion(false); return }
            let extra = "bridge-media-sweep-\(UUID().uuidString)"
            self.bridgeSweep = (extra, completion)
            self.transport.send(TDLibRequests.optimizeMedia(size: clear ? 0 : policy.quota,
                                                               ttl: clear ? 0 : policy.ttl, extra: extra))
        }
    }

    func scheduleMediaMaintenance() {
        guard mediaCache != nil, !mediaMaintenanceStarted else { return }
        mediaMaintenanceStarted = true
        queue.asyncAfter(deadline: .now() + 900) { [weak self] in
            guard let self, self.mediaMaintenanceStarted else { return }
            self.mediaMaintenanceStarted = false
            self.maintainMediaCache(clear: false) { _ in }
            self.scheduleMediaMaintenance()
        }
    }
}
