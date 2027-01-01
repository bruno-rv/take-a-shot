import Foundation
import NaturalLanguage

enum SmartSearchMode: String, Codable, Sendable {
    case automatic
    case literalOnly
    case semanticOnly
}

/// A half-open date interval. The upper bound is exclusive so that adjacent
/// filters do not double-count a capture at the boundary.
struct SmartSearchTimeFilter: Codable, Equatable, Sendable {
    let start: Date?
    let end: Date?

    static let any = Self(start: nil, end: nil)

    init(start: Date? = nil, end: Date? = nil) {
        self.start = start
        self.end = end
    }

    func contains(_ date: Date) -> Bool {
        if let start, date < start { return false }
        if let end, date >= end { return false }
        return true
    }

    /// Parses the small, deterministic time vocabulary used by the library
    /// search field. Unknown phrases return nil rather than guessing.
    static func parse(
        _ value: String,
        now: Date = .now,
        calendar inputCalendar: Calendar = .current
    ) -> Self? {
        let calendar = inputCalendar
        let text = fold(value)
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .joined(separator: " ")

        let startOfToday = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday)
        let sevenDaysAgo = calendar.date(byAdding: .day, value: -7, to: now)
        let thirtyDaysAgo = calendar.date(byAdding: .day, value: -30, to: now)
        let exclusiveNow = Date(timeIntervalSinceReferenceDate: now.timeIntervalSinceReferenceDate.nextUp)

        switch text {
        case "today", "hoje":
            return Self(start: startOfToday, end: tomorrow)
        case "yesterday", "ontem":
            return Self(start: yesterday, end: startOfToday)
        case "last 7 days", "last seven days", "past week", "ultimos 7 dias", "ultimos sete dias", "ultima semana":
            return Self(start: sevenDaysAgo, end: exclusiveNow)
        case "last 30 days", "last thirty days", "past month", "ultimos 30 dias", "ultimos trinta dias", "ultimo mes":
            return Self(start: thirtyDaysAgo, end: exclusiveNow)
        case "last week", "semana passada", "semana anterior":
            guard let currentWeek = calendar.dateInterval(of: .weekOfYear, for: now),
                  let previousWeekStart = calendar.date(
                      byAdding: .weekOfYear,
                      value: -1,
                      to: currentWeek.start
                  ) else { return nil }
            return Self(start: previousWeekStart, end: currentWeek.start)
        default:
            return nil
        }
    }

    private static func fold(_ value: String) -> String {
        value.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }
}

struct SmartSearchQuery: Equatable, Sendable {
    var text: String
    var mode: SmartSearchMode
    var time: SmartSearchTimeFilter
    var kinds: [CaptureKind]
    var categories: [String]
    var tags: [String]
    var project: String?
    var application: String?
    var limit: Int?

    init(
        text: String = "",
        mode: SmartSearchMode = .automatic,
        time: SmartSearchTimeFilter = .any,
        kinds: [CaptureKind] = [],
        categories: [String] = [],
        tags: [String] = [],
        project: String? = nil,
        application: String? = nil,
        limit: Int? = nil
    ) {
        self.text = text
        self.mode = mode
        self.time = time
        self.kinds = kinds
        self.categories = categories
        self.tags = tags
        self.project = project
        self.application = application
        self.limit = limit
    }

    /// Extracts an exact time phrase while leaving the remaining text for
    /// literal/semantic matching. The parser deliberately does not interpret
    /// arbitrary dates or relative numbers.
    static func parsing(
        _ value: String,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Self {
        let phrases = [
            "last thirty days", "last 30 days", "past month", "últimos trinta dias", "últimos 30 dias", "último mês",
            "last seven days", "last 7 days", "past week", "últimos sete dias", "últimos 7 dias", "última semana",
            "last week", "semana passada", "semana anterior",
            "yesterday", "ontem", "today", "hoje"
        ]
        var remainder = value
        var filter: SmartSearchTimeFilter?
        for phrase in phrases {
            guard let range = Self.wholePhraseRange(phrase, in: remainder) else { continue }
            filter = SmartSearchTimeFilter.parse(phrase, now: now, calendar: calendar)
            remainder.removeSubrange(range)
            break
        }
        return Self(text: remainder.trimmingCharacters(in: .whitespacesAndNewlines), time: filter ?? .any)
    }

    private static func wholePhraseRange(_ phrase: String, in value: String) -> Range<String.Index>? {
        var searchStart = value.startIndex
        while searchStart < value.endIndex,
              let range = value.range(
                  of: phrase,
                  options: [.caseInsensitive, .diacriticInsensitive],
                  range: searchStart..<value.endIndex
              ) {
            let startsAtWordBoundary = range.lowerBound == value.startIndex
                || !value[value.index(before: range.lowerBound)].isLetter
                    && !value[value.index(before: range.lowerBound)].isNumber
            let endsAtWordBoundary = range.upperBound == value.endIndex
                || !value[range.upperBound].isLetter && !value[range.upperBound].isNumber
            if startsAtWordBoundary && endsAtWordBoundary { return range }
            searchStart = range.upperBound
        }
        return nil
    }
}

struct SmartSearchMetadata: Equatable, Sendable {
    let title: String
    let category: String
    let tags: [String]
    let summary: String
    let language: String?

