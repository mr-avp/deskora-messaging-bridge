import Foundation
import CoreFoundation
import Darwin

@MainActor final class MaxAudioObservation {
    private static let flag = "--observe-max-audio"
    private static let window: Duration = .seconds(120)

    private enum Phase { case waiting, arming, ready, finished }
    private enum Event: String {
        case waiting = "WAITING", ready = "READY", captured = "CAPTURED", expired = "EXPIRED"
        case notReady = "NOT_READY", noChat = "NO_CONFIGURED_CHAT", armFailed = "ARM_FAILED"
        case disconnected = "DISCONNECTED", cancelled = "CANCELLED", unavailable = "REPORT_UNAVAILABLE"
    }
    private enum AttachmentField: String { case attaches, attachments }
    private enum Field: String, CaseIterable { case _type, audioId, duration, wave, token, url }
    private enum FieldType: String { case bin, null, array, map, boolean, number, bigint, string }

    private let report: FileHandle
    private let web: MaxWeb
    private let clock = ContinuousClock()
    private var timer: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant?
    private var phase = Phase.waiting
    private var chat: String?

    static func launch(arguments: [String] = CommandLine.arguments, defaults: UserDefaults = .standard,
                       web: MaxWeb? = nil) -> MaxAudioObservation? {
        guard let flagIndex = arguments.firstIndex(of: flag) else { return nil }
        guard let path = arguments.dropFirst(flagIndex + 1).first, path.hasPrefix("/"),
              let report = createReport(at: path) else {
            signalReportUnavailable()
            return nil
        }
        let route = Model.savedConnectionsData(defaults: defaults)
            .flatMap { try? JSONDecoder().decode([BridgeConnection].self, from: $0) }?.first
        let observation = MaxAudioObservation(report: report, web: web ?? MaxWeb(),
                                              chat: MaxWeb.validatedChatID(route?.maxID))
        observation.start()
        return observation
    }

    private init(report: FileHandle, web: MaxWeb, chat: String?) {
        self.report = report
        self.web = web
        self.chat = chat
    }

    private func start() {
        guard chat != nil else { finish(.noChat); return }
        guard write(.waiting) else { finishWriting(); return }
        startTimer()
        web.audioObservation = self
        web.load()
    }

    func receive(_ body: [String: Any]) {
        guard phase != .finished, body["kind"] as? String == "audio-observation" else { return }
        if let deadline, clock.now >= deadline { timeOut(); return }
        switch body["event"] as? String {
        case "SOCKET_READY" where phase == .waiting:
            guard let chat else { finish(.armFailed); return }
            phase = .arming
            self.chat = nil
            Task { [weak self] in
                guard let self, self.phase == .arming else { return }
                do { try await self.web.armAudioObservation(chat: chat) }
                catch { if self.phase == .arming { self.finish(.armFailed) } }
            }
        case "READY" where phase == .arming:
            guard write(.ready) else { finishWriting(); return }
            phase = .ready
            startTimer()
        case "CAPTURED" where phase == .ready:
            if let details = Self.sanitizedDetails(body) { finish(.captured, details: details) }
        case "EXPIRED" where phase == .ready:
            finish(.expired)
        case "DISCONNECTED" where phase == .arming || phase == .ready:
            finish(.disconnected)
        case "ARM_FAILED" where phase == .arming:
            finish(.armFailed)
        default:
            break
        }
    }

    func navigationStarted() {
        if phase == .arming || phase == .ready { finish(.disconnected) }
    }

    func cancel() { finish(.cancelled) }

    private func startTimer() {
        timer?.cancel()
        let end = clock.now + Self.window
        deadline = end
        timer = Task { [weak self, clock] in
            do { try await clock.sleep(until: end) } catch { return }
            self?.timeOut()
        }
    }

    private func timeOut() {
        finish(phase == .ready ? .expired : .notReady)
    }

    private func finish(_ event: Event, details: [String: Any] = [:]) {
        guard phase != .finished else { return }
        _ = write(event, details: details)
        finishWriting()
    }

    private func finishWriting() {
        phase = .finished
        chat = nil
        timer?.cancel()
        timer = nil
        try? report.close()
    }

    private func write(_ event: Event, details: [String: Any] = [:]) -> Bool {
        var entry = details
        entry["event"] = event.rawValue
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

    private static func sanitizedDetails(_ body: [String: Any]) -> [String: Any]? {
        guard let key = body["attachmentField"] as? String, let attachment = AttachmentField(rawValue: key),
              let fields = body["fields"] as? [String: Any] else { return nil }
        var shape: [String: [String: Any]] = [:]
        for field in Field.allCases {
            guard let raw = fields[field.rawValue] as? [String: Any],
                  let rawType = raw["type"] as? String, let type = FieldType(rawValue: rawType) else { continue }
            var descriptor: [String: Any] = ["type": type.rawValue]
            if type == .bin {
                guard let length = metric(raw["length"], maximum: Int(UInt32.max)) else { continue }
                descriptor["length"] = length
            }
            if field == .duration, type == .number, let duration = metric(raw["duration"], maximum: 86_400_000) {
                descriptor["duration"] = duration
            }
            shape[field.rawValue] = descriptor
        }
        guard shape[Field._type.rawValue]?["type"] as? String == FieldType.string.rawValue else { return nil }
        return ["attachmentField": attachment.rawValue, "fields": shape]
    }

    private static func metric(_ value: Any?, maximum: Int) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let integer = Int(exactly: number.doubleValue), (0...maximum).contains(integer) else { return nil }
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
