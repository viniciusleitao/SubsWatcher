import AppKit
import SwiftUI

@main
struct SubsWatcherApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(nsImage: Self.menuBarIcon)
        }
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
}

struct MenuContent: View {
    let model: AppModel

    var body: some View {
        Text(model.statusTitle)
        if let file = model.currentFile {
            Text("Processing: \(file)")
        }
        if let warning = model.quotaWarning {
            Text(warning)
        }
        if !model.retryQueue.isEmpty {
            Button("Retry Failed (\(model.retryQueue.count))") { model.retryFailed() }
        }

        Divider()

        Button("Change Subtitles Folder…") { model.chooseFolder() }
        Menu("Subtitle Languages") {
            ForEach(Constants.availableLanguages, id: \.self) { lang in
                Toggle(lang, isOn: Binding(
                    get: { model.isLanguageOn(lang) },
                    set: { model.setLanguage(lang, on: $0) }
                ))
            }
        }
        Button("Scan for Subtitles") { model.scan() }

        Divider()

        Button("OpenSubtitles Account…") { model.editAccount() }
        Toggle("Launch at Login", isOn: Binding(
            get: { model.launchAtLogin },
            set: { model.setLaunchAtLogin($0) }
        ))

        Divider()

        Button("Quit Subs Watcher") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
