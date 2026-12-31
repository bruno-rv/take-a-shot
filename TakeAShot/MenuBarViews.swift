import AppKit
import SwiftUI

struct MenuBarContent<Registrar: HotKeyRegistering>: View {
    @ObservedObject var runtime: AppRuntime<Registrar>

    @ObservedObject private var state: AppState

    init(runtime: AppRuntime<Registrar>) {
        self.runtime = runtime
        self.state = runtime.appState
    }

    var body: some View {
        GlobalMenuButton(
            title: "Capture Area", symbol: "camera.viewfinder",
            controller: runtime.hotKeyController, action: runtime.beginAreaCapture
        )
        .disabled(!state.canStartCapture)
        .accessibilityHint("Dismisses the preview panel and starts an area selection")

        GlobalMenuButton(
            title: "Text Sniper", symbol: "text.viewfinder", controller: runtime.textSniperHotKey
        ) { runtime.beginTool(.textSniper) }
        .disabled(!state.canStartCapture)
        .accessibilityHint("Drag a region to copy its text")

        GlobalMenuButton(
            title: "Color Picker", symbol: "eyedropper", controller: runtime.colorPickerHotKey
        ) { runtime.beginTool(.colorPicker) }
        .disabled(!state.canStartCapture)
        Picker("Color Format", selection: $runtime.colorFormat) {
            ForEach(PickerColorFormat.allCases, id: \.self) { format in
                Text(format.rawValue).tag(format)
            }
        }
        .pickerStyle(.menu)

        Divider()
        ClipboardHistoryMenu(state: state)
        Button("Screenshot Composer…", systemImage: "square.grid.2x2") {
            runtime.openComposer()
        }
        .disabled(!state.canStartCapture)
        Button("Open Editor", systemImage: "pencil.and.outline") {
            runtime.openEditor()
        }

        Divider()

        SettingsLink {
            Label("Settings…", systemImage: "gearshape")
        }

        Divider()

        Button("Quit Take a Shot", systemImage: "power") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}

private struct GlobalMenuButton<Registrar: HotKeyRegistering>: View {
    let title: String
    let symbol: String
    @ObservedObject var controller: HotKeyController<Registrar>
    let action: () -> Void

    var body: some View {
        Button(title, systemImage: symbol, action: action)
            .keyboardShortcut(controller.registeredShortcut?.menuShortcut)
    }
}

struct MenuBarSceneBridge: View {
    let sceneActions: AppSceneActions
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Image(systemName: "camera.viewfinder")
            .accessibilityLabel("Take a Shot")
            .onAppear {
                sceneActions.install(
                    openEditor: { openWindow(id: "editor") },
                    openSettings: { openSettings() }
                )
            }
    }
}
