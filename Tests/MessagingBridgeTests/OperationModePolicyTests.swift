import WebKit
import XCTest
@testable import MessagingBridge

@MainActor
final class OperationModePolicyTests: XCTestCase {
    private let suite = "OperationMode." + UUID().uuidString
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("OperationMode-" + UUID().uuidString, isDirectory: true)
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeModel(max: MaxWeb? = nil) -> Model {
        Model(defaults: defaults,
              eventLog: EventLog(fileURL: directory.appendingPathComponent("events.jsonl")),
              max: max, accountJournal: AccountTwoRoutesJournal(fileURL: directory.appendingPathComponent("account.jsonl")))
    }

    func testInterfaceLanguageIsRememberedByNextModel() {
        let model = makeModel()
        XCTAssertEqual(model.preferredLanguage, .ru)
        let launchLanguage = L10n.current.language

        model.preferredLanguage = .en

        XCTAssertEqual(makeModel().preferredLanguage, .en)
        XCTAssertEqual(L10n.current.language, launchLanguage)
    }

    func testFreshLaunchShowsSingleBridgeTabAndDefaultsToAccountWithoutWritingAMode() {
        let model = makeModel()
        XCTAssertEqual(AppSection.allCases, [.bridge, .settings, .journal, .help])
        XCTAssertTrue(model.isSectionAvailable(.bridge))
        XCTAssertTrue(model.isSectionAvailable(.settings))
        XCTAssertTrue(model.isSectionAvailable(.journal))
        XCTAssertTrue(model.isSectionAvailable(.help))
        XCTAssertEqual(model.selectedSection, .bridge)
        XCTAssertEqual(model.runtimeMode, .account)
        XCTAssertEqual(model.runtimeSection, .bridge)
        XCTAssertFalse(model.account.running)
        XCTAssertNil(defaults.object(forKey: AccountTwoRoutes.modeKey))
    }

    func testSavedModeAndLegacyPairsSurviveUpgradeInOriginalOrder() throws {
        let pairs = [
            AccountPair(maxID: "-2002", tgID: "-1002", maxTitle: "Second", tgTitle: "Two"),
            AccountPair(maxID: "-2001", tgID: "-1001", maxTitle: "First", tgTitle: "One")
        ]
        let pairsData = try JSONEncoder().encode(pairs)
        let botData = try JSONEncoder().encode([
            BridgeConnection(maxID: "-3", tgID: "-4", title: "Bot")
        ])
        defaults.set(pairsData, forKey: AccountTwoRoutes.pairsKey)
        defaults.set(botData, forKey: "messaging-bridge.connections")
        defaults.set(true, forKey: "messaging-bridge.auto-open-chat")
        defaults.set(true, forKey: "messaging-bridge.auto-relay")
        AccountTwoRoutes.setMode(.account, defaults: defaults)

        let account = makeModel()
        XCTAssertEqual(account.account.pairs, pairs)
        XCTAssertNil(account.max.desiredChatID)
        XCTAssertFalse(account.account.wantsRunning)
        XCTAssertEqual(defaults.data(forKey: AccountTwoRoutes.pairsKey), pairsData)
        XCTAssertEqual(defaults.data(forKey: "messaging-bridge.connections"), botData)
        XCTAssertTrue(defaults.bool(forKey: "messaging-bridge.auto-open-chat"))
        XCTAssertTrue(defaults.bool(forKey: "messaging-bridge.auto-relay"))

        AccountTwoRoutes.setMode(.bot, defaults: defaults)
        let bot = makeModel()
        XCTAssertEqual(bot.runtimeMode, .bot)
        XCTAssertEqual(bot.selectedSection, .bridge)
        XCTAssertEqual(bot.max.desiredChatID, "-3")
        XCTAssertFalse(bot.account.libraryLoaded)
        XCTAssertTrue(bot.autoRelay)
        XCTAssertEqual(defaults.data(forKey: AccountTwoRoutes.pairsKey), pairsData)
    }

    func testModeSelectionPersistsImmediatelyAndFollowsTheBridgeTab() {
        let model = makeModel()
        XCTAssertNil(defaults.object(forKey: AccountTwoRoutes.modeKey))

        model.selectMode(.bot)
        XCTAssertEqual(model.runtimeMode, .bot)
        XCTAssertEqual(model.accountEnabled, false)
        XCTAssertEqual(model.selectedSection, .bridge)
        XCTAssertEqual(AccountTwoRoutes.currentMode(defaults: defaults), .bot)

        let relaunched = makeModel()
        XCTAssertEqual(relaunched.runtimeMode, .bot)
        XCTAssertEqual(relaunched.selectedSection, .bridge)

        model.selectMode(.account)
        XCTAssertEqual(model.runtimeMode, .account)
        XCTAssertEqual(model.accountEnabled, true)
        XCTAssertEqual(AccountTwoRoutes.currentMode(defaults: defaults), .account)
    }

    func testSelectingTheSameModeIsANoopAndClearsPendingConfirmation() {
        let model = makeModel()
        model.bridgeRunningOverride = { _ in true }
        model.pendingModeSwitch = .bot

        model.selectMode(.account)
        XCTAssertNil(model.pendingModeSwitch)
        XCTAssertEqual(model.runtimeMode, .account)
    }

