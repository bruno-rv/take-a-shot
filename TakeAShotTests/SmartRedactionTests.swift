import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import TakeAShot

final class SmartRedactionTests: XCTestCase {
    func testRulesProduceMaskedSuggestionsWithoutExposingValues() async throws {
        let line = OCRLine(
            text: "email jane@example.com card 4111 1111 1111 1111 password: top secret phrase",
            bounds: NormalizedRect(x: 0.1, y: 0.2, width: 0.8, height: 0.1),
            confidence: 0.97
        )
        let engine = SmartRedactionEngine(
            ocr: StubRedactorOCR(lines: [line]),
            faceReader: { _ in [] }
        )

        let analysis = try await engine.analyze(try TestImage.solid(width: 200, height: 100, color: .white))

        XCTAssertEqual(
            Set(analysis.suggestions.map(\.kind)),
            Set([.email, .creditCard, .password])
        )
        XCTAssertTrue(analysis.suggestions.allSatisfy { suggestion in
            !suggestion.maskedPreview.contains("jane")
                && !suggestion.maskedPreview.contains("4111")
                && !suggestion.maskedPreview.contains("top-secret")
        })
    }

    func testIBANAndTokenRulesAreConservative() async throws {
        let line = OCRLine(
            text: "IBAN PT50 0002 0123 1234 5678 9015 4 api_key=sk_live_1234567890ABCDEF",
            bounds: NormalizedRect(x: 0, y: 0, width: 1, height: 0.1),
            confidence: 0.9
        )
        let engine = SmartRedactionEngine(
            ocr: StubRedactorOCR(lines: [line]),
            faceReader: { _ in [] }
        )

        let analysis = try await engine.analyze(try TestImage.solid(width: 200, height: 100, color: .white))

        XCTAssertTrue(analysis.suggestions.contains { $0.kind == .bankAccount })
        XCTAssertTrue(analysis.suggestions.contains { $0.kind == .token })
        XCTAssertFalse(analysis.suggestions.contains { $0.kind == .creditCard })
    }

    func testSuggestionBoundsMapSensitiveSubstringWithinOCRLine() async throws {
        let line = OCRLine(
            text: "prefix jane@example.com suffix",
            bounds: NormalizedRect(x: 0.1, y: 0.35, width: 0.8, height: 0.08),
            confidence: 0.9
        )
        let engine = SmartRedactionEngine(
            ocr: StubRedactorOCR(lines: [line]),
            faceReader: { _ in [] }
        )

        let analysis = try await engine.analyze(try TestImage.solid(width: 200, height: 100, color: .white))
        let email = try XCTUnwrap(analysis.suggestions.first { $0.kind == .email })

        XCTAssertLessThanOrEqual(email.bounds.x, line.bounds.x)
        XCTAssertGreaterThanOrEqual(
            email.bounds.x + email.bounds.width,
            line.bounds.x + line.bounds.width
        )
        XCTAssertLessThanOrEqual(email.bounds.y, line.bounds.y)
        XCTAssertGreaterThanOrEqual(
            email.bounds.y + email.bounds.height,
            line.bounds.y + line.bounds.height
        )
        XCTAssertGreaterThan(email.bounds.width, line.bounds.width)
        XCTAssertGreaterThan(email.bounds.height, line.bounds.height)
        XCTAssertFalse(email.maskedPreview.contains("jane@example.com"))
    }

