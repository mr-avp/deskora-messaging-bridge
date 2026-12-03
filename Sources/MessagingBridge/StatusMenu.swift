import AppKit
import Combine

enum BridgePairReference: Hashable, Identifiable {
    case account(UUID), bot(UUID?), experimental(Int)

    var id: Self { self }
}

struct BridgeMenuPresentation: Equatable {
    struct Pair: Equatable {
        let id: BridgePairReference
        let title: String
        let status: String
        let active: Bool

        var menuTitle: String { "\(title) — \(status)" }
    }

    let bridge: String
    let max: String
    let telegram: String
    let needsMAXLogin: Bool
    let canStart: Bool
    let canStop: Bool
    let canRestart: Bool
    let pairs: [Pair]

    @MainActor
    init(model: Model) {
        max = L10n.text("service_status", "MAX", model.maxConnectionState.title)
        needsMAXLogin = model.needsMAXLoginInMenu
        if model.runtimeMode == .account {
            let account = model.account
            bridge = account.menuPhaseTitle
            telegram = L10n.text("service_status", "Telegram", account.telegramConnectionTitle)
            canStart = !account.canStop && account.canStart
            canStop = account.canStop
            canRestart = account.canRestart
            let activePairs = account.activePairIDs
            pairs = account.pairs.map { pair in
                let status: String
                if activePairs.contains(pair.id) { status = L10n.text("pair.active") }
                else if account.phase == .running { status = L10n.text("pair.error") }
                else { status = account.canStop ? L10n.text("pair.waiting") : L10n.text("pair.stopped") }
                return Pair(id: .account(pair.id), title: pair.title, status: status,
                            active: activePairs.contains(pair.id))
            }
        } else {
            let experimental = model.experimentalRunning
            let phase = model.botBridgePhase
            bridge = experimental ? L10n.text("experimental_bridge_running")
                : model.botBridgeStarting && phase == .waiting ? L10n.text("starting_the_bridge") : phase.title
            telegram = L10n.text("service_status", "Telegram", model.botConnectionTitle)
            canStart = !experimental && !model.canStopBotBridge && model.canStart
            canStop = experimental || model.canStopBotBridge
            canRestart = !experimental && model.canRestartBotBridge
            if experimental {
                pairs = model.experimentalPairs.enumerated().map { index, pair in
                    let active = model.experimentalActivePairIndices.contains(index)
                    return Pair(id: .experimental(index), title: pair.title,
                                status: active ? L10n.text("pair.active") : model.experimentalRouteStatus[index],
                                active: active)
                }
            } else {
                pairs = Self.botPairs(model: model)
            }
        }
    }

    @MainActor
    private static func botPairs(model: Model) -> [Pair] {
        let phase = model.botBridgePhase
        let selectedStatus = phase == .running ? L10n.text("pair.active") : model.canStopBotBridge ? L10n.text("pair.waiting") : L10n.text("pair.selected")
        let selected = model.connections.first {
            $0.maxID == model.maxID && $0.tgID == model.tgID
        }?.id
        var rows = model.connections.map { connection in
            Pair(id: .bot(connection.id), title: connection.title,
                 status: connection.id == selected ? selectedStatus : L10n.text("pair.saved"),
                 active: connection.id == selected && phase == .running)
        }
        if selected == nil, !model.maxID.isEmpty, !model.tgID.isEmpty {
            let max = model.maxGroups.first { $0.id == model.maxID }?.title ?? "MAX"
            let telegram = model.tgGroups.first { $0.id == model.tgID }?.title ?? "Telegram"
            rows.insert(Pair(id: .bot(nil), title: "\(max) ↔ \(telegram)", status: selectedStatus,
                             active: phase == .running), at: 0)
        }
        return rows
    }
}

