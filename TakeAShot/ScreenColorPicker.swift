import AppKit

enum PickerColorFormat: String, CaseIterable, Sendable {
    case hex = "HEX"
    case rgb = "RGB"
    case hsl = "HSL"

    func string(for color: NSColor) throws -> String {
        guard let srgb = color.usingColorSpace(.sRGB) else {
            throw ColorPickerError.unsupportedColor
        }

        // Use the same 8-bit sRGB sample for all three representations.
        func channel(_ component: CGFloat) throws -> Int {
            guard component.isFinite else { throw ColorPickerError.unsupportedColor }
            return Int((min(1, max(0, component)) * 255).rounded())
        }
        let red = try channel(srgb.redComponent)
        let green = try channel(srgb.greenComponent)
        let blue = try channel(srgb.blueComponent)
        switch self {
        case .hex:
            return String(format: "#%02X%02X%02X", red, green, blue)
        case .rgb:
            return "rgb(\(red), \(green), \(blue))"
        case .hsl:
            return Self.hslString(red: Double(red), green: Double(green), blue: Double(blue))
        }
    }

    private static func hslString(red: Double, green: Double, blue: Double) -> String {
        let high = max(red, green, blue)
        let low = min(red, green, blue)
        let range = high - low
        let sum = high + low
        let lightness = sum / (2 * 255)
        var hue = 0.0
        var saturation = 0.0
        if range > 0 {
            saturation = range / min(sum, 2 * 255 - sum)
            if high == red {
                hue = (green - blue) / range
            } else if high == green {
                hue = (blue - red) / range + 2
            } else {
                hue = (red - green) / range + 4
            }
            if hue < 0 { hue += 6 }
            hue *= 60
        }

        // CSS requires a decimal point even when the user's locale uses a comma.
        let style = FloatingPointFormatStyle<Double>.number
            .locale(Locale(identifier: "en_US_POSIX"))
            .precision(.fractionLength(0...2))
        return "hsl(\(hue.formatted(style)), \((saturation * 100).formatted(style))%, \((lightness * 100).formatted(style))%)"
    }
}

@MainActor
enum ScreenColorPicker {
    static func run(format: PickerColorFormat) async throws -> String? {
        let color = await NSColorSampler().sample()
        try Task.checkCancellation()
        return try copy(color, format: format) { value in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            return pasteboard.setString(value, forType: .string)
        }
    }

    static func copy(_ color: NSColor?, format: PickerColorFormat, write: (String) -> Bool) throws -> String? {
        guard let color else { return nil }
        let value = try format.string(for: color)
        guard write(value) else { throw ColorPickerError.pasteboardUnavailable }
        return value
    }
}

private enum ColorPickerError: LocalizedError {
    case unsupportedColor
    case pasteboardUnavailable

    var errorDescription: String? {
        switch self {
        case .unsupportedColor: "The selected color could not be converted to sRGB."
        case .pasteboardUnavailable: "The selected color could not be copied to the clipboard."
        }
    }
}
