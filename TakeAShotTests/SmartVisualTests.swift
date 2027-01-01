import AppKit
import CoreGraphics
import XCTest
@testable import TakeAShot

final class SmartVisualTests: XCTestCase {
    func testCompareFindsChangedRegionAndProducesHighlightedRender() async throws {
        let leftImage = try image(width: 64, height: 40, fill: .white)
        let rightImage = try image(width: 64, height: 40, fill: .white) { context in
            context.setFillColor(NSColor.systemBlue.cgColor)
            context.fill(CGRect(x: 24, y: 12, width: 16, height: 12))
        }
        let ocr = FixedSmartVisualOCR { _ in [] }
        let service = SmartVisualCompareService(ocr: ocr)

        let comparison = try await service.compare(
            left: SmartVisualCapture(title: "before", image: leftImage),
            right: SmartVisualCapture(title: "after", image: rightImage)
        )

        XCTAssertEqual(comparison.pixelDifferences.count, 1)
        XCTAssertGreaterThan(comparison.mismatchRatio, 0)
        let region = try XCTUnwrap(comparison.pixelDifferences.first?.bounds)
        XCTAssertGreaterThan(region.x, 0.2)
        XCTAssertLessThan(region.x, 0.45)
        XCTAssertGreaterThan(region.width, 0.15)
        XCTAssertTrue(comparison.hasDifferences)
        XCTAssertNotNil(comparison.highlightedRightImage)
    }

    func testCompareIgnoresPureScaleWhenPixelsAreEquivalent() async throws {
        let leftImage = try image(width: 40, height: 20, fill: .systemGray)
        let rightImage = try image(width: 80, height: 40, fill: .systemGray)
        let service = SmartVisualCompareService(ocr: FixedSmartVisualOCR { _ in [] })

        let comparison = try await service.compare(
            left: SmartVisualCapture(image: leftImage),
            right: SmartVisualCapture(image: rightImage)
        )

        XCTAssertEqual(comparison.pixelDifferences, [])
        XCTAssertEqual(comparison.mismatchRatio, 0, accuracy: 0.0001)
    }

    func testCompareMarksAspectRatioChangeInsteadOfStretchingItAway() async throws {
        let leftImage = try image(width: 40, height: 20, fill: .systemGray)
        let rightImage = try image(width: 40, height: 40, fill: .systemGray)
        let service = SmartVisualCompareService(ocr: FixedSmartVisualOCR { _ in [] })

        let comparison = try await service.compare(
            left: SmartVisualCapture(image: leftImage),
            right: SmartVisualCapture(image: rightImage)
        )

        XCTAssertTrue(comparison.pixelDifferences.contains { $0.bounds == NormalizedRect(x: 0, y: 0, width: 1, height: 1) })
        XCTAssertGreaterThan(comparison.mismatchRatio, 0.4)
    }

    func testTopOnlyDiffHighlightsTopPixelsWithoutVerticalMirroring() async throws {
        let leftImage = try image(width: 64, height: 64, fill: .white)
        let rightImage = try image(width: 64, height: 64, fill: .white) { context in
            context.setFillColor(NSColor.systemBlue.cgColor)
            context.fill(CGRect(x: 0, y: 48, width: 64, height: 16))
        }
        let service = SmartVisualCompareService(ocr: FixedSmartVisualOCR { _ in [] })

        let comparison = try await service.compare(
            left: SmartVisualCapture(image: leftImage),
            right: SmartVisualCapture(image: rightImage)
        )

        let region = try XCTUnwrap(comparison.pixelDifferences.first?.bounds)
        XCTAssertEqual(region.y, 0, accuracy: 0.001)
        XCTAssertLessThan(region.height, 0.5)
        let bitmap = NSBitmapImageRep(cgImage: comparison.highlightedRightImage)
        let top = try XCTUnwrap(bitmap.colorAt(x: 32, y: 4)?.usingColorSpace(.sRGB))
        let bottom = try XCTUnwrap(bitmap.colorAt(x: 32, y: 56)?.usingColorSpace(.sRGB))
        XCTAssertLessThan(top.greenComponent, bottom.greenComponent)
    }

