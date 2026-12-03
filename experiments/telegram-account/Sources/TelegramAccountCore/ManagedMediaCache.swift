import Darwin
import Foundation

public enum BridgeMediaError: Error {
    case unavailable, busy, quota, space, tooLarge, unsupported, downloadFailed
    case downloadRejected, downloadOutsideCache, downloadInvalidFile
}

/// Owns the bridge staging area and the separate files_directory of TDLib.
/// Callers never supply a cleanup path. Leases and sweeps share one lock.
public final class ManagedMediaCache: @unchecked Sendable {
    public static let mib = 1024 * 1024
    public static let defaultQuota = 512 * mib
    public static let defaultTTL = 7 * 86400
    public static let transferLimit = 16 * mib
    public static let freeSpaceReserve = 512 * mib
    public static var defaultRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MessagingBridge-AccountMedia-v1", isDirectory: true)
    }

    public let root: URL
    public let tdlibURL: URL
    private let staging: URL
    private let fm = FileManager.default
    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private let freeSpace: () throws -> Int
    private let reserve: Int
    private var quota: Int
    private var ttl: Int
    private var active: [UUID: Int] = [:]
    private var tdlibOpen = false
    private var sweeping = false

    // Names from the pinned TDLib FileType.cpp. No directories are removed.
    private static let tdFolders = [
        "temp", "thumbnails", "profile_photos", "photos", "voice", "videos",
        "documents", "secret", "stickers", "music", "animations", "secret_thumbnails",
        "video_notes", "passport", "wallpapers", "notification_sounds", "stories", "video_stories"
    ]
    private static let properties: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
    ]

    public init(root: URL = ManagedMediaCache.defaultRoot, quota: Int = ManagedMediaCache.defaultQuota,
                ttl: Int = ManagedMediaCache.defaultTTL, reserve: Int = ManagedMediaCache.freeSpaceReserve,
                freeSpace: (() throws -> Int)? = nil) throws {
        self.root = root.standardizedFileURL
        staging = self.root.appendingPathComponent("staging", isDirectory: true)
        tdlibURL = self.root.appendingPathComponent("tdlib-files", isDirectory: true)
        self.quota = quota
        self.ttl = ttl
        self.reserve = reserve
        self.freeSpace = freeSpace ?? {
            let attrs = try FileManager.default.attributesOfFileSystem(forPath: root.path)
            guard let bytes = attrs[.systemFreeSize] as? NSNumber else { throw BridgeMediaError.space }
            return bytes.intValue
        }
        try fm.createDirectory(at: self.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard Self.isDirectory(self.root) else { throw BridgeMediaError.unavailable }
        let fd = open(self.root.appendingPathComponent(".owner").path, O_CREAT | O_NOFOLLOW | O_RDWR, 0o600)
        guard fd >= 0 else { throw BridgeMediaError.unavailable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw BridgeMediaError.busy
        }
        do {
            for directory in [staging, tdlibURL] {
                if !Self.isDirectory(directory) {
                    try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                }
                guard Self.isDirectory(directory) else { throw BridgeMediaError.unavailable }
            }
            try sweepLocal(clear: false, startup: true)
            descriptor = fd
        } catch {
            close(fd)
            throw error
        }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    public func usage() throws -> Int {
        try lock.withLock { try entries().reduce(0) { $0 + ($1.values.fileSize ?? 0) } }
    }

    public func configure(quota: Int, ttl: Int) throws {
        try lock.withLock {
            self.quota = quota
            self.ttl = ttl
            try sweepLocal(clear: false)
        }
    }

    public func clearLocal() throws {
        try lock.withLock { try sweepLocal(clear: true) }
    }

    public func acquire(bytes: Int, filename: String? = nil) throws -> Lease {
        try lock.withLock {
            guard bytes > 0, bytes <= Self.transferLimit else { throw BridgeMediaError.tooLarge }
            guard !sweeping, active.count < 6 else { throw BridgeMediaError.busy }
            try sweepLocal(clear: false)
            let used = try entries().reduce(0) { $0 + ($1.values.fileSize ?? 0) }
            let reserved = active.values.reduce(0, +)
            guard bytes <= quota - used - reserved else { throw BridgeMediaError.quota }
            guard bytes <= (try freeSpace()) - reserve - reserved else { throw BridgeMediaError.space }
            let id = UUID()
            let directory = staging.appendingPathComponent(id.uuidString, isDirectory: true)
            let url = try filename.map { proposed -> URL in
                guard Self.isDirectory(staging) else { throw BridgeMediaError.unavailable }
                try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                return directory.appendingPathComponent(Self.safeFilename(proposed))
            }
            active[id] = bytes
            return Lease(url: url, cache: self, id: id)
        }
    }

    public final class Lease: @unchecked Sendable {
        public let url: URL?
        private let cache: ManagedMediaCache
        private let id: UUID
        fileprivate init(url: URL?, cache: ManagedMediaCache, id: UUID) {
            self.url = url
            self.cache = cache
            self.id = id
        }
        public func release() { cache.release(id: id) }
        fileprivate func belongs(to owner: ManagedMediaCache) -> Bool { cache === owner }
        deinit { release() }
    }

    func uploadPath(_ lease: Lease) -> String? {
        lock.withLock {
            guard lease.belongs(to: self), let url = lease.url,
                  let id = UUID(uuidString: url.deletingLastPathComponent().lastPathComponent),
                  let bound = active[id], let size = regularSize(url), size > 0, size <= bound
            else { return nil }
            return url.path
        }
    }

    func downloadURL(path: String, limit: Int) -> URL? {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard ownsTDPath(url),
              let size = regularSize(url), size > 0, size <= limit else { return nil }
        return url
    }

    func ownsTDPath(_ url: URL) -> Bool {
        let parent = url.deletingLastPathComponent()
        return parent.deletingLastPathComponent().path == tdlibURL.path
            && Self.tdFolders.contains(parent.lastPathComponent)
            && url.path == url.resolvingSymlinksInPath().path
    }

    private func regularSize(_ url: URL) -> Int? {
        guard url.path == url.resolvingSymlinksInPath().path,
              let values = try? url.resourceValues(forKeys: Self.properties),
              values.isRegularFile == true, values.isSymbolicLink != true
        else { return nil }
        return values.fileSize
    }

    func setTDLibOpen(_ value: Bool) {
        lock.withLock {
            tdlibOpen = value
            if !value {
                sweeping = false
                try? sweepLocal(clear: false, startup: true)
            }
        }
    }

    func beginTDSweep() -> (quota: Int, ttl: Int)? {
        lock.withLock {
            guard tdlibOpen, !sweeping, active.isEmpty else { return nil }
            sweeping = true
            return (quota, ttl)
        }
    }

    func endTDSweep() { lock.withLock { sweeping = false } }

    private func release(id: UUID) {
        lock.withLock {
            guard active.removeValue(forKey: id) != nil else { return }
            let directory = staging.appendingPathComponent(id.uuidString, isDirectory: true)
            try? removeStagingDirectory(directory)
        }
    }

    public static func safeFilename(_ value: String) -> String {
        let leaf = value.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? ""
        let cleaned = String(leaf.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        var name = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.utf8.count > 240 { name.removeLast() }
        return name.isEmpty || name == "." || name == ".." ? "attachment" : name
    }

    private typealias Entry = (url: URL, values: URLResourceValues)
    private static func isDirectory(_ url: URL) -> Bool {
        guard url.path == url.resolvingSymlinksInPath().path,
              let values = try? url.resourceValues(forKeys: properties) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    private func children(_ url: URL) throws -> [URL] {
        guard Self.isDirectory(url) else {
            if !fm.fileExists(atPath: url.path) { return [] }
            throw BridgeMediaError.unavailable
        }
        return try fm.contentsOfDirectory(atPath: url.path).map { url.appendingPathComponent($0) }
    }

    private func files(_ directory: URL) throws -> [Entry] {
        try children(directory).compactMap { url in
            let values = try url.resourceValues(forKeys: Self.properties)
            return values.isRegularFile == true && values.isSymbolicLink != true ? (url, values) : nil
        }
    }

    private func stagingDirectories() throws -> [URL] {
        try children(staging).filter {
            UUID(uuidString: $0.lastPathComponent) != nil && Self.isDirectory($0)
        }
    }

    private func entries() throws -> [Entry] {
        let directories = try stagingDirectories() + Self.tdFolders.map { tdlibURL.appendingPathComponent($0) }
        return try directories.flatMap(files)
    }

    private func removeStagingDirectory(_ directory: URL) throws {
        guard Self.isDirectory(directory) else { return }
        for item in try files(directory) { try fm.removeItem(at: item.url) }
        // rmdir does not recurse into unexpected contents.
        _ = rmdir(directory.path)
    }

    private func sweepLocal(clear: Bool, startup: Bool = false) throws {
        let cutoff = Date(timeIntervalSinceNow: -Double(ttl))
        for directory in try stagingDirectories() {
            guard let id = UUID(uuidString: directory.lastPathComponent), active[id] == nil else { continue }
            try removeStagingDirectory(directory)
        }
        guard !tdlibOpen, active.isEmpty else { return }
        var keep: [Entry] = []
        for folder in Self.tdFolders {
            for item in try files(tdlibURL.appendingPathComponent(folder)) {
                if clear || (startup && folder == "temp") || (item.values.contentModificationDate ?? .distantPast) < cutoff {
                    try fm.removeItem(at: item.url)
                } else {
                    keep.append(item)
                }
            }
        }
        var used = keep.reduce(0) { $0 + ($1.values.fileSize ?? 0) }
        for item in keep.sorted(by: { ($0.values.contentModificationDate ?? .distantPast) < ($1.values.contentModificationDate ?? .distantPast) }) where used > quota {
            try fm.removeItem(at: item.url)
            used -= item.values.fileSize ?? 0
        }
    }
}
