import SwiftUI
import AppKit
import TelegramAccountCore

/// Иконки платформ для визуального разделения подключений.
struct PlatformIcons {
    static let max: Image = Image(nsImage: NSImage(contentsOfFile: Bundle.main.path(forResource: "max", ofType: "svg")!)!)
    static let telegram: Image = Image(nsImage: NSImage(contentsOfFile: Bundle.main.path(forResource: "telegram", ofType: "svg")!)!)
}

func loadTrayIcon(from bundle: Bundle = .main) -> NSImage? {
    let image = bundle.url(forResource: "TrayIcon", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }
        ?? L10n.resources.image(forResource: "TrayIcon")
        ?? L10n.resources.url(forResource: "TrayIcon", withExtension: "png")
            .flatMap { NSImage(contentsOf: $0) }
    image?.isTemplate = false
    return image
}

private let trayIcon = loadTrayIcon()

var settingsWindowTitle: String { L10n.text("messaging_bridge") }
let settingsWindowFrameName = "MessagingBridgeSettingsWindow"
let settingsWindowIdentifier = NSUserInterfaceItemIdentifier(settingsWindowFrameName)

enum BridgeWindowDestination: Hashable {
    case settings, journal, connections, pairs, help
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private var statusMenu: BridgeStatusMenu?
    @Published private(set) var windowDestination: BridgeWindowDestination?
    @Published private(set) var pairDetail: BridgePairReference?
    /// The single settings window. It is created on demand and reused; closing it only hides it.
    private(set) var settingsWindow: NSWindow?
    /// Production hosts the SwiftUI settings view; tests inject a plain view to avoid touching app state.
    var makeSettingsContent: (() -> NSView)?
    /// Keeps the NSWindow size in sync with the MAX panel. Owned here so the
    /// expanded width survives window recreation.
    lazy var windowSizer = SettingsWindowSizer()
    /// Mirror of `Model.maxPanelVisible` used for window geometry.
    private(set) var isMaxPanelVisible = true
    /// Test seam for the panel policy gate. Production always uses the shared
    /// model; a configured instance lets tests exercise every entry point
    /// without launching the app or touching a real account.
    @MainActor var panelModelForTests: Model?
    @MainActor private var activeModel: Model { panelModelForTests ?? Model.shared }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if StickerSessionDiagnostic.isRequested() {
            StickerSessionDiagnostic.launch()
            return
        }
        if MaxGroupObservation.isRequested() {
            _ = MaxGroupObservation.launch()
            return
        }

        let model = activeModel
        let statusMenu = BridgeStatusMenu(model: model, appDelegate: self)
        self.statusMenu = statusMenu
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.menu = statusMenu.menu
        statusItem.button?.image = trayIcon ?? NSImage(
            systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: L10n.text("messaging_bridge"))
        statusItem.button?.setAccessibilityLabel(L10n.text("messaging_bridge"))
        self.statusItem = statusItem

        model.maxPanelVisibilityRequest = { [weak self] visible in
            self?.setMaxPanelVisible(visible, userInitiated: false)
        }
        if model.accountEnabled {
            model.openMAXForAccount()
            model.account.restoreTelegramOnLaunch()
        } else {
            model.eventLog.record(.appStart)
            model.openMAX()
            model.enqueueStart {
                await model.restoreTelegramOnLaunch()
                model.applyStartupSettings()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        if StickerSessionDiagnostic.isRequested() { return }
        if !Model.shared.accountEnabled { Model.shared.eventLog.record(.appQuit) }
        Model.shared.prepareForTermination()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if StickerSessionDiagnostic.isRequested() { return false }
        showWindow()
        return false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === settingsWindow else { return true }
        hideWindow()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }
        settingsWindow = nil
    }

