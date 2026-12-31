import AppKit
import XCTest
@testable import TakeAShot

final class ScreenshotComposerTests: XCTestCase {
    private struct EmptyOCR: OCRRecognizing {
        func recognizeText(in image: CGImage) async throws -> String { "" }
    }

    @MainActor
    func testCompositionUsesCurrentCropsAndAnnotationsAndSavesAnIndependentCapture() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = CaptureLibraryStore(rootURL: directory, ocr: EmptyOCR())
        let original = try TestImage.solid(width: 8, height: 4, color: .white)
        let size = PixelSize(width: 8, height: 4)
        let first = CapturedImage(
            id: UUID(), kind: .area, title: "First", createdAt: .now, image: original, pixelSize: size
        )
        let second = CapturedImage(
            id: UUID(), kind: .window, title: "Second", createdAt: .now, image: original, pixelSize: size
        )
        let rightHalf = NormalizedRect(x: 0.5, y: 0, width: 0.5, height: 1)
        let document = AnnotationDocument(
            captureID: first.id,
            items: [.highlight(.init(id: UUID(), rect: rightHalf, color: .red, amount: 1))],
            cropRect: rightHalf
        )
        _ = try await library.persist(image: first, annotations: document)
        _ = try await library.persist(image: second)
        let state = AppState(
            library: library, recording: RecordingEngine(), exporter: LiveAppCaptureExporter(),
            captureAction: { _, _, _ in }, cancelCaptureAction: {}, recordingTargetPicker: { nil }
        )
        let ids = [first.id, second.id]
        let plan = try ScreenshotComposition(
            sizes: [.init(width: 4, height: 4), size], layout: .horizontal, spacing: 2
        )
        let output = try await plan.render { index in try await state.imageForComposition(ids[index]) }
        try await state.saveComposition(output)
        let created = try XCTUnwrap(state.activeCapture)
        XCTAssertEqual(created.kind, .composition)
        XCTAssertEqual(created.pixelSize, PixelSize(width: 14, height: 4))
        XCTAssertFalse(ids.contains(created.id))
        XCTAssertEqual(state.annotationHistory, AnnotationDocument(captureID: created.id))

