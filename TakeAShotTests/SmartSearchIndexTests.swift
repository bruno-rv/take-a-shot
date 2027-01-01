import AppKit
import SQLite3
import XCTest
@testable import TakeAShot

final class SmartSearchIndexTests: XCTestCase {
    func testLibraryBackfillsLegacyPassagesWithOfflineEmbeddings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "TakeAShot-SmartSearch-Legacy-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let metadata = CaptureMetadata(
            title: "Planeamento", category: "Document", tags: ["project:Atlas"],
            summary: "Resumo", language: "pt", generator: "test"
        )
        let provider = LibraryEmbeddingProvider()
        let first = CaptureLibraryStore(
            rootURL: root,
            ocr: LegacyDocumentRecognizer(),
            metadataGenerator: FixedMetadataGenerator(metadata: metadata),
            smartSearchEmbeddingProvider: provider
        )
        let image = try TestImage.solid(width: 80, height: 40, color: .orange)
        let capture = CapturedImage(
            id: UUID(), kind: .area, title: "Area", createdAt: .now, image: image,
            pixelSize: .init(width: image.width, height: image.height)
        )
        _ = try await first.persist(image: capture)
        try await waitForAnalysis(first)

        let indexURL = root.appendingPathComponent(IntelligenceStore.filename)
        let source: String
        do {
            let index = try IntelligenceStore(url: indexURL)
            source = try XCTUnwrap(index.summaries()[capture.id]?.source)
            try index.replace(
                id: capture.id,
                source: source,
                metadata: metadata,
                lines: [legacyLine()]
            )
        }

        let relaunched = CaptureLibraryStore(
            rootURL: root,
            ocr: LegacyDocumentRecognizer(),
            metadataGenerator: FixedMetadataGenerator(metadata: metadata),
            smartSearchEmbeddingProvider: provider
        )
        _ = try await relaunched.load()
        let literalResults = await relaunched.smartSearch(
            .init(text: "trimestral", mode: .literalOnly)
        )
        XCTAssertEqual(literalResults.map(\.record.id), [capture.id])
        XCTAssertEqual(literalResults.first?.record.ocrText, "previsão trimestral")
        XCTAssertTrue(literalResults.first?.matches.contains(where: { $0.field == .text }) == true)
        let results = await relaunched.smartSearch(
            .init(text: "previsão", mode: .semanticOnly)
        )
        XCTAssertEqual(results.map(\.record.id), [capture.id])
        let embeddings = try IntelligenceStore(url: indexURL).embeddings(
            for: capture.id,
            source: source,
            modelIdentifier: "offline.pt",
            revision: 3
        )
        XCTAssertEqual(embeddings, [0: [1, 0]])
    }

    func testStoredEmbeddingsRoundTripAndRejectStalePassageDigest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "TakeAShot-SmartSearch-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(IntelligenceStore.filename)
        let id = UUID()
        let metadata = CaptureMetadata(
            title: "Budget", category: "Document", tags: ["finance"],
            summary: "Budget overview", language: "en", generator: "test"
        )
        let original = OCRLine(
            text: "Quarterly budget", bounds: .init(x: 0.1, y: 0.1, width: 0.8, height: 0.1),
            confidence: 0.9
        )
        let index = try IntelligenceStore(url: url)
        try index.replace(
            id: id,
            source: "source-a",
            metadata: metadata,
            lines: [original],
            embeddings: [0: SmartSearchEmbedding(modelIdentifier: "natural.en", revision: 7, vector: [1, 0])]
        )
        XCTAssertEqual(
            try index.embeddings(
                for: id, source: "source-a", modelIdentifier: "natural.en", revision: 7
            ),
            [0: [1, 0]]
        )

        let changed = OCRLine(
            text: "Changed budget", bounds: original.bounds, confidence: original.confidence
        )
        try index.replace(
            id: id,
            source: "source-a",
            metadata: metadata,
            lines: [changed]
        )
        XCTAssertTrue(
            try index.embeddings(
                for: id, source: "source-a", modelIdentifier: "natural.en", revision: 7
            ).isEmpty
        )

        try index.replace(
            id: id,
            source: "source-a",
            metadata: metadata,
            lines: [changed],
            embeddings: [0: SmartSearchEmbedding(modelIdentifier: "natural.en", revision: 7, vector: [0, 1])]
        )
        try index.delete(id)
        XCTAssertTrue(
            try index.embeddings(
                for: id, source: "source-a", modelIdentifier: "natural.en", revision: 7
            ).isEmpty
        )
        XCTAssertEqual(try scalar("SELECT count(*) FROM passage_embeddings", url: url), 0)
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
              sqlite3_step(statement) == SQLITE_ROW else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return sqlite3_column_int(statement, 0)
    }
}

private struct FixedMetadataGenerator: CaptureMetadataGenerating {
    let metadata: CaptureMetadata

    func generate(text: String, sourceTitle: String) async throws -> CaptureMetadata { metadata }
}

private actor LegacyDocumentRecognizer: DocumentRecognizing {
    func recognizeLines(in image: CGImage) async throws -> [OCRLine] { [legacyLine()] }
    func recognizeText(in image: CGImage) async throws -> String { legacyLine().text }
}

private struct LibraryEmbeddingProvider: SmartSearchEmbeddingProviding {
    func modelIdentifier(for language: String?) -> String? { language.map { "offline.\($0)" } }
    func revision(for language: String?) -> Int? { language == nil ? nil : 3 }
    func embedding(for text: String, language: String?) async -> [Double]? { [1, 0] }
}

private func legacyLine() -> OCRLine {
    OCRLine(
        text: "previsão trimestral",
        bounds: .init(x: 0.1, y: 0.1, width: 0.8, height: 0.1),
        confidence: 0.9
    )
}

private func waitForAnalysis(_ store: CaptureLibraryStore) async throws {
    guard let updates = store.analysisUpdates else {
        throw CocoaError(.featureUnsupported)
    }
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            for await _ in updates {
                if await store.search("").first?.metadata != nil { return }
            }
            throw CocoaError(.coderValueNotFound)
        }
        group.addTask {
            try await Task.sleep(for: .seconds(4))
            throw CocoaError(.coderValueNotFound)
        }
        _ = try await group.next()
        group.cancelAll()
    }
}
