import SwiftUI
import AppKit
import ServiceManagement

struct Group: Identifiable, Hashable { let id: String; let title: String }
struct BridgeConnection: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var maxID: String
    var tgID: String
    var title: String
    var maxTitle: String?
    var tgTitle: String?
}

/// Opt-in two-route prototype. Pairs live in a dedicated UserDefaults key so
/// the ordinary saved route and every existing setting stay byte-for-byte
/// unchanged. IDs are only ever taken from explicit UI selection of discovered
/// groups — never matched by title and never derived from live traffic.
struct ExperimentalPair: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var maxID: String
    var tgID: String
    var maxTitle: String?
    var tgTitle: String?
    var title: String { "\(maxTitle ?? maxID) ↔ \(tgTitle ?? tgID)" }
    static func validate(_ pairs: [ExperimentalPair]) -> Bool {
        guard pairs.count == 2 else { return false }
        let maxIDs = pairs.map(\.maxID)
        let tgIDs = pairs.map(\.tgID)
        guard Set(maxIDs).count == 2, Set(tgIDs).count == 2 else { return false }
        return pairs.allSatisfy { MaxWeb.validatedChatID($0.maxID) != nil && !$0.tgID.isEmpty }
    }
}

enum ExperimentalTwoRoutes {
    static let flag = "--experimental-two-routes"
    static let pairsKey = "messaging-bridge.experimental-two-routes.pairs"
    static func isRequested(arguments: [String] = CommandLine.arguments) -> Bool {
        arguments.contains(flag)
    }
}

/// One unit of work in a per-route queue. Text and media stay separate so a
/// mixed message can deliver media with its caption and then any extra text
/// parts, exactly like the single-route workers. Each case carries everything
/// needed to target *this* pair's chat; no global `maxID`/`tgID` is ever used.
enum TwoRouteWork {
    case tgText(String)
    case tgMedia(media: TelegramIncomingMedia, author: String, text: String)
    case maxText(sender: String, text: String)
    case maxMedia(sender: String, text: String, media: [RelayMedia])
}

/// A Telegram attachment that exceeds the Bot API download limit is reported
/// with an explicit status, never counted as a successful relay.
enum ExperimentalRelayError: Error {
    case attachmentTooBig
}

/// Per-route queues, dedupe sets and failure flags. A failure in one state
/// never touches the other state's queues or tasks.
@MainActor final class TwoRouteState {
    var tgToMax: [TwoRouteWork] = []
    var maxToTg: [TwoRouteWork] = []
    var seenTG = Set<String>()
    var seenMAX = Set<String>()
    var tgFailed = false
    var maxFailed = false
    var skipped = 0
    var sent = 0
    var tasks: [Task<Void, Never>] = []
}

enum RelayMediaKind: String { case photo, video, file }
struct RelayMedia { let kind: RelayMediaKind; let url: String; let name: String?; let mime: String? }
struct RelayMessage { let id: String; let chat: String; let sender: String; let text: String; let media: [RelayMedia] }
protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

enum MaxPageLoad: Equatable {
    case idle, requested, loading, committed, finished
    case failed(MaxNavigationFailure)
    case recovering(attempt: Int, waiting: Bool)
    case recoveryExhausted, recoveryCancelled

    var title: String? {
        switch self {
        case .idle: return nil
        case .requested: return L10n.text("max_page_load_requested")
        case .loading: return L10n.text("opening_the_max_sign_in_page")
        case .committed: return L10n.text("the_max_page_responded_and_is_loading")
        case .finished: return L10n.text("the_max_page_loaded_sign_in_to")
        case .failed(let reason): return L10n.text("could_not_load_the_max_page_1", reason.title)
        case .recovering(let attempt, let waiting):
            return waiting ? L10n.text("waiting_to_recover_max_next_attempt_1", attempt)
                : L10n.text("recovering_max_attempt_1_of_3", attempt)
        case .recoveryExhausted: return L10n.text("automatic_recovery_attempts_for_max_are_exhausted")
        case .recoveryCancelled: return L10n.text("automatic_max_recovery_was_cancelled")
        }
    }

    var canRetry: Bool {
        switch self {
        case .failed, .recovering(_, waiting: true), .recoveryExhausted, .recoveryCancelled: return true
        default: return false
        }
    }
}

@MainActor final class Model: ObservableObject {
    static let shared: Model = {
        let keychain = KeychainSecretStore()
        return Model(accountSecretStore: keychain,
                     botSecretStore: BotTokenStore(keychain: keychain, defaults: .standard,
                                                   legacyDefaults: UserDefaults(suiteName: "local.family-relay")),
                     loginItem: SMAppService.mainApp,
                     legacyLoginAgent: FileManager.default.homeDirectoryForCurrentUser
                         .appendingPathComponent("Library/LaunchAgents/local.messaging-bridge.plist"))
    }()
    @Published var token = ""
    @Published var rememberBotToken = false
    @Published private(set) var savedBotToken: RememberedCredential<String>
    @Published private var botAPIReachable = false
    @Published private var botBridgeFailed = false
    @Published private var loadedBotMAXIDs: Set<String>?
    @Published private var loadedBotTelegramIDs: Set<String>?

    var botMaxAvailability: GroupAvailability { .init(count: loadedBotMAXIDs?.count) }
    var botTelegramAvailability: GroupAvailability { .init(count: loadedBotTelegramIDs?.count) }

    @Published private var botConnecting = false
    @Published private var botConnectionIssue: ServiceConnection?

    var botConnectionState: ServiceConnection {
        if botConnecting { return .connecting }
        if botAPIReachable && hasTelegram { return .connected }
        if let botConnectionIssue { return botConnectionIssue }
        if hasTelegram { return .error }
        return .disconnected
    }

    var botConnectionTitle: String { botConnectionState.title }

    var botBridgePhase: BridgePhase {
        if running { return maxReady && botAPIReachable ? .running : .waiting }
        if recovering { return .recovering }
        if startupID != nil { return .waiting }
        return botBridgeFailed ? .error : .stopped
    }

    var botBridgeStarting: Bool { startupID != nil }
    var canStopBotBridge: Bool { running || recovering || botBridgeStarting }
    var canRestartBotBridge: Bool { canStopBotBridge && startupID == nil && canStart }
    var canManageBotCredentials: Bool { !canStopBotBridge && !busy }

    @Published var maxGroups: [Group] = []
    @Published var tgGroups: [Group] = []
    @Published var connections: [BridgeConnection] = []
    @Published var connectionID: UUID? = nil
    @Published var maxID = ""
    @Published var tgID = ""
    @Published var status = L10n.text("sign_in_to_max_and_connect_a")
    @Published var running = false
    @Published var busy = false
    @Published var maxReady = false
    private var accountMAXSession: Int?
    @Published var maxEvents = 0
    @Published var readyCount = 0
    @Published var readySocketGen = 0
    @Published var jsStart = 0
    @Published var jsSocket = 0
    @Published var jsAuth = 0
    @Published var jsHost = ""
    @Published var lastFrames = ""
    @Published var lastDebug = ""
    @Published var jsTitle = ""
    @Published var jsTextLen = 0
    @Published var jsVisibility = ""
    @Published var count = 0
    @Published var sessionRelayCount = 0
    @Published var lastSuccessfulRelayAt: Date? = nil
    var autoStart: Bool { loginItemStatus == .enabled }
    @Published private(set) var loginItemStatus: SMAppService.Status = .notFound
    @Published private(set) var loginItemError: String?
    @Published private(set) var hasLegacyLoginAgent = false
    private let loginItem: LoginItemService?
    private let legacyLoginAgent: URL?
    @Published private(set) var maxPageLoad: MaxPageLoad = .idle
    private static let maxProcessRetryDelays: [Duration] = [.seconds(1), .seconds(3), .seconds(10)]
    private var maxProcessRetryTask: Task<Void, Never>?
    private var maxProcessRetryAttempts = 0
    private var recentMAXProcessRetries: [ContinuousClock.Instant] = []
    private var recoveringTerminatedMAX = false
    @Published private var maxAuthRejected = false
    private var botMAXHasAuthenticated = false
    var sleepBeforeMAXProcessRetry: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    @Published var autoRelay = false
    @Published var autoRecover = false
    @Published var autoOpenChat = false
    @Published var recovering = false
    @Published var selectedSection: AppSection = .bridge
    @Published var maxPanelVisible: Bool = true
    @Published var settingsPane: SettingsPane = .status
    /// The mode the UI, menu and window navigation target. Persisted immediately
    /// on change; defaults to `.account` only when no saved selection exists.
    @Published private(set) var selectedMode: AccountTwoRoutes.Mode
    /// Non-nil while a confirmation to stop the running bridge is pending.
    @Published var pendingModeSwitch: AccountTwoRoutes.Mode?
    /// Test seam: lets isolated tests simulate a running bridge for either mode
    /// without touching real engines/sessions (never used in production).
    var bridgeRunningOverride: ((AccountTwoRoutes.Mode) -> Bool)?

    // MARK: Opt-in two-route text prototype (separate flag, separate storage)
    /// True only when launched with `--experimental-two-routes`. Default stopped.
    @Published var experimentalEnabled = false
    @Published var experimentalPairs: [ExperimentalPair] = []
    @Published var experimentalRunning = false
    @Published var experimentalStatus = L10n.text("experiment_stopped_start_it_manually")
    @Published var experimentalRouteStatus: [String] = [L10n.text("route_a_waiting"), L10n.text("route_b_waiting")]
    @Published var experimentalSkipped: [Int] = [0, 0]
    @Published var experimentalSent: [Int] = [0, 0]
    @Published var experimentalMaxIDs: [String] = ["", ""]
    @Published var experimentalTGIDs: [String] = ["", ""]
    private var experimentalStates: [TwoRouteState] = []
    private var experimentalPoll: Task<Void, Never>?
    private var experimentalStartupID: UUID?
    private var experimentalRunID = UUID()
    private var experimentalOffset = 0
    private var experimentalStarted = 0

    // The transport engines always exist; `accountEnabled` mirrors the selected
    // mode so every existing policy gate (start/stop/credentials/MAX wiring)
    // follows the mode chosen in Settings instead of a launch-only decision.
    var accountEnabled: Bool
    var runtimeMode: AccountTwoRoutes.Mode { selectedMode }
    var runtimeModeTitle: String { selectedMode == .account ? AccountTwoRoutes.Mode.account.title : AccountTwoRoutes.Mode.bot.title }
    // Single "Bridge" tab for both transports.
    var runtimeSection: AppSection { .bridge }

    func isSectionAvailable(_ section: AppSection) -> Bool { true }

    /// Persisted, immediately effective mode selection. The confirmation gate
    /// for a starting or running bridge lives in the UI (`selectMode` only arms the
    /// switch); `confirmModeSwitch` performs it. A switch never starts the
    /// newly selected mode — the manual stop below sets `userStopped`, which
    /// is exactly the latch that blocks auto-start/recovery until the user
    /// explicitly starts the new mode.
    func selectMode(_ mode: AccountTwoRoutes.Mode) {
        guard mode != selectedMode else { pendingModeSwitch = nil; return }
        guard !modeSwitchNeedsConfirmation else {
            pendingModeSwitch = mode
            return
        }
        performModeSwitch(to: mode)
    }

    func confirmModeSwitch() {
        guard let mode = pendingModeSwitch else { return }
        performModeSwitch(to: mode)
    }

    func cancelModeSwitch() {
        pendingModeSwitch = nil
    }

    private var modeSwitchNeedsConfirmation: Bool {
        if let override = bridgeRunningOverride { return override(selectedMode) }
        if selectedMode == .account { return account.running || account.isStarting }
        return running || botBridgeStarting || experimentalRunning || experimentalStartupID != nil
    }

