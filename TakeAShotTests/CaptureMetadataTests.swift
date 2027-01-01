import Foundation
import XCTest
@testable import TakeAShot

final class CaptureMetadataTests: XCTestCase {
    private let fallback = LocalMetadataGenerator { _, _ in nil }

    func testAILanguageUsesEnglishForMissingOrInvalidIsolatedPreference() throws {
        let suiteName = "CaptureMetadataTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(AILanguage.current(from: defaults), .english)
        defaults.set(AILanguage.german.rawValue, forKey: AILanguage.preferenceKey)
        XCTAssertEqual(AILanguage.current(from: defaults), .german)
        defaults.set("not-a-language", forKey: AILanguage.preferenceKey)
        XCTAssertEqual(AILanguage.current(from: defaults), .english)
    }

    func testAILanguageLocalesPromptsAndAutomaticResolution() {
        XCTAssertEqual(AILanguage.english.locale?.identifier, Locale(identifier: "en-US").identifier)
        XCTAssertEqual(AILanguage.german.locale?.identifier, Locale(identifier: "de-DE").identifier)
        XCTAssertEqual(AILanguage.spanish.locale?.identifier, Locale(identifier: "es-ES").identifier)
        XCTAssertEqual(AILanguage.french.locale?.identifier, Locale(identifier: "fr-FR").identifier)
        XCTAssertEqual(AILanguage.portugueseBrazil.locale?.identifier, Locale(identifier: "pt-BR").identifier)
        XCTAssertEqual(AILanguage.portuguesePortugal.locale?.identifier, Locale(identifier: "pt-PT").identifier)
        XCTAssertNil(AILanguage.automatic.locale)
        XCTAssertTrue(AILanguage.portugueseBrazil.instruction.contains("pt-BR"))
        XCTAssertTrue(AILanguage.portuguesePortugal.instruction.contains("pt-PT"))
        XCTAssertTrue(LocalMetadataGenerator.metadataInstructions(for: .german).contains("Deutsch"))
        XCTAssertFalse(
            LocalMetadataGenerator.metadataInstructions(for: .german)
                .contains("(outputLanguage.instruction)")
        )
        XCTAssertEqual(
            AILanguage.automatic.resolved(for: "Die Rechnung wurde gestern bezahlt und ist abgeschlossen."),
            .german
        )
        XCTAssertEqual(
            AILanguage.automatic.resolved(for: "The invoice was paid yesterday and is complete."),
            .english
        )
    }

    func testLanguageRepairGuardCatchesMixedFragmentsWithoutRejectingTechnicalSourceText() {
        XCTAssertTrue(
            AILanguage.german.needsLanguageRepair(
                "Der Login-Versuch failed mit dem Fehler in der Python-Anwendung.",
                source: "ERROR: Login failed during the Python deployment."
            )
        )
        XCTAssertTrue(
            AILanguage.spanish.needsLanguageRepair(
                "Alice visitó el jardín y marcó una reunión para amanhã, y el proyecto local tiene tres etapas.",
                source: "Alice visitou o jardim e marcou uma reunião para amanhã, e o projeto local tem três etapas."
            )
        )
        XCTAssertTrue(AILanguage.spanish.needsLanguageRepair("Login failed", source: "ERROR: Login failed"))
        XCTAssertTrue(AILanguage.german.needsLanguageRepair("Login failed", source: "ERROR: Login failed"))
        XCTAssertTrue(AILanguage.french.needsLanguageRepair("Login failed", source: "ERROR: Login failed"))
        XCTAssertFalse(
            AILanguage.german.needsLanguageRepair(
                "Die Rechnung wurde gestern vollständig bezahlt.",
                source: "The invoice was paid yesterday."
            )
        )
        XCTAssertFalse(
            AILanguage.spanish.needsLanguageRepair(
                "La factura se pagó ayer por completo.",
                source: "The invoice was paid yesterday."
            )
        )
        XCTAssertTrue(
            AILanguage.german.needsLanguageRepair(
                "Der Fehler failed in deploy.py.",
                source: "deploy.py --target=stage failed."
            )
        )
        XCTAssertFalse(AILanguage.german.needsLanguageRepair("Total 42 EUR", source: "Total 42 EUR"))
        XCTAssertFalse(
            AILanguage.german.needsLanguageRepair(
                "\"Deployment Alice v2 completed: 42 EUR.\"",
                source: "Deployment Alice v2 completed: 42 EUR."
            )
        )
        XCTAssertFalse(
            AILanguage.german.needsLanguageRepair(
                "deploy.py --target=stage 42 EUR",
                source: "deploy.py --target=stage 42 EUR"
            )
        )
        XCTAssertFalse(AILanguage.german.needsLanguageRepair("", source: "Source text"))
    }

