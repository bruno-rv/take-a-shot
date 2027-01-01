import AppKit
import SwiftUI
import UniformTypeIdentifiers
import Vision

/// Keep OCR values as text. Dates, identifiers and numbers with leading zeros
/// should not change when moving a table between formats.
struct ScreenshotTable: Equatable, Sendable {
    enum Format: String, CaseIterable {
        case csv = "CSV"
        case tsv = "TSV"
        case markdown = "Markdown"
        case json = "JSON"
        case sql = "SQL INSERT"
    }

    var rows: [[String]]
    var firstRowIsHeader: Bool
    var sqlTableName = "screenshot_data"

    init(rows: [[String]]) {
        self.rows = rows
        firstRowIsHeader = rows.count > 1
    }

    /// Object keys and SQL identifiers must be unique, even when OCR skips
    /// a column title or reads the same title twice.
    private var headers: [String] {
        guard let first = rows.first else { return [] }
        var used = Set<String>()
        return first.enumerated().map { index, value in
            let label = firstRowIsHeader ? value.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let base = label.isEmpty ? "column_\(index + 1)" : label
            var candidate = base
            var suffix = 2
            while !used.insert(candidate.lowercased()).inserted {
                candidate = "\(base)_\(suffix)"
                suffix += 1
            }
            return candidate
        }
    }

    func serialized(as format: Format) throws -> String {
        guard let first = rows.first, !first.isEmpty, rows.allSatisfy({ $0.count == first.count }) else {
            throw ScreenshotTableReader.Failure.invalidTable
        }
        let body = rows.dropFirst(firstRowIsHeader ? 1 : 0)
        switch format {
        case .csv, .tsv:
            let delimiter = format == .csv ? "," : "\t"
            return rows.map { row in
                row.map { Self.spreadsheetField($0, format: format) }.joined(separator: delimiter)
            }.joined(separator: format == .csv ? "\r\n" : "\n")
        case .markdown:
            func line(_ cells: [String]) -> String {
                let escaped = cells.map {
                    $0.replacingOccurrences(of: "&", with: "&amp;")
                        .replacingOccurrences(of: "<", with: "&lt;")
                        .replacingOccurrences(of: ">", with: "&gt;")
                        .replacingOccurrences(of: "\\", with: "\\\\")
                        .replacingOccurrences(of: "|", with: "\\|")
                        .replacingOccurrences(of: "\r\n", with: "\n")
                        .replacingOccurrences(of: "\r", with: "\n")
                        .replacingOccurrences(of: "\n", with: "<br>")
                }
                return "| " + escaped.joined(separator: " | ") + " |"
            }
            let labels = firstRowIsHeader ? first : headers
            let separator = Array(repeating: "---", count: first.count)
            return ([line(labels), line(separator)] + body.map(line)).joined(separator: "\n")
        case .json:
            let keys = headers
            let objects = body.map { Dictionary(uniqueKeysWithValues: zip(keys, $0)) }
            let json = try JSONSerialization.data(withJSONObject: objects, options: [.prettyPrinted, .sortedKeys])
            return String(decoding: json, as: UTF8.self)
        case .sql:
            func identifier(_ name: String) -> String {
                "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            let name = sqlTableName.trimmingCharacters(in: .whitespacesAndNewlines)
            let target = identifier(name.isEmpty ? "screenshot_data" : name)
            let columns = headers.map(identifier).joined(separator: ", ")
            let values = body.map { row in
                let fields = row.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }
                return "(" + fields.joined(separator: ", ") + ")"
            }.joined(separator: ",\n")
            return "INSERT INTO \(target) (\(columns)) VALUES\n\(values);"
        }
    }

    /// Quoting alone does not prevent spreadsheet formula evaluation. Protect
    /// formula-like cells (including headers) without altering signed numbers.
    private static func spreadsheetField(_ value: String, format: Format) -> String {
        var field = value
        if format == .tsv {
            field = field.replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\t", with: " ")
        }
        let trimmed = field.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        if let first = trimmed.first, "=+-@＝＋－＠".contains(first),
           !("+-".contains(first) && Double(trimmed)?.isFinite == true) {
            field = "'" + field
        }
        let needsCSVQuotes = format == .csv && field.rangeOfCharacter(from: CharacterSet(charactersIn: ",;\r\n\t")) != nil
        if field.contains("\"") || needsCSVQuotes {
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return field
    }
}

enum ScreenshotTableReader {
    struct Cell: Sendable {
        let rows: ClosedRange<Int>
        let columns: ClosedRange<Int>
        let text: String
    }

