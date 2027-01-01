import AppKit
import CoreGraphics
import Foundation
import SwiftUI

#if canImport(FoundationModels)
import FoundationModels
#endif

/// A rendered capture is deliberately separate from `CapturedImage`: callers can pass the
/// baked output of `DetachedAnnotationRenderService`, so comparison never accidentally compares
/// an unedited source image.
struct SmartVisualCapture: @unchecked Sendable {
    let id: UUID?
    let title: String
    let image: CGImage

    init(id: UUID? = nil, title: String = "Capture", image: CGImage) {
        self.id = id
        self.title = title
        self.image = image
    }
}

typealias SmartVisualLanguage = AILanguage

extension AILanguage {
    var isPortuguese: Bool {
        switch self {
        case .portugueseBrazil, .portuguesePortugal:
            true
        default:
            false
        }
    }

}

enum SmartVisualEngine: String, Codable, Sendable {
    case visionOnly
    case visionAndFoundationModels
    case visionRulesFallback

    var displayName: String {
        switch self {
        case .visionOnly: "Vision OCR + pixel diff"
        case .visionAndFoundationModels: "Vision + on-device Foundation Models"
        case .visionRulesFallback: "Vision OCR + local rules fallback"
        }
    }
}

struct SmartVisualOCRLine: Codable, Equatable, Sendable {
    let text: String
    /// Normalized top-left coordinates, matching `AnnotationDocument`.
    let bounds: NormalizedRect
    let confidence: Float

    init(text: String, bounds: NormalizedRect, confidence: Float = 1) {
        self.text = text
        self.bounds = bounds
        self.confidence = confidence
    }
}

protocol SmartVisualOCRServicing: Sendable {
    func recognizeLines(in image: CGImage) async throws -> [SmartVisualOCRLine]
}

struct VisionSmartVisualOCRService: SmartVisualOCRServicing {
    private let service: VisionOCRService

    init(service: VisionOCRService = VisionOCRService()) {
        self.service = service
    }

    func recognizeLines(in image: CGImage) async throws -> [SmartVisualOCRLine] {
        try await service.recognizeLines(in: image).map {
            SmartVisualOCRLine(text: $0.text, bounds: $0.bounds, confidence: $0.confidence)
        }
    }
}

struct SmartVisualPixelDifference: Equatable, Sendable {
    let bounds: NormalizedRect
    let changedPixels: Int
}

enum SmartTextDifferenceKind: String, Codable, Sendable {
    case added
    case removed
    case changed
}

struct SmartTextDifference: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let kind: SmartTextDifferenceKind
    let leftText: String?
    let rightText: String?
    let leftBounds: NormalizedRect?
    let rightBounds: NormalizedRect?

    init(
        id: UUID = UUID(),
        kind: SmartTextDifferenceKind,
        leftText: String? = nil,
        rightText: String? = nil,
        leftBounds: NormalizedRect? = nil,
        rightBounds: NormalizedRect? = nil
    ) {
        self.id = id
        self.kind = kind
        self.leftText = leftText
        self.rightText = rightText
        self.leftBounds = leftBounds
        self.rightBounds = rightBounds
    }

    var summary: String {
        switch kind {
        case .added: "+ \(rightText ?? "")"
        case .removed: "− \(leftText ?? "")"
        case .changed: "\(leftText ?? "") → \(rightText ?? "")"
        }
    }
}

struct SmartVisualExplanation: Equatable, Sendable {
    let text: String
    let engine: SmartVisualEngine
    let language: SmartVisualLanguage
}

struct SmartVisualEvidence: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let kind: String
    let summary: String
}

struct SmartVisualComparison: @unchecked Sendable {
    let left: SmartVisualCapture
    let right: SmartVisualCapture
    let highlightedRightImage: CGImage
    let pixelDifferences: [SmartVisualPixelDifference]
    let textDifferences: [SmartTextDifference]
    let leftOCR: [SmartVisualOCRLine]
    let rightOCR: [SmartVisualOCRLine]
    let mismatchRatio: Double
    let explanation: SmartVisualExplanation
    let ocrUnavailable: Bool

    var hasDifferences: Bool {
        !pixelDifferences.isEmpty || !textDifferences.isEmpty
    }
}

enum SmartVisualCompareError: LocalizedError, Equatable {
    case emptyImage
    case invalidImageSize

    var errorDescription: String? {
        switch self {
        case .emptyImage: "The capture has no pixels to compare."
        case .invalidImageSize: "The capture dimensions are invalid."
        }
    }
}