@MainActor
final class BridgeStatusMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    private let pairMenu = NSMenu()
    private let bridgeStatus = NSMenuItem()
    private let maxStatus = NSMenuItem()
    private let telegramStatus = NSMenuItem()
    private var pairRows: [NSMenuItem] = []
    private var observations: Set<AnyCancellable> = []
    private var refreshPending = false
    private var lastPresentation: BridgeMenuPresentation?
    private let model: Model
    private weak var appDelegate: AppDelegate?

    private lazy var startItem = item(L10n.text("start_bridge"), action: #selector(start))
    private lazy var stopItem = item(L10n.text("stop_bridge"), action: #selector(stop))
    private lazy var restartItem = item(L10n.text("restart_bridge"), action: #selector(restart))
    private lazy var loginItem = item(L10n.text("menu.sign_in_to_max"), action: #selector(openMAXLogin))

    init(model: Model, appDelegate: AppDelegate) {
        self.model = model
        self.appDelegate = appDelegate
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        for row in [bridgeStatus, maxStatus, telegramStatus] {
            row.isEnabled = false
            menu.addItem(row)
        }
        menu.addItem(loginItem)
        menu.addItem(.separator())
        [startItem, stopItem, restartItem].forEach(menu.addItem)
        menu.addItem(.separator())

        let pairs = NSMenuItem(title: L10n.text("group_pairs"), action: nil, keyEquivalent: "")
        pairMenu.autoenablesItems = false
        pairMenu.addItem(.separator())
        pairMenu.addItem(item(L10n.text("manage_pairs"), action: #selector(openPairs)))
        menu.addItem(pairs)
        pairs.submenu = pairMenu
        pairs.isEnabled = true

        menu.addItem(item(L10n.text("menu.connections"), action: #selector(openConnections)))
        menu.addItem(.separator())
        menu.addItem(item(L10n.text("menu.settings"), action: #selector(openSettings), key: ","))
        menu.addItem(item(L10n.text("menu.journal"), action: #selector(openJournal)))
        menu.addItem(item(L10n.text("menu.help"), action: #selector(openHelp)))
        menu.addItem(.separator())
        menu.addItem(item(L10n.text("quit"), action: #selector(quit), key: "q"))

        model.objectWillChange.merge(with: model.account.objectWillChange)
            .sink { [weak self] in self?.scheduleRefresh() }
            .store(in: &observations)
        refresh()
    }

    func menuNeedsUpdate(_ menu: NSMenu) { refresh() }

    private func item(_ title: String, action: Selector, key: String = "") -> NSMenuItem {
        let row = NSMenuItem(title: title, action: action, keyEquivalent: key)
        row.target = self
        return row
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        // Published properties notify before mutation. Read the new snapshot
        // on the next run loop pass, even while AppKit is tracking the menu.
        RunLoop.main.perform(inModes: [.common, .eventTracking]) { [weak self] in
            MainActor.assumeIsolated {
                self?.refreshPending = false
                self?.refresh()
            }
        }
    }

    private func refresh() {
        let state = BridgeMenuPresentation(model: model)
        guard state != lastPresentation else { return }
        lastPresentation = state
        bridgeStatus.title = state.bridge
        maxStatus.title = state.max
        telegramStatus.title = state.telegram
        loginItem.isHidden = !state.needsMAXLogin
        startItem.isEnabled = state.canStart
        stopItem.isEnabled = state.canStop
        restartItem.isEnabled = state.canRestart

        let count = max(1, state.pairs.count)
        while pairRows.count > count { pairMenu.removeItem(pairRows.removeLast()) }
        while pairRows.count < count {
            let row = NSMenuItem()
            row.target = self
            pairMenu.insertItem(row, at: pairRows.count)
            pairRows.append(row)
        }
        for (index, row) in pairRows.enumerated() {
            let pair = state.pairs.isEmpty ? nil : state.pairs[index]
            row.title = pair?.menuTitle ?? L10n.text("no_saved_pairs")
            row.representedObject = pair?.id
            row.action = pair == nil ? nil : #selector(openPair(_:))
            row.isEnabled = pair != nil
            row.state = pair?.active == true ? .on : .off
        }
    }

    @objc private func openPair(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? BridgePairReference else { return }
        appDelegate?.showPair(id)
    }

    @objc func start() {
        model.enqueueStart { [self] in
            guard BridgeMenuPresentation(model: model).canStart else { return }
            if model.runtimeMode == .account { await model.account.start() }
            else { await model.start() }
        }
    }

    @objc func stop() {
        guard BridgeMenuPresentation(model: model).canStop else { return }
        if model.runtimeMode == .account { model.account.stopByUser() }
        else if model.experimentalRunning { model.stopExperimentalByUser() }
        else { model.stopByUser() }
    }

    @objc func restart() {
        model.enqueueStart { [self] in
            guard BridgeMenuPresentation(model: model).canRestart else { return }
            if model.runtimeMode == .account { await model.account.restart() }
            else { await model.restartBotBridge() }
        }
    }

    @objc private func openMAXLogin() { appDelegate?.showMAXLogin() }
    @objc private func openSettings() { appDelegate?.showWindow(at: .settings) }
    @objc private func openJournal() { appDelegate?.showWindow(at: .journal) }
    @objc private func openConnections() { appDelegate?.showWindow(at: .connections) }
    @objc private func openPairs() { appDelegate?.showWindow(at: .pairs) }
    @objc private func openHelp() { appDelegate?.showWindow(at: .help) }
    @objc private func quit() { NSApp.terminate(nil) }
}
