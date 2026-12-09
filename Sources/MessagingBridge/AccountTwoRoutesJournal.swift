import Foundation
import Darwin
import WebKit
import TelegramAccountCore

/// Дurable, content-free journal for the `--experimental-account-two-routes`
/// experiment. It deliberately reuses the safe rotating JSONL storage design of
/// `EventLog` (bounded count + bounded bytes, oldest-first trimming, atomic
/// write, 0600 file / 0700 directory) but lives in its OWN namespace and file.
/// The stable Bot API journal (`events.jsonl`) is never read or written here.
///
/// Every persisted value is a fixed allowlisted code. No names, chat/message/user
/// IDs, message text, credentials, API fields, paths, URLs or raw TDLib/status
/// strings can enter an entry. A journal write failure is swallowed: it sets
/// `lastError` but never throws into the relay.
@MainActor
final class AccountTwoRoutesJournal: ObservableObject {
    enum Level: String, Codable, CaseIterable {
        case info
        case warning
        case error

        var title: String { L10n.text("journal.level.\(rawValue)") }
    }

    /// Safe, fixed reason codes. The free-form UI reason strings are never
    /// persisted; callers map them to one of these cases before recording.
    enum StopReason: String, Codable, CaseIterable {
        case neverStarted
        case user
        case authLost
        case maxAuthLost
        case maxDisconnected
        case maxNavigationReset
        case startFailed
        case shutdown
        case unknown

        var isAutomatic: Bool { self != .user && self != .neverStarted }

        var displayText: String {
            switch self {
            case .neverStarted: return L10n.text("stop_requested_while_the_bridge_was_idle")
            case .user: return L10n.text("stopped_by_the_user")
            case .authLost: return L10n.text("automatic_stop_telegram_sign_in_was_lost")
            case .maxAuthLost: return L10n.text("automatic_stop_max_rejected_sign_in")
            case .maxDisconnected: return L10n.text("automatic_stop_max_disconnected")
            case .maxNavigationReset: return L10n.text("automatic_stop_max_page_reload")
            case .startFailed: return L10n.text("automatic_stop_could_not_open_routes")
            case .shutdown: return L10n.text("application_exit")
            case .unknown: return L10n.text("unknown_reason_details_hidden")
            }
        }
    }

    enum StartFailure: String, Codable, CaseIterable {
        case blocked
        case noSession
        case configureFailed
        case routesRejected
        /// All configuration calls returned, but the routes never proved they
        /// were open (page/groups/socket) before the bounded wait expired.
        case readinessTimeout
        case unknown

        var displayText: String {
            switch self {
            case .blocked: return L10n.text("start_blocked_by_current_state_or_settings")
            case .noSession: return L10n.text("tdlib_session_unavailable")
            case .configureFailed: return L10n.text("could_not_configure_max")
            case .routesRejected: return L10n.text("routes_unconfirmed")
            case .readinessTimeout: return L10n.text("routes_did_not_open_before_the_timeout")
            case .unknown: return L10n.text("unknown_reason_details_hidden")
            }
        }
    }

    /// Typed reason why `startSucceeded` is still withheld. Only fixed codes
    /// are journaled; the human text is rendered by the UI.
    enum StartPending: String, Codable, CaseIterable {
        case maxPage
        case maxGroups
        case telegramGroups
        case maxRoutes

        var displayText: String {
            switch self {
            case .maxPage: return L10n.text("start_waiting_for_the_max_page")
            case .maxGroups: return L10n.text("start_waiting_for_the_max_group_list")
            case .telegramGroups: return L10n.text("start_waiting_for_telegram_groups")
            case .maxRoutes: return L10n.text("start_waiting_for_max_routes")
            }
        }
    }

    /// TDLib authorization steps are mapped through a fixed allowlist.
    enum TGAuth: String, Codable, CaseIterable {
        case waitingParameters
        case waitingPhone
        case waitingEmailAddress
        case waitingEmailCode
        case waitingCode
        case waitingPassword
        case ready
        case other

