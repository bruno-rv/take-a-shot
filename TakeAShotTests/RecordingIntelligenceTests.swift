import Combine
import Foundation
import XCTest
#if canImport(Speech)
import Speech
#endif
@testable import TakeAShot

final class RecordingIntelligenceTests: XCTestCase {
    func testTranscriptResultRoundTripsWithTimestampedSegments() throws {
        let result = RecordingIntelligenceResult(
            sourceFingerprint: "device:inode:size:mtime",
            localeIdentifier: "pt-PT",
            generatedAt: Date(timeIntervalSince1970: 123),
            transcript: [
                RecordingTranscriptSegment(start: 1.25, duration: 2.5, text: "Olá equipa."),
                RecordingTranscriptSegment(start: 8, duration: 1.75, text: "Vamos começar."),
            ],
            summary: "A reunião começa com a equipa."
        )

        let data = try JSONEncoder().encode(result)
        let decoded = try JSONDecoder().decode(RecordingIntelligenceResult.self, from: data)

        XCTAssertEqual(decoded, result)
        XCTAssertEqual(decoded.transcriptText, "Olá equipa. Vamos começar.")
    }

    func testTranscriptSearchIsCaseAndDiacriticInsensitiveAndKeepsTime() {
        let first = RecordingTranscriptSegment(
            start: 4.5,
            duration: 2,
            text: "A reunião começa agora"
        )
        let second = RecordingTranscriptSegment(
            start: 18,
            duration: 1,
            text: "Outro assunto"
        )

        let matches = RecordingIntelligenceController.matches(
            query: "REUNIAO",
            in: [first, second]
        )

        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.segmentID, first.id)
        XCTAssertEqual(matches.first?.start, 4.5)
        XCTAssertEqual(matches.first?.duration, 2)
        XCTAssertEqual(matches.first?.snippet, first.text)
    }

#if canImport(FoundationModels)
    func testSummaryInstructionUsesConfiguredAIOutputLanguage() {
        let german = LocalRecordingSummaryGenerator.foundationInstructions(for: .german)
        let english = LocalRecordingSummaryGenerator.foundationInstructions(for: .english)

        XCTAssertTrue(german.contains(AILanguage.german.instruction))
        XCTAssertTrue(english.contains(AILanguage.english.instruction))
        XCTAssertNotEqual(german, english)
    }
