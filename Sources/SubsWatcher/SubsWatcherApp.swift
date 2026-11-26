import AppKit
import Observation
import SwiftUI

@main
struct SubsWatcherApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        // The menu bar item and the Settings window are built in AppKit (see StatusMenu and
        // SettingsWindow); SwiftUI only needs a scene. A Settings scene here would show up as
        // a blank window on ⌘,, so use a menu bar extra that is never inserted.
        MenuBarExtra("Subs Watcher", isInserted: .constant(false)) { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusMenu: StatusMenu?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = AppModel()
        statusMenu = StatusMenu(model: model)
        Task { await model.start() }
    }
}

/// The menu bar item and its menu. Built with AppKit instead of SwiftUI's MenuBarExtra so the
/// menu can be rebuilt each time it opens and keep its native look.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private let model: AppModel
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var isOpen = false

    init(model: AppModel) {
        self.model = model
        super.init()
        statusItem.button?.image = Self.menuBarIcon
        menu.delegate = self
        menu.autoenablesItems = false
        // No item in the main menu uses the left state column, so drop its empty gutter.
        menu.showsStateColumn = false
        statusItem.menu = menu
    }

    private static let menuBarIcon: NSImage = {
        let image = Bundle.main.image(forResource: "MenuIcon")
            ?? NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: "Subs Watcher")!
        // Keep the glyph's aspect ratio (the SW mark is wider than tall).
        let height: CGFloat = 16
        let aspect = image.size.height > 0 ? image.size.width / image.size.height : 1
        image.size = NSSize(width: (height * aspect).rounded(), height: height)
        image.isTemplate = true
        return image
    }()

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        rebuild()
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === self.menu { isOpen = true }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === self.menu { isOpen = false }
    }

    // MARK: Building

    /// Rebuilds the items, and again whenever the model changes while the menu is open.
    private func rebuild() {
        withObservationTracking {
            menu.items = makeItems()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.isOpen else { return }
                self.rebuild()
            }
        }
    }

    private func makeItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = [disabled(model.statusTitle)]
        if let file = model.currentFile {
            items.append(disabled("Processing: \(file)"))
        }
        if let warning = model.quotaWarning {
            items.append(disabled(warning))
        }
        if !model.retryQueue.isEmpty {
            items.append(ActionItem("Retry Failed (\(model.retryQueue.count))") { [model] in model.retryFailed() })
        }

        items.append(.separator())

        let settings = ActionItem("Settings…") { [model] in SettingsWindow.shared.show(model: model) }
        settings.keyEquivalent = ","
        items.append(settings)

        items.append(.separator())

        let quit = ActionItem("Quit Subs Watcher") { NSApp.terminate(nil) }
        quit.keyEquivalent = "q"
        items.append(quit)
        return items
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }
}

/// A menu item that runs a closure when chosen.
@MainActor
final class ActionItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { handler() }
}