    func showWindow() {
        if StickerSessionDiagnostic.isRequested() { return }
        let window = settingsWindow ?? makeSettingsWindow()
        positionOnVisibleScreen(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showWindow(at destination: BridgeWindowDestination) {
        if StickerSessionDiagnostic.isRequested() { return }
        let model = activeModel
        switch destination {
        case .settings: model.selectedSection = .settings
        case .journal: model.selectedSection = .journal
        case .help: model.selectedSection = .help
        case .connections, .pairs:
            // One "Bridge" tab for both transports; navigation targets the
            // selected mode (account pairs live in the bridge pane, bot
            // pairs/connections live in the connections settings pane).
            model.selectedSection = .bridge
            if model.runtimeMode == .bot {
                model.settingsPane = destination == .pairs && model.experimentalRunning ? .experimental : .connections
            }
        }
        pairDetail = nil
        windowDestination = destination
        showWindow()
        updateWindowTitle(for: model.selectedSection)
    }

    func showPair(_ id: BridgePairReference) {
        showWindow(at: .pairs)
        pairDetail = id
    }

    func dismissPair() { pairDetail = nil }

    func updateWindowTitle(for section: AppSection) {
        settingsWindow?.title = "\(section.title) — \(settingsWindowTitle)"
    }

    func showMAXLogin() {
        guard activeModel.needsMAXLoginInMenu else { return }
        setMaxPanelVisible(true)
        showWindow(at: .connections)
    }

    func hideWindow() {
        guard let window = settingsWindow else { return }
        window.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        NSApp.deactivate()
    }

    func toggleWindow() {
        if let window = settingsWindow, window.isVisible {
            hideWindow()
        } else {
            showWindow()
        }
    }

    /// Single entry point for every "Скрыть/Показать/Открыть MAX" action —
    /// account section, bridge pane or tray/reopen. The delegate is passed
    /// explicitly to the SwiftUI view, so this never relies on `NSApp.delegate`
    /// (which points at the SwiftUI adaptor, not `AppDelegate`).
    @MainActor
    func setMaxPanelVisible(_ visible: Bool, userInitiated: Bool = true) {
        if userInitiated {
            // The account bridge keeps MAX as an auth-only surface. A
            // user-initiated reveal after real authentication is refused
            // before any window geometry or model state is touched.
            guard activeModel.noteMaxPanelManualToggle(visible: visible) else { return }
        }
        isMaxPanelVisible = visible
        // Capture the expanded width and resize BEFORE the model change reaches
        // SwiftUI: when SwiftUI collapses its min width it shrinks the window
        // immediately, which would otherwise overwrite the remembered size.
        if let window = settingsWindow {
            windowSizer.apply(panelVisible: visible, to: window)
        }
        activeModel.maxPanelVisible = visible
        // An automatic hide/show (from real MAX readiness) must not be mistaken
        // for the user taking control of the panel. User actions were already
        // recorded through the policy gate above.
        guard let window = settingsWindow else { return }

        // SwiftUI rebuilds its content (and min width) on the next runloop turn.
        // Re-apply afterwards so the NSWindow cannot be held at the old minimum.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.settingsWindow === window,
                  self.isMaxPanelVisible == visible else { return }
            window.contentView?.layoutSubtreeIfNeeded()
            self.windowSizer.apply(panelVisible: visible, to: window)
        }
    }

    private func makeSettingsContentView() -> NSView {
        if let makeSettingsContent { return makeSettingsContent() }
        return NSHostingView(rootView: MainWindowView(appDelegate: self, model: activeModel, account: activeModel.account,
                                                          accountJournal: activeModel.account.journal, eventLog: activeModel.eventLog))
    }

    private func makeSettingsWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: windowSizer.initialContentWidth(panelVisible: isMaxPanelVisible),
                height: SettingsWindowMetrics.defaultContentHeight
            ),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.identifier = settingsWindowIdentifier
        window.title = settingsWindowTitle
        window.isReleasedWhenClosed = false
        window.delegate = self
        // SwiftUI's `.frame(minWidth:)` and the NSWindow minimum must agree.
        windowSizer.setMinimumSize(panelVisible: isMaxPanelVisible, for: window)
        window.contentView = makeSettingsContentView()
        if makeSettingsContent == nil {
            let restored = window.setFrameUsingName(settingsWindowFrameName)
            window.setFrameAutosaveName(settingsWindowFrameName)
            if !restored { window.center() }
        } else {
            window.center()
        }
        settingsWindow = window
        if makeSettingsContent == nil { updateWindowTitle(for: activeModel.selectedSection) }
        // Enforce the expanded/hidden width and restore the remembered expanded
        // width if the autosaved frame was captured while MAX was hidden.
        windowSizer.apply(panelVisible: isMaxPanelVisible, to: window)
        return window
    }

    private func positionOnVisibleScreen(_ window: NSWindow) {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let minWidth = SettingsWindowMetrics.minContentWidth(maxPanelVisible: isMaxPanelVisible)
        var frame = window.frame
        frame.size.width = max(min(frame.width, visible.width), minWidth)
        frame.size.height = min(frame.size.height, visible.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        if frame != window.frame { window.setFrame(frame, display: false) }
    }
}