        static func from(step: String) -> TGAuth {
            switch step {
            case "waitTdlibParameters": return .waitingParameters
            case "waitPhoneNumber": return .waitingPhone
            case "waitEmailAddress": return .waitingEmailAddress
            case "waitEmailCode": return .waitingEmailCode
            case "waitCode": return .waitingCode
            case "waitPassword": return .waitingPassword
            case "ready": return .ready
            default: return .other
            }
        }

        var displayText: String {
            switch self {
            case .waitingParameters: return L10n.text("telegram_waiting_for_parameters")
            case .waitingPhone: return L10n.text("telegram_waiting_for_phone_number")
            case .waitingEmailAddress: return L10n.text("telegram_waiting_for_email_address")
            case .waitingEmailCode: return L10n.text("telegram_waiting_for_email_code")
            case .waitingCode: return L10n.text("telegram_waiting_for_code")
            case .waitingPassword: return L10n.text("telegram_waiting_for_two_step_verification_password")
            case .ready: return L10n.text("telegram_signed_in")
            case .other: return L10n.text("telegram_sign_in_step_details_hidden")
            }
        }
    }

    /// The core already sanitizes connection titles; map only those exact,
    /// fixed titles and collapse anything else to `.other`.
    enum TGConnection: String, Codable, CaseIterable {
        case waitingForNetwork
        case connecting
        case updating
        case ready
        case other

        static func from(title: String) -> TGConnection {
            switch title {
            case "ожидание сети": return .waitingForNetwork
            case "подключение": return .connecting
            case "обновление данных": return .updating
            case "соединение готово": return .ready
            default: return .other
            }
        }

        var displayText: String {
            switch self {
            case .waitingForNetwork: return L10n.text("telegram_waiting_for_network")
            case .connecting: return L10n.text("telegram_connecting")
            case .updating: return L10n.text("telegram_updating_data")
            case .ready: return L10n.text("telegram_connected")
            case .other: return L10n.text("telegram_connection_state_details_hidden")
            }
        }
    }

    enum MAXState: String, Codable, CaseIterable {
        case connected
        case disconnected
        case loginError
        case navigationReset
        case unknown

        var displayText: String {
            switch self {
            case .connected: return L10n.text("max_connected")
            case .disconnected: return L10n.text("max_disconnected")
            case .loginError: return L10n.text("max_sign_in_error")
            case .navigationReset: return L10n.text("max_page_reload")
            case .unknown: return L10n.text("max_state_details_hidden")
            }
        }
    }

    /// Safe, fixed recovery codes. No run IDs, attempt counters, texts, errors
    /// or secrets are ever attached — `attempt` means only "one bounded re-arm
    /// began", not which attempt it was.
    enum Recovery: String, Codable, CaseIterable {
        case maxReconnected
        case tgReconnected
        case authRestored
        case blocked
        case waiting
        case attempt
        case success
        case failure
        case cancel
        case maxPageRetryScheduled
        case maxPageRetryAttempt
        case maxPageRecovered
        case maxPageRetryExhausted
        case maxPageRetryCancelled
        case maxPageRetryFailed

        var displayText: String {
            switch self {
            case .maxReconnected: return L10n.text("recovery_max_reconnected")
            case .tgReconnected: return L10n.text("recovery_telegram_reconnected")
            case .authRestored: return L10n.text("recovery_telegram_sign_in_restored")
            case .blocked: return L10n.text("recovery_blocked_user_action_required")
            case .waiting: return L10n.text("recovery_waiting_for_max_and_telegram")
            case .attempt: return L10n.text("recovery_trying_to_reopen_routes")
            case .success: return L10n.text("recovery_routes_reopened")
            case .failure: return L10n.text("recovery_attempt_failed")
            case .cancel: return L10n.text("recovery_retries_cancelled")
            case .maxPageRetryScheduled: return L10n.text("max_page_reload_scheduled_after_a_webkit")
            case .maxPageRetryAttempt: return L10n.text("max_retrying_page_load_after_a_webkit")
            case .maxPageRecovered: return L10n.text("max_page_and_connection_restored")
            case .maxPageRetryExhausted: return L10n.text("max_automatic_reload_attempts_exhausted")
            case .maxPageRetryCancelled: return L10n.text("max_page_reload_cancelled")
            case .maxPageRetryFailed: return L10n.text("max_page_reload_failed")
            }
        }
    }