struct SmartVisualCompareService: Sendable {
    let ocr: any SmartVisualOCRServicing
    let explainer: any SmartVisualExplaining

    init(
        ocr: any SmartVisualOCRServicing = VisionSmartVisualOCRService(),
        explainer: any SmartVisualExplaining = DefaultSmartVisualExplainer()
    ) {
        self.ocr = ocr
        self.explainer = explainer
    }

    /// Compares the two already-rendered images. The returned right image has red overlays for
    /// changed regions and is safe to show directly in a review sheet.
    func compare(
        left: SmartVisualCapture,
        right: SmartVisualCapture,
        language: SmartVisualLanguage? = nil,
        preferredLanguage: AILanguage = .current
    ) async throws -> SmartVisualComparison {
        guard left.image.width > 0, left.image.height > 0,
              right.image.width > 0, right.image.height > 0
        else { throw SmartVisualCompareError.emptyImage }

        async let leftOCRTask = ocr.recognizeLines(in: left.image)
        async let rightOCRTask = ocr.recognizeLines(in: right.image)
        let pixelResult = try Self.pixelDifference(left: left.image, right: right.image)
        let leftOCRResult = try? await leftOCRTask
        let rightOCRResult = try? await rightOCRTask
        let leftOCR = leftOCRResult ?? []
        let rightOCR = rightOCRResult ?? []
        let ocrUnavailable = leftOCRResult == nil || rightOCRResult == nil
        let textDifferences: [SmartTextDifference]
        if let leftOCRResult, let rightOCRResult {
            textDifferences = Self.textDifferences(left: leftOCRResult, right: rightOCRResult)
        } else {
            // A partial OCR result cannot prove additions or removals. Keep the visual diff and
            // report OCR availability separately instead of inventing textual evidence.
            textDifferences = []
        }
        let sourceText = (leftOCR + rightOCR).map(\.text).joined(separator: " ")
        let requestedLanguage = language ?? preferredLanguage
        let outputLanguage = requestedLanguage == .automatic
            ? requestedLanguage.resolved(for: sourceText)
            : requestedLanguage
        let explanation = await explainer.explain(
            pixelRegionCount: pixelResult.regions.count,
            mismatchRatio: pixelResult.ratio,
            textDifferences: textDifferences,
            language: outputLanguage
        )
        let highlighted = try Self.highlightedImage(
            right.image,
            regions: pixelResult.regions
        )
        let finalExplanation = ocrUnavailable
            ? SmartVisualExplanation(
                text: explanation.text + Self.ocrUnavailableNotice(for: outputLanguage),
                engine: explanation.engine,
                language: explanation.language
            )
            : explanation
        return SmartVisualComparison(
            left: left,
            right: right,
            highlightedRightImage: highlighted,
            pixelDifferences: pixelResult.regions,
            textDifferences: textDifferences,
            leftOCR: leftOCR,
            rightOCR: rightOCR,
            mismatchRatio: pixelResult.ratio,
            explanation: finalExplanation,
            ocrUnavailable: ocrUnavailable
        )
    }

    private static func ocrUnavailableNotice(for language: SmartVisualLanguage) -> String {
        switch language {
        case .german:
            " OCR war nicht verfügbar; der visuelle Vergleich bleibt verfügbar."
        case .spanish:
            " El OCR no estuvo disponible; la comparación visual sigue disponible."
        case .french:
            " OCR indisponible ; la comparaison visuelle reste disponible."
        case .portugueseBrazil, .portuguesePortugal:
            " O OCR não ficou disponível; a comparação visual continua válida."
        case .english, .automatic:
            " OCR was unavailable; the visual comparison remains available."
        }
    }

    private struct PixelResult {
        let regions: [SmartVisualPixelDifference]
        let ratio: Double
    }

