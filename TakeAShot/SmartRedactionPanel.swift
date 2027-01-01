import AppKit
import SwiftUI

struct SmartRedactionReviewActions {
    let copyPNG: @MainActor (Data) async throws -> Void
    let savePNG: @MainActor (Data) async throws -> Void
    let cancel: @MainActor () -> Void
}

@MainActor
final class SmartRedactionReviewWindowController: NSObject, NSWindowDelegate {
    private let source: CGImage
    private let analysis: SmartRedactionAnalysis
    private let actions: SmartRedactionReviewActions
    private var panel: NSPanel?

    init(
        image: CGImage,
        analysis: SmartRedactionAnalysis,
        actions: SmartRedactionReviewActions
    ) {
        source = image
        self.analysis = analysis
        self.actions = actions
    }

    func show() {
        panel?.close()
        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 980, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Smart Redaction Review"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        panel.contentView = NSHostingView(
            rootView: SmartRedactionReviewView(
                source: source,
                analysis: analysis,
                actions: actions
            )
        )
        panel.center()
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        panel?.delegate = nil
        panel?.close()
        panel = nil
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === panel else { return true }
        panel = nil
        actions.cancel()
        return true
    }
}

@MainActor
struct SmartRedactionReviewView: View {
    let source: CGImage
    let analysis: SmartRedactionAnalysis
    let actions: SmartRedactionReviewActions

    @State private var selectedSuggestionIDs: Set<UUID>
    @State private var manualRects: [NormalizedRect] = []
    @State private var draftRect: CGRect?
    @State private var isWorking = false
    @State private var errorMessage: String?

    init(
        source: CGImage,
        analysis: SmartRedactionAnalysis,
        actions: SmartRedactionReviewActions
    ) {
        self.source = source
        self.analysis = analysis
        self.actions = actions
        _selectedSuggestionIDs = State(
            initialValue: Set(analysis.suggestions.map(\.id))
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 16) {
                SmartRedactionPreview(
                    source: source,
                    suggestions: analysis.suggestions,
                    selectedSuggestionIDs: selectedSuggestionIDs,
                    manualRects: manualRects,
                    draftRect: $draftRect,
                    onManualRect: { rect in manualRects.append(rect) }
                )
                .frame(minWidth: 560, minHeight: 420)

                suggestionList
                    .frame(width: 300)
            }
            .padding(16)
            Divider()
            footer
        }
        .frame(minWidth: 980, minHeight: 680)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Review sensitive areas before exporting")
                .font(.headline)
            Text(
                "The original in your library remains separate, intact, and searchable. "
                    + "Copy and Save use only the clean PNG rendered here."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            if let warning = analysis.automaticDetectionWarning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var suggestionList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Suggestions")
                    .font(.headline)
                Spacer()
                Text("\(selectedSuggestionIDs.count + manualRects.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if analysis.suggestions.isEmpty {
                Text("No automatic suggestions. Drag over an area in the preview to redact it manually.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                List {
                    ForEach(analysis.suggestions) { suggestion in
                        Toggle(
                            isOn: Binding(
                                get: { selectedSuggestionIDs.contains(suggestion.id) },
                                set: { isSelected in
                                    if isSelected {
                                        selectedSuggestionIDs.insert(suggestion.id)
                                    } else {
                                        selectedSuggestionIDs.remove(suggestion.id)
                                    }
                                }
                            )
                        ) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(suggestion.label)
                                    .font(.body)
                                Text(suggestion.maskedPreview)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel(suggestion.label)
                    }
                }
                .listStyle(.inset)
            }

            if !manualRects.isEmpty {
                Label(
                    "\(manualRects.count) manual area\(manualRects.count == 1 ? "" : "s")",
                    systemImage: "hand.draw"
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            Text("Drag directly over the preview to add a manual redaction.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            HStack {
                Button("Close") {
                    actions.cancel()
                }
                Spacer()
                Button("Copy clean PNG") {
                    performCopy()
                }
                .disabled(isWorking || selectedSuggestionIDs.isEmpty && manualRects.isEmpty)
                Button("Save clean PNG") {
                    performSave()
                }
                .disabled(isWorking || selectedSuggestionIDs.isEmpty && manualRects.isEmpty)
            }
        }
        .padding(16)
    }

    private func selection() -> SmartRedactionSelection {
        SmartRedactionSelection(
            selectedSuggestionIDs: selectedSuggestionIDs,
            manualRects: manualRects
        )
    }

    private func output() throws -> SmartRedactionOutput {
        try SmartRedactionEngine().apply(selection(), to: analysis, source: source)
    }

    private func performCopy() {
        Task {
            await perform { output in
                let data = try SmartRedactionEngine.pngData(for: output.image)
                try await actions.copyPNG(data)
            }
        }
    }

    private func performSave() {
        Task {
            await perform { output in
                let data = try SmartRedactionEngine.pngData(for: output.image)
                try await actions.savePNG(data)
            }
        }
    }

    private func perform(
        _ operation: @escaping (SmartRedactionOutput) async throws -> Void
    ) async {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        do {
            try await operation(output())
        } catch {
            errorMessage = error.localizedDescription
        }
        isWorking = false
    }
}

private struct SmartRedactionPreview: View {
    let source: CGImage
    let suggestions: [SmartRedactionSuggestion]
    let selectedSuggestionIDs: Set<UUID>
    let manualRects: [NormalizedRect]
    @Binding var draftRect: CGRect?
    let onManualRect: (NormalizedRect) -> Void