    /// New entries use a local list position. The original A/B codes still
    /// decode with their historical labels. No endpoint data enters this type.
    struct Route: Hashable {
        let rawValue: String

        init(position: Int) {
            precondition(position > 0)
            rawValue = "p\(position)"
        }

        init?(rawValue: String) {
            if rawValue == "a" || rawValue == "b" {
                self.rawValue = rawValue
                return
            }
            guard rawValue.first == "p", let position = Int(rawValue.dropFirst()), position > 0,
                  rawValue == "p\(position)" else { return nil }
            self.rawValue = rawValue
        }

        var label: String {
            switch rawValue {
            case "a": return "A"
            case "b": return "B"
            default: return String(rawValue.dropFirst())
            }
        }
    }

    enum Direction: String, Codable, CaseIterable {
        case toMAX
        case toTG

        var title: String {
            switch self {
            case .toMAX: return "Telegram → MAX"
            case .toTG: return "MAX → Telegram"
            }
        }
    }

    /// Result of one route attempt. `success` is recorded ONLY after a
    /// confirmed send; no payload, size, ID or text is ever attached.
    enum SendResult: String, Codable, CaseIterable {
        case success
        case failure
        case timeout
        case skippedMedia
        case skippedAnimatedSticker
        case skippedStickerUnsupported
        case skippedStickerConversion
        case skippedStickerInvalid
        case skippedStickerTimeout
        case skippedStickerRead
        case skippedDownloadRejected
        case skippedDownloadOutsideCache
        case skippedDownloadInvalidFile
        case skippedNativeEmoji
        case skippedEmpty
        case skippedDuplicate
        case skipped
        /// The send attempt ended without proof of either delivery or
        /// non-delivery. The item stays queued until a human decides.
        case deliveryUncertain

        var displayText: String {
            switch self {
            case .success: return L10n.text("confirmed")
            case .failure: return L10n.text("send_failed")
            case .timeout: return L10n.text("send_timed_out")
            case .deliveryUncertain: return L10n.text("delivery_unconfirmed_check_before_retry")
            case .skippedMedia: return L10n.text("skipped_media")
            case .skippedAnimatedSticker: return L10n.text("skipped_unsupported_animated_sticker")
            case .skippedStickerUnsupported: return L10n.text("sticker_unsupported_features")
            case .skippedStickerConversion: return L10n.text("sticker_conversion_failed")
            case .skippedStickerInvalid: return L10n.text("skipped_invalid_sticker")
            case .skippedStickerTimeout: return L10n.text("skipped_sticker_preparation_timed_out")
            case .skippedStickerRead: return L10n.text("skipped_could_not_read_sticker")
            case .skippedDownloadRejected: return L10n.text("skipped_tdlib_could_not_confirm_the_download")
            case .skippedDownloadOutsideCache: return L10n.text("skipped_file_outside_the_managed_cache")
            case .skippedDownloadInvalidFile: return L10n.text("skipped_invalid_downloaded_file")
            case .skippedNativeEmoji: return L10n.text("skipped_unsupported_native_max_emoji")
            case .skippedEmpty: return L10n.text("skipped_empty_text")
            case .skippedDuplicate: return L10n.text("skipped_duplicate")
            case .skipped: return L10n.text("skipped")
            }
        }
    }