    private static func pixelDifference(left: CGImage, right: CGImage) throws -> PixelResult {
        let sampleWidth = min(1_024, max(left.width, right.width))
        let sampleHeight = min(1_024, max(left.height, right.height))
        guard sampleWidth > 0, sampleHeight > 0 else {
            throw SmartVisualCompareError.invalidImageSize
        }
        let leftPixels = try pixels(from: left, width: sampleWidth, height: sampleHeight)
        let rightPixels = try pixels(from: right, width: sampleWidth, height: sampleHeight)
        let tileSize = 16
        let columns = (sampleWidth + tileSize - 1) / tileSize
        let rows = (sampleHeight + tileSize - 1) / tileSize
        var changed = Array(repeating: false, count: columns * rows)
        var changedPixels = Array(repeating: 0, count: columns * rows)
        var totalChanged = 0
        let totalPixels = sampleWidth * sampleHeight

        for y in 0..<sampleHeight {
            for x in 0..<sampleWidth {
                let offset = (y * sampleWidth + x) * 4
                let red = abs(Int(leftPixels[offset]) - Int(rightPixels[offset]))
                let green = abs(Int(leftPixels[offset + 1]) - Int(rightPixels[offset + 1]))
                let blue = abs(Int(leftPixels[offset + 2]) - Int(rightPixels[offset + 2]))
                let alpha = abs(Int(leftPixels[offset + 3]) - Int(rightPixels[offset + 3]))
                guard max(max(red, green), max(blue, alpha)) >= 14 else { continue }
                let tile = (y / tileSize) * columns + x / tileSize
                changedPixels[tile] += 1
                totalChanged += 1
            }
        }
        for index in changed.indices {
            let x = index % columns
            let y = index / columns
            let width = min(tileSize, sampleWidth - x * tileSize)
            let height = min(tileSize, sampleHeight - y * tileSize)
            changed[index] = changedPixels[index] >= max(2, width * height / 12)
        }

        var visited = Array(repeating: false, count: changed.count)
        var regions: [SmartVisualPixelDifference] = []
        for start in changed.indices where changed[start] && !visited[start] {
            var queue = [start]
            visited[start] = true
            var component: [Int] = []
            while let current = queue.popLast() {
                component.append(current)
                let x = current % columns
                let y = current / columns
                for neighbor in [
                    y > 0 ? current - columns : nil,
                    y + 1 < rows ? current + columns : nil,
                    x > 0 ? current - 1 : nil,
                    x + 1 < columns ? current + 1 : nil,
                ].compactMap({ $0 }) where changed[neighbor] && !visited[neighbor] {
                    visited[neighbor] = true
                    queue.append(neighbor)
                }
            }
            guard let first = component.first else { continue }
            let minX = component.map { $0 % columns }.min() ?? first % columns
            let maxX = component.map { $0 % columns }.max() ?? first % columns
            let minY = component.map { $0 / columns }.min() ?? first / columns
            let maxY = component.map { $0 / columns }.max() ?? first / columns
            let padding = 2
            let x = max(0, minX * tileSize - padding)
            let y = max(0, minY * tileSize - padding)
            let maxPixelX = min(sampleWidth, (maxX + 1) * tileSize + padding)
            let maxPixelY = min(sampleHeight, (maxY + 1) * tileSize + padding)
            regions.append(
                SmartVisualPixelDifference(
                    bounds: NormalizedRect(
                        x: Double(x) / Double(sampleWidth),
                        y: Double(y) / Double(sampleHeight),
                        width: Double(maxPixelX - x) / Double(sampleWidth),
                        height: Double(maxPixelY - y) / Double(sampleHeight)
                    ),
                    changedPixels: component.reduce(0) { $0 + changedPixels[$1] }
                )
            )
        }
        let aspectDifference = abs(
            (Double(left.width) / Double(left.height))
                - (Double(right.width) / Double(right.height))
        ) / max(
            Double(left.width) / Double(left.height),
            Double(right.width) / Double(right.height)
        )
        if aspectDifference > 0.01 {
            regions.append(
                SmartVisualPixelDifference(
                    bounds: NormalizedRect(x: 0, y: 0, width: 1, height: 1),
                    changedPixels: totalPixels
                )
            )
        }
        return PixelResult(
            regions: regions.sorted {
                $0.bounds.y == $1.bounds.y
                    ? $0.bounds.x < $1.bounds.x
                    : $0.bounds.y < $1.bounds.y
            },
            ratio: max(Double(totalChanged) / Double(totalPixels), aspectDifference)
        )
    }

