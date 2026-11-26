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

/// Subtitles folder, languages and Launch at Login.
struct GeneralSettingsView: View {
    let model: AppModel

    var body: some View {
        SettingsPage {
            SettingsSection("Subtitles Folder") {
                SettingsRow {
                    Text(folderLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(model.watchFolder == nil ? .secondary : .primary)
                        .help(model.watchFolder?.path ?? "")
                } accessory: {
                    Button("Change…") { model.chooseFolder() }
                }
            }

            SettingsSection("Subtitle Languages", subtitle: "Tried in order, top first. Drag to reorder.") {
                LanguageList(model: model)
            }

            SettingsSection {
                SettingsRow {
                    Text("Launch at Login")
                } accessory: {
                    Toggle("Launch at Login", isOn: Binding(
                        get: { model.launchAtLogin },
                        set: { model.setLaunchAtLogin($0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                }
            }
        }
    }

    private var folderLabel: String {
        guard let folder = model.watchFolder else { return "No folder selected" }
        return (folder.path as NSString).abbreviatingWithTildeInPath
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

            Self.line.frame(height: 1)

            HStack(spacing: 0) {
                Menu {
                    ForEach(model.missingLanguages, id: \.self) { lang in
                        Button(Self.name(lang)) {
                            model.addLanguage(lang)
                            selection = lang
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.borderless)
                .fixedSize()
                .disabled(model.missingLanguages.isEmpty)
                .help("Add a language")

                Self.line.frame(width: 1, height: 16)
                    .padding(.horizontal, 2)

                Button {
                    guard let selection,
                          let index = model.languages.firstIndex(of: selection) else { return }
                    model.removeLanguage(selection)
                    // Keep the row that moved into its place selected (or the new last one).
                    let remaining = model.languages
                    self.selection = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)]
                } label: {
                    Image(systemName: "minus")
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(selection == nil || model.languages.count <= 1)
                .help("Remove the selected language")

                Spacer()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            // A shade lighter than the card, like the button bar under Preferred Languages.
            .background(Color(nsColor: .quaternarySystemFill))
        }
    }

    /// The lines around the + and − buttons.
    private static let line = Color(nsColor: .separatorColor)

    /// "pt-BR" → "Portuguese (Brazil)"
    static func name(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code)?.localizedCapitalized ?? code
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
                subtitle: "Get a key at [opensubtitles.com/consumers](https://www.opensubtitles.com/consumers). Sign in for more than 20 downloads a day."
            ) {
                field("API key") { TextField("API key", text: $apiKey, prompt: Text("Required")) }
                SettingsDivider()
                field("Username") { TextField("Username", text: $username, prompt: Text("Optional")) }
                SettingsDivider()
                field("Password") { SecureField("Password", text: $password, prompt: Text("Optional")) }
            }

            HStack(alignment: .center, spacing: 8) {
                Spacer()
                Button("Revert") { loadAccount() }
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
