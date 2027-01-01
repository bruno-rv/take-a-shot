import AppKit
import SwiftUI

/// The nine Apple Intelligence entry points share one coordinator so every action
/// gets the same capture-selection, final-render, error and window behavior.
enum IntelligenceFeature: String, CaseIterable, Identifiable, Sendable {
    case smartSearch
    case smartCollections
    case smartRedaction
    case askScreenshot
    case screenshotToMarkdown
    case copyForAI
    case smartCompare
    case smartAnnotation
    case recordingIntelligence

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smartSearch: "Smart Search"
        case .smartCollections: "Smart Collections"
        case .smartRedaction: "Smart Redaction"
        case .askScreenshot: "Ask Screenshot"
        case .screenshotToMarkdown: "Screenshot to Markdown"
        case .copyForAI: "Copy for AI"
        case .smartCompare: "Smart Compare"
        case .smartAnnotation: "Smart Annotation"
        case .recordingIntelligence: "Recording Intelligence"
        }
    }
}

enum IntelligenceActionError: Error, Equatable, LocalizedError, Sendable {
    case noCapture
    case captureNotActive
    case recordNotFound
    case unsupportedRecording
    case compareNeedsTwoImages

    var errorDescription: String? {
        switch self {
        case .noCapture: "Select a capture before using Apple Intelligence."
        case .captureNotActive: "Open the capture in the editor before using this action."
        case .recordNotFound: "The selected library item is no longer available."
        case .unsupportedRecording: "Recording Intelligence supports MP4 recordings only."
        case .compareNeedsTwoImages: "Choose two image captures to compare."
        }
    }
}

/// Adapter used by the Smart Search window. The library remains the source of
/// truth for indexed metadata, passages and persisted embeddings; this type only
/// parses the user-facing temporal query and fans it out to the two actor APIs.
@MainActor
struct IntelligenceSearchCoordinator {
    typealias Search = @MainActor (SmartSearchQuery) async -> [SmartSearchResult]
    typealias Collections = @MainActor (SmartSearchQuery) async -> [SmartCollection]

    let search: Search
    let collections: Collections

    func query(for collection: SmartCollection, mode: SmartSearchMode) -> SmartSearchQuery {
        SmartSearchQuery(
            text: "",
            mode: mode,
            time: collection.query.time,
            kinds: collection.query.kinds,
            categories: collection.query.categories,
            tags: collection.query.tags,
            project: collection.query.project,
            application: collection.query.application,
            limit: 100
        )
    }

    func run(text: String, mode: SmartSearchMode, limit: Int = 100) async -> (
        results: [SmartSearchResult],
        collections: [SmartCollection],
        query: SmartSearchQuery
    ) {
        let parsed = SmartSearchQuery.parsing(text)
        let query = SmartSearchQuery(
            text: parsed.text,
            mode: mode,
            time: parsed.time,
            kinds: parsed.kinds,
            categories: parsed.categories,
            tags: parsed.tags,
            project: parsed.project,
            application: parsed.application,
            limit: limit
        )
        async let matches = search(query)
        async let groups = collections(query)
        return (await matches, await groups, query)
    }
}

struct IntelligenceSearchGeneration: Equatable, Sendable {
    private(set) var value = 0

    @discardableResult
    mutating func next() -> Int {
        value &+= 1
        return value
    }

    func accepts(_ token: Int) -> Bool {
        token == value
    }
}

@MainActor
final class IntelligenceActions: ObservableObject {
    weak var appState: AppState?

    @Published private(set) var busyFeature: IntelligenceFeature?

    private let assistantCoordinator = CaptureAssistantCoordinator()
    private let renderService: any AnnotationRenderServicing = DetachedAnnotationRenderService()
    private var assistantWindow: CaptureAssistantWindowController?
    private var redactionWindow: SmartRedactionReviewWindowController?
    private var compareSelectionWindow: NSWindowController?
    private var compareWindow: NSWindowController?
    private var annotationWindow: NSWindowController?
    private var recordingWindow: NSWindowController?
    private var searchWindow: NSWindowController?
    private var windowDelegates: [ObjectIdentifier: IntelligenceWindowDelegate] = [:]
    private var operationID = UUID()

    func attach(to appState: AppState) {
        self.appState = appState
    }

    func openAssistant(_ action: CaptureAssistantAction, id: UUID? = nil) {
        run(feature(for: action), title: action.rawValue) { [weak self] in
            guard let self, let appState = self.appState else { return }
            let input = try await appState.intelligenceInput(for: id)
            self.assistantWindow?.close()
            self.assistantWindow = nil
            let window = CaptureAssistantWindowController(coordinator: self.assistantCoordinator)
            self.assistantWindow = window
            window.onClose = { [weak self] in self?.assistantWindow = nil }
            window.present(action: action, input: input)
        }
    }