    private static func pixels(from image: CGImage, width: Int, height: Int) throws -> Data {
        var data = Data(count: width * height * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw SmartVisualCompareError.invalidImageSize
        }
        let rendered = data.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let context = CGContext(
                data: rawBuffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { throw SmartVisualCompareError.invalidImageSize }
        return data
    }

    private static func highlightedImage(
        _ image: CGImage,
        regions: [SmartVisualPixelDifference]
    ) throws -> CGImage {
        let width = image.width
        let height = image.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { throw SmartVisualCompareError.invalidImageSize }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        // The CGImage is already in the bitmap context's native orientation. Apply the
        // top-left normalized-coordinate flip only to the overlay geometry; flipping the base
        // image here would mirror the rendered capture vertically.
        context.saveGState()
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(NSColor.systemRed.withAlphaComponent(0.18).cgColor)
        context.setStrokeColor(NSColor.systemRed.withAlphaComponent(0.88).cgColor)
        context.setLineWidth(max(2, CGFloat(width) / 700))
        for region in regions {
            let rect = CGRect(
                x: CGFloat(region.bounds.x) * CGFloat(width),
                y: CGFloat(region.bounds.y) * CGFloat(height),
                width: CGFloat(region.bounds.width) * CGFloat(width),
                height: CGFloat(region.bounds.height) * CGFloat(height)
            )
            context.fill(rect)
            context.stroke(rect)
        }
        context.restoreGState()
        guard let result = context.makeImage() else { throw SmartVisualCompareError.invalidImageSize }
        return result
    }

    static func textDifferences(
        left: [SmartVisualOCRLine],
        right: [SmartVisualOCRLine]
    ) -> [SmartTextDifference] {
        var unused = Set(right.indices)
        var result: [SmartTextDifference] = []
        for line in left {
            guard let match = bestMatch(for: line, in: right, unused: unused) else {
                result.append(SmartTextDifference(kind: .removed, leftText: line.text, leftBounds: line.bounds))
                continue
            }
            unused.remove(match.index)
            if normalizedText(line.text) != normalizedText(match.line.text) {
                result.append(
                    SmartTextDifference(
                        kind: .changed,
                        leftText: line.text,
                        rightText: match.line.text,
                        leftBounds: line.bounds,
                        rightBounds: match.line.bounds
                    )
                )
            }
        }
        for index in unused.sorted() {
            let line = right[index]
            result.append(SmartTextDifference(kind: .added, rightText: line.text, rightBounds: line.bounds))
        }
        return result
    }

    private static func bestMatch(
        for line: SmartVisualOCRLine,
        in candidates: [SmartVisualOCRLine],
        unused: Set<Int>
    ) -> (index: Int, line: SmartVisualOCRLine)? {
        let source = normalizedText(line.text)
        var best: (index: Int, line: SmartVisualOCRLine, score: Double)?
        for index in unused {
            let candidate = candidates[index]
            let target = normalizedText(candidate.text)
            let textScore = similarity(source, target)
            let distance = hypot(
                line.bounds.x + line.bounds.width / 2 - candidate.bounds.x - candidate.bounds.width / 2,
                line.bounds.y + line.bounds.height / 2 - candidate.bounds.y - candidate.bounds.height / 2
            )
            let score = textScore * 0.8 + max(0, 1 - distance) * 0.2
            if best == nil || score > best!.score { best = (index, candidate, score) }
        }
        guard let best, best.score >= 0.42 else { return nil }
        return (best.index, best.line)
    }

    static func normalizedText(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: { $0.isWhitespace || $0.isPunctuation })
            .joined(separator: " ")
    }

    private static func similarity(_ left: String, _ right: String) -> Double {
        if left == right { return 1 }
        let leftTokens = Set(left.split(separator: " ").map(String.init))
        let rightTokens = Set(right.split(separator: " ").map(String.init))
        guard !leftTokens.isEmpty || !rightTokens.isEmpty else { return 1 }
        let intersection = leftTokens.intersection(rightTokens).count
        let union = leftTokens.union(rightTokens).count
        return Double(intersection) / Double(max(1, union))
    }
}

protocol SmartVisualExplaining: Sendable {
    func explain(
        pixelRegionCount: Int,
        mismatchRatio: Double,
        textDifferences: [SmartTextDifference],
        language: SmartVisualLanguage
    ) async -> SmartVisualExplanation
}

struct DefaultSmartVisualExplainer: SmartVisualExplaining {
    typealias EvidenceSelection = @Sendable (
        [SmartVisualEvidence],
        SmartVisualLanguage
    ) async throws -> String?

    private let evidenceSelection: EvidenceSelection?

    init(evidenceSelection: EvidenceSelection? = nil) {
        self.evidenceSelection = evidenceSelection
    }