    init(
        title: String = "",
        category: String = "",
        tags: [String] = [],
        summary: String = "",
        language: String? = nil
    ) {
        self.title = title
        self.category = category
        self.tags = tags
        self.summary = summary
        self.language = language
    }
}

struct SmartSearchPassage: Equatable, Sendable {
    let ordinal: Int
    let text: String
    /// A persisted vector can be supplied by the SQLite integration. Nil
    /// vectors are computed by the provider when semantic search is enabled.
    let embedding: [Double]?

    init(ordinal: Int, text: String, embedding: [Double]? = nil) {
        self.ordinal = ordinal
        self.text = text
        self.embedding = embedding
    }
}

struct SmartSearchDocument: Equatable, Sendable {
    let record: CaptureRecord
    let metadata: SmartSearchMetadata
    let passages: [SmartSearchPassage]
    let project: String?
    let application: String?

    init(
        record: CaptureRecord,
        metadata: SmartSearchMetadata = .init(),
        passages: [SmartSearchPassage] = [],
        project: String? = nil,
        application: String? = nil
    ) {
        self.record = record
        self.metadata = metadata
        self.passages = passages
        self.project = project ?? Self.projectTag(in: record.tags)
        self.application = application
    }

    private static func projectTag(in tags: [String]) -> String? {
        for tag in tags {
            let folded = tag.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            for prefix in ["project:", "project/"] where folded.hasPrefix(prefix) {
                let value = tag.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { return String(value) }
            }
        }
        return nil
    }
}

enum SmartSearchMatchField: String, Sendable {
    case title
    case kind
    case text
    case category
    case tag
    case summary
    case project
    case application
}

struct SmartSearchMatch: Equatable, Sendable {
    let field: SmartSearchMatchField
    let passageOrdinal: Int?
    let snippet: String

    init(field: SmartSearchMatchField, passageOrdinal: Int? = nil, snippet: String) {
        self.field = field
        self.passageOrdinal = passageOrdinal
        self.snippet = snippet
    }
}

struct SmartSearchResult: Equatable, Identifiable, Sendable {
    let record: CaptureRecord
    let score: Double
    let matches: [SmartSearchMatch]

    var id: UUID { record.id }
}

protocol SmartSearchEmbeddingProviding: Sendable {
    func modelIdentifier(for language: String?) -> String?
    func revision(for language: String?) -> Int?
    func embedding(for text: String, language: String?) async -> [Double]?
}

/// Uses Apple's local Natural Language sentence embeddings. The work is
/// explicitly detached because callers include the library actor and UI.
struct NaturalLanguageSmartEmbeddingProvider: SmartSearchEmbeddingProviding {
    func modelIdentifier(for language: String?) -> String? {
        guard let language else { return nil }
        return "natural-language.sentence.\(language)"
    }

    func revision(for language: String?) -> Int? {
        guard let language else { return nil }
        let value = NLLanguage(rawValue: language)
        guard NLEmbedding.sentenceEmbedding(for: value) != nil else { return nil }
        return Int(NLEmbedding.currentSentenceEmbeddingRevision(for: value))
    }

    func embedding(for text: String, language: String?) async -> [Double]? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let language = language ?? NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue
        guard let language else { return nil }
        return await Task.detached(priority: .utility) {
            guard let embedding = NLEmbedding.sentenceEmbedding(for: NLLanguage(rawValue: language)),
                  let vector = embedding.vector(for: text),
                  !vector.isEmpty,
                  vector.allSatisfy(\.isFinite)
            else { return nil }
            return vector
        }.value
    }
}

enum SmartCollectionDimension: String, Codable, Sendable {
    case subject
    case category
    case tag
    case project
}

struct SmartCollection: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let dimension: SmartCollectionDimension
    let value: String
    let count: Int
    let query: SmartSearchQuery
}

