import SwiftUI
import AppKit
import Security
import TelegramAccountCore

// Keep the existing keys so saved pair IDs and order survive the upgrade.
enum AccountTwoRoutes {
    static let pairsKey = "messaging-bridge.experimental-account-two-routes.pairs"
    static let modeKey = "messaging-bridge.operation-mode"

    enum Mode: String {
        case bot
        case account

        var title: String {
            switch self {
            case .bot: return L10n.text("telegram_bot")
            case .account: return L10n.text("telegram_account")
            }
        }
    }

    static func currentMode(defaults: UserDefaults = .standard) -> Mode {
        guard let saved = defaults.object(forKey: modeKey) else { return .account }
        // Keep the historical fallback for an unrecognised stored value.
        return (saved as? String).flatMap(Mode.init(rawValue:)) ?? .bot
    }

    static func setMode(_ mode: Mode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: modeKey)
    }

    static let standaloneBundleID = AccountSessionV2.standaloneBundleID

    static func standaloneIsRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == standaloneBundleID }
    }
}

struct AccountPair: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var maxID: String
    var tgID: String
    var maxTitle: String?
    var tgTitle: String?
    var title: String { "\(maxTitle ?? maxID) ↔ \(tgTitle ?? tgID)" }

    static func validate(_ pairs: [AccountPair]) -> Bool {
        Set(pairs.map(\.id)).count == pairs.count &&
            Set(pairs.map(\.maxID)).count == pairs.count &&
            Set(pairs.map(\.tgID)).count == pairs.count &&
            pairs.allSatisfy { isValid(maxID: $0.maxID, tgID: $0.tgID) }
    }

    static func isValid(maxID: String, tgID: String) -> Bool {
        MaxWeb.validatedAccountChatID(maxID) &&
            Int64(tgID).map { $0 != 0 && String($0) == tgID } == true
    }
}

/// Общий ключ для существующего каталога TDLib v2.
enum AccountKeychain {
    static let service = AccountSessionV2.keychainService
    static let account = AccountSessionV2.keychainAccount

    static func loadOrCreate() throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess {
            guard let data = item as? Data, data.count == 32 else {
                throw AccountError.session(L10n.text("the_database_key_has_an_invalid_format"))
            }
            return data
        }
        guard status == errSecItemNotFound else {
            throw AccountError.session(L10n.text("keychain_is_unavailable"))
        }
        guard !AccountSessionV2.databaseExists else {
            throw AccountError.session(L10n.text("the_existing_v2_database_has_no_key"))
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == 0 else {
            throw AccountError.session(L10n.text("could_not_generate_the_key"))
        }
        let key = Data(bytes)
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw AccountError.session(L10n.text("could_not_save_the_database_key"))
        }
        return key
    }
}

enum AccountError: Error {
    case session(String)
}

// MARK: - Per-route ordered queues

private enum StickerStage {
    case filter, parse, validation, download, conversion, send

    var title: String {
        switch self {
        case .filter: return L10n.text("filter")
        case .parse: return L10n.text("parsing")
        case .validation: return L10n.text("validation")
        case .download: return L10n.text("download")
        case .conversion: return L10n.text("conversion")
        case .send: return L10n.text("send")
        }
    }
}

private func stickerStatus(_ format: BridgeMedia.StickerFormat, _ stage: StickerStage) -> String {
    "Telegram → MAX · \(format.rawValue) · \(stage.title)"
}

private enum AccountToMAX {
    case text(String)
    case media(BridgeMedia, caption: String, hasText: Bool)
}

private enum AccountToTelegram {
    case text(String)
    case media(reference: [String: String], messageID: String, caption: String)
}

@MainActor
private final class AccountRouteState {
    var toMAX: [AccountToMAX] = []
    var toTG: [AccountToTelegram] = []
    var seenMAX = Set<String>()
    var toMAXFailed = false
    var toTGFailed = false
    /// The head of `toMAX` was handed to WebKit but its outcome is unknown.
    /// It is retained and never sent again automatically; a human must decide.
    var toMAXHeld = false
    /// The item currently awaiting a MAX/WebKit result. `invalidateRun`
    /// re-queues it as held during an automatic reconnect so a terminated
    /// WebKit call cannot silently lose the message.
    var maxInFlight: AccountToMAX?
    var maxTask: Task<Void, Never>?
    var tgTask: Task<Void, Never>?

    init(seenMAX: Set<String> = []) {
        self.seenMAX = seenMAX
    }
}

/// Why `startSucceeded` is still withheld. A missing readiness provider (unit
/// tests, non-WebKit transports) means "ready"; production wires the real
/// MAX page/socket/group probe.
enum AccountRouteReadiness: Equatable {
    case ready
    case waiting(AccountTwoRoutesJournal.StartPending)
    case failed
}

private struct AccountRouteReadinessTimeout: Error {}

/// Bounded single-flight policy for account-only recovery after a transient
/// MAX transport loss. Delays are short in tests (injected) and capped in
/// production; no attempt counter, ID, text or error is ever journaled.
struct AccountRecoveryPolicy {
    var maxAttempts: Int = 4
    var baseDelay: TimeInterval = 0.5
    var maxDelay: TimeInterval = 8

    func delay(forAttempt attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return 0 }
        let exponent = Double(min(max(attempt - 1, 0), 16))
        return min(maxDelay, baseDelay * pow(2, exponent))
    }
}

/// Bounded auto-resume after any automatic MAX stop (auth loss, transport
/// disconnect, navigation reset). Unlike free retries, the budget is consumed
/// only per confirmed authenticated `ready`, never per event: while MAX is
/// not ready the desire simply waits and does not burn attempts.
struct MAXResumePolicy {
    var maxAttempts: Int = 3
    /// The first attempt already waits this long; later attempts back off.
    var baseDelay: TimeInterval = 10
    var maxDelay: TimeInterval = 60

    func delay(forAttempt attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return 0 }
        let exponent = Double(min(max(attempt - 1, 0), 16))
        return min(maxDelay, baseDelay * pow(2, exponent))
    }
}

/// Bounded readiness watchdog for an automatic MAX stop. `relay.js` only
/// reports an authenticated `ready` when the MAX page itself reopens its
/// inbound WebSocket; if the page's JS world died with the socket the page
/// never reconnects on its own and the armed resume waits forever. When a
/// pending work intent and a ready Telegram session exist but no new `ready`
/// arrives within `readyTimeout`, the page is reloaded through the same
/// bounded recovery used for a WebKit process crash. It never reloads on a
/// live `ready`, after a manual stop, in a diagnostic launch or after the
/// budget is exhausted, and it never duplicates a reload.
struct MAXPageWatchdogPolicy {
    /// How long a pending resume may wait for a fresh authenticated `ready`
    /// before the MAX page's JS world is considered dead.
    var readyTimeout: TimeInterval = 45
    /// Hard cap inside `window`; afterwards the bridge refuses and becomes
    /// visibly blocked instead of reloading forever.
    var maxReloads: Int = 3
    var window: TimeInterval = 30 * 60
}

/// Answer to one watchdog reload request. `busy` means another bounded page
/// recovery already owns the page and will reload it; `unavailable` means no
/// automatic reload is possible at all (budget exhausted, sign-in rejected,
/// diagnostic launch), so the watchdog must stop instead of looping.
enum MAXPageRecoveryOutcome {
    case scheduled
    case busy
    case unavailable
}

/// Полностью отдельный от Bot API мост. Один `BridgeSession` = один приёмник
/// TDLib и отдельные очереди для каждой пары.
@MainActor
final class AccountTwoRouteBridge: ObservableObject {
    private let defaults: UserDefaults
    private let max: MaxWeb
    /// Separate, content-free durable journal. Never the stable `EventLog`.
    let journal: AccountTwoRoutesJournal
    var standaloneIsRunning = AccountTwoRoutes.standaloneIsRunning
    var maxReadyProvider: () -> Bool = { false }
    /// Proves that every MAX route is genuinely open: page committed, the
    /// account socket authenticated for this run and the selected group known
    /// to the relay. `nil` keeps the lightweight synthetic/test path. Set by
    /// `Model` only when it owns a real `MaxWeb`.
    var maxRouteReadinessProvider: (([String], UUID) async -> AccountRouteReadiness)?
    /// Bounded wait before a start is reported as failed instead of success.
    /// Tests shorten both values.
    var routeReadinessTimeout: TimeInterval = 15
    var routeReadinessPollInterval: TimeInterval = 0.2

    private(set) var enabled: Bool
    @Published private(set) var pairs: [AccountPair] = []

