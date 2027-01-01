import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class CaptureAssistantWindowState: ObservableObject {
    @Published private(set) var action: CaptureAssistantAction = .askScreenshot
    @Published private(set) var context: CaptureAssistantContext?
    @Published private(set) var answer: CaptureAssistantAnswer?
    @Published private(set) var highlightedLineNumbers: Set<Int> = []
    @Published private(set) var copyPreview = ""
    @Published var markdownText = ""
    @Published var question = ""
    @Published private(set) var isLoading = false
    @Published private(set) var failure: String?
    @Published private(set) var notice: String?
    @Published private(set) var status: String?

    var hasReviewableContent: Bool { context != nil && !isLoading }

    func begin(_ action: CaptureAssistantAction) {
        self.action = action
        context = nil
        answer = nil
        highlightedLineNumbers = []
        copyPreview = ""
        markdownText = ""
        question = ""
        isLoading = true
        failure = nil
        notice = nil
        status = nil
    }

    func loaded(_ context: CaptureAssistantContext) {
        self.context = context
        isLoading = false
        failure = nil
        notice = context.ocrError.map {
            let language = AILanguage.current.resolved(for: $0)
            return CaptureAssistantCoordinator.ocrFailureNotice(language: language)
        }
    }

    func setCopyPreview(_ value: String) {
        copyPreview = value
    }

    func setMarkdown(_ value: String) {
        markdownText = value
    }

    func setAnswer(_ value: CaptureAssistantAnswer) {
        failure = nil
        answer = value
        highlightedLineNumbers = Set(value.lineReferences)
        notice = value.notice
    }

    func setFailure(_ error: Error) {
        isLoading = false
        failure = error.localizedDescription
    }

    func setStatus(_ value: String) {
        failure = nil
        status = value
    }

    func setLoading(_ value: Bool) {
        isLoading = value
        if value { failure = nil; status = nil }
    }

    func clearSensitiveContent() {
        context = nil
        answer = nil
        highlightedLineNumbers = []
        copyPreview = ""
        markdownText = ""
        question = ""
        isLoading = false
        failure = nil
        notice = nil
        status = nil
    }
}

/// A single AppKit window shared by all three menu-bar actions. The coordinator is deliberately
/// injected so menu integration can retain one instance and tests can avoid the system pasteboard.
@MainActor
final class CaptureAssistantWindowController: NSWindowController, NSWindowDelegate {
    let state: CaptureAssistantWindowState
    private let coordinator: CaptureAssistantCoordinator
    private var requestID = UUID()
    private var workTask: Task<Void, Never>?
    var onClose: (@MainActor () -> Void)?

    init(coordinator: CaptureAssistantCoordinator? = nil) {
        self.coordinator = coordinator ?? CaptureAssistantCoordinator()
        state = CaptureAssistantWindowState()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_040, height: 720),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: true
        )
        window.title = "Take a Shot — Screenshot Assistant"
        window.minSize = NSSize(width: 780, height: 560)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.contentViewController = NSHostingController(
            rootView: CaptureAssistantView(state: state, controller: self)
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Call this from each of the three menu-bar items. The caller owns this controller and should
    /// retain it for the lifetime of the menu-bar app.
    func present(action: CaptureAssistantAction, input: CaptureAssistantInput) {
        cancelWork()
        requestID = UUID()
        let request = requestID
        state.begin(action)
        showWindow(nil)
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        workTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if requestID == request { workTask = nil }
            }
            do {
                let context = try await coordinator.context(for: input)
                guard requestID == request else { return }
                state.loaded(context)
                switch action {
                case .askScreenshot:
                    break
                case .copyForAI:
                    state.setCopyPreview(coordinator.copyPayload(for: context).text)
                case .screenshotToMarkdown:
                    state.setMarkdown(coordinator.markdown(for: context).text)
                }
            } catch is CancellationError {
                guard requestID == request else { return }
                state.setLoading(false)
            } catch {
                guard requestID == request else { return }
                state.setFailure(error)
            }
        }
    }

    func ask() {
        guard !state.isLoading, let context = state.context else { return }
        cancelWork()
        let request = requestID
        state.setLoading(true)
        workTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if requestID == request { workTask = nil }
            }
            do {
                let result = try await coordinator.answer(question: state.question, in: context)
                guard requestID == request else { return }
                state.loaded(context)
                state.setAnswer(result)
            } catch is CancellationError {
                guard requestID == request else { return }
                state.setLoading(false)
            } catch {
                guard requestID == request else { return }
                state.setFailure(error)
            }
        }
    }

    func copyForAI() {
        guard let context = state.context else { return }
        guard !state.copyPreview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            state.setFailure(CaptureAssistantError.invalidCapture)
            return
        }
        do {
            let payload = CaptureAssistantCopyPayload(image: context.image, text: state.copyPreview)
            try coordinator.copy(payload)
            state.setStatus("Copied text context and final screenshot")
        } catch {
            state.setFailure(error)
        }
    }

    func copyMarkdown() {
        guard !state.markdownText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            state.setFailure(CaptureAssistantError.invalidCapture)
            return
        }
        do {
            try coordinator.copyText(state.markdownText)
            state.setStatus("Copied Markdown")
        } catch {
            state.setFailure(error)
        }
    }

    func copyAnswer() {
        guard let answer = state.answer else { return }
        do {
            try coordinator.copyText(answer.text)
            state.setStatus("Copied answer")
        } catch {
            state.setFailure(error)
        }
    }

    func saveMarkdown() {
        guard !state.markdownText.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Screenshot.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(state.markdownText.utf8).write(to: url, options: .atomic)
            state.setStatus("Saved Markdown")
        } catch {
            state.setFailure(error)
        }
    }

    func windowWillClose(_ notification: Notification) {
        cancelWork()
        state.clearSensitiveContent()
        onClose?()
    }

    private func cancelWork() {
        workTask?.cancel()
        workTask = nil
        requestID = UUID()
    }
}

