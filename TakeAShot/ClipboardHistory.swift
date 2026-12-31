import AppKit
import SwiftUI

/// Only successful copies made by Take a Shot enter this session's history.
/// Keep the edits at copy time, never a second full-resolution screenshot.
struct ClipboardHistory {
    enum Content: Equatable {
        case image(AnnotationDocument)
        case recording(UUID)
        case text(String)
        case color(String)

        var captureID: UUID? {
            switch self {
            case .image(let document): document.captureID
            case .recording(let id): id
            case .text, .color: nil
            }
        }

        var symbol: String {
            switch self {
            case .image: "photo"
            case .recording: "film"
            case .text: "text.viewfinder"
            case .color: "eyedropper"
            }
        }
    }

    struct Item: Identifiable {
        let id = UUID()
        let content: Content
        let title: String

        init(_ content: Content, title: String) {
            self.content = content
            self.title = title
        }
    }

    static let limit = 10
    private(set) var items: [Item] = []

    mutating func record(_ item: Item) {
        items.removeAll { $0.content == item.content }
        items.insert(item, at: 0)
        if items.count > Self.limit { items.removeLast() }
    }

    mutating func removeCapture(_ id: UUID) {
        items.removeAll { $0.content.captureID == id }
    }

    mutating func clear() {
        items.removeAll()
    }

    static func title(_ title: String, date: Date) -> String {
        let time = date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .numeric, time: .standard)
        return "\(title.prefix(38)) · \(time)"
    }
}

struct ClipboardHistoryMenu: View {
    @ObservedObject var state: AppState

    var body: some View {
        Menu("Clipboard History", systemImage: "list.clipboard") {
            Section("Copied in Take a Shot") {
                if state.clipboardHistory.items.isEmpty {
                    Text("No copies this session")
                }
                ForEach(state.clipboardHistory.items) { item in
                    Button(item.title, systemImage: item.content.symbol) {
                        Task { await state.recopy(item) }
                    }
                }
            }

            if !state.libraryRecords.isEmpty {
                Section("Copy Recent Capture") {
                    ForEach(state.libraryRecords.prefix(5)) { record in
                        Button(
                            ClipboardHistory.title(record.title, date: record.createdAt),
                            systemImage: record.kind.isRecording ? "film" : "photo"
                        ) { state.copyRecord(record.id) }
                    }
                }
            }

            Divider()
            Button("Clear Clipboard History") { state.clearClipboardHistory() }
                .disabled(state.clipboardHistory.items.isEmpty)
        }
    }
}

/// A brief confirmation that leaves the previous application in focus.
@MainActor
final class CopyNotice {
    private var panel: NSPanel?
    private var timeout: Task<Void, Never>?

    func show(_ message: String) {
        dismiss()
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? NSScreen.main else { return }
        let view = NSHostingView(rootView:
            Label(message, systemImage: "checkmark.circle.fill")
                .font(.headline)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(.regularMaterial, in: Capsule())
                .fixedSize()
        )
        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: view.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.contentView = view
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.ignoresMouseEvents = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.setFrameOrigin(NSPoint(
            x: screen.visibleFrame.midX - panel.frame.width / 2,
            y: screen.visibleFrame.minY + 36
        ))
        panel.orderFrontRegardless()
        self.panel = panel
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1300))
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    func dismiss() {
        timeout?.cancel()
        timeout = nil
        panel?.orderOut(nil)
        panel = nil
    }
}
