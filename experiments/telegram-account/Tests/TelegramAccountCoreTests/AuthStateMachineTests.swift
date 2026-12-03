import XCTest
@testable import TelegramAccountCore

/// Все данные помечены MOCK — это тесты машины состояний, не живая авторизация.
final class AuthStateMachineTests: XCTestCase {
    private func update(_ stateName: String) -> [String: Any] {
        ["@type": "updateAuthorizationState",
         "authorization_state": ["@type": stateName]]
    }

    func testMockSequenceFollowsDocumentedStates() {
        var machine = AuthStateMachine()
        XCTAssertEqual(machine.step, .waitTdlibParameters)

        XCTAssertEqual(machine.consume(update: update("authorizationStateWaitPhoneNumber")), .waitPhoneNumber)
        XCTAssertEqual(machine.step.inputKind, .phone)
        XCTAssertEqual(machine.consume(update: update("authorizationStateWaitCode")), .waitCode)
        XCTAssertEqual(machine.step.inputKind, .code)
        XCTAssertEqual(machine.consume(update: update("authorizationStateWaitPassword")), .waitPassword)
        XCTAssertEqual(machine.step.inputKind, .password)
        XCTAssertEqual(machine.consume(update: update("authorizationStateReady")), .ready)
        XCTAssertNil(machine.step.inputKind)
    }

    func testMockUnsupportedStatesDoNotInventActions() {
        var machine = AuthStateMachine()
        XCTAssertEqual(machine.consume(update: update("authorizationStateWaitRegistration")), .waitRegistration)
        XCTAssertNil(machine.step.inputKind)
        XCTAssertEqual(machine.consume(update: update("authorizationStateWaitPremiumPurchase")), .waitPremiumPurchase)
        XCTAssertNil(machine.step.inputKind)
        XCTAssertEqual(machine.consume(update: update("authorizationStateWaitOtherDeviceConfirmation")), .waitOtherDeviceConfirmation)
        XCTAssertNil(machine.step.inputKind)
        XCTAssertEqual(machine.consume(update: update("authorizationStateClosing")), .closing)
        XCTAssertNil(machine.step.inputKind)
    }

    func testEmailStatesRequireManualInputAndIgnorePayload() {
        var machine = AuthStateMachine()
        XCTAssertEqual(machine.consume(update: update("authorizationStateWaitEmailAddress")), .waitEmailAddress)
        XCTAssertEqual(machine.step.inputKind, .emailAddress)
        XCTAssertEqual(machine.consume(update: [
            "@type": "updateAuthorizationState",
            "authorization_state": ["@type": "authorizationStateWaitEmailCode", "code_info": "MOCK_EMAIL"]
        ]), .waitEmailCode)
        XCTAssertEqual(machine.step.inputKind, .emailCode)
        XCTAssertFalse(machine.step.prompt.contains("MOCK_EMAIL"))
    }

    func testMockDuplicateStateDoesNotEmitNewStep() {
        var machine = AuthStateMachine()
        XCTAssertEqual(machine.consume(update: update("authorizationStateWaitCode")), .waitCode)
        XCTAssertNil(machine.consume(update: update("authorizationStateWaitCode")))
    }

    func testMockUnrelatedUpdateIsIgnored() {
        var machine = AuthStateMachine()
        XCTAssertNil(machine.consume(update: ["@type": "updateNewMessage", "MOCK": "label"]))
        XCTAssertEqual(machine.step, .waitTdlibParameters)
    }
}