    func testPasswordWithSpacesUsesWholeLineAndOverlappingSelectionsMerge() async throws {
        let line = OCRLine(
            text: "password: my horse battery staple",
            bounds: NormalizedRect(x: 0.2, y: 0.25, width: 0.6, height: 0.08),
            confidence: 0.95
        )
        let analysis = try await SmartRedactionEngine(
            ocr: StubRedactorOCR(lines: [line]),
            faceReader: { _ in [] }
        ).analyze(try TestImage.solid(width: 200, height: 100, color: .white))
        let password = try XCTUnwrap(analysis.suggestions.first { $0.kind == .password })
        XCTAssertLessThanOrEqual(password.bounds.x, line.bounds.x)
        XCTAssertGreaterThanOrEqual(
            password.bounds.x + password.bounds.width,
            line.bounds.x + line.bounds.width
        )
        XCTAssertFalse(password.maskedPreview.contains("horse"))

        let other = SmartRedactionSuggestion(
            kind: .manual,
            bounds: NormalizedRect(x: 0.7, y: 0.25, width: 0.2, height: 0.08)
        )
        let output = try SmartRedactionEngine().apply(
            SmartRedactionSelection(selectedSuggestionIDs: [password.id, other.id]),
            to: SmartRedactionAnalysis(suggestions: [password, other]),
            source: try TestImage.solid(width: 200, height: 100, color: .white)
        )
        let previewRects = SmartRedactionEngine.finalRedactionRects(
            SmartRedactionSelection(selectedSuggestionIDs: [password.id, other.id]),
            suggestions: [password, other],
            width: 200,
            height: 100
        )
        XCTAssertEqual(previewRects, output.appliedRects)
        XCTAssertEqual(output.appliedRects.count, 1)
        let merged = try XCTUnwrap(output.appliedRects.first)
        XCTAssertLessThanOrEqual(merged.x, password.bounds.x)
        XCTAssertGreaterThanOrEqual(
            merged.x + merged.width,
            other.bounds.x + other.bounds.width
        )
    }

    func testFaceSuggestionsExpandButRemainClamped() async throws {
        let engine = SmartRedactionEngine(
            ocr: StubRedactorOCR(lines: []),
            faceReader: { _ in [NormalizedRect(x: 0.88, y: 0.86, width: 0.12, height: 0.14)] }
        )

        let analysis = try await engine.analyze(try TestImage.solid(width: 200, height: 100, color: .white))
        let face = try XCTUnwrap(analysis.suggestions.first { $0.kind == .face })

        XCTAssertEqual(face.bounds.x, 0.856, accuracy: 0.0001)
        XCTAssertEqual(face.bounds.y, 0.825, accuracy: 0.0001)
        XCTAssertEqual(face.bounds.x + face.bounds.width, 1, accuracy: 0.0001)
        XCTAssertEqual(face.bounds.y + face.bounds.height, 1, accuracy: 0.0001)
    }

    func testFaceFailureKeepsOCRSuggestionsAndExposesIncompleteWarning() async throws {
        let line = OCRLine(
            text: "email jane@example.com",
            bounds: NormalizedRect(x: 0.1, y: 0.2, width: 0.4, height: 0.1),
            confidence: 0.9
        )
        let engine = SmartRedactionEngine(
            ocr: StubRedactorOCR(lines: [line]),
            faceReader: { _ in throw RedactionRecognitionError.failed }
        )

        let analysis = try await engine.analyze(
            try TestImage.solid(width: 200, height: 100, color: .white)
        )

        XCTAssertTrue(analysis.suggestions.contains { $0.kind == .email })
        XCTAssertTrue(analysis.automaticDetectionWarning?.contains("Face detection failed") == true)
    }

    func testOCRFailureKeepsFaceSuggestionsAndExposesIncompleteWarning() async throws {
        let engine = SmartRedactionEngine(
            ocr: FailingRedactorOCR(),
            faceReader: { _ in [NormalizedRect(x: 0.2, y: 0.2, width: 0.2, height: 0.2)] }
        )

        let analysis = try await engine.analyze(
            try TestImage.solid(width: 200, height: 100, color: .white)
        )

        XCTAssertTrue(analysis.suggestions.contains { $0.kind == .face })
        XCTAssertTrue(analysis.automaticDetectionWarning?.contains("OCR detection failed") == true)
    }

    func testAnalysisPropagatesCancellationInsteadOfConvertingItToWarning() async throws {
        let engine = SmartRedactionEngine(
            ocr: FailingRedactorOCR(cancellation: true),
            faceReader: { _ in [] }
        )

        do {
            _ = try await engine.analyze(
                try TestImage.solid(width: 200, height: 100, color: .white)
            )
            XCTFail("Cancellation must propagate to the caller")
        } catch is CancellationError {
            // Expected: cancellation is not a partial detection warning.
        }
    }