    struct Detection: Sendable {
        let bounds: CGRect
        let rowCount: Int
        let columnCount: Int
        let cells: [Cell]

        func table() throws -> ScreenshotTable? {
            guard !cells.isEmpty else { return nil }
            guard (1...10_000).contains(rowCount), (1...256).contains(columnCount),
                  rowCount * columnCount <= 50_000 else { throw Failure.tooLarge }
            var rows = Array(repeating: Array(repeating: "", count: columnCount), count: rowCount)
            var hasText = false
            for cell in cells {
                guard cell.rows.lowerBound >= 0, cell.rows.upperBound < rowCount,
                      cell.columns.lowerBound >= 0, cell.columns.upperBound < columnCount else {
                    throw Failure.invalidTable
                }
                // Vision may return a spanning cell in several rows. Store its
                // value once in the top-left slot and leave the rest blank.
                let text = cell.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                rows[cell.rows.lowerBound][cell.columns.lowerBound] = text
                hasText = true
            }
            return hasText ? ScreenshotTable(rows: rows) : nil
        }
    }

    enum Failure: LocalizedError, Equatable {
        case unsupported, noTables, invalidTable, tooLarge

        var errorDescription: String? {
            switch self {
            case .unsupported: return "Table recognition requires macOS 26 or later."
            case .noTables: return "No table found. Try cropping around the rows and columns or capturing at a larger size."
            case .invalidTable: return "The rows and columns could not be aligned. Try cropping to a single table."
            case .tooLarge: return "This table is too large to edit. Crop the screenshot to a smaller section."
            }
        }
    }

    static var isSupported: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return true }
        #endif
        return false
    }

    static func read(
        _ image: CGImage,
        detect: (CGImage) async throws -> [Detection] = recognize
    ) async throws -> [ScreenshotTable] {
        try Task.checkCancellation()
        let results = try await detect(image)
        try Task.checkCancellation()
        // Vision uses a bottom-left origin. Read from the top of the image.
        let sorted = results.sorted {
            if $0.bounds.maxY == $1.bounds.maxY { return $0.bounds.minX < $1.bounds.minX }
            return $0.bounds.maxY > $1.bounds.maxY
        }
        let tables = try sorted.compactMap { result in
            try Task.checkCancellation()
            return try result.table()
        }
        guard !tables.isEmpty else { throw Failure.noTables }
        return tables
    }

    private static func recognize(_ image: CGImage) async throws -> [Detection] {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            var request = RecognizeDocumentsRequest()
            request.barcodeDetectionOptions.enabled = false
            request.textRecognitionOptions.automaticallyDetectLanguage = true
            request.textRecognitionOptions.useLanguageCorrection = false
            let documents = try await request.perform(on: image)
            try Task.checkCancellation()
            return documents.flatMap { $0.document.tables }.map { table in
                let rows = table.rows
                return Detection(
                    bounds: table.boundingRegion.boundingBox.cgRect,
                    rowCount: rows.count, columnCount: table.columns.count,
                    cells: rows.joined().map { cell in
                        Cell(rows: cell.rowRange, columns: cell.columnRange, text: cell.content.text.transcript)
                    }
                )
            }
        }
        #endif
        throw Failure.unsupported
    }
}

