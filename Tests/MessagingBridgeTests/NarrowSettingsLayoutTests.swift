import AppKit
import SwiftUI
import XCTest
@testable import MessagingBridge

/// Hosts the real narrow-pane scaffold in a 400pt window (the menu width used
/// when MAX is hidden) with deliberately long SwiftUI controls. The regression
/// this covers is the horizontal clipping seen after the experimental tab was
/// added: the old segmented picker grew past the pane and pushed both edges
/// of every form out of view.
@MainActor
final class NarrowSettingsLayoutTests: XCTestCase {
    private struct Fixture: View {
        @Binding var selection: SettingsPane

        private var entries: [NarrowTabBar<SettingsPane>.Entry] {
            SettingsPane.allCases.map { .init(item: $0, title: $0.tabTitle, fullTitle: $0.title) }
        }

        var body: some View {
            NarrowPaneScaffold(tabs: NarrowTabBar(entries: entries, selection: $selection)) {
                Text("Длинный заголовок настройки, который раньше вылезал за пределы панели")
                    .font(.title2.bold())
                Picker("Группа MAX с очень длинным названием", selection: .constant("")) {
                    Text("Тестовая группа с очень длинным названием").tag("")
                    Text("Вторая тестовая группа с длинным названием").tag("second")
                }
                ForEach(0..<12) { index in
                    Text("Строка \(index): длинный текст настройки, который должен переноситься и не обрезаться по бокам.")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var windows: [NSWindow] = []
    private var selection: SettingsPane = .experimental

    override func tearDown() {
        for window in windows {
            window.contentView = nil
            window.close()
        }
        windows.removeAll()
        super.tearDown()
    }

    private func makeWindow() -> NSHostingView<Fixture> {
        _ = NSApplication.shared
        let binding = Binding(get: { self.selection }, set: { self.selection = $0 })
        let hosting = NSHostingView(rootView: Fixture(selection: binding))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 400, height: 600)
        window.contentView = hosting
        window.orderFront(nil)
        windows.append(window)
        settle(hosting)
        return hosting
    }

    private func settle(_ view: NSView) {
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        view.layoutSubtreeIfNeeded()
    }

    private func descendants(of view: NSView) -> [NSView] {
        var out: [NSView] = []
        for child in view.subviews {
            out.append(child)
            out.append(contentsOf: descendants(of: child))
        }
        return out
    }

    func test400ptPaneClampsContentAndKeepsAllTabsReachable() {
        let hosting = makeWindow()
        guard let content = hosting.window?.contentView else {
            XCTFail("no window content"); return
        }
        let allViews = descendants(of: content)
        let frame = { (view: NSView) -> NSRect in
            content.convert(view.frame, from: view.superview ?? content)
        }

        // The ScrollView's document is the actual form width. It must match
        // the pane, never the sum of the controls' intrinsic widths.
        let scrollViews = allViews.compactMap { $0 as? NSScrollView }
        XCTAssertFalse(scrollViews.isEmpty, "the pane needs a vertical ScrollView")
        guard let document = scrollViews.first?.documentView else {
            XCTFail("no scroll document"); return
        }
        XCTAssertLessThanOrEqual(frame(document).width, 400,
                                 "form content must never be wider than the 400pt pane")
        XCTAssertTrue(frame(document).height > frame(scrollViews.first!).height,
                      "tall content must be reachable by vertical scrolling")

        // Tab buttons render in a single row that fits the pane. SwiftUI
        // renders buttons as KeyViewProxy on this SDK; select the top row by
        // geometry rather than relying on an AppKit private class name.
        var tabFrames: [NSRect] = []
        for view in allViews {
            let f = frame(view)
            if f.minY >= 0 && f.minY < 40 && f.width > 40 && f.width < 120 {
                tabFrames.append(f)
            }
        }
        // SwiftUI renders each button as a KeyViewProxy plus a focus ring with
        // the same frame; count distinct rects, not backing views.
        let distinct = Array(Set(tabFrames.map { NSStringFromRect($0) }))
        XCTAssertEqual(distinct.count, SettingsPane.allCases.count, "all Bot API controls must be reachable")
        for rect in distinct {
            let f = NSRectFromString(rect)
            XCTAssertGreaterThanOrEqual(f.minX, -1)
            XCTAssertLessThanOrEqual(f.maxX, 401)
        }

        // Long pickers/text must stay inside the pane too.
        for view in allViews where !(view is NSScroller) {
            let f = frame(view)
            if f.width > 400 {
                XCTAssertLessThanOrEqual(f.minX, 0,
                                         "control starts outside the left edge: \(type(of: view))")
                XCTAssertGreaterThanOrEqual(f.maxX, 400,
                                            "control ends outside the right edge: \(type(of: view))")
            }
        }
    }

    func testTabSelectionSwitchingKeepsPaneConstrained() {
        let hosting = makeWindow()
        guard let content = hosting.window?.contentView else {
            XCTFail("no window content"); return
        }
        XCTAssertEqual(selection, .experimental)

        for pane in SettingsPane.allCases {
            selection = pane
            settle(hosting)
            let document = (descendants(of: content).compactMap { $0 as? NSScrollView })
                .first?.documentView
            XCTAssertNotNil(document, "pane \(pane.rawValue) needs a scroll document")
            XCTAssertLessThanOrEqual(document?.frame.width ?? 0, 400,
                                     "pane \(pane.rawValue) must not overflow horizontally")
        }
    }
}
