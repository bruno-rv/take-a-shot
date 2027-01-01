import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

enum SmartRedactionKind: String, Codable, CaseIterable, Sendable {
    case email
    case phone
    case creditCard
    case bankAccount
    case token
    case password
    case face
    case manual

    var displayName: String {
        switch self {
        case .email: "Email"
        case .phone: "Phone number"
        case .creditCard: "Credit card"
        case .bankAccount: "Bank account"
        case .token: "Token or API key"
        case .password: "Password or secret"
        case .face: "Face"
        case .manual: "Manual area"
        }
    }
}

struct SmartRedactionSuggestion: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: SmartRedactionKind
    let bounds: NormalizedRect
    let label: String
    let maskedPreview: String
    let confidence: Float?

    init(
        id: UUID = UUID(),
        kind: SmartRedactionKind,
        bounds: NormalizedRect,
        label: String? = nil,
        maskedPreview: String? = nil,
        confidence: Float? = nil
    ) {
        self.id = id
        self.kind = kind
        self.bounds = bounds
        self.label = label ?? kind.displayName
        self.maskedPreview = maskedPreview ?? "Sensitive content hidden"
        self.confidence = confidence
    }
}

struct SmartRedactionSelection: Sendable {
    var selectedSuggestionIDs: Set<UUID>
    var manualRects: [NormalizedRect]

    init(
        selectedSuggestionIDs: Set<UUID> = [],
        manualRects: [NormalizedRect] = []
    ) {
        self.selectedSuggestionIDs = selectedSuggestionIDs
        self.manualRects = manualRects
    }
}

struct SmartRedactionAnalysis: Sendable {
    let suggestions: [SmartRedactionSuggestion]
    fileprivate let ocrLines: [OCRLine]
    let automaticDetectionWarning: String?

    init(
        suggestions: [SmartRedactionSuggestion],
        ocrLines: [OCRLine] = [],
        automaticDetectionWarning: String? = nil
    ) {
        self.suggestions = suggestions
        self.ocrLines = ocrLines
        self.automaticDetectionWarning = automaticDetectionWarning
    }
}

struct SmartRedactionOutput: @unchecked Sendable {
    let image: CGImage
    let appliedRects: [NormalizedRect]
    let protectedOCRLines: [OCRLine]
    let protectedOCRText: String
}

enum SmartRedactionError: Error, Equatable, LocalizedError, Sendable {
    case invalidImage
    case noRedactionsSelected
    case contextCreation
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .invalidImage: "The source image is invalid."
        case .noRedactionsSelected: "Select a suggestion or draw a manual area first."
        case .contextCreation: "Could not create the redaction bitmap."
        case .encodingFailed: "Could not encode the clean PNG."
        }
    }
}

struct SmartRedactionEngine: Sendable {
    typealias FaceReader = @Sendable (CGImage) throws -> [NormalizedRect]

    private struct DetectionPart<Value: Sendable>: Sendable {
        let value: Value
        let warning: String?
    }

    private let ocr: any DocumentRecognizing
    private let faceReader: FaceReader

    init(
        ocr: any DocumentRecognizing = VisionOCRService(),
        faceReader: @escaping FaceReader = { image in
            try SmartRedactionEngine.detectFaces(in: image)
        }
    ) {
        self.ocr = ocr
        self.faceReader = faceReader
    }

    func analyze(_ image: CGImage) async throws -> SmartRedactionAnalysis {
        guard image.width > 0, image.height > 0 else {
            throw SmartRedactionError.invalidImage
        }
        let ocr = ocr
        let faceReader = faceReader
        return try await Task.detached(priority: .userInitiated) {
            async let ocrPart = Self.detectOCR(ocr, image: image)
            async let facePart = Self.detectFaces(faceReader, image: image)
            let ocrResult = try await ocrPart
            let faceResult = try await facePart
            try Task.checkCancellation()
            let warnings = [ocrResult.warning, faceResult.warning].compactMap { $0 }
            let warning = warnings.isEmpty
                ? nil
                : "Automatic redaction is incomplete. \(warnings.joined(separator: " ")) Manual areas remain available."
            return SmartRedactionAnalysis(
                suggestions: Self.suggestions(lines: ocrResult.value, faces: faceResult.value),
                ocrLines: ocrResult.value,
                automaticDetectionWarning: warning
            )
        }.value
    }