@MainActor
struct ScreenshotTableView: View {
    let loadImage: @MainActor () async throws -> CGImage
    var onCopy: @MainActor (String) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var tables: [ScreenshotTable] = []
    @State private var index = 0
    @State private var attempt = 0
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Screenshot to Table", systemImage: "tablecells")
                    .font(.title2.bold())
                Spacer()
                if tables.count > 1 {
                    Picker("Table", selection: $index) {
                        ForEach(tables.indices, id: \.self) { i in
                            Text("Table \(i + 1) of \(tables.count)").tag(i)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 156)
                }
            }
            if tables.indices.contains(index) {
                TableEditor(table: $tables[index], onCopy: onCopy, close: { dismiss() })
                    .id(index)
            } else {
                VStack {
                    if let failure {
                        ContentUnavailableView {
                            Label("Couldn’t read a table", systemImage: "tablecells")
                        } description: {
                            Text(failure)
                        } actions: {
                            Button("Try Again") { attempt += 1 }
                        }
                    } else {
                        ProgressView("Recognizing tables on this Mac…")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                HStack {
                    Spacer()
                    Button(failure == nil ? "Cancel" : "Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(20)
        .frame(width: 820, height: 520)
        .background(Color(red: 0.08, green: 0.12, blue: 0.19))
        .preferredColorScheme(.dark)
        .task(id: attempt) {
            guard tables.isEmpty else { return }
            failure = nil
            do {
                let image = try await loadImage()
                let result = try await ScreenshotTableReader.read(image)
                try Task.checkCancellation()
                tables = result
            } catch {
                guard !Task.isCancelled else { return }
                failure = error is ScreenshotTableReader.Failure
                    ? error.localizedDescription
                    : "Try a smaller crop or another screenshot. \(error.localizedDescription)"
            }
        }
    }
}

@MainActor
private struct TableEditor: View {
    @Binding var table: ScreenshotTable
    let onCopy: @MainActor (String) -> Void
    let close: () -> Void
    @State private var format = ScreenshotTable.Format.tsv
    @State private var status: String?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(table.rows.count) rows × \(table.rows.first?.count ?? 0) columns")
                    .font(.headline)
                Spacer()
                Text("Review the results and edit any cell before copying or saving.")
                    .foregroundStyle(.secondary)
            }
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(table.rows.indices, id: \.self) { row in
                        HStack(spacing: 1) {
                            Text("\(row + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .frame(width: 42)
                            ForEach(table.rows[row].indices, id: \.self) { column in
                                TextField("", text: $table.rows[row][column], axis: .vertical)
                                    .textFieldStyle(.plain)
                                    .lineLimit(1...4)
                                    .font(.body.weight(row == 0 && table.firstRowIsHeader ? .bold : .regular))
                                    .padding(8)
                                    .frame(width: 180, alignment: .leading)
                                    .background(.white.opacity(row == 0 && table.firstRowIsHeader ? 0.14 : 0.06))
                                    .accessibilityLabel("Row \(row + 1), column \(column + 1)")
                            }
                        }
                    }
                }
                .padding(6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.black.opacity(0.20), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Toggle("First row is a header", isOn: $table.firstRowIsHeader)
                    .disabled(table.rows.count < 2)
                    .help("Use the first row as labels in Markdown, JSON and SQL. CSV and TSV keep every row.")
                Spacer()
                if format == .sql {
                    TextField("Table name", text: $table.sqlTableName)
                        .frame(width: 180)
                        .accessibilityLabel("SQL table name")
                }
                Picker("Copy as", selection: $format) {
                    ForEach(ScreenshotTable.Format.allCases, id: \.self) { format in
                        Text(format.rawValue).tag(format)
                    }
                }
                .frame(width: 180)
            }
            Divider()
            HStack {
                if let status {
                    Label(status, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Text("Edits last until you close this window.").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                Button("Export CSV…", action: saveCSV)
                Button("Copy \(format.rawValue)", action: copy).buttonStyle(.borderedProminent)
            }
        }
        .onChange(of: format) { status = nil }
        .onChange(of: table) { status = nil }
        .alert("Couldn’t export the table", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button("OK") { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    private func copy() {
        do {
            let text = try table.serialized(as: format)
            try AppClipboard.write(text as NSString)
            onCopy(text)
            status = "Copied \(format.rawValue)"
        } catch {
            failure = error.localizedDescription
        }
    }

    private func saveCSV() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Table.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let text = try table.serialized(as: .csv)
            try Data(text.utf8).write(to: url, options: .atomic)
            status = "Saved CSV"
        } catch {
            failure = error.localizedDescription
        }
    }
}