    func testTextDifferencesKeepNormalizedCoordinatesAndKinds() {
        let left = [
            SmartVisualOCRLine(
                text: "Login",
                bounds: NormalizedRect(x: 0.1, y: 0.2, width: 0.2, height: 0.1)
            ),
            SmartVisualOCRLine(
                text: "Old error",
                bounds: NormalizedRect(x: 0.1, y: 0.5, width: 0.3, height: 0.1)
            )
        ]
        let right = [
            SmartVisualOCRLine(
                text: "Login",
                bounds: NormalizedRect(x: 0.1, y: 0.2, width: 0.2, height: 0.1)
            ),
            SmartVisualOCRLine(
                text: "New error",
                bounds: NormalizedRect(x: 0.1, y: 0.5, width: 0.3, height: 0.1)
            ),
            SmartVisualOCRLine(
                text: "Retry",
                bounds: NormalizedRect(x: 0.6, y: 0.7, width: 0.2, height: 0.1)
            )
        ]

        let differences = SmartVisualCompareService.textDifferences(left: left, right: right)

        XCTAssertEqual(differences.map(\.kind), [.changed, .added])
        XCTAssertEqual(differences.first?.leftBounds?.x, 0.1)
        XCTAssertEqual(differences.first?.rightBounds?.y, 0.5)
        XCTAssertEqual(differences.last?.rightText, "Retry")
    }

    func testModelEvidenceSelectionsAreValidatedDeduplicatedAndOrdered() async {
        let explainer = DefaultSmartVisualExplainer { _, _ in
            "text-1,invalid,text-1,text-0"
        }
        let explanation = await explainer.explain(
            pixelRegionCount: 0,
            mismatchRatio: 0,
            textDifferences: [
                SmartTextDifference(kind: .changed, leftText: "old", rightText: "new"),
                SmartTextDifference(kind: .added, rightText: "added")
            ],
            language: .english
        )
        let first = try? XCTUnwrap(explanation.text.range(of: "“old → new”"))
        let second = try? XCTUnwrap(explanation.text.range(of: "“+ added”"))
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        if let first, let second {
            XCTAssertGreaterThan(first.lowerBound, second.lowerBound)
        }
        XCTAssertEqual(explanation.engine, .visionAndFoundationModels)
        XCTAssertFalse(explanation.text.contains("invalid"))
    }

    func testFallbackUsesOnlyMeasuredEvidenceAndCannotInventCausality() {
        let explanation = DefaultSmartVisualExplainer.fallback(
            pixelRegionCount: 1,
            mismatchRatio: 0.2,
            textDifferences: [
                SmartTextDifference(kind: .changed, leftText: "42 EUR", rightText: "43 EUR")
            ],
            language: .english
        )
        XCTAssertTrue(explanation.text.contains("“42 EUR → 43 EUR”"))
        XCTAssertFalse(explanation.text.localizedCaseInsensitiveContains("because"))
        XCTAssertFalse(explanation.text.localizedCaseInsensitiveContains("due to"))
        XCTAssertFalse(explanation.text.localizedCaseInsensitiveContains("caused"))
    }

    func testPartialOCRDoesNotInventTextDifferences() async throws {
        let ocr = SelectiveSmartVisualOCR { image in
            if image.width == 64 { throw NSError(domain: "OCR", code: 1) }
            return [SmartVisualOCRLine(
                text: "new",
                bounds: NormalizedRect(x: 0.2, y: 0.2, width: 0.2, height: 0.1)
            )]
        }
        let service = SmartVisualCompareService(
            ocr: ocr,
            explainer: DefaultSmartVisualExplainer(evidenceSelection: { _, _ in
                "text-0"
            })
        )
        let comparison = try await service.compare(
            left: SmartVisualCapture(image: try image(width: 64, height: 40, fill: .white)),
            right: SmartVisualCapture(image: try image(width: 80, height: 40, fill: .white))
        )
        XCTAssertTrue(comparison.ocrUnavailable)
        XCTAssertTrue(comparison.textDifferences.isEmpty)
        XCTAssertTrue(comparison.explanation.text.contains("OCR was unavailable"))
    }

