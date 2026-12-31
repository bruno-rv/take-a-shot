import AppKit
import Carbon
import XCTest
@testable import TakeAShot

final class TextSniperTests: XCTestCase {
    private struct OCR: OCRRecognizing {
        let recognize: @Sendable (CGImage) throws -> String

        func recognizeText(in image: CGImage) async throws -> String {
            try recognize(image)
        }
    }

    @MainActor
    func testCopiesRecognizedTextOnceAndPreservesLineBreaksAndIndentation() async throws {
        let image = try TestImage.solid(width: 2100, height: 24, color: .white)
        let text = "Olá, Bruno\n    SELECT * FROM vendas"
        var copies: [String] = []
        let result = try await TextSniper.run(
            selectImage: { image },
            ocr: OCR { input in
                XCTAssertEqual(input.width, 2100)
                return text
            },
            copy: { copies.append($0) }
        )

        XCTAssertEqual(result, text)
        XCTAssertEqual(copies, [text])
    }

    @MainActor
    func testNoSelectionSkipsOCRAndClipboard() async throws {
        let result = try await TextSniper.run(
            selectImage: { nil },
            ocr: OCR { _ in
                XCTFail("Cancelled selection reached OCR")
                return ""
            },
            copy: { _ in XCTFail("Cancelled selection reached the clipboard") }
        )
        XCTAssertNil(result)
    }

    @MainActor
    func testRecognitionFailureReachesCallerAndPreservesClipboard() async throws {
        let image = try TestImage.solid(width: 80, height: 20, color: .white)
        let failure = NSError(domain: "com.apple.Vision", code: 8)
        do {
            _ = try await TextSniper.run(
                selectImage: { image },
                ocr: OCR { _ in throw failure },
                copy: { _ in XCTFail("Recognition failed, so the clipboard must stay untouched") }
            )
            XCTFail("Expected OCR error")
        } catch {
            XCTAssertEqual(error as NSError, failure)
        }
    }

    @MainActor
    func testNoTextLeavesClipboardUntouched() async throws {
        let image = try TestImage.solid(width: 80, height: 20, color: .white)
        do {
            _ = try await TextSniper.run(
                selectImage: { image },
                ocr: OCR { _ in " \n\t" },
                copy: { _ in XCTFail("Blank OCR output must not overwrite the clipboard") }
            )
            XCTFail("Expected an error for an empty result")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("No text detected"))
        }
    }

    @MainActor
    func testCancellationDuringRecognitionDiscardsResult() async throws {
        let image = try TestImage.solid(width: 80, height: 20, color: .white)
        let task = Task {
            try await TextSniper.run(
                selectImage: { image },
                ocr: OCR { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return "stale"
                },
                copy: { _ in XCTFail("A cancelled operation overwrote the clipboard") }
            )
        }
        let result = try await task.value
        XCTAssertNil(result)
    }

    @MainActor
    func testClipboardFailureIsReportedInsteadOfReturningRecognizedText() async throws {
        let image = try TestImage.solid(width: 80, height: 20, color: .white)
        let failure = CaptureError.captureFailed("Clipboard unavailable")
        do {
            _ = try await TextSniper.run(
                selectImage: { image },
                ocr: OCR { _ in "result" },
                copy: { _ in throw failure }
            )
            XCTFail("Expected clipboard error")
        } catch {
            XCTAssertEqual(error as? CaptureError, failure)
        }
    }

    @MainActor
    func testDragCopiesOnlySelectedRetinaPixelsOnReleaseWithoutToolbar() throws {
        let display = DisplayGeometry(id: 7, frame: CGRect(x: -160, y: 80, width: 160, height: 90), scale: 2)
        let image = try TestImage.verticalSplit(width: 320, height: 180, leftColor: .black, rightColor: .white)
        let view = SelectionOverlayView(
            frame: CGRect(origin: .zero, size: display.frame.size),
            display: display, snapshot: image, mode: .textSniper
        )
        var selected: CGImage?
        view.onSelection = { selection, payload, snapshot in
            XCTAssertTrue(payload.items.isEmpty)
            selected = snapshot.flatMap { selection.crop(snapshot: $0) }
        }
        view.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 90, y: 10)))
        view.mouseDragged(with: try mouse(.leftMouseDragged, at: CGPoint(x: 130, y: 40)))
        XCTAssertNil(selected)
        view.mouseUp(with: try mouse(.leftMouseUp, at: CGPoint(x: 130, y: 40)))

        let crop = try XCTUnwrap(selected)
        XCTAssertEqual(crop.width, 80)
        XCTAssertEqual(crop.height, 60)
        XCTAssertGreaterThan(try TestImage.pixelColor(in: crop, x: 0, y: 0).redComponent, 0.99)
        XCTAssertFalse(view.isQuickAnnotationToolbarVisible)
    }

    @MainActor
    func testEscapeDuringDragCancelsAndReturnOnlyCopiesFullScreenWhenIdle() throws {
        let display = DisplayGeometry(id: 7, frame: CGRect(x: 0, y: 0, width: 160, height: 90), scale: 1)
        let view = SelectionOverlayView(
            frame: display.frame, display: display, snapshot: nil, mode: .textSniper
        )
        var fullScreens = 0
        var cancellations = 0
        view.onFullScreen = { fullScreens += 1 }
        view.onCancel = { cancellations += 1 }

        view.keyDown(with: try key(kVK_Return))
        XCTAssertEqual(fullScreens, 1)
        view.mouseDown(with: try mouse(.leftMouseDown, at: CGPoint(x: 20, y: 20)))
        view.keyDown(with: try key(kVK_Return))
        view.keyDown(with: try key(kVK_Escape))
        XCTAssertEqual(fullScreens, 1)
        XCTAssertEqual(cancellations, 1)
    }

    private func mouse(_ type: NSEvent.EventType, at location: CGPoint) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: location, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    private func key(_ keyCode: Int) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
            keyCode: UInt16(keyCode)
        ))
    }
}
