import AppKit
import Combine
import SwiftUI
import ViewerCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model: AppModel
    private let isTrying: Bool
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private var timer: Timer?
    private var ticks = 0
    private var setupWasShown = false
    private var windows: [String: NSWindow] = [:]

    init(tryFolder: URL? = nil) {
        model = AppModel(tryFolder: tryFolder)
        isTrying = tryFolder != nil
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.menu()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // A fixed name, so that macOS remembers the place in the menu bar
        if !isTrying { item.autosaveName = Preferences.identity }
        item.button?.image = Glyph.menuBar(.normal)
        item.button?.target = self
        item.button?.action = #selector(toggle)

        let content = NSHostingController(rootView: PopoverView(model: model))
        content.sizingOptions = .preferredContentSize
        popover.contentViewController = content
        popover.behavior = .transient
        popover.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(updateVisibility),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: nil)

        model.onChange = { [weak self] in self?.updateIcon() }
        model.openReview = { [weak self] in
            self?.show("review", title: "Review scrobbles", resizable: true) { ReviewView(model: $0) }
        }
        model.openSettings = { [weak self] in self?.show("settings", title: "Lastest.fm settings") { SettingsView(model: $0) } }
        model.openAbout = { [weak self] in self?.show("about", title: "About Lastest.fm", plain: true) { _ in AboutView() } }

        model.openSetup = { [weak self] in self?.show("setup", title: "Set up Lastest.fm", plain: true) { FirstRunView(model: $0) } }
        model.closeSetup = { [weak self] in self?.windows["setup"]?.close() }
        model.openMove = { [weak self] in self?.show("move", title: "Move from the Python version") { MoveView(model: $0) } }

        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        timer.tolerance = 3
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        model.launch()
    }

    /// The approval page of Last.fm is in the browser, so coming back can mean that access was given.
    func applicationDidBecomeActive(_ notification: Notification) { model.finishSignIn(quietly: true) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await model.shutDown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Every 30 seconds while something is open. The icon must also change while everything is closed, but the
    /// scrobbler runs every 10 minutes, so then every 2 minutes is enough.
    private func tick() {
        ticks += 1
        model.lookForNewVersion()
        if popover.isShown || windows.values.contains(where: \.isVisible) || ticks % 4 == 0 { model.refresh() }
    }

    /// Opening the app a second time. On a full menu bar macOS leaves items out, and then this is the only way in.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !popover.isShown { toggle() }
        return false
    }

    /// Without a visible item there is nothing for the popover to point at.
    private var itemIsVisible: Bool {
        guard let window = item.button?.window else { return false }
        return window.frame.height > 0 && window.occlusionState.contains(.visible)
    }

    func popoverWillShow(_ notification: Notification) { model.isVisible = true }
    func popoverDidClose(_ notification: Notification) { updateVisibility() }

    /// The popover and the window with the same content can be closed, or be behind something else.
    @objc private func updateVisibility() {
        let inPopover = popover.isShown && popover.contentViewController?.view.window?.occlusionState.contains(.visible) == true
        let visible = inPopover || windows["main"]?.occlusionState.contains(.visible) == true
        if model.isVisible != visible { model.isVisible = visible }
        let review = windows["review"]?.occlusionState.contains(.visible) == true
        if model.reviewIsVisible != review { model.reviewIsVisible = review }
    }

    private func updateIcon() {
        // The first run opens by itself, once
        if model.native?.needsSetup == true, !setupWasShown, !isTrying {
            setupWasShown = true
            model.openSetup()
        }
        let image = Glyph.menuBar(model.icon)
        item.button?.image = image
        item.button?.toolTip = model.failure ?? model.status.map(Words.headline) ?? "Lastest.fm"
    }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown { return popover.performClose(nil) }
        model.actionMessage = nil
        guard itemIsVisible else {
            return show("main", title: "Lastest.fm", plain: true) { PopoverView(model: $0) }
        }
        model.refresh()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate()
        popover.contentViewController?.view.window?.makeKey()
    }

    private func show<V: View>(_ name: String, title: String, resizable: Bool = false, plain: Bool = false,
                               _ view: (AppModel) -> V) {
        popover.performClose(nil)
        if windows[name] == nil {
            let content = NSHostingController(rootView: view(model))
            // A window of a fixed size follows its content; a resizable one only gets a smallest size.
            content.sizingOptions = resizable ? .minSize : .preferredContentSize
            let window = NSWindow(contentViewController: content)
            if resizable { window.setContentSize(NSSize(width: 560, height: 480)) }
            window.title = title
            window.styleMask = resizable ? [.titled, .closable, .miniaturizable, .resizable] : [.titled, .closable]
            // The content says what it is: no bar and no title, only the close button.
            window.titlebarAppearsTransparent = plain
            window.titleVisibility = plain ? .hidden : .visible
            window.isMovableByWindowBackground = plain
            window.isReleasedWhenClosed = false
            window.center()
            windows[name] = window
        }
        model.refresh()
        NSApp.activate()
        windows[name]?.makeKeyAndOrderFront(nil)
    }

    /// An app without a Dock icon still needs these for the keyboard: paste in a text field, close a window.
    private static func menu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [(String, Selector, String)]) {
            let menu = NSMenu(title: title), holder = NSMenuItem()
            for (name, action, key) in items { menu.addItem(withTitle: name, action: action, keyEquivalent: key) }
            holder.submenu = menu
            main.addItem(holder)
        }
        add("Lastest.fm", [("Quit Lastest.fm", #selector(NSApplication.terminate(_:)), "q")])
        add("Edit", [("Undo", Selector(("undo:")), "z"), ("Cut", #selector(NSText.cut(_:)), "x"),
                     ("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"),
                     ("Select all", #selector(NSText.selectAll(_:)), "a")])
        add("Window", [("Close", #selector(NSWindow.performClose(_:)), "w")])
        return main
    }
}