    enum StickerFormat: String { case webp, webm, tgs, unknown
        init(mime: String) {
            switch mime {
            case "image/webp": self = .webp
            case "video/webm": self = .webm
            case "application/x-tgsticker": self = .tgs
            default: self = .unknown
            }
        }
    }
    enum StickerFailure: String {
        case unavailable, animated, invalid, limit, dimensions, timeout, read, unsupported, helperRejected, other
        init(error: Error) {
            guard let error = error as? AccountStickerError else { self = .other; return }
            switch error {
            case .converterUnavailable: self = .unavailable
            case .animatedWebP: self = .animated
            case .invalidImage: self = .invalid
            case .inputLimit: self = .limit
            case .dimensions: self = .dimensions
            case .timeout: self = .timeout
            case .fileRead: self = .read
            case .unsupportedFeatures: self = .unsupported
            case .conversionFailed: self = .helperRejected
            }
        }
    }
    enum StickerStep: String { case validation, download, conversion }

    /// Content-free record of a TDLib fatal error captured from
    /// `td_set_log_fatal_error_callback` right before TDLib aborts (for
    /// example on a failed binlog write). Only an allowlisted category, a
    /// sanitized source basename and a bounded line ever reach the journal;
    /// the callback message and full paths never do.
    struct TDLibFatal: Equatable, Hashable {
        enum Category: String, CaseIterable {
            case disk
            case io
            case permission
            case other

            var displayText: String { L10n.text("journal.tdlib.fatal.category.\(rawValue)") }
        }

        let category: Category
        /// Basename only, e.g. `Binlog.cpp`; nil when no location was parsed.
        let source: String?
        /// Bounded 1-based line; nil when absent or out of range.
        let line: Int?

        init(category: Category, source: String? = nil, line: Int? = nil) {
            self.category = category
            self.source = Self.sanitizedBasename(source)
            self.line = line.flatMap { (1...999_999).contains($0) ? $0 : nil }
        }

        /// Map the core's diagnostic onto the journal's allowlist.
        init(_ diagnostic: TDLibFatalDiagnostic) {
            self.init(category: Category(rawValue: diagnostic.category.rawValue) ?? .other,
                      source: diagnostic.source, line: diagnostic.line)
        }

        /// `tdlibFatal.<category>.<line|0>.<basename|_>`. The basename is last so
        /// its dots stay unambiguous; every part is re-validated on load.
        var code: String {
            "tdlibFatal.\(category.rawValue).\(line.map(String.init) ?? "0").\(source ?? "_")"
        }

        static func parse(codeValue: String) -> TDLibFatal? {
            let parts = codeValue.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let category = Category(rawValue: String(parts[0])) else { return nil }
            let lineToken = String(parts[1])
            let line: Int?
            if lineToken == "0" {
                line = nil
            } else if let number = Int(lineToken), lineToken == String(number),
                      (1...999_999).contains(number) {
                line = number
            } else {
                return nil
            }
            let sourceToken = String(parts[2])
            let source: String?
            if sourceToken == "_" {
                source = nil
            } else {
                guard let valid = sanitizedBasename(sourceToken) else { return nil }
                source = valid
            }
            return TDLibFatal(category: category, source: source, line: line)
        }

        var displayText: String {
            L10n.text("journal.tdlib.fatal", category.displayText,
                      source ?? "-", line.map(String.init) ?? "-")
        }

        private static func sanitizedBasename(_ raw: String?) -> String? {
            guard let value = raw, !value.isEmpty,
                  value.utf8.count <= TDLibFatalDiagnostic.maxSourceLength else { return nil }
            let allowed: (Character) -> Bool = { character in
                character.isASCII && (character.isLetter || character.isNumber
                    || character == "_" || character == "+" || character == "-" || character == ".")
            }
            guard value.allSatisfy(allowed), !value.contains(".."),
                  value.first != ".", value.last != "." else { return nil }
            guard Self.sourceExtensions.contains(where: { value.hasSuffix($0) }) else { return nil }
            return value
        }

        private static let sourceExtensions = [".cpp", ".hpp", ".cxx", ".cc", ".mm", ".h", ".c"]
    }

    /// Identifies the Swift → WebKit call even when JavaScript never starts.
    /// No NSError descriptions, userInfo, arbitrary domains or codes are stored.
    enum MAXSendOperation: String, CaseIterable {
        case text, caption, photo, video, videoNote, voice, file

