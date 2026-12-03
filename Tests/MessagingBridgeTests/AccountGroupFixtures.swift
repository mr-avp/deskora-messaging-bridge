import Foundation
import TelegramAccountCore
@testable import MessagingBridge

enum AccountGroupFixtures {
    static let ready = #"{"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateReady"}}"#
    static let connected = #"{"@type":"updateConnectionState","state":{"@type":"connectionStateReady"}}"#
    static let offline = #"{"@type":"updateConnectionState","state":{"@type":"connectionStateWaitingForNetwork"}}"#
    static let authLost = #"{"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateWaitPhoneNumber"}}"#

    static func loadRequest(_ json: String) -> (extra: String, list: String)? {
        guard let request = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              request["@type"] as? String == "loadChats",
              let extra = request["@extra"] as? String,
              let list = (request["chat_list"] as? [String: Any])?["@type"] as? String else { return nil }
        return (extra, list)
    }

    static func groupPage(_ extra: String, error: Int? = nil) -> String {
        if let error { return #"{"@type":"error","code":\#(error),"@extra":"\#(extra)"}"# }
        return #"{"@type":"ok","@extra":"\#(extra)"}"#
    }

    static func addGroup(_ index: Int, to session: BridgeSession, archive: Bool = false) {
        let list = archive ? "chatListArchive" : "chatListMain"
        session.processIncoming(#"{"@type":"updateSupergroup","supergroup":{"id":\#(index),"status":{"@type":"chatMemberStatusMember"}}}"#)
        session.processIncoming(#"{"@type":"updateNewChat","chat":{"id":"-100\#(index)","title":"Telegram \#(index)","type":{"@type":"chatTypeSupergroup","supergroup_id":\#(index),"is_channel":false},"last_message":{"id":10},"chat_lists":[]}}"#)
        session.processIncoming(#"{"@type":"updateChatAddedToList","chat_id":"-100\#(index)","chat_list":{"@type":"\#(list)"}}"#)
    }

    static func maxGroups(_ count: Int) -> [Group] {
        (0..<count).map { Group(id: "-200\($0 + 1)", title: "MAX \($0 + 1)") }
    }
}