    func testBothAutomaticFailuresLeaveManualRedactionAvailable() async throws {
        let engine = SmartRedactionEngine(
            ocr: FailingRedactorOCR(),
            faceReader: { _ in throw RedactionRecognitionError.failed }
        )
        let source = try TestImage.solid(width: 200, height: 100, color: .white)
        let analysis = try await engine.analyze(source)

        XCTAssertTrue(analysis.suggestions.isEmpty)
        XCTAssertTrue(analysis.automaticDetectionWarning?.contains("incomplete") == true)
        let output = try engine.apply(
            SmartRedactionSelection(
                manualRects: [NormalizedRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)]
            ),
            to: analysis,
            source: source
        )
        XCTAssertEqual(output.appliedRects.count, 1)
    }

    func testSensitiveOCRLineIsRemovedWhileUnrelatedLineSurvives() throws {
        let sensitive = OCRLine(
            text: "email jane@example.com",
            bounds: NormalizedRect(x: 0.1, y: 0.1, width: 0.4, height: 0.1),
            confidence: 0.9
        )
        let unrelated = OCRLine(
            text: "public title",
            bounds: NormalizedRect(x: 0.1, y: 0.5, width: 0.4, height: 0.1),
            confidence: 0.9
        )
        let suggestion = SmartRedactionSuggestion(
            kind: .email,
            bounds: NormalizedRect(x: 0.2, y: 0.1, width: 0.2, height: 0.1)
        )
        let analysis = SmartRedactionAnalysis(
            suggestions: [suggestion],
            ocrLines: [sensitive, unrelated]
        )

        let output = try SmartRedactionEngine().apply(
            SmartRedactionSelection(selectedSuggestionIDs: [suggestion.id]),
            to: analysis,
            source: try TestImage.solid(width: 200, height: 100, color: .white)
        )

        XCTAssertEqual(output.protectedOCRLines.map(\.text), ["public title"])
        XCTAssertEqual(output.protectedOCRText, "public title")
    }

    func testRasterizationUsesTopLeftCoordinatesAndOpaqueBlackFill() throws {
        let source = try TestImage.solid(width: 20, height: 10, color: .white)
        let suggestion = SmartRedactionSuggestion(
            kind: .manual,
            bounds: NormalizedRect(x: 0, y: 0, width: 0.5, height: 0.4)
        )
        let output = try SmartRedactionEngine().apply(
            SmartRedactionSelection(selectedSuggestionIDs: [suggestion.id]),
            to: SmartRedactionAnalysis(suggestions: [suggestion]),
            source: source
        )

        let hiddenTopLeft = try TestImage.pixelColor(in: output.image, x: 2, y: 1)
        let visibleBottomLeft = try TestImage.pixelColor(in: output.image, x: 2, y: 8)
        let visibleTopRight = try TestImage.pixelColor(in: output.image, x: 15, y: 1)
        XCTAssertLessThan(hiddenTopLeft.redComponent, 0.02)
        XCTAssertGreaterThan(visibleBottomLeft.redComponent, 0.98)
        XCTAssertGreaterThan(visibleTopRight.redComponent, 0.98)
        XCTAssertEqual(output.image.alphaInfo, .noneSkipLast)
    }

    func testPNGContainsNoSourceMetadata() throws {
        let (source, sourceProperties) = try imageWithPersonalMetadata()
        let sourcePNG = try XCTUnwrap(
            sourceProperties[kCGImagePropertyPNGDictionary] as? [CFString: Any]
        )
        XCTAssertEqual(sourcePNG[kCGImagePropertyPNGAuthor] as? String, "Private author")
        XCTAssertEqual(sourcePNG[kCGImagePropertyPNGDescription] as? String, "Private description")

        let suggestion = SmartRedactionSuggestion(
            kind: .manual,
            bounds: NormalizedRect(x: 0, y: 0, width: 0.25, height: 1)
        )
        let output = try SmartRedactionEngine().apply(
            SmartRedactionSelection(selectedSuggestionIDs: [suggestion.id]),
            to: SmartRedactionAnalysis(suggestions: [suggestion]),
            source: source
        )
        let data = try SmartRedactionEngine.pngData(for: output.image)
        let sourceRef = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(sourceRef, 0, nil) as? [CFString: Any]
        )

        let outputPNG = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any]
        XCTAssertNil(outputPNG?[kCGImagePropertyPNGAuthor])
        XCTAssertNil(outputPNG?[kCGImagePropertyPNGComment])
        XCTAssertNil(outputPNG?[kCGImagePropertyPNGDescription])

        let outputTIFF = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        XCTAssertNil(outputTIFF?[kCGImagePropertyTIFFArtist])
        XCTAssertNil(outputTIFF?[kCGImagePropertyTIFFDocumentName])
        XCTAssertNil(outputTIFF?[kCGImagePropertyTIFFImageDescription])

        let technicalEXIFKeys: Set<CFString> = [
            kCGImagePropertyExifColorSpace,
            kCGImagePropertyExifPixelXDimension,
            kCGImagePropertyExifPixelYDimension,
        ]
        if let outputEXIF = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            XCTAssertTrue(Set(outputEXIF.keys).isSubset(of: technicalEXIFKeys))
        }
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        XCTAssertNil(properties[kCGImagePropertyIPTCDictionary])
    }

    func testManualSelectionClipsToPreviewImageRect() {
        let imageRect = SmartRedactionEngine.imageRect(
            for: CGSize(width: 200, height: 100),
            in: CGSize(width: 300, height: 300)
        )
        let rect = SmartRedactionEngine.normalizedRect(
            from: CGRect(x: 0, y: 75, width: 300, height: 150),
            in: imageRect
        )

        XCTAssertEqual(imageRect, CGRect(x: 0, y: 75, width: 300, height: 150))
        XCTAssertEqual(rect, NormalizedRect(x: 0, y: 0, width: 1, height: 1))
    }

    func testApplyingWithoutSelectionFailsClosed() throws {
        XCTAssertThrowsError(
            try SmartRedactionEngine().apply(
                SmartRedactionSelection(),
                to: SmartRedactionAnalysis(suggestions: []),
                source: try TestImage.solid(width: 10, height: 10, color: .white)
            )
        ) { error in
            XCTAssertEqual(error as? SmartRedactionError, .noRedactionsSelected)
        }
    }
}