    private func performModeSwitch(to mode: AccountTwoRoutes.Mode) {
        queuedStartGeneration = UUID()
        modeGeneration = UUID()
        userStopped = true
        switch selectedMode {
        case .account:
            let reason = L10n.text("mode_switch_stop_telegram_account_bridge")
            account.stopByUser(reason: reason)
            account.invalidateMAXConnection(reason: reason)
            finishMAXProcessRecovery(.maxPageRetryCancelled)
        case .bot:
            stopByUser(L10n.text("mode_switch_stop_telegram_bot_bridge"))
            botConnecting = false
        }

        maxReady = false
        accountMAXSession = nil
        maxPageLoad = .idle
        selectedMode = mode
        accountEnabled = (mode == .account)
        account.setEnabled(accountEnabled)
        if accountEnabled {
            accountPanelPolicy = MaxPanelAutoHidePolicy()
            if !maxPanelVisible { _ = accountPanelPolicy.onManualToggle(visible: false) }
            status = L10n.text("sign_in_to_max_instruction")
        } else {
            loadBotConfigurationIfNeeded()
        }
        AccountTwoRoutes.setMode(mode, defaults: defaults)
        syncAutoOpenTarget()
        max.accountGroupDiscovery = accountEnabled
        pendingModeSwitch = nil
    }

    /// Capture the mode before dispatching a Start or Restart from the UI.
    func enqueueStart(_ action: @escaping @MainActor () async -> Void) {
        let generation = queuedStartGeneration
        Task { [weak self] in
            guard let self, !self.terminating, self.queuedStartGeneration == generation else { return }
            await action()
        }
    }

    func chooseModeForNextLaunch(_ mode: AccountTwoRoutes.Mode) {
        selectMode(mode)
    }

    let account: AccountTwoRouteBridge
    let eventLog: EventLog
    /// Only used in the account experiment: decides when the embedded MAX panel
    /// should hide after real authentication, without ever tearing down the
    /// webview. Driven by the same `ready`/`disconnected` events as the relay.
    private var accountPanelPolicy = MaxPanelAutoHidePolicy()
    /// Set once by `AppDelegate` so every hide/show goes through the single
    /// window-sizing entry point. Tests inject a recorder instead. This is
    /// never `NSApp.delegate` (which is the SwiftUI adaptor, not `AppDelegate`).
    var maxPanelVisibilityRequest: ((Bool) -> Void)?
    var autoRecovery: Bool { get { autoRecover } set { setAutoRecover(newValue) } }
    var isRecovering: Bool { recovering }
    var recoveryBackoff: RecoveryBackoff { RecoveryBackoff() }
    @Published var recoveryAttempt = 0
    let max: MaxWeb
    var telegram: Telegram?
    var makeTelegram: (String) -> Telegram = { Telegram(token: $0) }
    private let downloadSession = URLSession(configuration: .ephemeral)
    private var poll: Task<Void, Never>?
    private var deliver: Task<Void, Never>?
    private var queue: [RelayMessage] = []
    private var seen = Set<String>()
    private var runID = UUID()
    @Published private var startupID: UUID?
    private var offset = 0
    private var didAutoStart = false
    private var queuedStartGeneration = UUID()
    private var modeGeneration = UUID()
    private var didLoadBotConfiguration = false
    private var userStopped = false
    private var recoveryBlocked = false
    private var terminating = false
    private var recoveryTask: Task<Void, Never>?
    /// The async "disable MAX relay" issued by stop(). start() awaits it before
    /// re-enabling so a late disable cannot land after our enable.
    private var disableTask: Task<Void, Never>?
    private var enableTask: Task<Void, Error>?
    private var botRelayGeneration = UUID()
    private var recoveryGeneration: Int = 0
    private var wakeObserver: NSObjectProtocol?
    private let defaults: UserDefaults
    @Published var preferredLanguage: AppLanguage {
        didSet { preferredLanguage.save(to: defaults) }
    }
    /// How relayed messages show their author. One shared setting for every
    /// mode and direction; persisted immediately and read at render time, so a
    /// change applies to new messages without restarting the bridge.
    @Published var forwardSignature: ForwardSignature = .author {
        didSet { forwardSignature.save(to: defaults) }
    }
    let voiceIDRangeDiagnostic: Bool
    private var didArmVoiceIDRange = false

