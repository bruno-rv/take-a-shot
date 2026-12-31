import AppKit
import XCTest
@testable import TakeAShot

final class ScreenColorPickerTests: XCTestCase {
    func testHexPadsEachByteAndRGBRoundsToNearestByte() throws {
        let color = NSColor(srgbRed: 0, green: 10 / 255, blue: 0.5, alpha: 1)
        XCTAssertEqual(try PickerColorFormat.hex.string(for: color), "#000A80")
        XCTAssertEqual(try PickerColorFormat.rgb.string(for: color), "rgb(0, 10, 128)")
    }

    func testHSLHueSectorsAndWraparound() throws {
        for (color, hue) in [
            (sample(255, 0, 0), "0"),
            (sample(255, 255, 0), "60"),
            (sample(0, 255, 0), "120"),
            (sample(0, 255, 255), "180"),
            (sample(0, 0, 255), "240"),
            (sample(255, 0, 255), "300"),
            (sample(255, 0, 1), "359.76")
        ] {
            XCTAssertEqual(try PickerColorFormat.hsl.string(for: color), "hsl(\(hue), 100%, 50%)")
        }
    }

    func testHSLAchromaticColorsHaveZeroHueAndSaturation() throws {
        XCTAssertEqual(try PickerColorFormat.hsl.string(for: .black), "hsl(0, 0%, 0%)")
        XCTAssertEqual(try PickerColorFormat.hsl.string(for: .white), "hsl(0, 0%, 100%)")
        XCTAssertEqual(try PickerColorFormat.hsl.string(for: sample(128, 128, 128)), "hsl(0, 0%, 50.2%)")
    }

    func testHSLPreservesDarkAndLightShadesWithCSSDecimalPoints() throws {
        XCTAssertEqual(try PickerColorFormat.hsl.string(for: sample(18, 52, 86)), "hsl(210, 65.38%, 20.39%)")
        XCTAssertEqual(try PickerColorFormat.hsl.string(for: sample(171, 205, 239)), "hsl(210, 68%, 80.39%)")
        XCTAssertEqual(try PickerColorFormat.hsl.string(for: sample(1, 0, 0)), "hsl(0, 100%, 0.2%)")
        XCTAssertEqual(try PickerColorFormat.hsl.string(for: sample(255, 254, 254)), "hsl(0, 100%, 99.8%)")
    }

    @MainActor
    func testSelectionCopiesRequestedFormatAndCancellationPreservesClipboard() throws {
        let color = sample(18, 52, 86)
        for format in PickerColorFormat.allCases {
            var writes: [String] = []
            let write: (String) -> Bool = {
                writes.append($0)
                return true
            }
            let result = try ScreenColorPicker.copy(color, format: format, write: write)
            let expected = try format.string(for: color)
            XCTAssertEqual(result, expected)
            XCTAssertNil(try ScreenColorPicker.copy(nil, format: format, write: write))
            XCTAssertEqual(writes, [expected])
        }
    }

    @MainActor
    func testFailedClipboardWriteIsReported() {
        XCTAssertThrowsError(try ScreenColorPicker.copy(.white, format: .hex) { _ in false })
    }

    private func sample(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> NSColor {
        NSColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: 1)
    }
}