        init(kind: MaxMediaKind) {
            switch kind {
            case .photo: self = .photo
            case .video: self = .video
            case .videoNote: self = .videoNote
            case .voice: self = .voice
            case .file: self = .file
            }
        }
    }

    enum MAXSendFailure: String, CaseIterable {
        case rejected, timeout, offline, network, cancelled
        case webkitProcessTerminated, webkitInvalidated, webkitJavaScriptException, webkit
        case other

        init(error: Error) {
            if error is MaxWeb.AccountSendError { self = .rejected; return }
            if error is CancellationError { self = .cancelled; return }
            let ns = error as NSError
            switch ns.domain {
            case NSURLErrorDomain:
                switch ns.code {
                case NSURLErrorTimedOut: self = .timeout
                case NSURLErrorNotConnectedToInternet: self = .offline
                case NSURLErrorCancelled: self = .cancelled
                default: self = .network
                }
            case WKError.errorDomain:
                switch WKError.Code(rawValue: ns.code) {
                case .webContentProcessTerminated: self = .webkitProcessTerminated
                case .webViewInvalidated: self = .webkitInvalidated
                case .javaScriptExceptionOccurred: self = .webkitJavaScriptException
                default: self = .webkit
                }
            default: self = .other
            }
        }
    }

    enum Event: Codable, Equatable, Hashable {
        case appAccountModeStart
        case startRequested
        /// `startSucceeded` is deliberately absent while any route is not
        /// proven open; this records the fixed waiting reason instead.
        case startWaiting(StartPending)
        case startSucceeded
        case startFailed(StartFailure)
        case stopped(StopReason)
        case shutdown
        case tgAuthChanged(TGAuth)
        case tgConnectionChanged(TGConnection)
        case maxStateChanged(MAXState)
        case maxMediaStage(RelayStage)
        case recovery(Recovery)
        case stickerDiagnostic(route: Route, format: StickerFormat, step: StickerStep, failure: StickerFailure)
        case routeSend(route: Route, direction: Direction, result: SendResult)
        case maxSendFailure(route: Route, operation: MAXSendOperation, failure: MAXSendFailure)
        /// Content-free TDLib fatal diagnostic written from the abort path.
        case tdlibFatal(TDLibFatal)
        /// Safe sink for anything unrecognised: never carries raw input.
        case unknown

        var displayText: String {
            switch self {
            case .appAccountModeStart: return L10n.text("telegram_account_mode_launched_with_the_bridge")
            case .startRequested: return L10n.text("bridge_start_requested")
            case .startWaiting(let reason): return L10n.text("start_waiting_1", reason.displayText)
            case .startSucceeded: return L10n.text("routes_opened")
            case .startFailed(let reason): return L10n.text("could_not_start_1", reason.displayText)
            case .stopped(let reason): return L10n.text("stopped_1", reason.displayText)
            case .shutdown: return L10n.text("application_shutting_down")
            case .tgAuthChanged(let state): return state.displayText
            case .tgConnectionChanged(let state): return state.displayText
            case .maxStateChanged(let state): return state.displayText
            case .maxMediaStage(let stage): return L10n.text("max_attachment_1", stage.title)
            case .recovery(let kind): return kind.displayText
            case .stickerDiagnostic(let route, let format, let step, let failure):
                return "\(route.label) · Telegram → MAX · \(format.rawValue) · \(step.rawValue) · \(failure.rawValue)"
            case .maxSendFailure(let route, let operation, let failure):
                return "\(route.label) · Telegram → MAX · \(operation.rawValue) · \(failure.rawValue)"
            case .routeSend(let route, let direction, let result):
                return L10n.text("journal.route.result", route.label, direction.title, result.displayText)
            case .tdlibFatal(let fatal): return fatal.displayText
            case .unknown: return L10n.text("unknown_event_details_hidden")
            }
        }