    func testPortugueseRequestCreatesEditableHighlightAndArrowTargets() async throws {
        let captureID = UUID()
        let ocr = FixedSmartVisualOCR { _ in
            [
                SmartVisualOCRLine(
                    text: "Login",
                    bounds: NormalizedRect(x: 0.2, y: 0.25, width: 0.18, height: 0.08)
                ),
                SmartVisualOCRLine(
                    text: "Erro: palavra-passe inválida",
                    bounds: NormalizedRect(x: 0.42, y: 0.62, width: 0.36, height: 0.08)
                )
            ]
        }
        let service = SmartVisualAnnotationService(ocr: ocr, planner: NoSmartVisualPlan())

        let proposal = try await service.suggest(
            prompt: "destaque o botão de login e coloque uma seta apontando para o erro",
            captureID: captureID,
            image: try image(width: 80, height: 50, fill: .white),
            preferredLanguage: .portuguesePortugal
        )

        XCTAssertEqual(proposal.language, .portuguesePortugal)
        XCTAssertEqual(proposal.items.count, 2)
        XCTAssertTrue(proposal.items.contains { if case .highlight = $0 { return true }; return false })
        XCTAssertTrue(proposal.items.contains { if case .arrow = $0 { return true }; return false })
        XCTAssertTrue(proposal.unresolvedTargets.isEmpty)
        XCTAssertEqual(proposal.document.captureID, captureID)
    }

    func testGermanSpanishAndFrenchCommandsCreateTwoAnnotations() async throws {
        let prompts: [(String, AILanguage)] = [
            ("Markiere die Login-Schaltfläche und setze einen Pfeil zum Fehler", .german),
            ("Resalta el botón de inicio de sesión y pon una flecha hacia el error", .spanish),
            ("Surligne le bouton de connexion et mets une flèche vers l'erreur", .french)
        ]
        let ocr = FixedSmartVisualOCR { _ in
            [
                SmartVisualOCRLine(
                    text: "Login",
                    bounds: NormalizedRect(x: 0.2, y: 0.25, width: 0.18, height: 0.08)
                ),
                SmartVisualOCRLine(
                    text: "Error",
                    bounds: NormalizedRect(x: 0.42, y: 0.62, width: 0.36, height: 0.08)
                )
            ]
        }
        let service = SmartVisualAnnotationService(ocr: ocr, planner: NoSmartVisualPlan())

        for (prompt, language) in prompts {
            let proposal = try await service.suggest(
                prompt: prompt,
                captureID: UUID(),
                image: try image(width: 80, height: 50, fill: .white),
                preferredLanguage: language
            )
            XCTAssertEqual(proposal.items.count, 2, prompt)
            XCTAssertEqual(proposal.language, language, prompt)
            XCTAssertTrue(proposal.unresolvedTargets.isEmpty, prompt)
        }
    }

    func testAILanguageSelectionUsesAutomaticSourceLanguageAndEnglishDefault() async throws {
        let service = SmartVisualAnnotationService(
            ocr: FixedSmartVisualOCR { _ in [] },
            planner: NoSmartVisualPlan()
        )
        let image = try image(width: 80, height: 50, fill: .white)
        let automaticSpanish = try await service.suggest(
            prompt: "resalta el botón",
            captureID: UUID(),
            image: image,
            preferredLanguage: .automatic
        )
        let explicitEnglish = try await service.suggest(
            prompt: "resalta el botón",
            captureID: UUID(),
            image: image,
            preferredLanguage: .english
        )
        XCTAssertEqual(automaticSpanish.language, .spanish)
        XCTAssertEqual(explicitEnglish.language, .english)
        let germanOverride = try await service.suggest(
            prompt: "surligne le bouton",
            captureID: UUID(),
            image: image,
            preferredLanguage: .german
        )
        let englishOverride = try await service.suggest(
            prompt: "destaque o botão",
            captureID: UUID(),
            image: image,
            preferredLanguage: .english
        )
        XCTAssertEqual(germanOverride.language, .german)
        XCTAssertEqual(englishOverride.language, .english)
        XCTAssertEqual(AILanguage.automatic.resolved(for: "surligne le bouton"), .french)
    }