    /// Runtime mode switch: the account engine always exists, but its policy
    /// gate follows the selected mode. No transport/session teardown.
    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        if !enabled { cancelRecovery(); clearMAXRecovery(); wantsRunning = false }
    }
    @Published private(set) var running = false
    @Published private(set) var transitioning = false
    @Published var status = L10n.text("the_telegram_account_bridge_is_stopped_start")
    @Published private(set) var routeStatus: [String] = []
    @Published private(set) var skipped: [Int] = []
    @Published private(set) var sent: [Int] = []
    @Published private(set) var groups: [BridgeChat] = []
    /// Per route: its first Telegram→MAX item was attempted but delivery could
    /// not be proven. The UI offers only explicit manual outcomes.
    @Published private(set) var deliveryUncertain: [Bool] = []
    @Published private var bridgeFailed = false
    private enum GroupService: CaseIterable { case max, telegram }
    @Published private var groupStates: [GroupService: GroupLoadState] = [:]
    private var groupFlights: [GroupService: (id: UUID, task: Task<Void, Never>)] = [:]
    var groupDiagnosticsEnabled = ProcessInfo.processInfo.arguments.contains("--diagnose-account-groups")
    @Published private var groupDiagnostics: [GroupService: String] = [:]
    var groupDiagnosticLines: String {
        GroupService.allCases.compactMap { groupDiagnostics[$0] }.joined(separator: "\n")
    }
    var localizedGroupDiagnostics: String {
        groupDiagnosticLines.split(separator: "\n").map { line in
            line.split(separator: " ").map { field in
                let parts = field.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { return String(field) }
                let key = L10n.text("groups.diagnostic.\(parts[0])")
                let value = parts[0] == "outcome"
                    ? L10n.text("groups.outcome.\(parts[1])") : String(parts[1])
                return "\(key): \(value)"
            }.joined(separator: " · ")
        }.joined(separator: "\n")
    }

    @Published private var pendingGroupStart: UUID?
    @Published private var restartPending = false
    private var hasStartedForIntent = false
    private var shuttingDown = false
    @Published private(set) var telegramStatus = ""

    static let autoStartOnLaunchKey = "messaging-bridge.account.start-on-launch"
    @Published private(set) var autoStartOnLaunch: Bool
    private enum LaunchStart: Equatable {
        case idle, waiting, starting, succeeded, cancelled
        case failed(String)
    }
    @Published private var launchStart: LaunchStart = .idle
    private var handledLaunch = false

    var launchStartStatus: String {
        if !autoStartOnLaunch { return L10n.text("bridge_autostart_is_off") }
        switch launchStart {
        case .idle: return L10n.text("bridge_autostart_will_take_effect_the_next")
        case .waiting: return L10n.text("bridge_autostart_is_waiting_for_connections", unmetStartPrerequisite ?? "").trimmingCharacters(in: .whitespaces)
        case .starting: return L10n.text("bridge_autostart_is_checking_groups_and_opening")
        case .succeeded: return L10n.text("the_bridge_started_automatically")
        case .cancelled: return L10n.text("bridge_autostart_was_cancelled_until_the_next")
        case .failed(let reason): return L10n.text("bridge_autostart", reason)
        }
    }

    var launchStartPending: Bool { launchStart == .waiting || launchStart == .starting }

    func setAutoStartOnLaunch(_ on: Bool) {
        autoStartOnLaunch = on
        defaults.set(on, forKey: Self.autoStartOnLaunchKey)
        if !on, launchStartPending { stopByUser() }
    }

    func cancelLaunchStart() {
        if launchStartPending || (!handledLaunch && autoStartOnLaunch && launchStart == .idle) {
            launchStart = .cancelled
        }
    }

    private func scheduleLaunchStartIfReady() {
        guard launchStart == .waiting, !shuttingDown, !wantsRunning,
              unmetStartPrerequisite == nil, session != nil else { return }
        launchStart = .starting
        Task { @MainActor [weak self] in
            guard let self, launchStart == .starting else { return }
            await start(fromRecovery: false, fromLaunch: true)
            guard launchStart == .starting else { return }
            launchStart = running ? .succeeded : .failed(status)
        }
    }

    var phase: BridgePhase {
        if running { return maxReadyProvider() && telegramConnected ? .running : .waiting }
        if wantsRunning {
            if recoveryAttempt > 0 || recoveryTask != nil || maxResumeTask != nil { return .recovering }
            return .waiting
        }
        if transitioning || launchStartPending { return .waiting }
        return bridgeFailed ? .error : .stopped
    }

    var activePairIDs: Set<UUID> {
        guard phase == .running else { return [] }
        return Set(zip(pairs, states).compactMap { pair, state in
            state.toMAXFailed || state.toTGFailed || state.toMAXHeld ? nil : pair.id
        })
    }

    var canStop: Bool { running || wantsRunning || launchStartPending || restartPending }
    var isStarting: Bool {
        pendingGroupStart != nil || (transitioning && run != nil) || launchStart == .starting || restartPending
    }

    var canRestart: Bool {
        (running || wantsRunning) && !restartPending && !transitioning &&
            pendingGroupStart == nil && unmetStartPrerequisite == nil
    }

    var menuPhaseTitle: String {
        if restartPending { return L10n.text("restarting_the_bridge") }
        if phase != .waiting { return phase.title }
        if launchStart == .waiting { return L10n.text("waiting_for_bridge_autostart") }
        if running || hasStartedForIntent { return L10n.text("the_bridge_is_waiting_for_connections") }
        if pendingGroupStart != nil { return L10n.text("the_bridge_is_checking_groups") }
        if wantsRunning || launchStart == .starting { return L10n.text("starting_the_bridge") }
        if transitioning { return L10n.text("stopping_the_bridge") }
        return phase.title
    }

    var telegramConnected: Bool {
        authStep == "ready" && AccountTwoRoutesJournal.TGConnection.from(title: connection) == .ready
    }

    var telegramConnectionState: ServiceConnection {
        guard libraryLoaded else { return libraryLoadFailed || standaloneRunning ? .error : .disconnected }
        if telegramConnected { return .connected }
        if pendingAuth != nil || submittingParameters { return .connecting }
        switch authStep {
        case "waitTdlibParameters", "waitPhoneNumber", "waitEmailAddress", "waitEmailCode",
             "waitCode", "waitPassword", "waitRegistration", "waitOtherDeviceConfirmation", "waitPremiumPurchase":
            return .authenticationRequired
        case "ready":
            switch AccountTwoRoutesJournal.TGConnection.from(title: connection) {
            case .connecting, .updating: return .connecting
            case .waitingForNetwork, .other, .ready: return .disconnected
            }
        case "closing", "closed", "loggingOut": return .disconnected
        default: return .connecting
        }
    }

    var telegramConnectionTitle: String { telegramConnectionState.title }

    var maxAvailability: GroupAvailability { groupAvailability(.max, count: maxGroups.count) }
    var telegramAvailability: GroupAvailability { groupAvailability(.telegram, count: groups.count) }

    private func groupAvailability(_ service: GroupService, count: Int) -> GroupAvailability {
        let state = groupStates[service] ?? .waiting
        if case .loaded = state { return .init(count: count, state: state) }
        return .init(count: nil, state: state)
    }

    @Published var authStep = "waitTdlibParameters"
    @Published var pendingAuth: String?
    @Published var connection = "—"
    @Published var safeLines: [String] = []
    @Published var libraryLoaded = false
    @Published private var libraryLoadFailed = false
    @Published var standaloneRunning = false
    @Published var apiIDText = ""
    @Published var apiHashText = ""
    @Published var inputText = ""

    struct TelegramCredentials: Codable {
        let apiID: Int
        let apiHash: String
    }

    @Published var rememberCredentials = false
    @Published private(set) var savedCredentials: RememberedCredential<TelegramCredentials>
    @Published private(set) var submittingParameters = false
    private var credentialsToSave: TelegramCredentials?
    private var attemptedRestore = false

    // Test seam: root tests inject a synthetic BridgeSession instead of dlopen.
    var sessionFactory: ((@escaping (BridgeEvent) -> Void) -> BridgeSession)?
    var stickerToolsBundle = Bundle.main
    /// Тестовый шов: подменяет отправку параметров, чтобы синтетические тесты
    /// не трогали реальные Keychain и каталог сессии TDLib.
    var parameterApplier: ((Int, String) -> Void)?

    static let cacheQuotas = [128, 512, 1024]
    static let cacheTTLDays = [1, 7, 30]
    private static let cacheQuotaKey = "messaging-bridge.account-media.quota"
    private static let cacheTTLKey = "messaging-bridge.account-media.ttl"
    @Published private(set) var cacheQuota: Int
    @Published private(set) var cacheTTLDays: Int
    @Published private(set) var cacheUsage: Int?
    @Published private(set) var cacheStatus = ""
    @Published private(set) var cacheMaintaining = false
    private var mediaCache: ManagedMediaCache?

    var cacheLocation: URL { ManagedMediaCache.defaultRoot }

    private func prepareMediaCache() throws -> ManagedMediaCache {
        if let mediaCache { return mediaCache }
        let cache = try ManagedMediaCache(quota: cacheQuota * ManagedMediaCache.mib, ttl: cacheTTLDays * 86400)
        mediaCache = cache
        return cache
    }

    func refreshCacheUsage() {
        do {
            cacheUsage = try prepareMediaCache().usage()
        } catch {
            cacheUsage = nil
            cacheStatus = L10n.text("the_cache_is_unavailable")
        }
    }

    func setCachePolicy(quota: Int, ttl: Int) async {
        guard Self.cacheQuotas.contains(quota), Self.cacheTTLDays.contains(ttl), !cacheMaintaining else { return }
        cacheQuota = quota
        cacheTTLDays = ttl
        defaults.set(quota, forKey: Self.cacheQuotaKey)
        defaults.set(ttl, forKey: Self.cacheTTLKey)
        await maintainCache(clear: false)
    }

    func maintainCache(clear: Bool) async {
        guard !cacheMaintaining else { return }
        cacheMaintaining = true
        defer { cacheMaintaining = false; refreshCacheUsage() }
        do {
            let cache = try prepareMediaCache()
            try cache.configure(quota: cacheQuota * ManagedMediaCache.mib, ttl: cacheTTLDays * 86400)
            if clear { try cache.clearLocal() }
            let finished: Bool
            if let session, authStep == "ready" {
                finished = await session.maintainMediaCache(clear: clear)
            } else {
                finished = session == nil
            }
            if !finished {
                cacheStatus = L10n.text("tdlib_is_using_some_files_refresh_the")
            } else if clear {
                cacheStatus = try cache.usage() == 0 ? L10n.text("cache_cleared") : L10n.text("attachments_in_use_will_be_removed_after")
            } else {
                cacheStatus = ""
            }
        } catch {
            cacheStatus = L10n.text("could_not_maintain_the_cache")
        }
    }

    private var session: BridgeSession?
    private var sessionID: UUID?
    private var states: [AccountRouteState] = []
    private var run: UUID?
    /// Only a return to a previously seen state counts as recovery, not a
    /// first-time successful login/connection.
    private var hadReadyAuth = false
    private var hadReadyConnection = false
    private var hadMAXConnection = false
    /// Last MAX state written to the journal. `relay.js` repeats the same
    /// `disconnected` state on every failed reconnect (~36 s apart), so only a
    /// real state change is recorded instead of identical back-to-back lines.
    private var lastNotedMAXState: AccountTwoRoutesJournal.MAXState?

    // MARK: - Account-only recovery (in-memory intent only)

    /// The current run's intent, separate from the opt-in launch preference.
    /// A transient MAX disconnect tears down the run but keeps this
    /// intent so a later authenticated `ready` can re-arm the routes.
    @Published private(set) var wantsRunning = false
    /// Injectable in tests; production defaults are bounded.
    var recoveryPolicy = AccountRecoveryPolicy()
    @Published private(set) var recoveryAttempt = 0
    private var recoveryGeneration = 0
    private var recoveryTask: Task<Void, Never>?

    /// Bounded resume after an automatic MAX stop (`.maxAuthLost`,
    /// `.maxDisconnected`, `.maxNavigationReset`). It is a separate desire from
    /// `wantsRunning`: the stop is real, but a bridge that was meant to run may
    /// reopen itself once MAX proves a new authenticated session. A manual stop
    /// always drops this, and repeats are capped.
    var maxResumePolicy = MAXResumePolicy()
    private(set) var maxResumePending = false
    private(set) var maxResumeAttempts = 0
    private var maxResumeGeneration = 0
    private var maxResumeTask: Task<Void, Never>?

    // MARK: - MAX page readiness watchdog (automatic-stop continuation)

    /// Injected by tests; production keeps the bounded defaults.
    var maxPageWatchdogPolicy = MAXPageWatchdogPolicy()
    /// Production wires this to `Model`'s bounded page-reload scheduler (the
    /// same one a WebKit process crash uses). A non-`scheduled` answer never
    /// spends reload budget or duplicates the request.
    var maxPageRecoveryRequest: (() -> MAXPageRecoveryOutcome)?
    /// Only an automatic MAX stop may arm the watchdog; a manual stop and a
    /// MAX auth rejection must never reload the page behind the user.
    private var maxPageWatchdogEligible = false
    private var maxPageWatchdogTask: Task<Void, Never>?
    private var maxPageWatchdogGeneration = 0
    /// Sliding window of watchdog reloads; never journaled, only bounded.
    private var maxPageReloadTimes: [Date] = []
    private(set) var maxPageRecoveryBlocked = false
    var maxPageWatchdogActive: Bool { maxPageWatchdogTask != nil }
    var maxPageWatchdogReloads: Int { maxPageReloadTimes.count }

    init(defaults: UserDefaults, max: MaxWeb, enabled: Bool, journal: AccountTwoRoutesJournal? = nil,
         secretStore: SecretStore? = nil) {
        self.defaults = defaults
        self.max = max
        self.enabled = enabled
        self.autoStartOnLaunch = defaults.bool(forKey: Self.autoStartOnLaunchKey)
        let savedQuota = defaults.integer(forKey: Self.cacheQuotaKey)
        let savedTTL = defaults.integer(forKey: Self.cacheTTLKey)
        self.cacheQuota = Self.cacheQuotas.contains(savedQuota) ? savedQuota : ManagedMediaCache.defaultQuota / ManagedMediaCache.mib
        self.cacheTTLDays = Self.cacheTTLDays.contains(savedTTL) ? savedTTL : ManagedMediaCache.defaultTTL / 86400
        self.savedCredentials = .init(store: secretStore, account: "telegram-account-api")
        self.journal = journal ?? AccountTwoRoutesJournal(loadExisting: enabled)
        loadPairs()
        if enabled {
            refreshStandalone()
            note(.appAccountModeStart)
        }
    }

    /// All journal writes go through here. Disabled (stable Bot API) mode never
    /// records anything, and a storage failure is already swallowed by the journal.
    private func note(_ event: AccountTwoRoutesJournal.Event,
                      level: AccountTwoRoutesJournal.Level = .info,
                      force: Bool = false) {
        guard enabled else { return }
        journal.record(event, level: level, force: force)
    }

    private static func route(_ index: Int) -> AccountTwoRoutesJournal.Route {
        AccountTwoRoutesJournal.Route(position: index + 1)
    }

    // MARK: - Санитизированные строки (тексты сообщений сюда не попадают)

    private func appendSafe(_ line: String) {
        safeLines.append(line)
        if safeLines.count > 80 { safeLines.removeFirst(safeLines.count - 80) }
    }

    var authPrompt: String {
        switch authStep {
        case "waitTdlibParameters": return L10n.text("get_your_api_id_and_api_hash")
        case "waitPhoneNumber": return L10n.text("enter_a_phone_number_and_click_send")
        case "waitEmailAddress": return L10n.text("telegram_requested_an_email_address")
        case "waitEmailCode": return L10n.text("enter_the_code_from_the_telegram_email")
        case "waitCode": return L10n.text("enter_the_code_from_telegram")
        case "waitPassword": return L10n.text("enter_your_two_step_verification_password")
        case "ready": return L10n.text("signed_in")
        case "waitPremiumPurchase": return L10n.text("auth_premium_required")
        case "waitOtherDeviceConfirmation": return L10n.text("auth_other_device")
        case "waitRegistration": return L10n.text("auth_registration")
        case "closing", "closed", "loggingOut": return ServiceConnection.disconnected.title
        default: return L10n.text("auth_unknown_step")
        }
    }

    var inputPlaceholder: String {
        switch authStep {
        case "waitPhoneNumber": return L10n.text("country_code_and_number_without_spaces")
        case "waitEmailAddress": return L10n.text("email_address")
        case "waitEmailCode": return L10n.text("email_code")
        case "waitCode": return L10n.text("telegram_code")
        case "waitPassword": return L10n.text("two_step_verification_password")
        default: return ""
        }
    }

    var canApplyParameters: Bool {
        libraryLoaded && pendingAuth == nil && !submittingParameters && authStep == "waitTdlibParameters"
    }

    var canSubmitInput: Bool {
        libraryLoaded && pendingAuth == nil && !inputText.isEmpty && !inputPlaceholder.isEmpty
    }

    var canEditPairs: Bool { enabled && !running && !transitioning && pendingGroupStart == nil }
    var canRefreshMAXGroups: Bool { maxReadyProvider() && !running && !transitioning }
    var canRefreshTelegramGroups: Bool { telegramConnected && !running && !transitioning }

    @Published private(set) var maxGroups: [Group] = []

    func canSavePair(id: UUID?, maxID: String, tgID: String) -> Bool {
        guard canEditPairs, id == nil || pairs.contains(where: { $0.id == id }),
              maxGroups.contains(where: { $0.id == maxID }),
              groups.contains(where: { $0.id == tgID }),
              !pairs.contains(where: { $0.id != id && ($0.maxID == maxID || $0.tgID == tgID) })
        else { return false }
        return AccountPair.isValid(maxID: maxID, tgID: tgID)
    }

    var canStart: Bool { startBlockedReason == nil }

    var startBlockedReason: String? {
        if running || transitioning || pendingGroupStart != nil { return L10n.text("routes_are_changing_or_already_open") }
        return unmetStartPrerequisite
    }

    private var unmetStartPrerequisite: String? {
        if !enabled { return L10n.text("select_telegram_account_mode_and_restart_the") }
        if !libraryLoaded { return L10n.text("tdlib_has_yet_to_load_from_the") }
        if authStep != "ready" { return L10n.text("sign_in_to_your_telegram_account_first") }
        if !telegramConnected { return L10n.text("wait_for_telegram_to_connect") }
        if pairs.isEmpty { return L10n.text("add_at_least_one_max_telegram_pair") }
        if !maxReadyProvider() { return L10n.text("max_is_disconnected_sign_in_to_max") }
        if standaloneRunning { return L10n.text("close_the_separate_telegram_account_app_first") }
        return nil
    }

    // MARK: - Подключение аккаунта

    func refreshStandalone() {
        standaloneRunning = standaloneIsRunning()
    }

    func initialize() { initialize(restoring: nil) }

    /// Route TDLib's fatal-error callback into the content-free account
    /// journal. Must run before the transport is created (which registers the
    /// callback); the sink appends from the abort thread, never the main one.
    private func installFatalRecorder() {
        let url = journal.fileURL
        AccountTwoRoutesJournal.prepareFatalAppend(to: url)
        TDLibFatalErrorReporting.install { diagnostic in
            AccountTwoRoutesJournal.appendFatal(diagnostic, to: url)
        }
    }

    private func initialize(restoring credentials: TelegramCredentials?) {
        guard enabled, session == nil else { return }
        installFatalRecorder()
        refreshStandalone()
        guard !standaloneRunning else {
            telegramStatus = L10n.text("the_separate_telegram_account_app_is_open")
                .trimmingCharacters(in: .whitespaces)
            appendSafe(L10n.text("connection_blocked_the_separate_app_is_open"))
            return
        }
        do {
            let id = UUID()
            let handleEvent: (BridgeEvent) -> Void = { [weak self] event in
                DispatchQueue.main.async {
                    guard let self, self.sessionID == id else { return }
                    self.handle(event)
                }
            }
            let made: BridgeSession
            if let sessionFactory {
                made = sessionFactory(handleEvent)
            } else {
                made = try BridgeSession(bundle: .main, mediaCache: prepareMediaCache(), onEvent: handleEvent)
            }
            sessionID = id
            session = made
            made.start()
            libraryLoadFailed = false
            libraryLoaded = true
            telegramStatus = L10n.text("tdlib_loaded_from_the_app_bundle_enter")
            appendSafe(L10n.text("tdlib_loaded_from_the_app_bundle"))
            restoreParametersIfNeeded(credentials)
        } catch {
            libraryLoadFailed = true
            telegramStatus = L10n.text("could_not_prepare_the_media_cache_or")
            appendSafe(L10n.text("could_not_load_tdlib_details_hidden"))
        }
    }

    func restoreTelegramOnLaunch() {
        guard enabled, !handledLaunch else { return }
        handledLaunch = true
        let wantsLaunchStart = autoStartOnLaunch && launchStart == .idle
        let restored = savedCredentials.restore()
        if wantsLaunchStart {
            if pairs.isEmpty {
                launchStart = .failed(L10n.text("add_and_save_at_least_one_valid"))
            } else if restored == nil {
                launchStart = .failed(L10n.text("saved_telegram_credentials_are_unavailable_connect_the"))
            } else {
                launchStart = .waiting
            }
        }
        guard let credentials = restored else { return }
        rememberCredentials = true
        initialize(restoring: credentials)
        if launchStart == .waiting && !libraryLoaded {
            launchStart = .failed(telegramStatus)
        }
        scheduleLaunchStartIfReady()
    }

    func applyCredentials() {
        guard canApplyParameters, let credentials = takeCredentialInput() else { return }
        sendParameters(credentials, remember: rememberCredentials)
    }

    @discardableResult
    func saveCredentialsForNextLaunch() -> Bool {
        guard authStep == "ready", let credentials = takeCredentialInput() else { return false }
        let saved = savedCredentials.save(credentials)
        if saved { rememberCredentials = true }
        return saved
    }

    func forgetCredentials() {
        guard !submittingParameters, savedCredentials.forget() else { return }
        if launchStartPending { stopByUser() }
        rememberCredentials = false
        apiIDText = ""
        apiHashText = ""
    }

    private func takeCredentialInput() -> TelegramCredentials? {
        let hash = apiHashText.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { apiIDText = ""; apiHashText = "" }
        guard let id = Int(apiIDText.trimmingCharacters(in: .whitespacesAndNewlines)),
              id > 0, id <= Int32.max, !hash.isEmpty else {
            telegramStatus = L10n.text("enter_a_positive_api_id_int32_and")
            return nil
        }
        return TelegramCredentials(apiID: id, apiHash: hash)
    }

    private func restoreParametersIfNeeded(_ stored: TelegramCredentials? = nil) {
        guard canApplyParameters, !attemptedRestore else { return }
        attemptedRestore = true
        guard let credentials = stored ?? savedCredentials.restore() else { return }
        rememberCredentials = true
        sendParameters(credentials, remember: false)
    }

    private func sendParameters(_ credentials: TelegramCredentials, remember: Bool) {
        guard let session else { return }
        refreshStandalone()
        guard !standaloneRunning else {
            telegramStatus = L10n.text("close_the_separate_telegram_account_app_before")
            if launchStart == .waiting { launchStart = .failed(telegramStatus) }
            return
        }
        do {
            if let parameterApplier {
                parameterApplier(credentials.apiID, credentials.apiHash)
            } else {
                let key = try AccountKeychain.loadOrCreate()
                try session.applyParameters(apiID: credentials.apiID, apiHash: credentials.apiHash, key: key)
            }
            credentialsToSave = remember ? credentials : nil
            submittingParameters = true
            telegramStatus = L10n.text("waiting_for_tdlib_to_accept_the_parameters")
        } catch {
            telegramStatus = L10n.text("could_not_prepare_the_tdlib_session_check")
            appendSafe(L10n.text("could_not_prepare_the_session"))
            if launchStart == .waiting { launchStart = .failed(telegramStatus) }
        }
    }

    func submitCurrentInput() {
        guard canSubmitInput, let session else { return }
        switch authStep {
        case "waitPhoneNumber": session.submitPhone(inputText)
        case "waitCode": session.submitCode(inputText)
        case "waitPassword": session.submitPassword(inputText)
        case "waitEmailAddress": session.submitEmailAddress(inputText)
        case "waitEmailCode": session.submitEmailCode(inputText)
        default: return
        }
        inputText = ""
        telegramStatus = L10n.text("the_input_field_was_cleared_after_submission")
    }

    func refreshMAXGroups() async {
        guard canRefreshMAXGroups else { return }
        await loadGroupList(.max)?.value
    }

    func refreshTelegramGroups() async {
        guard canRefreshTelegramGroups else { return }
        await loadGroupList(.telegram)?.value
    }

    @discardableResult
    private func loadGroupList(_ service: GroupService) -> Task<Void, Never>? {
        if let flight = groupFlights[service] { return flight.task }
        guard !shuttingDown, enabled,
              service == .max ? maxReadyProvider() : telegramConnected && session != nil else { return nil }

        let id = UUID()
        groupStates[service] = .loading
        let diagnose = groupDiagnosticsEnabled
        if diagnose { groupDiagnostics[service] = nil }
        let task = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            switch service {
            case .max:
                max.groupDiagnosticsEnabled = diagnose
                let list = try? await max.refreshGroups()
                guard groupFlights[service]?.id == id else { return }
                let valid = (list ?? []).filter { MaxWeb.validatedAccountChatID($0.id) }
                maxGroups = valid.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
                if diagnose {
                    let summary = max.groupDiagnostic ?? "MAX outcome=\(list == nil ? "error" : "complete")"
                    groupDiagnostics[service] = summary + " displayed=\(valid.count)"
                }
                finishGroupList(service, succeeded: list != nil)
            case .telegram:
                let result = await session?.discoverGroups(id: id, includeDiagnostics: diagnose)
                guard groupFlights[service]?.id == id else { return }
                groups = result?.groups ?? []
                if let d = result?.diagnostics {
                    groupDiagnostics[service] =
                        "Telegram outcome=\(d.outcome.rawValue) pages=\(d.pages) displayed=\(groups.count)"
                        + " mainGroups=\(d.mainGroups) archiveOnlyGroups=\(d.archiveOnlyGroups)"
                        + " private=\(d.privateChats) channels=\(d.channels) other=\(d.otherChats)"
                        + " ineligibleGroups=\(d.ineligibleGroups)"
                }
                finishGroupList(service, succeeded: result?.groups != nil)
            }
        }
        groupFlights[service] = (id, task)
        return task
    }

    private func finishGroupList(_ service: GroupService, succeeded: Bool) {
        groupFlights[service] = nil
        groupStates[service] = succeeded ? .loaded(Date()) : .failed
    }

    private func invalidateGroupList(_ service: GroupService) {
        if let flight = groupFlights.removeValue(forKey: service) {
            flight.task.cancel()
            if groupDiagnosticsEnabled {
                let label = service == .max ? "MAX" : "Telegram"
                groupDiagnostics[service] = "\(label) outcome=interrupted"
            }
        }
        groupStates[service] = .waiting
        switch service {
        case .max:
            maxGroups = []
            max.cancelAccountGroupDiscovery()
        case .telegram:
            groups = []
        }
    }

    private func hasSavedEndpoints(_ service: GroupService) -> Bool {
        switch service {
        case .max:
            let ids = Set(maxGroups.map(\.id))
            return pairs.allSatisfy { ids.contains($0.maxID) }
        case .telegram:
            let ids = Set(groups.map(\.id))
            return pairs.allSatisfy { ids.contains($0.tgID) }
        }
    }

    private func loadBeforeStart(_ service: GroupService) -> Task<Void, Never>? {
        // MAX has no membership-update stream in the bridge. The start needs
        // a current server snapshot. Telegram also checks live TDLib membership
        // when selecting routes and can reuse a recent discovery.
        if service == .telegram, groupStates[service]?.isFresh == true, hasSavedEndpoints(service) { return nil }
        return loadGroupList(service)
    }

    private func readingTimeoutReason(_ timedOut: Bool, telegramRejected: Bool) -> String {
        if telegramRejected { return L10n.text("telegram_could_not_confirm_access_to_the") }
        if timedOut {
            return L10n.text("could_not_start_1",
                             AccountTwoRoutesJournal.StartFailure.readinessTimeout.displayText)
        }
        return L10n.text("could_not_start_the_bridge_check_the")
    }

    /// Poll the fixed readiness gates until all are open, the caller is
    /// cancelled/retired or the bounded deadline expires. The journal records
    /// only the first typed waiting reason and each change; the UI shows the
    /// human text. Returns nil on success.
    private func awaitRouteReadiness(run current: UUID) async -> AccountRouteReadiness? {
        let deadline = Date().addingTimeInterval(Swift.max(0, routeReadinessTimeout))
        var lastReason: AccountTwoRoutesJournal.StartPending?
        var lastOutcome: AccountRouteReadiness = .failed
        func record(_ outcome: AccountRouteReadiness) {
            guard case .waiting(let reason) = outcome, reason != lastReason else { return }
            lastReason = reason
            lastOutcome = outcome
            status = reason.displayText
            note(.startWaiting(reason), force: true)
        }
        while true {
            guard run == current, !Task.isCancelled, !shuttingDown else { return .failed }
            let local = localRouteReadiness(run: current)
            if case .waiting = local {
                record(local)
            } else if case .failed = local {
                return .failed
            } else {
                guard let maxRouteReadinessProvider else { return nil }
                // Record the wait before the asynchronous probe so the UI and
                // journal show a reason even if WebKit is slow to answer.
                record(.waiting(.maxRoutes))
                let outcome = await maxRouteReadinessProvider(pairs.map(\.maxID), current)
                guard run == current else { return .failed }
                switch outcome {
                case .ready: return nil
                case .failed: return .failed
                case .waiting: record(outcome)
                }
            }
            if Date() >= deadline { return lastOutcome }
            do {
                try await Task.sleep(for: .seconds(Swift.max(0.01, routeReadinessPollInterval)))
            } catch {
                return .failed
            }
        }
    }

    private func localRouteReadiness(run current: UUID) -> AccountRouteReadiness {
        guard run == current else { return .failed }
        if !telegramConnected { return .waiting(.telegramGroups) }
        if !maxReadyProvider() { return .waiting(.maxPage) }
        guard case .loaded = groupStates[.max], hasSavedEndpoints(.max) else { return .waiting(.maxGroups) }
        guard case .loaded = groupStates[.telegram], hasSavedEndpoints(.telegram) else {
            return .waiting(.telegramGroups)
        }
        return .ready
    }

    private func checkGroupLists() -> String? {
        for (service, name) in [(GroupService.max, "MAX"), (.telegram, "Telegram")] {
            guard case .loaded = groupStates[service] else {
                return L10n.text("could_not_check_the_1_groups_check", name)
            }
            guard hasSavedEndpoints(service) else {
                return L10n.text("1_groups_in_one_or_more_saved", name)
            }
        }
        return nil
    }

    private func retirePendingGroupStart() {
        guard pendingGroupStart != nil else { return }
        pendingGroupStart = nil
        for service in GroupService.allCases where groupFlights[service] != nil {
            invalidateGroupList(service)
        }
    }

    private func cancelUnstartedIntent(reason: String) {
        if launchStart == .starting { launchStart = .failed(reason) }
        retirePendingGroupStart()
        guard wantsRunning, !hasStartedForIntent else { return }
        cancelRecovery()
        invalidateRun(reason: reason)
    }

    // MARK: - Пары групп

    @discardableResult
    func savePair(id: UUID? = nil, maxID: String, tgID: String) -> Bool {
        guard canSavePair(id: id, maxID: maxID, tgID: tgID) else { return false }
        let pair = AccountPair(
            id: id ?? UUID(), maxID: maxID, tgID: tgID,
            maxTitle: maxGroups.first(where: { $0.id == maxID })?.title,
            tgTitle: groups.first(where: { $0.id == tgID })?.title
        )
        var updated = pairs
        if let index = updated.firstIndex(where: { $0.id == pair.id }) {
            updated[index] = pair
        } else {
            updated.append(pair)
        }
        return persistPairs(updated)
    }

    @discardableResult
    func removePair(id: UUID) -> Bool {
        guard canEditPairs, pairs.contains(where: { $0.id == id }) else { return false }
        return persistPairs(pairs.filter { $0.id != id })
    }

    private func persistPairs(_ updated: [AccountPair]) -> Bool {
        guard let data = try? JSONEncoder().encode(updated) else { return false }
        // A changed definition needs a fresh manual start and fresh dedupe state.
        cancelLaunchStart()
        cancelRecovery()
        clearMAXRecovery()
        session?.stopBridge()
        states.removeAll()
        defaults.set(data, forKey: AccountTwoRoutes.pairsKey)
        pairs = updated
        resetRouteStatus()
        status = L10n.text("pairs_updated_start_the_bridge_manually")
        return true
    }

    private func loadPairs() {
        guard let data = defaults.data(forKey: AccountTwoRoutes.pairsKey),
              let decoded = try? JSONDecoder().decode([AccountPair].self, from: data),
              AccountPair.validate(decoded) else { return }
        pairs = decoded
        resetRouteStatus()
    }

    private func resetRouteStatus() {
        sent = Array(repeating: 0, count: pairs.count)
        skipped = Array(repeating: 0, count: pairs.count)
        deliveryUncertain = Array(repeating: false, count: pairs.count)
        routeStatus = pairs.indices.map { L10n.text("route_1_waiting", Self.route($0).label) }
    }

    // MARK: - Приёмник событий TDLib

    private func handle(_ event: BridgeEvent) {
        guard enabled else { return }
        switch event {
        case .authStep(let step):
            let previous = authStep
            authStep = step
            telegramStatus = ""
            note(.tgAuthChanged(AccountTwoRoutesJournal.TGAuth.from(step: step)))
            if step == "ready" {
                if previous != "ready", hadReadyAuth { note(.recovery(.authRestored)) }
                hadReadyAuth = true
                if previous != "ready", telegramConnected { loadGroupList(.telegram) }
                scheduleLaunchStartIfReady()
                scheduleRecoveryIfNeeded()
                scheduleMAXResumeIfNeeded()
            }
            if step != "ready" {
                if launchStart == .waiting, previous != "ready", step != "waitTdlibParameters" {
                    launchStart = .failed(L10n.text("the_telegram_session_needs_attention_connect_the"))
                }
                invalidateGroupList(.telegram)
                if previous == "ready" {
                    stopByUser(reason: L10n.text("the_telegram_session_closed_start_the_bridge"),
                               journalReason: .authLost)
                }
            }
            if step == "waitTdlibParameters" {
                submittingParameters = false
                credentialsToSave = nil
                restoreParametersIfNeeded()
            }
        case .status(let diagnostic):
            let line = diagnostic.displayText
            telegramStatus = line
            appendSafe(line)
        case .parametersAccepted:
            if let credentialsToSave { savedCredentials.save(credentialsToSave) }
        case .parametersRejected:
            if launchStart == .waiting && authStep != "ready" {
                launchStart = .failed(L10n.text("telegram_could_not_confirm_session_recovery_check"))
            }
        case .pending(let kind):
            pendingAuth = kind
            if kind == nil {
                submittingParameters = false
                credentialsToSave = nil
            }
        case .message(let message):
            receiveTelegram(message)
        case .mediaSkipped(let sourceRun, let chatID, let sticker):
            if run == sourceRun, let index = pairs.firstIndex(where: { $0.tgID == chatID }) {
                skipTelegramAttachment(index: index, sticker: sticker)
            }
        case .connection(let state):
            let previous = connection
            connection = state
            note(.tgConnectionChanged(AccountTwoRoutesJournal.TGConnection.from(title: state)))
            if state == "соединение готово" {
                if previous != state, hadReadyConnection { note(.recovery(.tgReconnected)) }
                hadReadyConnection = true
                if previous != state, telegramConnected {
                    loadGroupList(.telegram)
                    scheduleLaunchStartIfReady()
                    scheduleRecoveryIfNeeded()
                    scheduleMAXResumeIfNeeded()
                }
            } else if previous == "соединение готово" {
                invalidateGroupList(.telegram)
                cancelUnstartedIntent(reason: L10n.text("telegram_disconnected_try_starting_again_after_it"))
            }
        case .readerStopped:
            connection = "—"
            invalidateGroupList(.telegram)
            if canStop {
                stopByUser(reason: L10n.text("tdlib_disconnected"), journalReason: .authLost)
            }
        case .version:
            break
        case .error:
            appendSafe(L10n.text("tdlib_error_details_hidden"))
        }
    }

    /// MAX state is reported by `Model` through this single safe entry point.
    /// No payload from the relay (code, group, host or URL) is ever forwarded.
    func noteMAXMediaStage(_ stage: RelayStage) {
        guard running else { return }
        note(.maxMediaStage(stage), level: stage.isFailure ? .warning : .info)
    }

    func noteMAXState(_ state: AccountTwoRoutesJournal.MAXState) {
        guard enabled else { return }
        // Only a real state change is journaled and reflected in recovery
        // side effects. `relay.js` re-reports `disconnected` on every failed
        // reconnect (about every 36 seconds); those repeats must not spam.
        guard state != lastNotedMAXState else { return }
        lastNotedMAXState = state
        note(.maxStateChanged(state), force: true)
        switch state {
        case .connected:
            // A live authenticated ready makes the watchdog unnecessary; it
            // must never reload a healthy page. A successful recovery also
            // starts a fresh reload budget.
            cancelMAXPageWatchdog()
            maxPageWatchdogEligible = false
            maxPageRecoveryBlocked = false
            maxPageReloadTimes.removeAll()
            if hadMAXConnection { note(.recovery(.maxReconnected)) }
            hadMAXConnection = true
        case .loginError, .navigationReset:
            note(.recovery(.blocked), level: .warning)
        case .disconnected, .unknown:
            break
        }
    }

    func noteMAXPageRecovery(_ event: AccountTwoRoutesJournal.Recovery) {
        note(.recovery(event), force: true)
    }

    /// Called only from `Model`'s authenticated `ready` branch. A `ready` is the
    /// real relay.js authentication signal. Discovery can run independently
    /// of recovery, which requires a previously established run.
    func noteMAXAuthenticated(newConnection: Bool) {
        guard enabled else { return }
        // Every authenticated `ready` proves the page's JS world is alive:
        // stand the watchdog down and start a fresh reload budget. This also
        // covers a replaced-connection ready that `noteMAXState` coalesces
        // into an unchanged `.connected` line.
        maxPageWatchdogEligible = false
        maxPageRecoveryBlocked = false
        maxPageReloadTimes.removeAll()
        cancelMAXPageWatchdog()
        if newConnection { loadGroupList(.max) }
        scheduleLaunchStartIfReady()
        scheduleMAXResumeIfNeeded()
        // An armed resume owns the restart. Letting the plain recovery
        // scheduler compete here would bypass the bounded budget.
        guard !maxResumePending else { return }
        guard wantsRunning, !running else { return }
        guard authStep == "ready", session != nil else {
            // Desire survives; TG auth becoming ready schedules the resume.
            note(.recovery(.waiting), force: true)
            return
        }
        scheduleRecoveryIfNeeded()
    }

    /// Single flight: repeated `ready` events and repeated TG `ready` events
    /// can never start more than one recovery owner.
    private func scheduleRecoveryIfNeeded() {
        guard enabled, wantsRunning, hasStartedForIntent, !running, !transitioning,
              pendingGroupStart == nil, recoveryTask == nil, !maxResumePending else { return }
        guard telegramConnected, session != nil, maxReadyProvider() else { return }
        let generation = recoveryGeneration
        recoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runRecovery(generation: generation)
        }
    }

    private func runRecovery(generation: Int) async {
        defer {
            if recoveryGeneration == generation { recoveryTask = nil }
        }
        note(.recovery(.waiting), force: true)
        let budget = Swift.max(1, recoveryPolicy.maxAttempts)
        for attemptIndex in 0..<budget {
            guard recoveryGeneration == generation, wantsRunning, enabled else {
                note(.recovery(.cancel), force: true)
                return
            }
            if attemptIndex > 0 {
                do {
                    try await Task.sleep(for: .seconds(recoveryPolicy.delay(forAttempt: attemptIndex)))
                } catch { return }
                guard recoveryGeneration == generation, wantsRunning else {
                    note(.recovery(.cancel), force: true)
                    return
                }
            }
            // Both gates must still be open: authenticated MAX ready and a
            // ready TDLib session. A stale callback cannot revive the run.
            guard !running, telegramConnected, session != nil, maxReadyProvider() else {
                note(.recovery(.waiting), level: .warning, force: true)
                return
            }
            recoveryAttempt = attemptIndex + 1
            note(.recovery(.attempt), force: true)
            await start(fromRecovery: true)
            guard recoveryGeneration == generation, wantsRunning else { return }
            if running {
                recoveryAttempt = 0
                note(.recovery(.success), force: true)
                return
            }
            note(.recovery(.failure), level: .warning, force: true)
        }
        // Bounded retries exhausted: clear the in-memory intent so no later
        // `ready` can restart a bridge the user did not explicitly start again.
        bridgeFailed = true
        status = L10n.text("could_not_recover_the_bridge_check_the")
        wantsRunning = false
        recoveryAttempt = 0
        note(.recovery(.cancel), level: .warning, force: true)
    }

    /// Called after every automatic MAX stop (`.maxAuthLost`, `.maxDisconnected`,
    /// `.maxNavigationReset`). A bridge that was meant to run (`wantsRunning`,
    /// a live run or a pending launch start) keeps a bounded desire to reopen
    /// once MAX reports an authenticated `ready`. A stop the user asked for
    /// never reaches this method with `hadIntent == true`.
    ///
    /// `allowPageRecovery` is true for a transport/navigation loss, where a
    /// dead MAX JS world can only be healed by reloading the page. A MAX auth
    /// rejection is different: the user has to sign in and the panel is shown,
    /// so the watchdog must not reload it from under them.
    private func armMAXRecovery(hadIntent: Bool, allowPageRecovery: Bool) {
        guard enabled else { return }
        if allowPageRecovery {
            maxPageWatchdogEligible = true
        } else {
            maxPageWatchdogEligible = false
            cancelMAXPageWatchdog()
        }
        if maxResumePending {
            // MAX failed again while the resume was pending. A still-sleeping
            // retry is cancelled: its attempt was already charged when it was
            // scheduled, and it must not fire against a MAX that is not ready.
            // A fresh authenticated `ready` is required before the next one.
            if maxResumeTask != nil {
                maxResumeTask?.cancel()
                maxResumeTask = nil
            }
        } else if hadIntent {
            maxResumePending = true
            maxResumeAttempts = 0
        } else {
            return
        }
        if maxResumeAttempts >= maxResumePolicy.maxAttempts {
            exhaustMAXRecovery()
            return
        }
        scheduleMAXResumeIfNeeded()
    }

    /// Single-flight scheduler for the bounded MAX resume (auth loss,
    /// disconnect, navigation reset). It uses the same verified start path as
    /// every other automatic re-arm, and only runs while MAX and TDLib are both
    /// genuinely ready.
    private func scheduleMAXResumeIfNeeded() {
        guard enabled, maxResumePending else { return }
        if maxResumeAttempts >= maxResumePolicy.maxAttempts {
            exhaustMAXRecovery()
            return
        }
        // Waiting for a fresh authenticated `ready` is exactly when the page
        // can be dead without saying so. Arm the bounded watchdog once; a
        // repeated scheduler call never restarts its timer.
        armMAXPageWatchdog()
        guard !running, !transitioning, pendingGroupStart == nil, !restartPending,
              maxResumeTask == nil, recoveryTask == nil,
              telegramConnected, session != nil, maxReadyProvider() else { return }
        let generation = maxResumeGeneration
        // Charge the attempt at the moment a confirmed re-authentication arms
        // it. A ready/loginError flap therefore spends the budget even if the
        // delayed start never runs, so it cannot loop forever.
        maxResumeAttempts += 1
        let attempt = maxResumeAttempts
        let delay = maxResumePolicy.delay(forAttempt: attempt)
        maxResumeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.maxResumeTask = nil
            guard self.maxResumeGeneration == generation,
                  self.maxResumePending, self.enabled, !self.running,
                  !self.transitioning, self.pendingGroupStart == nil,
                  self.telegramConnected, self.session != nil,
                  self.maxReadyProvider() else { return }
            // The desire exists only for this attempt; `start(fromRecovery:)`
            // must not reset the budget or race a manual start.
            self.wantsRunning = true
            self.note(.recovery(.attempt), force: true)
            await self.start(fromRecovery: true)
            if self.running {
                self.maxResumePending = false
                self.maxResumeAttempts = 0
                self.wantsRunning = true
                return
            }
            guard self.maxResumePending else { return }
            self.wantsRunning = false
            if self.maxResumeAttempts >= self.maxResumePolicy.maxAttempts {
                self.exhaustMAXRecovery()
            } else if self.maxResumeGeneration == generation {
                // A failed attempt may still be retried, but only after the
                // backoff and only while both sides remain ready. If MAX sent
                // `loginError`, `maxReadyProvider()` is false and the next
                // attempt waits for a new authenticated `ready`.
                self.scheduleMAXResumeIfNeeded()
            }
        }
    }

    /// The budget is spent. Make the refusal visible with the same typed
    /// journal codes as any other failed start, and stop trying until a human
    /// starts the bridge again.
    private func exhaustMAXRecovery() {
        guard maxResumePending else { return }
        maxResumePending = false
        maxResumeAttempts = 0
        maxResumeGeneration &+= 1
        maxResumeTask?.cancel()
        maxResumeTask = nil
        maxPageWatchdogEligible = false
        cancelMAXPageWatchdog()
        wantsRunning = false
        bridgeFailed = true
        let failure = AccountTwoRoutesJournal.StartFailure.blocked
        status = L10n.text("could_not_start_1", failure.displayText)
        note(.recovery(.blocked), level: .warning, force: true)
        note(.startFailed(failure), level: .warning)
    }

    /// Manual stop, auth loss of another kind, pair changes and shutdown drop
    /// the MAX resume desire. A new manual start also lands here before it
    /// replaces a pending retry.
    private func clearMAXRecovery() {
        let hadState = maxResumePending || maxResumeTask != nil || maxResumeAttempts > 0
            || maxPageWatchdogEligible || maxPageWatchdogTask != nil || maxPageRecoveryBlocked
            || !maxPageReloadTimes.isEmpty
        guard hadState else { return }
        maxResumePending = false
        maxResumeAttempts = 0
        maxResumeGeneration &+= 1
        maxResumeTask?.cancel()
        maxResumeTask = nil
        // A manual stop or a successful start clears both the page watchdog
        // and its sliding reload budget.
        maxPageWatchdogEligible = false
        maxPageRecoveryBlocked = false
        maxPageReloadTimes.removeAll()
        cancelMAXPageWatchdog()
    }

    // MARK: - MAX page readiness watchdog

    /// Schedules a single bounded readiness check. Idempotent: a repeated
    /// automatic `disconnected` (relay.js repeats it roughly every 36 s) must
    /// not push the deadline forward, otherwise a 45 s window would never
    /// elapse and the page would never be recovered.
    private func armMAXPageWatchdog() {
        guard enabled, maxPageWatchdogEligible, maxResumePending, !maxPageRecoveryBlocked,
              !shuttingDown, !maxReadyProvider(), maxPageWatchdogTask == nil else { return }
        let timeout = Swift.max(0.01, maxPageWatchdogPolicy.readyTimeout)
        let generation = maxPageWatchdogGeneration
        maxPageWatchdogTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            guard let self, self.maxPageWatchdogGeneration == generation else { return }
            self.maxPageWatchdogTask = nil
            self.evaluateMAXPageWatchdog()
        }
    }

    private func cancelMAXPageWatchdog() {
        maxPageWatchdogGeneration &+= 1
        maxPageWatchdogTask?.cancel()
        maxPageWatchdogTask = nil
    }

    /// The deadline expired. Reload only for a still-pending, automatic stop
    /// with a ready Telegram session and no live MAX ready. Everything else
    /// either re-arms the same single check (no budget spent) or stands down.
    private func evaluateMAXPageWatchdog() {
        guard enabled, !shuttingDown, maxPageWatchdogEligible, maxResumePending,
              !maxPageRecoveryBlocked else { return }
        // A live authenticated ready is the proof the watchdog exists to wait
        // for; never reload over it.
        guard !maxReadyProvider() else { return }
        // Telegram must be able to start the routes afterwards. Without it a
        // reload would only spend budget; stand down now and let the Telegram
        // ready paths re-arm the watchdog in `scheduleMAXResumeIfNeeded`.
        guard telegramConnected, session != nil else { return }
        let now = Date()
        let window = Swift.max(0, maxPageWatchdogPolicy.window)
        maxPageReloadTimes.removeAll { now.timeIntervalSince($0) >= window }
        let limit = Swift.max(1, maxPageWatchdogPolicy.maxReloads)
        guard maxPageReloadTimes.count < limit else {
            exhaustMAXPageWatchdog()
            return
        }
        // The reload itself reuses `Model`'s bounded page-recovery scheduler
        // and its typed `maxPage*` journal codes.
        guard let request = maxPageRecoveryRequest else { return }
        switch request() {
        case .scheduled:
            maxPageReloadTimes.append(now)
            // Wait for the reloaded page's authenticated ready before deciding
            // again. The existing bounded start runs when that ready arrives.
            armMAXPageWatchdog()
        case .busy:
            // Another bounded recovery will reload the page; just check again.
            armMAXPageWatchdog()
        case .unavailable:
            // Nothing can reload the page automatically. Surface the refusal
            // instead of waiting forever (the original residual hole).
            exhaustMAXPageWatchdog()
        }
    }

    /// The reload budget is spent. Stop trying and surface the refusal with
    /// the same typed codes as any other blocked start, exactly like the
    /// bounded resume budget does.
    private func exhaustMAXPageWatchdog() {
        guard maxPageWatchdogEligible, !maxPageRecoveryBlocked else { return }
        maxPageRecoveryBlocked = true
        maxPageWatchdogEligible = false
        cancelMAXPageWatchdog()
        maxResumePending = false
        maxResumeAttempts = 0
        maxResumeGeneration &+= 1
        maxResumeTask?.cancel()
        maxResumeTask = nil
        wantsRunning = false
        bridgeFailed = true
        let failure = AccountTwoRoutesJournal.StartFailure.blocked
        status = L10n.text("could_not_start_1", failure.displayText)
        note(.recovery(.blocked), level: .warning, force: true)
        note(.startFailed(failure), level: .warning)
    }

    /// Drops the in-memory desire and any pending retry. Used by manual stop,
    /// auth loss, pair changes and shutdown.
    private func cancelRecovery() {
        let hadWork = recoveryTask != nil || wantsRunning || recoveryAttempt > 0
        recoveryGeneration &+= 1
        recoveryTask?.cancel()
        recoveryTask = nil
        recoveryAttempt = 0
        wantsRunning = false
        hasStartedForIntent = false
        pendingGroupStart = nil
        if hadWork { note(.recovery(.cancel), force: true) }
    }

    private func skip(index: Int, reason: String,
                      result: AccountTwoRoutesJournal.SendResult = .skipped,
                      direction: AccountTwoRoutesJournal.Direction = .toTG) {
        guard pairs.indices.contains(index) else { return }
        skipped[index] += 1
        let state = states[index]
        if !state.toMAXFailed, !state.toTGFailed {
            routeStatus[index] = L10n.text("route_1_message_skipped_2", Self.route(index).label, reason)
        }
        note(.routeSend(route: Self.route(index), direction: direction, result: result))
    }

    /// Explicit human decision after checking the MAX chat: the held item is
    /// known to be undelivered, so it may be sent now.
    func retryUncertainDelivery(index: Int) {
        guard running, let run, states.indices.contains(index),
              deliveryUncertain.indices.contains(index), deliveryUncertain[index] else { return }
        let state = states[index]
        state.maxInFlight = nil
        state.toMAXHeld = false
        deliveryUncertain[index] = false
        routeStatus[index] = L10n.text("route_1_open", Self.route(index).label)
        drainMAX(index, run: run)
    }

    /// Explicit human decision: the item is visible in the MAX chat and was
    /// delivered, so the held copy is removed without ever sending it again.
    func discardUncertainDelivery(index: Int) {
        guard running, let run, states.indices.contains(index),
              deliveryUncertain.indices.contains(index), deliveryUncertain[index] else { return }
        let state = states[index]
        state.maxInFlight = nil
        if !state.toMAX.isEmpty { state.toMAX.removeFirst() }
        state.toMAXHeld = false
        deliveryUncertain[index] = false
        routeStatus[index] = L10n.text("route_1_open", Self.route(index).label)
        drainMAX(index, run: run)
    }

    private func skipTelegramAttachment(index: Int, sticker: BridgeMedia.StickerRejection?) {
        let reason: String
        if let sticker {
            let stage: StickerStage = sticker.restricted ? .filter : .parse
            let detail = sticker.restricted ? L10n.text("protected_or_temporary_attachment") : L10n.text("unrecognized_format_or_file")
            reason = "\(stickerStatus(sticker.format, stage)) — \(detail)"
        } else {
            reason = L10n.text("telegram_max_parsing_filter_unsupported_attachment_type")
        }
        skip(index: index, reason: reason, result: .skippedMedia, direction: .toMAX)
    }

    private func skipMedia(index: Int, error: Error, direction: AccountTwoRoutesJournal.Direction,
                           context: String = "") {
        if let stickerError = error as? AccountStickerError {
            let reason: String
            let result: AccountTwoRoutesJournal.SendResult
            switch stickerError {
            case .converterUnavailable:
                reason = L10n.text("the_sticker_converter_is_unavailable_in_this")
                result = .skippedAnimatedSticker
            case .unsupportedFeatures:
                reason = L10n.text("sticker_unsupported_features")
                result = .skippedStickerUnsupported
            case .conversionFailed:
                reason = L10n.text("sticker_conversion_failed")
                result = .skippedStickerConversion
            case .animatedWebP, .invalidImage:
                reason = L10n.text("the_decoder_could_not_produce_an_image")
                result = .skippedStickerInvalid
            case .inputLimit, .dimensions:
                reason = L10n.text("the_sticker_exceeds_512_kib_or_512")
                result = .skippedStickerInvalid
            case .fileRead:
                reason = L10n.text("could_not_read_the_downloaded_sticker")
                result = .skippedStickerRead
            case .timeout:
                reason = L10n.text("sticker_preparation_timed_out")
                result = .skippedStickerTimeout
            }
            skip(index: index, reason: context + reason, result: result, direction: direction)
            return
        }
        let reason: String
        switch error as? BridgeMediaError {
        case .quota: reason = L10n.text("cache_quota_reached")
        case .space: reason = L10n.text("insufficient_free_disk_space")
        case .tooLarge: reason = L10n.text("attachment_larger_than_16_mib")
        case .busy: reason = L10n.text("cache_or_transfer_is_busy")
        case .unsupported: reason = L10n.text("unsupported_attachment_format")
        case .unavailable: reason = L10n.text("cache_or_tdlib_storage_unavailable")
        case .downloadRejected:
            skip(index: index, reason: context + L10n.text("tdlib_could_not_confirm_the_download"), result: .skippedDownloadRejected, direction: direction)
            return
        case .downloadOutsideCache:
            skip(index: index, reason: context + L10n.text("tdlib_returned_a_file_outside_the_managed"), result: .skippedDownloadOutsideCache, direction: direction)
            return
        case .downloadInvalidFile:
            skip(index: index, reason: context + L10n.text("the_download_is_incomplete_or_exceeds_the"), result: .skippedDownloadInvalidFile, direction: direction)
            return
        case .downloadFailed, nil: reason = L10n.text("could_not_download_the_attachment")
        }
        skip(index: index, reason: context + reason, result: .skippedMedia, direction: direction)
    }

    private func receiveTelegram(_ message: BridgeMessage) {
        guard run == message.run, let index = pairs.firstIndex(where: { $0.tgID == message.chatID }) else { return }
        let state = states[index]
        guard !state.toMAXFailed else { return }
        guard state.toMAX.count < 64 else {
            skip(index: index, reason: L10n.text("the_queue_is_full"), direction: .toMAX)
            return
        }
        // Read at receive time: a signature change in Settings applies to the
        // next message without restarting the bridge.
        let signature = ForwardSignature.load(from: defaults)
        let parts = RelayPolicy.plainParts(author: message.author, text: message.text, limit: 4000,
                                           source: .telegram, signature: signature)
        if let media = message.media {
            state.toMAX.append(.media(media, caption: parts.first ?? "", hasText: !message.text.isEmpty))
            state.toMAX.append(contentsOf: parts.dropFirst().map(AccountToMAX.text))
        } else {
            if message.unsupportedMedia {
                skipTelegramAttachment(index: index, sticker: message.stickerRejection)
            }
            state.toMAX.append(contentsOf: parts.map(AccountToMAX.text))
        }
        drainMAX(index, run: message.run)
    }

    func receiveMAX(_ data: [String: Any]) {
        guard let run, data["accountRun"] as? String == run.uuidString,
              let chat = data["chat"] as? String, let id = data["id"] as? String,
              let index = pairs.firstIndex(where: { $0.maxID == chat }) else { return }
        let state = states[index]
        let inserted = state.seenMAX.insert(id).inserted
        guard !state.toTGFailed else { return }
        guard inserted else {
            note(.routeSend(route: Self.route(index), direction: .toTG, result: .skippedDuplicate))
            return
        }
        let text = (data["text"] as? String) ?? ""
        let hasMedia = data["hasMedia"] as? Bool == true
        let references = Array(((data["accountMedia"] as? [[String: String]]) ?? []).prefix(8))
        if data["unsupportedNativeSticker"] as? Bool == true {
            skip(index: index, reason: L10n.text("max_telegram_native_max_sticker_filter_unsupported"),
                 result: .skippedMedia)
        } else if data["unsupportedNativeEmoji"] as? Bool == true {
            skip(index: index, reason: L10n.text("max_telegram_filter_native_max_emoji_is"), result: .skippedNativeEmoji)
        } else if (hasMedia && references.isEmpty) || data["unsupportedMedia"] as? Bool == true {
            skip(index: index, reason: L10n.text("max_telegram_filter_unsupported_attachment_type"), result: .skippedMedia)
        }
        guard !references.isEmpty || !text.isEmpty else {
            if !hasMedia { skip(index: index, reason: L10n.text("empty_text"), result: .skippedEmpty) }
            return
        }
        guard state.toTG.count < 64 else {
            skip(index: index, reason: L10n.text("the_queue_is_full"))
            return
        }
        let sender = (data["sender"] as? String) ?? "Участник MAX"
        let signature = ForwardSignature.load(from: defaults)
        let parts = RelayPolicy.plainParts(author: sender, text: text, limit: references.isEmpty ? 4000 : 1024,
                                           source: .max, signature: signature)
        if references.isEmpty {
            state.toTG.append(contentsOf: parts.map(AccountToTelegram.text))
        } else {
            for (position, reference) in references.enumerated() {
                state.toTG.append(.media(reference: reference, messageID: id, caption: position == 0 ? parts.first ?? "" : ""))
            }
            state.toTG.append(contentsOf: parts.dropFirst().map(AccountToTelegram.text))
        }
        drainTG(index, run: run)
    }

    private func drainMAX(_ index: Int, run: UUID) {
        let state = states[index]
        guard running, state.maxTask == nil, !state.toMAX.isEmpty,
              !state.toMAXFailed, !state.toMAXHeld else { return }
        let chat = pairs[index].maxID
        let source = pairs[index].tgID
        state.maxTask = Task { [weak self] in
            guard let self else { return }
            defer { state.maxTask = nil }
            while self.run == run, !Task.isCancelled, !state.toMAX.isEmpty, !state.toMAXHeld {
                let item = state.toMAX.removeFirst()
                state.maxInFlight = item
                var stickerSendStatus: String?
                var sendOperation = AccountTwoRoutesJournal.MAXSendOperation.text
                do {
                    switch item {
                    case .text(let text):
                        try await self.max.sendAccount(chat: chat, text: text, run: run)
                    case .media(let media, let caption, let hasText):
                        let file: BridgeDownloadedFile
                        let outbound: AccountMAXOutbound
                        let format = media.stickerFormat
                        var stage = StickerStage.validation
                        do {
                            try AccountSticker.validate(media, bundle: self.stickerToolsBundle)
                            guard let session = self.session else { return }
                            stage = .download
                            file = try await session.downloadBridge(media, chatID: source, run: run)
                            if let format {
                                stage = .conversion
                                outbound = try await AccountSticker.convert(file, mime: media.mime, bundle: self.stickerToolsBundle)
                                stickerSendStatus = stickerStatus(format, .send)
                            } else {
                                let handle = try FileHandle(forReadingFrom: file.url)
                                defer { try? handle.close() }
                                let bytes = try handle.read(upToCount: ManagedMediaCache.transferLimit + 1) ?? Data()
                                guard !bytes.isEmpty, bytes.count <= ManagedMediaCache.transferLimit else {
                                    throw BridgeMediaError.tooLarge
                                }
                                outbound = .init(kind: media.maxKind, bytes: bytes, name: media.fileName, mime: media.mime)
                            }
                        } catch {
                            guard self.run == run, !Task.isCancelled else { return }
                            if format != nil {
                                let step: AccountTwoRoutesJournal.StickerStep
                                switch stage {
                                case .download: step = .download
                                case .conversion: step = .conversion
                                default: step = .validation
                                }
                                self.note(.stickerDiagnostic(route: Self.route(index),
                                    format: .init(mime: media.mime), step: step, failure: .init(error: error)), level: .warning)
                            }
                            let context = format.map { stickerStatus($0, stage) + " — " } ?? ""
                            self.skipMedia(index: index, error: error, direction: .toMAX, context: context)
                            if !caption.isEmpty, media.kind != .sticker || hasText {
                                sendOperation = .caption
                                // The attachment was skipped; only its caption
                                // is still an outbound item if this call fails.
                                state.maxInFlight = .text(caption)
                                try await self.max.sendAccount(chat: chat, text: caption, run: run)
                            }
                            state.maxInFlight = nil
                            continue
                        }
                        guard self.run == run, !Task.isCancelled else { return }
                        defer { withExtendedLifetime(file) {} }
                        sendOperation = .init(kind: outbound.kind)
                        try await self.max.sendAccountMedia(chat: chat, kind: outbound.kind, data: outbound.bytes, text: caption,
                                                            fileName: outbound.name, mime: outbound.mime,
                                                            duration: media.duration, run: run)
                    }
                } catch {
                    // An automatic disconnect may have retired this run while
                    // WebKit was still answering. `invalidateRun` already put
                    // the in-flight item back as held; the old worker must not
                    // touch the new queue.
                    guard self.run == run else { return }
                    let context = stickerSendStatus.map { $0 + " — " } ?? ""
                    self.routeStatus[index] = L10n.text("route_1_2_could_not_send_to", Self.route(index).label, context)
                    self.note(.maxSendFailure(route: Self.route(index), operation: sendOperation,
                                              failure: .init(error: error)), level: .warning)
                    // Diagnostics do not change delivery certainty or retry policy.
                    // Raw error text is never inspected or persisted.
                    // A confirmed rejection affects this item only. It has already
                    // been removed; never retry it or resend its caption separately.
                    if error is MaxWeb.AccountSendError, !Task.isCancelled {
                        // The relay explicitly rejected this send, so delivery
                        // is ruled out for this item only. It stays consumed and
                        // the queue continues with the next message.
                        state.maxInFlight = nil
                        self.routeStatus[index] = L10n.text("route_1_max_rejected_the_send",
                                                           Self.route(index).label)
                        self.note(.routeSend(route: Self.route(index), direction: .toMAX,
                                             result: .failure), level: .warning)
                        continue
                    }
                    // WebKit/offline/timeout errors may have delivered the item.
                    // Keep it and block the route: never retry without proof of
                    // non-delivery. The UI/journal expose the uncertain state and
                    // only an explicit human action may resend or discard it.
                    let retryItem = state.maxInFlight ?? item
                    state.maxInFlight = nil
                    state.toMAX.insert(retryItem, at: 0)
                    state.toMAXHeld = true
                    self.deliveryUncertain[index] = true
                    self.routeStatus[index] = L10n.text("route_1_delivery_unconfirmed_check_before_retry",
                                                        Self.route(index).label)
                    self.note(.routeSend(route: Self.route(index), direction: .toMAX,
                                         result: .deliveryUncertain), level: .warning)
                    return
                }
                state.maxInFlight = nil
                guard self.run == run else { return }
                if let stickerSendStatus, !state.toTGFailed {
                    self.routeStatus[index] = L10n.text("route_1_confirmed_2", Self.route(index).label, stickerSendStatus)
                }
                self.sent[index] += 1
                self.note(.routeSend(route: Self.route(index), direction: .toMAX, result: .success))
            }
        }
    }

    private func drainTG(_ index: Int, run: UUID) {
        let state = states[index]
        guard running, let session, state.tgTask == nil, !state.toTG.isEmpty, !state.toTGFailed else { return }
        let chat = pairs[index].tgID
        let source = pairs[index].maxID
        state.tgTask = Task { [weak self] in
            guard let self else { return }
            defer { state.tgTask = nil }
            while self.run == run, !Task.isCancelled, !state.toTG.isEmpty {
                let succeeded: Bool
                var started = Date()
                var mediaSend = false
                switch state.toTG.removeFirst() {
                case .text(let text):
                    succeeded = await session.sendBridge(chatID: chat, text: text, run: run)
                case .media(let reference, let messageID, let caption):
                    do {
                        guard let cache = self.mediaCache else { throw BridgeMediaError.unavailable }
                        let item = try await self.max.resolveAccountMedia(chat: source, message: messageID,
                                                                         reference: reference, run: run)
                        guard self.run == run, !Task.isCancelled else { return }
                        let (lease, kind) = try await AccountMediaDownload.fetch(item, using: cache)
                        guard self.run == run, !Task.isCancelled else { return }
                        started = Date()
                        mediaSend = true
                        // TDLib video notes have no caption field.
                        if kind == .videoNote, !caption.isEmpty { state.toTG.insert(.text(caption), at: 0) }
                        succeeded = await session.sendBridge(chatID: chat, media: kind, lease: lease, caption: caption,
                                                             duration: item.duration, run: run)
                    } catch {
                        guard self.run == run, !Task.isCancelled else { return }
                        self.skipMedia(index: index, error: error, direction: .toTG)
                        if !caption.isEmpty { state.toTG.insert(.text(caption), at: 0) }
                        continue
                    }
                }
                guard self.run == run else { return }
                if !succeeded {
                    state.toTGFailed = true
                    state.toTG.removeAll()
                    self.routeStatus[index] = L10n.text("route_1_could_not_send_to_telegram", Self.route(index).label)
                    if mediaSend { self.routeStatus[index] += L10n.text("delivery_was_unconfirmed") }
                    let timedOut = Date().timeIntervalSince(started) >= (mediaSend ? 115 : 25)
                    self.note(.routeSend(route: Self.route(index), direction: .toTG,
                                         result: timedOut ? .timeout : .failure), level: .warning)
                    return
                }
                self.sent[index] += 1
                self.note(.routeSend(route: Self.route(index), direction: .toTG, result: .success))
            }
        }
    }

    /// Explicit user start. Sets the in-memory desire so a transient MAX
    /// disconnect can be recovered later without any persisted state.
    func start() async {
        guard launchStart != .starting else { return }
        cancelLaunchStart()
        await start(fromRecovery: false)
    }

    func restart() async {
        guard canRestart else { return }
        let generation = recoveryGeneration &+ 1
        let needsCleanup = beginStop(
            reason: L10n.text("the_telegram_account_bridge_is_stopped_start"), journalReason: .user)
        restartPending = true
        if needsCleanup { await finishStop() }
        guard restartPending, recoveryGeneration == generation, !Task.isCancelled else {
            restartPending = false
            return
        }
        restartPending = false
        await start()
    }

    private func start(fromRecovery: Bool, fromLaunch: Bool = false) async {
        guard enabled, !Task.isCancelled, !running, !transitioning, pendingGroupStart == nil, !shuttingDown else { return }
        if !fromRecovery {
            // A fresh manual action supersedes any pending retry, then records
            // a new desire. A recovery re-arm must not change the desire.
            clearMAXRecovery()
            cancelRecovery()
            wantsRunning = true
        }
        bridgeFailed = false
        note(.startRequested)
        refreshStandalone()
        if let reason = unmetStartPrerequisite {
            status = reason
            note(.startFailed(.blocked), level: .warning)
            if !fromRecovery { wantsRunning = false }
            return
        }
        guard let session else {
            bridgeFailed = true
            status = L10n.text("the_telegram_session_is_unavailable")
            note(.startFailed(.noSession), level: .warning)
            if !fromRecovery { wantsRunning = false }
            return
        }
        let current = UUID()
        pendingGroupStart = current
        // Launch waits for the discovery triggered by the ready events. A
        // failed discovery ends this launch attempt. Manual Start can refresh.
        let maxLoad = fromLaunch ? groupFlights[.max]?.task : loadBeforeStart(.max)
        let telegramLoad = fromLaunch ? groupFlights[.telegram]?.task : loadBeforeStart(.telegram)
        if maxLoad != nil || telegramLoad != nil {
            status = L10n.text("loading_group_lists_to_check_saved_pairs")
            await maxLoad?.value
            await telegramLoad?.value
        }
        guard pendingGroupStart == current else { return }
        pendingGroupStart = nil
        guard !Task.isCancelled else {
            if !fromRecovery { cancelRecovery() }
            return
        }
        if let reason = unmetStartPrerequisite ?? checkGroupLists() {
            status = reason
            bridgeFailed = true
            note(.startFailed(.blocked), level: .warning)
            if !fromRecovery { wantsRunning = false }
            return
        }

        run = current
        transitioning = true
        defer {
            transitioning = false
            if !fromRecovery { scheduleRecoveryIfNeeded() }
        }
        resetRouteStatus()
        if fromRecovery, states.count == pairs.count {
            // New workers own new queues. The retired workers can finish an
            // in-flight call without retaining or modifying the new queues.
            // Only an item whose delivery is still unknown is carried over:
            // it stays held and is never resent automatically.
            let previous = states
            states = previous.map { old in
                let next = AccountRouteState(seenMAX: old.seenMAX)
                if old.toMAXHeld {
                    next.toMAX = old.toMAX
                    next.toMAXHeld = true
                }
                return next
            }
            deliveryUncertain = previous.map(\.toMAXHeld)
        } else {
            states = pairs.map { _ in AccountRouteState() }
            deliveryUncertain = Array(repeating: false, count: pairs.count)
        }
        for (index, state) in states.enumerated() where state.toMAXHeld {
            routeStatus[index] = L10n.text("route_1_delivery_unconfirmed_check_before_retry",
                                           Self.route(index).label)
        }
        status = L10n.text("starting_the_telegram_account_bridge")
        var telegramRejected = false
        var readinessTimedOut = false
        do {
            try await max.configureAccount(chats: pairs.map(\.maxID), run: current)
            if run == current, telegramConnected, maxReadyProvider() {
                let selected = await session.selectRoutes(ids: pairs.map(\.tgID), run: current,
                                                          preserveDedupe: fromRecovery)
                guard run == current else { throw CancellationError() }
                guard selected else {
                    telegramRejected = true
                    invalidateGroupList(.telegram)
                    throw RelayError.configuration
                }
                // Configuration returning true is not proof that a route is
                // open. Withhold `startSucceeded` until the MAX page, account
                // socket, selected groups and Telegram selection all verify.
                if let outcome = await awaitRouteReadiness(run: current) {
                    if case .failed = outcome { throw RelayError.configuration }
                    readinessTimedOut = true
                    throw AccountRouteReadinessTimeout()
                }
                guard run == current, telegramConnected, maxReadyProvider() else {
                    readinessTimedOut = true
                    throw AccountRouteReadinessTimeout()
                }
                // Re-check after the await: a disconnect could have invalidated
                // the group snapshot while readiness was being proven.
                if checkGroupLists() != nil {
                    readinessTimedOut = true
                    throw AccountRouteReadinessTimeout()
                }
                hasStartedForIntent = true
                running = true
                // Any verified start satisfies the armed desire, including one
                // that won a race with the delayed resume attempt.
                clearMAXRecovery()
                status = L10n.text("the_bridge_is_running_it_forwards_new")
                note(.startSucceeded)
                for index in pairs.indices {
                    if states[index].toMAXHeld, deliveryUncertain.indices.contains(index),
                       deliveryUncertain[index] {
                        routeStatus[index] = L10n.text("route_1_delivery_unconfirmed_check_before_retry",
                                                       Self.route(index).label)
                    } else {
                        routeStatus[index] = L10n.text("route_1_open", Self.route(index).label)
                    }
                    drainMAX(index, run: current)
                    drainTG(index, run: current)
                }
                return
            }
        } catch {
            // Disable after any completed configure attempt, including a late
            // completion after Stop or a WebKit error with unknown side effects.
        }
        session.stopBridge(run: current, preserveDedupe: fromRecovery)
        if run == current {
            if !fromRecovery { wantsRunning = false }
            let failure: AccountTwoRoutesJournal.StartFailure =
                readinessTimedOut ? .readinessTimeout
                : (telegramRejected || !telegramConnected || !maxReadyProvider()) ? .routesRejected : .configureFailed
            note(.startFailed(failure), level: .warning)
            note(.stopped(.startFailed), level: .warning)
            bridgeFailed = true
            let reason = readingTimeoutReason(readinessTimedOut, telegramRejected: telegramRejected)
            invalidateRun(reason: reason, preserveDedupe: fromRecovery)
        }
        try? await max.configureAccount(chats: [], run: nil)
    }

    /// Tears down a run. With `preserveDedupe` the retired run's seen/owned ID
    /// sets survive in the core and the MAX dedupe sets survive here, so a
    /// resumed run cannot replay an uncertain delivery. Queues are always
    /// cleared: an in-flight send is never blindly retried.
    private func invalidateRun(reason: String, preserveDedupe: Bool = false) {
        if let run { session?.stopBridge(run: run, preserveDedupe: preserveDedupe) }
        run = nil
        running = false
        routeStatus = pairs.indices.map { L10n.text("route_1_stopped", Self.route($0).label) }
        for (index, state) in states.enumerated() {
            state.maxTask?.cancel()
            state.tgTask?.cancel()
            if preserveDedupe, let inFlight = state.maxInFlight {
                // The outcome of the interrupted WebKit call is unknown. It
                // becomes the held head of the recovered queue; nothing sends
                // it again without an explicit human decision.
                state.toMAX.insert(inFlight, at: 0)
                state.toMAXHeld = true
                if deliveryUncertain.indices.contains(index) { deliveryUncertain[index] = true }
            }
            state.maxInFlight = nil
            if !(preserveDedupe && state.toMAXHeld) { state.toMAX.removeAll() }
            state.toTG.removeAll()
            state.toMAXFailed = false
            state.toTGFailed = false
            if !preserveDedupe { state.seenMAX.removeAll() }
        }
        if !preserveDedupe {
            states = []
            deliveryUncertain = Array(repeating: false, count: pairs.count)
        }
        status = reason
    }

    func stop(reason: String = L10n.text("the_telegram_account_bridge_is_stopped_start"),
              journalReason: AccountTwoRoutesJournal.StopReason = .user) async {
        if beginStop(reason: reason, journalReason: journalReason) { await finishStop() }
    }

    private func beginStop(reason: String, journalReason: AccountTwoRoutesJournal.StopReason,
                           preserveWaitingLaunch: Bool = false) -> Bool {
        guard enabled else { return false }
        let hadWorkIntent = wantsRunning || hasStartedForIntent || running
            || launchStartPending || maxResumePending
        if !preserveWaitingLaunch { cancelLaunchStart() }
        restartPending = false
        retirePendingGroupStart()
        bridgeFailed = false
        cancelRecovery()
        switch journalReason {
        case .maxAuthLost, .maxDisconnected, .maxNavigationReset:
            // Every automatic MAX stop may keep a bounded desire to reopen,
            // and only for a bridge that was meant to run. A rejected MAX
            // sign-in needs the user and must not be reloaded behind them;
            // a transport/navigation loss may justify one bounded reload.
            armMAXRecovery(hadIntent: hadWorkIntent,
                           allowPageRecovery: journalReason != .maxAuthLost)
        default:
            clearMAXRecovery()
        }
        if run == nil {
            note(.stopped(journalReason == .user && !hadWorkIntent ? .neverStarted : journalReason))
            status = reason
            states.removeAll()
            session?.stopBridge()
            return false
        }
        note(.stopped(journalReason))
        invalidateRun(reason: reason)
        // Start owns any in-flight configure and disables MAX after it returns.
        guard !transitioning else { return false }
        transitioning = true
        return true
    }

    private func finishStop() async {
        defer {
            transitioning = false
            // A reconnect can arrive while the old run is still being
            // disabled; retry the bounded resume once cleanup is complete.
            scheduleMAXResumeIfNeeded()
        }
        try? await max.configureAccount(chats: [], run: nil)
    }

    /// Retire the old connection's group snapshot and uncompleted manual start.
    func invalidateMAXConnection(reason: String) {
        invalidateGroupList(.max)
        cancelUnstartedIntent(reason: reason)
    }

    func stopForMAXDisconnect(reason: String, webProcessTerminated: Bool = false) {
        // Capture the desire before invalidation: an unstarted manual start
        // may be retired by `invalidateMAXConnection`, yet it was a real
        // request to work and may be resumed once MAX is ready again.
        let hadWorkIntent = wantsRunning || hasStartedForIntent || running
            || launchStartPending || maxResumePending
        invalidateMAXConnection(reason: reason)
        guard run != nil else {
            if hadWorkIntent { armMAXRecovery(hadIntent: true, allowPageRecovery: true) }
            return
        }
        note(.stopped(.maxDisconnected))
        invalidateRun(reason: reason, preserveDedupe: true)
        // A transport loss is automatic: keep the bounded desire to reopen on
        // the next authenticated `ready`. While MAX is not ready nothing is
        // attempted and no budget is spent.
        armMAXRecovery(hadIntent: hadWorkIntent, allowPageRecovery: true)
        // The terminated page has no relay to disable.
        guard !webProcessTerminated else { return }
        // If a configure is in flight, start owns its cleanup.
        guard !transitioning else { return }
        transitioning = true
        Task { @MainActor in
            try? await max.configureAccount(chats: [], run: nil)
            transitioning = false
            // An armed MAX resume owns the restart; the plain recovery path
            // stands down while it is pending.
            scheduleMAXResumeIfNeeded()
            scheduleRecoveryIfNeeded()
        }
    }

    func stopByUser(reason: String = L10n.text("the_telegram_account_bridge_is_stopped_start"),
                    journalReason: AccountTwoRoutesJournal.StopReason = .user,
                    preserveWaitingLaunch: Bool = false) {
        if beginStop(reason: reason, journalReason: journalReason, preserveWaitingLaunch: preserveWaitingLaunch) {
            Task { @MainActor in await finishStop() }
        }
    }

    func shutdown() {
        note(.shutdown)
        shuttingDown = true
        cancelLaunchStart()
        sessionID = nil
        invalidateGroupList(.max)
        invalidateGroupList(.telegram)
        cancelRecovery()
        clearMAXRecovery()
        invalidateRun(reason: L10n.text("the_tdlib_session_is_closing"))
        states = []
        session?.stop()
        session = nil
        libraryLoaded = false
    }
}

// MARK: - Точки подключения к модели

extension Model {
    /// Профилактический вызов: MAX загружается без автооткрытия сохранённой
    /// группы (никаких отметок прочитанного и навигации по сохранённым ID).
    func openMAXForAccount() {
        max.setDesiredChatID(nil)
        max.autoLoad()
    }

    func receiveAccountMAX(_ data: [String: Any]) {
        account.receiveMAX(data)
    }
}
