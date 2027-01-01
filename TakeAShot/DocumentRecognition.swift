import CoreGraphics
import Foundation
import Vision

/// Bounds use the same normalized, top-left coordinate system as annotations.
struct OCRLine: Codable, Equatable, Sendable {
    let text: String
    let bounds: NormalizedRect
    let confidence: Float

    fileprivate var rect: CGRect {
        CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)
    }
}

protocol DocumentRecognizing: OCRRecognizing {
    func recognizeLines(in image: CGImage) async throws -> [OCRLine]
}

struct VisionOCRService: DocumentRecognizing {
    typealias Reader = @Sendable (CGImage) throws -> [OCRLine]
    private let readTile: Reader

    init() { readTile = { try Self.read($0) } }

    init(readTile: @escaping Reader) { self.readTile = readTile }

    func recognizeText(in image: CGImage) async throws -> String {
        try await recognizeLines(in: image).map(\.text).joined(separator: "\n")
    }

    func recognizeLines(in image: CGImage) async throws -> [OCRLine] {
        try Task.checkCancellation()
        // Vision performs synchronous work. Keep it off the main actor and release
        // each tile's request and pixel buffers before starting the next one.
        let worker = Task.detached(priority: Task.currentPriority) {
            var lines: [OCRLine] = []
            let width = CGFloat(image.width)
            let height = CGFloat(image.height)
            for region in Self.tiles(width: image.width, height: image.height) {
                try Task.checkCancellation()
                try autoreleasepool {
                    guard let tile = image.cropping(to: region) else { throw CocoaError(.fileReadCorruptFile) }
                    for line in try readTile(tile) {
                        let box = line.bounds
                        let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty, box.width > 0, box.height > 0 else { continue }
                        let bounds = NormalizedRect(
                            x: (region.minX + box.x * region.width) / width,
                            y: (region.minY + box.y * region.height) / height,
                            width: box.width * region.width / width,
                            height: box.height * region.height / height
                        )
                        lines.append(OCRLine(text: text, bounds: bounds, confidence: line.confidence))
                    }
                }
            }
            try Task.checkCancellation()
            return Self.merge(lines)
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: { worker.cancel() }
    }

    static func tiles(width: Int, height: Int) -> [CGRect] {
        guard width > 0, height > 0 else { return [] }
        let overlap = 256
        let columns = 3072
        let rows = 2048
        var result: [CGRect] = []
        var y = 0
        while y < height {
            var x = 0
            while x < width {
                result.append(CGRect(x: x, y: y, width: min(columns, width - x), height: min(rows, height - y)))
                if width - x <= columns { break }
                x += columns - overlap
            }
            if height - y <= rows { break }
            y += rows - overlap
        }
        return result
    }

    static func merge(_ lines: [OCRLine]) -> [OCRLine] {
        // Only compare observations that still overlap in the vertical sweep.
        // Repeated labels far apart remain independent citation targets.
        var kept: [OCRLine] = []
        var active: [Int] = []
        for line in lines.sorted(by: { $0.rect.minY < $1.rect.minY }) {
            active.removeAll { kept[$0].rect.maxY <= line.rect.minY }
            if let index = active.first(where: { duplicates(kept[$0], line) }) {
                let current = kept[index]
                if line.text.count > current.text.count
                    || (line.text.count == current.text.count && line.confidence > current.confidence) {
                    kept[index] = line
                }
            } else {
                active.append(kept.count)
                kept.append(line)
            }
        }

        // Group by baseline before sorting columns. A pairwise "nearby y" sort
        // is not transitive and can reverse neighboring rows in dense tables.
        var result: [OCRLine] = []
        var row: [OCRLine] = []
        for line in kept.sorted(by: { $0.rect.midY < $1.rect.midY }) {
            if let first = row.first,
               line.rect.midY - first.rect.midY > min(first.rect.height, line.rect.height) * 0.5 {
                result += row.sorted { $0.rect.minX < $1.rect.minX }
                row.removeAll(keepingCapacity: true)
            }
            row.append(line)
        }
        return result + row.sorted { $0.rect.minX < $1.rect.minX }
    }

    private static func duplicates(_ a: OCRLine, _ b: OCRLine) -> Bool {
        let intersection = a.rect.intersection(b.rect)
        guard !intersection.isNull else { return false }
        let smaller = min(a.rect.width * a.rect.height, b.rect.width * b.rect.height)
        guard intersection.width * intersection.height >= smaller * 0.65 else { return false }
        let left = a.text.lowercased()
        let right = b.text.lowercased()
        return left.contains(right) || right.contains(left)
    }

    private static func read(_ image: CGImage) throws -> [OCRLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        // A 12-pixel label on a tall tile is below Vision's usual relative threshold.
        request.minimumTextHeight = 0.003
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let box = observation.boundingBox
            return OCRLine(
                text: candidate.string,
                bounds: .init(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height),
                confidence: candidate.confidence
            )
        }
    }
}
