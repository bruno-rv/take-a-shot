import AppKit
import XCTest
@testable import TakeAShot

final class DocumentRecognitionTests: XCTestCase {
    private static func line(
        _ text: String, x: Double, y: Double, width: Double = 0.15,
        height: Double = 0.04, confidence: Float = 0.9
    ) -> OCRLine {
        OCRLine(
            text: text,
            bounds: NormalizedRect(x: x, y: y, width: width, height: height),
            confidence: confidence
        )
    }

    func testSmallImageUsesOneTileAndLargeImageCoversBothAxesWithOverlap() {
        XCTAssertEqual(
            VisionOCRService.tiles(width: 200, height: 100),
            [CGRect(x: 0, y: 0, width: 200, height: 100)]
        )
        let tiles = VisionOCRService.tiles(width: 3500, height: 3000)
        let expected = [
            CGRect(x: 0, y: 0, width: 3072, height: 2048),
            CGRect(x: 2816, y: 0, width: 684, height: 2048),
            CGRect(x: 0, y: 1792, width: 3072, height: 1208),
            CGRect(x: 2816, y: 1792, width: 684, height: 1208)
        ]
        XCTAssertEqual(tiles.count, expected.count)
        for tile in expected { XCTAssertTrue(tiles.contains(tile)) }
    }

    func testMergeDeduplicatesOverlappingObservationsButKeepsRepeatedValuesInOtherCells() {
        let lines = VisionOCRService.merge([
            Self.line("42", x: 0.1, y: 0.6),
            Self.line("42", x: 0.6, y: 0.1),
            Self.line("42", x: 0.101, y: 0.101, confidence: 0.6),
            Self.line("42", x: 0.1, y: 0.1)
        ])
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines.map(\.text), ["42", "42", "42"])
        XCTAssertEqual(lines.map { $0.bounds.x > 0.5 }, [false, true, false])
        XCTAssertEqual(lines.map { $0.bounds.y > 0.5 }, [false, false, true])
        XCTAssertEqual(lines.first?.confidence, 0.9)
    }

    func testMergedObservationPrefersCompleteLineOverHigherConfidenceFragment() {
        let complete = Self.line("Order number", x: 0.2, y: 0.25, width: 0.4, confidence: 0.8)
        let clipped = Self.line("NUMBER", x: 0.4, y: 0.249, width: 0.2, confidence: 0.99)
        XCTAssertEqual(VisionOCRService.merge([clipped, complete]), [complete])
    }

    func testRecognizeTextUsesTopToBottomThenLeftToRightOrder() async throws {
        let image = try TestImage.solid(width: 160, height: 80, color: .white)
        let service = VisionOCRService(readTile: { _ in
            [
                Self.line("bottom", x: 0.1, y: 0.8),
                Self.line("right", x: 0.65, y: 0.1),
                Self.line("left", x: 0.05, y: 0.105),
                Self.line("  ", x: 0.2, y: 0.6)
            ]
        })
        let text = try await service.recognizeText(in: image)
        XCTAssertEqual(text, "left\nright\nbottom")
    }

    func testOverlappingVerticalTilesProjectToOneGlobalLineAndPreserveLastTileHeight() async throws {
        let image = try TestImage.solid(width: 40, height: 3000, color: .white)
        let service = VisionOCRService(readTile: { tile in
            if tile.height == 2048 {
                return [Self.line("shared", x: 0.1, y: 1900.0 / 2048, height: 24.0 / 2048)]
            }
            return [
                Self.line("last", x: 0.2, y: 0.5, height: 0.1),
                Self.line("shared", x: 0.1, y: 108.0 / 1208, height: 24.0 / 1208)
            ]
        })
        let lines = try await service.recognizeLines(in: image)
        XCTAssertEqual(lines.map(\.text), ["shared", "last"])
        let first = try XCTUnwrap(lines.first)
        XCTAssertEqual(first.bounds.y, 1900.0 / 3000, accuracy: 0.00001)
        XCTAssertEqual(first.bounds.height, 24.0 / 3000, accuracy: 0.00001)
        let last = try XCTUnwrap(lines.last)
        XCTAssertEqual(last.bounds.y, (1792.0 + 604) / 3000, accuracy: 0.00001)
        XCTAssertEqual(last.bounds.height, 120.8 / 3000, accuracy: 0.00001)
    }

    func testHorizontalProjectionUsesOffsetAndActualCroppedTileWidth() async throws {
        let image = try TestImage.solid(width: 3500, height: 30, color: .white)
        let service = VisionOCRService(readTile: { tile in
            tile.width == 684 ? [Self.line("rightmost", x: 0.5, y: 0.25, width: 0.25)] : []
        })
        let lines = try await service.recognizeLines(in: image)
        let line = try XCTUnwrap(lines.first)
        XCTAssertEqual(line.bounds.x, (2816.0 + 342) / 3500, accuracy: 0.00001)
        XCTAssertEqual(line.bounds.width, 171.0 / 3500, accuracy: 0.00001)
        XCTAssertEqual(line.bounds.y, 0.25, accuracy: 0.00001)
        XCTAssertEqual(line.confidence, 0.9, accuracy: 0.00001)
    }

    func testTileFailureNeverReturnsPartialText() async throws {
        let image = try TestImage.solid(width: 40, height: 3000, color: .white)
        let service = VisionOCRService(readTile: { tile in
            if tile.height == 1208 { throw CocoaError(.fileReadCorruptFile) }
            return [Self.line("partial", x: 0.1, y: 0.1)]
        })
        do {
            _ = try await service.recognizeText(in: image)
            XCTFail("Expected tile recognition failure")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile)
        }
    }

    func testCancelledRequestDoesNotStartRecognizingTiles() async throws {
        let image = try TestImage.solid(width: 40, height: 200, color: .white)
        let service = VisionOCRService(readTile: { _ in
            XCTFail("A cancelled request should skip the expensive recognition work")
            return []
        })
        let operation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.recognizeLines(in: image)
        }
        do {
            _ = try await operation.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