        private var code: String {
            switch self {
            case .appAccountModeStart: return "appAccountModeStart"
            case .startRequested: return "startRequested"
            case .startWaiting(let reason): return "startWaiting.\(reason.rawValue)"
            case .startSucceeded: return "startSucceeded"
            case .startFailed(let reason): return "startFailed.\(reason.rawValue)"
            case .stopped(let reason): return "stopped.\(reason.rawValue)"
            case .shutdown: return "shutdown"
            case .tgAuthChanged(let state): return "tgAuth.\(state.rawValue)"
            case .tgConnectionChanged(let state): return "tgConnection.\(state.rawValue)"
            case .maxStateChanged(let state): return "maxState.\(state.rawValue)"
            case .maxMediaStage(let stage): return "maxMediaStage.\(stage.rawValue)"
            case .recovery(let kind): return "recovery.\(kind.rawValue)"
            case .stickerDiagnostic(let route, let format, let step, let failure):
                return "stickerDiagnostic.\(route.rawValue).\(format.rawValue).\(step.rawValue).\(failure.rawValue)"
            case .maxSendFailure(let route, let operation, let failure):
                return "maxSendFailure.\(route.rawValue).\(operation.rawValue).\(failure.rawValue)"
            case .routeSend(let route, let direction, let result):
                return "routeSend.\(route.rawValue).\(direction.rawValue).\(result.rawValue)"
            case .tdlibFatal(let fatal): return fatal.code
            case .unknown: return "unknown"
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(code)
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            self = Self.parse(raw)
        }

        /// Strict allowlist parser: an unrecognised code becomes `.unknown`,
        /// so no foreign string can ever survive a load/reload cycle.
        static func parse(_ raw: String) -> Event {
            func suffix(_ prefix: String) -> String? {
                guard raw.hasPrefix(prefix) else { return nil }
                return String(raw.dropFirst(prefix.count))
            }
            if let value = suffix("startFailed.") {
                return .startFailed(StartFailure(rawValue: value) ?? .unknown)
            }
            if let value = suffix("startWaiting.") {
                return StartPending(rawValue: value).map(Event.startWaiting) ?? .unknown
            }
            if let value = suffix("stopped.") {
                return .stopped(StopReason(rawValue: value) ?? .unknown)
            }
            if let value = suffix("tgAuth.") {
                return .tgAuthChanged(TGAuth(rawValue: value) ?? .other)
            }
            if let value = suffix("tgConnection.") {
                return .tgConnectionChanged(TGConnection(rawValue: value) ?? .other)
            }
            if let value = suffix("maxState.") {
                return .maxStateChanged(MAXState(rawValue: value) ?? .unknown)
            }
            if let value = suffix("maxMediaStage.") {
                return RelayStage(rawValue: value).map(Event.maxMediaStage) ?? .unknown
            }
            if let value = suffix("recovery.") {
                return .recovery(Recovery(rawValue: value) ?? .blocked)
            }
            if let value = suffix("stickerDiagnostic.") {
                let parts = value.split(separator: ".", omittingEmptySubsequences: false)
                guard parts.count == 4, let route = Route(rawValue: String(parts[0])),
                      let format = StickerFormat(rawValue: String(parts[1])),
                      let step = StickerStep(rawValue: String(parts[2])),
                      let failure = StickerFailure(rawValue: String(parts[3])) else { return .unknown }
                return .stickerDiagnostic(route: route, format: format, step: step, failure: failure)
            }
            if let value = suffix("maxSendFailure.") {
                let parts = value.split(separator: ".", omittingEmptySubsequences: false)
                guard parts.count == 3, let route = Route(rawValue: String(parts[0])),
                      let operation = MAXSendOperation(rawValue: String(parts[1])),
                      let failure = MAXSendFailure(rawValue: String(parts[2])) else { return .unknown }
                return .maxSendFailure(route: route, operation: operation, failure: failure)
            }
            if let value = suffix("routeSend.") {
                let parts = value.split(separator: ".", omittingEmptySubsequences: false)
                if parts.count == 3,
                   let route = Route(rawValue: String(parts[0])),
                   let direction = Direction(rawValue: String(parts[1])) {
                    return .routeSend(route: route, direction: direction,
                                      result: SendResult(rawValue: String(parts[2])) ?? .failure)
                }
                return .unknown
            }
            if let value = suffix("tdlibFatal.") {
                return TDLibFatal.parse(codeValue: value).map(Event.tdlibFatal) ?? .unknown
            }
            switch raw {
            case "appAccountModeStart": return .appAccountModeStart
            case "startRequested": return .startRequested
            case "startSucceeded": return .startSucceeded
            case "shutdown": return .shutdown
            default: return .unknown
            }
        }
    }