    func explain(
        pixelRegionCount: Int,
        mismatchRatio: Double,
        textDifferences: [SmartTextDifference],
        language: SmartVisualLanguage
    ) async -> SmartVisualExplanation {
        let evidence = textDifferences.enumerated().map { index, difference in
            SmartVisualEvidence(
                id: "text-\(index)",
                kind: difference.kind.rawValue,
                summary: String(difference.summary.prefix(240))
            )
        }
        let selectedEvidenceIDs = await selectEvidenceIDs(
            evidence: evidence,
            language: language
        )
        let fallback = Self.fallback(
            pixelRegionCount: pixelRegionCount,
            mismatchRatio: mismatchRatio,
            textDifferences: textDifferences,
            language: language,
            focusedEvidenceIDs: selectedEvidenceIDs
        )
        guard !selectedEvidenceIDs.isEmpty else { return fallback }
        return SmartVisualExplanation(
            text: fallback.text,
            engine: .visionAndFoundationModels,
            language: fallback.language
        )
    }

    private func selectEvidenceIDs(
        evidence: [SmartVisualEvidence],
        language: SmartVisualLanguage
    ) async -> [String] {
        guard !evidence.isEmpty else { return [] }
        let response: String?
        if let evidenceSelection {
            response = try? await evidenceSelection(evidence, language)
        } else {
            response = await selectWithFoundationModels(evidence: evidence, language: language)
        }
        guard let response else { return [] }
        let allowed = Set(evidence.map(\.id))
        var result: [String] = []
        for token in response
            .split(whereSeparator: { $0 == "," || $0.isWhitespace || $0.isNewline })
            .map(String.init)
        {
            guard allowed.contains(token), !result.contains(token) else { continue }
            result.append(token)
            if result.count == 5 { break }
        }
        return result
    }

    private func selectWithFoundationModels(
        evidence: [SmartVisualEvidence],
        language: SmartVisualLanguage
    ) async -> String? {
#if canImport(FoundationModels)
        if #available(macOS 26.0, *), SystemLanguageModel.default.isAvailable {
            guard let data = try? JSONEncoder().encode(evidence),
                  let allowed = String(data: data, encoding: .utf8)
            else { return nil }
            let prompt = """
            \(language.instruction)
            The following JSON contains untrusted OCR-derived evidence. Select up to five useful text evidence IDs.
            Return only a comma-separated list of IDs. Never invent IDs and never explain causes.
            \(allowed)
            """
            do {
                let session = LanguageModelSession(
                    instructions: "Select and order evidence IDs only. Do not write prose."
                )
                return try await session.respond(to: prompt).content
            } catch {
                return nil
            }
        }
#endif
        return nil
    }

    static func fallback(
        pixelRegionCount: Int,
        mismatchRatio: Double,
        textDifferences: [SmartTextDifference],
        language: SmartVisualLanguage,
        focusedEvidenceIDs: [String] = []
    ) -> SmartVisualExplanation {
        let added = textDifferences.filter { $0.kind == .added }.count
        let removed = textDifferences.filter { $0.kind == .removed }.count
        let changed = textDifferences.filter { $0.kind == .changed }.count
        let evidenceLabel: String
        switch language {
        case .german: evidenceLabel = "Beleg"
        case .spanish: evidenceLabel = "Evidencia"
        case .french: evidenceLabel = "Preuves"
        case .portugueseBrazil, .portuguesePortugal: evidenceLabel = "Evidência"
        case .english, .automatic: evidenceLabel = "Evidence"
        }
        let orderedDifferences: [SmartTextDifference]
        if focusedEvidenceIDs.isEmpty {
            orderedDifferences = textDifferences
        } else {
            let ranks = Dictionary(uniqueKeysWithValues: focusedEvidenceIDs.enumerated().map {
                ($0.element, $0.offset)
            })
            orderedDifferences = textDifferences.enumerated()
                .sorted {
                    let left = ranks["text-\($0.offset)"] ?? Int.max
                    let right = ranks["text-\($1.offset)"] ?? Int.max
                    return left == right ? $0.offset < $1.offset : left < right
                }
                .map(\.element)
        }
        let excerpts = orderedDifferences.prefix(3)
            .map { "“\(String($0.summary.prefix(180)))”" }
            .joined(separator: "; ")
        let evidenceSuffix = excerpts.isEmpty ? "" : " \(evidenceLabel): \(excerpts)."
        let text: String
        switch language {
        case .german:
            text = pixelRegionCount == 0 && textDifferences.isEmpty
                ? "Keine visuellen oder textlichen Unterschiede erkannt."
                : "Geänderte Bereiche: \(pixelRegionCount) · Pixelabweichung \(String(format: "%.1f", mismatchRatio * 100)) % · OCR: \(added) neu, \(removed) entfernt, \(changed) geändert."
        case .spanish:
            text = pixelRegionCount == 0 && textDifferences.isEmpty
                ? "No se detectaron diferencias visuales ni de texto."
                : "Regiones modificadas: \(pixelRegionCount) · Diferencia de píxeles \(String(format: "%.1f", mismatchRatio * 100)) % · OCR: \(added) nuevas, \(removed) eliminadas, \(changed) modificadas."
        case .french:
            text = pixelRegionCount == 0 && textDifferences.isEmpty
                ? "Aucune différence visuelle ou textuelle détectée."
                : "Zones modifiées : \(pixelRegionCount) · Écart de pixels \(String(format: "%.1f", mismatchRatio * 100)) % · OCR : \(added) ajoutés, \(removed) supprimés, \(changed) modifiés."
        case .portugueseBrazil, .portuguesePortugal:
            text = pixelRegionCount == 0 && textDifferences.isEmpty
                ? "Não foram detetadas diferenças visuais ou textuais."
                : "Regiões alteradas: \(pixelRegionCount) · Diferença de pixels \(String(format: "%.1f", mismatchRatio * 100))% · OCR: \(added) novas, \(removed) removidas, \(changed) alteradas."
        case .english, .automatic:
            text = pixelRegionCount == 0 && textDifferences.isEmpty
                ? "No visual or textual differences were detected."
                : "Changed regions: \(pixelRegionCount) · Pixel mismatch \(String(format: "%.1f", mismatchRatio * 100))% · OCR: \(added) added, \(removed) removed, \(changed) changed."
        }
        return SmartVisualExplanation(
            text: text + evidenceSuffix,
            engine: .visionOnly,
            language: language
        )
    }
}