    func testModeSwitchWhileBridgeRunningRequiresConfirmationAndCancelKeepsRuntime() {
        let model = makeModel()
        model.bridgeRunningOverride = { $0 == .account }

        model.selectMode(.bot)
        XCTAssertEqual(model.pendingModeSwitch, .bot)
        XCTAssertEqual(model.runtimeMode, .account)
        XCTAssertEqual(model.accountEnabled, true)
        XCTAssertEqual(AccountTwoRoutes.currentMode(defaults: defaults), .account)

        model.cancelModeSwitch()
        XCTAssertNil(model.pendingModeSwitch)
        XCTAssertEqual(model.runtimeMode, .account)

        // Re-arm and confirm: the runtime flips, the old bridge was stopped by
        // the user, and the new mode is never auto-started.
        model.selectMode(.bot)
        model.confirmModeSwitch()
        XCTAssertNil(model.pendingModeSwitch)
        XCTAssertEqual(model.runtimeMode, .bot)
        XCTAssertEqual(model.accountEnabled, false)
        XCTAssertEqual(AccountTwoRoutes.currentMode(defaults: defaults), .bot)
        XCTAssertFalse(model.account.running)
        XCTAssertFalse(model.running)
        XCTAssertFalse(model.account.enabled, "the account engine gate follows the selected mode")
        model.autoStartIfNeeded()
        XCTAssertFalse(model.account.running)
        XCTAssertFalse(model.running)
    }

    func testSwitchFromBotToAccountFlipsTheAccountGateOn() {
        AccountTwoRoutes.setMode(.bot, defaults: defaults)
        let bot = makeModel()
        XCTAssertFalse(bot.accountEnabled)

        bot.bridgeRunningOverride = { _ in false }
        bot.selectMode(.account)
        XCTAssertTrue(bot.accountEnabled)
        XCTAssertEqual(bot.runtimeMode, .account)
    }

    func testDataRetentionAcrossModeSwitches() throws {
        let pairs = [AccountPair(maxID: "-2002", tgID: "-1002", maxTitle: "Second", tgTitle: "Two")]
        let pairsData = try JSONEncoder().encode(pairs)
        let saved = BridgeConnection(maxID: "-3", tgID: "-4", title: "MAX ↔ TG", maxTitle: "MAX", tgTitle: "TG")
        let botKey = "messaging-bridge.connections"
        let botData = try JSONEncoder().encode([saved])
        defaults.set(pairsData, forKey: AccountTwoRoutes.pairsKey)
        defaults.set(botData, forKey: botKey)
        defaults.set(true, forKey: "messaging-bridge.auto-open-chat")

        let model = makeModel()
        XCTAssertEqual(model.runtimeMode, .account)
        model.selectMode(.bot)
        XCTAssertEqual(model.connections, [saved])
        XCTAssertEqual(model.connectionID, saved.id)
        XCTAssertEqual(model.max.desiredChatID, saved.maxID)
        XCTAssertEqual(BridgeMenuPresentation(model: model).pairs.count, 1)
        XCTAssertEqual(defaults.data(forKey: botKey), botData)

        model.maxGroups.append(Group(id: "-5", title: "New MAX"))
        model.tgGroups.append(Group(id: "-6", title: "New TG"))
        model.maxID = "-5"
        model.tgID = "-6"
        model.saveConnection()
        let updatedData = try XCTUnwrap(defaults.data(forKey: botKey))
        let updated = try JSONDecoder().decode([BridgeConnection].self, from: updatedData)
        XCTAssertEqual(updated.count, 2)
        XCTAssertEqual(updated.first, saved)
        model.selectMode(.account)
        XCTAssertNil(model.max.desiredChatID)
        XCTAssertEqual(model.account.pairs, pairs)
        XCTAssertEqual(defaults.data(forKey: AccountTwoRoutes.pairsKey), pairsData)
        model.selectMode(.bot)
        XCTAssertEqual(model.connections, updated)
        XCTAssertEqual(defaults.data(forKey: botKey), updatedData)
    }

    func testExistingMAXViewAndStoreUseCurrentModesDocumentScript() {
        AccountTwoRoutes.setMode(.bot, defaults: defaults)
        let max = ModeTestWeb()
        let model = makeModel(max: max)
        let view = model.max.view
        let store = view.configuration.websiteDataStore
        let controller = view.configuration.userContentController
        func assertDiscovery(_ enabled: Bool, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(model.max.view === view, file: file, line: line)
            XCTAssertTrue(model.max.view.configuration.websiteDataStore === store, file: file, line: line)
            XCTAssertEqual(controller.userScripts.count, 1, file: file, line: line)
            XCTAssertEqual(controller.userScripts.first?.source.contains("const bridgeAccountGroupDiscovery = true;"),
                           enabled, file: file, line: line)
        }

        assertDiscovery(false)
        max.autoLoad()
        XCTAssertEqual(max.loads, 1)
        model.selectMode(.account)
        assertDiscovery(true)
        XCTAssertEqual(max.loads, 2)
        model.selectMode(.bot)
        assertDiscovery(false)
        XCTAssertEqual(max.loads, 3)
    }

    func testUnrecognisedPersistedModeRetainsHistoricalBotFallback() {
        defaults.set("nonsense", forKey: AccountTwoRoutes.modeKey)
        XCTAssertEqual(makeModel().runtimeMode, .bot)
        XCTAssertEqual(defaults.string(forKey: AccountTwoRoutes.modeKey), "nonsense")
    }
}

@MainActor
private final class ModeTestWeb: MaxWeb {
    private let store = WKWebsiteDataStore.nonPersistent()
    override var websiteDataStore: WKWebsiteDataStore { store }
    private(set) var loads = 0
    override func load() { loads += 1 }
}
