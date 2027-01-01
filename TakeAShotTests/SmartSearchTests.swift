import XCTest
@testable import TakeAShot

final class SmartSearchTests: XCTestCase {
    func testTimeParserSupportsPortugueseAndEnglishBoundaries() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let portuguese = SmartSearchTimeFilter.parse("hoje", now: now, calendar: calendar)
        let english = SmartSearchTimeFilter.parse("yesterday", now: now, calendar: calendar)
        XCTAssertTrue(portuguese?.contains(now) == true)
        XCTAssertTrue(english?.contains(now) == false)
        XCTAssertTrue(english?.contains(calendar.date(byAdding: .day, value: -1, to: now)!) == true)
    }

    func testParsingRemovesTimePhraseAndKeepsSearchText() {
        let query = SmartSearchQuery.parsing("  recibos de hoje  ")
        XCTAssertEqual(query.text, "recibos de")
        XCTAssertNotNil(query.time.start)
        XCTAssertNotNil(query.time.end)
    }

    func testParsingRecognizesPreviousCalendarWeekInPortugueseAndEnglish() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.firstWeekday = 2
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let english = SmartSearchQuery.parsing("receipts last week", now: now, calendar: calendar)
        let portuguese = SmartSearchQuery.parsing("recibos de semana passada", now: now, calendar: calendar)
        let currentWeek = calendar.dateInterval(of: .weekOfYear, for: now)!
        let previousWeek = SmartSearchTimeFilter.parse("last week", now: now, calendar: calendar)!
        XCTAssertEqual(english.text, "receipts")
        XCTAssertEqual(portuguese.text, "recibos de")
        XCTAssertEqual(previousWeek.start, calendar.date(byAdding: .weekOfYear, value: -1, to: currentWeek.start))
        XCTAssertEqual(previousWeek.end, currentWeek.start)
    }

    func testParsingRequiresWholeTimeWords() {
        let query = SmartSearchQuery.parsing("todayish report")
        XCTAssertEqual(query.text, "todayish report")
        XCTAssertNil(query.time.start)
    }

    func testAutomaticSearchPreservesLiteralSearchAndUsesPassageEmbeddings() async {
        let first = fixture(
            title: "Project notes",
            text: "Quarterly planning and budget",
            passage: SmartSearchPassage(
                ordinal: 0,
                text: "Quarterly planning and budget",
                embedding: [1, 0]
            )
        )
        let second = fixture(
            title: "Unrelated",
            text: "Visual design",
            passage: SmartSearchPassage(
                ordinal: 0,
                text: "Visual design",
                embedding: [0.8, 0.6]
            )
        )
        let provider = TestEmbeddingProvider { _, _ in [1, 0] }
        let engine = SmartSearchEngine(embeddingProvider: provider, semanticThreshold: 0.75)

        let semantic = await engine.search(.init(text: "budget forecast", mode: .semanticOnly), in: [second, first])
        XCTAssertEqual(semantic.map(\.record.title), ["Project notes", "Unrelated"])

        let literal = await engine.search(.init(text: "visual", mode: .literalOnly), in: [first, second])
        XCTAssertEqual(literal.map(\.record.title), ["Unrelated"])
        XCTAssertEqual(literal.first?.matches.first?.field, .text)
    }

    func testSemanticSearchUsesEachDocumentLanguageWithoutNetwork() async {
        let portuguese = fixture(
            title: "Português", text: "orçamento trimestral",
            passage: SmartSearchPassage(ordinal: 0, text: "orçamento trimestral", embedding: [1, 0])
        )
        let english = fixture(
            title: "English", text: "quarterly budget",
            passage: SmartSearchPassage(ordinal: 0, text: "quarterly budget", embedding: [1, 0])
        )
        let documents = [
            SmartSearchDocument(
                record: portuguese.record,
                metadata: SmartSearchMetadata(language: "pt"),
                passages: portuguese.passages
            ),
            SmartSearchDocument(
                record: english.record,
                metadata: SmartSearchMetadata(language: "en"),
                passages: english.passages
            ),
        ]
        let seen = LanguageLog()
        let provider = TestEmbeddingProvider { _, language in
            await seen.append(language)
            return [1, 0]
        }
        let results = await SmartSearchEngine(
            embeddingProvider: provider,
            semanticThreshold: 0.9
        ).search(.init(text: "budget", mode: .semanticOnly), in: documents)
        XCTAssertEqual(results.count, 2)
        let languages = await seen.values
        XCTAssertEqual(Set(languages), Set(["pt", "en"]))
    }

    func testFiltersRequireAllTagsAndDoNotInventProjectOrApplication() async {
        let document = fixture(
            title: "App notes",
            text: "Revenue",
            tags: ["project:Atlas", "finance"]
        )
        let engine = SmartSearchEngine(embeddingProvider: TestEmbeddingProvider { _, _ in nil })
        let hit = await engine.search(
            .init(text: "revenue", mode: .literalOnly, tags: ["finance"], project: "Atlas"),
            in: [document]
        )
        XCTAssertEqual(hit.map(\.record.id), [document.record.id])

        let missingApplication = await engine.search(
            .init(text: "revenue", mode: .literalOnly, application: "Safari"),
            in: [document]
        )
        XCTAssertTrue(missingApplication.isEmpty)
    }

    func testLiteralSearchFindsGeneratedTitleWithoutReplacingOriginalTitle() async {
        let original = fixture(title: "Window title", text: "Body")
        let document = SmartSearchDocument(
            record: original.record,
            metadata: SmartSearchMetadata(title: "Generated semantic title")
        )
        let results = await SmartSearchEngine(
            embeddingProvider: TestEmbeddingProvider { _, _ in nil }
        ).search(
            .init(text: "Generated semantic title", mode: .literalOnly),
            in: [document]
        )
        XCTAssertEqual(results.map(\.record.title), ["Window title"])
        XCTAssertEqual(results.first?.matches.first?.snippet, "Generated semantic title")
    }

    func testCollectionsCountUniqueRecordsAndExposeFilterQueries() {
        let one = fixture(title: "One", text: "", tags: ["project:Atlas", "finance"])
        let two = fixture(title: "Two", text: "", tags: ["project:Atlas", "finance"])
        let three = fixture(title: "Three", text: "", tags: ["finance"])
        let metadata = SmartSearchMetadata(category: "Receipt", tags: ["finance"])
        let documents = [
            SmartSearchDocument(record: one.record, metadata: metadata),
            SmartSearchDocument(record: two.record, metadata: metadata),
            SmartSearchDocument(record: three.record, metadata: metadata),
        ]
        let collections = SmartSearchEngine().collections(in: documents)
        let finance = collections.first { $0.dimension == .tag && $0.value == "finance" }
        let atlas = collections.first { $0.dimension == .project && $0.value == "Atlas" }
        XCTAssertEqual(collections.filter { $0.title == "finance" }.count, 1)
        XCTAssertEqual(finance?.dimension, .tag)
        XCTAssertEqual(finance?.count, 3)
        XCTAssertEqual(atlas?.count, 2)
        XCTAssertEqual(atlas?.query.project, "Atlas")
    }

    func testSemanticOnlyUsesLiteralFallbackOnlyForUnembeddedPassages() async {
        let queryVectorProvider = TestEmbeddingProvider { _, _ in [1, 0] }
        let unembeddedMatch = fixture(
            title: "Legacy passage",
            text: "needle",
            passages: [
                SmartSearchPassage(ordinal: 0, text: "needle"),
                SmartSearchPassage(ordinal: 1, text: "other", embedding: [0, 1]),
            ]
        )
        let embeddedMatch = fixture(
            title: "Embedded passage",
            text: "needle",
            passages: [SmartSearchPassage(ordinal: 0, text: "needle", embedding: [0, 1])]
        )
        let results = await SmartSearchEngine(
            embeddingProvider: queryVectorProvider,
            semanticThreshold: 0.9
        ).search(
            .init(text: "needle", mode: .semanticOnly),
            in: [embeddedMatch, unembeddedMatch]
        )
        XCTAssertEqual(results.map(\.record.title), ["Legacy passage"])
    }

    private func fixture(
        title: String,
        text: String,
        tags: [String] = [],
        passage: SmartSearchPassage? = nil,
        passages: [SmartSearchPassage]? = nil
    ) -> SmartSearchDocument {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let id = UUID()
        let record = CaptureRecord(
            id: id,
            kind: .area,
            title: title,
            createdAt: now,
            lastEditedAt: now,
            pixelSize: PixelSize(width: 100, height: 100),
            duration: nil,
            originalFilename: "originals/\(id.uuidString).png",
            editedFilename: nil,
            thumbnailFilename: "thumbnails/\(id.uuidString).png",
            annotationFilename: nil,
            ocrText: text,
            tags: tags
        )
        return SmartSearchDocument(
            record: record,
            passages: passages ?? passage.map { [$0] } ?? []
        )
    }
}

private struct TestEmbeddingProvider: SmartSearchEmbeddingProviding {
    let closure: @Sendable (String, String?) async -> [Double]?

    init(_ closure: @escaping @Sendable (String, String?) async -> [Double]?) {
        self.closure = closure
    }

    func modelIdentifier(for language: String?) -> String? { language.map { "test.\($0)" } ?? "test" }
    func revision(for language: String?) -> Int? { 1 }
    func embedding(for text: String, language: String?) async -> [Double]? {
        await closure(text, language)
    }
}

private actor LanguageLog {
    private(set) var values: [String] = []

    func append(_ language: String?) {
        if let language { values.append(language) }
    }
}
