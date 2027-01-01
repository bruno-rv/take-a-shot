import AVKit
import AppKit
import CoreMedia
import SwiftUI

@MainActor
struct RecordingIntelligenceView: View {
    @ObservedObject var controller: RecordingIntelligenceController
    @State private var confirmsSpeechModelInstall = false

    let player: AVPlayer
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            VideoPlayer(player: player)
                .frame(minHeight: 240, idealHeight: 360, maxHeight: 480)
            Divider()
            content
        }
        .frame(minWidth: 760, minHeight: 620)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDisappear { player.pause() }
        .confirmationDialog(
            "Install \(Self.localeName(controller.request.locale)) speech model?",
            isPresented: $confirmsSpeechModelInstall,
            titleVisibility: .visible
        ) {
            Button("Install Language Package") {
                controller.installSpeechModel()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only the selected language package will be downloaded from Apple. Your recording audio stays on this Mac.")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Label("Recording Intelligence", systemImage: "waveform.and.magnifyingglass")
                .font(.headline)
            Spacer()
            if case .processing = controller.state {
                Button("Cancel", action: controller.cancel)
                    .keyboardShortcut(.cancelAction)
            } else if controller.isInstallingSpeechModel {
                Button("Cancel", action: controller.cancel)
                    .keyboardShortcut(.cancelAction)
            } else if case .needsSpeechModel = controller.state {
                EmptyView()
            } else if case .needsLocale = controller.state {
                EmptyView()
            } else {
                Button("Analyze Again", action: controller.analyze)
            }
            Button("Close", action: onClose)
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let summary = controller.result?.summary, !summary.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Summary")
                        .font(.subheadline.weight(.semibold))
                    Text(summary)
                        .textSelection(.enabled)
                }
            } else if case .completed = controller.state {
                Text("No spoken words were detected.")
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                TextField("Search transcript", text: $controller.query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search transcript")
                stateLabel
            }

            if case .failed(let message) = controller.state {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            if case .needsSpeechModel = controller.state {
                speechModelPrompt
            }

            if case .needsLocale = controller.state {
                localePrompt
            }

            if case .processing = controller.state {
                ProgressView(progressLabel)
                    .controlSize(.small)
            }

            if controller.isInstallingSpeechModel {
                ProgressView("Downloading the language package…")
                    .controlSize(.small)
            }

            if controller.result != nil {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(controller.matches) { match in
                            Button {
                                controller.seek(to: match)
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    Text(Self.timestamp(match.start))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 62, alignment: .leading)
                                    Text(match.snippet)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .contentShape(Rectangle())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 7)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                "Jump to \(Self.timestamp(match.start)): \(match.snippet)"
                            )
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                .overlay {
                    if controller.matches.isEmpty {
                        ContentUnavailableView(
                            controller.query.isEmpty ? "No Transcript" : "No Matches",
                            systemImage: controller.query.isEmpty ? "waveform" : "magnifyingglass",
                            description: Text(
                                controller.query.isEmpty
                                    ? "The recording contains no transcribed speech."
                                    : "Try another word or phrase."
                            )
                        )
                    }
                }
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(18)
    }

    private var speechModelPrompt: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Speech model required", systemImage: "arrow.down.circle")
                .font(.subheadline.weight(.semibold))
            Text("Only the selected language package will be downloaded from Apple. Your recording audio stays on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error = controller.installationError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            Button(
                controller.isInstallingSpeechModel ? "Downloading…" : "Install Speech Model",
                action: { confirmsSpeechModelInstall = true }
            )
            .disabled(controller.isInstallingSpeechModel)
        }
    }

    private var localePrompt: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Choose a transcription language", systemImage: "character.book.closed")
                .font(.subheadline.weight(.semibold))
            if controller.supportedSpeechLocales.isEmpty {
                Text("No supported on-device language models were found.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Picker(
                    "Transcription language",
                    selection: $controller.selectedSpeechLocaleIdentifier
                ) {
                    ForEach(controller.supportedSpeechLocales, id: \.identifier) { locale in
                        Text(Self.localeName(locale)).tag(locale.identifier)
                    }
                }
                .onChange(of: controller.selectedSpeechLocaleIdentifier) {
                    controller.selectSpeechLocale(
                        identifier: controller.selectedSpeechLocaleIdentifier
                    )
                }
                Button("Transcribe in Selected Language", action: controller.analyze)
            }
        }
    }

    private var progressLabel: String {
        guard let progress = controller.progress else { return "Analyzing locally…" }
        switch progress.phase {
        case .loading: return "Preparing recording…"
        case .extractingAudio: return "Preparing audio locally…"
        case .transcribing: return "Transcribing on this Mac…"
        case .summarizing: return "Writing a local summary…"
        }
    }

    private var stateLabel: some View {
        Group {
            switch controller.state {
            case .idle: Text("Ready")
            case .processing: Text(progressLabel)
            case .needsSpeechModel: Text("Language model required")
            case .needsLocale: Text("Choose a language")
            case .completed: Text("Completed")
            case .cancelled: Text("Cancelled")
            case .failed: Text("Failed")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private static func timestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private static func localeName(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }
}

@MainActor
final class RecordingIntelligenceWindowController: NSWindowController, NSWindowDelegate {
    private let intelligenceController: RecordingIntelligenceController
    private let stopPlayback: () -> Void
    private let closeAction: () -> Void

    init(
        window: NSWindow,
        controller: RecordingIntelligenceController,
        stopPlayback: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        intelligenceController = controller
        self.stopPlayback = stopPlayback
        closeAction = onClose
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) {
        stopPlayback()
        intelligenceController.cancel()
        closeAction()
    }
}

@MainActor
private final class RecordingIntelligenceWeakWindowReference {
    weak var window: NSWindow?
}

@MainActor
func makeRecordingIntelligenceWindow(
    request: RecordingIntelligenceRequest,
    service: any RecordingIntelligenceServicing = LocalRecordingIntelligenceService(),
    onClose: @escaping () -> Void = {}
) -> NSWindowController {
    let player = AVPlayer(url: request.url)
    let controller = RecordingIntelligenceController(
        request: request,
        service: service,
        onSeek: { [weak player] seconds in
            player?.seek(
                to: CMTime(seconds: max(0, seconds), preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
            player?.play()
        }
    )
    return makeRecordingIntelligenceWindow(
        player: player,
        controller: controller,
        title: request.title,
        onClose: onClose
    )
}

@MainActor
func makeRecordingIntelligenceWindow(
    url: URL,
    title: String,
    controller: RecordingIntelligenceController,
    onClose: @escaping () -> Void = {}
) -> NSWindowController {
    makeRecordingIntelligenceWindow(
        player: AVPlayer(url: url),
        controller: controller,
        title: title,
        onClose: onClose
    )
}

@MainActor
private func makeRecordingIntelligenceWindow(
    player: AVPlayer,
    controller: RecordingIntelligenceController,
    title: String,
    onClose: @escaping () -> Void
) -> NSWindowController {

    let windowReference = RecordingIntelligenceWeakWindowReference()
    let content = RecordingIntelligenceView(
        controller: controller,
        player: player,
        onClose: {
            windowReference.window?.close()
        }
    )
    let hostingController = NSHostingController(rootView: content)
    let createdWindow = NSWindow(contentViewController: hostingController)
    windowReference.window = createdWindow
    createdWindow.title = title.isEmpty ? "Recording Intelligence" : title
    createdWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable]
    createdWindow.setContentSize(NSSize(width: 900, height: 760))
    createdWindow.center()
    createdWindow.isReleasedWhenClosed = false
    createdWindow.setAccessibilityLabel("Recording Intelligence")
    let windowController = RecordingIntelligenceWindowController(
        window: createdWindow,
        controller: controller,
        stopPlayback: { player.pause() },
        onClose: onClose
    )
    controller.start()
    return windowController
}