    private static func detectOCR(
        _ ocr: any DocumentRecognizing,
        image: CGImage
    ) async throws -> DetectionPart<[OCRLine]> {
        do {
            return DetectionPart(value: try await ocr.recognizeLines(in: image), warning: nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return DetectionPart(value: [], warning: "OCR detection failed.")
        }
    }

    private static func detectFaces(
        _ faceReader: @escaping FaceReader,
        image: CGImage
    ) async throws -> DetectionPart<[NormalizedRect]> {
        do {
            return DetectionPart(value: try faceReader(image), warning: nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return DetectionPart(value: [], warning: "Face detection failed.")
        }
    }

    func apply(
        _ selection: SmartRedactionSelection,
        to analysis: SmartRedactionAnalysis,
        source: CGImage
    ) throws -> SmartRedactionOutput {
        guard source.width > 0, source.height > 0 else {
            throw SmartRedactionError.invalidImage
        }

        // The rasterizer and review preview share the same normalized, merged, pixel-aligned
        // areas. This keeps the visible promise identical to the exported image.
        let pixelAlignedRects = Self.finalRedactionRects(
            selection,
            suggestions: analysis.suggestions,
            width: source.width,
            height: source.height
        )
        guard !pixelAlignedRects.isEmpty else { throw SmartRedactionError.noRedactionsSelected }
        let image = try Self.rasterize(source, rects: pixelAlignedRects)
        let protectedLines = analysis.ocrLines.filter { line in
            !pixelAlignedRects.contains { Self.intersects($0, line.bounds) }
        }
        return SmartRedactionOutput(
            image: image,
            appliedRects: pixelAlignedRects,
            protectedOCRLines: protectedLines,
            protectedOCRText: protectedLines.map(\.text).joined(separator: "\n")
        )
    }

    /// Returns the exact areas used by both the review overlay and the rasterizer.
    /// This performs geometry only; it never touches image pixels.
    static func finalRedactionRects(
        _ selection: SmartRedactionSelection,
        suggestions: [SmartRedactionSuggestion],
        width: Int,
        height: Int
    ) -> [NormalizedRect] {
        guard width > 0, height > 0 else { return [] }
        let suggestedRects = suggestions
            .filter { selection.selectedSuggestionIDs.contains($0.id) }
            .map(\.bounds)
        return normalizedRects(suggestedRects + selection.manualRects).map {
            pixelAligned($0, width: width, height: height)
        }
    }

    static func pngData(for image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw SmartRedactionError.encodingFailed
        }
        // A newly rasterized CGImage has no source metadata. Passing an empty property
        // dictionary prevents personal metadata from being supplied; ImageIO may still
        // emit the technical EXIF fields needed to describe color space and dimensions.
        CGImageDestinationAddImage(destination, image, [:] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw SmartRedactionError.encodingFailed
        }
        return data as Data
    }

    static func normalizedRect(
        from rect: CGRect,
        in imageRect: CGRect
    ) -> NormalizedRect? {
        guard imageRect.width > 0, imageRect.height > 0 else { return nil }
        let clipped = rect.intersection(imageRect)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return nil }
        return NormalizedRect(
            x: (clipped.minX - imageRect.minX) / imageRect.width,
            y: (clipped.minY - imageRect.minY) / imageRect.height,
            width: clipped.width / imageRect.width,
            height: clipped.height / imageRect.height
        )
    }

