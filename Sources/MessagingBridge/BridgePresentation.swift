import Foundation

enum BridgePhase: Equatable {
    case stopped, waiting, running, recovering, error

    var title: String {
        switch self {
        case .stopped: return L10n.text("bridge_stopped")
        case .waiting: return L10n.text("bridge_waiting")
        case .running: return L10n.text("bridge_running")
        case .recovering: return L10n.text("bridge_recovering")
        case .error: return L10n.text("bridge_error")
        }
    }

    var symbol: String {
        switch self {
        case .stopped: return "stop.circle"
        case .waiting: return "clock"
        case .running: return "play.circle.fill"
        case .recovering: return "arrow.clockwise.circle"
        case .error: return "exclamationmark.triangle"
        }
    }
}

enum GroupLoadState: Equatable {
    case waiting, loading, loaded(Date), failed

    var isFresh: Bool {
        guard case .loaded(let date) = self else { return false }
        let age = Date().timeIntervalSince(date)
        return age >= 0 && age < 300
    }
}

struct GroupAvailability {
    let count: Int?
    var state: GroupLoadState = .waiting

    var title: String {
        switch state {
        case .loading: return L10n.text("loading_groups")
        case .failed: return L10n.text("could_not_load_groups_try_loading_them")
        case .loaded, .waiting:
            if let count { return L10n.text("groups_available_to_relay_1", count) }
            return L10n.text("group_list_has_yet_to_load")
        }
    }
}

enum ServiceConnection: Equatable {
    case connected, connecting, disconnected, authenticationRequired, error

    var title: String {
        switch self {
        case .connected: return L10n.text("connected_2")
        case .connecting: return L10n.text("connecting")
        case .disconnected: return L10n.text("disconnected")
        case .authenticationRequired: return L10n.text("sign_in_required")
        case .error: return L10n.text("connection_error")
        }
    }
}
