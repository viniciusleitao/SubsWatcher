import AppKit
import SwiftUI

/// The Settings window, with General and Account tabs in the toolbar like other Mac apps.
/// Hosted in a plain NSWindow so the menu bar item can open and focus it directly.
@MainActor
final class SettingsWindow {
    static let shared = SettingsWindow()

    enum Tab: Int { case general, account }

    private var window: NSWindow?
    private var tabs: NSTabViewController?

    func show(model: AppModel, tab: Tab? = nil) {
        let window = self.window ?? makeWindow(model: model)
        self.window = window
        if let tab { tabs?.selectedTabViewItemIndex = tab.rawValue }
        NSApp.activate()
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow(model: AppModel) -> NSWindow {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        // The window takes its title from this; without it the window says "Untitled".
        tabs.title = "Settings"
        tabs.addTabViewItem(Self.tab("General", symbol: "gearshape", GeneralSettingsView(model: model)))
        tabs.addTabViewItem(Self.tab("Account", symbol: "person.crop.circle", AccountSettingsView(model: model)))
        self.tabs = tabs

        let window = NSWindow(contentViewController: tabs)
        window.title = "Settings"
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        return window
    }

    private static func tab(_ label: String, symbol: String, _ view: some View) -> NSTabViewItem {
        let host = NSHostingController(rootView: view)
        // Let each tab size the window to fit its content.
        host.sizingOptions = .preferredContentSize
        let item = NSTabViewItem(viewController: host)
        item.label = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        return item
    }
}

// MARK: - General

/// Watched folders, languages and Launch at Login.
struct GeneralSettingsView: View {
    let model: AppModel