    func testMetadataMasksSensitiveOCRAndRetriesMixedOutputOnce() async throws {
        let probe = MetadataRepairProbe()
        let generator = LocalMetadataGenerator(
            repairingModel: { text, _, _, repairInstruction, repairDraft in
                XCTAssertFalse(text.contains("alice@example.test"))
                if repairInstruction != nil {
                    XCTAssertTrue(repairDraft?.contains("Der Login-Versuch") == true)
                }
                await probe.record(repairInstruction != nil)
                if repairInstruction == nil {
                    return ("Login", "Error", ["Fehler"], "Der Login-Versuch failed during the deployment process.")
                }
                return ("Anmeldung", "Error", ["Fehler"], "Der Anmeldeversuch ist während der Bereitstellung fehlgeschlagen.")
            },
            languageProvider: { .german }
        )

        let result = try await generator.generate(
            text: "ERROR: Login failed. Contact alice@example.test. token=abc123",
            sourceTitle: "Fixture"
        )

        let repairCalls = await probe.values
        XCTAssertEqual(repairCalls, [false, true])
        XCTAssertEqual(result.generator, "apple.foundationmodels")
        XCTAssertEqual(result.title, "Anmeldung")
        XCTAssertFalse(result.summary.contains("alice@example.test"))
        XCTAssertTrue(result.summary.contains("fehlgeschlagen"))
    }

    func testMetadataRereadsAILanguageAndKeepsDetectedSourceLanguage() async throws {
        let suiteName = "CaptureMetadataTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let isolated = IsolatedLanguageDefaults(defaults)
        let probe = MetadataLanguageProbe()
        let generator = LocalMetadataGenerator(
            promptedModel: { _, sourceLanguage, outputLanguage in
                await probe.record(sourceLanguage: sourceLanguage, outputLanguage: outputLanguage)
                return nil
            },
            languageProvider: { isolated.current }
        )
        let text = "A equipa apresentou os resultados mensais em Lisboa e fechou o relatório."

        isolated.set(.german)
        let german = try await generator.generate(text: text, sourceTitle: "Area capture")
        isolated.set(.french)
        let french = try await generator.generate(text: text, sourceTitle: "Area capture")

        XCTAssertEqual(german.language, "pt")
        XCTAssertEqual(french.language, "pt")
        let observations = await probe.values
        XCTAssertEqual(observations.map(\.outputLanguage), [.german, .french])
        XCTAssertEqual(observations.map(\.sourceLanguage), ["pt", "pt"])
    }

    func testModelUsesBoundedTextAndNormalizesSuggestions() async throws {
        let text = String(repeating: "A equipa vai apresentar os resultados mensais em Lisboa. ", count: 100)
        let generator = LocalMetadataGenerator(
            promptedModel: { sample, language, outputLanguage in
                XCTAssertLessThanOrEqual(sample.unicodeScalars.count, 2_400)
                XCTAssertTrue(text.hasPrefix(sample))
                XCTAssertEqual(language, "pt")
                XCTAssertEqual(outputLanguage, .portuguesePortugal)
                return (
                "  Resultados\n mensais  ", "Document",
                [" #Lisboa ", "lisboa", "", "a,b", String(repeating: "a", count: 33), "equipa",
                 "resultados", "mensais", "relatório", "extra"],
                "A equipa apresenta\nos resultados."
                )
            },
            languageProvider: { .portuguesePortugal }
        )
        let result = try await generator.generate(text: text, sourceTitle: "Area capture")
        XCTAssertEqual(result, CaptureMetadata(
            title: "Resultados mensais", category: "Document",
            tags: ["Lisboa", "equipa", "resultados", "mensais", "relatório"],
            summary: "A equipa apresenta os resultados.", language: "pt", generator: "apple.foundationmodels"
        ))
        let encoded = try JSONEncoder().encode(result)
        XCTAssertEqual(try JSONDecoder().decode(CaptureMetadata.self, from: encoded), result)
    }

    func testUnavailableModelExtractsSourceLanguageAndRanksKeywordsStably() async throws {
        let text = """
            Reunião de planeamento
            A equipa vai apresentar os resultados mensais em Lisboa.
            A equipa apresenta o relatório completo amanhã.
            """
        let result = try await fallback.generate(text: text, sourceTitle: "Area capture")
        XCTAssertEqual(result.generator, "extractive")
        XCTAssertEqual(result.language, "pt")
        XCTAssertEqual(result.category, "Document")
        XCTAssertEqual(result.title, "Reunião de planeamento")
        XCTAssertEqual(result.summary, "A equipa vai apresentar os resultados mensais em Lisboa. A equipa apresenta o relatório completo amanhã.")
        XCTAssertEqual(result.tags.first, "equipa")
        XCTAssertEqual(Set(result.tags).count, result.tags.count)
        XCTAssertLessThanOrEqual(result.tags.count, 5)
        let repeated = try await fallback.generate(text: text, sourceTitle: "Area capture")
        XCTAssertEqual(result, repeated)
    }