    func testLocalizedDeterministicComparisonFallbacks() {
        let expectedPrefixes: [(AILanguage, String)] = [
            (.german, "Geänderte Bereiche: 1"),
            (.spanish, "Regiones modificadas: 1"),
            (.french, "Zones modifiées : 1"),
            (.portuguesePortugal, "Regiões alteradas: 1"),
            (.english, "Changed regions: 1")
        ]
        for (language, prefix) in expectedPrefixes {
            let result = DefaultSmartVisualExplainer.fallback(
                pixelRegionCount: 1,
                mismatchRatio: 0.1,
                textDifferences: [],
                language: language
            )
            XCTAssertTrue(result.text.hasPrefix(prefix), "\(language): \(result.text)")
            XCTAssertEqual(result.language, language)
        }
    }

    func testEnglishRequestReportsUnresolvedTargetWithoutFabricatingAnnotation() async throws {
        let service = SmartVisualAnnotationService(
            ocr: FixedSmartVisualOCR { _ in [] },
            planner: NoSmartVisualPlan()
        )

        let proposal = try await service.suggest(
            prompt: "highlight the login button and point to the error",
            captureID: UUID(),
            image: try image(width: 80, height: 50, fill: .white)
        )

        XCTAssertEqual(proposal.language, .english)
        XCTAssertTrue(proposal.items.isEmpty)
        XCTAssertEqual(proposal.unresolvedTargets.count, 2)
        XCTAssertTrue(proposal.summary.contains("not found"))
    }

    func testCroppedOCRBoundsLiftBackToOriginalCoordinates() async throws {
        let capture = CapturedImage(
            id: UUID(),
            kind: .area,
            title: "Cropped",
            createdAt: .now,
            image: try image(width: 100, height: 100, fill: .white),
            pixelSize: PixelSize(width: 100, height: 100)
        )
        let document = AnnotationDocument(
            captureID: capture.id,
            cropRect: NormalizedRect(x: 0.2, y: 0.3, width: 0.4, height: 0.5)
        )
        let service = SmartVisualAnnotationService(
            ocr: FixedSmartVisualOCR { _ in
                [
                    SmartVisualOCRLine(
                        text: "Login",
                        bounds: NormalizedRect(x: 0.25, y: 0.5, width: 0.25, height: 0.1)
                    )
                ]
            },
            planner: NoSmartVisualPlan()
        )

        let proposal = try await service.suggest(
            prompt: "highlight login",
            for: capture,
            existingDocument: document
        )

        guard case .highlight(let annotation) = try XCTUnwrap(proposal.items.first) else {
            return XCTFail("Expected a highlight annotation")
        }
        XCTAssertEqual(annotation.rect.x + annotation.rect.width / 2, 0.35, accuracy: 0.001)
        XCTAssertEqual(annotation.rect.y + annotation.rect.height / 2, 0.575, accuracy: 0.001)
    }

    func testOCRDoesNotTargetContentHiddenByExistingBlur() async throws {
        let captureID = UUID()
        let document = AnnotationDocument(
            captureID: captureID,
            items: [
                .blur(
                    RectAnnotation(
                        id: UUID(),
                        rect: NormalizedRect(x: 0.2, y: 0.2, width: 0.4, height: 0.2),
                        color: .red,
                        amount: 10
                    )
                )
            ]
        )
        let service = SmartVisualAnnotationService(
            ocr: FixedSmartVisualOCR { _ in
                [
                    SmartVisualOCRLine(
                        text: "Secret",
                        bounds: NormalizedRect(x: 0.25, y: 0.24, width: 0.2, height: 0.08)
                    )
                ]
            },
            planner: NoSmartVisualPlan()
        )

        let proposal = try await service.suggest(
            prompt: "highlight secret",
            captureID: captureID,
            image: try image(width: 80, height: 50, fill: .white),
            existingDocument: document
        )

        XCTAssertTrue(proposal.items.isEmpty)
        XCTAssertEqual(proposal.unresolvedTargets, ["secret"])
    }