#endif

    func testSummaryRetriesOnceWhenGeneratedLanguageNeedsRepair() async throws {
        let probe = SummaryGenerationProbe()
        let generator = LocalRecordingSummaryGenerator(
            model: { _, _, _, language, repairDraft in
                await probe.record(language: language, repairDraft: repairDraft)
                if repairDraft == nil {
                    return "Alice visitó el jardín y marcó una reunión para amanhã."
                }
                return "Alice visitó el jardín y marcó una reunión para mañana."
            },
            languageProvider: { .spanish }
        )

        let summary = try await generator.summarize(
            transcript: "Alice visitou o jardim e marcou uma reunião para amanhã.",
            title: "Fixture",
            locale: Locale(identifier: "pt-PT")
        )
        let drafts = await probe.drafts()

        XCTAssertEqual(summary, "Alice visitó el jardín y marcó una reunión para mañana.")
        XCTAssertEqual(drafts.count, 2)
        XCTAssertNil(drafts[0])
        XCTAssertEqual(
            drafts[1],
            "Alice visitó el jardín y marcó una reunión para amanhã."
        )
    }

    func testExtractiveFallbackKeepsExistingSourceExcerptBehavior() async throws {
        let generator = LocalRecordingSummaryGenerator(
            model: { _, _, _, _, _ in nil },
            languageProvider: { .spanish }
        )
        let summary = try await generator.summarize(
            transcript: "Alice visitou o jardim e marcou uma reunião para amanhã. O projeto local tem três etapas.",
            title: "Fixture",
            locale: Locale(identifier: "pt-PT")
        )

        XCTAssertEqual(
            summary,
            "Alice visitou o jardim e marcou uma reunião para amanhã. O projeto local tem três etapas."
        )
    }

    @MainActor
    func testControllerPublishesResultAndSeeksFromSearchMatch() async {
        let segment = RecordingTranscriptSegment(
            start: 42.25,
            duration: 3,
            text: "The launch checklist is ready"
        )
        let expected = RecordingIntelligenceResult(
            sourceFingerprint: "fixture",
            localeIdentifier: "en-US",
            generatedAt: .now,
            transcript: [segment],
            summary: "The launch checklist is ready."
        )
        let service = ImmediateRecordingIntelligenceService(result: expected)
        let request = RecordingIntelligenceRequest(
            recordingID: UUID(),
            url: URL(fileURLWithPath: "/tmp/fixture.mp4"),
            title: "Fixture"
        )
        let completedExpectation = expectation(description: "analysis completed")
        let seekExpectation = expectation(description: "seek callback")
        var soughtTime: TimeInterval?

        let controller = RecordingIntelligenceController(
            request: request,
            service: service,
            onSeek: { time in
                soughtTime = time
                seekExpectation.fulfill()
            }
        )
        let cancellable = controller.$state.sink { state in
            if state == .completed { completedExpectation.fulfill() }
        }
        controller.start()

        await fulfillment(of: [completedExpectation], timeout: 1)
        controller.query = "CHECKLIST"
        guard let match = controller.matches.first else {
            XCTFail("Expected the transcript match")
            return
        }
        controller.seek(to: match)
        await fulfillment(of: [seekExpectation], timeout: 1)
        XCTAssertEqual(soughtTime, 42.25)
        withExtendedLifetime(cancellable) {}
    }

    @MainActor
    func testWindowFactoryStartsAnalysisOnce() async {
        let service = FactoryStartRecordingIntelligenceService()
        let windowController = makeRecordingIntelligenceWindow(
            request: RecordingIntelligenceRequest(
                recordingID: UUID(),
                url: URL(fileURLWithPath: "/tmp/fixture.mp4"),
                title: "Fixture"
            ),
            service: service
        )
        defer { windowController.close() }

        let deadline = Date().addingTimeInterval(1)
        while await service.startCount() == 0, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let startCount = await service.startCount()
        XCTAssertEqual(startCount, 1)
    }

    @MainActor
    func testLateProgressCannotReopenCompletedAnalysis() async {
        let expected = RecordingIntelligenceResult(
            sourceFingerprint: "fixture",
            localeIdentifier: "en-US",
            generatedAt: .now,
            transcript: [],
            summary: "Ready"
        )
        let service = LateProgressRecordingIntelligenceService(result: expected)
        let controller = RecordingIntelligenceController(
            request: RecordingIntelligenceRequest(
                recordingID: UUID(),
                url: URL(fileURLWithPath: "/tmp/fixture.mp4"),
                title: "Fixture"
            ),
            service: service
        )
        let completed = expectation(description: "analysis completed")
        let cancellable = controller.$state.sink { state in
            if state == .completed { completed.fulfill() }
        }

        controller.start()
        await fulfillment(of: [completed], timeout: 1)
        await service.emitLateProgress()
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(controller.state, .completed)
        withExtendedLifetime(cancellable) {}
    }

    func testServiceRejectsNonMP4WithoutOpeningIt() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("take-a-shot-recording-intelligence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("recording.mov")
        try Data("not an MP4".utf8).write(to: source)

        let service = LocalRecordingIntelligenceService()
        let request = RecordingIntelligenceRequest(
            recordingID: UUID(),
            url: source,
            title: "Invalid fixture"
        )

        do {
            _ = try await service.analyze(request: request) { _ in }
            XCTFail("Expected the MP4 format error")
        } catch let error as RecordingIntelligenceError {
            XCTAssertEqual(error, .unsupportedFormat)
        }
    }

    @MainActor
    func testSpeechModelInstallIsExplicitAndCanUseAnOfflineFake() async {
        let service = InstallOnlyRecordingIntelligenceService()
        let controller = RecordingIntelligenceController(
            request: RecordingIntelligenceRequest(
                recordingID: UUID(),
                url: URL(fileURLWithPath: "/tmp/fixture.mp4"),
                title: "Fixture"
            ),
            service: service
        )
        let firstNeedsModel = expectation(description: "model request is surfaced")
        let secondNeedsModel = expectation(description: "analysis retries after installation")
        var needsModelCount = 0
        let cancellable = controller.$state.sink { state in
            guard state == .needsSpeechModel else { return }
            needsModelCount += 1
            if needsModelCount == 1 { firstNeedsModel.fulfill() }
            if needsModelCount == 2 { secondNeedsModel.fulfill() }
        }

        controller.start()
        await fulfillment(of: [firstNeedsModel], timeout: 1)
        let countBeforeInstall = await service.installCount()
        XCTAssertEqual(countBeforeInstall, 0)

        controller.installSpeechModel()
        await fulfillment(of: [secondNeedsModel], timeout: 1)
        let countAfterInstall = await service.installCount()
        XCTAssertEqual(countAfterInstall, 1)
        withExtendedLifetime(cancellable) {}
    }