struct SmartSearchEngine: Sendable {
    let embeddingProvider: any SmartSearchEmbeddingProviding
    let semanticThreshold: Double

    init(
        embeddingProvider: any SmartSearchEmbeddingProviding = NaturalLanguageSmartEmbeddingProvider(),
        semanticThreshold: Double = 0.30
    ) {
        self.embeddingProvider = embeddingProvider
        self.semanticThreshold = min(1, max(0, semanticThreshold))
    }

    func search(
        _ query: SmartSearchQuery,
        in documents: [SmartSearchDocument]
    ) async -> [SmartSearchResult] {
        guard !Task.isCancelled else { return [] }
        let filtered = documents.filter { matchesFilters($0, query: query) }
        guard !filtered.isEmpty else { return [] }
        let queryText = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryVectors = await queryEmbeddings(for: queryText, in: filtered, mode: query.mode)
        guard !Task.isCancelled else { return [] }
        let scored: [SmartSearchResult] = await Task.detached(priority: .utility) { () -> [SmartSearchResult] in
            guard !Task.isCancelled else { return [] }
            return filtered.compactMap { document -> SmartSearchResult? in
                score(
                    document,
                    query: query,
                    queryVector: language(for: document).flatMap { queryVectors[$0] }
                )
            }
        }.value
        guard !Task.isCancelled else { return [] }
        let ordered = scored.sorted { (lhs: SmartSearchResult, rhs: SmartSearchResult) -> Bool in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.record.createdAt != rhs.record.createdAt {
                    return lhs.record.createdAt > rhs.record.createdAt
                }
                return lhs.record.id.uuidString < rhs.record.id.uuidString
            }
        return Array(ordered.prefix(query.limit ?? Int.max))
    }

