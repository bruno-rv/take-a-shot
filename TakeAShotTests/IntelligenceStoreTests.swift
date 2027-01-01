import AppKit
import SQLite3
import XCTest
@testable import TakeAShot

final class IntelligenceStoreTests: XCTestCase {
    func testPassagesPreserveReadingOrderAndWholeLineProvenance() throws {
        let id = UUID()
        let lines = ["A", "B", "longer", "A", "B"].map { line($0) }
        let passages = CapturePassage.group(lines, for: id, budget: 3)
        XCTAssertEqual(passages.map(\.text), ["A\nB", "longer", "A\nB"])
        XCTAssertEqual(passages.map(\.ordinal), [0, 1, 2])
        XCTAssertEqual(passages.flatMap(\.lines), lines)
        XCTAssertTrue(passages.allSatisfy { $0.captureID == id })
        XCTAssertEqual(passages[0].textDigest, passages[2].textDigest)
        XCTAssertNotEqual(passages[0].textDigest, passages[1].textDigest)
        XCTAssertTrue(CapturePassage.group([], for: id).isEmpty)
    }

    func testIndexRoundTripAtomicReplacementAndCascade() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(IntelligenceStore.filename)
        let id = UUID()
        let lines = [line("Preço '€'\u{0}東京"), line(String(repeating: "A", count: 800)), line("last")]
        let index = try IntelligenceStore(url: url)
        let expected = try index.replace(id: id, source: "first", metadata: sampleMetadata, lines: lines)
        XCTAssertEqual(try IntelligenceStore(url: url).summaries()[id], expected)
        XCTAssertEqual(try index.passages(for: id, source: "first").flatMap(\.lines), lines)
        XCTAssertEqual(try index.passages(for: id, source: "first").count, 3)
        // Simulate an encoder failure after the previous row was removed.
        let invalid = OCRLine(text: "bad", bounds: lines[0].bounds, confidence: .nan)
        XCTAssertThrowsError(try index.replace(id: id, source: "second", metadata: sampleMetadata, lines: [invalid]))
        XCTAssertEqual(try index.summaries()[id], expected)
        XCTAssertEqual(try index.passages(for: id, source: "first").flatMap(\.lines), lines)
        try index.replace(id: id, source: "third", metadata: sampleMetadata, lines: [])
        XCTAssertEqual(try index.summaries()[id]?.text, "")
        XCTAssertTrue(try index.passages(for: id, source: "third").isEmpty)
        try index.replace(id: id, source: "fourth", metadata: sampleMetadata, lines: lines)
        try index.delete(id)
        XCTAssertTrue(try index.summaries().isEmpty)
        XCTAssertTrue(try index.passages(for: id, source: "fourth").isEmpty)
        XCTAssertEqual(try scalar("SELECT count(*) FROM passages", url: url), 0)
    }

    func testSmartExportNamesAreSanitizedAndNeverRevealEditedContent() async throws {
        let id = UUID()
        let exporter = LiveAppCaptureExporter { _ in "../Schema: relatório/data.csv" }
        var document = AnnotationDocument(captureID: id)
        let suggested = await exporter.suggestedName(for: document, format: .jpeg)
        XCTAssertEqual(suggested, "Schema relatório data csv-\(id.uuidString.prefix(6)).jpg")
        document.cropRect = .init(x: 0.1, y: 0, width: 0.9, height: 1)
        let cropped = await exporter.suggestedName(for: document, format: .png)
        XCTAssertEqual(cropped, "TakeAShot-\(id.uuidString).png")
        document.cropRect = nil
        document.items = [.highlight(.init(id: UUID(), rect: .init(x: 0, y: 0, width: 1, height: 1), color: .red, amount: 1))]
        let edited = await exporter.suggestedName(for: document, format: .png)
        XCTAssertEqual(edited, cropped)
    }

    func testLibraryIndexesNativePixelsAndPreservesManualFieldsAcrossRelaunch() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let recognizer = SampleDocument()
        let store = library(root, recognizer)
        let capture = try sampleCapture()
        _ = try await store.persist(image: capture)
        try await store.updateTags(id: capture.id, tags: ["My Label"])
        let record = try await analyzed(store)
        XCTAssertEqual(record.displayTitle, sampleMetadata.title)
        XCTAssertEqual(record.title, capture.title)
        XCTAssertEqual(record.tags, ["My Label"])
        XCTAssertEqual(record.ocrText, "Vision 2400 × 28")
        let persisted = try JSONDecoder().decode(
            [CaptureRecord].self, from: Data(contentsOf: root.appendingPathComponent("index.json"))
        )
        XCTAssertNil(persisted.first?.metadata)
        XCTAssertEqual(persisted.first?.ocrText, "")
        XCTAssertEqual(persisted.first?.tags, ["My Label"])
        let next = library(root, recognizer)
        let restored = try await next.load()
        XCTAssertEqual(restored, [record])
        for term in ["Original", "ViSion 2400", "SCHEMA", "table", "cafe", "ColUmns", "my label"] {
            let hits = await next.search(term)
            XCTAssertEqual(hits.map(\.id), [capture.id], term)
        }
        let count = await recognizer.calls
        XCTAssertEqual(count, 1)
        let passages = try await next.passages(for: capture.id)
        XCTAssertEqual(passages.flatMap(\.lines), [line("Vision 2400 × 28")])
        try await next.delete(id: capture.id)
        let index = try IntelligenceStore(url: root.appendingPathComponent(IntelligenceStore.filename))
        XCTAssertTrue(try index.summaries().isEmpty)
        let removed = try await next.passages(for: capture.id)
        XCTAssertTrue(removed.isEmpty)
    }

    func testLegacyTextStaysSearchableUntilBackfillAndCacheCanBeRebuilt() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = CaptureLibraryStore(rootURL: root, ocr: LegacyText())
        let capture = try sampleCapture()
        _ = try await legacy.persist(image: capture)
        try await waitFor { await !legacy.search("legacy").isEmpty }
        let recognizer = SampleDocument()
        let store = library(root, recognizer)
        let old = try await store.load(matching: "legacy")
        XCTAssertEqual(old.first?.id, capture.id)
        _ = try await analyzed(store)
        let url = root.appendingPathComponent(IntelligenceStore.filename)
        try Data("damaged cache".utf8).write(to: url, options: .atomic)
        let next = library(root, recognizer)
        let recovered = try await next.load()
        XCTAssertEqual(recovered.first?.title, capture.title)
        _ = try await analyzed(next)
        try FileManager.default.removeItem(at: url)
        let uncached = try await next.load()
        XCTAssertNil(uncached.first?.metadata)
        _ = try await analyzed(next)
        let count = await recognizer.calls
        XCTAssertEqual(count, 3)
        let index = try IntelligenceStore(url: url)
        XCTAssertEqual(try index.summaries()[capture.id]?.metadata, sampleMetadata)
    }

    func testReplacedOriginalCannotReuseOldCitationsAndGetsReindexed() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = library(root, SampleDocument())
        let capture = try sampleCapture()
        _ = try await store.persist(image: capture)
        _ = try await analyzed(store)
        let url = try await store.originalURL(for: capture.id)
        let replacement = try TestImage.solid(width: 120, height: 28, color: .green)
        try ImageExporter.pngData(for: replacement).write(to: url, options: .atomic)
        let stale = try await store.passages(for: capture.id)
        XCTAssertTrue(stale.isEmpty)
        let results = try await store.load(matching: "2400")
        XCTAssertTrue(results.isEmpty)
        let refreshed = try await analyzed(store)
        XCTAssertEqual(refreshed.ocrText, "Vision 120 × 28")
        let current = try await store.passages(for: capture.id)
        XCTAssertEqual(current.map(\.text), [refreshed.ocrText])
    }

    func testFailedAnalysisIsRetriableAndDoesNotLoopOnReload() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let recognizer = SampleDocument(shouldFailOnce: true)
        let store = library(root, recognizer)
        let capture = try sampleCapture()
        _ = try await store.persist(image: capture)
        try await waitFor { await store.search("").first?.analysisState == .failed }
        let loaded = try await store.load()
        XCTAssertEqual(loaded.first?.analysisState, .failed)
        let count = await recognizer.calls
        XCTAssertEqual(count, 1)
        try await store.reanalyze(id: capture.id)
        let record = try await analyzed(store)
        XCTAssertEqual(record.metadata, sampleMetadata)
        XCTAssertEqual(record.analysisState, .idle)
    }

    func testDeletionDuringRecognitionDoesNotResurrectLocalData() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let recognizer = SampleDocument(paused: true)
        let store = library(root, recognizer)
        let capture = try sampleCapture()
        _ = try await store.persist(image: capture)
        try await waitFor { await recognizer.calls > 0 }
        let anotherProcess = library(root, SampleDocument())
        try await anotherProcess.delete(id: capture.id)
        await recognizer.resume()
        try await waitFor { await store.search("").first?.analysisState != .processing }
        let url = root.appendingPathComponent(IntelligenceStore.filename)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let all = try await store.load()
        XCTAssertTrue(all.isEmpty)
    }

    func testDeleteRemovesOriginalWhenAnalysisIndexHasNewerSchema() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CaptureLibraryStore(rootURL: root, ocr: LegacyText())
        let capture = try sampleCapture()
        let record = try await store.persist(image: capture)
        await store.cancelPendingOCR()

        let analysisURL = root.appendingPathComponent(IntelligenceStore.filename)
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        XCTAssertEqual(
            sqlite3_open_v2(
                analysisURL.path,
                &connection,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
                nil
            ),
            SQLITE_OK
        )
        XCTAssertEqual(
            sqlite3_exec(connection, "PRAGMA user_version = 999", nil, nil, nil),
            SQLITE_OK
        )
        let originalURL = root.appendingPathComponent(record.originalFilename)
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))

        try await store.delete(id: capture.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: originalURL.path))
        let records = try JSONDecoder().decode(
            [CaptureRecord].self,
            from: Data(contentsOf: root.appendingPathComponent("index.json"))
        )
        XCTAssertTrue(records.isEmpty)
        XCTAssertEqual(try scalar("PRAGMA user_version", url: analysisURL), 999)
    }

    func testUnsafeIndexPathCannotWriteThroughSymbolicLink() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("other-file")
        let contents = Data("other data".utf8)
        try contents.write(to: target)
        let url = root.appendingPathComponent(IntelligenceStore.filename)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        let store = library(root, SampleDocument())
        let capture = try sampleCapture()
        _ = try await store.persist(image: capture)
        try await waitFor { await store.search("").first?.analysisState == .failed }
        let all = try await store.load()
        XCTAssertEqual(all.first?.id, capture.id)
        XCTAssertEqual(try Data(contentsOf: target), contents)
    }

    @MainActor
    func testAnalysisRefreshesFilteredLibraryAndTableReadsCurrentCrop() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let recognizer = SampleDocument(paused: true)
        let store = library(root, recognizer)
        let capture = try sampleCapture()
        _ = try await store.persist(image: capture)
        let state = AppState(
            library: store, recording: RecordingEngine(), exporter: LiveAppCaptureExporter(),
            captureAction: { _, _, _ in }, cancelCaptureAction: {}, recordingTargetPicker: { nil }
        )
        let doc = AnnotationDocument(captureID: capture.id, cropRect: .init(x: 0.5, y: 0, width: 0.5, height: 1))
        state.receiveCapture(capture, document: doc)
        state.search("schema")
        try await waitFor { state.libraryRecords.count == 1 }
        XCTAssertTrue(state.records.isEmpty)
        await recognizer.resume()
        try await waitFor { state.records.first?.metadata == sampleMetadata }
        XCTAssertEqual(state.searchText, "schema")
        XCTAssertEqual(state.libraryRecords.first?.displayTitle, sampleMetadata.title)
        state.showTable()
        let source = try XCTUnwrap(state.tableSource)
        XCTAssertFalse(state.canStartCapture)
        XCTAssertFalse(state.canStartRecording)
        let edited = try await source.render()
        XCTAssertEqual(edited.width, 1200)
        XCTAssertEqual(edited.height, 28)
        state.tableSource = nil
        state.deleteRecord(capture.id)
        try await waitFor {
            let indexedRecords = await store.search("")
            return indexedRecords.isEmpty && state.libraryRecords.isEmpty && state.records.isEmpty
        }
        XCTAssertTrue(state.canStartCapture)
    }

    private func library(_ root: URL, _ recognizer: SampleDocument) -> CaptureLibraryStore {
        CaptureLibraryStore(rootURL: root, ocr: recognizer, metadataGenerator: SampleGenerator())
    }

    private func analyzed(_ store: CaptureLibraryStore) async throws -> CaptureRecord {
        try await waitFor { await store.search("").first?.metadata != nil }
        let result = await store.search("")
        return try XCTUnwrap(result.first)
    }

    private func waitFor(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !(await condition()) {
            if ContinuousClock.now > deadline { throw CocoaError(.coderValueNotFound) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func scalar(_ sql: String, url: URL) throws -> Int32 {
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        guard sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadCorruptFile) }
        return sqlite3_column_int(statement, 0)
    }
}