private struct StubRedactorOCR: DocumentRecognizing {
    let lines: [OCRLine]

    func recognizeText(in image: CGImage) async throws -> String {
        lines.map(\.text).joined(separator: "\n")
    }

    func recognizeLines(in image: CGImage) async throws -> [OCRLine] {
        lines
    }
}

private enum RedactionRecognitionError: Error {
    case failed
}

private struct FailingRedactorOCR: DocumentRecognizing {
    let cancellation: Bool

    init(cancellation: Bool = false) {
        self.cancellation = cancellation
    }

    func recognizeText(in image: CGImage) async throws -> String {
        try await recognizeLines(in: image).map(\.text).joined(separator: "\n")
    }

    func recognizeLines(in image: CGImage) async throws -> [OCRLine] {
        if cancellation { throw CancellationError() }
        throw RedactionRecognitionError.failed
    }
}

private func imageWithPersonalMetadata() throws -> (CGImage, [CFString: Any]) {
    let image = try TestImage.solid(width: 20, height: 10, color: .white)
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        data,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else { throw SmartRedactionError.encodingFailed }
    let personal: [CFString: Any] = [
        kCGImagePropertyPNGDictionary: [
            kCGImagePropertyPNGAuthor: "Private author",
            kCGImagePropertyPNGComment: "Private comment",
            kCGImagePropertyPNGDescription: "Private description",
        ] as [CFString: Any]
    ]
    CGImageDestinationAddImage(destination, image, personal as CFDictionary)
    guard CGImageDestinationFinalize(destination),
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
            as? [CFString: Any] else {
        throw SmartRedactionError.encodingFailed
    }
    return (decoded, properties)
}
