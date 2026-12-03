import Foundation
import CoreFoundation
import AppKit

/// Opt-in, bounded background-group delivery probe. It reuses MaxWeb's
/// WebKit/socket machinery but runs its own standalone script: no familyRelay,
/// no Telegram, no sends, no history, no account/session preference writes.
@MainActor final class MaxGroupObservation {
    private static let flag = "--observe-max-groups"
    private static let armSuffix = ".arm"
    private static let maxOrderEntries = 200
    /// Kept alive for the lifetime of the process; WKWebView would otherwise
    /// be released together with the local launch result.
    static var active: MaxGroupObservation?

    private enum Phase { case waiting, ready, finished }
    private enum Event: String {
        case waiting = "WAITING", socketReady = "SOCKET_READY", ready = "READY", new = "NEW"
        case expired = "EXPIRED", disconnected = "DISCONNECTED"
        case notReady = "NOT_READY", armFailed = "ARM_FAILED", cancelled = "CANCELLED"
        case unavailable = "REPORT_UNAVAILABLE"
    }

    private let report: FileHandle
    private let reportPath: String
    private let web: MaxWeb
    private let clock = ContinuousClock()
    private let duration: Duration
    private let pollInterval: Duration
    private var timer: Task<Void, Never>?
    private var poller: Task<Void, Never>?
    private var panel: NSWindow?
    private var deadline: ContinuousClock.Instant?
    private var phase = Phase.waiting
    private var socketReady = false
    private var pendingArm = false
    private var counts = ["A": 0, "B": 0]
    private var order: [String] = []
    private var extraGroups = false
    private var selfEchoSkipped = 0

    static func isRequested(arguments: [String] = CommandLine.arguments) -> Bool {
        arguments.contains(flag)
    }

    static func launch(arguments: [String] = CommandLine.arguments,
                       duration: Duration = .seconds(120),
                       pollInterval: Duration = .milliseconds(500),
                       presentPanel: Bool = true,
                       web: MaxWeb? = nil) -> MaxGroupObservation? {
        guard let flagIndex = arguments.firstIndex(of: flag) else { return nil }
        guard let path = arguments.dropFirst(flagIndex + 1).first, path.hasPrefix("/"),
              let report = createReport(at: path) else {
            signalReportUnavailable()
            return nil
        }
        let observation = MaxGroupObservation(report: report, reportPath: path,
                                              web: web ?? MaxWeb(), duration: duration,
                                              pollInterval: pollInterval)
        Self.active = observation
        observation.start(presentPanel: presentPanel)
        return observation
    }

    private init(report: FileHandle, reportPath: String, web: MaxWeb,
                 duration: Duration, pollInterval: Duration) {
        self.report = report
        self.reportPath = reportPath
        self.web = web
        self.duration = duration
        self.pollInterval = pollInterval
    }

    private func start(presentPanel: Bool) {
        guard write(.waiting) else { finishWriting(); return }
        web.groupObservation = self
        web.load()
        if presentPanel { present() }
        startPoller()
    }