#if canImport(Speech)
    func testPreinstalledSpeechAssetRevalidationDoesNotDownload() async throws {
        guard #available(macOS 26, *) else {
            throw XCTSkip("SpeechTranscriber requires macOS 26 or later.")
        }
        func same(_ lhs: Locale, _ rhs: Locale) -> Bool {
            lhs.identifier.replacingOccurrences(of: "-", with: "_").lowercased()
                == rhs.identifier.replacingOccurrences(of: "-", with: "_").lowercased()
        }
        let installed = await SpeechTranscriber.installedLocales.sorted { lhs, rhs in
            let lhsPreferred = lhs.identifier.replacingOccurrences(of: "_", with: "-") == "en-US"
            let rhsPreferred = rhs.identifier.replacingOccurrences(of: "_", with: "-") == "en-US"
            return lhsPreferred != rhsPreferred ? lhsPreferred : lhs.identifier < rhs.identifier
        }
        let reservedBefore = await AssetInventory.reservedLocales
        var supported: [Locale] = []
        for installedLocale in installed {
            if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: installedLocale) {
                supported.append(locale)
            }
        }
        guard !supported.isEmpty else {
            throw XCTSkip("No installed supported SpeechTranscriber locale is available.")
        }
        let selectedLocale = supported.first { candidate in
            reservedBefore.contains { same($0, candidate) }
        } ?? {
            guard reservedBefore.count < AssetInventory.maximumReservedLocales else { return nil }
            return supported.first
        }()
        guard let selectedLocale else {
            throw XCTSkip("No reserved-locale slot is available for preinstalled asset validation.")
        }

        func releaseReservationCreatedByTest() async {
            let after = await AssetInventory.reservedLocales
            if let created = after.first(where: { candidate in
                same(candidate, selectedLocale)
                    && !reservedBefore.contains(where: { previous in same(previous, candidate) })
            }) {
                _ = await AssetInventory.release(reservedLocale: created)
            }
        }

        do {
            let transcriber = SpeechTranscriber(
                locale: selectedLocale,
                preset: .timeIndexedTranscriptionWithAlternatives
            )
            let service = LocalRecordingIntelligenceService()
            try await service.registerPreinstalledSpeechModule(transcriber, locale: selectedLocale)
            let finalStatus = await AssetInventory.status(forModules: [transcriber])
            XCTAssertEqual(finalStatus, .installed)
            await releaseReservationCreatedByTest()
        } catch {
            await releaseReservationCreatedByTest()
            throw error
        }
    }
#endif
}

private struct ImmediateRecordingIntelligenceService: RecordingIntelligenceServicing {
    let result: RecordingIntelligenceResult

    func analyze(
        request: RecordingIntelligenceRequest,
        progress: @escaping @Sendable (RecordingIntelligenceProgress) -> Void
    ) async throws -> RecordingIntelligenceResult {
        progress(.init(phase: .transcribing, fraction: nil))
        return result
    }
}

private actor InstallOnlyRecordingIntelligenceService: RecordingIntelligenceServicing {
    private var count = 0

    func analyze(
        request: RecordingIntelligenceRequest,
        progress: @escaping @Sendable (RecordingIntelligenceProgress) -> Void
    ) async throws -> RecordingIntelligenceResult {
        throw RecordingIntelligenceError.speechModelUnavailable
    }

    func installSpeechModel(for locale: Locale) async throws {
        count += 1
    }

    func installCount() -> Int { count }
}

private actor SummaryGenerationProbe {
    private var recordedDrafts: [String?] = []

    func record(language: AILanguage, repairDraft: String?) {
        recordedDrafts.append(repairDraft)
    }

    func drafts() -> [String?] { recordedDrafts }
}

private actor FactoryStartRecordingIntelligenceService: RecordingIntelligenceServicing {
    private var count = 0

    func analyze(
        request: RecordingIntelligenceRequest,
        progress: @escaping @Sendable (RecordingIntelligenceProgress) -> Void
    ) async throws -> RecordingIntelligenceResult {
        count += 1
        return RecordingIntelligenceResult(
            sourceFingerprint: "fixture",
            localeIdentifier: request.locale.identifier,
            generatedAt: .now,
            transcript: [],
            summary: "Ready"
        )
    }

    func startCount() -> Int { count }
}

private actor LateProgressRecordingIntelligenceService: RecordingIntelligenceServicing {
    private let result: RecordingIntelligenceResult
    private var progressCallback: (@Sendable (RecordingIntelligenceProgress) -> Void)?

    init(result: RecordingIntelligenceResult) {
        self.result = result
    }

    func analyze(
        request: RecordingIntelligenceRequest,
        progress: @escaping @Sendable (RecordingIntelligenceProgress) -> Void
    ) async throws -> RecordingIntelligenceResult {
        progressCallback = progress
        progress(.init(phase: .transcribing, fraction: nil))
        return result
    }

    func emitLateProgress() {
        progressCallback?(.init(phase: .extractingAudio, fraction: 0.25))
    }
}