    static func imageRect(for imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              container.width > 0, container.height > 0 else { return .zero }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: (container.width - size.width) / 2,
            y: (container.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    private static func suggestions(
        lines: [OCRLine],
        faces: [NormalizedRect]
    ) -> [SmartRedactionSuggestion] {
        var result: [SmartRedactionSuggestion] = []
        for line in lines {
            for match in SensitiveMatch.matches(in: line.text) {
                guard let bounds = lineBounds(line, for: match.range) else { continue }
                result.append(SmartRedactionSuggestion(
                    kind: match.kind,
                    bounds: bounds,
                    maskedPreview: match.kind.hiddenPreview,
                    confidence: line.confidence
                ))
            }
        }
        result += faces.compactMap { rect in
            let expanded = expandFace(rect)
            guard expanded.width > 0, expanded.height > 0 else { return nil }
            return SmartRedactionSuggestion(
                kind: .face,
                bounds: expanded,
                maskedPreview: "Face hidden",
                confidence: 0.95
            )
        }
        // OCR suggestions cover their complete line, so different sensitive values on one
        // line intentionally share bounds. Keep distinct kinds selectable and only deduplicate
        // identical kind/bounds pairs. Applied rectangles are merged separately below.
        return result.reduce(into: []) { unique, candidate in
            guard !unique.contains(where: {
                $0.kind == candidate.kind && $0.bounds == candidate.bounds
            }) else { return }
            unique.append(candidate)
        }
    }

    private static func expandFace(_ rect: NormalizedRect) -> NormalizedRect {
        let xPadding = min(0.08, rect.width * 0.2)
        let yPadding = min(0.1, rect.height * 0.25)
        return NormalizedRect(
            x: rect.x - xPadding,
            y: rect.y - yPadding,
            width: rect.width + xPadding * 2,
            height: rect.height + yPadding * 2
        )
    }

    private static func lineBounds(
        _ line: OCRLine,
        for range: NSRange
    ) -> NormalizedRect? {
        let length = max(1, NSString(string: line.text).length)
        guard range.location != NSNotFound, range.length > 0 else { return nil }
        let start = min(length, max(0, range.location))
        let end = min(length, max(start, range.location + range.length))
        guard end > start else { return nil }
        // Vision's line box is the reliable geometry. Character-count interpolation can
        // miss secrets in proportional fonts, kerning gaps, or OCR strings with spaces.
        // Mask the whole line and add a small, line-height-derived safety margin instead.
        let horizontalMargin = line.bounds.height * 0.75
        let verticalMargin = line.bounds.height * 0.2
        return NormalizedRect(
            x: line.bounds.x - horizontalMargin,
            y: line.bounds.y - verticalMargin,
            width: line.bounds.width + horizontalMargin * 2,
            height: line.bounds.height + verticalMargin * 2
        )
    }

    private static func normalizedRects(_ rects: [NormalizedRect]) -> [NormalizedRect] {
        var result: [NormalizedRect] = []
        for rect in rects where rect.width > 0 && rect.height > 0 {
            var merged = rect
            while let index = result.firstIndex(where: { intersects($0, merged) }) {
                merged = union(result.remove(at: index), merged)
            }
            result.append(merged)
        }
        return result
    }

    private static func union(_ lhs: NormalizedRect, _ rhs: NormalizedRect) -> NormalizedRect {
        let left = min(lhs.x, rhs.x)
        let top = min(lhs.y, rhs.y)
        let right = max(lhs.x + lhs.width, rhs.x + rhs.width)
        let bottom = max(lhs.y + lhs.height, rhs.y + rhs.height)
        return NormalizedRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    private static func pixelAligned(
        _ rect: NormalizedRect,
        width: Int,
        height: Int
    ) -> NormalizedRect {
        let pixelWidth = CGFloat(max(1, width))
        let pixelHeight = CGFloat(max(1, height))
        let x = floor(rect.x * pixelWidth) / pixelWidth
        let y = floor(rect.y * pixelHeight) / pixelHeight
        let maxX = ceil((rect.x + rect.width) * pixelWidth) / pixelWidth
        let maxY = ceil((rect.y + rect.height) * pixelHeight) / pixelHeight
        return NormalizedRect(
            x: x,
            y: y,
            width: maxX - x,
            height: maxY - y
        )
    }

    private static func intersects(_ lhs: NormalizedRect, _ rhs: NormalizedRect) -> Bool {
        let left = max(lhs.x, rhs.x)
        let top = max(lhs.y, rhs.y)
        let right = min(lhs.x + lhs.width, rhs.x + rhs.width)
        let bottom = min(lhs.y + lhs.height, rhs.y + rhs.height)
        return right > left && bottom > top
    }

    private static func rasterize(
        _ source: CGImage,
        rects: [NormalizedRect]
    ) throws -> CGImage {
        let width = source.width
        let height = source.height
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            throw SmartRedactionError.contextCreation
        }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(source, in: bounds)
        // Redaction edges must not be antialiased: a partially blended edge could leave
        // a recoverable sliver of the underlying glyph visible.
        context.setShouldAntialias(false)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        for rect in rects {
            let pixelRect = CGRect(
                x: rect.x * CGFloat(width),
                y: (1 - rect.y - rect.height) * CGFloat(height),
                width: rect.width * CGFloat(width),
                height: rect.height * CGFloat(height)
            ).intersection(bounds).integral.intersection(bounds)
            guard !pixelRect.isNull, pixelRect.width > 0, pixelRect.height > 0 else { continue }
            context.fill(pixelRect)
        }
        guard let image = context.makeImage() else { throw SmartRedactionError.contextCreation }
        return image
    }

    private static func detectFaces(in image: CGImage) throws -> [NormalizedRect] {
        let request = VNDetectFaceRectanglesRequest()
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).map { observation in
            let box = observation.boundingBox
            return NormalizedRect(
                x: box.minX,
                y: 1 - box.maxY,
                width: box.width,
                height: box.height
            )
        }
    }
}

private struct SensitiveMatch {
    let kind: SmartRedactionKind
    let range: NSRange