    init(defaults: UserDefaults = .standard, eventLog: EventLog? = nil, max: MaxWeb? = nil, voiceIDRangeDiagnostic: Bool = false,
         experimentalEnabled: Bool? = nil, accountEnabled: Bool? = nil,
         accountJournal: AccountTwoRoutesJournal? = nil,
         accountSecretStore: SecretStore? = nil, botSecretStore: SecretStore? = nil,
         loginItem: LoginItemService? = nil, legacyLoginAgent: URL? = nil) {
        self.defaults = defaults
        self.preferredLanguage = AppLanguage.load(from: defaults)
        self.forwardSignature = ForwardSignature.load(from: defaults)
        self.loginItem = loginItem
        self.legacyLoginAgent = legacyLoginAgent
        self.savedBotToken = .init(store: botSecretStore, account: "telegram-bot-token")
        self.voiceIDRangeDiagnostic = voiceIDRangeDiagnostic
        let savedMode = AccountTwoRoutes.currentMode(defaults: defaults)
        self.selectedMode = savedMode
        let useAccount = accountEnabled ?? (savedMode == .account)
        self.accountEnabled = useAccount
        self.experimentalEnabled = experimentalEnabled ?? ExperimentalTwoRoutes.isRequested()
        self.eventLog = eventLog ?? EventLog()
        let ownsRealMAX = max == nil
        self.max = max ?? MaxWeb()
        self.max.accountGroupDiscovery = useAccount
        self.account = AccountTwoRouteBridge(defaults: defaults, max: self.max,
                                             enabled: useAccount, journal: accountJournal,
                                             secretStore: accountSecretStore)
        self.account.setEnabled(useAccount)
        self.account.maxReadyProvider = { [weak self] in self?.maxReady ?? false }
        if ownsRealMAX {
            // Synthetic tests supply their own MaxWeb and leave the provider
            // nil (immediately ready). Production must prove the real page,
            // socket and group state before a start can claim success.
            self.account.maxRouteReadinessProvider = { [weak self] chats, run in
                guard let self else { return .failed }
                return await self.max.accountRoutesReady(chats: chats, run: run)
                    ? .ready : .waiting(.maxRoutes)
            }
        }
        // The account bridge's readiness watchdog asks for the same bounded
        // page reload a WebKit process crash uses. It only reloads an
        // automatic stop whose MAX page never re-authenticated.
        self.account.maxPageRecoveryRequest = { [weak self] in
            self?.reloadAccountMAXPageAfterReadinessWatchdog() ?? .unavailable
        }
        self.max.onMessage = { [weak self] data in
            self?.receive(data)
        }
        self.max.onContentProcessTerminated = { [weak self] in
            self?.recoverTerminatedMAXProcess()
        }
        selectedSection = runtimeSection
        if useAccount {
            status = L10n.text("sign_in_to_max_instruction")
        } else {
            loadBotConfigurationIfNeeded()
        }
        loadSettings()
        refreshLoginItemStatus()
        // Cold start: arm the target before AppDelegate calls openMAX(), so the
        // very first navigation already uses the saved connection when opted in.
        syncAutoOpenTarget()
        registerWakeObserver()
    }
    /// Validated ID of the selected *saved* connection, or nil. Never derived
    /// from a live-discovered chat or from free-form input.
    var savedMaxID: String? {
        guard let id = connectionID else { return nil }
        return connections.first(where: { $0.id == id }).flatMap { MaxWeb.validatedChatID($0.maxID) }
    }
    private var autoOpenTarget: String? { !accountEnabled && autoOpenChat ? savedMaxID : nil }
    private func syncAutoOpenTarget() {
        max.setDesiredChatID(autoOpenTarget)
    }
    /// One-shot manual navigation to the saved group. Independent of the
    /// opt-in flag: the button is an explicit action, not automatic behavior.
    /// The manual target is armed only for this load and immediately replaced
    /// by the policy-derived target, so later automatic loads never inherit it.
    func openSavedMaxGroup() {
        guard !accountEnabled, let id = savedMaxID else { return }
        max.setDesiredChatID(id)
        max.load()
        syncAutoOpenTarget()
    }
    /// Wake/disconnected/recovery reload. A chat URL does not prove the socket
    /// is alive, so never skip a reload just because the path already matches.
    /// Re-derive the target from the opt-in flag and the saved connection on
    /// every call: no leftover one-shot manual target may leak into recovery.
    /// Never called from `ready` or `nav`.
    func reloadMAXIfNeeded() {
        syncAutoOpenTarget()
        max.load()
    }
    func openMAX() {
        syncAutoOpenTarget()
        max.load()
    }
    private func registerWakeObserver() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleWake() }
        }
    }
    func handleWake() {
        // The opt-in experiment is manual-only: no wake recovery at all.
        guard !voiceIDRangeDiagnostic, !experimentalEnabled, !accountEnabled, autoRecover, !userStopped, !recoveryBlocked else { return }
        // Real MAX reload with backoff; do not just wait for ready forever.
        maxReady = false
        reloadMAXIfNeeded()
        if running {
            stop(L10n.text("max_is_reloading_after_wake"), manual: false)
        }
        scheduleRecovery(reason: L10n.text("system_woke_from_sleep"))
    }
    /// Apply a panel decision from `accountPanelPolicy`. The change is visible
    /// to SwiftUI immediately; the delegate closure reconciles the NSWindow
    /// size. No navigation, reload, webview recreation or timer change happens.
    private func applyAccountPanelAction(_ action: MaxPanelAutoHidePolicy.Action) {
        let visible = (action == .show)
        maxPanelVisible = visible
        maxPanelVisibilityRequest?(visible)
    }

    /// Every UI/menu request to reveal the panel ends up here through
    /// `AppDelegate.setMaxPanelVisible`. In the account experiment MAX is an
    /// auth-only surface: once it authenticated, no "open MAX" affordance may
    /// expose the messenger again until a confirmed `login-error`.
    var canRevealMaxPanel: Bool {
        guard accountEnabled else { return true }
        return accountPanelPolicy.canReveal
    }

    var needsMAXLoginInMenu: Bool {
        guard !maxReady, canRevealMaxPanel, !botMAXHasAuthenticated else { return false }
        return maxAuthRejected || maxPageLoad == .finished
    }

    var maxConnectionState: ServiceConnection {
        if maxReady { return .connected }
        switch maxPageLoad {
        case .requested, .loading, .committed, .recovering: return .connecting
        case .failed, .recoveryExhausted: return .error
        case .idle, .finished, .recoveryCancelled:
            return maxAuthRejected || needsMAXLoginInMenu ? .authenticationRequired : .disconnected
        }
    }

    var experimentalActivePairIndices: Set<Int> {
        guard experimentalRunning, maxReady else { return [] }
        return Set(experimentalStates.indices.filter {
            !experimentalStates[$0].maxFailed && !experimentalStates[$0].tgFailed
        })
    }

    /// Recorded from an explicit panel action. Returns false (without touching
    /// visibility) when a reveal is attempted after authentication. The stable
    /// Bot API path has no such policy and always accepts the action.
    @discardableResult
    func noteMaxPanelManualToggle(visible: Bool) -> Bool {
        guard accountEnabled else { return true }
        return accountPanelPolicy.onManualToggle(visible: visible)
    }

    func retryAccountMAXPage() {
        guard accountEnabled, !terminating, !maxReady, maxPageLoad.canRetry else { return }
        cancelPendingMAXProcessRetry()
        reloadAccountMAXPage(.requested)
    }

    func cancelAccountMAXPageRecovery() {
        guard maxProcessRetryTask != nil else { return }
        cancelPendingMAXProcessRetry()
        maxPageLoad = .recoveryCancelled
        account.noteMAXPageRecovery(.maxPageRetryCancelled)
    }

    private func reloadAccountMAXPage(_ page: MaxPageLoad) {
        maxPageLoad = page
        max.setDesiredChatID(nil)
        max.load()
    }

    private func cancelPendingMAXProcessRetry() {
        maxProcessRetryTask?.cancel()
        maxProcessRetryTask = nil
    }

    private func finishMAXProcessRecovery(_ event: AccountTwoRoutesJournal.Recovery) {
        cancelPendingMAXProcessRetry()
        if recoveringTerminatedMAX && maxPageLoad != .recoveryCancelled {
            account.noteMAXPageRecovery(event)
        }
        recoveringTerminatedMAX = false
        maxProcessRetryAttempts = 0
    }

    private func recoverTerminatedMAXProcess() {
        guard !terminating, !voiceIDRangeDiagnostic, maxProcessRetryTask == nil, maxPageLoad != .recoveryExhausted,
              maxPageLoad != .recoveryCancelled else { return }
        maxReady = false
        accountMAXSession = nil
        account.stopForMAXDisconnect(reason: L10n.text("the_webkit_content_process_exited"),
                                     webProcessTerminated: true)
        guard !maxAuthRejected else {
            maxPageLoad = .failed(.processTerminated)
            return
        }
        account.noteMAXState(.disconnected)
        recoveringTerminatedMAX = true
        scheduleMAXPageRecovery()
    }

    /// The account bridge's bounded readiness watchdog detected an automatic
    /// MAX stop whose page never reported a new authenticated `ready` (its JS
    /// world died with the socket). Reuse the same bounded reload scheduler as
    /// a WebKit process crash: the relay reconnects and posts `ready`, after
    /// which the existing bounded start resumes the routes. `.busy` means a
    /// reload is already pending; `.unavailable` means no automatic reload is
    /// possible (sign-in rejected, diagnostic launch, budget exhausted).
    func reloadAccountMAXPageAfterReadinessWatchdog() -> MAXPageRecoveryOutcome {
        guard accountEnabled, !terminating, !voiceIDRangeDiagnostic,
              !StickerSessionDiagnostic.isRequested(), !maxReady, !maxAuthRejected,
              maxPageLoad != .recoveryExhausted, maxPageLoad != .recoveryCancelled else {
            return .unavailable
        }
        guard maxProcessRetryTask == nil else { return .busy }
        guard scheduleMAXPageRecovery() else { return .unavailable }
        // Report a restored page through the same `maxPageRecovered` path once
        // the relay authenticates again.
        recoveringTerminatedMAX = true
        return .scheduled
    }

    /// Shared bounded reload scheduler used by a WebKit process crash and by
    /// the account readiness watchdog. Schedule only; the caller owns the
    /// decision to stop the bridge first.
    @discardableResult
    private func scheduleMAXPageRecovery() -> Bool {
        let cutoff = ContinuousClock.now - .seconds(300)
        recentMAXProcessRetries.removeAll { $0 <= cutoff }
        let delays = Self.maxProcessRetryDelays
        guard maxProcessRetryAttempts < delays.count, recentMAXProcessRetries.count < 6 else {
            maxPageLoad = .recoveryExhausted
            account.noteMAXPageRecovery(.maxPageRetryExhausted)
            return false
        }
        let delay = delays[maxProcessRetryAttempts]
        let attempt = maxProcessRetryAttempts + 1
        maxPageLoad = .recovering(attempt: attempt, waiting: true)
        account.noteMAXPageRecovery(.maxPageRetryScheduled)
        let sleep = sleepBeforeMAXProcessRetry
        maxProcessRetryTask = Task { @MainActor [weak self] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.maxProcessRetryTask = nil
            self.maxProcessRetryAttempts = attempt
            self.recentMAXProcessRetries.append(ContinuousClock.now)
            self.account.noteMAXPageRecovery(.maxPageRetryAttempt)
            self.reloadAccountMAXPage(.recovering(attempt: attempt, waiting: false))
        }
        return true
    }

    func receive(_ data: [String: Any]) {
        guard !terminating else { return }
        switch data["kind"] as? String {
        case "ready":
            let wasReady = maxReady
            let session = data["accountSession"] as? Int
            let replacedAccountConnection = accountEnabled && wasReady && session != accountMAXSession
            if replacedAccountConnection {
                account.stopForMAXDisconnect(reason: L10n.text("the_max_connection_changed_checking_groups"))
            }
            accountMAXSession = session
            maxAuthRejected = false
            if !accountEnabled {
                botMAXHasAuthenticated = true
                maxPageLoad = .idle
            }
            maxReady = true
            readyCount += 1
            maxEvents += 1
            readySocketGen = jsSocket
            if !accountEnabled, !wasReady { eventLog.record(.maxConnect) }
            let raw = data["groups"] as? [[String: Any]] ?? []
            if !accountEnabled, data["groups"] != nil { apply(groups: raw) }
            status = accountEnabled ? L10n.text("max_connected_3") : (raw.isEmpty
                ? L10n.text("max_connected_but_the_group_list_is")
                : L10n.text("max_connected_select_the_source_group_and"))
            if accountEnabled {
                finishMAXProcessRecovery(.maxPageRecovered)
                maxPageLoad = .idle
                // `ready` is the real app authentication signal from relay.js, so
                // this is the only trigger for auto-hiding the embedded panel.
                account.noteMAXState(.connected)
                // Account-only recovery: a user-started bridge that a transient
                // MAX disconnect stopped is re-armed here, and only here.
                // TG readiness is checked inside the bridge before any resume.
                // No navigation, reload or panel reveal is performed by this.
                account.noteMAXAuthenticated(newConnection: !wasReady || replacedAccountConnection)
                if let action = accountPanelPolicy.onReady() {
                    applyAccountPanelAction(action)
                }
            } else if experimentalRunning {
                // Same re-arm rule, but for both validated chats of the
                // experiment. No navigation: the session stays where it is.
                let chats = experimentalPairs.map(\.maxID)
                configureBotRelay { try await $0.configure(chats: chats, enabled: true) }
            } else if running {
                // Every `ready` marks a freshly authenticated MAX JS world (new
                // socket or reloaded page), where the relay's `enabled`/`chat`
                // state can have been reset. Re-arm on each one, not only on a
                // false→true transition: if the `disconnected` event was missed
                // (page navigated away), maxReady stayed true and a stale-ready
                // would leave sends rejected as "offline" while the UI is green.
                let target = maxID
                configureBotRelay { try await $0.configure(chat: target, enabled: true) }
            }
            autoStartIfNeeded()
            if !running && autoRecover && !userStopped && !recoveryBlocked { scheduleRecovery(reason: L10n.text("max_ready")) }
        case "groups":
            guard !accountEnabled else { return }
            maxEvents += 1
            apply(groups: data["groups"] as? [[String: Any]] ?? [])
            if maxReady {
                status = maxGroups.isEmpty
                    ? L10n.text("max_connected_but_the_group_list_is_2")
                    : L10n.text("max_connected_groups_available_1_select_the", maxGroups.count)
            }
        case "login-error":
            let wasReady = maxReady
            maxReady = false
            maxAuthRejected = true
            botMAXHasAuthenticated = false
            loadedBotMAXIDs = nil
            recoveryBlocked = true
            cancelRecovery()
            if !accountEnabled {
                if wasReady { eventLog.record(.maxDisconnect) }
                eventLog.record(.recoveryBlocked, level: .warning)
            }
            if accountEnabled {
                finishMAXProcessRecovery(.maxPageRetryCancelled)
                maxPageLoad = .idle
                // Offer the panel again so the user can log in; re-arm auto-hide
                // for the next authenticated session.
                account.noteMAXState(.loginError)
                if let action = accountPanelPolicy.onAuthenticationLost() {
                    applyAccountPanelAction(action)
                }
                resetAccountMAX(reason: L10n.text("max_rejected_the_sign_in_start_the"),
                                journalReason: .maxAuthLost)
            }
            status = accountEnabled ? L10n.text("sign_in_to_max_again")
                : L10n.text("max_rejected_the_sign_in_1_reload", data["code"] ?? "?")
        case "debug":
            let stage = data["stage"] as? String ?? "?"
            if accountEnabled {
                if stage == "media", let code = data["code"] as? String, let mediaStage = RelayStage(rawValue: code) {
                    account.noteMAXMediaStage(mediaStage)
                }
                return
            }
            if voiceIDRangeDiagnostic && stage != "media" { return }
            switch stage {
            case "start":
                jsStart += 1
                if let host = data["host"] as? String, !host.isEmpty { jsHost = host }
                lastDebug = L10n.text("javascript_started_1", jsHost)
            case "ws":
                if let host = data["host"] as? String, !host.isEmpty { jsHost = host }
                if let count = data["count"] as? Int { jsSocket = count }
                lastDebug = "WebSocket: \(jsHost) (#\(jsSocket))"
            case "ws-skip":
                if let host = data["host"] as? String, !host.isEmpty { jsHost = host }
                lastDebug = L10n.text("websocket_skipped_1", jsHost)
            case "frame":
                if let opcode = data["opcode"] as? Int, let cmd = data["cmd"] as? Int {
                    let entry = "\(opcode):\(cmd)"
                    if lastFrames.isEmpty { lastFrames = entry } else { lastFrames = (lastFrames + ", " + entry).suffix(160).description }
                }
                if let opcode = data["opcode"] as? Int, let cmd = data["cmd"] as? Int, cmd == 1, opcode == 19 || opcode == 23 { jsAuth += 1 }
                lastDebug = L10n.text("frame_1_2_3_seq_4_len", data["opcode"] ?? "?", data["cmd"] ?? "?", data["type"] ?? "?", data["seq"] ?? "?", data["len"] ?? 0, data["comp"] ?? 0, data["error"] ?? false, data["groups"] ?? 0)
            case "finish":
                if let title = data["title"] as? String { jsTitle = title }
                if let n = data["textLen"] as? Int { jsTextLen = n }
                if let host = data["host"] as? String, !host.isEmpty { jsHost = host }
                if let visibility = data["visibility"] as? String { jsVisibility = visibility }
                if let n = data["ws"] as? Int { jsSocket = Swift.max(jsSocket, n) }
                lastDebug = L10n.text("page_load_title_1_text_2_ws", jsTitle, jsTextLen, jsSocket, jsVisibility)
            case "media":
                // Only fixed stage codes cross this boundary. Never persist the
                // raw debug dictionary: it can carry protocol metadata.
                guard let code = data["code"] as? String,
                      let stage = RelayStage(rawValue: code) else { return }
                eventLog.record(.relayStage(stage), level: stage.isFailure ? .warning : .debug)
                lastDebug = L10n.text("max_attachment_1", stage.title)
            default:
                lastDebug = "\(stage): \(data)"
            }
            print("MessagingBridge MAX debug: \(lastDebug)")
        case "disconnected":
            let wasReady = maxReady
            maxReady = false
            if !accountEnabled, wasReady { eventLog.record(.maxDisconnect) }
            if accountEnabled {
                account.noteMAXState(.disconnected)
                _ = accountPanelPolicy.onTransportDisconnect()
                account.stopForMAXDisconnect(reason: L10n.text("max_disconnected_waiting_to_reconnect"))
                return
            }
            if experimentalRunning || experimentalStartupID != nil {
                retireExperimental(reason: L10n.text("max_disconnected_experiment_stopped_start_it_manually"))
                return
            }
            if experimentalEnabled && !running && startupID == nil { return }
            reloadMAXIfNeeded()
            if !voiceIDRangeDiagnostic, autoRecover, !userStopped, !recoveryBlocked {
                stop(L10n.text("max_disconnected_the_bridge_will_recover_automatically"), manual: false)
                scheduleRecovery(reason: L10n.text("max_disconnected_3"))
            } else {
                stop(L10n.text("max_disconnected_start_the_bridge_again_after"), manual: false)
            }
        case "nav":
            guard !voiceIDRangeDiagnostic else { return }
            let failure = (data["category"] as? String).flatMap(MaxNavigationFailure.init(rawValue:)) ?? .other
            let page: MaxPageLoad
            switch data["stage"] as? String {
            case "requested": page = .requested
            case "start": page = .loading
            case "commit": page = .committed
            case "finish": page = .finished
            case "fail", "fail-provisional": page = .failed(failure)
            default: return
            }
            if accountEnabled {
                // A navigation already underway satisfies the pending reload.
                // Keep the disconnect's intent and group invalidation in place.
                if page == .loading || page == .requested { cancelPendingMAXProcessRetry() }
                if case .failed = page { finishMAXProcessRecovery(.maxPageRetryFailed) }
                if maxReady && (page == .committed || page == .finished) { return }
                if case .recovering(_, waiting: false) = maxPageLoad,
                   page == .requested || page == .loading || page == .committed { return }
                maxPageLoad = page
                if page == .loading && !recoveringTerminatedMAX {
                    account.noteMAXState(.navigationReset)
                    resetAccountMAX(reason: L10n.text("the_max_page_is_reloading_start_the"),
                                    journalReason: .maxNavigationReset)
                }
                return
            }
            if !maxReady || (page != .committed && page != .finished) { maxPageLoad = page }
            if page != .requested, page != .committed, let title = page.title { status = title }
        case "message":
            // Account experiment routes by chatId BOTH ways. The stable
            // single-route handling below is untouched.
            if accountEnabled {
                receiveAccountMAX(data)
                return
            }
            // The experiment routes by chatId BOTH ways. Stable single-route
            // handling below is untouched when the experiment is not running.
            if experimentalRunning {
                receiveExperimentalMessage(data)
                return
            }
            guard running, let chat = data["chat"] as? String, let id = data["id"] as? String else { return }
            let text = (data["text"] as? String) ?? ""
            let sender = (data["sender"] as? String) ?? "Участник MAX"
            let media = ((data["media"] as? [[String: Any]]) ?? []).compactMap { item -> RelayMedia? in
                guard let kind = (item["kind"] as? String).flatMap(RelayMediaKind.init(rawValue:)),
                      let url = item["url"] as? String, !url.isEmpty else { return nil }
                return RelayMedia(kind: kind, url: url, name: item["name"] as? String, mime: item["mime"] as? String)
            }
            guard RelayPolicy.accept(chat: chat, allowed: maxID, text: text, hasMedia: !media.isEmpty),
                  seen.insert("max:\(id)").inserted else { return }
            let caption = RelayPolicy.render(author: sender, text: text,
                                             source: .max, signature: forwardSignature)
            guard caption.utf16.count <= 4000 else { recoveryBlocked = true; eventLog.record(.recoveryBlocked, level: .warning); stop(L10n.text("a_max_message_was_too_long_the"), manual: false); return }
            guard queue.count < 100, seen.count < 10000 else { recoveryBlocked = true; eventLog.record(.recoveryBlocked, level: .warning); stop(L10n.text("the_queue_is_full_the_bridge_stopped"), manual: false); return }
            queue.append(RelayMessage(id: id, chat: chat, sender: sender, text: text, media: media))
        default: break
        }
    }
    private func apply(groups raw: [[String: Any]]) {
        apply(groups: raw.compactMap { d -> Group? in
            guard let id = d["id"] as? String, let title = d["title"] as? String else { return nil }
            return Group(id: id, title: title)
        })
    }
    private func apply(groups: [Group]) {
        loadedBotMAXIDs = (loadedBotMAXIDs ?? []).union(groups.map(\.id))
        guard !groups.isEmpty else { return }
        var merged = Dictionary(uniqueKeysWithValues: maxGroups.map { ($0.id, $0) })
        for group in groups { merged[group.id] = group }
        maxGroups = merged.values.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        if maxID.isEmpty {
            maxID = groups.first?.id ?? ""
        }
        updateConnectionTitles()
    }
    private func resetAccountMAX(reason: String,
                                 journalReason: AccountTwoRoutesJournal.StopReason = .user) {
        let initialNavigation = !maxReady && journalReason == .maxNavigationReset
        maxReady = false
        accountMAXSession = nil
        account.invalidateMAXConnection(reason: reason)
        account.stopByUser(reason: reason, journalReason: journalReason, preserveWaitingLaunch: initialNavigation)
    }

    func refreshGroups() async {
        if accountEnabled {
            await account.refreshMAXGroups()
            return
        }
        guard maxReady, !running, !busy else { return }
        let generation = modeGeneration
        busy = true
        defer { if modeGeneration == generation { busy = false } }
        do {
            let groups = try await max.refreshGroups()
            guard modeGeneration == generation else { return }
            apply(groups: groups)
            status = groups.isEmpty ? L10n.text("max_has_yet_to_return_groups") : L10n.text("max_group_list_updated")
        } catch {
            guard modeGeneration == generation else { return }
            status = L10n.text("could_not_refresh_max_groups_check_your")
        }
    }
    func connectTelegram() async {
        guard !accountEnabled, canManageBotCredentials else { return }
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        token = ""
        await connectTelegram(token: value, remember: rememberBotToken)
    }

    private func connectTelegram(token value: String, remember: Bool) async {
        let generation = modeGeneration
        busy = true
        botConnecting = true
        botConnectionIssue = .error
        defer {
            if modeGeneration == generation {
                busy = false
                botConnecting = false
            }
        }
        do {
            guard value.range(of: #"^[0-9]+:[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
                botConnectionIssue = .authenticationRequired
                status = L10n.text("enter_a_valid_bot_token")
                return
            }
            let api = makeTelegram(value)
            let me = try await api.call("getMe") as? [String: Any] ?? [:]
            guard modeGeneration == generation else { return }
            let hook = try await api.call("getWebhookInfo") as? [String: Any] ?? [:]
            guard modeGeneration == generation else { return }
            guard (hook["url"] as? String ?? "").isEmpty else {
                status = L10n.text("the_bot_is_already_configured_for_another"); return
            }
            guard me["can_read_all_group_messages"] as? Bool == true else {
                status = L10n.text("turn_off_group_privacy_for_this_bot"); return
            }
            if remember, !savedBotToken.save(value) {
                status = L10n.text("keychain_could_not_save_the_token_you")
                return
            }
            if telegram?.token != value {
                offset = 0
                loadedBotTelegramIDs = nil
            }
            telegram = api
            botConnectionIssue = nil
            botAPIReachable = true
            status = L10n.text("bot_connected_add_it_to_the_telegram")
            eventLog.record(.telegramConnect)
            Task { await refreshSavedGroupTitles() }
        } catch {
            guard modeGeneration == generation else { return }
            if let error = error as? TelegramError, [401, 403].contains(error.code) {
                botConnectionIssue = .authenticationRequired
            }
            // URLSession and API errors may carry a URL with the bot token.
            status = L10n.text("could_not_connect_the_bot_check_the")
        }
    }

    func deleteToken() {
        guard !accountEnabled, canManageBotCredentials, savedBotToken.forget() else { return }
        rememberBotToken = false
        token = ""
        status = L10n.text("saved_token_removed_the_current_connection_remains")
    }

    func restoreTelegramOnLaunch() async {
        guard !voiceIDRangeDiagnostic else { return }
        await restoreAndConnect()
    }

    func restoreAndConnect() async {
        guard !Task.isCancelled, !accountEnabled, telegram == nil, !running, !busy,
              let saved = savedBotToken.restore() else { return }
        let generation = modeGeneration
        rememberBotToken = true
        await connectTelegram(token: saved, remember: false)
        guard generation == modeGeneration, telegram != nil else { return }
        await refreshSavedGroupTitles()
        guard generation == modeGeneration else { return }
        autoStartIfNeeded()
    }

    func discover() async {
        guard !accountEnabled, !running, !busy, let api = telegram else { return }
        let generation = modeGeneration
        status = L10n.text("looking_for_a_group_add_the_bot")
        busy = true
        defer { if modeGeneration == generation { busy = false } }
        do {
            let updates = try await api.updates(offset: offset, timeout: 0)
            guard modeGeneration == generation else { return }
            botAPIReachable = true
            if loadedBotTelegramIDs == nil { loadedBotTelegramIDs = [] }
            for update in updates {
                if let id = update["update_id"] as? Int { offset = maxInt(offset, id + 1) }
                guard let message = update["message"] as? [String: Any] else { continue }
                let text = message["text"] as? String ?? ""
                guard text == "/family" || text.hasPrefix("/family@"),
                      let chat = message["chat"] as? [String: Any],
                      ["group", "supergroup"].contains(chat["type"] as? String ?? ""),
                      let id = chat["id"] as? NSNumber else { continue }
                let group = Group(id: id.stringValue, title: chat["title"] as? String ?? id.stringValue)
                loadedBotTelegramIDs?.insert(group.id)
                if !tgGroups.contains(where: { $0.id == group.id }) { tgGroups.append(group) }
                if tgID.isEmpty { tgID = group.id }
            }
            updateConnectionTitles()
            if tgGroups.isEmpty {
                status = L10n.text("no_family_command_found_in_a_group", updates.count)
            } else {
                status = L10n.text("select_two_groups_and_start_the_bridge")
            }
        } catch {
            guard modeGeneration == generation else { return }
            botAPIReachable = false
            status = L10n.text("could_not_find_a_group_check_the")
        }
    }
    private static func telegramName(_ from: [String: Any]) -> String {
        let first = from["first_name"] as? String ?? ""
        let last = from["last_name"] as? String ?? ""
        let full = [first, last].filter { !$0.isEmpty }.joined(separator: " ")
        if !full.isEmpty { return full }
        let username = from["username"] as? String ?? ""
        return username.isEmpty ? "Участник Telegram" : "@\(username)"
    }
    private func downloadData(from urlString: String) async throws -> Data {
        guard let url = URL(string: urlString) else { throw RelayError.configuration }
        let (data, response) = try await downloadSession.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else { throw RelayError.api }
        return data
    }
    private func loadSettings() {
        autoRelay = defaults.bool(forKey: "messaging-bridge.auto-relay")
        autoRecover = defaults.bool(forKey: "messaging-bridge.auto-recover")
        autoOpenChat = defaults.bool(forKey: "messaging-bridge.auto-open-chat")
    }
    func setAutoOpenChat(_ enabled: Bool) {
        autoOpenChat = enabled
        defaults.set(enabled, forKey: "messaging-bridge.auto-open-chat")
        // Enabling arms the saved target; disabling clears it so the next load
        // goes back to the root. No navigation is forced either way.
        syncAutoOpenTarget()
    }
    var loginItemStatusText: String {
        switch loginItemStatus {
        case .enabled: return L10n.text("macos_service_enabled")
        case .requiresApproval: return L10n.text("macos_service_approval_required_in_system_settings")
        case .notRegistered: return L10n.text("macos_service_disabled")
        case .notFound: return L10n.text("macos_service_unavailable_for_this_app")
        @unknown default: return L10n.text("macos_service_unknown_status")
        }
    }

    var loginItemNeedsApproval: Bool { loginItemStatus == .requiresApproval }

    func refreshLoginItemStatus() {
        let currentStatus = loginItem?.status ?? .notFound
        if loginItemStatus != currentStatus {
            loginItemError = nil
            loginItemStatus = currentStatus
        }
        hasLegacyLoginAgent = legacyLoginAgent.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    func showLoginItemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func setAutoStart(_ enabled: Bool) {
        loginItemError = nil
        refreshLoginItemStatus()
        guard let loginItem else {
            loginItemError = L10n.text("launch_at_login_is_unavailable")
            return
        }
        do {
            if enabled {
                if loginItemStatus != .enabled && loginItemStatus != .requiresApproval {
                    try loginItem.register()
                }
            } else {
                if loginItemStatus == .enabled || loginItemStatus == .requiresApproval {
                    try loginItem.unregister()
                }
                // Remove only the previous version's plist and only on opt-out.
                if hasLegacyLoginAgent, let legacyLoginAgent {
                    do {
                        try FileManager.default.removeItem(at: legacyLoginAgent)
                    } catch CocoaError.fileNoSuchFile {}
                }
            }
        } catch {
            refreshLoginItemStatus()
            if enabled && loginItemNeedsApproval { return }
            loginItemError = Self.loginItemFailureMessage(error)
            return
        }
        refreshLoginItemStatus()
        if enabled && !autoStart && !loginItemNeedsApproval {
            loginItemError = loginItemStatus == .notFound ? L10n.text("launch_at_login_is_unavailable")
                : L10n.text("macos_could_not_enable_launch_at_login")
        } else if !enabled && (autoStart || loginItemNeedsApproval) {
            loginItemError = L10n.text("macos_could_not_disable_launch_at_login")
        }
    }

    private static func loginItemFailureMessage(_ error: Error) -> String {
        let error = error as NSError
        let fallback = L10n.text("could_not_change_macos_launch_at_login")
        // ServiceManagement supplies codes. Never display NSError descriptions or userInfo.
        guard error.domain == "SMAppServiceErrorDomain" || error.domain == "kSMErrorDomainFramework" else {
            return fallback
        }
        switch error.code {
        case kSMErrorInvalidSignature: return L10n.text("macos_rejected_the_app_signature_for_launch")
        case kSMErrorLaunchDeniedByUser, kSMErrorAuthorizationFailure:
            return L10n.text("macos_refused_to_allow_launch_at_login")
        case kSMErrorJobNotFound, kSMErrorToolNotValid, kSMErrorJobPlistNotFound, kSMErrorInvalidPlist:
            return L10n.text("macos_could_not_find_a_valid_login")
        case kSMErrorServiceUnavailable: return L10n.text("launch_at_login_is_unavailable")
        case kSMErrorAlreadyRegistered: return L10n.text("the_login_item_service_is_already_registered")
        default: return fallback
        }
    }

    func setAutoRelay(_ enabled: Bool) {
        autoRelay = enabled
        defaults.set(enabled, forKey: "messaging-bridge.auto-relay")
        if enabled { autoStartIfNeeded() }
    }
    func setAutoRecover(_ enabled: Bool) {
        autoRecover = enabled
        defaults.set(enabled, forKey: "messaging-bridge.auto-recover")
        recoveryBlocked = false
        if !enabled { cancelRecovery() }
        else if !running && !userStopped { scheduleRecovery(reason: L10n.text("recovery_enabled")) }
    }
    func applyStartupSettings() {
        autoStartIfNeeded()
    }
    func autoStartIfNeeded() {
        // No auto start in the experimental two-route mode, even if the old
        // saved settings still have auto-relay enabled.
        guard !voiceIDRangeDiagnostic, !experimentalEnabled, !accountEnabled, autoRelay, !didAutoStart, !running, !busy, canStart, !userStopped, !recoveryBlocked, recoveryTask == nil, !recovering else { return }
        didAutoStart = true
        enqueueStart { [weak self] in
            guard let self, self.autoRelay, !self.userStopped, !self.recoveryBlocked else { return }
            await self.start()
        }
    }
    var hasTelegram: Bool { telegram != nil }
    func refreshSavedGroupTitles() async {
        guard !accountEnabled, let api = telegram else { return }
        let generation = modeGeneration
        var changed = false
        for index in connections.indices {
            let id = connections[index].tgID
            if connections[index].tgTitle != nil { continue }
            let chat = try? await api.call("getChat", ["chat_id": id]) as? [String: Any]
            guard generation == modeGeneration else { break }
            if let chat, telegram === api, connections.indices.contains(index), connections[index].tgID == id,
               let title = chat["title"] as? String, !title.isEmpty {
                if let type = chat["type"] as? String, type == "group" || type == "supergroup" {
                    loadedBotTelegramIDs = (loadedBotTelegramIDs ?? []).union([id])
                }
                connections[index].tgTitle = title
                let maxTitle = connections[index].maxTitle ?? connections[index].maxID
                connections[index].title = "\(maxTitle) ↔ \(title)"
                changed = true
            }
        }
        if changed {
            persistConnections()
            if tgGroups.isEmpty || tgGroups.allSatisfy({ $0.id == $0.title }) {
                tgGroups = connections.map { Group(id: $0.tgID, title: $0.tgTitle ?? $0.tgID) }
            }
        }
    }
    var canSaveConnection: Bool { maxGroups.contains(where: { $0.id == maxID }) && tgGroups.contains(where: { $0.id == tgID }) }
    var canStart: Bool {
        !accountEnabled && !experimentalRunning && !didArmVoiceIDRange && telegram != nil && maxReady &&
            maxGroups.contains(where: { $0.id == maxID }) && tgGroups.contains(where: { $0.id == tgID }) && !busy
    }
    /// Single funnel for Telegram → MAX text send paths (including split parts).
    /// Keeping it here lets the real model path be exercised with an injected
    /// MaxWeb mock instead of bypassing `start()` in tests.
    private func sendTextToMax(_ text: String) async throws {
        try await max.send(chat: maxID, text: text)
    }
    /// Why a click on Start cannot begin relaying yet. Returned instead of
    /// silently doing nothing so a temporary MAX disconnect explains the wait.
    var startBlockedReason: String? {
        if running { return nil }
        if busy { return L10n.text("the_bridge_is_already_starting_wait_for") }
        if didArmVoiceIDRange { return L10n.text("diagnostics_have_already_run_in_this_app") }
        if telegram == nil { return L10n.text("the_telegram_bot_is_disconnected_paste_the") }
        if !maxReady { return L10n.text("max_is_disconnected_sign_in_to_max_2") }
        if !maxGroups.contains(where: { $0.id == maxID }) { return L10n.text("select_the_max_source_group") }
        if !tgGroups.contains(where: { $0.id == tgID }) { return L10n.text("select_the_telegram_group") }
        return nil
    }
    func saveConnection() {
        guard canSaveConnection else { return }
        let maxTitle = maxGroups.first(where: { $0.id == maxID })?.title ?? maxID
        let tgTitle = tgGroups.first(where: { $0.id == tgID })?.title ?? tgID
        if let existing = connections.first(where: { $0.maxID == maxID && $0.tgID == tgID }) {
            connectionID = existing.id
            return
        }
        let connection = BridgeConnection(maxID: maxID, tgID: tgID, title: "\(maxTitle) ↔ \(tgTitle)", maxTitle: maxTitle, tgTitle: tgTitle)
        connections.append(connection)
        connectionID = connection.id
        persistConnections()
        syncAutoOpenTarget()
    }
    func selectConnection(_ id: UUID?) {
        guard !running, !busy else { return }
        connectionID = id
        guard let id, let connection = connections.first(where: { $0.id == id }) else {
            syncAutoOpenTarget()
            return
        }
        maxID = connection.maxID
        tgID = connection.tgID
        syncAutoOpenTarget()
    }
    func newConnection() {
        guard !running, !busy else { return }
        connectionID = nil
        maxID = ""
        tgID = ""
        syncAutoOpenTarget()
    }
    func deleteConnection() {
        guard !running, !busy, let id = connectionID else { return }
        connections.removeAll { $0.id == id }
        connectionID = nil
        persistConnections()
        syncAutoOpenTarget()
    }
    private func updateConnectionTitles() {
        var changed = false
        for index in connections.indices {
            if let group = maxGroups.first(where: { $0.id == connections[index].maxID }), connections[index].maxTitle != group.title {
                connections[index].maxTitle = group.title
                changed = true
            }
            if let group = tgGroups.first(where: { $0.id == connections[index].tgID }), connections[index].tgTitle != group.title {
                connections[index].tgTitle = group.title
                changed = true
            }
            let maxTitle = connections[index].maxTitle ?? connections[index].maxID
            let tgTitle = connections[index].tgTitle ?? connections[index].tgID
            let newTitle = "\(maxTitle) ↔ \(tgTitle)"
            if connections[index].title != newTitle {
                connections[index].title = newTitle
                changed = true
            }
        }
        if changed { persistConnections() }
    }
    private func persistConnections() {
        if let data = try? JSONEncoder().encode(connections) {
            defaults.set(data, forKey: "messaging-bridge.connections")
        }
    }
    static func savedConnectionsData(defaults: UserDefaults) -> Data? {
        let isTest = NSClassFromString("XCTest") != nil
        let legacyDefaults = isTest ? nil : UserDefaults(suiteName: "local.family-relay")
        let oldPlist = NSHomeDirectory() + "/Library/Preferences/local.family-relay.plist"
        let plistConnections = isTest ? nil : (NSDictionary(contentsOfFile: oldPlist)?["family-relay.connections"] as? Data)
        return defaults.data(forKey: "messaging-bridge.connections")
            ?? (!isTest ? defaults.data(forKey: "family-relay.connections") : nil)
            ?? legacyDefaults?.data(forKey: "family-relay.connections")
            ?? plistConnections
    }
    private func loadBotConfigurationIfNeeded() {
        guard !didLoadBotConfiguration else { return }
        didLoadBotConfiguration = true
        loadConnections()
        loadExperimentalPairs()
    }

    private func loadConnections() {
        let data = Self.savedConnectionsData(defaults: defaults)
        guard let data, let decoded = try? JSONDecoder().decode([BridgeConnection].self, from: data) else { return }
        if defaults.data(forKey: "messaging-bridge.connections") == nil {
            defaults.set(data, forKey: "messaging-bridge.connections")
            defaults.removeObject(forKey: "family-relay.connections")
        }
        connections = decoded
        if maxGroups.isEmpty {
            maxGroups = decoded.map { Group(id: $0.maxID, title: $0.maxTitle ?? $0.maxID) }
        }
        if tgGroups.isEmpty {
            tgGroups = decoded.map { Group(id: $0.tgID, title: $0.tgTitle ?? $0.tgID) }
        }
        if connectionID == nil, let first = decoded.first {
            connectionID = first.id
            maxID = first.maxID
            tgID = first.tgID
        }
    }
    func restartBotBridge() async {
        guard canRestartBotBridge else { return }
        stopByUser()
        await start()
    }

    func start(cancelRecovery: Bool = true) async {
        guard !accountEnabled, !terminating, !Task.isCancelled, !experimentalRunning else { return }
        // A start initiated by the user (or by auto-start) clears the latch that
        // an earlier manual stop set. Recovery calls start(cancelRecovery:false)
        // and must keep respecting an explicit user stop.
        if cancelRecovery {
            userStopped = false
            recoveryBlocked = false
            self.cancelRecovery()
        }
        guard !userStopped, !recoveryBlocked else { return }
        guard !running else { return }
        guard !busy else { status = L10n.text("the_bridge_is_already_starting_wait_for"); return }
        if let reason = startBlockedReason { status = reason; return }
        guard canStart, let api = telegram else { return }
        botBridgeFailed = false
        let thisStartup = UUID()
        startupID = thisStartup
        busy = true
        defer {
            if startupID == thisStartup {
                startupID = nil
                busy = false
            }
        }
        var reachedBotAPI = false
        do {
            sessionRelayCount = 0
            lastSuccessfulRelayAt = nil
            // Drop pre-existing updates. The first run never exports old conversations.
            let latest = try await api.updates(offset: -1, timeout: 0)
            guard startupID == thisStartup, !userStopped, !recoveryBlocked else { return }
            reachedBotAPI = true
            botAPIReachable = true
            if let id = latest.last?["update_id"] as? Int { offset = id + 1 }
            // A manual stop dispatches an async disable of the MAX relay. Wait
            // for it before re-enabling, otherwise a slow disable can complete
            // after this enable and leave the relay off while the bridge is
            // shown as running (every send then rejects "offline").
            // Keep the reference: if a stop creates a newer disable task while
            // we are starting, that task stays tracked for the next start.
            if let pendingDisable = disableTask { await pendingDisable.value }
            guard startupID == thisStartup, !userStopped, !recoveryBlocked else { return }
            let target = maxID
            let enabling = configureBotRelay { try await $0.configure(chat: target, enabled: true) }
            try await enabling.value
            guard startupID == thisStartup, !userStopped, !recoveryBlocked else { return }
            enableTask = nil
            if voiceIDRangeDiagnostic {
                didArmVoiceIDRange = true
                try await max.armVoiceIDRange()
                guard startupID == thisStartup, !userStopped, !recoveryBlocked else { return }
            }
            queue.removeAll(); seen.removeAll(); runID = UUID(); sessionRelayCount = 0; lastSuccessfulRelayAt = nil
            let current = runID
            let started = Int(Date().timeIntervalSince1970)
            running = true
            status = voiceIDRangeDiagnostic
                ? L10n.text("diagnostics_are_enabled_send_one_voice_message")
                : L10n.text("the_bridge_is_running_keep_the_selected")
            eventLog.record(.bridgeStart)
            poll = Task { [weak self] in
                guard let self else { return }
                do {
                    while !Task.isCancelled && self.running && self.runID == current {
                        let updates = try await api.updates(offset: self.offset)
                        guard self.running && self.runID == current else { return }
                        self.botAPIReachable = true
                        for update in updates {
                            guard self.running && self.runID == current else { return }
                            if let id = update["update_id"] as? Int { self.offset = maxInt(self.offset, id + 1) }
                            guard let m = update["message"] as? [String: Any], let c = m["chat"] as? [String: Any],
                                  let id = c["id"] as? NSNumber,
                                  (m["date"] as? Int ?? 0) >= started else { continue }
                            let text = (m["text"] as? String) ?? ""
                            let caption = (m["caption"] as? String) ?? ""
                            let content = text.isEmpty ? caption : text
                            guard content != "/family", !content.hasPrefix("/family@") else { continue }
                            let media = TelegramIncomingMedia.parse(m)
                            let sender = m["from"] as? [String: Any] ?? [:]
                            guard RelayPolicy.accept(chat: id.stringValue, allowed: self.tgID, text: content,
                                                     bot: sender["is_bot"] as? Bool ?? false,
                                                     hasMedia: media != nil) else { continue }
                            let renderedParts = RelayPolicy.plainParts(
                                author: Self.telegramName(sender),
                                text: content,
                                limit: media == nil ? TelegramLimits.messageUnits : TelegramLimits.captionUnits,
                                source: .telegram,
                                signature: forwardSignature
                            )
                            let rendered = renderedParts.first ?? ""
                            if let media {
                                self.eventLog.record(.relayStage(.parsed), level: .debug)
                                if let size = media.byteCount, !TelegramLimits.canDownload(byteCount: size) {
                                    self.status = L10n.text("a_telegram_attachment_exceeded_the_20_mb")
                                    if !content.isEmpty {
                                        for part in renderedParts { try await self.sendTextToMax(part) }
                                        self.count += 1; self.sessionRelayCount += 1; self.lastSuccessfulRelayAt = Date()
                                    }
                                    continue
                                }
                                do {
                                    let data = try await api.downloadFile(fileID: media.fileID)
                                    if self.voiceIDRangeDiagnostic && (!self.running || self.runID != current) { return }
                                    self.eventLog.record(.relayStage(.downloaded), level: .debug)
                                    self.eventLog.record(.relayStage(.sendStarted), level: .debug)
                                    try await self.max.sendMedia(
                                        chat: self.maxID,
                                        kind: media.maxKind,
                                        data: data,
                                        text: rendered,
                                        fileName: media.fileName,
                                        mime: media.mimeType,
                                        duration: media.duration
                                    )
                                    self.eventLog.record(.relayStage(.sendSucceeded), level: .debug)
                                    for part in renderedParts.dropFirst() {
                                        try await self.sendTextToMax(part)
                                    }
                                } catch {
                                    self.eventLog.record(.relayStage(.failed), level: .warning)
                                    if TelegramLimits.isTooBigDownload(error) {
                                        self.status = L10n.text("a_telegram_attachment_exceeded_the_20_mb")
                                        if !content.isEmpty {
                                            for part in renderedParts { try await self.sendTextToMax(part) }
                                            self.count += 1; self.sessionRelayCount += 1; self.lastSuccessfulRelayAt = Date()
                                        }
                                        continue
                                    }
                                    throw error
                                }
                            } else {
                                for part in renderedParts {
                                    try await self.sendTextToMax(part)
                                }
                            }
                            self.count += 1; self.sessionRelayCount += 1; self.lastSuccessfulRelayAt = Date()
                            try await Task.sleep(for: .milliseconds(350))
                        }
                    }
                } catch {
                    if self.runID == current {
                        self.botAPIReachable = false
                        let temporary = Model.isTemporaryError(error)
                        if temporary {
                            self.eventLog.record(.recoveryError(.temporary), level: .warning, category: .temporary)
                            self.stop(L10n.text("transfer_stopped_after_a_temporary_connection_error"), manual: false)
                            self.scheduleRecovery(reason: L10n.text("temporary_connection_error"))
                        } else {
                            self.recoveryBlocked = true
                            self.eventLog.record(.recoveryBlocked, level: .warning)
                            self.eventLog.record(.recoveryError(.permanent), level: .error, category: .permanent)
                            self.stop(L10n.text("transfer_stopped_after_a_connection_error_check"), manual: false)
                        }
                    }
                }
            }
            deliver = Task { [weak self] in
                guard let self else { return }
                do {
                    while !Task.isCancelled && self.running && self.runID == current {
                        if !self.queue.isEmpty {
                            let message = self.queue.removeFirst()
                            let parts = RelayPolicy.telegramParts(
                                author: message.sender,
                                text: message.text,
                                limit: message.media.isEmpty ? TelegramLimits.messageUnits : TelegramLimits.captionUnits,
                                source: .max,
                                signature: forwardSignature
                            )
                            if message.media.isEmpty {
                                for part in parts {
                                    try await api.send(chat: self.tgID, text: part)
                                }
                            } else {
                                var captionSent = false
                                for (index, media) in message.media.enumerated() {
                                    let label = index == 0 ? (parts.first ?? "") : ""
                                    do {
                                        let kind = MediaInfo.telegramKind(
                                            for: media.kind,
                                            url: media.url,
                                            name: media.name,
                                            mime: media.mime
                                        )
                                        switch kind {
                                        case .photo, .video:
                                            try await api.sendMedia(chat: self.tgID, kind: kind, url: media.url, caption: label)
                                        case .animation:
                                            if media.kind == .file {
                                                let data = try await self.downloadData(from: media.url)
                                                guard TelegramLimits.canSend(kind: .animation, byteCount: data.count) else { throw RelayError.api }
                                                try await api.sendAnimation(
                                                    chat: self.tgID,
                                                    data: data,
                                                    fileName: media.name ?? "animation.gif",
                                                    mimeType: media.mime ?? MediaInfo.mimeType(fileName: media.name ?? "animation.gif"),
                                                    caption: label
                                                )
                                            } else {
                                                try await api.sendMedia(chat: self.tgID, kind: .animation, url: media.url, caption: label)
                                            }
                                        case .document:
                                            let data = try await self.downloadData(from: media.url)
                                            guard TelegramLimits.canSend(kind: .document, byteCount: data.count) else { throw RelayError.api }
                                            let name = media.name ?? "document"
                                            try await api.sendDocument(
                                                chat: self.tgID,
                                                data: data,
                                                fileName: name,
                                                mimeType: media.mime ?? MediaInfo.mimeType(fileName: name),
                                                caption: label
                                            )
                                        }
                                        if index == 0 { captionSent = true }
                                    } catch {
                                        try await api.send(chat: self.tgID, text: RelayPolicy.htmlEscape(media.url))
                                    }
                                }
                                let extra = captionSent ? Array(parts.dropFirst()) : parts
                                for part in extra {
                                    try await api.send(chat: self.tgID, text: part)
                                }
                            }
                            self.count += 1; self.sessionRelayCount += 1; self.lastSuccessfulRelayAt = Date()
                            try await Task.sleep(for: .milliseconds(350))
                        } else { try await Task.sleep(for: .milliseconds(200)) }
                    }
                } catch {
                    if self.runID == current {
                        let temporary = Model.isTemporaryError(error)
                        if temporary {
                            self.eventLog.record(.recoveryError(.temporary), level: .warning, category: .temporary)
                            self.stop(L10n.text("transfer_stopped_after_a_temporary_connection_error"), manual: false)
                            self.scheduleRecovery(reason: L10n.text("temporary_connection_error"))
                        } else {
                            self.recoveryBlocked = true
                            self.eventLog.record(.recoveryBlocked, level: .warning)
                            self.eventLog.record(.recoveryError(.permanent), level: .error, category: .permanent)
                            self.stop(L10n.text("transfer_stopped_after_a_connection_error_check"), manual: false)
                        }
                    }
                }
            }
        } catch {
            guard startupID == thisStartup else { return }
            if !reachedBotAPI { botAPIReachable = false }
            startupID = nil
            busy = false
            let temporary = Model.isTemporaryError(error)
            if temporary {
                eventLog.record(.recoveryError(.temporary), level: .warning, category: .temporary)
                let reason = voiceIDRangeDiagnostic
                    ? L10n.text("diagnostics_stopped_during_startup_due_to_a")
                    : L10n.text("the_bridge_could_not_start_due_to")
                stop(reason, manual: false)
                scheduleRecovery(reason: L10n.text("temporary_startup_error"))
            } else {
                recoveryBlocked = true
                eventLog.record(.recoveryBlocked, level: .warning)
                eventLog.record(.recoveryError(.permanent), level: .error, category: .permanent)
                stop(L10n.text("could_not_start_the_bridge_check_your"), manual: false)
            }
        }
    }

    // MARK: - Opt-in two-route text prototype

    private func loadExperimentalPairs() {
        guard let data = defaults.data(forKey: ExperimentalTwoRoutes.pairsKey),
              let decoded = try? JSONDecoder().decode([ExperimentalPair].self, from: data) else { return }
        experimentalPairs = decoded
        for (index, pair) in decoded.prefix(2).enumerated() {
            experimentalMaxIDs[index] = pair.maxID
            experimentalTGIDs[index] = pair.tgID
        }
    }

    private static func routeLabel(_ index: Int) -> String { index == 0 ? "A" : "B" }

    /// Both pairs must come from explicit selection of discovered groups and
    /// must be disjoint on each side. No name matching, no live-traffic IDs.
    var experimentalCanSave: Bool {
        guard experimentalMaxIDs.count == 2, experimentalTGIDs.count == 2 else { return false }
        guard Set(experimentalMaxIDs).count == 2, Set(experimentalTGIDs).count == 2 else { return false }
        return zip(experimentalMaxIDs, experimentalTGIDs).allSatisfy { maxID, tgID in
            maxGroups.contains(where: { $0.id == maxID }) && tgGroups.contains(where: { $0.id == tgID })
        }
    }

    var experimentalCanStart: Bool {
        !accountEnabled && experimentalEnabled && ExperimentalPair.validate(experimentalPairs) && telegram != nil &&
            maxReady && !busy && !running && !experimentalRunning
    }

    var startExperimentalBlockedReason: String? {
        if !experimentalEnabled { return L10n.text("the_experiment_is_disabled_start_the_app") }
        if experimentalRunning { return nil }
        if running || busy { return L10n.text("the_standard_bridge_is_starting") }
        if !ExperimentalPair.validate(experimentalPairs) { return L10n.text("select_and_save_two_max_telegram_pairs") }
        if telegram == nil { return L10n.text("the_telegram_bot_is_disconnected_enter_its") }
        if !maxReady { return L10n.text("max_is_disconnected_sign_in_to_max") }
        return nil
    }

    func saveExperimentalPairs() {
        guard experimentalCanSave else { return }
        let pairs = zip(experimentalMaxIDs, experimentalTGIDs).map { maxID, tgID in
            ExperimentalPair(
                maxID: maxID, tgID: tgID,
                maxTitle: maxGroups.first(where: { $0.id == maxID })?.title,
                tgTitle: tgGroups.first(where: { $0.id == tgID })?.title
            )
        }
        guard ExperimentalPair.validate(pairs) else { return }
        experimentalPairs = pairs
        if let data = try? JSONEncoder().encode(pairs) {
            defaults.set(data, forKey: ExperimentalTwoRoutes.pairsKey)
        }
        // Neither the ordinary saved connection nor any existing setting is
        // written here. Credentials are never part of this record.
        experimentalStatus = L10n.text("two_pairs_saved_start_the_experiment_manually")
    }

    func clearExperimentalPairs() {
        guard !experimentalRunning else { return }
        experimentalPairs = []
        experimentalMaxIDs = ["", ""]
        experimentalTGIDs = ["", ""]
        defaults.removeObject(forKey: ExperimentalTwoRoutes.pairsKey)
        experimentalStatus = L10n.text("experiment_pairs_removed")
    }

    /// Count an attachment that cannot be relayed with a visible reason. It is
    /// never counted as a success and never silently dropped.
    private func experimentalSkip(index: Int, direction: String, reason: String? = nil) {
        experimentalSkipped[index] += 1
        let label = Self.routeLabel(index)
        let detail = reason ?? L10n.text("unsupported_media")
        experimentalRouteStatus[index] = L10n.text("route_1_message_skipped_2_3", label, detail, direction)
        experimentalStatus = L10n.text("experiment_skipped_1_text_forwarding_continues", detail)
    }

    /// MAX → Telegram half of the experiment. Messages from any other chat are
    /// ignored. Supported media uses the same MAX→Telegram methods as the
    /// single-route worker, targeted at this pair's Telegram chat.
    private func receiveExperimentalMessage(_ data: [String: Any]) {
        guard let chat = data["chat"] as? String, let id = data["id"] as? String,
              let index = experimentalPairs.firstIndex(where: { $0.maxID == chat }) else { return }
        let state = experimentalStates[index]
        guard !state.maxFailed else { return }
        let media = ((data["media"] as? [[String: Any]]) ?? []).compactMap { item -> RelayMedia? in
            guard let kind = (item["kind"] as? String).flatMap(RelayMediaKind.init(rawValue:)),
                  let url = item["url"] as? String, !url.isEmpty else { return nil }
            return RelayMedia(kind: kind, url: url, name: item["name"] as? String, mime: item["mime"] as? String)
        }
        guard state.seenMAX.insert("max:\(id)").inserted else { return }
        let text = (data["text"] as? String) ?? ""
        let sender = (data["sender"] as? String) ?? "Участник MAX"
        guard RelayPolicy.accept(chat: chat, allowed: experimentalPairs[index].maxID,
                                 text: text, hasMedia: !media.isEmpty) else { return }
        if media.isEmpty {
            let parts = RelayPolicy.telegramParts(author: sender, text: text, limit: TelegramLimits.messageUnits,
                                                  source: .max, signature: forwardSignature)
            state.maxToTg.append(contentsOf: parts.map { .maxText(sender: sender, text: $0) })
        } else {
            state.maxToTg.append(.maxMedia(sender: sender, text: text, media: media))
        }
    }

    /// Telegram → MAX media uses the exact stable single-route path: Bot API
    /// getFile/download, then `MaxWeb.sendMedia` with the already verified MAX
    /// kinds. `voice` maps to a FILE named voice.ogg (the file upload waits for
    /// opcode 136) and `videoNote` to the native circle with sound. No new
    /// opcode, attach type or URL guessing is introduced here.
    private func relayExperimentalTelegramMediaToMax(
        api: Telegram, media: TelegramIncomingMedia, maxChat: String,
        author: String, text: String
    ) async throws {
        if let size = media.byteCount, !TelegramLimits.canDownload(byteCount: size) {
            throw ExperimentalRelayError.attachmentTooBig
        }
        let data: Data
        do {
            data = try await api.downloadFile(fileID: media.fileID)
        } catch {
            if TelegramLimits.isTooBigDownload(error) { throw ExperimentalRelayError.attachmentTooBig }
            throw error
        }
        let parts = RelayPolicy.plainParts(author: author, text: text, limit: TelegramLimits.captionUnits,
                                           source: .telegram, signature: forwardSignature)
        do {
            try await max.sendMedia(
                chat: maxChat, kind: media.maxKind, data: data, text: parts.first ?? "",
                fileName: media.fileName, mime: media.mimeType, duration: media.duration
            )
        } catch {
            if TelegramLimits.isTooBigDownload(error) { throw ExperimentalRelayError.attachmentTooBig }
            throw error
        }
        for part in parts.dropFirst() { try await max.send(chat: maxChat, text: part) }
    }

    /// MAX → Telegram media uses only the types the stable worker supports:
    /// photo/video links, GIF animations (link or multipart upload) and files
    /// as documents. A per-item failure falls back to the URL text exactly as
    /// the single-route worker does; it is never reported as a media success.
    private func relayExperimentalMaxMediaToTelegram(
        api: Telegram, tgChat: String, sender: String, text: String, media: [RelayMedia]
    ) async throws {
        let parts = RelayPolicy.telegramParts(author: sender, text: text, limit: TelegramLimits.captionUnits,
                                              source: .max, signature: forwardSignature)
        var captionSent = false
        for (index, item) in media.enumerated() {
            let label = index == 0 ? (parts.first ?? "") : ""
            do {
                let kind = MediaInfo.telegramKind(for: item.kind, url: item.url,
                                                  name: item.name, mime: item.mime)
                switch kind {
                case .photo, .video:
                    try await api.sendMedia(chat: tgChat, kind: kind, url: item.url, caption: label)
                case .animation:
                    if item.kind == .file {
                        let data = try await self.downloadData(from: item.url)
                        guard TelegramLimits.canSend(kind: .animation, byteCount: data.count) else { throw RelayError.api }
                        try await api.sendAnimation(
                            chat: tgChat, data: data,
                            fileName: item.name ?? "animation.gif",
                            mimeType: item.mime ?? MediaInfo.mimeType(fileName: item.name ?? "animation.gif"),
                            caption: label
                        )
                    } else {
                        try await api.sendMedia(chat: tgChat, kind: .animation, url: item.url, caption: label)
                    }
                case .document:
                    let data = try await self.downloadData(from: item.url)
                    guard TelegramLimits.canSend(kind: .document, byteCount: data.count) else { throw RelayError.api }
                    let name = item.name ?? "document"
                    try await api.sendDocument(
                        chat: tgChat, data: data, fileName: name,
                        mimeType: item.mime ?? MediaInfo.mimeType(fileName: name), caption: label
                    )
                }
                if index == 0 { captionSent = true }
            } catch {
                try await api.send(chat: tgChat, text: RelayPolicy.htmlEscape(item.url))
            }
        }
        let extra = captionSent ? Array(parts.dropFirst()) : parts
        for part in extra { try await api.send(chat: tgChat, text: part) }
    }

    /// Explicit manual start. One getUpdates poller, one MAX session, one
    /// delivery task per route; no navigation, no auto start, no recovery.
    func startExperimental() async {
        guard !accountEnabled, !terminating, !Task.isCancelled, !experimentalRunning else { return }
        if let reason = startExperimentalBlockedReason { experimentalStatus = reason; return }
        guard let api = telegram else { return }
        let current = UUID()
        experimentalStartupID = current
        busy = true
        defer {
            if experimentalStartupID == current {
                experimentalStartupID = nil
                busy = false
            }
        }
        do {
            // Drop pre-existing updates; the experiment never exports history.
            let latest = try await api.updates(offset: -1, timeout: 0)
            guard experimentalStartupID == current else { return }
            experimentalOffset = (latest.last?["update_id"] as? Int ?? -1) + 1
            if let pendingDisable = disableTask { await pendingDisable.value }
            guard experimentalStartupID == current else { return }
            let chats = experimentalPairs.map(\.maxID)
            let enabling = configureBotRelay { try await $0.configure(chats: chats, enabled: true) }
            try await enabling.value
            guard experimentalStartupID == current else { return }
            enableTask = nil
            experimentalStates = experimentalPairs.map { _ in TwoRouteState() }
            experimentalSkipped = [0, 0]
            experimentalSent = [0, 0]
            experimentalRouteStatus = [L10n.text("route_a_waiting"), L10n.text("route_b_waiting")]
            experimentalRunID = current
            experimentalStarted = Int(Date().timeIntervalSince1970)
            experimentalRunning = true
            experimentalStatus = L10n.text("two_route_experiment_running_for_text_and")

            // Exactly ONE Telegram poller. It routes by Telegram chatId and
            // ignores every chat outside the two saved pairs.
            experimentalPoll = Task { [weak self] in
                guard let self else { return }
                do {
                    while !Task.isCancelled && self.experimentalRunning && self.experimentalRunID == current {
                        let updates = try await api.updates(offset: self.experimentalOffset)
                        guard self.experimentalRunning && self.experimentalRunID == current else { return }
                        for update in updates {
                            guard self.experimentalRunning && self.experimentalRunID == current else { return }
                            if let uid = update["update_id"] as? Int {
                                self.experimentalOffset = Swift.max(self.experimentalOffset, uid + 1)
                            }
                            guard let message = update["message"] as? [String: Any],
                                  let chat = message["chat"] as? [String: Any],
                                  let chatID = chat["id"] as? NSNumber,
                                  (message["date"] as? Int ?? 0) >= self.experimentalStarted,
                                  let uid = update["update_id"] as? Int,
                                  let index = self.experimentalPairs.firstIndex(where: { $0.tgID == chatID.stringValue })
                            else { continue }
                            let state = self.experimentalStates[index]
                            guard !state.tgFailed, state.seenTG.insert("tg:\(uid)").inserted else { continue }
                            let content = (message["text"] as? String ?? message["caption"] as? String ?? "")
                            let sender = message["from"] as? [String: Any] ?? [:]
                            let incoming = TelegramIncomingMedia.parse(message)
                            guard RelayPolicy.accept(
                                chat: chatID.stringValue, allowed: self.experimentalPairs[index].tgID,
                                text: content, bot: sender["is_bot"] as? Bool ?? false,
                                hasMedia: incoming != nil
                            ) else { continue }
                            let author = Self.telegramName(sender)
                            if let incoming {
                                state.tgToMax.append(.tgMedia(media: incoming, author: author, text: content))
                            } else {
                                let parts = RelayPolicy.plainParts(
                                    author: author, text: content, limit: TelegramLimits.messageUnits,
                                    source: .telegram, signature: forwardSignature
                                )
                                state.tgToMax.append(contentsOf: parts.map { .tgText($0) })
                            }
                        }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                } catch {
                    if self.experimentalRunID == current {
                        await self.stopExperimental(reason: L10n.text("experiment_stopped_after_a_telegram_polling_error"))
                    }
                }
            }

            // Independent delivery per route: each has its own queues, dedupe
            // sets and failure flags. A failed route never stops the other.
            for index in experimentalPairs.indices {
                let pair = experimentalPairs[index]
                let state = experimentalStates[index]
                state.tasks.append(Task { [weak self] in
                    guard let self else { return }
                    while !Task.isCancelled && self.experimentalRunning && self.experimentalRunID == current {
                        var worked = false
                        if !state.tgFailed, !state.tgToMax.isEmpty {
                            worked = true
                            let work = state.tgToMax.removeFirst()
                            do {
                                switch work {
                                case .tgText(let text):
                                    try await self.max.send(chat: pair.maxID, text: text)
                                case .tgMedia(let media, let author, let text):
                                    try await self.relayExperimentalTelegramMediaToMax(
                                        api: api, media: media, maxChat: pair.maxID,
                                        author: author, text: text
                                    )
                                default: break // the other direction never enters this queue
                                }
                                state.sent += 1
                                self.experimentalSent[index] += 1
                            } catch ExperimentalRelayError.attachmentTooBig {
                                // Explicit skip, not a false success and not a
                                // route failure: the next item still flows.
                                self.experimentalSkip(index: index, direction: "Telegram → MAX",
                                                      reason: L10n.text("attachment_exceeds_the_20_mb_bot_api"))
                            } catch {
                                state.tgFailed = true
                                state.tgToMax.removeAll()
                                self.experimentalRouteStatus[index] = L10n.text("route_1_could_not_send_to_max", Self.routeLabel(index))
                            }
                        }
                        if !state.maxFailed, !state.maxToTg.isEmpty {
                            worked = true
                            let work = state.maxToTg.removeFirst()
                            do {
                                switch work {
                                case .maxText(_, let text):
                                    try await api.send(chat: pair.tgID, text: text)
                                case .maxMedia(let sender, let text, let media):
                                    try await self.relayExperimentalMaxMediaToTelegram(
                                        api: api, tgChat: pair.tgID, sender: sender,
                                        text: text, media: media
                                    )
                                default: break // the other direction never enters this queue
                                }
                                state.sent += 1
                                self.experimentalSent[index] += 1
                            } catch {
                                state.maxFailed = true
                                state.maxToTg.removeAll()
                                self.experimentalRouteStatus[index] = L10n.text("route_1_could_not_send_to_telegram_2", Self.routeLabel(index))
                            }
                        }
                        if !worked { try? await Task.sleep(for: .milliseconds(100)) }
                    }
                })
            }
        } catch {
            guard experimentalStartupID == current else { return }
            retireExperimental(reason: L10n.text("could_not_start_the_experiment_check_your"))
        }
    }

    func stopExperimental(reason: String = L10n.text("experiment_stopped_start_it_manually")) async {
        retireExperimental(reason: reason)
    }

    private func retireExperimental(reason: String) {
        if experimentalStartupID != nil { busy = false }
        experimentalStartupID = nil
        experimentalRunning = false
        experimentalRunID = UUID()
        experimentalPoll?.cancel()
        experimentalPoll = nil
        for state in experimentalStates {
            for task in state.tasks { task.cancel() }
        }
        experimentalStates = []
        experimentalStatus = reason
        scheduleBotDisable { try await $0.configure(chats: [], enabled: false) }
    }

    func stopExperimentalByUser() {
        queuedStartGeneration = UUID()
        retireExperimental(reason: L10n.text("experiment_stopped_start_it_manually"))
    }

    @discardableResult
    private func configureBotRelay(_ configure: @escaping @MainActor (MaxWeb) async throws -> Void) -> Task<Void, Error> {
        let previous = enableTask
        let generation = botRelayGeneration
        let task = Task { [weak self] in
            _ = try? await previous?.value
            try Task.checkCancellation()
            guard let self, self.botRelayGeneration == generation else { throw CancellationError() }
            try await configure(self.max)
        }
        enableTask = task
        return task
    }

    /// Chain teardown after any submitted enable, including a late WebKit completion.
    private func scheduleBotDisable(_ configure: @escaping @MainActor (MaxWeb) async throws -> Void) {
        botRelayGeneration = UUID()
        let enabling = enableTask
        enableTask = nil
        enabling?.cancel()
        let previousDisable = disableTask
        let web = max
        disableTask = Task {
            await previousDisable?.value
            _ = try? await enabling?.value
            try? await configure(web)
        }
    }

    func stop(_ reason: String = L10n.text("bridge_turned_off"), manual: Bool = true) {
        running = false; busy = false; startupID = nil; runID = UUID(); poll?.cancel(); deliver?.cancel()
        botBridgeFailed = !manual
        if manual {
            queuedStartGeneration = UUID()
            userStopped = true
            cancelRecovery()
            if !terminating { eventLog.record(.bridgeStopManual, level: .info) }
        } else if !terminating {
            eventLog.record(.bridgeStop, level: .info)
        }
        // Internal stops preserve recovery attempt/backoff and do not cancel an active recovery owner.
        queue.removeAll(); status = reason
        if experimentalRunning || experimentalStartupID != nil {
            retireExperimental(reason: L10n.text("experiment_stopped_start_it_manually"))
        } else {
            let target = maxID
            scheduleBotDisable { try await $0.configure(chat: target, enabled: false) }
        }
    }
    func stopByUser(_ reason: String = L10n.text("bridge_turned_off")) {
        stop(reason, manual: true)
    }
    func cancelRecovery() {
        recoveryTask?.cancel(); recoveryTask = nil; recovering = false; recoveryAttempt = 0
        recoveryGeneration += 1
    }
    func scheduleRecovery(reason: String = "") {
        scheduleAutoRecovery(reason: reason)
    }
    func scheduleAutoRecovery(reason: String = "") {
        guard !voiceIDRangeDiagnostic, !experimentalEnabled, !accountEnabled, autoRecover, !userStopped, !recoveryBlocked, !running else { return }
        guard recoveryTask == nil else { return }
        recovering = true
        let generation = recoveryGeneration
        let startAttempt = recoveryAttempt
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            var attempt = startAttempt
            while !Task.isCancelled {
                let cont = await MainActor.run { () -> Bool in
                    guard self.recoveryGeneration == generation else { return false }
                    guard self.autoRecover, !self.userStopped, !self.recoveryBlocked, !self.running else { return false }
                    return true
                }
                guard cont else { break }
                if attempt > 0 {
                    let delay = RecoveryBackoff.delay(forAttempt: attempt)
                    await MainActor.run {
                        self.recovering = true
                        self.recoveryAttempt = attempt
                        self.status = L10n.text("bridge_recovery_attempt_1_waiting_2_s", attempt + 1, Int(delay), reason).trimmingCharacters(in: .whitespaces)
                    }
                    do {
                        try await Task.sleep(for: .seconds(delay))
                    } catch {
                        return
                    }
                    if Task.isCancelled { return }
                    let cont2 = await MainActor.run { () -> Bool in
                        guard self.recoveryGeneration == generation else { return false }
                        guard self.autoRecover, !self.userStopped, !self.recoveryBlocked, !self.running else { return false }
                        return true
                    }
                    guard cont2 else { break }
                }
                attempt += 1
                await MainActor.run {
                    self.recovering = true
                    self.recoveryAttempt = attempt
                    self.eventLog.record(.recoveryAttempt, level: .info)
                }
                // Real MAX reload when not ready: reload page, then wait for ready with backoff.
                let needsReload = await MainActor.run { !self.maxReady }
                if needsReload {
                    await MainActor.run { self.reloadMAXIfNeeded() }
                }
                // Try to restore Telegram if needed.
                await self.restoreAndConnectIfPossible()
                let can = await MainActor.run {
                    self.recoveryGeneration == generation && self.canStart && !self.userStopped
                }
                if can {
                    await self.start(cancelRecovery: false)
                    guard self.recoveryGeneration == generation else { return }
                    if self.running {
                        self.recovering = false
                        self.recoveryAttempt = 0
                        self.recoveryTask = nil
                        self.eventLog.record(.recoverySuccess, level: .info)
                        return
                    }
                }
                if Task.isCancelled { return }
            }
            await MainActor.run {
                if self.recoveryGeneration == generation {
                    self.recoveryTask = nil
                    self.recovering = false
                }
            }
        }
    }
    private func restoreAndConnectIfPossible() async {
        await restoreAndConnect()
    }
    func autoRecoverIfNeeded() {
        if !running && autoRecover && !userStopped && !recoveryBlocked { scheduleRecovery(reason: L10n.text("ready_for_recovery")) }
    }
    func prepareForTermination() {
        terminating = true
        if accountEnabled {
            finishMAXProcessRecovery(.maxPageRetryCancelled)
            account.shutdown()
            return
        }
        userStopped = true
        cancelRecovery()
        stop(L10n.text("app_has_exited"), manual: true)
    }
    static func recoveryBackoffDelay(forAttempt attempt: Int) -> TimeInterval { RecoveryBackoff.delay(forAttempt: attempt) }
    static func isTemporaryError(_ error: Error) -> Bool {
        if let tg = error as? TelegramError {
            if tg.code == 429 || tg.code == 408 { return true }
            if tg.code >= 500 { return true }
            if tg.code <= 0 { return true }
            return false
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return true }
        return false
    }
    func copyDiagnostics() {
        let text = L10n.text(
            "status_1_telegram_bot_2_max_3",
            status,
            botConnectionState.title,
            maxConnectionState.title,
            maxEvents,
            readyCount,
            maxGroups.count,
            maxGroups.first(where: { $0.id == maxID })?.title ?? "—",
            tgGroups.first(where: { $0.id == tgID })?.title ?? "—",
            jsStart,
            jsSocket,
            jsAuth,
            jsHost.isEmpty ? "—" : jsHost,
            jsTitle.isEmpty ? "—" : jsTitle,
            jsTextLen,
            jsVisibility.isEmpty ? "—" : jsVisibility,
            lastFrames.isEmpty ? "—" : lastFrames,
            lastDebug.isEmpty ? "—" : lastDebug,
            count,
            autoRecover ? L10n.text("on") : L10n.text("off"),
            recovering ? L10n.text("active_attempt_1", recoveryAttempt) : L10n.text("none")
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func copyAccountJournal() {
        let text = account.journal.sanitizedText()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Fixed owned export path only; no arbitrary destination and no delete.
    @discardableResult
    func exportAccountJournal() -> URL? { account.journal.export() }

    func clearEventLog() { eventLog.clear() }
    func copyEventLog() {
        let text = eventLog.entries.map { entry in
            let stamp = L10n.date(entry.timestamp)
            return "\(stamp) [\(entry.level.title)] \(entry.event.displayText)"
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
struct RecoveryBackoff {
    var base: TimeInterval = 2
    var maxDelay: TimeInterval = 60
    func delay(forAttempt attempt: Int) -> TimeInterval {
        let exponent = min(max(0, attempt - 1), 10)
        return min(base * pow(2.0, Double(exponent)), maxDelay)
    }
    static func delay(forAttempt attempt: Int) -> TimeInterval { RecoveryBackoff().delay(forAttempt: attempt) }
}
private func maxInt(_ a: Int, _ b: Int) -> Int { a > b ? a : b }
