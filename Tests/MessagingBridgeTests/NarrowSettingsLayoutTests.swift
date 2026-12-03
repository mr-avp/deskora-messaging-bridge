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
        @ObservedObject var state: FixtureState
        let recordTabFrames: ([SettingsPane: CGRect]) -> Void

        private var entries: [NarrowTabBar<SettingsPane>.Entry] {
            SettingsPane.allCases.map { .init(item: $0, title: $0.tabTitle, fullTitle: $0.title) }
        }

        var body: some View {
            let tabs = NarrowTabBar(entries: entries, selection: $state.selection)
                .overlayPreferenceValue(NarrowTabBounds<SettingsPane>.self) { bounds in
                    GeometryReader { proxy in
                        Color.clear
                            .allowsHitTesting(false)
                            .onGeometryChange(for: [SettingsPane: CGRect].self) { _ in
                                bounds.mapValues { proxy[$0] }
                            } action: { recordTabFrames($0) }
                    }
                }
            NarrowPaneScaffold(tabs: tabs) {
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

    private final class FixtureState: ObservableObject {
        @Published var selection: SettingsPane = .experimental
    }

    private var windows: [NSWindow] = []
    private let state = FixtureState()
    private var tabFrames: [SettingsPane: CGRect] = [:]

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
        let hosting = NSHostingView(rootView: Fixture(state: state) { [weak self] in self?.tabFrames = $0 })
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

        // A button can have separate key-view and focus-ring frames in AppKit.
        // Measure the SwiftUI button bounds so neither can count as a tab.
        XCTAssertEqual(Set(tabFrames.keys), Set(SettingsPane.allCases))
        let ordered = SettingsPane.allCases.compactMap { tabFrames[$0] }
        for f in ordered {
            XCTAssertGreaterThan(f.width, 40)
            XCTAssertGreaterThan(f.height, 0)
            XCTAssertGreaterThanOrEqual(f.minX, 0)
            XCTAssertLessThanOrEqual(f.maxX, content.bounds.width)
            XCTAssertGreaterThanOrEqual(f.minY, 0)
            XCTAssertLessThanOrEqual(f.maxY, frame(scrollViews.first!).minY)
            XCTAssertEqual(f.midY, ordered.first?.midY ?? -1)
        }
        for (left, right) in zip(ordered, ordered.dropFirst()) {
            XCTAssertLessThanOrEqual(left.maxX, right.minX)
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
        XCTAssertEqual(state.selection, .experimental)

        for pane in SettingsPane.allCases {
            state.selection = pane
            settle(hosting)
            let document = (descendants(of: content).compactMap { $0 as? NSScrollView })
                .first?.documentView
            XCTAssertNotNil(document, "pane \(pane.rawValue) needs a scroll document")
            XCTAssertLessThanOrEqual(document?.frame.width ?? 0, 400,
                                     "pane \(pane.rawValue) must not overflow horizontally")
        }
    }
}