private let sampleMetadata = CaptureMetadata(
    title: "Schema overview", category: "Table", tags: ["Café"],
    summary: "Three columns of data.", language: "en", generator: "test"
)

private func sampleCapture() throws -> CapturedImage {
    let image = try TestImage.solid(width: 2400, height: 28, color: .orange)
    return CapturedImage(
        id: UUID(), kind: .area, title: "Original title", createdAt: .now, image: image,
        pixelSize: .init(width: image.width, height: image.height)
    )
}

private func line(_ text: String) -> OCRLine {
    OCRLine(text: text, bounds: .init(x: 0.1, y: 0.2, width: 0.5, height: 0.1), confidence: 0.95)
}

private struct SampleGenerator: CaptureMetadataGenerating {
    func generate(text: String, sourceTitle: String) async throws -> CaptureMetadata { sampleMetadata }
}

private struct LegacyText: OCRRecognizing {
    func recognizeText(in image: CGImage) async throws -> String { "legacy" }
}

private actor SampleDocument: DocumentRecognizing {
    private(set) var calls = 0
    private var shouldFailOnce: Bool
    private var paused: Bool

    init(shouldFailOnce: Bool = false, paused: Bool = false) {
        self.shouldFailOnce = shouldFailOnce
        self.paused = paused
    }

    func resume() { paused = false }

    func recognizeLines(in image: CGImage) async throws -> [OCRLine] {
        calls += 1
        while paused { try await Task.sleep(for: .milliseconds(10)) }
        if shouldFailOnce {
            shouldFailOnce = false
            throw CocoaError(.fileReadUnknown)
        }
        return [line("Vision \(image.width) × \(image.height)")]
    }

    func recognizeText(in image: CGImage) async throws -> String {
        try await recognizeLines(in: image).map(\.text).joined(separator: "\n")
    }
}
