import XCTest
@testable import TelegramAccountCore

/// Моковые цели: проверяется политика «один ручной вызов», не реальная отправка.
final class SendPolicyTests: XCTestCase {
    private let mockTargetShown = true

    func testMockSendRequiresShownTargetAndExplicitConfirmation() {
        var noTarget = SendGate(targetShown: false)
        XCTAssertFalse(noTarget.claim(userConfirmed: true))
        XCTAssertFalse(noTarget.used)

        var withTarget = SendGate(targetShown: mockTargetShown)
        XCTAssertFalse(withTarget.claim(userConfirmed: false), "без нажатия кнопки отправки нет")
        XCTAssertFalse(withTarget.used)
        XCTAssertTrue(withTarget.claim(userConfirmed: true))
        XCTAssertTrue(withTarget.used)
    }

    func testMockSecondSendRejected() {
        var gate = SendGate(targetShown: mockTargetShown)
        XCTAssertTrue(gate.claim(userConfirmed: true))
        XCTAssertFalse(gate.claim(userConfirmed: true))
    }

    func testMockSendRequestTargetsShownChat() {
        let json = TDLibRequests.sendMessage(chatID: -42, text: "MOCK_TEXT")
        XCTAssertTrue(json.contains("\"chat_id\":-42"))
        XCTAssertTrue(json.contains("\"@type\":\"sendMessage\""))
        XCTAssertTrue(json.contains("\"@type\":\"inputMessageText\""))
        XCTAssertFalse(json.contains("viewMessages"))
    }
}