    func openSmartRedaction(id: UUID? = nil) {
        run(.smartRedaction, title: IntelligenceFeature.smartRedaction.title) { [weak self] in
            guard let self, let appState = self.appState else { return }
            let input = try await appState.intelligenceInput(for: id)
            let finalImage = try await self.renderService.render(
                capture: input.capture,
                document: input.document
            )
            let analysis = try await SmartRedactionEngine().analyze(finalImage)
            self.closeRedactionWindow()
            let actions = SmartRedactionReviewActions(
                copyPNG: { data in
                    try Self.writeReviewedPNG(data)
                },
                savePNG: { data in
                    try await Self.savePNG(data, title: "redacted")
                },
                cancel: { [weak self] in
                    self?.closeRedactionWindow()
                }
            )
            let review = SmartRedactionReviewWindowController(
                image: finalImage,
                analysis: analysis,
                actions: actions
            )
            self.redactionWindow = review
            review.show()
        }
    }

    func openSmartAnnotation(id: UUID? = nil) {
        run(.smartAnnotation, title: IntelligenceFeature.smartAnnotation.title) { [weak self] in
            guard let self, let appState = self.appState else { return }
            guard id == nil || id == appState.activeCapture?.id else {
                throw IntelligenceActionError.captureNotActive
            }
            let input = try await appState.intelligenceInput(for: nil)
            let finalImage = try await self.renderService.render(
                capture: input.capture,
                document: input.document
            )
            guard appState.activeCapture?.id == input.capture.id,
                  appState.annotationEditor.document == input.document else {
                throw SmartAnnotationError.staleCapture
            }
            let renderedCapture = CapturedImage(
                id: input.capture.id,
                kind: input.capture.kind,
                title: input.capture.title,
                createdAt: input.capture.createdAt,
                image: finalImage,
                pixelSize: PixelSize(width: finalImage.width, height: finalImage.height)
            )
            self.annotationWindow?.close()
            self.annotationWindow = nil
            let root = SmartVisualAnnotationView(
                capture: renderedCapture,
                sourceDocument: input.document,
                editorModel: appState.annotationEditor,
                onClose: { [weak self] in
                    self?.annotationWindow?.close()
                    self?.annotationWindow = nil
                }
            )
            let window = Self.makeWindow(root, title: "Smart Annotation", size: NSSize(width: 940, height: 680))
            self.annotationWindow = window
            self.track(window) { [weak self] in self?.annotationWindow = nil }
            window.showWindow(nil)
            window.window?.center()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func openSmartCompare() {
        guard let appState else { return }
        compareSelectionWindow?.close()
        compareSelectionWindow = nil
        let records = appState.libraryRecords.filter { !$0.kind.isRecording }
        guard records.count >= 2 else {
            appState.present(IntelligenceActionError.compareNeedsTwoImages, title: "Smart Compare")
            return
        }
        let root = SmartCompareSelectionView(records: records) { [weak self] left, right in
            self?.compareSelectionWindow?.close()
            self?.compareSelectionWindow = nil
            self?.compare(leftID: left, rightID: right)
        }
        let window = Self.makeWindow(root, title: "Smart Compare", size: NSSize(width: 520, height: 360))
        compareSelectionWindow = window
        track(window) { [weak self] in self?.compareSelectionWindow = nil }
        window.showWindow(nil)
        window.window?.center()
        NSApp.activate(ignoringOtherApps: true)
    }

    func openRecordingIntelligence(id: UUID) {
        run(.recordingIntelligence, title: IntelligenceFeature.recordingIntelligence.title) { [weak self] in
            guard let self, let appState = self.appState else { return }
            guard let record = appState.libraryRecord(id: id) else {
                throw IntelligenceActionError.recordNotFound
            }
            guard record.kind == .video else {
                throw IntelligenceActionError.unsupportedRecording
            }
            self.recordingWindow?.close()
            self.recordingWindow = nil
            let url = try await appState.originalURL(for: id)
            let request = RecordingIntelligenceRequest(
                recordingID: id,
                url: url,
                title: record.displayTitle
            )
            let window = makeRecordingIntelligenceWindow(request: request) { [weak self] in
                self?.recordingWindow = nil
            }
            self.recordingWindow = window
            window.showWindow(nil)
            window.window?.center()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func openSmartSearch() {
        guard let appState else { return }
        searchWindow?.close()
        searchWindow = nil
        let coordinator = IntelligenceSearchCoordinator(
            search: { [weak appState] query in
                guard let appState else { return [] }
                return await appState.smartSearch(query)
            },
            collections: { [weak appState] query in
                guard let appState else { return [] }
                return await appState.smartCollections(matching: query)
            },
        )
        let root = SmartSearchView(
            coordinator: coordinator,
            onOpen: { [weak appState] id in appState?.openIntelligenceRecord(id) }
        )
        let window = Self.makeWindow(root, title: "Smart Search", size: NSSize(width: 760, height: 620))
        searchWindow = window
        track(window) { [weak self] in self?.searchWindow = nil }
        window.showWindow(nil)
        window.window?.center()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func compare(leftID: UUID, rightID: UUID) {
        run(.smartCompare, title: IntelligenceFeature.smartCompare.title) { [weak self] in
            guard let self, let appState = self.appState else { return }
            let leftInput = try await appState.intelligenceInput(for: leftID)
            let rightInput = try await appState.intelligenceInput(for: rightID)
            let leftImage = try await self.renderService.render(
                capture: leftInput.capture,
                document: leftInput.document
            )
            let rightImage = try await self.renderService.render(
                capture: rightInput.capture,
                document: rightInput.document
            )
            self.compareWindow?.close()
            self.compareWindow = nil
            let leftTitle = appState.libraryRecord(id: leftID)?.displayTitle ?? leftInput.capture.title
            let rightTitle = appState.libraryRecord(id: rightID)?.displayTitle ?? rightInput.capture.title
            let root = SmartVisualCompareView(
                left: SmartVisualCapture(id: leftID, title: leftTitle, image: leftImage),
                right: SmartVisualCapture(id: rightID, title: rightTitle, image: rightImage)
            )
            let window = Self.makeWindow(root, title: "Smart Compare", size: NSSize(width: 820, height: 580))
            self.compareWindow = window
            self.track(window) { [weak self] in self?.compareWindow = nil }
            window.showWindow(nil)
            window.window?.center()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func run(
        _ feature: IntelligenceFeature,
        title: String,
        operation: @escaping @MainActor () async throws -> Void
    ) {
        guard busyFeature == nil else { return }
        busyFeature = feature
        let token = UUID()
        operationID = token
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.operationID == token { self.busyFeature = nil }
            }
            do {
                try await operation()
            } catch is CancellationError {
                return
            } catch {
                self.appState?.present(error, title: title)
            }
        }
    }

    private static func makeWindow<Content: View>(
        _ content: Content,
        title: String,
        size: NSSize
    ) -> NSWindowController {
        let controller = NSWindowController(
            window: NSWindow(contentViewController: NSHostingController(rootView: content))
        )
        controller.window?.title = title
        controller.window?.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        controller.window?.setContentSize(size)
        controller.window?.isReleasedWhenClosed = false
        return controller
    }

    private func track(
        _ controller: NSWindowController,
        onClose: @escaping @MainActor () -> Void
    ) {
        guard let window = controller.window else { return }
        let key = ObjectIdentifier(controller)
        let delegate = IntelligenceWindowDelegate { [weak self] in
            self?.windowDelegates[key] = nil
            onClose()
        }
        window.delegate = delegate
        windowDelegates[key] = delegate
    }

    private func closeRedactionWindow() {
        redactionWindow?.close()
        redactionWindow = nil
    }

    private static func savePNG(_ data: Data, title: String) async throws {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "TakeAShot-\(Self.safeFilename(title)).png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try data.write(to: url, options: .atomic)
    }

    static func writeReviewedPNG(
        _ data: Data,
        to pasteboard: NSPasteboard = .general
    ) throws {
        guard !data.isEmpty else {
            throw CaptureError.captureFailed(
                "Could not write the reviewed PNG to the clipboard. Try copying again."
            )
        }
        let item = NSPasteboardItem()
        guard item.setData(data, forType: .png) else {
            throw CaptureError.captureFailed(
                "Could not write the reviewed PNG to the clipboard. Try copying again."
            )
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            throw CaptureError.captureFailed(
                "Could not write the reviewed PNG to the clipboard. Try copying again."
            )
        }
    }

    private static func safeFilename(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(.init(charactersIn: "-_"))
        let words = value.components(separatedBy: allowed.inverted).filter { !$0.isEmpty }
        return String(words.joined(separator: "-").prefix(48)).isEmpty
            ? "redacted"
            : String(words.joined(separator: "-").prefix(48))
    }

    private func feature(for action: CaptureAssistantAction) -> IntelligenceFeature {
        switch action {
        case .askScreenshot: .askScreenshot
        case .copyForAI: .copyForAI
        case .screenshotToMarkdown: .screenshotToMarkdown
        }
    }
}

@MainActor
private final class IntelligenceWindowDelegate: NSObject, NSWindowDelegate {
    private let onClose: @MainActor () -> Void

    init(onClose: @escaping @MainActor () -> Void) {
        self.onClose = onClose
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }
}

@MainActor
private struct SmartCompareSelectionView: View {
    let records: [CaptureRecord]
    let onCompare: (UUID, UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var leftID: UUID?
    @State private var rightID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Choose two rendered captures", systemImage: "square.2.layers.3d")
                .font(.title3.weight(.bold))
            Text("Smart Compare uses the current crop and annotations for both captures.")
                .foregroundStyle(.secondary)
            Picker("Before", selection: $leftID) {
                Text("Choose a capture").tag(nil as UUID?)
                ForEach(records) { record in
                    Text(record.displayTitle).tag(record.id as UUID?)
                }
            }
            Picker("After", selection: $rightID) {
                Text("Choose a capture").tag(nil as UUID?)
                ForEach(records) { record in
                    Text(record.displayTitle).tag(record.id as UUID?)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Compare") {
                    guard let leftID, let rightID, leftID != rightID else { return }
                    onCompare(leftID, rightID)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(leftID == nil || rightID == nil || leftID == rightID)
            }
        }
        .padding(24)
        .frame(minWidth: 480)
    }
}

@MainActor
private struct SmartSearchView: View {
    let coordinator: IntelligenceSearchCoordinator
    let onOpen: (UUID) -> Void

    init(
        coordinator: IntelligenceSearchCoordinator,
        onOpen: @escaping (UUID) -> Void
    ) {
        self.coordinator = coordinator
        self.onOpen = onOpen
    }

    @State private var query = ""
    @State private var mode: SmartSearchMode = .automatic
    @State private var results: [SmartSearchResult] = []
    @State private var collections: [SmartCollection] = []
    @State private var isSearching = false
    @State private var activeCollection: SmartCollection?
    @State private var searchGeneration = IntelligenceSearchGeneration()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Search captures (try ‘receipts today’)", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(search)
                Picker("Search mode", selection: $mode) {
                    Text("Automatic").tag(SmartSearchMode.automatic)
                    Text("Literal").tag(SmartSearchMode.literalOnly)
                    Text("Semantic").tag(SmartSearchMode.semanticOnly)
                }
                .frame(width: 130)
                Button("Search", action: search)
                    .buttonStyle(.borderedProminent)
            }
            if let activeCollection {
                HStack(spacing: 8) {
                    Label("Collection: \(activeCollection.title)", systemImage: "line.3.horizontal.decrease.circle")
                        .font(.caption.weight(.semibold))
                    Button("Clear filter") {
                        self.activeCollection = nil
                        search()
                    }
                    .buttonStyle(.link)
                }
            }
            if isSearching { ProgressView("Searching locally…") }
            HStack(alignment: .top, spacing: 16) {
                collectionList
                resultList
            }
        }
        .padding(18)
        .task(id: searchGeneration.value) {
            await searchNow(generation: searchGeneration.value)
        }
    }

    private var collectionList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Collections").font(.headline)
            if collections.isEmpty {
                Text("No category or tag collections yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(collections) { collection in
                            Button {
                                query = ""
                                activeCollection = collection
                                searchGeneration.next()
                            } label: {
                                HStack {
                                    Text(collection.title)
                                    Spacer()
                                    Text("\(collection.count)")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .frame(width: 220, alignment: .leading)
    }

    private var resultList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Results").font(.headline)
            if results.isEmpty {
                ContentUnavailableView("No matching captures", systemImage: "magnifyingglass")
            } else {
                List(results) { result in
                    Button {
                        onOpen(result.record.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(result.record.displayTitle).font(.body.weight(.semibold))
                                Spacer()
                                Text(String(format: "%.2f", result.score))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if let match = result.matches.first {
                                Text(match.snippet)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func search() {
        activeCollection = nil
        searchGeneration.next()
    }

    private func searchNow(generation: Int) async {
        isSearching = true
        let snapshot: (results: [SmartSearchResult], collections: [SmartCollection])
        if let activeCollection {
            let request = coordinator.query(for: activeCollection, mode: mode)
            async let matches = coordinator.search(request)
            async let groups = coordinator.collections(request)
            snapshot = (await matches, await groups)
        } else {
            let result = await coordinator.run(text: query, mode: mode)
            snapshot = (result.results, result.collections)
        }
        guard !Task.isCancelled, searchGeneration.accepts(generation) else { return }
        results = snapshot.results
        collections = snapshot.collections
        isSearching = false
    }
}
