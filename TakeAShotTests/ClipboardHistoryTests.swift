import AppKit
import Combine
import XCTest
@testable import TakeAShot

final class ClipboardHistoryTests: XCTestCase {
    func testLatestFirstBoundedAndDuplicateMovesToFront() {
        var history = ClipboardHistory()
        for index in 0...ClipboardHistory.limit {
            history.record(.init(.text(String(index)), title: String(index)))
        }
        XCTAssertEqual(history.items.count, 10)
        XCTAssertEqual(history.items.last?.content, .text("1"))
        history.record(.init(.text("1"), title: "Reused"))
        XCTAssertEqual(history.items.first?.title, "Reused")
        XCTAssertEqual(history.items.last?.content, .text("2"))
        XCTAssertEqual(history.items.count, 10)
    }

    func testRemovingCaptureDropsEveryVersionAndPreservesOtherContent() {
        var history = ClipboardHistory()
        let id = UUID()
        var document = AnnotationDocument(captureID: id)
        history.record(.init(.image(document), title: "Original"))
        document.cropRect = NormalizedRect(x: 0, y: 0, width: 0.1, height: 1)
        history.record(.init(.image(document), title: "Cropped"))
        let recording = UUID()
        history.record(.init(.recording(recording), title: "Recording"))
        history.record(.init(.color("#F08010"), title: "Color"))
        XCTAssertEqual(history.items.count, 4)
        history.removeCapture(id)
        XCTAssertEqual(history.items.map(\.content), [.color("#F08010"), .recording(recording)])
        history.removeCapture(recording)
        XCTAssertEqual(history.items.map(\.content), [.color("#F08010")])
    }