@MainActor
private struct CaptureAssistantView: View {
    @ObservedObject var state: CaptureAssistantWindowState
    let controller: CaptureAssistantWindowController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(state.action.rawValue, systemImage: state.action.systemImage)
                    .font(.title2.bold())
                Spacer()
                if let context = state.context {
                    Text("\(context.lines.count) OCR lines")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if state.isLoading && state.context == nil {
                ProgressView("Preparing the final screenshot and reading it locally…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let context = state.context {
                if let failure = state.failure {
                    HStack {
                        Label(failure, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }
                HStack(alignment: .top, spacing: 16) {
                    CaptureAssistantImagePreview(
                        image: context.image,
                        lines: context.lines,
                        highlightedLineNumbers: state.highlightedLineNumbers
                    )
                    .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)

                    detailPanel(context: context)
                        .frame(width: 410)
                }
            } else if let failure = state.failure {
                ContentUnavailableView {
                    Label("Screenshot assistant failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Close") { controller.close() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            HStack {
                if let notice = state.notice {
                    Label(notice, systemImage: "lock.shield")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if let status = state.status {
                    Label(status, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else {
                    Text("All processing stays on this Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close") { controller.close() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(minWidth: 780, minHeight: 560)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private func detailPanel(context: CaptureAssistantContext) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(context.title).font(.headline).lineLimit(2)
            switch state.action {
            case .askScreenshot:
                Text("Ask a question about visible content. The answer can only use OCR lines from this final image.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("What would you like to know?", text: $state.question, axis: .vertical)
                    .lineLimit(2...4)
                    .textFieldStyle(.roundedBorder)
                Button("Ask Screenshot", systemImage: "sparkles", action: controller.ask)
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        state.isLoading
                            || state.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                if state.isLoading {
                    ProgressView("Answering…")
                        .controlSize(.small)
                }
                if let answer = state.answer {
                    ScrollView {
                        Text(answer.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 250)
                    .padding(8)
                    .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    HStack {
                        Text(answer.source == .appleIntelligence ? "Apple Intelligence" : "Local fallback")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Copy Answer", action: controller.copyAnswer)
                    }
                }
            case .copyForAI:
                Text("Review the text context before copying it with the final screenshot.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: Binding(
                    get: { state.copyPreview },
                    set: { state.setCopyPreview($0) }
                ))
                .font(.body.monospaced())
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                Button("Copy for AI", systemImage: "doc.on.clipboard", action: controller.copyForAI)
                    .buttonStyle(.borderedProminent)
            case .screenshotToMarkdown:
                Text("Edit the generated Markdown before copying or saving it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $state.markdownText)
                    .font(.body.monospaced())
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                HStack {
                    Button("Save Markdown…", action: controller.saveMarkdown)
                    Spacer()
                    Button("Copy Markdown", action: controller.copyMarkdown)
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

private struct CaptureAssistantImagePreview: View {
    let image: CGImage
    let lines: [CaptureAssistantTextLine]
    let highlightedLineNumbers: Set<Int>

    var body: some View {
        GeometryReader { available in
            let imageSize = CGSize(width: image.width, height: image.height)
            let scale = min(
                available.size.width / max(imageSize.width, 1),
                available.size.height / max(imageSize.height, 1)
            )
            let displayed = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
            ZStack {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .frame(width: displayed.width, height: displayed.height)
                ForEach(lines.filter { highlightedLineNumbers.contains($0.number) }, id: \.number) { line in
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(Color.orange, lineWidth: 2)
                        .background(Color.orange.opacity(0.15))
                        .frame(
                            width: max(8, line.bounds.width * displayed.width),
                            height: max(6, line.bounds.height * displayed.height)
                        )
                        .position(
                            x: line.bounds.midX * displayed.width,
                            y: line.bounds.midY * displayed.height
                        )
                }
            }
            .frame(width: displayed.width, height: displayed.height)
            .background(.black.opacity(0.22))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .position(x: available.size.width / 2, y: available.size.height / 2)
        }
        .background(.black.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("Final rendered screenshot preview")
    }
}
