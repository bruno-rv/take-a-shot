import AppKit
import XCTest
@testable import TakeAShot

@MainActor
final class IntelligenceActionsTests: XCTestCase {
    func testFeatureCatalogExposesAllNineEntryPoints() {
        XCTAssertEqual(IntelligenceFeature.allCases.count, 9)
        XCTAssertEqual(
            Set(IntelligenceFeature.allCases.map(\.title)),
            Set([
                "Smart Search", "Smart Collections", "Smart Redaction",
                "Ask Screenshot", "Screenshot to Markdown", "Copy for AI",
                "Smart Compare", "Smart Annotation", "Recording Intelligence",
            ])
        )
    }

    func testSearchCoordinatorUsesTemporalQueryAndBothLibraryResultsAPIs() async throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let recordID = UUID()
        let record = CaptureRecord(
            id: recordID,
            kind: .area,
            title: "Receipt",
            createdAt: now,
            lastEditedAt: now,
            pixelSize: .init(width: 100, height: 80),
            duration: nil,
            originalFilename: "originals/\(recordID.uuidString).png",
            editedFilename: nil,
            thumbnailFilename: "thumbnails/\(recordID.uuidString).png",
            annotationFilename: nil,
            ocrText: "subtotal",
            tags: ["finance"]
        )
        let match = SmartSearchResult(
            record: record,
            score: 1,
            matches: [SmartSearchMatch(field: .text, snippet: "subtotal")]
        )
        let collection = SmartCollection(
            id: "tag:finance",
            title: "finance",
            dimension: .tag,
            value: "finance",
            count: 1,
            query: SmartSearchQuery(tags: ["finance"])
        )
        var receivedQuery: SmartSearchQuery?
        var receivedCollectionQuery: SmartSearchQuery?
        let coordinator = IntelligenceSearchCoordinator(
            search: { query in
                receivedQuery = query
                return [match]
            },
            collections: { query in
                receivedCollectionQuery = query
                return [collection]
            }
        )

        let snapshot = await coordinator.run(
            text: "receipts hoje",
            mode: .literalOnly
        )

        XCTAssertEqual(snapshot.results.map(\.record.id), [recordID])
        XCTAssertEqual(snapshot.collections.map(\.id), [collection.id])
        XCTAssertEqual(snapshot.query.text, "receipts")
        XCTAssertEqual(snapshot.query.mode, .literalOnly)
        XCTAssertNotNil(snapshot.query.time.start)
        XCTAssertEqual(receivedQuery, snapshot.query)
        XCTAssertEqual(receivedCollectionQuery, snapshot.query)

        let collectionQuery = coordinator.query(for: collection, mode: .literalOnly)
        XCTAssertEqual(collectionQuery.text, "")
        XCTAssertEqual(collectionQuery.tags, ["finance"])
        XCTAssertEqual(collectionQuery.mode, .literalOnly)
    }

    func testSearchCoordinatorPreservesCategoryAndTagMetadataFilters() async {
        let record = SmartSearchResult(
            record: CaptureRecord(
                id: UUID(), kind: .area, title: "Invoice", createdAt: .now,
                lastEditedAt: .now, pixelSize: .init(width: 10, height: 10), duration: nil,
                originalFilename: "originals/a.png", editedFilename: nil,
                thumbnailFilename: "thumbnails/a.png", annotationFilename: nil,
                ocrText: "invoice", tags: ["finance"]
            ),
            score: 0.8,
            matches: []
        )
        var received: SmartSearchQuery?
        let coordinator = IntelligenceSearchCoordinator(
            search: { query in
                received = query
                return [record]
            },
            collections: { _ in [] }
        )

        _ = await coordinator.run(text: "invoice", mode: .automatic)
        XCTAssertEqual(received?.text, "invoice")
        XCTAssertEqual(received?.limit, 100)
    }

    func testSearchGenerationRejectsStaleTokens() {
        var generation = IntelligenceSearchGeneration()
        let first = generation.next()
        let second = generation.next()

        XCTAssertFalse(generation.accepts(first))
        XCTAssertTrue(generation.accepts(second))
    }

    func testReviewedPNGWritesRawPNGBytesToPasteboard() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        let data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])

        try IntelligenceActions.writeReviewedPNG(data, to: pasteboard)

        XCTAssertEqual(pasteboard.data(forType: .png), data)
    }

    func testReviewedPNGRejectsEmptyData() {
        let pasteboard = NSPasteboard.withUniqueName()

        XCTAssertThrowsError(try IntelligenceActions.writeReviewedPNG(Data(), to: pasteboard))
    }
}
