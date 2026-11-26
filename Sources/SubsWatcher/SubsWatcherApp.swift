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
        MenuBarExtra("SubsWatcher", isInserted: .constant(false)) { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel?
    private var statusMenu: StatusMenu?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = AppModel()
        self.model = model
        statusMenu = StatusMenu(model: model)
        Task { await model.start() }
    }

    /// Clicking the Dock icon opens Settings, since the app has no main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let model { SettingsWindow.shared.show(model: model) }
        return false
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
    private let badge = BadgeDot()
    private var pulse: Timer?
    private var pulsePhase = 0

    init(model: AppModel) {
        self.model = model
        super.init()
        if let button = statusItem.button {
            button.image = Self.menuBarIcon
            button.addSubview(badge)
            // Top-right corner of the glyph. Auto Layout's y grows downward.
            NSLayoutConstraint.activate([
                badge.widthAnchor.constraint(equalToConstant: BadgeDot.size),
                badge.heightAnchor.constraint(equalToConstant: BadgeDot.size),
                badge.centerXAnchor.constraint(equalTo: button.centerXAnchor, constant: Self.menuBarIcon.size.width / 2 - 1),
                badge.centerYAnchor.constraint(equalTo: button.centerYAnchor, constant: -Self.menuBarIcon.size.height / 2 + 2),
            ])
        }
        menu.delegate = self
        menu.autoenablesItems = false
        // No item in the main menu uses the left state column, so drop its empty gutter.
        menu.showsStateColumn = false
        statusItem.menu = menu
        updateIcon()
    }

    // MARK: Menu bar icon

    /// A red dot while videos are waiting on a retry; the glyph pulses while one is processed.
    private func updateIcon() {
        withObservationTracking {
            let hasFailures = !model.failures.isEmpty
            let busy = model.isProcessing
            badge.isHidden = !hasFailures
            setPulsing(busy)
            statusItem.button?.toolTip = [
                busy ? model.currentFile.map { "Working on \($0)" } : nil,
                hasFailures ? "\(model.failures.count) videos missing subtitles" : nil,
            ].compactMap(\.self).joined(separator: "\n").nilIfEmpty
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateIcon() }
        }
    }

    private func setPulsing(_ on: Bool) {
        guard on != (pulse != nil) else { return }
        pulse?.invalidate()
        pulse = nil
        pulsePhase = 0
        statusItem.button?.image = Self.menuBarIcon
        guard on else { return }
        let timer = Timer(timeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pulsePhase = (self.pulsePhase + 1) % Self.pulseFrames.count
                self.statusItem.button?.image = Self.pulseFrames[self.pulsePhase]
            }
        }
        RunLoop.main.add(timer, forMode: .common)  // Keep animating while the menu is open.
        pulse = timer
    }

    /// The glyph fading out and back in over ~1.6 s (24 frames at 15 fps).
    private static let pulseFrames: [NSImage] = (0..<24).map { i in
        let t = Double(i) / 24
        let alpha = 0.3 + 0.7 * (0.5 + 0.5 * cos(2 * .pi * t))
        let base = menuBarIcon
        let frame = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha)
            return true
        }
        frame.isTemplate = true
        return frame
    }

    private static let menuBarIcon: NSImage = {
        let image = Bundle.main.image(forResource: "MenuIcon")
            ?? NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: "SubsWatcher")!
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
            let more = model.pendingCount > 0 ? " (+\(model.pendingCount) more)" : ""
            items.append(disabled("Working on: \(file)\(more)"))
        }
        if let warning = model.quotaWarning {
            items.append(disabled(warning))
        }
        if !model.failures.isEmpty {
            items.append(.separator())
            items.append(failuresItem())
            items.append(ActionItem("Try Again") { [model] in model.retryAll() })
            items.append(ActionItem("Clear List") { [model] in model.dismissAll() })
        }

        items.append(.separator())

        let settings = ActionItem("Settings…") { [model] in SettingsWindow.shared.show(model: model) }
        settings.keyEquivalent = ","
        items.append(settings)

        items.append(.separator())

        let quit = ActionItem("Quit SubsWatcher") { NSApp.terminate(nil) }
        quit.keyEquivalent = "q"
        items.append(quit)
        return items
    }

    /// "Missing Subtitles (9)" with a submenu per video: retry it, show it, or drop it from the list.
    private func failuresItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Missing Subtitles (\(model.failures.count))", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        submenu.showsStateColumn = false
        for video in model.failures {
            let status = "\(video.reason.label) · \(Self.retryDescription(model.nextRetry(for: video)))"
            let row = NSMenuItem(title: video.name, action: nil, keyEquivalent: "")
            row.toolTip = video.url.lastPathComponent
            if #available(macOS 14.4, *) {
                row.subtitle = status
            }
            let actions = NSMenu()
            actions.autoenablesItems = false
            actions.showsStateColumn = false
            actions.items = [
                disabled(status),
                .separator(),
                ActionItem("Try Again") { [model] in model.retry(video) },
                ActionItem("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([video.url]) },
                ActionItem("Remove from List") { [model] in model.dismiss(video) },
            ]
            row.submenu = actions
            submenu.addItem(row)
        }
        item.submenu = submenu
        return item
    }

    /// "trying again in 5 h", "trying again Thu 21:00", "trying again soon".
    private static func retryDescription(_ date: Date) -> String {
        let seconds = date.timeIntervalSinceNow
        if seconds < 60 { return "trying again soon" }
        if seconds < 3600 { return "trying again in \(Int(seconds / 60)) min" }
        if Calendar.current.isDateInToday(date) || seconds < 6 * 3600 {
            return "trying again in \(Int((seconds / 3600).rounded())) h"
        }
        return "trying again " + date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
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

/// The red notification dot drawn over the menu bar glyph.
final class BadgeDot: NSView {
    static let size: CGFloat = 7

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemRed.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }

    // Clicks go through to the status item button underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