        let reopened = CaptureLibraryStore(rootURL: directory, ocr: EmptyOCR())
        let records = try await reopened.load()
        XCTAssertEqual(Set(records.map(\.id)), Set(ids + [created.id]))
        let saved = try await reopened.loadCapture(id: created.id)
        let highlighted = try TestImage.pixelColor(in: saved.image, x: 2, y: 2)
        XCTAssertGreaterThan(highlighted.redComponent, 0.8)
        XCTAssertLessThan(highlighted.greenComponent, 0.3)
        XCTAssertLessThan(highlighted.blueComponent, 0.3)
        XCTAssertEqual(try TestImage.pixelColor(in: saved.image, x: 5, y: 2).alphaComponent, 0)
        XCTAssertGreaterThan(try TestImage.pixelColor(in: saved.image, x: 9, y: 2).greenComponent, 0.9)
        let unchanged = try await reopened.loadCapture(id: first.id)
        let unchangedDocument = try await reopened.loadAnnotations(for: first.id)
        XCTAssertEqual(unchanged.image.width, 8)
        XCTAssertGreaterThan(try TestImage.pixelColor(in: unchanged.image, x: 6, y: 2).greenComponent, 0.9)
        XCTAssertEqual(unchangedDocument, document)
    }

    func testHorizontalLayoutCentersNativeImagesWithNoOuterMargin() throws {
        let plan = try ScreenshotComposition(
            sizes: [.init(width: 8, height: 6), .init(width: 4, height: 2)],
            layout: .horizontal, spacing: 3
        )
        XCTAssertEqual(plan.size, PixelSize(width: 15, height: 6))
        XCTAssertEqual(plan.frames, [
            CGRect(x: 0, y: 0, width: 8, height: 6),
            CGRect(x: 11, y: 2, width: 4, height: 2)
        ])
    }

    func testVerticalLayoutUsesSelectionOrderFromTopToBottom() async throws {
        let images = [
            try TestImage.solid(width: 4, height: 2, color: .red),
            try TestImage.solid(width: 2, height: 3, color: .blue)
        ]
        let plan = try ScreenshotComposition(
            sizes: images.map { PixelSize(width: $0.width, height: $0.height) },
            layout: .vertical, spacing: 1
        )
        let output = try await plan.render { images[$0] }
        XCTAssertEqual(output.width, 4)
        XCTAssertEqual(output.height, 6)
        XCTAssertGreaterThan(try TestImage.pixelColor(in: output, x: 1, y: 0).redComponent, 0.9)
        XCTAssertEqual(try TestImage.pixelColor(in: output, x: 1, y: 2).alphaComponent, 0)
        XCTAssertEqual(try TestImage.pixelColor(in: output, x: 0, y: 3).alphaComponent, 0)
        XCTAssertGreaterThan(try TestImage.pixelColor(in: output, x: 2, y: 5).blueComponent, 0.9)
    }

    func testGridUsesColumnWidthsAndRowHeightsAndLeavesLastSlotClear() async throws {
        let images = [
            try TestImage.solid(width: 4, height: 3, color: .red),
            try TestImage.solid(width: 2, height: 5, color: .blue),
            try TestImage.solid(width: 6, height: 2, color: .white)
        ]
        let plan = try ScreenshotComposition(
            sizes: images.map { PixelSize(width: $0.width, height: $0.height) },
            layout: .grid, spacing: 0
        )
        XCTAssertEqual(plan.size, PixelSize(width: 8, height: 7))
        XCTAssertEqual(plan.frames, [
            CGRect(x: 1, y: 1, width: 4, height: 3),
            CGRect(x: 6, y: 0, width: 2, height: 5),
            CGRect(x: 0, y: 5, width: 6, height: 2)
        ])
        let output = try await plan.render { images[$0] }
        XCTAssertGreaterThan(try TestImage.pixelColor(in: output, x: 6, y: 0).blueComponent, 0.9)
        XCTAssertGreaterThan(try TestImage.pixelColor(in: output, x: 0, y: 6).greenComponent, 0.9)
        XCTAssertEqual(try TestImage.pixelColor(in: output, x: 7, y: 6).alphaComponent, 0)
    }

    func testRejectsInvalidInputsAndOversizedCanvasBeforeAllocation() {
        let tiny = PixelSize(width: 1, height: 1)
        let huge = PixelSize(width: .max, height: .max)
        let wide = PixelSize(width: 8_192, height: 1)
        let tall = PixelSize(width: 1, height: 8_192)
        for sizes in [[], [tiny], [huge, tiny], [wide, tall],
                      [PixelSize(width: 32_768, height: 1), tiny],
                      Array(repeating: tiny, count: ScreenshotComposition.maximumImages + 1)] {
            XCTAssertThrowsError(try ScreenshotComposition(sizes: sizes, layout: .horizontal, spacing: 0))
        }
        for spacing in [-1, Int.max] {
            XCTAssertThrowsError(try ScreenshotComposition(sizes: [tiny, tiny], layout: .grid, spacing: spacing))
        }
    }

    func testChangedCropBetweenPreviewAndSaveDoesNotStretchSource() async throws {
        let plan = try ScreenshotComposition(
            sizes: [.init(width: 8, height: 6), .init(width: 4, height: 2)],
            layout: .horizontal, spacing: 3
        )
        do {
            _ = try await plan.render { _ in try TestImage.solid(width: 8, height: 6, color: .white) }
            XCTFail("Expected changed image dimensions to fail")
        } catch {
            XCTAssertEqual(error as? ScreenshotComposition.Failure, .sourceChanged)
        }
    }
}
