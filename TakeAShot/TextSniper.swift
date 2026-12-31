import AppKit

@MainActor
enum TextSniper {
    static func run() async throws -> String? {
        try await run(
            selectImage: { try await TextSniperSelection().selectImage() },
            ocr: VisionOCRService(),
            copy: { try AppClipboard.write($0 as NSString) }
        )
    }

    // Keep the full-resolution selection in memory only. The library's background OCR
    // downsamples large images and requires saving the original, neither of which we want here.
    static func run(
        selectImage: () async throws -> CGImage?,
        ocr: any OCRRecognizing,
        copy: (String) throws -> Void
    ) async throws -> String? {
        do {
            try Task.checkCancellation()
            guard let image = try await selectImage() else { return nil }
            try Task.checkCancellation()
            let text = try await ocr.recognizeText(in: image)
            try Task.checkCancellation()
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CaptureError.captureFailed("No text detected. Try selecting a clearer or larger area.")
            }
            try copy(text)
            return text
        } catch is CancellationError {
            return nil
        }
    }
}

@MainActor
private final class TextSniperSelection {
    private var continuation: CheckedContinuation<CGImage?, Error>?

    func selectImage() async throws -> CGImage? {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw CaptureError.permissionDenied
        }

        // Include the editor so a user can copy text from the visible, annotated image.
        // Freeze all screens before presenting any overlay.
        let engine = ScreenCaptureEngine(excludingOwnWindows: false)
        var windows: [SelectionOverlayWindow] = []
        for screen in NSScreen.screens {
            try Task.checkCancellation()
            guard let display = DisplayGeometry(screen: screen) else { continue }
            let snapshot = try await engine.captureDisplay(display.id, options: CaptureOptions()).image
            let window = SelectionOverlayWindow(
                screen: screen,
                display: display,
                snapshot: snapshot,
                mode: .textSniper,
                onSelection: { [weak self] selection, _, _ in
                    guard let image = selection.crop(snapshot: snapshot) else {
                        self?.finish(.failure(CaptureError.invalidSelection))
                        return
                    }
                    self?.finish(.success(image))
                },
                onCancel: { [weak self] in self?.finish(.success(nil)) },
                onFullScreen: { [weak self] _ in self?.finish(.success(snapshot)) },
                onSelectionCommitted: {}
            )
            window.setAccessibilityLabel("Text Sniper. Drag to copy text, Return for the whole screen, Esc to cancel.")
            windows.append(window)
        }
        guard !windows.isEmpty else { throw CaptureError.sourceUnavailable }

        let previousApp = NSWorkspace.shared.frontmostApplication
        let center = NotificationCenter.default
        let observers = [
            NSApplication.didChangeScreenParametersNotification,
            NSApplication.didResignActiveNotification
        ].map { name in
            center.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.finish(.success(nil)) }
            }
        }
        defer {
            observers.forEach { center.removeObserver($0) }
            windows.forEach { $0.orderOut(nil) }
            if NSApp.isActive, let previousApp, previousApp != NSRunningApplication.current {
                previousApp.activate(options: [])
            }
        }

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                SelectionOverlayWindow.present(windows)
            }
        } onCancel: {
            Task { @MainActor in self.finish(.success(nil)) }
        }
    }

    private func finish(_ result: Result<CGImage?, Error>) {
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }
}