    static func matches(in text: String) -> [SensitiveMatch] {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var candidates: [SensitiveMatch] = []

        append(
            pattern: #"(?i)\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b"#,
            kind: .email,
            to: &candidates,
            text: text,
            range: fullRange
        )
        append(
            pattern: #"(?i)\b[A-Z]{2}\d{2}(?:[ ]?[A-Z0-9]){11,30}\b"#,
            kind: .bankAccount,
            to: &candidates,
            text: text,
            range: fullRange,
            where: { isValidIBAN(nsText.substring(with: $0)) }
        )
        append(
            pattern: #"(?<!\d)(?:\d[ -]*?){13,19}(?!\d)"#,
            kind: .creditCard,
            to: &candidates,
            text: text,
            range: fullRange,
            where: { isValidCard(nsText.substring(with: $0)) }
        )
        append(
            pattern: #"(?<!\w)\+?\d[\d\s().-]{6,}\d(?!\w)"#,
            kind: .phone,
            to: &candidates,
            text: text,
            range: fullRange,
            where: { nsText.substring(with: $0).filter(\.isNumber).count >= 8 }
        )
        append(
            pattern: #"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"#,
            kind: .token,
            to: &candidates,
            text: text,
            range: fullRange
        )
        append(
            pattern: #"\b(?:sk|pk|ghp|gho|glpat|xox[baprs]-)[A-Za-z0-9_-]{10,}\b"#,
            kind: .token,
            to: &candidates,
            text: text,
            range: fullRange
        )
        append(
            pattern: #"(?i)\b(?:api[_ -]?key|access[_ -]?token|bearer)\s*[:=]\s*([A-Za-z0-9._~+\/=\-]{16,})"#,
            kind: .token,
            to: &candidates,
            text: text,
            range: fullRange,
            captureGroup: 1
        )
        append(
            pattern: #"(?i)\b(?:password|passwd|passcode|pwd|secret|senha|palavra[- ]?passe)\s*[:=]\s*(\S(?:[^\r\n]*\S)?)"#,
            kind: .password,
            to: &candidates,
            text: text,
            range: fullRange,
            captureGroup: 1
        )

        return candidates
            .sorted {
                if $0.range.location != $1.range.location {
                    return $0.range.location < $1.range.location
                }
                if $0.kind.priority != $1.kind.priority {
                    return $0.kind.priority > $1.kind.priority
                }
                return $0.range.length > $1.range.length
            }
            .reduce(into: []) { result, candidate in
                guard !result.contains(where: { overlaps($0.range, candidate.range) }) else { return }
                result.append(candidate)
            }
    }

    private static func append(
        pattern: String,
        kind: SmartRedactionKind,
        to candidates: inout [SensitiveMatch],
        text: String,
        range: NSRange,
        captureGroup: Int = 0,
        where predicate: (NSRange) -> Bool = { _ in true }
    ) {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return }
        expression.enumerateMatches(in: text, options: [], range: range) { result, _, _ in
            guard let result else { return }
            let matchRange = result.range(at: captureGroup)
            guard matchRange.location != NSNotFound, matchRange.length > 0,
                  predicate(matchRange) else { return }
            candidates.append(SensitiveMatch(kind: kind, range: matchRange))
        }
    }

    private static func overlaps(_ lhs: NSRange, _ rhs: NSRange) -> Bool {
        NSIntersectionRange(lhs, rhs).length > 0
    }

    private static func isValidCard(_ value: String) -> Bool {
        let digits = value.filter(\.isNumber)
        guard (13...19).contains(digits.count) else { return false }
        var sum = 0
        var shouldDouble = false
        for scalar in digits.unicodeScalars.reversed() {
            guard let digit = Int(String(scalar)) else { return false }
            var value = digit
            if shouldDouble {
                value *= 2
                if value > 9 { value -= 9 }
            }
            sum += value
            shouldDouble.toggle()
        }
        return sum % 10 == 0
    }

    private static func isValidIBAN(_ value: String) -> Bool {
        let normalized = value.filter { !$0.isWhitespace }.uppercased()
        guard (15...34).contains(normalized.count), normalized.count >= 4 else { return false }
        let rearranged = String(normalized.dropFirst(4)) + String(normalized.prefix(4))
        var remainder = 0
        for scalar in rearranged.unicodeScalars {
            let digits: [Int]
            switch scalar.value {
            case 48...57: digits = [Int(scalar.value - 48)]
            case 65...90:
                let number = Int(scalar.value - 55)
                digits = [number / 10, number % 10]
            default: return false
            }
            for digit in digits { remainder = (remainder * 10 + digit) % 97 }
        }
        return remainder == 1
    }
}

private extension SmartRedactionKind {
    var priority: Int {
        switch self {
        case .bankAccount, .creditCard, .password, .token: 4
        case .email, .phone: 3
        case .face: 2
        case .manual: 1
        }
    }

    var hiddenPreview: String {
        switch self {
        case .email: "Email hidden"
        case .phone: "Phone number hidden"
        case .creditCard: "Credit card hidden"
        case .bankAccount: "Bank account hidden"
        case .token: "Token hidden"
        case .password: "Password hidden"
        case .face: "Face hidden"
        case .manual: "Area hidden"
        }
    }
}