    func testSensitiveTokensAreMaskedBeforeFallbackAndRejectedFromMetadata() async throws {
        let token = "sk-abcdefghijklmnopqrstuvwxyz123456"
        let text = "Release notes\nAPI key: \(token)\n\(token)\nkey-management token-validation\nDashboard deployment"
        let fallbackResult = try await fallback.generate(text: text, sourceTitle: "Area capture")
        let fallbackFields = [fallbackResult.title, fallbackResult.summary] + fallbackResult.tags
        let fallbackText = fallbackFields.joined(separator: " ")
        XCTAssertFalse(fallbackText.contains(token))
        XCTAssertTrue(fallbackText.contains("key-management"))
        XCTAssertTrue(fallbackText.contains("token-validation"))

        let generator = LocalMetadataGenerator(
            repairingModel: { _, _, _, _, _ in
                ("API key: \(token)", "Document", ["release"], "Safe summary")
            },
            languageProvider: { .english }
        )
        let rejected = try await generator.generate(text: text, sourceTitle: "Area capture")
        XCTAssertEqual(rejected.generator, "extractive")
        XCTAssertFalse(([rejected.title, rejected.summary] + rejected.tags).joined(separator: " ").contains(token))
    }

    func testSensitiveCachedTitleUsesFallbackExportName() async {
        let id = UUID()
        let exporter = LiveAppCaptureExporter { _ in
            "API key: sk-abcdefghijklmnopqrstuvwxyz123456"
        }
        let suggested = await exporter.suggestedName(
            for: AnnotationDocument(captureID: id),
            format: .png
        )
        XCTAssertEqual(suggested, "TakeAShot-\(id.uuidString).png")
    }

    func testExtractiveCategoriesUseContentAndLayout() async throws {
        for (text, category) in [
            ("SELECT id, name\nFROM customers\nWHERE active = true", "Code"),
            ("Error: connection failed in Snowflake\nAuthentication token invalid", "Error"),
            ("Fatura simplificada\nNúmero fiscal\nTotal EUR 24,50\nIVA 23%", "Receipt"),
            ("Slack\nMessages\nDo you have a minute?", "Conversation"),
            ("Order\tName\tTotal\n123\tBlue\t1000", "Table"),
            ("Visit https://example.com", "Website"),
            ("2026-03-19", "Other")
        ] {
            let result = try await fallback.generate(text: text, sourceTitle: "Window")
            XCTAssertEqual(result.category, category, text)
        }
    }

    func testModelErrorsAndInvalidSuggestionsFallBackToOriginalText() async throws {
        struct ModelError: Error {}
        let text = "Error: connection failed in Snowflake\nAuthentication token invalid"
        let expected = try await fallback.generate(text: text, sourceTitle: "Area capture")
        let models: [LocalMetadataGenerator.LegacyModel] = [
            { _, _ in throw ModelError() },
            { _, _ in ("", "Code", ["code"], "Missing title") },
            { _, _ in ("Bad category", "Unknown", ["code"], "Unsupported category") },
            { _, _ in ("Bad tags", "Code", ["  ", "#"], "No tags") },
            { _, _ in ("Long summary", "Code", ["code"], String(repeating: "a", count: 241)) }
        ]
        for model in models {
            let generator = LocalMetadataGenerator(model: model)
            let result = try await generator.generate(text: text, sourceTitle: "Area capture")
            XCTAssertEqual(result, expected)
        }
    }

    func testNoTextRetainsSourceTitleWithoutInventingContent() async throws {
        let result = try await LocalMetadataGenerator().generate(text: "  \n\t ", sourceTitle: "Window capture")
        XCTAssertEqual(result, CaptureMetadata(
            title: "Window capture", category: "Other", tags: [], summary: "", language: nil, generator: "extractive"
        ))
    }

    func testCancellationNeverPublishesFallback() async throws {
        let generator = LocalMetadataGenerator { _, _ in throw CancellationError() }
        do {
            _ = try await generator.generate(text: "Error: connection failed", sourceTitle: "Area")
            XCTFail("Cancellation must propagate")
        } catch is CancellationError {}
    }
}

private final class IsolatedLanguageDefaults: @unchecked Sendable {
    private let defaults: UserDefaults

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }

    var current: AILanguage {
        AILanguage.current(from: defaults)
    }

    func set(_ language: AILanguage) {
        defaults.set(language.rawValue, forKey: AILanguage.preferenceKey)
    }
}

private actor MetadataLanguageProbe {
    struct Observation: Sendable {
        let sourceLanguage: String?
        let outputLanguage: AILanguage
    }

    private(set) var values: [Observation] = []

    func record(sourceLanguage: String?, outputLanguage: AILanguage) {
        values.append(Observation(sourceLanguage: sourceLanguage, outputLanguage: outputLanguage))
    }
}

private actor MetadataRepairProbe {
    private(set) var values: [Bool] = []

    func record(_ repair: Bool) {
        values.append(repair)
    }
}
