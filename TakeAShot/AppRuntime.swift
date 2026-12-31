import AppKit
import Combine
import Foundation

enum ScreenTool: String {
    case textSniper = "Text Sniper"
    case colorPicker = "Color Picker"
}

@MainActor
protocol RuntimeErrorPresenting: AnyObject {
    func present(
        _ error: PresentedError,
        recovery: @escaping () -> Void,
        dismiss: @escaping () -> Void
    )
    func dismiss()
}

@MainActor
final class RuntimeErrorPresenter: RuntimeErrorPresenting {
    private var alert: NSAlert?

    func present(
        _ error: PresentedError,
        recovery: @escaping () -> Void,
        dismiss: @escaping () -> Void
    ) {
        self.dismiss()

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = error.title
        alert.informativeText = error.message
        if let recovery = error.recovery {
            alert.addButton(withTitle: recovery.title)
            alert.addButton(withTitle: "Cancel")
        } else {
            alert.addButton(withTitle: "OK")
        }
        alert.window.level = .floating
        self.alert = alert
        NSApp.activate(ignoringOtherApps: true)

        Task { @MainActor [weak self, weak alert] in
            guard let self, let alert, self.alert === alert else { return }
            let response = alert.runModal()
            guard self.alert === alert else { return }
            self.alert = nil
            if error.recovery != nil, response == .alertFirstButtonReturn {
                recovery()
            } else {
                dismiss()
            }
        }
    }

    func dismiss() {
        guard let alert else { return }
        self.alert = nil
        if NSApp.modalWindow === alert.window {
            NSApp.stopModal(withCode: .abort)
        }
        alert.window.close()
    }
}

@MainActor
final class AppSceneActions {
    var openEditor: () -> Void = {}
    var openSettings: () -> Void = {}

    func install(
        openEditor: @escaping () -> Void,
        openSettings: @escaping () -> Void
    ) {
        self.openEditor = openEditor
        self.openSettings = openSettings
    }
}

@MainActor
final class AppRuntime<Registrar: HotKeyRegistering>: ObservableObject {
    let appState: AppState
    let hotKeyController: HotKeyController<Registrar>
    private(set) lazy var textSniperHotKey = toolShortcut(.textSniper, tool: .textSniper)
    private(set) lazy var colorPickerHotKey = toolShortcut(.colorPicker, tool: .colorPicker)
    @Published var colorFormat: PickerColorFormat {
        didSet { shortcutStore.defaults.set(colorFormat.rawValue, forKey: "colorPickerFormat") }
    }
    private let copyNotice = CopyNotice()
    let postCapturePanel: PostCapturePanelCoordinator
    let shortcutStore: ShortcutPreferenceStore
    let shortcutPreferencesStore: ShortcutPreferencesStore
    let sceneActions: AppSceneActions

    private let dismissPanel: () -> Void
    private let captureArea: () -> Void
    private let presentPanel: (CapturedImage, AreaSelection, PostCaptureActions) -> Void
    private let copyCapture: (CapturedImage, AnnotationDocument) async -> Bool
    private let saveCapture: (CapturedImage, AnnotationDocument) async -> Bool
    private let errorPresenter: any RuntimeErrorPresenting
    private let activateApp: () -> Void
    private var errorSubscription: AnyCancellable?

    init(
        appState: AppState,
        hotKeyController: HotKeyController<Registrar>,
        postCapturePanel: PostCapturePanelCoordinator,
        shortcutStore: ShortcutPreferenceStore,
        shortcutPreferencesStore: ShortcutPreferencesStore? = nil,
        sceneActions: AppSceneActions,
        dismissPanel: (() -> Void)? = nil,
        captureArea: (() -> Void)? = nil,
        presentPanel: ((CapturedImage, AreaSelection, PostCaptureActions) -> Void)? = nil,
        copyCapture: ((CapturedImage, AnnotationDocument) async -> Bool)? = nil,
        saveCapture: ((CapturedImage, AnnotationDocument) async -> Bool)? = nil,
        errorPresenter: (any RuntimeErrorPresenting)? = nil,
        activateApp: (() -> Void)? = nil
    ) {
        self.appState = appState
        self.hotKeyController = hotKeyController
        self.postCapturePanel = postCapturePanel
        self.shortcutStore = shortcutStore
        colorFormat = shortcutStore.defaults.string(forKey: "colorPickerFormat")
            .flatMap(PickerColorFormat.init(rawValue:)) ?? .hex
        self.shortcutPreferencesStore = shortcutPreferencesStore ?? ShortcutPreferencesStore()
        self.sceneActions = sceneActions
        self.dismissPanel = dismissPanel ?? { postCapturePanel.dismiss() }
        self.captureArea = captureArea ?? {
            appState.capture(mode: .area, options: CaptureOptions())
        }
        self.presentPanel = presentPanel ?? { capture, selection, actions in
            postCapturePanel.present(
                capture: capture,
                selection: selection,
                actions: actions
            )
        }
        self.copyCapture = copyCapture ?? { capture, document in
            await appState.copyCaptureForPostCapture(capture, document: document)
        }
        self.saveCapture = saveCapture ?? { capture, document in
            await appState.saveCaptureForPostCapture(
                capture,
                document: document,
                format: .png
            )
        }
        self.errorPresenter = errorPresenter ?? RuntimeErrorPresenter()
        self.activateApp = activateApp ?? {
            NSApp.activate(ignoringOtherApps: true)
        }
        bindErrorPresentation()
        start()
    }

