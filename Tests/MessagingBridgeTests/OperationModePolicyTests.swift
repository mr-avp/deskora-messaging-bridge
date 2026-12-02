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

    private func makeModel() -> Model {
        Model(defaults: defaults,
              eventLog: EventLog(fileURL: directory.appendingPathComponent("events.jsonl")),
              accountJournal: AccountTwoRoutesJournal(fileURL: directory.appendingPathComponent("account.jsonl")))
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
        let model = makeModel()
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
        let botData = try JSONEncoder().encode([BridgeConnection(maxID: "-3", tgID: "-4", title: "Bot")])
        defaults.set(pairsData, forKey: AccountTwoRoutes.pairsKey)
        defaults.set(botData, forKey: "messaging-bridge.connections")

        let model = makeModel()
        model.bridgeRunningOverride = { _ in false }
        model.selectMode(.bot)
        model.selectMode(.account)

        XCTAssertEqual(defaults.data(forKey: AccountTwoRoutes.pairsKey), pairsData)
        XCTAssertEqual(defaults.data(forKey: "messaging-bridge.connections"), botData)
        XCTAssertEqual(model.account.pairs, pairs)
    }

    func testUnrecognisedPersistedModeRetainsHistoricalBotFallback() {
        defaults.set("nonsense", forKey: AccountTwoRoutes.modeKey)
        XCTAssertEqual(makeModel().runtimeMode, .bot)
        XCTAssertEqual(defaults.string(forKey: AccountTwoRoutes.modeKey), "nonsense")
    }
}