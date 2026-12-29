import AppKit
import SwiftUI

/// The menu behind the gear. macOS often makes the app active only at the first click in the popover, and that closes
/// a menu that is already open. A SwiftUI menu opens during that click, so it was gone at once. See `MenuOpener`.
struct GearMenu: View {
    @ObservedObject var model: AppModel
    @State private var anchor = Anchor()
    @State private var opener = MenuOpener()

    var body: some View {
        Button { opener.open(popUp) } label: {
            Image(systemName: "gearshape").font(.system(size: 13)).symbolRenderingMode(.hierarchical)
        }
        .background(AnchorView(anchor: anchor))
        .fixedSize()
        .accessibilityLabel("Menu")
    }

    private func popUp() -> Bool {
        guard let view = anchor.view, view.window != nil else { return true }
        return Self.menu(model).popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 4 : -4), in: view)
    }

    static func menu(_ model: AppModel) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let check = Item("Check now") { model.checkNow() }
        check.isEnabled = !model.checking && (model.mode == .python ? model.dataFolder != nil : model.native?.needsSetup == false)
        menu.items = [check, .separator(), Item("Settings", model.openSettings), Item("About Lastest.fm", model.openAbout),
                      .separator(), Item("Quit") { NSApp.terminate(nil) }]
        return menu
    }

    final class Item: NSMenuItem {
        private let act: () -> Void

        init(_ title: String, _ act: @escaping () -> Void) {
            self.act = act
            super.init(title: title, action: #selector(choose), keyEquivalent: "")
            target = self
        }

        @available(*, unavailable) required init(coder: NSCoder) { fatalError("not used") }

        @objc private func choose() { act() }
    }

    final class Anchor { weak var view: NSView? }

    private struct AnchorView: NSViewRepresentable {
        let anchor: Anchor

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            anchor.view = view
            return view
        }

        func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
    }
}

/// Opens a menu when the app is active, and once more when becoming active closed it.
@MainActor
final class MenuOpener {
    /// How long to wait for macOS to make the app active. It may refuse, and then the menu opens anyway.
    static let patience = 0.3
    /// A menu that closed later than this was closed by the user.
    static let atOnce = 0.5

    private let isActive: () -> Bool
    private let activate: () -> Void
    private var activations = 0
    private var observer: (any NSObjectProtocol)?

    init(isActive: @escaping () -> Bool = { NSApp.isActive }, activate: @escaping () -> Void = { NSApp.activate() }) {
        self.isActive = isActive
        self.activate = activate
    }

    /// - popUp: shows the menu until it closes, and says whether something was chosen.
    func open(_ popUp: @escaping @MainActor () -> Bool) {
        guard observer == nil else { return }  // already on its way
        activations = 0
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.activations += 1 }
        }
        if !isActive() { activate() }
        wait(Self.patience, until: { [self] in isActive() || activations > 0 }) { [self] in
            let before = activations, start = ProcessInfo.processInfo.systemUptime
            guard !popUp(), ProcessInfo.processInfo.systemUptime - start < Self.atOnce else { return finish() }
            // The message that the app is active can come just after the menu has closed
            wait(0.1, until: { [self] in activations > before }) { [self] in
                if activations > before { _ = popUp() }
                finish()
            }
        }
    }

    private func finish() {
        observer.map(NotificationCenter.default.removeObserver)
        observer = nil
    }

    /// With a timer and not on the main queue: a menu that is open there would hold up everything else on it.
    private func wait(_ longest: Double, until done: @escaping @MainActor () -> Bool, then: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: 0.01, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                if done() || longest <= 0 { then() } else { self?.wait(longest - 0.01, until: done, then: then) }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }
}