    struct Entry: Identifiable, Codable, Equatable {
        let id: UUID
        let timestamp: Date
        let level: Level
        let event: Event

        init(id: UUID = UUID(), timestamp: Date = Date(), level: Level = .info, event: Event) {
            self.id = id
            self.timestamp = timestamp
            self.level = level
            self.event = event
        }
    }

    @Published private(set) var entries: [Entry] = []

    let fileURL: URL
    private let maxEvents: Int
    private let maxBytes: Int
    private let dedupeWindow: TimeInterval
    private(set) var lastError: Error?
    private var lastEvent: Event?
    private var lastEventAt: Date?

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }
    var url: URL { fileURL }

    /// Separate directory; never `events.jsonl` of the stable journal.
    static let directoryName = "account-two-routes"
    static let fileName = "journal.jsonl"

    static func defaultDirectoryURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("MessagingBridge", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
    }

    static func defaultFileURL() -> URL { defaultDirectoryURL().appendingPathComponent(fileName) }

    /// Fixed, owned export location. No user-supplied or arbitrary path is used,
    /// and there is no journal deletion API anywhere in this type.
    private var exportURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("journal-export.txt")
    }

    init(fileURL: URL? = nil, maxEvents: Int = 300, maxBytes: Int = 524_288,
         dedupeWindow: TimeInterval = 1.0, loadExisting: Bool = true) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
        self.maxEvents = max(1, maxEvents)
        self.maxBytes = max(256, maxBytes)
        self.dedupeWindow = max(0, dedupeWindow)
        if loadExisting { load() }
    }

    convenience init(url: URL, maxEvents: Int = 300, maxBytes: Int = 524_288) {
        self.init(fileURL: url, maxEvents: maxEvents, maxBytes: maxBytes)
    }

    convenience init(path: String, maxEvents: Int = 300, maxBytes: Int = 524_288) {
        self.init(fileURL: URL(fileURLWithPath: path), maxEvents: maxEvents, maxBytes: maxBytes)
    }

    // MARK: - Запись

    /// `force` bypasses the 1s dedupe window for lifecycle transitions that
    /// must each be visible (recovery attempt/success/failure/cancel).
    func record(_ event: Event, level: Level = .info, timestamp: Date = Date(), force: Bool = false) {
        if !force, let lastEvent, lastEvent == event, let lastEventAt,
           timestamp.timeIntervalSince(lastEventAt) >= 0,
           timestamp.timeIntervalSince(lastEventAt) < dedupeWindow {
            return // слияние подряд идущих одинаковых состояний, без спама
        }
        lastEvent = event
        lastEventAt = timestamp
        entries.append(Entry(timestamp: timestamp, level: level, event: event))
        trim()
        persist()
    }

    /// Re-read the bounded on-disk history into the view. Never deletes.
    func refresh() { load() }

    /// Sanitized, human-readable text built exclusively from allowlisted codes.
    func sanitizedText() -> String {
        entries.map { entry in
            let stamp = L10n.date(entry.timestamp)
            return "\(stamp) [\(entry.level.title)] \(entry.event.displayText)"
        }.joined(separator: "\n")
    }

    /// Export to a fixed owned path with private permissions. Returns nil when
    /// the storage is unwritable; a failure never affects the relay.
    @discardableResult
    func export() -> URL? {
        let target = exportURL
        do {
            let dir = target.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let text = sanitizedText()
            try text.write(to: target, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            lastError = nil
            return target
        } catch {
            lastError = error
            return nil
        }
    }

    // MARK: - Ограниченное хранилище (тот же безопасный паттерн, что и EventLog)

    private func trim() {
        if entries.count > maxEvents { entries.removeFirst(entries.count - maxEvents) }
        var encoded = encodeEntries(entries)
        while encoded.count > maxBytes && entries.count > 1 {
            entries.removeFirst()
            encoded = encodeEntries(entries)
        }
    }

    private func encodeEntries(_ entries: [Entry]) -> Data {
        let lines = entries.compactMap { entry -> String? in
            guard let data = try? JSONEncoder().encode(entry),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return text
        }
        let joined = lines.joined(separator: "\n")
        return Data((joined + (joined.isEmpty ? "" : "\n")).utf8)
    }

    private func persist() {
        do { try write() } catch { lastError = error }
    }

    private func write() throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try encodeEntries(entries).write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        lastError = nil
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        var decoded: [Entry] = []
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
            let data: Data
            if fileSize <= maxBytes {
                data = try Data(contentsOf: fileURL)
            } else {
                let handle = try FileHandle(forReadingFrom: fileURL)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(max(0, fileSize - maxBytes)))
                data = handle.readDataToEndOfFile()
            }
            let decoder = JSONDecoder()
            if let array = try? decoder.decode([Entry].self, from: data) {
                decoded = array
            } else {
                let text = String(data: data, encoding: .utf8) ?? ""
                for line in text.split(whereSeparator: \.isNewline) {
                    if let lineData = String(line).data(using: .utf8),
                       let entry = try? decoder.decode(Entry.self, from: lineData) {
                        decoded.append(entry)
                    }
                }
            }
            lastError = nil
        } catch {
            lastError = error
        }
        entries = decoded
        trim()
        if let last = entries.last {
            lastEvent = last.event
            lastEventAt = last.timestamp
        } else {
            lastEvent = nil
            lastEventAt = nil
        }
    }

    // MARK: - Fatal error record (TDLib abort path)

    /// Create the journal directory once, before TDLib can abort. The abort
    /// handler itself only opens/appends/closes and performs no setup work.
    nonisolated static func prepareFatalAppend(to fileURL: URL) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }

    /// Append one content-free entry straight to the JSONL file from an
    /// arbitrary thread inside TDLib's abort path. The in-memory journal (and
    /// its persistence) is not touched; the next `load()` reads the line back
    /// as a normal `.tdlibFatal` entry. A dedicated try-lock and a single
    /// `O_APPEND` write keep this independent of the journal's state, skip on
    /// contention and never block the abort.
    nonisolated static func appendFatal(_ diagnostic: TDLibFatalDiagnostic, to fileURL: URL) {
        let entry = Entry(level: .error, event: .tdlibFatal(TDLibFatal(diagnostic)))
        guard let data = try? JSONEncoder().encode(entry) else { return }
        FatalJournalAppend.append(data, to: fileURL.path)
    }
}

/// Minimal lock-free-of-journal writer for the fatal path. Its own try-lock is
/// unrelated to any state another thread may hold, so contention means "skip
/// this record", never "wait".
private enum FatalJournalAppend {
    private static let lock: UnsafeMutablePointer<os_unfair_lock> = {
        let pointer = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        pointer.initialize(to: os_unfair_lock())
        return pointer
    }()

    static func append(_ data: Data, to path: String) {
        guard os_unfair_lock_trylock(lock) else { return }
        defer { os_unfair_lock_unlock(lock) }
        let descriptor = path.withCString { open($0, O_WRONLY | O_APPEND | O_CREAT, 0o600) }
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        var payload = data
        payload.append(0x0A)
        payload.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, base.advanced(by: offset), buffer.count - offset)
                guard written > 0 else { return }
                offset += written
            }
        }
    }

}