    @MainActor
    func testTextAndColorReplayPreserveContentAndClearForgetsBoth() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = makeState(directory)
        let text = "Olá\n  SELECT * FROM vendas"
        let message = await state.runScreenTool(.textSniper) {
            XCTAssertFalse(state.canStartRecording)
            XCTAssertFalse(state.canStartCapture)
            let nested = await state.runScreenTool(.colorPicker) { XCTFail("Overlapping tool"); return nil }
            XCTAssertNil(nested)
            return text
        }
        XCTAssertEqual(message, "Text copied")
        let color = await state.runScreenTool(.colorPicker) { "#112233" }
        XCTAssertEqual(color, "Copied #112233")
        XCTAssertTrue(state.canStartRecording)
        let item = try XCTUnwrap(state.clipboardHistory.items.last)
        XCTAssertEqual(item.title, "Olá SELECT * FROM vendas")
        var output: [String] = []
        await state.recopy(item) { output.append($0) }
        XCTAssertEqual(state.clipboardHistory.items.first?.content, .text(text))
        let swatch = try XCTUnwrap(state.clipboardHistory.items.last)
        await state.recopy(swatch) { output.append($0) }
        state.clearClipboardHistory()
        await state.recopy(item) { output.append($0) }
        XCTAssertEqual(output, [text, "#112233"])
        XCTAssertTrue(state.clipboardHistory.items.isEmpty)
        XCTAssertNil(state.activeCapture)
        XCTAssertTrue(state.libraryRecords.isEmpty)
    }

    @MainActor
    func testCancelledFailedAndBlockedToolsDontProduceHistory() async {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = makeState(directory)
        _ = await state.runScreenTool(.colorPicker) { nil }
        _ = await state.runScreenTool(.textSniper) { throw CancellationError() }
        XCTAssertNil(state.presentedError)
        state.isComposerPresented = true
        _ = await state.runScreenTool(.colorPicker) { XCTFail("Composer open"); return "#AAAAAA" }
        state.isComposerPresented = false
        _ = await state.runScreenTool(.textSniper) { throw CaptureError.permissionDenied }
        XCTAssertEqual(state.presentedError?.recovery, .openScreenRecordingSettings)
        XCTAssertFalse(state.isScreenToolActive)
        XCTAssertTrue(state.clipboardHistory.items.isEmpty)
    }

    @MainActor
    func testFailedImageCopyIsNeverRecorded() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = makeState(directory, exporter: HistoryExporter(fail: true))
        let capture = try makeCapture()
        let copied = await state.copyCaptureForPostCapture(capture, document: .init(captureID: capture.id))
        XCTAssertFalse(copied)
        XCTAssertTrue(state.clipboardHistory.items.isEmpty)
        XCTAssertEqual(state.presentedError?.title, "Copy Failed")
    }

    @MainActor
    func testRecentsIgnoreSearchAndHistoryRestoresOriginalEditSnapshotUntilDeletion() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = CaptureLibraryStore(rootURL: directory, ocr: EmptyOCR())
        let capture = try makeCapture()
        _ = try await library.persist(image: capture)
        let exporter = HistoryExporter()
        let state = makeState(directory, exporter: exporter)
        let loaded = expectation(description: "Recent capture available")
        let ready = state.$libraryRecords.first { !$0.isEmpty }.sink { _ in loaded.fulfill() }
        defer { ready.cancel() }
        await fulfillment(of: [loaded], timeout: 2)
        state.search("nothing matches")
        let filtered = expectation(description: "Filtered editor")
        let query = state.$records.first { $0.isEmpty }.sink { _ in filtered.fulfill() }
        defer { query.cancel() }
        await fulfillment(of: [filtered], timeout: 2)
        XCTAssertEqual(state.libraryRecords.first?.id, capture.id)
        let initial = AnnotationDocument(captureID: capture.id)
        let copied = await state.copyCaptureForPostCapture(capture, document: initial)
        XCTAssertTrue(copied)
        let item = try XCTUnwrap(state.clipboardHistory.items.first)
        let edited = AnnotationDocument(
            captureID: capture.id, cropRect: .init(x: 0.5, y: 0, width: 0.5, height: 1)
        )
        try await library.saveAnnotations(edited, for: capture.id)
        let changed = expectation(description: "Copy latest version from menu")
        let update = state.$clipboardHistory.first { $0.items.count == 2 }.sink { _ in changed.fulfill() }
        defer { update.cancel() }
        state.copyRecord(capture.id)
        await fulfillment(of: [changed], timeout: 2)
        await state.recopy(item)
        let copies = await exporter.copied
        XCTAssertEqual(copies, [initial, edited, initial])
        let removed = expectation(description: "Deletion prunes history")
        let deletion = state.$clipboardHistory.first { $0.items.isEmpty }.sink { _ in removed.fulfill() }
        defer { deletion.cancel() }
        state.deleteRecord(capture.id)
        await fulfillment(of: [removed], timeout: 2)
        XCTAssertTrue(state.clipboardHistory.items.isEmpty)
    }

    private struct EmptyOCR: OCRRecognizing {
        func recognizeText(in image: CGImage) async throws -> String { "" }
    }

    @MainActor
    private func makeState(_ directory: URL, exporter: HistoryExporter = HistoryExporter()) -> AppState {
        AppState(
            library: CaptureLibraryStore(rootURL: directory, ocr: EmptyOCR()),
            recording: RecordingEngine(), exporter: exporter, captureAction: { _, _, _ in },
            cancelCaptureAction: {}, recordingTargetPicker: { nil }
        )
    }

    private func makeCapture() throws -> CapturedImage {
        CapturedImage(
            id: UUID(), kind: .area, title: "Example", createdAt: .now,
            image: try TestImage.solid(width: 8, height: 4, color: .white),
            pixelSize: .init(width: 8, height: 4)
        )
    }
}

private actor HistoryExporter: AppCaptureExporting {
    private let fail: Bool
    private(set) var copied: [AnnotationDocument] = []
    init(fail: Bool = false) { self.fail = fail }

    func copy(capture: CapturedImage, document: AnnotationDocument) async throws {
        if fail { throw CocoaError(.fileWriteUnknown) }
        copied.append(document)
    }

    func copyFile(at url: URL) async throws {}
    func saveFile(at url: URL) async throws {}
    func discardFile(at url: URL) async throws {}
    func save(capture: CapturedImage, document: AnnotationDocument, format: ExportFormat) async throws {}
    func inspectRecording(at url: URL, format: RecordingFormat, createdAt: Date) async throws -> RecordedMedia {
        throw CocoaError(.featureUnsupported)
    }
}