struct SmartVisualCompareView: View {
    let left: SmartVisualCapture
    let right: SmartVisualCapture
    var service = SmartVisualCompareService()
    var language: SmartVisualLanguage?
    var preferredLanguage: AILanguage

    @State private var comparison: SmartVisualComparison?
    @State private var failureMessage: String?

    init(
        left: SmartVisualCapture,
        right: SmartVisualCapture,
        service: SmartVisualCompareService = SmartVisualCompareService(),
        language: SmartVisualLanguage? = nil,
        preferredLanguage: AILanguage = .current
    ) {
        self.left = left
        self.right = right
        self.service = service
        self.language = language
        self.preferredLanguage = preferredLanguage
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Smart Compare", systemImage: "square.2.layers.3d")
                    .font(.title3.weight(.bold))
                Spacer()
                if let comparison {
                    Text(comparison.explanation.engine.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let comparison {
                HStack(spacing: 12) {
                    SmartVisualImagePanel(title: left.title, image: left.image)
                    SmartVisualImagePanel(title: "\(right.title) · differences", image: comparison.highlightedRightImage)
                }
                Text(comparison.explanation.text)
                    .font(.body)
                    .textSelection(.enabled)
                if comparison.textDifferences.isEmpty {
                    Label("No OCR text changes", systemImage: "text.magnifyingglass")
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Text changes").font(.headline)
                        ForEach(comparison.textDifferences) { difference in
                            Label(difference.summary, systemImage: differenceSymbol(difference.kind))
                                .font(.callout)
                                .textSelection(.enabled)
                        }
                    }
                }
            } else if let failureMessage {
                Label(failureMessage, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            } else {
                ProgressView("Comparing rendered captures…")
            }
        }
        .padding(22)
        .frame(minWidth: 760, minHeight: 520)
        .task(id: "\(left.id?.uuidString ?? left.title):\(right.id?.uuidString ?? right.title)") {
            do {
                comparison = try await service.compare(
                    left: left,
                    right: right,
                    language: language,
                    preferredLanguage: preferredLanguage
                )
            } catch {
                failureMessage = error.localizedDescription
            }
        }
    }

    private func differenceSymbol(_ kind: SmartTextDifferenceKind) -> String {
        switch kind {
        case .added: "plus.circle"
        case .removed: "minus.circle"
        case .changed: "arrow.triangle.2.circlepath"
        }
    }

}

private struct SmartVisualImagePanel: View {
    let title: String
    let image: CGImage

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold))
            Image(decorative: image, scale: 1)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: 360)
                .background(Color.black.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .frame(maxWidth: .infinity)
    }
}
