import Foundation

/// UI policy for the embedded MAX panel in the account two-route experiment.
///
/// In this mode the embedded MAX panel is an **authentication surface only**.
/// Before authentication it stays usable for login. The first real `ready`
/// (posted by `relay.js` after opcode 19/23 authentication) hides it once, and
/// no UI/menu action may reveal it again while that authenticated session is
/// alive. Only a confirmed auth rejection (`login-error`) offers it again.
/// A transport `disconnected` is not an auth loss: the panel stays hidden and
/// a reconnecting `ready` never exposes the authenticated messenger.
///
/// Pure and synchronous: no WebKit, no timers, no delays. Hiding only changes
/// window geometry / SwiftUI layout, so the very same WKWebView, socket and
/// relay stay alive.
@MainActor
struct MaxPanelAutoHidePolicy {
    enum Action: Equatable { case hide, show }

    /// True from a real authenticated `ready` until a confirmed auth loss.
    private(set) var authenticated = false
    /// Last visibility this policy requested.
    private var isHidden = false
    /// The single auto-hide for this authenticated session was consumed.
    private var didHideForSession = false

    /// MAX posted a real `ready`. Hide exactly once for this session. Repeated
    /// `ready` events (including a reconnect after a transport disconnect)
    /// never re-show or re-hide the panel.
    mutating func onReady() -> Action? {
        let wasAuthenticated = authenticated
        authenticated = true
        guard !wasAuthenticated, !didHideForSession else { return nil }
        didHideForSession = true
        guard !isHidden else { return nil }
        isHidden = true
        return .hide
    }

    /// The WebSocket transport closed. This is **not** a confirmed auth loss:
    /// keep the authentication state and panel visibility unchanged, so a
    /// reconnect cannot expose the authenticated messenger.
    mutating func onTransportDisconnect() -> Action? {
        guard authenticated else { return nil }
        return nil
    }

    /// Confirmed authentication loss (`login-error`, opcode 19/23 with an
    /// error). Re-arm auto-hide and offer the panel for a new login when it had
    /// been hidden. Before any successful auth this simply keeps the panel
    /// available, or re-offers it if the user had hidden it.
    mutating func onAuthenticationLost() -> Action? {
        let wasHidden = isHidden
        authenticated = false
        didHideForSession = false
        isHidden = false
        return wasHidden ? .show : nil
    }

    /// Whether a user/menu request may reveal the embedded panel.
    var canReveal: Bool { !authenticated }

    /// Explicit user action. Revealing is refused while MAX is authenticated;
    /// hiding is always accepted. Returns whether the request was accepted.
    @discardableResult
    mutating func onManualToggle(visible: Bool) -> Bool {
        guard visible else {
            isHidden = true
            return true
        }
        guard canReveal else { return false }
        isHidden = false
        return true
    }
}