    func start() {
        hotKeyController.start()
        textSniperHotKey.start()
        colorPickerHotKey.start()
    }

    private func toolShortcut(_ action: ShortcutAction, tool: ScreenTool) -> HotKeyController<Registrar> {
        HotKeyController(
            registrar: hotKeyController.registrar,
            store: ShortcutPreferenceStore(
                defaults: shortcutStore.defaults, key: action.storageKey,
                defaultPreference: action.defaultPreference
            ),
            action: { [weak self] in self?.beginTool(tool) }
        )
    }

    func beginTool(_ tool: ScreenTool) {
        guard appState.canStartCapture else { return }
        dismissPanel()
        copyNotice.dismiss()
        Task { [weak self] in
            guard let self else { return }
            let message = await appState.runScreenTool(tool) {
                switch tool {
                case .textSniper: return try await TextSniper.run()
                case .colorPicker: return try await ScreenColorPicker.run(format: self.colorFormat)
                }
            }
            if let message { copyNotice.show(message) }
        }
    }

    func openComposer() {
        guard appState.canStartCapture else { return }
        dismissPanel()
        openEditor()
        appState.isComposerPresented = true
    }

    func beginAreaCapture() {
        guard appState.canStartCapture else { return }
        copyNotice.dismiss()
        dismissPanel()
        captureArea()
    }

    func openEditor() {
        activateApp()
        sceneActions.openEditor()
    }

    /// `previewImage`: the off-main-actor Baked render already produced at Confirm when the
    /// capture has a non-empty annotation document (see `CapturePublication.renderedImage`);
    /// falls back to the raw `capture.image` when there's no annotation, matching prior behavior.
    func presentPostCapture(
        capture: CapturedImage,
        selection: AreaSelection,
        previewImage: CGImage? = nil
    ) {
        let document = appState.annotationHistory
        let actions = PostCaptureActions(
            copy: { [copyCapture] in await copyCapture(capture, document) },
            save: { [saveCapture] in await saveCapture(capture, document) },
            edit: { [weak self] in
                guard let self else { return false }
                self.openEditor()
                return true
            },
            previewImage: previewImage ?? capture.image
        )
        presentPanel(capture, selection, actions)
    }

    private func bindErrorPresentation() {
        errorSubscription = appState.$presentedError.sink { [weak self] error in
            guard let self else { return }
            guard let error else {
                errorPresenter.dismiss()
                return
            }
            errorPresenter.present(
                error,
                recovery: { [weak appState = self.appState] in
                    appState?.performPresentedErrorRecovery()
                },
                dismiss: { [weak appState = self.appState] in
                    appState?.dismissPresentedError()
                }
            )
        }
    }
}

extension AppRuntime where Registrar == CarbonHotKeyRegistrar {
    static func live() -> AppRuntime<CarbonHotKeyRegistrar> {
        let sceneActions = AppSceneActions()
        let panel = PostCapturePanelCoordinator()
        let store = ShortcutPreferenceStore()
        var presentPostCapture: ((CapturedImage, AreaSelection, CGImage?) -> Void)?
        var beginAreaCapture: (() -> Void)?
        let appState = AppState.live { capture, selection, renderedImage in
            presentPostCapture?(capture, selection, renderedImage)
        }
        let hotKeyController = HotKeyController(
            registrar: CarbonHotKeyRegistrar(),
            store: store,
            action: { beginAreaCapture?() }
        )
        let runtime = AppRuntime(
            appState: appState,
            hotKeyController: hotKeyController,
            postCapturePanel: panel,
            shortcutStore: store,
            sceneActions: sceneActions
        )
        presentPostCapture = { [weak runtime] capture, selection, renderedImage in
            runtime?.presentPostCapture(capture: capture, selection: selection, previewImage: renderedImage)
        }
        beginAreaCapture = { [weak runtime] in
            runtime?.beginAreaCapture()
        }
        return runtime
    }
}