    func collections(
        in documents: [SmartSearchDocument],
        matching query: SmartSearchQuery = .init()
    ) -> [SmartCollection] {
        let filtered = documents.filter { matchesFilters($0, query: query) }
        var groups: [String: (dimension: SmartCollectionDimension, value: String, ids: Set<UUID>)] = [:]
        for document in filtered {
            let categories = nonEmpty([document.metadata.category])
            let tags = nonEmpty(document.metadata.tags + document.record.tags)
            let projects = nonEmpty([document.project])
            for value in categories { add(&groups, dimension: .category, value: value, id: document.record.id) }
            for value in tags { add(&groups, dimension: .tag, value: value, id: document.record.id) }
            for value in projects { add(&groups, dimension: .project, value: value, id: document.record.id) }
        }
        return groups.values
            .map { value in
                let id = "\(value.dimension.rawValue):\(fold(value.value))"
                return SmartCollection(
                    id: id,
                    title: value.value,
                    dimension: value.dimension,
                    value: value.value,
                    count: value.ids.count,
                    query: collectionQuery(query, dimension: value.dimension, value: value.value)
                )
            }
            .sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                if $0.dimension.rawValue != $1.dimension.rawValue {
                    return $0.dimension.rawValue < $1.dimension.rawValue
                }
                return fold($0.title) < fold($1.title)
            }
    }

    private func matchesFilters(_ document: SmartSearchDocument, query: SmartSearchQuery) -> Bool {
        guard query.time.contains(document.record.createdAt) else { return false }
        if !query.kinds.isEmpty, !query.kinds.contains(document.record.kind) { return false }
        if !query.categories.isEmpty,
           !query.categories.contains(where: { equalFolded($0, document.metadata.category) }) {
            return false
        }
        let documentTags = document.record.tags + document.metadata.tags
        if !query.tags.isEmpty,
           !query.tags.allSatisfy({ wanted in documentTags.contains { equalFolded(wanted, $0) } }) {
            return false
        }
        if let project = query.project, !equalFolded(project, document.project ?? "") { return false }
        if let application = query.application, !equalFolded(application, document.application ?? "") { return false }
        return true
    }

    private func score(
        _ document: SmartSearchDocument,
        query: SmartSearchQuery,
        queryVector: [Double]?
    ) -> SmartSearchResult? {
        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return SmartSearchResult(record: document.record, score: 0, matches: [])
        }
        let foldedQuery = fold(text)
        var titleFields: [(SmartSearchMatchField, String)] = [
            (.title, document.record.title),
        ]
        if !document.metadata.title.isEmpty,
           fold(document.metadata.title) != fold(document.record.title) {
            titleFields.append((.title, document.metadata.title))
        }
        let fields: [(SmartSearchMatchField, String)] = titleFields + [
            (.kind, document.record.kind.rawValue),
            (.category, document.metadata.category),
            (.summary, document.metadata.summary),
            (.project, document.project ?? ""),
            (.application, document.application ?? ""),
        ] + document.record.tags.map { (.tag, $0) }
            + document.metadata.tags.map { (.tag, $0) }
        var matches: [SmartSearchMatch] = []
        var literalScore = 0.0
        var unembeddedPassageLiteralMatch = false
        for (field, value) in fields where !value.isEmpty {
            let folded = fold(value)
            if folded.contains(foldedQuery) {
                literalScore = max(literalScore, field == .title ? 1.0 : 0.82)
                matches.append(SmartSearchMatch(field: field, snippet: value))
            }
        }
        if fold(document.record.ocrText).contains(foldedQuery) {
            literalScore = max(literalScore, 0.88)
            matches.append(SmartSearchMatch(field: .text, snippet: document.record.ocrText))
        }
        for passage in document.passages where fold(passage.text).contains(foldedQuery) {
            literalScore = max(literalScore, 0.92)
            if passage.embedding == nil { unembeddedPassageLiteralMatch = true }
            matches.append(SmartSearchMatch(field: .text, passageOrdinal: passage.ordinal, snippet: passage.text))
        }

        var semanticScore = 0.0
        if let queryVector {
            for passage in document.passages {
                guard let vector = passage.embedding else { continue }
                semanticScore = max(semanticScore, cosineSimilarity(queryVector, vector))
            }
        }
        switch query.mode {
        case .literalOnly:
            guard literalScore > 0 else { return nil }
        case .semanticOnly:
            guard semanticScore >= semanticThreshold
                || (queryVector == nil && literalScore > 0)
                || unembeddedPassageLiteralMatch else { return nil }
        case .automatic:
            guard literalScore > 0 || semanticScore >= semanticThreshold else { return nil }
        }
        let score = max(literalScore, semanticScore)
        return SmartSearchResult(record: document.record, score: score, matches: matches)
    }

    private func queryEmbeddings(
        for text: String,
        in documents: [SmartSearchDocument],
        mode: SmartSearchMode
    ) async -> [String: [Double]] {
        guard !text.isEmpty, mode != .literalOnly else { return [:] }
        let languages = Set(documents.compactMap(language(for:))).sorted()
        var result: [String: [Double]] = [:]
        for language in languages {
            guard !Task.isCancelled,
                  let vector = await embeddingProvider.embedding(for: text, language: language)
            else { continue }
            result[language] = vector
        }
        return result
    }

    private func language(for document: SmartSearchDocument) -> String? {
        document.metadata.language
            ?? NLLanguageRecognizer.dominantLanguage(for: document.record.ocrText)?.rawValue
    }

    private func collectionQuery(
        _ query: SmartSearchQuery,
        dimension: SmartCollectionDimension,
        value: String
    ) -> SmartSearchQuery {
        var result = query
        switch dimension {
        case .category: result.categories = [value]
        case .tag, .subject: result.tags = [value]
        case .project: result.project = value
        }
        return result
    }

    private func nonEmpty(_ values: [String?]) -> [String] {
        values.compactMap { value in
            guard let value else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    private func add(
        _ groups: inout [String: (dimension: SmartCollectionDimension, value: String, ids: Set<UUID>)],
        dimension: SmartCollectionDimension,
        value: String,
        id: UUID
    ) {
        let key = "\(dimension.rawValue):\(fold(value))"
        groups[key, default: (dimension, value, [])].ids.insert(id)
    }

    private func equalFolded(_ lhs: String, _ rhs: String) -> Bool { fold(lhs) == fold(rhs) }

    private func cosineSimilarity(_ lhs: [Double], _ rhs: [Double]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        var dot = 0.0
        var left = 0.0
        var right = 0.0
        for (a, b) in zip(lhs, rhs) {
            guard a.isFinite, b.isFinite else { return 0 }
            dot += a * b
            left += a * a
            right += b * b
        }
        guard left > 0, right > 0 else { return 0 }
        return min(1, max(0, dot / (sqrt(left) * sqrt(right))))
    }

    private func fold(_ value: String) -> String {
        Self.fold(value)
    }

    private static func fold(_ value: String) -> String {
        value.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }
}

private func fold(_ value: String) -> String {
    value.folding(
        options: [.caseInsensitive, .diacriticInsensitive],
        locale: Locale(identifier: "en_US_POSIX")
    )
}