    var body: some View {
        SettingsPage {
            SettingsSection("Watched Folders", subtitle: "New videos in these folders get subtitles.") {
                FolderList(model: model)
            }

            SettingsSection("Subtitle Languages", subtitle: "We try the top one first. Drag to change the order.") {
                LanguageList(model: model)
            }

            SettingsSection("General") {
                SettingsRow {
                    Text("Open at Login")
                } accessory: {
                    Toggle("Open at Login", isOn: Binding(
                        get: { model.launchAtLogin },
                        set: { model.setLaunchAtLogin($0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                }
                SettingsDivider()
                NotificationsRow(model: model)
            }
        }
        .onAppear { model.refreshNotificationPermission() }
    }

}

/// Whether notifications are on, with a way to turn them on when they're not.
private struct NotificationsRow: View {
    let model: AppModel

    var body: some View {
        SettingsRow {
            VStack(alignment: .leading, spacing: 2) {
                Text("Notifications")
                if let note {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } accessory: {
            switch model.notificationPermission {
            case .allowed:
                Text("On").foregroundStyle(.secondary)
            case .notAsked:
                Button("Allow…") { model.enableNotifications() }
            case .off:
                Button("Open System Settings…") { model.enableNotifications() }
            }
        }
    }

    private var note: String? {
        switch model.notificationPermission {
        case .allowed: nil
        case .notAsked: "Get a heads-up when subtitles arrive or can't be found."
        case .off: "Turn on Allow Notifications for Subs Watcher in System Settings."
        }
    }
}

/// The watched folders, one per row, with + and − buttons underneath like the language list.
private struct FolderList: View {
    let model: AppModel

    @State private var selection: URL?

    private static let rowHeight: CGFloat = 28

    var body: some View {
        VStack(spacing: 0) {
            if model.watchFolders.isEmpty {
                Text("No folders yet. Click + to add one.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: Self.rowHeight + 8, alignment: .leading)
                    .padding(.horizontal, SettingsMetrics.rowPadding)
            } else {
                List(selection: $selection) {
                    ForEach(model.watchFolders, id: \.self) { folder in
                        row(folder)
                            .frame(height: Self.rowHeight)
                            .padding(.leading, 2)
                            .listRowSeparator(.hidden)
                            .tag(folder)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .scrollDisabled(true)
                .frame(height: CGFloat(model.watchFolders.count) * (Self.rowHeight + 8))
            }

            ListButtonBar(
                add: { model.addFolders() },
                addHelp: "Add folders to watch",
                remove: {
                    guard let selection else { return }
                    let index = model.watchFolders.firstIndex(of: selection)
                    model.removeFolder(selection)
                    self.selection = itemTakingPlace(of: index, in: model.watchFolders)
                },
                removeHelp: "Stop watching the selected folder",
                canRemove: selection != nil
            )
        }
    }

    private func row(_ folder: URL) -> some View {
        let unavailable = model.unavailableFolders.contains(folder)
        return HStack(spacing: 8) {
            Image(systemName: unavailable ? "folder.badge.questionmark" : "folder")
                .foregroundStyle(.secondary)
            Text((folder.path as NSString).abbreviatingWithTildeInPath)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(unavailable ? .secondary : .primary)
            Spacer(minLength: 8)
            if unavailable {
                Text("Missing")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .help(unavailable ? "Can't find \(folder.path). Is the drive plugged in?" : folder.path)
    }
}

/// The ordered language list with + and − buttons underneath, like Preferred Languages
/// in System Settings.
private struct LanguageList: View {
    let model: AppModel

    @State private var selection: String?

    private static let rowHeight: CGFloat = 28

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(model.languages, id: \.self) { lang in
                    Text(Self.name(lang))
                        .frame(height: Self.rowHeight)
                        // Line the names up with the text in the other cards.
                        .padding(.leading, 2)
                        .listRowSeparator(.hidden)
                        .tag(lang)
                }
                .onMove { model.moveLanguages(from: $0, to: $1) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDisabled(true)
            .frame(height: CGFloat(model.languages.count) * (Self.rowHeight + 8))

            ListButtonBar(
                addMenu: {
                    ForEach(model.missingLanguages, id: \.self) { lang in
                        Button(Self.name(lang)) {
                            model.addLanguage(lang)
                            selection = lang
                        }
                    }
                },
                addHelp: "Add a language",
                canAdd: !model.missingLanguages.isEmpty,
                remove: {
                    guard let selection else { return }
                    let index = model.languages.firstIndex(of: selection)
                    model.removeLanguage(selection)
                    self.selection = itemTakingPlace(of: index, in: model.languages)
                },
                removeHelp: "Remove the selected language",
                canRemove: selection != nil && model.languages.count > 1
            )
        }
    }

    /// "pt-BR" → "Portuguese (Brazil)"
    static func name(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code)?.localizedCapitalized ?? code
    }
}

/// After removing the row at `index`, the row that should be selected: the one that moved
/// into its place, or the new last row if the last one was removed.
private func itemTakingPlace<Item>(of index: Int?, in remaining: [Item]) -> Item? {
    guard let index, !remaining.isEmpty else { return nil }
    return remaining[min(index, remaining.count - 1)]
}

/// The + and − buttons under a list, like Preferred Languages in System Settings.
/// + either runs an action or opens a menu.
private struct ListButtonBar<AddMenu: View>: View {
    var add: (() -> Void)?
    var addMenu: AddMenu
    var addHelp: String
    var canAdd = true
    var remove: () -> Void
    var removeHelp: String
    var canRemove: Bool

    init(
        @ViewBuilder addMenu: () -> AddMenu, addHelp: String, canAdd: Bool = true,
        remove: @escaping () -> Void, removeHelp: String, canRemove: Bool
    ) {
        self.addMenu = addMenu()
        self.addHelp = addHelp
        self.canAdd = canAdd
        self.remove = remove
        self.removeHelp = removeHelp
        self.canRemove = canRemove
    }

    var body: some View {
        VStack(spacing: 0) {
            Self.line.frame(height: 1)

            HStack(spacing: 0) {
                if let add {
                    Button(action: add) { Self.icon("plus") }
                        .buttonStyle(.borderless)
                        .disabled(!canAdd)
                        .help(addHelp)
                } else {
                    Menu { addMenu } label: { Self.icon("plus") }
                        .menuStyle(.button)
                        .menuIndicator(.hidden)
                        .buttonStyle(.borderless)
                        .fixedSize()
                        .disabled(!canAdd)
                        .help(addHelp)
                }

                Self.line.frame(width: 1, height: 16)
                    .padding(.horizontal, 2)

                Button(action: remove) { Self.icon("minus") }
                    .buttonStyle(.borderless)
                    .disabled(!canRemove)
                    .help(removeHelp)

                Spacer()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            // A shade lighter than the card, like the button bar under Preferred Languages.
            .background(Color(nsColor: .quaternarySystemFill))
        }
    }

    private static func icon(_ name: String) -> some View {
        Image(systemName: name)
            .frame(width: 24, height: 22)
            .contentShape(Rectangle())
    }

    /// The lines around the + and − buttons.
    private static var line: Color { Color(nsColor: .separatorColor) }
}

extension ListButtonBar where AddMenu == EmptyView {
    init(
        add: @escaping () -> Void, addHelp: String,
        remove: @escaping () -> Void, removeHelp: String, canRemove: Bool
    ) {
        self.init(addMenu: { EmptyView() }, addHelp: addHelp, remove: remove, removeHelp: removeHelp, canRemove: canRemove)
        self.add = add
    }
}

// MARK: - Account

/// The OpenSubtitles API key and login.
struct AccountSettingsView: View {
    let model: AppModel

    @State private var apiKey = ""
    @State private var username = ""
    @State private var password = ""

    private var draft: Credentials { Credentials(apiKey: apiKey, username: username, password: password) }
    private var hasChanges: Bool { draft != model.account }

    var body: some View {
        SettingsPage {
            SettingsSection(
                "OpenSubtitles Account",
                subtitle: "Subtitles come from OpenSubtitles. Get a free key at [opensubtitles.com/consumers](https://www.opensubtitles.com/consumers). Sign in to get more than 20 downloads a day."
            ) {
                field("API key") { TextField("API key", text: $apiKey, prompt: Text("Required")) }
                SettingsDivider()
                field("Username") { TextField("Username", text: $username, prompt: Text("Optional")) }
                SettingsDivider()
                field("Password") { SecureField("Password", text: $password, prompt: Text("Optional")) }
            }

            HStack(alignment: .center, spacing: 8) {
                Spacer()
                Button("Undo") { loadAccount() }
                    .disabled(!hasChanges)
                Button("Save") { model.saveAccount(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!hasChanges)
            }
            .padding(.horizontal, SettingsMetrics.rowPadding)
            .padding(.top, -10)
        }
        .onAppear(perform: loadAccount)
    }

    private func field(_ label: String, @ViewBuilder _ input: () -> some View) -> some View {
        SettingsRow {
            Text(label)
        } accessory: {
            input()
                .textFieldStyle(.plain)
                .multilineTextAlignment(.trailing)
                .labelsHidden()
                .frame(width: 240)
        }
    }

    private func loadAccount() {
        let account = model.account
        apiKey = account.apiKey
        username = account.username
        password = account.password
    }
}

// MARK: - System Settings-style building blocks

private enum SettingsMetrics {
    static let pagePadding: CGFloat = 20
    static let sectionSpacing: CGFloat = 20
    static let rowPadding: CGFloat = 10
    static let rowVerticalPadding: CGFloat = 10
    static let cornerRadius: CGFloat = 10
}

/// The page background and the spacing between sections.
private struct SettingsPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            content
        }
        .padding(SettingsMetrics.pagePadding)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A title above a borderless rounded card, with an optional note below it.
private struct SettingsSection<Content: View>: View {
    var title: String?
    var subtitle: LocalizedStringKey?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, subtitle: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if title != nil || subtitle != nil {
                VStack(alignment: .leading, spacing: 2) {
                    if let title {
                        Text(title).font(.headline)
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, SettingsMetrics.rowPadding)
            }
            VStack(spacing: 0) { content }
                .clipShape(RoundedRectangle(cornerRadius: SettingsMetrics.cornerRadius, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: SettingsMetrics.cornerRadius, style: .continuous)
                        .fill(Color(nsColor: .quaternarySystemFill))
                )
        }
    }
}

/// A row with its label on the left and its control on the right, centered vertically.
private struct SettingsRow<Label: View, Accessory: View>: View {
    @ViewBuilder var label: Label
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            label.frame(maxWidth: .infinity, alignment: .leading)
            accessory
        }
        .frame(minHeight: 22)
        .padding(.horizontal, SettingsMetrics.rowPadding)
        .padding(.vertical, SettingsMetrics.rowVerticalPadding)
    }
}

/// A divider inset from the card's edges, as System Settings draws between rows.
private struct SettingsDivider: View {
    var body: some View {
        Divider().padding(.horizontal, SettingsMetrics.rowPadding)
    }
}