    /// A plain window lets the operator keep exactly one group open in MAX and
    /// switch chats between phases. It is created only in the flagged launch.
    private func present() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "MAX group delivery observation"
        window.contentView = web.view
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        panel = window
    }

    // MARK: - Events from the isolated script

    func receive(_ body: [String: Any]) {
        guard body["kind"] as? String == "group-observation" else { return }
        if let deadline, clock.now >= deadline { timeOut(); return }
        switch body["event"] as? String {
        case "SOCKET_READY" where phase == .waiting:
            socketReady = true
            _ = write(.socketReady)
            if pendingArm { arm() }
        case "READY" where phase == .waiting || phase == .finished:
            phase = .ready
            resetCounts()
            deadline = clock.now + duration
            _ = write(.ready)
            startTimer()
        case "NEW" where phase == .ready:
            guard let alias = body["alias"] as? String, alias == "A" || alias == "B" else { return }
            counts[alias, default: 0] += 1
            if order.count < Self.maxOrderEntries { order.append(alias) }
            let a = metric(body["a"]) ?? counts["A", default: 0]
            let b = metric(body["b"]) ?? counts["B", default: 0]
            let index = metric(body["index"]) ?? order.count
            _ = write(.new, details: ["alias": alias, "a": a, "b": b, "index": index])
        case "EXPIRED" where phase == .ready:
            finish(.expired)
        case "DISCONNECTED" where phase == .ready:
            finish(.disconnected)
        case "ARM_FAILED" where phase == .waiting:
            pendingArm = false
            finish(.armFailed)
        default:
            break
        }
    }

    func navigationStarted() {
        if phase == .ready { finish(.disconnected) }
    }

    func cancel() {
        finish(.cancelled)
        finishWriting()
    }

    // MARK: - Explicit arm / rearm via an empty sentinel file

    /// Presence of `<report>.arm` is the operator's explicit arm. Creating it
    /// again after EXPIRED re-arms the probe (phase two, different open chat).
    private func startPoller() {
        poller?.cancel()
        poller = Task { [weak self, pollInterval] in
            while let self, !Task.isCancelled {
                do { try await Task.sleep(for: pollInterval) } catch { return }
                self.checkArmFile()
            }
        }
    }

    private func checkArmFile() {
        let path = reportPath + Self.armSuffix
        guard FileManager.default.fileExists(atPath: path) else { return }
        try? FileManager.default.removeItem(atPath: path)
        guard phase != .ready else { return }
        pendingArm = true
        if socketReady { arm() }
    }

    private func arm() {
        guard socketReady else { return }
        guard phase != .ready else { return }
        Task { [weak self] in
            guard let self else { return }
            do { try await self.web.armGroupObservation() }
            catch { if self.phase != .ready { self.finish(.armFailed) } }
        }
    }

    private func resetCounts() {
        counts = ["A": 0, "B": 0]
        order = []
        extraGroups = false
        selfEchoSkipped = 0
    }

    // MARK: - Timing

    private func startTimer() {
        timer?.cancel()
        let end = clock.now + duration
        deadline = end
        timer = Task { [weak self, clock] in
            do { try await clock.sleep(until: end) } catch { return }
            self?.timeOut()
        }
    }

    private func timeOut() {
        if phase == .ready { finish(.expired) }
    }

    private func finish(_ event: Event) {
        guard phase != .finished else { return }
        phase = .finished
        pendingArm = false
        deadline = nil
        timer?.cancel()
        timer = nil
        _ = write(event, details: summary())
    }

    private func finishWriting() {
        phase = .finished
        timer?.cancel()
        timer = nil
        poller?.cancel()
        poller = nil
        panel?.orderOut(nil)
        panel = nil
        Self.active = nil
        try? report.close()
    }

    private func summary() -> [String: Any] {
        let a = counts["A", default: 0]
        let b = counts["B", default: 0]
        return ["counts": ["A": a, "B": b], "order": order,
                "extraGroups": extraGroups, "selfEchoSkipped": selfEchoSkipped,
                "sufficient": a >= 2 && b >= 2]
    }

    // MARK: - Redacted report: fixed whitelist, no pass-through of source body

    private func write(_ event: Event, details: [String: Any] = [:]) -> Bool {
        var entry: [String: Any] = ["event": event.rawValue]
        switch event {
        case .new:
            for key in ["alias", "a", "b", "index"] {
                if let value = details[key] { entry[key] = value }
            }
        case .expired, .disconnected, .notReady, .armFailed, .cancelled:
            if let value = details["counts"] as? [String: Int] { entry["counts"] = value }
            if let value = details["order"] as? [String] { entry["order"] = value }
            if let value = details["extraGroups"] as? Bool { entry["extraGroups"] = value }
            if let value = details["selfEchoSkipped"] as? Int { entry["selfEchoSkipped"] = value }
            if let value = details["sufficient"] as? Bool { entry["sufficient"] = value }
        default:
            break
        }
        do {
            var line = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            line.append(0x0A)
            try report.write(contentsOf: line)
            return true
        } catch {
            Self.signalReportUnavailable()
            return false
        }
    }

    private func metric(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let integer = Int(exactly: number.doubleValue), (0...Self.maxOrderEntries).contains(integer) else { return nil }
        return integer
    }

    private static func createReport(at path: String) -> FileHandle? {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard fchmod(fd, 0o600) == 0 else { close(fd); return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func signalReportUnavailable() {
        try? FileHandle.standardError.write(contentsOf: Data((Event.unavailable.rawValue + "\n").utf8))
    }
}