    func testSmartAnnotationsStayNormalizedWhenEditorZoomChanges() {
        let transform = CanvasTransform(
            canvasSize: CGSize(width: 800, height: 600),
            imageSize: CGSize(width: 400, height: 300),
            zoom: 2
        )
        let source = NormalizedPoint(x: 0.37, y: 0.61)
        let canvasPoint = transform.canvasPoint(from: source)

        XCTAssertEqual(transform.normalizedPoint(from: canvasPoint), source)
    }

    func testAnnotatedPreviewDoesNotFallBackToRawCapture() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let editor = try String(contentsOf: root.appendingPathComponent("TakeAShot/AnnotationEditor.swift"))

        XCTAssertTrue(editor.contains("let hasDocumentEdits = !model.document.items.isEmpty || model.document.cropRect != nil"))
        XCTAssertTrue(editor.contains("previewImage = hasDocumentEdits ? nil : capture.image"))
        XCTAssertFalse(editor.contains("previewImage = capture.image"))
    }

    func testRenderedAnnotationViewUsesCloseCallbackAndSingleRenderContract() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("TakeAShot/SmartVisualAnnotation.swift")
        )

        XCTAssertTrue(source.contains("onClose: (() -> Void)? = nil"))
        XCTAssertTrue(source.contains("analysisRectInCapture: cropRect"))
        XCTAssertTrue(source.contains("Self.map($0, crop: proposalCropRect, toCropSpace: false)"))
        XCTAssertTrue(source.contains("onClose?()"))
        XCTAssertTrue(source.contains("The input is already the final rendered image"))
    }

    @MainActor
    func testApplyingProposalPreservesExistingItemsAndSupportsUndo() throws {
        let capture = CapturedImage(
            id: UUID(),
            kind: .area,
            title: "Test",
            createdAt: .now,
            image: try image(width: 80, height: 50, fill: .white),
            pixelSize: PixelSize(width: 80, height: 50)
        )
        let model = AnnotationEditorModel(capture: capture)
        model.commitText("Existing", at: NormalizedPoint(x: 0.1, y: 0.1))
        let proposal = SmartAnnotationProposal(
            id: UUID(),
            captureID: capture.id,
            prompt: "highlight login",
            language: .english,
            engine: .visionRulesFallback,
            summary: "1 target found",
            unresolvedTargets: [],
            targets: [],
            baseDocument: model.document,
            ocrUnavailable: false,
            items: [
                .highlight(
                    RectAnnotation(
                        id: UUID(),
                        rect: NormalizedRect(x: 0.4, y: 0.4, width: 0.2, height: 0.1),
                        color: RGBAColor(red: 1, green: 0.78, blue: 0, alpha: 1),
                        amount: 0.38
                    )
                )
            ]
        )

        XCTAssertTrue(model.applySmartAnnotationProposal(proposal))
        XCTAssertEqual(model.document.items.count, 2)
        XCTAssertTrue(model.canUndo)
        model.undo()
        XCTAssertEqual(model.document.items.count, 1)
    }

    private func image(
        width: Int,
        height: Int,
        fill color: NSColor,
        draw: ((CGContext) -> Void)? = nil
    ) throws -> CGImage {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "SmartVisualTests", code: 1)
        }
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        draw?(context)
        guard let result = context.makeImage() else {
            throw NSError(domain: "SmartVisualTests", code: 2)
        }
        return result
    }
}

private struct FixedSmartVisualOCR: SmartVisualOCRServicing {
    let read: @Sendable (CGImage) -> [SmartVisualOCRLine]

    func recognizeLines(in image: CGImage) async throws -> [SmartVisualOCRLine] {
        read(image)
    }
}

private struct SelectiveSmartVisualOCR: SmartVisualOCRServicing {
    let read: @Sendable (CGImage) throws -> [SmartVisualOCRLine]

    func recognizeLines(in image: CGImage) async throws -> [SmartVisualOCRLine] {
        try read(image)
    }
}

private struct NoSmartVisualPlan: SmartVisualAnnotationPlanning {
    func plan(
        prompt: String,
        language: SmartVisualLanguage,
        ocrLines: [SmartVisualOCRLine]
    ) async -> [SmartAnnotationCommand]? {
        nil
    }
}