@main
enum MessagingBridgeEntry {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.dropFirst().first == "--offline-account-bundle-probe" {
            guard args.count == 3 else { exit(2) }
            do {
                try BridgeSession.checkOfflineBundle(
                    .main, scratch: URL(fileURLWithPath: args[2], isDirectory: true))
                print("BUNDLE_NATIVE_INIT_OK")
                return
            } catch {
                fputs("BUNDLE_NATIVE_INIT_FAILED\n", stderr)
                exit(1)
            }
        }
        let app = NSApplication.shared
        app.mainMenu = makeMainMenu()
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    // These responder-chain shortcuts remain available to the configuration
    // window now that SwiftUI no longer supplies the application menu.
    private static func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let app = main.addItem(withTitle: "", action: nil, keyEquivalent: "")
        let appItems = NSMenu()
        appItems.addItem(withTitle: L10n.text("quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        app.submenu = appItems

        let edit = main.addItem(withTitle: L10n.text("edit"), action: nil, keyEquivalent: "")
        let editItems = NSMenu(title: L10n.text("edit"))
        editItems.addItem(withTitle: L10n.text("undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editItems.addItem(withTitle: L10n.text("redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editItems.addItem(.separator())
        editItems.addItem(withTitle: L10n.text("cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editItems.addItem(withTitle: L10n.text("copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editItems.addItem(withTitle: L10n.text("paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editItems.addItem(withTitle: L10n.text("select_all"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.submenu = editItems

        let window = main.addItem(withTitle: L10n.text("window"), action: nil, keyEquivalent: "")
        let windowItems = NSMenu(title: L10n.text("window"))
        windowItems.addItem(withTitle: L10n.text("close_window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.submenu = windowItems
        return main
    }
}

private struct MainWindowView: View {
    /// Passed explicitly by `AppDelegate`; `NSApp.delegate` is the SwiftUI
    /// adaptor and must not be used for window control.
    let appDelegate: AppDelegate
    @ObservedObject var model: Model
    @ObservedObject var account: AccountTwoRouteBridge
    @ObservedObject var accountJournal: AccountTwoRoutesJournal
    @ObservedObject var eventLog: EventLog
    @State private var displayedPair: BridgePairReference?
    @State private var exportedAccountJournalPath = ""
    @State private var pairEditorPresented = false
    @State private var editingPairID: UUID?
    @State private var draftMAX = ""
    @State private var draftTG = ""

    @State private var forgetAccountCredentialsPresented = false
    @State private var forgetBotTokenPresented = false
    @State private var editingAccountCredentials = false

    private func bridgeStatus(_ phase: BridgePhase) -> some View {
        let color: Color
        switch phase {
        case .running: color = .green
        case .recovering, .waiting: color = .orange
        case .error: color = .red
        case .stopped: color = .secondary
        }
        return Label(phase.title, systemImage: phase.symbol)
            .font(.headline)
            .foregroundStyle(color)
    }

    private func serviceStatus(_ name: String, icon: String, fallback: String,
                               connection: String, groups: GroupAvailability) -> some View {
        HStack(alignment: .top, spacing: 8) {
            SwiftUI.Group {
                if let url = L10n.resources.url(forResource: icon, withExtension: "svg"),
                   let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    Image(systemName: fallback)
                }
            }
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline.bold())
                Text(connection)
                Text(groups.title)
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func bridgeHelp(_ mode: AccountTwoRoutes.Mode) -> some View {
        DisclosureGroup(L10n.text("help")) { bridgeHelpContent(mode) }
    }

    private func bridgeHelpContent(_ mode: AccountTwoRoutes.Mode) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if mode == .account {
                Text(L10n.text("the_bridge_connects_to_your_telegram_account"))
                Text(L10n.text("sign_in_to_max_create_an_application"))
                Text(L10n.text("each_account_must_belong_to_its_selected"))
                Text(L10n.text("the_bridge_forwards_new_messages_and_supported"))
                Text(L10n.text("the_bridge_sends_static_telegram_webp_stickers"))
                Text(L10n.text("webm_and_tgs_stickers_animated_webp_and"))
            } else {
                Text(L10n.text("the_bridge_uses_a_dedicated_telegram_bot"))
                Text(L10n.text("create_a_bot_in_botfather_connect_its"))
                Text(L10n.text("give_the_bot_and_the_max_account"))
                Text(L10n.text("the_bridge_forwards_new_messages_and_supported_2"))
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 6)
    }

    private var pairTitle: String {
        let maxTitle = model.maxGroups.first(where: { $0.id == model.maxID })?.title
        let tgTitle = model.tgGroups.first(where: { $0.id == model.tgID })?.title
        if let maxTitle, let tgTitle { return "\(maxTitle) ↔ \(tgTitle)" }
        return L10n.text("no_pair_selected")
    }

    var body: some View {
        SettingsWindowContent(isMaxPanelVisible: model.maxPanelVisible) {
            TabView(selection: $model.selectedSection) {
                ForEach(AppSection.allCases) { section in
                    sectionContent(section)
                        .tabItem { Text(section.title) }
                        .tag(section)
                }
            }
        } panel: {
            MaxPanel(web: model.max)
        }
        .environment(\.locale, L10n.current.language.locale)
        .onReceive(appDelegate.$pairDetail) { displayedPair = $0 }
        .onChange(of: model.selectedSection) { _, section in appDelegate.updateWindowTitle(for: section) }
        .alert(L10n.text("stop_the_1_bridge_and_switch_to_2", modeTitle(for: model.selectedMode), modeTitle(for: model.pendingModeSwitch)), isPresented: modeSwitchConfirmationBinding) {
            Button(L10n.text("stop_and_switch"), role: .destructive) { model.confirmModeSwitch() }
            Button(L10n.text("cancel"), role: .cancel) { model.cancelModeSwitch() }
        } message: {
            Text(L10n.text("the_new_mode_will_not_start_automatically"))
        }
        .sheet(item: $displayedPair, onDismiss: { appDelegate.dismissPair() }) { id in
            pairDetails(id)
        }
    }

    private var modeSwitchConfirmationBinding: Binding<Bool> {
        Binding(get: { model.pendingModeSwitch != nil },
                set: { if !$0 { model.cancelModeSwitch() } })
    }

    private func modeTitle(for mode: AccountTwoRoutes.Mode?) -> String {
        guard let mode else { return "" }
        return mode == .account ? AccountTwoRoutes.Mode.account.title : AccountTwoRoutes.Mode.bot.title
    }

    private func pairDetails(_ id: BridgePairReference) -> some View {
        let pair = BridgeMenuPresentation(model: model).pairs.first { $0.id == id }
        return VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("group_pair")).font(.headline)
            if let pair {
                Text(pair.title).textSelection(.enabled)
                Label(pair.status, systemImage: pair.active ? "checkmark.circle.fill" : "circle")
                if case .account(let pairID) = id,
                   let index = account.pairs.firstIndex(where: { $0.id == pairID }) {
                    Text(account.routeStatus[index])
                    Text(L10n.text("forwarded_1_skipped_2", account.sent[index], account.skipped[index]))
                } else if case .experimental(let index) = id {
                    Text(model.experimentalRouteStatus[index])
                    Text(L10n.text("forwarded_1_skipped_2", model.experimentalSent[index], model.experimentalSkipped[index]))
                } else if pair.active {
                    Text(L10n.text("forwarded_this_session_1", model.sessionRelayCount))
                }
            } else {
                Text(L10n.text("this_pair_is_no_longer_available"))
            }
            HStack {
                Spacer()
                Button(L10n.text("close")) { displayedPair = nil }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 350)
    }

    @ViewBuilder
    private func sectionContent(_ section: AppSection) -> some View {
        switch section {
        case .bridge:
            if model.runtimeMode == .account {
                accountPane
            } else {
                botPane
            }
        case .settings: preferencesPane
        case .journal: journalPane
        case .help: helpPane
        }
    }

    private var bridgePane: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.text("telegram_bot")).font(.title2.bold())
            accountSection(L10n.text("bridge_status")) {
                bridgeStatus(model.botBridgePhase)
                if !model.canStopBotBridge, let reason = model.startBlockedReason {
                    Text(reason).font(.callout).foregroundStyle(.secondary)
                }
                if model.botBridgePhase == .error {
                    Text(L10n.text("check_both_connections_before_restarting"))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if model.experimentalEnabled {
                Divider()
                Text(L10n.text("two_route_experiment_1", model.experimentalRunning ? L10n.text("running") : L10n.text("stopped")))
                    .font(.headline)
                Text(model.experimentalStatus)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text("selected_pair")).font(.headline)
                Text(pairTitle).font(.body)
                Text(L10n.text("forwarded_this_session_1", model.sessionRelayCount)).monospacedDigit()
                if let last = model.lastSuccessfulRelayAt {
                    Text(L10n.text("last_successful_transfer_1", L10n.date(last)))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(L10n.text("no_successful_transfers_in_this_session")).font(.caption).foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Button(L10n.text("start")) { model.enqueueStart { await model.start() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.canStopBotBridge || !model.canStart)
                Button(L10n.text("stop")) { model.stopByUser() }
                    .disabled(!model.canStopBotBridge)
                Button(L10n.text("restart")) { model.enqueueStart { await model.restartBotBridge() } }
                    .disabled(!model.canRestartBotBridge)
            }
            HStack(spacing: 8) {
                Button(L10n.text("edit_connection")) { model.settingsPane = .connections }
                Button(model.maxPanelVisible ? L10n.text("hide_max") : L10n.text("show_max")) {
                    appDelegate.setMaxPanelVisible(!model.maxPanelVisible)
                }
            }

            Spacer(minLength: 8)
        }
    }

    private var settingsTabEntries: [NarrowTabBar<SettingsPane>.Entry] {
        let panes = SettingsPane.allCases.filter { $0 != .experimental || model.experimentalEnabled }
        return panes.map { .init(item: $0, title: $0.tabTitle, fullTitle: $0.title) }
    }

    private var botPane: some View {
        NarrowPaneScaffold(tabs: NarrowTabBar(entries: settingsTabEntries, selection: $model.settingsPane)) {
            switch model.settingsPane {
            case .status:
                bridgePane
            case .connections:
                connectionsSettings
            case .automation:
                automationSettings
            case .telegram:
                telegramSettings
            case .experimental:
                experimentalSettings
            }
        }
    }

    private var connectionsSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("connections")).font(.title2.bold())
            serviceStatus("MAX", icon: "max", fallback: "bubble.left.fill",
                          connection: model.maxConnectionState.title,
                          groups: model.botMaxAvailability)
            Text(L10n.text("sign_in_to_max_in_the_panel"))
                .font(.callout)
            HStack {
                Button(L10n.text("open_or_reload_max")) { model.openMAX() }.disabled(model.running || model.busy)
                Button(L10n.text("load_max_groups")) { Task { await model.refreshGroups() } }.disabled(!model.maxReady || model.running || model.busy)
            }
            Button(L10n.text("open_saved_max_group")) { model.openSavedMaxGroup() }.disabled(model.savedMaxID == nil || model.running)
            Text(L10n.text("opening_a_chat_can_mark_messages_as"))
                .font(.caption).foregroundStyle(.secondary)
            Picker(L10n.text("max_group"), selection: $model.maxID) {
                Text(L10n.text("select_a_group")).tag("")
                ForEach(model.maxGroups) { Text($0.title).tag($0.id) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(model.running || model.busy)
            Divider()
            serviceStatus("Telegram", icon: "telegram", fallback: "paperplane.fill",
                          connection: model.botConnectionTitle, groups: model.botTelegramAvailability)
            Picker(L10n.text("saved_connection"), selection: $model.connectionID) {
                Text(L10n.text("new_connection")).tag(UUID?.none)
                ForEach(model.connections) { Text($0.title).tag(Optional($0.id)) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(model.running || model.busy)
            .onChange(of: model.connectionID) { _, newValue in model.selectConnection(newValue) }
            HStack {
                Button(L10n.text("save_current_pair")) { model.saveConnection() }.disabled(!model.canSaveConnection || model.running || model.busy)
                Button(L10n.text("new")) { model.newConnection() }.disabled(model.running || model.busy)
                Button(L10n.text("delete")) { model.deleteConnection() }.disabled(model.connectionID == nil || model.running || model.busy)
            }
            Text(L10n.text("a_bot_can_belong_to_multiple_telegram"))
                .font(.caption).foregroundStyle(.secondary)
            Picker(L10n.text("telegram_group"), selection: $model.tgID) {
                Text(L10n.text("select_a_group")).tag("")
                ForEach(model.tgGroups) { Text($0.title).tag($0.id) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(model.running || model.busy)
            Button(L10n.text("load_telegram_groups")) { Task { await model.discover() } }
                .disabled(!model.hasTelegram || model.running || model.busy)
            Text(L10n.text("add_the_bot_to_the_telegram_group"))
                .font(.callout)
        }
    }

    /// Experimental UI exists only when launched with --experimental-two-routes.
    /// All four IDs come from explicit picker selection of discovered groups.
    private var experimentalSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("experiment_two_routes_for_text_and_media")).font(.title2.bold())
            Text(L10n.text("the_experimental_two_routes_flag_enables_this"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(L10n.text("telegram_to_max_text_photos_videos_files"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(L10n.text("telegram_attachments_over_20_mb_and_max"))
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(L10n.text("refresh_max_groups")) { Task { await model.refreshGroups() } }
                    .disabled(!model.maxReady || model.experimentalRunning || model.busy)
                Button(L10n.text("load_telegram_groups")) { Task { await model.discover() } }
                    .disabled(!model.hasTelegram || model.experimentalRunning || model.busy)
            }
            experimentalPairControls(index: 0, label: "A")
            experimentalPairControls(index: 1, label: "B")
            HStack {
                Button(L10n.text("save_two_pairs")) { model.saveExperimentalPairs() }
                    .disabled(!model.experimentalCanSave || model.experimentalRunning || model.busy)
                Button(L10n.text("delete_pairs")) { model.clearExperimentalPairs() }
                    .disabled(model.experimentalPairs.isEmpty || model.experimentalRunning)
            }
            Divider()
            HStack {
                Button(model.experimentalRunning ? L10n.text("stop_experiment") : L10n.text("start_experiment")) {
                    if model.experimentalRunning { model.stopExperimentalByUser() }
                    else { model.enqueueStart { await model.startExperimental() } }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.experimentalRunning ? false : !model.experimentalCanStart)
            }
            Text(model.experimentalStatus).fixedSize(horizontal: false, vertical: true)
            ForEach(0..<2, id: \.self) { index in
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.experimentalRouteStatus[index]).font(.caption)
                    Text(L10n.text("forwarded_1_media_skipped_2", model.experimentalSent[index], model.experimentalSkipped[index]))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func experimentalPairControls(index: Int, label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.text("pair_1", label)).font(.headline)
            Picker("MAX \(label)", selection: Binding(
                get: { model.experimentalMaxIDs[index] },
                set: { model.experimentalMaxIDs[index] = $0 }
            )) {
                Text(L10n.text("select_a_group")).tag("")
                ForEach(model.maxGroups) { Text($0.title).tag($0.id) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Picker("Telegram \(label)", selection: Binding(
                get: { model.experimentalTGIDs[index] },
                set: { model.experimentalTGIDs[index] = $0 }
            )) {
                Text(L10n.text("select_a_group")).tag("")
                ForEach(model.tgGroups) { Text($0.title).tag($0.id) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(model.experimentalRunning || model.busy)
    }

    private var accountPane: some View {
        configurationScrollView(destinations: [.connections, .pairs]) {
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.text("telegram_account_mode")).font(.title2.bold())
                accountControls
                accountConnections.id(BridgeWindowDestination.connections)
                accountPairs.id(BridgeWindowDestination.pairs)
                accountMediaCache
            }
            .padding(16)
        }
        .sheet(isPresented: $pairEditorPresented) { pairEditor }
    }

    private var accountMediaCache: some View {
        accountSection(L10n.text("attachment_cache")) {
            Text(account.cacheLocation.path)
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Picker(L10n.text("cache_limit"), selection: Binding(get: { account.cacheQuota }, set: { quota in
                Task { await account.setCachePolicy(quota: quota, ttl: account.cacheTTLDays) }
            })) {
                ForEach(AccountTwoRouteBridge.cacheQuotas, id: \.self) { Text(L10n.text("size_mib", $0)).tag($0) }
            }
            .disabled(account.cacheMaintaining)
            Picker(L10n.text("keep_files_for"), selection: Binding(get: { account.cacheTTLDays }, set: { ttl in
                Task { await account.setCachePolicy(quota: account.cacheQuota, ttl: ttl) }
            })) {
                ForEach(AccountTwoRouteBridge.cacheTTLDays, id: \.self) { Text(L10n.days($0)).tag($0) }
            }
            .disabled(account.cacheMaintaining)
            Text(account.cacheUsage.map { L10n.text("used_space_1", L10n.bytes($0)) } ?? L10n.text("cache_usage_unavailable"))
                .font(.caption)
            HStack {
                Button(L10n.text("refresh_usage")) { account.refreshCacheUsage() }
                Button(L10n.text("clear_cache")) { Task { await account.maintainCache(clear: true) } }
            }
            .disabled(account.cacheMaintaining)
            if !account.cacheStatus.isEmpty {
                Text(account.cacheStatus).font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { account.refreshCacheUsage() }
    }

    private var accountControls: some View {
        accountSection(L10n.text("bridge_status")) {
            bridgeStatus(account.phase)
            if account.phase == .waiting && account.running {
                Text(L10n.text("waiting_for_connections")).font(.callout)
            } else {
                Text(account.launchStartPending ? account.launchStartStatus : account.status)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button(L10n.text("start")) { model.enqueueStart { await account.start() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(account.canStop || !account.canStart)
                Button(L10n.text("stop")) { account.stopByUser() }
                    .disabled(!account.canStop)
                Button(L10n.text("restart")) { model.enqueueStart { await account.restart() } }
                    .disabled(!account.canRestart)
            }
            if !account.canStop, !account.transitioning, let reason = account.startBlockedReason {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var accountConnections: some View {
        accountSection(L10n.text("connections")) {
            serviceStatus("MAX", icon: "max", fallback: "bubble.left.fill",
                          connection: model.maxConnectionState.title, groups: account.maxAvailability)
            if model.canRevealMaxPanel {
                Button(model.maxPanelVisible ? L10n.text("hide_sign_in_panel") : L10n.text("sign_in_to_max")) {
                    appDelegate.setMaxPanelVisible(!model.maxPanelVisible)
                }
                Text(L10n.text("the_max_panel_closes_automatically_after_sign"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !model.maxReady, let title = model.maxPageLoad.title {
                Text(title).font(.caption).foregroundStyle(.secondary)
            }
            if !model.maxReady, model.maxPageLoad.canRetry {
                Button(L10n.text("retry_loading_max")) { model.retryAccountMAXPage() }
            }
            if case .recovering(_, waiting: true) = model.maxPageLoad {
                Button(L10n.text("cancel_automatic_retry")) { model.cancelAccountMAXPageRecovery() }
            }
            Divider()
            serviceStatus("Telegram", icon: "telegram", fallback: "paperplane.fill",
                          connection: account.telegramConnectionTitle, groups: account.telegramAvailability)
            if !account.libraryLoaded {
                if account.standaloneRunning {
                    Text(L10n.text("close_the_separate_telegram_account_app_to"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button(L10n.text("connect_telegram_account")) { account.initialize() }
            } else {
                Text(account.authPrompt).font(.caption)
                if account.authStep == "waitTdlibParameters" {
                    Link(L10n.text("get_api_id_and_api_hash"), destination: URL(string: "https://my.telegram.org/apps")!)
                    accountCredentialFields
                        .disabled(!account.canApplyParameters)
                    Toggle(L10n.text("remember_on_this_mac"), isOn: $account.rememberCredentials)
                        .disabled(!account.canApplyParameters)
                    Button(L10n.text("apply_parameters")) { account.applyCredentials() }
                        .disabled(!account.canApplyParameters || account.apiIDText.isEmpty || account.apiHashText.isEmpty)
                }
                if account.submittingParameters || account.pendingAuth != nil {
                    Text(L10n.text("waiting_for_telegram")).font(.caption).foregroundStyle(.secondary)
                }
                if !account.inputPlaceholder.isEmpty {
                    SecureField(account.inputPlaceholder, text: $account.inputText).textFieldStyle(.roundedBorder)
                    Button(L10n.text("send_2")) { account.submitCurrentInput() }
                        .disabled(!account.canSubmitInput)
                }
            }
            if !account.telegramStatus.isEmpty {
                Text(account.telegramStatus).font(.caption).foregroundStyle(.secondary)
            }
            accountCredentialSettings
        }
    }

    private var accountCredentialFields: some View {
        VStack(spacing: 6) {
            SecureField("api_id", text: $account.apiIDText).textFieldStyle(.roundedBorder)
            SecureField("api_hash", text: $account.apiHashText).textFieldStyle(.roundedBorder)
        }
    }

    private var accountCredentialSettings: some View {
        VStack(alignment: .leading, spacing: 6) {
            credentialStatus(saved: account.savedCredentials.isSaved, error: account.savedCredentials.error)
            if account.authStep == "ready" {
                DisclosureGroup(L10n.text("remember_on_this_mac"), isExpanded: $editingAccountCredentials) {
                    accountCredentialFields
                    Text(L10n.text("the_app_checks_the_new_credentials_at"))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(account.savedCredentials.isSaved ? L10n.text("replace_saved_credentials") : L10n.text("save_credentials")) {
                        if account.saveCredentialsForNextLaunch() { editingAccountCredentials = false }
                    }
                    .disabled(account.apiIDText.isEmpty || account.apiHashText.isEmpty)
                }
                .onChange(of: editingAccountCredentials) { _, isExpanded in
                    if !isExpanded { account.apiIDText = ""; account.apiHashText = "" }
                }
            }
            if account.savedCredentials.isSaved || account.savedCredentials.error != nil {
                Button(L10n.text("forget_saved_credentials"), role: .destructive) {
                    forgetAccountCredentialsPresented = true
                }
                .disabled(account.submittingParameters)
            }
        }
        .alert(L10n.text("forget_saved_credentials_2"), isPresented: $forgetAccountCredentialsPresented) {
            Button(L10n.text("forget"), role: .destructive) { account.forgetCredentials() }
            Button(L10n.text("cancel"), role: .cancel) {}
        } message: {
            Text(L10n.text("this_removes_api_id_and_api_hash"))
        }
    }

    private func credentialStatus(saved: Bool, error: String?, isBotToken: Bool = false) -> some View {
        SwiftUI.Group {
            if let error { Text(error).foregroundStyle(.red) }
            else if isBotToken { Text(saved ? L10n.text("bot_token_saved") : L10n.text("no_saved_bot_token")) }
            else { Text(saved ? L10n.text("credentials_saved_in_keychain") : L10n.text("no_saved_credentials")) }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var accountPairs: some View {
        accountSection(L10n.text("group_pairs")) {
            ViewThatFits(in: .horizontal) {
                HStack { accountGroupLoaders }
                VStack(alignment: .leading) { accountGroupLoaders }
            }
            if account.groupDiagnosticsEnabled && !account.groupDiagnosticLines.isEmpty {
                Text(account.localizedGroupDiagnostics)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            if account.pairs.isEmpty {
                Text(L10n.text("add_a_pair_with_one_max_group"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            let activePairs = account.activePairIDs
            ForEach(Array(account.pairs.enumerated()), id: \.element.id) { index, pair in
                let active = activePairs.contains(pair.id)
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text(pair.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                    if active {
                        Label(L10n.text("active_pair"), systemImage: "checkmark.circle.fill")
                            .font(.caption.bold()).foregroundStyle(.green)
                    }
                    Text(account.routeStatus[index]).font(.caption)
                    Text(L10n.text("forwarded_1_skipped_2", account.sent[index], account.skipped[index]))
                        .font(.caption).foregroundStyle(.secondary)
                    if account.deliveryUncertain.indices.contains(index), account.deliveryUncertain[index] {
                        HStack {
                            Button(L10n.text("confirmed_not_delivered_retry")) {
                                account.retryUncertainDelivery(index: index)
                            }
                            Button(L10n.text("confirmed_delivered_remove")) {
                                account.discardUncertainDelivery(index: index)
                            }
                        }
                        .font(.caption)
                    }
                    HStack {
                        Button(L10n.text("edit_pair")) { editPair(pair) }
                        Button(L10n.text("delete"), role: .destructive) { account.removePair(id: pair.id) }
                    }
                    .disabled(!account.canEditPairs)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(active ? Color.green.opacity(0.13) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6))
            }
            Button(L10n.text("add_pair"), systemImage: "plus") { editPair(nil) }
                .disabled(!account.canEditPairs)
            if account.wantsRunning && !account.running && !account.transitioning {
                Text(L10n.text("changing_pairs_cancels_automatic_bridge_recovery"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var accountGroupLoaders: some View {
        Button(L10n.text("load_max_groups")) { Task { await model.refreshGroups() } }
            .disabled(!account.canRefreshMAXGroups)
        Button(L10n.text("load_telegram_groups")) { Task { await account.refreshTelegramGroups() } }
            .disabled(!account.canRefreshTelegramGroups)
    }

    private func editPair(_ pair: AccountPair?) {
        account.cancelLaunchStart()
        editingPairID = pair?.id
        draftMAX = pair?.maxID ?? ""
        draftTG = pair?.tgID ?? ""
        pairEditorPresented = true
    }

    private var pairEditor: some View {
        let otherPairs = account.pairs.filter { $0.id != editingPairID }
        let maxOptions = account.maxGroups.filter { group in !otherPairs.contains { $0.maxID == group.id } }
        let tgOptions = account.groups.filter { group in !otherPairs.contains { $0.tgID == group.id } }
        return VStack(alignment: .leading, spacing: 12) {
            Text(editingPairID == nil ? L10n.text("new_pair") : L10n.text("edit_pair_2")).font(.headline)
            Picker(L10n.text("max_group"), selection: $draftMAX) {
                Text(L10n.text("select_a_group")).tag("")
                if !draftMAX.isEmpty, !maxOptions.contains(where: { $0.id == draftMAX }) {
                    Text(L10n.text("saved_group_unavailable")).tag(draftMAX)
                }
                ForEach(maxOptions) { Text($0.title).tag($0.id) }
            }
            Picker(L10n.text("telegram_group"), selection: $draftTG) {
                Text(L10n.text("select_a_group")).tag("")
                if !draftTG.isEmpty, !tgOptions.contains(where: { $0.id == draftTG }) {
                    Text(L10n.text("saved_group_unavailable")).tag(draftTG)
                }
                ForEach(tgOptions) { Text($0.title).tag($0.id) }
            }
            if maxOptions.isEmpty || tgOptions.isEmpty {
                Text(L10n.text("select_an_unused_group_on_each_side"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(L10n.text("cancel")) { pairEditorPresented = false }.keyboardShortcut(.cancelAction)
                Button(L10n.text("save")) {
                    if account.savePair(id: editingPairID, maxID: draftMAX, tgID: draftTG) {
                        pairEditorPresented = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!account.canSavePair(id: editingPairID, maxID: draftMAX, tgID: draftTG))
            }
        }
        .padding(20)
        .frame(width: 350)
    }

    private var accountJournalPane: some View {
        accountSection(L10n.text("event_journal")) {
            if accountJournal.isEmpty {
                Text(L10n.text("no_events_yet")).font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(accountJournal.entries.suffix(20).reversed()) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(L10n.date(entry.timestamp)) · \(entry.event.displayText)")
                            .font(.system(.caption, design: .monospaced))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(entry.level.title)
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Button(L10n.text("refresh")) { account.journal.refresh() }
                Button(L10n.text("copy")) { model.copyAccountJournal() }
                Button(L10n.text("export")) {
                    exportedAccountJournalPath = model.exportAccountJournal()?.path ?? L10n.text("could_not_write_file")
                }
            }
            if !exportedAccountJournalPath.isEmpty {
                Text(L10n.text("export_1", exportedAccountJournalPath))
                    .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text(L10n.text("storage_1_up_to_300_events_or", accountJournal.url.path))
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func accountSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .windowBackgroundColor)))
    }

    private var automationSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("automation")).font(.title2.bold())
            loginLaunchSettings
            Toggle(L10n.text("start_the_bridge_when_the_app_opens"), isOn: Binding(get: { model.autoRelay }, set: { model.setAutoRelay($0) }))
            Toggle(L10n.text("recover_automatically_after_sleep_or_failures"), isOn: Binding(get: { model.autoRecover }, set: { model.setAutoRecover($0) }))
            Toggle(L10n.text("open_the_selected_max_group_automatically"), isOn: Binding(get: { model.autoOpenChat }, set: { model.setAutoOpenChat($0) }))
            Text(L10n.text("opens_the_saved_max_group_on_launch"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var telegramSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("telegram_bot")).font(.title2.bold())
            Text(model.botConnectionTitle)
            credentialStatus(saved: model.savedBotToken.isSaved, error: model.savedBotToken.error, isBotToken: true)
            VStack(alignment: .leading, spacing: 8) {
                SecureField(model.hasTelegram ? L10n.text("new_telegram_bot_token") : L10n.text("telegram_bot_token"), text: $model.token)
                    .textFieldStyle(.roundedBorder)
                Toggle(L10n.text("remember_on_this_mac"), isOn: $model.rememberBotToken)
                Button(model.hasTelegram ? L10n.text("replace_token") : L10n.text("connect_bot")) {
                    Task { await model.connectTelegram() }
                }
                .disabled(model.token.isEmpty)
                if !model.hasTelegram && model.savedBotToken.isSaved {
                    Button(L10n.text("connect_saved_bot")) { Task { await model.restoreAndConnect() } }
                }
                if model.savedBotToken.isSaved || model.savedBotToken.error != nil {
                    Button(L10n.text("forget_saved_bot_token"), role: .destructive) {
                        forgetBotTokenPresented = true
                    }
                }
            }
            .disabled(!model.canManageBotCredentials)
            Text(model.status).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .alert(L10n.text("forget_saved_bot_token_question"), isPresented: $forgetBotTokenPresented) {
            Button(L10n.text("forget"), role: .destructive) { model.deleteToken() }
            Button(L10n.text("cancel"), role: .cancel) {}
        } message: {
            Text(L10n.text("this_removes_the_token_from_keychain_a"))
        }
    }

    private var preferencesPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(L10n.text("settings")).font(.title2.bold())
                Picker(L10n.text("app_language"), selection: $model.preferredLanguage) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(language.selfName).tag(language)
                    }
                }
                if model.preferredLanguage != L10n.current.language {
                    Text(L10n.text("the_language_will_change_after_restarting_the"))
                        .font(.caption).foregroundStyle(.secondary)
                }

                Picker(L10n.text("telegram_mode"), selection: Binding(
                    get: { model.pendingModeSwitch ?? model.selectedMode },
                    set: { model.selectMode($0) }
                )) {
                    Text(AccountTwoRoutes.Mode.account.title).tag(AccountTwoRoutes.Mode.account)
                    Text(AccountTwoRoutes.Mode.bot.title).tag(AccountTwoRoutes.Mode.bot)
                }
                Text(L10n.text("the_mode_changes_take_effect_immediately_the_new_mode_never_starts_automatically"))
                    .font(.caption).foregroundStyle(.secondary)

                Picker(L10n.text("forward_signature"), selection: $model.forwardSignature) {
                    ForEach(ForwardSignature.allCases) { signature in
                        Text(signature.pickerTitle).tag(signature)
                    }
                }
                Text(L10n.text("forward_signature_example_1", model.forwardSignature.exampleText))
                    .font(.caption).foregroundStyle(.secondary)

                if model.runtimeMode == .account {
                    loginLaunchSettings
                    Toggle(L10n.text("start_the_telegram_account_bridge_when_the"), isOn: Binding(
                        get: { account.autoStartOnLaunch }, set: { account.setAutoStartOnLaunch($0) }
                    ))
                    .toggleStyle(.checkbox)
                    Text(account.launchStartStatus)
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    DisclosureGroup(L10n.text("bot_api_diagnostics")) { developerInformation }
                }
                Text(L10n.text("messaging_bridge_1_2", AppMetadata.version, AppMetadata.build))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }

    private var journalPane: some View {
        ScrollView {
            SwiftUI.Group {
                if model.accountEnabled { accountJournalPane }
                else { journalInformation }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }

    private var helpPane: some View {
        ScrollView {
            accountSection(L10n.text("help")) { bridgeHelpContent(model.runtimeMode) }
                .padding(16)
        }
    }

    private func configurationScrollView<Content: View>(
        destinations: Set<BridgeWindowDestination>, @ViewBuilder content: () -> Content
    ) -> some View {
        let pane = content()
        return ScrollViewReader { proxy in
            ScrollView { pane }
                .onReceive(appDelegate.$windowDestination) { destination in
                    guard let destination, destinations.contains(destination) else { return }
                    DispatchQueue.main.async { proxy.scrollTo(destination, anchor: .top) }
                }
        }
    }

    private var loginLaunchSettings: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(L10n.text("open_the_app_when_signing_in_to"), isOn: Binding(
                get: { model.autoStart }, set: { model.setAutoStart($0) }
            ))
            .toggleStyle(.checkbox)
            .disabled(model.loginItemNeedsApproval)
            Text(model.loginItemStatusText).font(.caption).foregroundStyle(.secondary)
            if let error = model.loginItemError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            if model.hasLegacyLoginAgent {
                Text(L10n.text("a_launchagent_from_an_older_version_is"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.loginItemNeedsApproval {
                Button(L10n.text("open_login_items_settings")) { model.showLoginItemSettings() }
            }
            if model.hasLegacyLoginAgent || model.loginItemNeedsApproval {
                Button(L10n.text("turn_off_launch_at_login")) { model.setAutoStart(false) }
            }
        }
        .onAppear { model.refreshLoginItemStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshLoginItemStatus()
        }
    }

    private var journalInformation: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("event_journal")).font(.title2.bold())
            if eventLog.entries.isEmpty {
                Text(L10n.text("no_events_yet")).foregroundStyle(.secondary)
            } else {
                ForEach(eventLog.entries.reversed()) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(L10n.date(entry.timestamp)) · \(entry.level.title)")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(entry.event.displayText)
                    }
                    .padding(.vertical, 4)
                    Divider()
                }
            }
            HStack {
                Button(L10n.text("copy")) { model.copyEventLog() }
                Button(L10n.text("clear")) { model.clearEventLog() }
            }
        }
    }

    private var developerInformation: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.text("developer")).font(.title2.bold())
            Text(L10n.text("sanitized_diagnostics")).foregroundStyle(.secondary)
            Text(model.status).fixedSize(horizontal: false, vertical: true)
            Text(L10n.text("max_1_events_2_ready_events_3", model.maxConnectionState.title, model.maxEvents, model.readyCount, model.maxGroups.count))
            Text(L10n.text("javascript_startup_1_socket_2_sign_in", model.jsStart, model.jsSocket, model.jsAuth))
            Text(L10n.text("socket_host_1", model.jsHost.isEmpty ? "—" : model.jsHost))
            Text(L10n.text("recovery_1_2", model.autoRecover ? L10n.text("on") : L10n.text("off"), model.recovering ? L10n.text("active_attempt_1", model.recoveryAttempt) : L10n.text("none")))
            Text(L10n.text("journal_entries_1", eventLog.count))
            Text(L10n.text("journal_file_1", eventLog.url.path)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Button(L10n.text("copy_diagnostics")) { model.copyDiagnostics() }
                Button(L10n.text("copy_journal")) { model.copyEventLog() }
                Button(L10n.text("clear_journal")) { model.clearEventLog() }
            }
        }
    }
}