    var body: some View {
        GeometryReader { proxy in
            let imageRect = SmartRedactionEngine.imageRect(
                for: CGSize(width: source.width, height: source.height),
                in: proxy.size
            )
            ZStack {
                Color.black
                Image(decorative: source, scale: 1)
                    .resizable()
                    .frame(width: imageRect.width, height: imageRect.height)
                    .position(x: imageRect.midX, y: imageRect.midY)
                ForEach(Array(finalRects.enumerated()), id: \.offset) { _, rect in
                    redactionView(for: rect, in: imageRect)
                }
                if let draftRect {
                    Rectangle()
                        .fill(Color.black.opacity(0.82))
                        .overlay(Rectangle().stroke(Color.yellow, lineWidth: 2))
                        .frame(width: draftRect.width, height: draftRect.height)
                        .position(x: draftRect.midX, y: draftRect.midY)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { value in
                        draftRect = CGRect(
                            x: min(value.startLocation.x, value.location.x),
                            y: min(value.startLocation.y, value.location.y),
                            width: abs(value.location.x - value.startLocation.x),
                            height: abs(value.location.y - value.startLocation.y)
                        )
                    }
                    .onEnded { value in
                        defer { draftRect = nil }
                        let dragRect = CGRect(
                            x: min(value.startLocation.x, value.location.x),
                            y: min(value.startLocation.y, value.location.y),
                            width: abs(value.location.x - value.startLocation.x),
                            height: abs(value.location.y - value.startLocation.y)
                        )
                        if let rect = SmartRedactionEngine.normalizedRect(
                            from: dragRect,
                            in: imageRect
                        ) {
                            onManualRect(rect)
                        }
                    }
            )
        }
    }

    private var finalRects: [NormalizedRect] {
        SmartRedactionEngine.finalRedactionRects(
            SmartRedactionSelection(
                selectedSuggestionIDs: selectedSuggestionIDs,
                manualRects: manualRects
            ),
            suggestions: suggestions,
            width: source.width,
            height: source.height
        )
    }

    private func redactionView(for rect: NormalizedRect, in imageRect: CGRect) -> some View {
        Rectangle()
            .fill(Color.black)
            .overlay(Rectangle().stroke(Color.white.opacity(0.8), lineWidth: 1))
            .frame(
                width: CGFloat(rect.width) * imageRect.width,
                height: CGFloat(rect.height) * imageRect.height
            )
            .position(
                x: imageRect.minX + (CGFloat(rect.x) + CGFloat(rect.width) / 2) * imageRect.width,
                y: imageRect.minY + (CGFloat(rect.y) + CGFloat(rect.height) / 2) * imageRect.height
            )
    }
}
